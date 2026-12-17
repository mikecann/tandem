import AVFoundation
import CoreGraphics
import ImageIO
import TandemMedia
import CoreImage
import CoreML
import Foundation
import NaturalLanguage
import TandemCore
import Vision

/// A line of text Vision read off a frame of the timeline.
public struct ReadLine: Equatable, Sendable {
    public var text: String
    /// Where it is, in fractions of the frame from the top left.
    public var box: CGRect
    public var confidence: Double

    public init(text: String, box: CGRect, confidence: Double = 1) {
        self.text = text
        self.box = box
        self.confidence = confidence
    }
}

/// What could be read on one frame: its lines of text, and where any QR
/// code or barcode is (fractions of the frame from the top left).
public struct ReadFrame: Equatable, Sendable {
    public var time: Time
    public var lines: [ReadLine]
    public var codes: [CGRect]
    public var recognitionError: String?
    /// Media inputs omitted on this composed frame, including decoder gaps.
    /// Their metadata cannot establish the source of visible OCR pixels.
    public var unavailableClipIDs: Set<String> = []
    /// Drawn video inputs with an opaque loaded format and known sampling
    /// support. Attribution also checks the clip's alpha and sampling edge.
    public var opaqueVideoClipIDs: Set<String> = []
    /// Media inputs supplied on this frame, rather than inferred from a
    /// clip merely occupying that time in the timeline.
    public var visibleClipIDs: Set<String> = []
    /// Exact per-layer opacity for the OCR regions of this output frame.
    var inputCoverage: [FramePrivacyEvidence.Region] = []
    /// The composed sample's clock, which also places animated source pixels.
    var renderedTime: Time?

    public init(time: Time, lines: [ReadLine], codes: [CGRect] = [], recognitionError: String? = nil) {
        self.time = time
        self.lines = lines
        self.codes = codes
        self.recognitionError = recognitionError
    }
}

/// How far a sequential `FrameTextReader.read` has got.
public struct ReadProgress: Equatable, Sendable {
    /// Frames read so far, of `total`.
    public var read: Int
    public var total: Int
    /// Every frame asked for before this time has been read (pieces finish
    /// a few at once, not quite in order); nil once they all have.
    public var readTo: Time?

    public init(read: Int, total: Int, readTo: Time?) {
        self.read = read
        self.total = total
        self.readTo = readTo
    }
}

/// Counts a sequential read's pieces as they finish.
final class ReadTally: @unchecked Sendable {
    private let lock = NSLock()
    private let pieces: [[Time]]
    private let report: @Sendable (ReadProgress) -> Void
    private var done: Set<Int> = []
    /// Pieces that came back whole: only these move the read-to time on.
    private var whole: Set<Int> = []
    private var read = 0
    private let total: Int

    init(pieces: [[Time]], report: @escaping @Sendable (ReadProgress) -> Void) {
        self.pieces = pieces
        self.report = report
        total = pieces.reduce(0) { $0 + $1.count }
    }

    /// Reports nothing read yet, with how many frames there are to read.
    func start() {
        lock.withLock { report(ReadProgress(read: 0, total: total, readTo: pieces.first?.first)) }
    }

    /// Reports under the lock, so the reports come in order. `count` is
    /// how many frames of the piece came back: a reader that stopped short
    /// hasn't read the rest, and the read fails over them later, so the
    /// read-to time stays at that piece.
    func finished(_ index: Int, count: Int? = nil) {
        lock.withLock {
            let got = max(0, min(count ?? pieces[index].count, pieces[index].count))
            if done.insert(index).inserted { read += got }
            if got == pieces[index].count { whole.insert(index) }
            let waiting = pieces.indices.first { !whole.contains($0) }
            report(ReadProgress(read: read, total: total, readTo: waiting.flatMap { pieces[$0].first }))
        }
    }
}

/// Renders frames of the timeline as export does (the blurs in place,
/// whatever scrolls past them) and reads them on this Mac with Vision.
public final class FrameTextReader: @unchecked Sendable {
    let context: RenderContext
    let renderer: FrameRenderer
    let size: CGSize
    private let lock = NSLock()
    private var readCount = 0
    private var built: Task<BuiltComposition, Error>?
    /// Where Vision reads this check's frames: a `tandem` of its own
    /// (`TextReaderProcess`), started with the first frame and ended with
    /// this reader. This process reads them where there's no `tandem` to
    /// start (a test runner), or helpers keep failing.
    private let helperLock = NSLock()
    private var helper: TextReaderProcess?
    private var helperFrames = 0
    private var helperFailures = 0
    private var noHelper = false
    /// A fresh helper after this many frames, so a long check never builds
    /// up what the app had when Vision broke in it (about 30,000 frames).
    static let framesPerHelper = 5_000

    /// `width` is how wide frames are rendered to be read: 1920 reads the
    /// text a viewer of a 1080p video could.
    public init(context: RenderContext, width: Int) {
        var context = context
        context.useProxies = false
        let canvas = context.renderSize
        let height = Int((Double(width) * canvas.height / max(canvas.width, 1)).rounded())
        size = CGSize(width: width, height: max(2, height))
        context.sizeOverride = size
        context.collectPrivacyEvidence = true
        self.context = context
        renderer = FrameRenderer(context: context)
    }

    /// How many frames Vision has read (frames like the one before aren't).
    public var framesRead: Int { lock.withLock { readCount } }

    /// What Vision reads on `image`: in a helper, then in a fresh one if
    /// that one died, didn't start or Vision failed in it (three goes at
    /// most, as `textReader` allows three failures), then here.
    private func readText(_ image: CGImage, at time: Time) -> ReadFrame {
        var failed: ReadFrame?
        for _ in 0..<3 {
            // Nil once there are no helpers left to try, which is quick.
            guard let helper = textReader() else { continue }
            guard let frame = helper.read(image, at: time) else {
                if helper.timedOut { break }
                continue
            }
            if frame.recognitionError == nil {
                helperRead()
                return frame
            }
            // As it failed in the app: a fresh one, for this frame and the rest.
            helper.retire()
            failed = frame
        }
        let here = Self.recognise(image, at: time)
        return here.recognitionError == nil ? here : failed ?? here
    }

    /// A helper read a frame: what failed before is behind it, so a check
    /// that has to replace a helper now and then keeps using them.
    private func helperRead() {
        helperLock.withLock { helperFailures = 0 }
    }

    /// The helper to send the next frame to, a fresh one when the last
    /// has read its share or gone wrong, or nil for this process to read it.
    private func textReader() -> TextReaderProcess? {
        helperLock.withLock {
            if noHelper { return nil }
            if let current = helper {
                if current.isGone {
                    helperFailures += 1
                } else if helperFrames < Self.framesPerHelper {
                    helperFrames += 1
                    return current
                }
                // Frames in it still come back to their callers, then it ends.
                helper = nil
            }
            guard helperFailures < 3 else {
                noHelper = true
                return nil
            }
            // Nil with no tandem to start (a test runner), or one that didn't
            // come up: that counts against it too.
            guard let fresh = TextReaderProcess.start() else {
                helperFailures += 1
                return nil
            }
            helper = fresh
            helperFrames = 1
            return fresh
        }
    }

    /// The frames at `times`. `sequential` reads them in one pass through
    /// the timeline, as export does, decoding every frame and reading the
    /// ones asked for: far faster than seeking to each in a 4K screen
    /// recording (5 s of video a second against 0.2). Otherwise each is a
    /// seek, for the few frames that find an edge.
    ///
    /// `progress` hears how far a sequential read has got as each piece
    /// finishes: a whole film's read is one call that takes over half an
    /// hour on 17 minutes of 4K (Sammy cam, 26 Nov 2026).
    public func read(_ times: [Time], sequential: Bool, progress: (@Sendable (ReadProgress) -> Void)? = nil) async throws -> [ReadFrame] {
        guard sequential else {
            var frames: [ReadFrame] = []
            var last: [UInt8]?
            var lastFrame: ReadFrame?
            for (time, image) in try await renderer.images(at: times, maxSize: size) {
                // A CGImage does not carry the compositor's input evidence.
                frames.append(annotated(read(image, at: time, last: &last, lastFrame: &lastFrame), with: nil))
            }
            return frames
        }
        let built = try await composition()
        let tracks = try await built.composition.loadTracks(withMediaType: .video)
        guard !tracks.isEmpty else { return [] }
        // Pieces of up to 10 s, a few read at once like check's scan: most of
        // the time is Vision reading a frame full of text, about a second.
        var grouped: [[Time]] = []
        for time in times.sorted() {
            if let first = grouped.last?.first, let last = grouped.last?.last, time - first < Time(seconds: 10), time - last < Time(seconds: 2) {
                grouped[grouped.count - 1].append(time)
            } else {
                grouped.append([time])
            }
        }
        let pieces = grouped
        let source = Unchecked((built: built, tracks: tracks))
        let ranges = pieces.map { TimeRange(start: $0.first!, end: $0.last!) }
        let byStart = Dictionary(zip(ranges.map(\.start.flicks), pieces.indices), uniquingKeysWith: { a, _ in a })
        let tally = progress.map { ReadTally(pieces: pieces, report: $0) }
        tally?.start()
        let frames = try await FrameScanner.inParallel(ranges, limit: 4) { [self] range in
            try Task.checkCancellation()
            let index = byStart[range.start.flicks]
            let wanted = index.map { pieces[$0] } ?? []
            let read: [ReadFrame] = try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    do {
                        continuation.resume(returning: try self.readNow(source.value.built, tracks: source.value.tracks, wanted: wanted))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
            if let index { tally?.finished(index, count: read.count) }
            return read
        }
        return frames
    }

    private func annotated(_ value: ReadFrame, with sources: FramePrivacyEvidence.Sources?, at time: Time? = nil) -> ReadFrame {
        var frame = value
        frame.unavailableClipIDs = sources?.unavailable ?? []
        frame.opaqueVideoClipIDs = sources?.opaqueVideos ?? []
        frame.visibleClipIDs = sources?.visible ?? []
        frame.inputCoverage = sources?.regions(frame.lines.map(\.box) + frame.codes) ?? []
        frame.renderedTime = time
        return frame
    }

    /// Where the video this reads ends, which is where its export does:
    /// the project's end, or later when a picture runs on past it
    /// (`RenderPlanner.plan`).
    public func renderedEnd() async throws -> Time {
        try await composition().duration
    }

    /// The pictures the export's composition placed, by clip
    /// (`BuiltComposition.pictures`).
    public func pictures() async throws -> [String: PlacedPicture] {
        try await composition().pictures
    }

    private func composition() async throws -> BuiltComposition {
        let task: Task<BuiltComposition, Error> = lock.withLock {
            if let built { return built }
            let context = self.context
            let task = Task { () async throws -> BuiltComposition in
                let (ready, _) = await ConvertedMedia.prepare(context)
                return try await CompositionAssembler.build(ready)
            }
            built = task
            return task
        }
        return try await task.value
    }

    /// Reads from the first of `wanted` to the last, and Vision reads the
    /// frame showing at each.
    private func readNow(_ built: BuiltComposition, tracks: [AVAssetTrack], wanted: [Time]) throws -> [ReadFrame] {
        // No frame starts at or after the timeline's end, so one asked for
        // there comes back missing and the scan says it didn't read it.
        let wanted = wanted.filter { $0 < built.duration }
        guard let first = wanted.first, let last = wanted.last else { return [] }
        let rate = context.project.settings.frameRate
        let frame = rate.frameDuration
        func onFrame(_ time: Time) -> Time { Time.frames(time.frameIndex(at: rate), at: rate) }
        let reader = try AVAssetReader(asset: built.composition)
        let recovery = ExportPipeline.readStart(onFrame(first), composition: built.composition, instructions: built.videoComposition.instructions)
        // A held file edge can fall between output frames. Starting there
        // shifts the reader's entire frame grid across cuts and animations.
        let from = max(.zero, onFrame(recovery))
        // To the end of the last frame wanted, but never past the
        // timeline's own end, as export stops there (`exportRange`). A
        // timeline can end part way through its last frame (1008.981 s at
        // 30 fps is 30269.43 frames), and a read running past the last
        // instruction fails whole with AVErrorInvalidVideoComposition
        // (-11841): `check --privacy` on the Sammy cam video, 24 Nov 2026.
        // The part frame still comes out, as it does in the exported file.
        reader.timeRange = CMTimeRange(start: from.cmTime, end: min(last + frame, built.duration).cmTime)
        let output = AVAssetReaderVideoCompositionOutput(videoTracks: tracks, videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        output.videoComposition = built.videoComposition
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? RenderError.export("couldn't start reading the timeline") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        let held = Unchecked(reader)
        let watch = StallWatch(limit: FrameScanner.stallLimit) { held.value.cancelReading() }
        defer { watch.stop() }
        var frames: [ReadFrame] = []
        var next = 0
        var lastThumbnail: [UInt8]?
        var lastFrame: ReadFrame?
        // Drain this finite range to completion. Cancelling immediately
        // after the last wanted sample forces decoder teardown on every
        // short scan, while its borrowed sample storage is still in use.
        while let sample = output.copyNextSampleBuffer() {
            watch.noteProgress()
            guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
            // Release input recipes on skipped output frames too, so a
            // pooled buffer cannot keep decoder inputs until its next use.
            defer { FramePrivacyEvidence.clear(pixels) }
            guard next < wanted.count else { continue }
            let time = Time(cmTime: CMSampleBufferGetPresentationTimeStamp(sample))
            guard time >= onFrame(wanted[next]) else { continue }
            guard time == onFrame(wanted[next]) else { throw RenderError.media("The privacy reader skipped an output frame at \(wanted[next]). Retry the scan.") }
            // The frame showing at each time asked for (one frame can be it
            // for more than one, when the composition holds a frame).
            var image: CGImage?
            let inputEvidence = FramePrivacyEvidence.read(pixels)
            while next < wanted.count, time == onFrame(wanted[next]) {
                if image == nil { image = Self.cgImage(pixels) }
                if let image {
                    // Vision's time isn't AVFoundation stalling: the helper
                    // has its own limit (`TextReaderProcess.frameTimeout`).
                    let read = watch.paused { self.read(image, at: wanted[next], last: &lastThumbnail, lastFrame: &lastFrame) }
                    frames.append(annotated(read, with: inputEvidence, at: time))
                }
                next += 1
            }
        }
        if watch.stalled {
            throw RenderError.media("AVFoundation stopped handing over frames while reading \(first) to \(last): nothing for \(Int(FrameScanner.stallLimit)) s, so I gave up on it.")
        }
        if reader.status == .failed { throw reader.error ?? RenderError.export("reading the timeline failed") }
        return frames
    }

    static func cgImage(_ pixels: CVPixelBuffer) -> CGImage? {
        let image = CIImage(cvPixelBuffer: pixels)
        return Self.ciContext.createCGImage(image, from: image.extent)
    }

    nonisolated(unsafe) static let ciContext = CIContext(options: [.cacheIntermediates: false])

    /// Reads `image`, unless it's the same picture as the last one read.
    func read(_ image: CGImage, at time: Time, last: inout [UInt8]?, lastFrame: inout ReadFrame?) -> ReadFrame {
        let thumbnail = Self.thumbnail(image)
        if !thumbnail.isEmpty, let last, let previous = lastFrame, Self.alike(last, thumbnail) {
            var frame = previous
            frame.time = time
            return frame
        }
        let frame = readText(image, at: time)
        last = thumbnail
        lastFrame = frame
        lock.withLock { readCount += 1 }
        return frame
    }

    /// Vision's accurate text recognition, without language correction (it
    /// "corrects" emails, codes and keys into words), and its barcodes.
    /// On the Neural Engine first, and on the CPU when that fails.
    static func recognise(_ image: CGImage, at time: Time) -> ReadFrame {
        recognise(at: time, fallback: .shared) { onCPU in try perform(image, at: time, onCPU: onCPU) }
    }

    /// Vision's text model runs on the Neural Engine only, and in a long-running
    /// process that can stop loading for good: Tandem's app, open since the
    /// morning, failed every frame from 10:50 on 17 Dec 2026 (E5RT "Code: 13"
    /// in the log) while `tandem` on its own read the same frames, so every
    /// privacy check through the app failed. The CPU reads the same text,
    /// slower. Once the Neural Engine has failed, this process stays on the
    /// CPU rather than failing a try on every frame.
    ///
    /// It may not save a process in that state: with every stage it can set
    /// on the CPU, Vision's text recognition still loads Neural Engine
    /// programs (checked on macOS 26C62). So privacy checks read their text in
    /// a fresh process (`TextReaderProcess`), and this is for when they can't.
    final class ComputeFallback: @unchecked Sendable {
        static let shared = ComputeFallback()
        private let lock = NSLock()
        private var cpuOnly = false
        var onCPU: Bool { lock.withLock { cpuOnly } }
        func neuralEngineFailed() { lock.withLock { cpuOnly = true } }
    }

    static func recognise(at time: Time, fallback: ComputeFallback, attempt: (_ onCPU: Bool) throws -> ReadFrame) -> ReadFrame {
        if !fallback.onCPU {
            do { return try attempt(false) } catch {
                fallback.neuralEngineFailed()
            }
        }
        do { return try attempt(true) } catch {
            return ReadFrame(time: time, lines: [], recognitionError: error.localizedDescription)
        }
    }

    static func perform(_ image: CGImage, at time: Time, onCPU: Bool) throws -> ReadFrame {
        let text = VNRecognizeTextRequest()
        text.recognitionLevel = .accurate
        text.usesLanguageCorrection = false
        // English only, rather than detecting the language every frame.
        text.automaticallyDetectsLanguage = false
        text.recognitionLanguages = ["en-US"]
        let codes = VNDetectBarcodesRequest()
        if onCPU {
            // The CPU each stage offers. A stage with none keeps Vision's
            // own choice, and if that fails the frame fails as before.
            for request in [text, codes] as [VNRequest] {
                for (stage, devices) in try request.supportedComputeStageDevices {
                    guard let cpu = devices.first(where: { if case .cpu = $0 { return true } else { return false } }) else { continue }
                    request.setComputeDevice(cpu, for: stage)
                }
            }
        }
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([text, codes])
        // Vision's boxes are from the bottom left.
        func flipped(_ box: CGRect) -> CGRect { CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height) }
        let lines = (text.results ?? []).compactMap { observation -> ReadLine? in
            guard let best = observation.topCandidates(1).first else { return nil }
            return ReadLine(text: best.string, box: flipped(observation.boundingBox), confidence: Double(best.confidence))
        }
        let found = (codes.results ?? []).map { flipped($0.boundingBox) }
        return ReadFrame(time: time, lines: lines, codes: found)
    }

    /// Exact rendered pixels. A grey thumbnail can erase a brief line of
    /// private text, so only byte-identical frames may reuse OCR results.
    static func thumbnail(_ image: CGImage) -> [UInt8] {
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? pixels : []
    }

    /// Only identical rendered pixels may reuse an OCR result.
    static func alike(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        return a == b
    }
}

/// `tandem check --privacy`: reads the video as export renders it, and
/// finds text a viewer could read that looks private (`PrivateText`), with
/// when and where it shows and the `redact` that hides it. A human sweep of
/// the Threadbear launch video missed a thread's answer listing Mike's
/// projects three times over, readable for 8 s each, and lines scrolling
/// through a strip above a fixed blur.
///
/// By default it reads every half second, the first frame of each change
/// in what's on screen and every frame of a transition, and skips what
/// shows only the camera (`Reading`); `Reading.everything` reads every
/// output frame, as it did from 24 Nov to 17 Dec 2026, when a whole film
/// took over half an hour.
public enum PrivacyCheck {
    /// Words of text a frame needs before its stretch is worth a look,
    /// private-looking or not.
    public static let readableWords = 40
    /// How sure Vision has to be of a line.
    static let minimumConfidence = 0.3
    /// How often a sampled check reads a frame: whatever stays on screen
    /// this long is read at least once.
    public static let sampleStep = Time(seconds: 0.5)

    /// How much of the video a check reads.
    public struct Reading: Equatable, Sendable {
        /// Every output frame, rather than every half second, the first
        /// frame of each change in what's on screen and every frame of a
        /// transition. Only that catches text a viewer sees for less than
        /// half a second inside one picture (an email flicking past in a
        /// screen recording).
        public var everyFrame: Bool
        /// Stretches showing only the camera (and Tandem's own titles and
        /// captions over it) too, which are skipped otherwise.
        public var all: Bool

        public init(everyFrame: Bool, all: Bool) {
            self.everyFrame = everyFrame
            self.all = all
        }

        /// `tandem check --privacy`'s default.
        public static let standard = Reading(everyFrame: false, all: false)
        /// `--every-frame --all`: every output frame of everything.
        public static let everything = Reading(everyFrame: true, all: true)
    }

    /// What a check reads, worked out from the render plan before it reads
    /// anything: `tandem check --privacy --estimate` reports it.
    public struct ReadPlan: Equatable, Sendable {
        /// The stretches asked for, on output frames, to where export ends.
        public var stretches: [TimeRange]
        /// The parts of them it reads.
        public var regions: [TimeRange]
        /// The parts it skips, as they show only the camera.
        public var cameraOnly: [TimeRange]
        /// The frames it reads, in order. Where it finds something private
        /// it reads every frame round them too, to find the edges.
        public var times: [Time]
        /// Output frames in `regions`.
        public var frames: Int

        public var readDuration: Time { regions.reduce(.zero) { $0 + $1.duration } }
        public var cameraOnlyDuration: Time { cameraOnly.reduce(.zero) { $0 + $1.duration } }

        /// The region `time` is in.
        func region(of time: Time) -> Int? {
            regions.firstIndex { $0.contains(time) }
        }
    }

    /// What a check found, and what it read to find it.
    public struct Findings: Sendable {
        public var problems: [CheckProblem]
        public var notes: [CheckProblem]
        public var plan: ReadPlan
        /// Frames read round what it found, to find its edges to the frame.
        public var edgeFrames: Int
    }

    /// Reads the frames at some times: `sequential` for many in order (a
    /// pass through the video), otherwise a few, each on its own.
    public typealias Reader = @Sendable (_ times: [Time], _ sequential: Bool) async throws -> [ReadFrame]

    /// Something private on one frame, on the picture of `mediaID` it's
    /// part of, at `rect` (fractions of the file's frame).
    struct Spot {
        var category: PrivateText.Category
        var text: String
        var mediaID: String
        var rect: CGRect
    }

    /// What a frame shows: the spots, and how many words each file shows.
    struct Seen {
        var time: Time
        var spots: [Spot]
        var words: [String: Int]
        var sample: [String: String]
    }

    /// The stretches a check of `ranges` reads, on output frames. A stretch
    /// that reaches the project's end is read on to where the export ends
    /// (`renderedEnd`, or the plan's without one): a transition plays its
    /// outgoing clip for its whole length, past a last clip shorter than
    /// half of it, so the export runs on after the project's end with that
    /// clip still showing (a 1 s dissolve into a last clip of 0.2 s: 9 more
    /// frames at 30 fps), and whatever is on those frames is in the file.
    static func stretches(of ranges: [TimeRange], project: Project, renderedEnd: Time) -> [TimeRange] {
        let rate = project.settings.frameRate
        let step = rate.frameDuration
        // Where the export's frames end: on past the project's end while a
        // picture runs on, and short of a last frame the file rounds away
        // (`RenderPlanner.framesEnd`).
        let rendered = RenderPlanner.framesEnd(of: renderedEnd)
        return TimeRange.union(ranges.map { range in
            let from = max(.zero, Time.frames(range.start.frameIndex(at: rate), at: rate))
            let end: Time
            if range.end > project.duration { end = max(range.end, rendered) } else if range.end == project.duration { end = rendered } else { end = min(range.end, rendered) }
            let to = Time.frames((end + step - Time(flicks: 1)).frameIndex(at: rate), at: rate)
            return TimeRange(start: from, end: max(from, to))
        })
    }

    /// What a check of `ranges` reads (`ReadPlan`). `renderedEnd` is where
    /// the export ends (`FrameTextReader.renderedEnd`); pass it where there
    /// is one.
    /// `pictures` are the pictures the export's composition placed
    /// (`FrameTextReader.pictures`): a camera hides what's under it only
    /// where its own picture is there, opaque, at the size it really is.
    /// Without them it goes by the project's media.
    public static func plan(
        project: Project, ranges: [TimeRange], format: String? = nil, renderedEnd: Time? = nil, pictures: [String: PlacedPicture]? = nil, reading: Reading
    ) -> ReadPlan {
        let plan = RenderPlanner.plan(project, format: format, assets: AssumedConverted())
        return readPlan(project: project, ranges: ranges, format: format, renderPlan: plan, renderedEnd: renderedEnd, reading: reading, pictures: pictures)
    }

    static func readPlan(
        project: Project, ranges: [TimeRange], format: String?, renderPlan: RenderPlan, renderedEnd: Time?, reading: Reading, pictures: [String: PlacedPicture]? = nil
    ) -> ReadPlan {
        let rate = project.settings.frameRate
        let step = rate.frameDuration
        // Without the export's end, the plan's: reading on past an end (a
        // file that didn't convert after all) is safer than stopping short.
        let stretches = stretches(of: ranges, project: project, renderedEnd: renderedEnd ?? renderPlan.duration)
        let instructions = renderPlan.instructions
        let canvas = Look(format: format).canvas(project)
        // Looked up for every frame where a clip is animated.
        let clips = Dictionary(project.videoTracks.flatMap(\.clips).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var cameraOnlyAt: [Int: Bool] = [:]
        func cameraOnly(_ index: Int, at time: Time) -> Bool {
            if let known = cameraOnlyAt[index] { return known }
            let found = showsOnlyCamera(instructions[index], at: time, in: project, canvas: canvas, format: format, clips: clips, pictures: pictures)
            // Where a clip is animated (a fade, a zoom, a move), what it
            // covers can change from frame to frame, so it's worked out at
            // each.
            let animated = instructions[index].stack.flatMap(\.layers).contains { clips[$0.clipID]?.keyframes.isEmpty == false }
            if !animated { cameraOnlyAt[index] = found }
            return found
        }
        // Where a picture moves or fades (a sticker popping in, a picture
        // in picture fading up and out again), it can show nothing on one
        // sample and something before the next. Each value is at its most
        // and least on its keyframes (no easing overshoots), so the frames
        // either side of each are read, and every frame between two less
        // than half a second apart (a slide across the frame, a pop in and
        // out); and every frame round any that shows something
        // (`edgeTimes`).
        var keyframed = Set<Int64>()
        var hasKeyframes = Set<String>()
        for clip in clips.values where !clip.keyframes.isEmpty && clip.duration > .zero {
            let first = clip.start.frameIndex(at: rate), last = (clip.end - Time(flicks: 1)).frameIndex(at: rate)
            func frames(_ key: Keyframe) -> ClosedRange<Int64> {
                let at = clip.start + key.time
                let floor = min(max(at.frameIndex(at: rate), first), last)
                let ceil = at.flicks % rate.flicksPerFrame == 0 ? floor : min(floor + 1, last)
                return floor...max(floor, ceil)
            }
            for (path, keys) in clip.keyframes where path.hasPrefix("video.") && !keys.isEmpty {
                hasKeyframes.insert(clip.id)
                let keys = keys.sorted { $0.time < $1.time }
                for key in keys { keyframed.formUnion(frames(key)) }
                for (from, to) in zip(keys, keys.dropFirst()) where to.time - from.time < sampleStep {
                    let span = frames(from).lowerBound...max(frames(from).lowerBound, frames(to).upperBound)
                    keyframed.formUnion(span)
                }
            }
        }
        // And the last frame of each piece with a keyed picture in it: a
        // fade cut short by the next piece peaks there.
        func keyed(_ index: Int) -> Bool {
            instructions[index].stack.flatMap(\.layers).contains { hasKeyframes.contains($0.clipID) }
        }
        var plan = ReadPlan(stretches: stretches, regions: [], cameraOnly: [], times: [], frames: 0)
        for stretch in stretches {
            var cursor = 0
            // The frame before this one, if it's read: its instruction and
            // its half second.
            var previous: (instruction: Int?, sample: Int64)?
            var time = Time(flicks: (max(0, stretch.start.flicks) / rate.flicksPerFrame) * rate.flicksPerFrame)
            while time < stretch.end {
                defer { time += step }
                while cursor < instructions.count, instructions[cursor].range.end <= time { cursor += 1 }
                let instruction = cursor < instructions.count && instructions[cursor].range.contains(time) ? cursor : nil
                if !reading.all, let instruction, cameraOnly(instruction, at: time) {
                    if let last = plan.cameraOnly.last, last.end == time {
                        plan.cameraOnly[plan.cameraOnly.count - 1].duration += step
                    } else {
                        plan.cameraOnly.append(TimeRange(start: time, end: time + step))
                    }
                    previous = nil
                    continue
                }
                if previous != nil, let last = plan.regions.last, last.end == time {
                    plan.regions[plan.regions.count - 1].duration += step
                } else {
                    plan.regions.append(TimeRange(start: time, end: time + step))
                }
                plan.frames += 1
                let sample = time.flicks / sampleStep.flicks
                // The first frame of what it reads, of each change in what's
                // on screen (a clip shorter than half a second is still read)
                // and of each half second, and every frame of a transition:
                // the Threadbear launch video showed a screen through half a
                // second of a section card's wipe.
                let wanted = reading.everyFrame || previous == nil || previous?.instruction != instruction || previous?.sample != sample
                    || instruction.map { instructions[$0].stack.contains(where: \.isTransition) } ?? false
                    || keyframed.contains(time.frameIndex(at: rate))
                    || instruction.map { time + step >= instructions[$0].range.end && keyed($0) } ?? false
                if wanted { plan.times.append(time) }
                previous = (instruction, sample)
            }
        }
        return plan
    }

    /// True when all that can be seen at `time` is camera footage, with any
    /// of Tandem's own titles, captions, solids and adjustment layers over
    /// it: what the editor typed, or nothing to read. Anything else that
    /// shows (a screen recording, even as a picture in picture, B-roll, an
    /// image, a sticker, a graphic) is read. A camera clip covering the
    /// whole frame, opaque, hides what's under it: Mike's screen recording
    /// usually runs on under the camera while he talks to it full frame.
    /// A transition hides nothing, as either side can show through.
    static func showsOnlyCamera(
        _ instruction: PlannedInstruction, at time: Time, in project: Project, canvas: CGSize, format: String?, clips: [String: Clip]? = nil,
        pictures: [String: PlacedPicture]? = nil
    ) -> Bool {
        var camera = false
        // From the top track down, to the first picture that hides the rest.
        for node in instruction.stack.reversed() {
            var hidesTheRest = false
            for ref in node.layers {
                guard let clip = clips.map({ $0[ref.clipID] }) ?? project.clip(ref.clipID) else { return false }
                switch clip.content {
                case .media(let mediaID):
                    guard let item = project.media(mediaID), item.role == .camera, item.kind == .video else { return false }
                    camera = true
                    // As placed: no picture (a missing file, one that can't
                    // be decoded) or one with alpha hides nothing.
                    let placed = pictures.map { $0[clip.id] }
                    let drawn = placed.map { $0?.opaque == true } ?? true
                    if !node.isTransition, drawn, coversFrame(clip, item, at: time, canvas: canvas, format: format, size: placed??.size) { hidesTheRest = true }
                case .text, .solid, .adjustment:
                    continue
                case .graphic:
                    return false
                }
            }
            if hidesTheRest { break }
        }
        return camera
    }

    /// True when `clip` draws an opaque picture over the whole frame at
    /// `time`: no alpha, cutout, fade or crop, and no effect that moves
    /// pixels, placed to cover the canvas without turning.
    static func coversFrame(_ clip: Clip, _ item: MediaItem, at time: Time, canvas: CGSize, format: String?, size placedSize: CGSize? = nil) -> Bool {
        guard item.kind == .video, item.hasVideo, !item.hasAlpha,
              let size = placedSize ?? item.width.flatMap({ width in item.height.map { CGSize(width: width, height: $0) } }),
              size.width > 0, size.height > 0,
              let video = clip.resolvedVideo(at: time - clip.start, format: format),
              video.opacity >= 1, video.transform.scale > 0, video.cutout?.enabled != true,
              !(video.effects + item.look).contains(where: { $0.enabled && !boundedEffects.contains($0.type) }) else { return false }
        let placement = LayerMath.placement(source: size, canvas: canvas, transform: video.transform)
        guard abs(placement.b) < 1e-9, abs(placement.c) < 1e-9 else { return false }
        let drawn = LayerMath.cropRect(source: size, crop: video.crop).applying(placement)
        // Half a pixel short at an edge is rounding, and shows nothing.
        return drawn.insetBy(dx: -0.5, dy: -0.5).contains(CGRect(origin: .zero, size: canvas))
    }

    /// `folder` lets a still with alpha be looked at where text was read
    /// over it (`AlphaProbe`); without it, alpha is taken as see-through.
    /// `format` reads an alternate output format (a Short's 9:16 layout)
    /// in its own frame, through each clip's layout for it; the frames
    /// `read` returns must be rendered in that format too.
    ///
    /// `renderedEnd` is where the export ends (`FrameTextReader.renderedEnd`);
    /// pass it where there is one (`stretches(of:)`).
    ///
    /// Reading less than every frame, it reads every frame between two it
    /// read that show different private text, so each problem's edges are
    /// still to the frame.
    public static func run(
        project: Project, ranges: [TimeRange], folder: ProjectFolder?, format: String? = nil, renderedEnd: Time? = nil,
        pictures: [String: PlacedPicture]? = nil, reading: Reading = .everything, read: Reader
    ) async throws -> Findings {
        let probe = folder.map(AlphaProbe.init)
        // Planned as though every file macOS can't decode were converted,
        // as the render has them once they are: a plan leaving one out
        // drops the tail of a transition out of it, which the export
        // draws, and the frames there couldn't be traced to their clip.
        let renderPlan = RenderPlanner.plan(project, format: format, assets: AssumedConverted())
        let look = Look(probe: probe, format: format, plan: renderPlan)
        let step = project.settings.frameRate.frameDuration
        let plan = readPlan(project: project, ranges: ranges, format: format, renderPlan: renderPlan, renderedEnd: renderedEnd, reading: reading, pictures: pictures)
        func readAll(_ times: [Time]) async throws -> [(frame: ReadFrame, seen: Seen)] {
            guard !times.isEmpty else { return [] }
            let frames = try await read(times, true)
            guard frames.map(\.time).sorted() == times.sorted() else {
                throw RenderError.media("The privacy scan did not read every requested output frame. No clean result was recorded; retry the scan.")
            }
            if let failure = frames.first(where: { $0.recognitionError != nil }) {
                throw RenderError.media("Text recognition failed at \(failure.time): \(failure.recognitionError!). No clean privacy result was recorded.")
            }
            return frames.map { frame in
                var frameLook = look
                frameLook.unavailableClipIDs = frame.unavailableClipIDs
                frameLook.opaqueVideoClipIDs = frame.opaqueVideoClipIDs
                frameLook.visibleClipIDs = frame.visibleClipIDs
                frameLook.inputCoverage = frame.inputCoverage
                return (frame, see(frame, in: project, look: frameLook))
            }
        }
        var read = try await readAll(plan.times).sorted { $0.frame.time < $1.frame.time }
        var edgeFrames = 0
        if !reading.everyFrame {
            let edges = edgeTimes(plan: plan, seen: read.map(\.seen), step: step)
            edgeFrames = edges.count
            read = (read + (try await readAll(edges))).sorted { $0.frame.time < $1.frame.time }
        }
        let seen = read.map(\.seen)
        // Which region each frame read is in: a run of frames never
        // reaches across a stretch it skipped.
        let segments = seen.map { plan.region(of: $0.time) ?? 0 }
        var problems: [CheckProblem] = []
        var notes: [CheckProblem] = []

        for mediaID in Set(seen.flatMap { $0.spots.map(\.mediaID) }).sorted() {
            for run in runs(seen, segment: segments, where: { $0.spots.contains { $0.mediaID == mediaID } }) {
                let spots = run.flatMap { seen[$0].spots.filter { $0.mediaID == mediaID } }
                // To the frame each end: where the first one shows, and
                // the frame after the last one does.
                let first = seen[run.first!].time, last = seen[run.last!].time
                problems.append(problem(spots, mediaID: mediaID, range: TimeRange(start: first, end: last + step), project: project))
            }
        }

        // Lots of readable text, to look through whether or not anything
        // in it was flagged: the rules can't know a plan is internal.
        for mediaID in Set(seen.flatMap { $0.words.filter { $0.value >= readableWords }.keys }).sorted() {
            for run in runs(seen, segment: segments, where: { ($0.words[mediaID] ?? 0) >= readableWords }) {
                // From the frame after the last one read without it to the
                // next one read without it: the whole stretch it may show.
                let before = run.first! - 1, after = run.last! + 1
                let start = before >= 0 && segments[before] == segments[run.first!] ? seen[before].time + step : seen[run.first!].time
                let end = after < seen.count && segments[after] == segments[run.last!] ? seen[after].time : plan.regions[segments[run.last!]].end
                let most = run.map { seen[$0].words[mediaID] ?? 0 }.max() ?? 0
                let sample = run.compactMap { seen[$0].sample[mediaID] }.max { $0.count < $1.count } ?? ""
                let file = name(of: mediaID, in: project)
                notes.append(CheckProblem(
                    kind: .readableText, start: start, end: end,
                    message: "Readable text on \(file), up to \(most) words a frame (\"\(sample)\"). Look through it for anything private the scan can't know is: an internal plan, someone else's words, names.",
                    clipIDs: clipIDs(of: mediaID, in: TimeRange(start: start, end: end), project: project)
                ))
            }
        }
        return Findings(problems: problems.sorted { $0.start < $1.start }, notes: notes.sorted { $0.start < $1.start }, plan: plan, edgeFrames: edgeFrames)
    }

    /// The frames to read round what a sampled read found: every frame
    /// between two frames it read in a region whose private text came from
    /// different pictures (one showing an email and the next nothing), and
    /// on to the region's end after the last frame read there showing any.
    static func edgeTimes(plan: ReadPlan, seen: [Seen], step: Time) -> [Time] {
        var times: [Time] = []
        func between(_ from: Time, _ to: Time) {
            var time = from + step
            while time < to {
                times.append(time)
                time += step
            }
        }
        let sources = seen.map { Set($0.spots.map(\.mediaID)) }
        let regions = seen.map { plan.region(of: $0.time) }
        for index in seen.indices {
            guard let region = regions[index] else { continue }
            let next = index + 1 < seen.count && regions[index + 1] == region ? index + 1 : nil
            if let next {
                if sources[index] != sources[next] { between(seen[index].time, seen[next].time) }
            } else if !sources[index].isEmpty {
                between(seen[index].time, plan.regions[region].end)
            }
        }
        return times
    }

    /// Runs of consecutive frames, in the same stretch, that `match`.
    static func runs(_ seen: [Seen], segment: [Int], where match: (Seen) -> Bool) -> [[Int]] {
        var runs: [[Int]] = []
        var current: [Int] = []
        for index in seen.indices {
            if match(seen[index]), current.last.map({ $0 == index - 1 && segment[$0] == segment[index] }) ?? true {
                current.append(index)
            } else {
                if !current.isEmpty { runs.append(current) }
                current = match(seen[index]) ? [index] : []
            }
        }
        if !current.isEmpty { runs.append(current) }
        return runs
    }

    static func problem(_ spots: [Spot], mediaID: String, range: TimeRange, project: Project) -> CheckProblem {
        var byCategory: [(PrivateText.Category, [String])] = []
        for spot in spots {
            if let index = byCategory.firstIndex(where: { $0.0 == spot.category }) {
                if !byCategory[index].1.contains(spot.text) { byCategory[index].1.append(spot.text) }
            } else {
                byCategory.append((spot.category, [spot.text]))
            }
        }
        let found = byCategory.map { category, texts in
            let quoted = texts.prefix(3).map { "\"\($0)\"" }.joined(separator: ", ")
            return "\(category.label) (\(quoted)\(texts.count > 3 ? " and \(texts.count - 3) more" : ""))"
        }.joined(separator: "; ")
        // Round everything flagged, with a little room: the lines round it
        // are often as private, so look at a frame and widen it.
        let union = spots.map(\.rect).reduce(spots[0].rect) { $0.union($1) }.insetBy(dx: -0.01, dy: -0.01)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        let rect = Rect(x: union.minX, y: union.minY, width: union.width, height: union.height)
        let file = name(of: mediaID, in: project)
        let unknownSource = project.media(mediaID) == nil
        let duringTransition = project.videoTracks.contains { track in
            track.transitions.contains { transition in
                transition.window(on: track)?.overlaps(range) == true
            }
        }
        let fix: EditCommand? = duringTransition || unknownSource ? nil : .redact(range: range, rect: rect, mediaID: mediaID, style: .blur, name: "private text")
        let message = unknownSource
            ? "Private text in the rendered frame: \(found). Its source could not be identified; inspect this frame before exporting."
            : duringTransition
            ? "Private text during a transition involving \(file): \(found). Inspect every contributing picture; the mixed frame cannot identify a single source for an automatic redaction."
            : "Private text on \(file): \(found). Look at a frame, then hide it (the redact below covers what was flagged; widen it to anything private round it)."
        return CheckProblem(
            kind: .privateText, start: range.start, end: range.end,
            message: message,
            clipIDs: clipIDs(of: mediaID, in: range, project: project), fix: fix
        )
    }

    // MARK: - One frame

    /// The private spots on a frame, and the words each picture shows.
    static func see(_ frame: ReadFrame, in project: Project, look: Look = Look()) -> Seen {
        var seen = Seen(time: frame.time, spots: [], words: [:], sample: [:])
        let renderedTime = frame.renderedTime ?? frame.time
        var linesBy: [String: [(line: ReadLine, rect: CGRect)]] = [:]
        for line in frame.lines where line.confidence >= minimumConfidence {
            let candidates = sources(of: line.box, text: line.text, at: renderedTime, in: project, look: look)
            // Authored text cannot prove where OCR's glyphs came from: a
            // title's transparent padding can sit over private footage.
            // Keep recognised private-looking text for review either way.
            if candidates.isEmpty {
                linesBy["unattributed", default: []].append((line, line.box))
                for hit in PrivateText.hits(in: line.text) {
                    seen.spots.append(Spot(category: hit.category, text: hit.text, mediaID: "unattributed", rect: line.box))
                }
            }
            for source in candidates {
                linesBy[source.mediaID, default: []].append((line, source.rect))
                for hit in PrivateText.hits(in: line.text) {
                    seen.spots.append(Spot(category: hit.category, text: hit.text, mediaID: source.mediaID, rect: source.rect))
                }
            }
        }
        for box in frame.codes {
            let candidates = sources(of: box, text: nil, at: renderedTime, in: project, look: look)
            if candidates.isEmpty { seen.spots.append(Spot(category: .code, text: "QR code", mediaID: "unattributed", rect: box)) }
            for source in candidates {
                seen.spots.append(Spot(category: .code, text: "QR code", mediaID: source.mediaID, rect: source.rect))
            }
        }
        for (mediaID, lines) in linesBy {
            // A line and the one under it, read as one: a narrow card wraps
            // "Collect the keys at 12" above "Harbour Rise", and neither
            // line alone is an address. Only what the pair adds counts.
            let frame = look.canvas(project)
            let aspect = Double(frame.width) / Double(max(frame.height, 1))
            for (upper, lower) in wrapped(lines.map(\.line), aspect: aspect) {
                // Only what neither line has alone: "12 Bank" over "Road" is
                // a new address even though "Bank" alone was money.
                let alone = PrivateText.hits(in: upper.text) + PrivateText.hits(in: lower.text)
                for hit in PrivateText.hits(in: upper.text + " " + lower.text) where !alone.contains(hit) {
                    let rects = lines.filter { $0.line == upper || $0.line == lower }.map(\.rect)
                    seen.spots.append(Spot(category: hit.category, text: hit.text, mediaID: mediaID, rect: rects.dropFirst().reduce(rects[0]) { $0.union($1) }))
                }
            }
            seen.words[mediaID] = lines.reduce(0) { $0 + $1.line.text.split(separator: " ").count }
            seen.sample[mediaID] = String(lines.map(\.line.text).joined(separator: " / ").prefix(80))
            let named = names(in: lines.map(\.line.text))
            if named.count >= 3 {
                let rects = lines.filter { line in named.contains { line.line.text.contains($0) } }.map(\.rect)
                let rect = rects.dropFirst().reduce(rects.first ?? .zero) { $0.union($1) }
                seen.spots.append(Spot(category: .names, text: named.prefix(4).joined(separator: ", "), mediaID: mediaID, rect: rect))
            }
        }
        return seen
    }

    /// Pairs of lines where the second sits right under the first, starting
    /// about where it starts: one paragraph wrapped. `aspect` is the frame's
    /// width over its height, so the starts are compared in line heights
    /// whatever the frame's shape.
    static func wrapped(_ lines: [ReadLine], aspect: Double = 16.0 / 9) -> [(ReadLine, ReadLine)] {
        var pairs: [(ReadLine, ReadLine)] = []
        for upper in lines {
            let below = lines.filter { lower in
                let gap = lower.box.minY - upper.box.maxY
                return lower != upper && gap > -upper.box.height * 0.3 && gap < upper.box.height * 1.2
                    && abs(lower.box.minX - upper.box.minX) * aspect < max(upper.box.height, 0.01) * 2
            }
            if let lower = below.min(by: { $0.box.minY < $1.box.minY }) { pairs.append((upper, lower)) }
        }
        return pairs
    }

    /// The people's names in some lines, each once.
    static func names(in lines: [String]) -> [String] {
        // Each line a sentence of its own: joined by line breaks, the tagger
        // reads a column of names as one run of words and finds none.
        let text = lines.joined(separator: ". ")
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        var found: [String] = []
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .nameType, options: [.omitWhitespace, .omitPunctuation, .joinNames]) { tag, range in
            let name = String(text[range])
            // A full name, not a lone word that might be a product.
            if tag == .personalName, name.contains(" "), !found.contains(name) { found.append(name) }
            return true
        }
        return found
    }

    static func authored(_ clip: Clip, content: TextContent, text: String, box: CGRect, at time: Time, canvas: CGSize, format: String?) -> Bool {
        let resolved = ResolvedText(content)
        guard resolved.text.caseInsensitiveCompare(text) == .orderedSame,
              resolved.style.color.a >= 0.999,
              var video = clip.resolvedVideo(at: time - clip.start, format: format), video.effects.isEmpty else { return false }
        let state = TextAnimationState.at(time - clip.start, clipDuration: clip.duration, text: resolved)
        guard state.opacity * video.opacity >= 0.999, state.visibleFraction >= 1,
              let image = FrameComposer.textImage(resolved, clipTime: time - clip.start, state: state, renderScale: 1, staticScale: clip.video?.transform.scale ?? 1, canvas: canvas) else { return false }
        if clip.video == nil, let position = resolved.position { video.transform.position = position }
        video.transform.scale *= state.scale
        video.transform.position.y += state.offsetY
        let placed = LayerMath.placement(source: image.extent.size, canvas: canvas, transform: video.transform, fitToCanvas: false)
        let bounds = LayerMath.cropRect(source: image.extent.size, crop: video.crop)
        let readBox = CGRect(x: box.minX * canvas.width, y: box.minY * canvas.height, width: box.width * canvas.width, height: box.height * canvas.height)
        guard !bounds.isEmpty, abs(placed.a * placed.d - placed.b * placed.c) > 1e-9 else { return false }
        let inverse = placed.inverted()
        return [CGPoint(x: readBox.minX, y: readBox.minY), CGPoint(x: readBox.maxX, y: readBox.minY),
                CGPoint(x: readBox.minX, y: readBox.maxY), CGPoint(x: readBox.maxX, y: readBox.maxY)]
            .allSatisfy { bounds.insetBy(dx: -2, dy: -2).contains($0.applying(inverse)) }
    }

    // Built-in grades keep coordinates and alpha; the crop-clamped utility
    // filters keep an opaque picture opaque, but can mix a still's alpha.
    static let grades: Set<String> = ["colorAdjust", "hsl", "colorWheels", "vignette", "sharpen", "lut"]
    static let boundedEffects = grades.union(["blur", "pixelate"])

    /// Effects can supply glyphs outside an ordinary layer rectangle. Use
    /// the renderer's shadow extent; other unknown coverage stays uncertain.
    static func possibleBounds(_ bounds: CGRect, effects: [Effect], canvas: CGSize) -> CGRect? {
        guard !bounds.isEmpty else { return bounds }
        var result = bounds
        for effect in effects where effect.enabled && !boundedEffects.contains(effect.type) {
            guard effect.type == "dropShadow", let definition = EffectRegistry.standard.definition(effect.type) else { return nil }
            let params = definition.resolvedParams(effect)
            let unit = LayerMath.pixelScale(canvas: canvas)
            let input = CIImage(color: .white).cropped(to: bounds)
            let shadow = EffectRenderer.dropShadow(input, distance: CGFloat(params["distance"]?.number ?? 0) * unit,
                angle: params["angle"]?.number ?? 135, blur: CGFloat(params["blur"]?.number ?? 0) * unit,
                opacity: (params["opacity"]?.number ?? 0) / 100, color: .black).extent
            guard !shadow.isInfinite, !shadow.isNull else { return nil }
            // Symmetric margins cover both Core Image and top-left axes.
            let margin = [0, bounds.minX - shadow.minX, shadow.maxX - bounds.maxX, bounds.minY - shadow.minY, shadow.maxY - bounds.maxY].max()!
            result = result.insetBy(dx: -margin, dy: -margin)
        }
        return result
    }

    static func titleOverlaps(_ clip: Clip, content: TextContent, box: CGRect, at time: Time, canvas: CGSize, format: String?) -> Bool {
        let text = ResolvedText(content)
        let state = TextAnimationState.at(time - clip.start, clipDuration: clip.duration, text: text)
        let visibleInk = text.style.color.a > 0 || (text.style.hasOutline && (text.style.strokeColor?.a ?? 0) > 0)
            || (text.style.backgroundColor?.a ?? 0) > 0 || (text.highlightColor?.a ?? 0) > 0 || (text.firstLineColor?.a ?? 0) > 0
        guard var video = clip.resolvedVideo(at: time - clip.start, format: format),
              state.opacity * video.opacity > 0, visibleInk, state.visibleFraction > 0,
              let image = FrameComposer.textImage(text, clipTime: time - clip.start, state: state, renderScale: 1, staticScale: clip.video?.transform.scale ?? 1, canvas: canvas) else { return false }
        let crop = LayerMath.cropRect(source: image.extent.size, crop: video.crop)
        guard !crop.isEmpty else { return false }
        if clip.video == nil, let position = text.position { video.transform.position = position }
        video.transform.scale *= state.scale
        video.transform.position.y += state.offsetY
        let placement = LayerMath.placement(source: image.extent.size, canvas: canvas, transform: video.transform, fitToCanvas: false)
        guard let visible = possibleBounds(crop.applying(placement), effects: video.effects, canvas: canvas) else { return true }
        let pixels = CGRect(x: box.minX * canvas.width, y: box.minY * canvas.height, width: box.width * canvas.width, height: box.height * canvas.height)
        return !visible.isEmpty && visible.intersects(pixels)
    }

    /// During a mix, OCR alone cannot name which contributor supplied a
    /// glyph. Retain all plausible contributors, including extended handles,
    /// and don't offer a source-specific automatic fix for the mixed frame.
    static func sources(of box: CGRect, text: String?, at time: Time, in p: Project, look: Look) -> [(mediaID: String, rect: CGRect)] {
        let plan = look.plan ?? RenderPlanner.plan(p, format: look.format, assets: nil)
        guard let instruction = plan.instructions.first(where: { $0.range.contains(time) }),
              instruction.stack.contains(where: { if case .transition = $0 { return true }; return false }) else {
            return source(of: box, text: text, at: time, in: p, look: look).map { [$0] } ?? []
        }
        let canvas = look.canvas(p)
        let pixels = CGRect(x: box.minX * canvas.width, y: box.minY * canvas.height, width: box.width * canvas.width, height: box.height * canvas.height)
        func layers(_ node: StackNode, outer: CGAffineTransform = .identity) -> [(LayerRef, CGAffineTransform)] {
            switch node {
            case .layer(let ref): return [(ref, outer)]
            case .transition(let ref, let from, let to):
                let progress = min(1, max(0, (time - ref.window.start).seconds / max(1e-9, ref.window.duration.seconds)))
                let type = ref.transition.type
                let offsets = TransitionRenderer.offsets(type, direction: ref.transition.direction, progress: progress)
                func side(_ node: StackNode?, incoming: Bool) -> [(LayerRef, CGAffineTransform)] {
                    guard let node else { return [] }
                    if type == .dissolve, incoming ? progress <= 0 : progress >= 1 { return [] }
                    if type == .fadeToBlack || type == .fadeFromBlack {
                        let levels = TransitionRenderer.dipLevels(progress: progress, hasFrom: from != nil, hasTo: to != nil)
                        if (incoming ? levels.to : levels.from) <= 0 { return [] }
                    }
                    var motion = CGAffineTransform.identity
                    if type == .push || type == .slide || type == .cutSlide {
                        let offset = incoming ? offsets.to : offsets.from
                        motion = CGAffineTransform(translationX: offset.dx * canvas.width, y: offset.dy * canvas.height)
                    } else if type == .zoom {
                        let e = TransitionRenderer.eased(type, progress)
                        let scale = CGFloat(incoming ? 2 - e : 1 + e)
                        motion = CGAffineTransform(translationX: -canvas.width / 2, y: -canvas.height / 2)
                            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                            .concatenating(CGAffineTransform(translationX: canvas.width / 2, y: canvas.height / 2))
                    }
                    return layers(node, outer: motion.concatenating(outer))
                }
                return side(from, incoming: false) + side(to, incoming: true)
            }
        }
        var found: [(mediaID: String, rect: CGRect)] = []
        for node in instruction.stack {
            for (ref, motion) in layers(node) {
                guard !look.unavailableClipIDs.contains(ref.clipID), let clip = p.clip(ref.clipID), let id = clip.mediaID,
                      let item = p.media(id), let width = item.width, let height = item.height,
                      let video = clip.resolvedVideo(at: time - clip.start, format: look.format), video.opacity > 0 else { continue }
                let size = CGSize(width: width, height: height)
                let placement = LayerMath.placement(source: size, canvas: canvas, transform: video.transform).concatenating(motion)
                guard abs(placement.a * placement.d - placement.b * placement.c) > 1e-9 else { continue }
                let mapped = pixels.applying(placement.inverted()).intersection(LayerMath.cropRect(source: size, crop: video.crop))
                guard !mapped.isNull, !mapped.isEmpty else { continue }
                let region = CGRect(x: mapped.minX / size.width, y: mapped.minY / size.height, width: mapped.width / size.width, height: mapped.height / size.height)
                found.append((id, region))
            }
        }
        return found
    }

    /// The picture a box of text read on the frame at `time` is part of: the
    /// file on top there (under any frame with alpha round it), and where
    /// in its frame the box is. Nil for a title or caption Tandem draws
    /// (Mike wrote those), or a box over nothing.
    static func source(of box: CGRect, text: String?, at time: Time, in project: Project, look: Look = Look()) -> (mediaID: String, rect: CGRect)? {
        attribution(of: box, text: text, at: time, in: project, look: look).source
    }

    /// A title only exempts OCR when no higher contributor can supply the
    /// glyphs. A picture whose bounds are unknown is uncertainty, never
    /// evidence that the title below it was visible.
    static func attribution(of box: CGRect, text: String?, at time: Time, in project: Project, look: Look) -> (source: (mediaID: String, rect: CGRect)?, authored: Bool) {
        let canvas = look.canvas(project)
        func overlaps(_ video: VideoProperties) -> Bool {
            guard video.opacity > 0 else { return false }
            let placement = LayerMath.placement(source: canvas, canvas: canvas, transform: video.transform)
            let base = LayerMath.cropRect(source: canvas, crop: video.crop).applying(placement)
            guard let shown = possibleBounds(base, effects: video.effects, canvas: canvas) else { return true }
            let pixels = CGRect(x: box.minX * canvas.width, y: box.minY * canvas.height, width: box.width * canvas.width, height: box.height * canvas.height)
            return !shown.isEmpty && shown.intersects(pixels)
        }
        // A picture with alpha over the text (a phone frame round a phone
        // recording, a camera cut out over the screen) is usually
        // see-through there: the text is in what's
        // under it, if anything is.
        var seeThrough: (mediaID: String, rect: CGRect)?
        let plan = look.plan ?? RenderPlanner.plan(project, format: look.format, assets: nil)
        let layers = plan.instructions.first { $0.range.contains(time) }?.stack.flatMap(\.layers) ?? []
        for ref in layers.reversed() {
            guard !look.unavailableClipIDs.contains(ref.clipID), project.videoTracks.indices.contains(ref.trackIndex), let clip = project.clip(ref.clipID) else { continue }
            let track = project.videoTracks[ref.trackIndex]
            switch clip.content {
            case .text(let content):
                // A caption or a title: its own words are Mike's. Only a
                // line that's part of its text, so a caption reading "email"
                // doesn't hide "Email: someone@example.com" elsewhere.
                if let text, authored(clip, content: content, text: text, box: box, at: time, canvas: canvas, format: look.format) {
                    return (nil, seeThrough == nil)
                }
                if titleOverlaps(clip, content: content, box: box, at: time, canvas: canvas, format: look.format) { return (nil, false) }
            case .graphic(let graphic):
                // Generated graphics can obscure a lower title. Without
                // pixel attribution, retain the OCR as unattributed text.
                if BuiltInGraphics.renders(graphic.template), let video = clip.resolvedVideo(at: time - clip.start, format: look.format), overlaps(video) { return (nil, false) }
            case .solid(let color):
                if color.a > 0, let video = clip.resolvedVideo(at: time - clip.start, format: look.format), overlaps(video) { return (nil, false) }
            case .adjustment:
                // Grades preserve source coordinates. Spatial/custom filters
                // can move glyphs even though they supply no separate image.
                if let video = clip.resolvedVideo(at: time - clip.start, format: look.format), video.opacity > 0,
                   video.effects.contains(where: { $0.enabled && !grades.contains($0.type) }) { return (nil, false) }
                continue
            case .media(let mediaID):
                // Read through a blur, it isn't readable; and the copy under
                // it is the same file anyway. A privacy copy with its blur
                // off isn't drawn.
                guard !track.isSwitchedOffRedaction(clip), let item = project.media(mediaID), item.hasVideo || item.kind == .image else { continue }
                let measured = look.inputCoverage.first { $0.box == box }?.clips[clip.id]
                if let measured {
                    switch measured.opacity {
                    case .transparent: continue
                    case .opaque:
                        guard measured.coordinatesKnown, seeThrough == nil else { return (nil, false) }
                    case .mixed:
                        guard measured.coordinatesKnown else { return (nil, false) }
                    case .unknown: return (nil, false)
                    }
                }
                // The format's own layout where it has one (a Short's top window).
                guard let video = clip.resolvedVideo(at: time - clip.start, format: look.format), video.opacity > 0 else { continue }
                let available: Bool? = measured == nil && item.kind == .image ? look.probe?.imageAvailable(item) : true
                if available == false { continue }
                guard let width = item.width, let height = item.height, width > 0, height > 0 else { return (nil, false) }
                let display = CGSize(width: width, height: height)
                let placement = LayerMath.placement(source: display, canvas: canvas, transform: video.transform)
                let shown = LayerMath.cropRect(source: display, crop: video.crop)
                guard shown.width > 0, shown.height > 0, abs(placement.a * placement.d - placement.b * placement.c) > 1e-9 else { continue }
                let pixels = CGRect(x: box.minX * canvas.width, y: box.minY * canvas.height, width: box.width * canvas.width, height: box.height * canvas.height)
                let effects = video.effects + item.look
                let altered = effects.contains { $0.enabled && !boundedEffects.contains($0.type) }
                if altered {
                    guard let possible = possibleBounds(shown.applying(placement), effects: effects, canvas: canvas) else { return (nil, false) }
                    if possible.intersects(pixels) { return (nil, false) }
                }
                let inFile = pixels.applying(placement.inverted()).intersection(shown)
                guard !inFile.isNull, !inFile.isEmpty else {
                    // Resampling can contribute outside the geometric crop.
                    // Actual overlapping pixels prevent a lower-source guess.
                    if measured != nil { return (nil, false) }
                    continue
                }
                if available == nil || !look.visibleClipIDs.contains(clip.id) { return (nil, false) }
                let found = (mediaID, CGRect(x: inFile.minX / display.width, y: inFile.minY / display.height, width: inFile.width / display.width, height: inFile.height / display.height))
                let inverse = placement.inverted()
                let radius = FramePrivacyEvidence.samplingRadius
                let opaqueInterior = shown.insetBy(dx: radius, dy: radius)
                let entireLine = !opaqueInterior.isEmpty && [CGPoint(x: pixels.minX, y: pixels.minY), CGPoint(x: pixels.maxX, y: pixels.minY),
                                  CGPoint(x: pixels.minX, y: pixels.maxY), CGPoint(x: pixels.maxX, y: pixels.maxY)]
                    .allSatisfy { opaqueInterior.contains($0.applying(inverse)) }
                if measured?.opacity == .opaque {
                    return (entireLine ? found : nil, false)
                }
                if measured?.opacity == .mixed {
                    // A known opaque format through our bounded Lanczos
                    // sampler also proves its interior independently of
                    // floating-point alpha roundoff. Never apply a numeric
                    // tolerance to an alpha video or a translucent layer.
                    let interiorProven = item.kind != .image && !item.hasAlpha
                        && look.opaqueVideoClipIDs.contains(clip.id) && video.opacity == 1
                        && video.cutout?.enabled != true && !altered
                    return (interiorProven && entireLine && seeThrough == nil ? found : nil, false)
                }
                // A camera cut out over the screen is see-through round the
                // person, like a frame with alpha.
                if item.kind == .image || item.hasAlpha || !look.opaqueVideoClipIDs.contains(clip.id) || video.cutout?.enabled == true || video.opacity < 1 || altered {
                    // A still is looked at where the text is: an opaque card
                    // with alpha round it holds its own text.
                    if video.opacity >= 1, video.cutout?.enabled != true, !effects.contains(where: { $0.enabled && !grades.contains($0.type) }) {
                        let support = found.1.insetBy(dx: -radius / display.width, dy: -radius / display.height)
                        switch look.probe?.coverage(item, in: support) {
                        case .transparent: continue
                        case .opaque: return (entireLine && seeThrough == nil ? found : nil, false)
                        default: break
                        }
                    }
                    if seeThrough == nil { seeThrough = found }
                    continue
                }
                return (entireLine && seeThrough == nil ? found : nil, false)
            }
        }
        return (nil, false)
    }

    static func name(of mediaID: String, in project: Project) -> String {
        project.media(mediaID).map { URL(fileURLWithPath: $0.path).lastPathComponent } ?? mediaID
    }

    /// The clips of `mediaID` there, not the privacy copies over them.
    static func clipIDs(of mediaID: String, in range: TimeRange, project: Project) -> [String] {
        project.videoTracks.flatMap(\.clips).filter { !$0.isRedaction && $0.mediaID == mediaID && $0.range.overlaps(range) }.map(\.id)
    }
}

/// How a frame is looked at: in which output format (nil for the main
/// one), and with what to read a still's alpha.
struct Look {
    var probe: AlphaProbe?
    var format: String?
    var plan: RenderPlan?
    var unavailableClipIDs: Set<String> = []
    var opaqueVideoClipIDs: Set<String>
    var visibleClipIDs: Set<String>
    var inputCoverage: [FramePrivacyEvidence.Region] = []

    init(probe: AlphaProbe? = nil, format: String? = nil, plan: RenderPlan? = nil, opaqueVideoClipIDs: Set<String> = [], visibleClipIDs: Set<String> = []) {
        self.probe = probe
        self.format = format
        self.plan = plan
        self.opaqueVideoClipIDs = opaqueVideoClipIDs
        self.visibleClipIDs = visibleClipIDs
    }

    /// The frame the text was read in: the format's, or the project's.
    func canvas(_ project: Project) -> CGSize {
        if let format, let alt = project.settings.alternateFormats.first(where: { $0.id == format }) {
            return CGSize(width: alt.width, height: alt.height)
        }
        return CGSize(width: project.settings.width, height: project.settings.height)
    }
}

/// Whether a still with alpha covers the complete OCR region, read once
/// (`PrivacyCheck.source`). Nil for a video with alpha, which isn't read.
final class AlphaProbe: @unchecked Sendable {
    enum Coverage { case opaque, transparent, mixed }
    let folder: ProjectFolder
    private let lock = NSLock()
    private var images: [String: CGImage?] = [:]
    private var available: [String: Bool] = [:]

    init(folder: ProjectFolder) { self.folder = folder }

    func imageAvailable(_ item: MediaItem) -> Bool {
        lock.withLock {
            if let cached = available[item.id] { return cached }
            let found = ImageCache.shared.image(at: folder.url(for: item)) != nil
            available[item.id] = found
            return found
        }
    }

    /// `rect` is in fractions of the picture from its top left. A centre
    /// pixel cannot establish which picture supplied the rest of a line.
    func coverage(_ item: MediaItem, in rect: CGRect) -> Coverage? {
        guard item.kind == .image else { return nil }
        let image: CGImage? = lock.withLock {
            if let cached = images[item.id] { return cached }
            let url = folder.url(for: item)
            // Turned the way it's shown (EXIF orientation), as the render
            // draws it: a phone photo is stored on its side.
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let raw = CGImageSourceCreateImageAtIndex(source, 0, nil), raw.bitsPerComponent <= 8,
                  max(raw.width, raw.height) <= 4096 else {
                images[item.id] = .some(nil)
                return nil
            }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(raw.width, raw.height)
            ]
            let loaded = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            images[item.id] = .some(loaded)
            return loaded
        }
        guard let image else { return nil }
        let pixels = CGRect(x: rect.minX * CGFloat(image.width), y: rect.minY * CGFloat(image.height),
                            width: rect.width * CGFloat(image.width), height: rect.height * CGFloat(image.height)).integral
            .intersection(CGRect(x: 0, y: 0, width: CGFloat(image.width), height: CGFloat(image.height)))
        guard !pixels.isEmpty, let crop = image.cropping(to: pixels) else { return nil }
        let width = crop.width, height = crop.height
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .none
            context.draw(crop, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
            return true
        }
        guard drawn else { return nil }
        let alpha = stride(from: 3, to: rgba.count, by: 4)
        if alpha.allSatisfy({ rgba[$0] == 255 }) { return .opaque }
        if alpha.allSatisfy({ rgba[$0] == 0 }) { return .transparent }
        return .mixed
    }
}

/// Stands in for analysis that has converted every file macOS can't decode
/// and made nothing else, to plan where a render's pictures can reach.
struct AssumedConverted: RenderAssets {
    func proxyURL(for item: MediaItem) -> URL? { nil }
    func matteURL(for item: MediaItem) -> URL? { nil }
    func isolatedVoiceURL(for item: MediaItem) -> URL? { nil }
    func loudness(for item: MediaItem) -> Loudness? { nil }
    func convertedURL(for item: MediaItem) -> URL? { URL(fileURLWithPath: "/dev/null") }
}
