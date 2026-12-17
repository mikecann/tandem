import AVFoundation
import CoreVideo
import Foundation
import TandemCore

/// Reads every frame of stretches of the timeline, composed small, and
/// measures each for `tandem check` (`QualityCheck`): a grid of tiles over
/// the frame, each tile's colour and how evenly lit it is.
///
/// It reads the composition the way an export does (sequentially, through
/// AVFoundation's reader), at a few hundred pixels wide and from proxies
/// where they're ready, so a minute of 4K timeline scans in seconds. Its
/// reader threads and compositor run at utility priority, so the reading
/// gives way to Mike's own work.
public enum FrameScanner {
    /// Tiles across the frame; rows keep them about square (18 for 16:9).
    static let columns = 32
    /// Stretches are read in pieces this long, on the same grid as the
    /// check's cache (`QualityCheck.pieces`), several at once: one reader
    /// decodes and composes a frame at a time, which leaves the media engine
    /// and the GPU idle much of the time. A piece starts from the keyframe
    /// before it, a fraction of a second of proxy.
    public static let pieceLength = Time(seconds: 10)
    /// How far before a piece a reader starts when the timeline has HDR
    /// video, the frames before the piece read and thrown away.
    /// AVFoundation's HDR to SDR conversion settles over a reader's first
    /// frames: on the workbench short (an iPhone's HLG take, 19 Nov 2026) a
    /// fresh reader's first frame came out a tenth brighter than the same
    /// frame read straight through, and once for most of a second, so every
    /// piece's first frame (10 s, 1:00, 1:30...) showed as a flicker. Half a
    /// second in, 2 of 18 pieces still differed; a second in, none, frame
    /// for frame the same as reading the timeline from the start as an
    /// export does.
    static let hdrLeadIn = Time(seconds: 1)
    /// How many pieces are read at once.
    static var readers: Int { max(2, min(4, ProcessInfo.processInfo.activeProcessorCount / 3)) }
    /// How long a reader may go without a frame before the scan gives up. A
    /// frame takes a fraction of a second at this size, a slow first one a
    /// few seconds, and a stalled AVFoundation reader never comes back: with
    /// nothing watching, `tandem check` sat silent until something killed it.
    static let stallLimit: TimeInterval = 60

    /// Every frame of `ranges`, rendered `width` wide and measured. With
    /// `scanlines`, each frame's lines are measured too (in
    /// `QualityCheck.scanlineBands` bands), to tell a scroll from a new page.
    public static func scan(_ context: RenderContext, ranges: [TimeRange], width: Int = 384, scanlines: Bool = false) async throws -> [FrameStats] {
        var context = context
        let canvas = context.renderSize
        let height = Int((Double(width) * canvas.height / max(canvas.width, 1)).rounded())
        context.sizeOverride = CGSize(width: width, height: max(2, height))
        let (ready, _) = await ConvertedMedia.prepare(context)
        let built = try await CompositionAssembler.build(ready)
        let tracks = try await built.composition.loadTracks(withMediaType: .video)
        guard !tracks.isEmpty else { return [] }
        // The frames an export of it has (`RenderPlanner.framesEnd`).
        let timeline = TimeRange(start: .zero, end: RenderPlanner.framesEnd(of: built.duration))
        // From the frame showing at each range's start, as the export and
        // the privacy check read: a range inside one frame (1.010 to
        // 1.025 s at 30 fps) measured nothing.
        let rate = ready.project.settings.frameRate
        let wanted = ranges.map { TimeRange(start: Time.frames(max(.zero, $0.start).frameIndex(at: rate), at: rate), end: $0.end) }
            .compactMap { $0.intersection(timeline) }.filter { $0.duration > .zero }
        let pieces = QualityCheck.pieces(of: wanted, every: pieceLength)
        let leadIn = await hasHDR(built.composition, decoded: decodedFiles(built)) ? hdrLeadIn : .zero
        let source = Unchecked((built: built, tracks: tracks))
        return try await inParallel(pieces, limit: readers) { piece in
            try Task.checkCancellation()
            return try await read(source.value.built, tracks: source.value.tracks, range: piece, scanlines: scanlines, leadIn: leadIn)
        }
    }

    /// Whether any video the composition plays is tagged HLG or PQ
    /// (`hdrLeadIn`). By its tag, not `containsHDRVideo`: that also wants 10
    /// bits, and a proxy of an HDR take is 8-bit HEVC still tagged HLG,
    /// which AVFoundation converts to SDR the same way.
    /// `decoded`: files the compositor decodes itself (`decodedFiles`).
    static func hasHDR(_ composition: AVComposition, decoded: [URL] = []) async -> Bool {
        var urls = Set(decoded)
        for track in composition.tracks(withMediaType: .video) {
            for segment in track.segments where !segment.isEmpty {
                if let url = segment.sourceURL { urls.insert(url) }
            }
        }
        let hdr: Set<String> = [
            kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String,
            kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String
        ]
        for url in urls {
            for track in (try? await AVURLAsset(url: url).loadTracks(withMediaType: .video)) ?? [] {
                for format in (try? await track.load(.formatDescriptions)) ?? [] {
                    if let transfer = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String,
                       hdr.contains(transfer) { return true }
                }
            }
        }
        return false
    }

    /// The files behind stretches the compositor decodes itself, which
    /// aren't on the composition's tracks: freeze frames, and leading
    /// frames AVFoundation can't seek to.
    static func decodedFiles(_ built: BuiltComposition) -> [URL] {
        guard let scene = built.videoComposition.instructions.lazy.compactMap({ $0 as? TandemInstruction }).first?.scene else { return [] }
        return scene.clips.values.flatMap { clip in
            [clip.pictureRecovery == nil ? nil : clip.picture?.url, clip.matteRecovery == nil ? nil : clip.matte?.url].compactMap { $0 }
        }
    }

    /// `body` over each of `pieces`, `limit` at a time, joined in order.
    static func inParallel<T: Sendable>(_ pieces: [TimeRange], limit: Int, _ body: @escaping @Sendable (TimeRange) async throws -> [T]) async throws -> [T] {
        try await withThrowingTaskGroup(of: (Int, [T]).self) { group in
            var results = [[T]](repeating: [], count: pieces.count)
            var next = 0
            while next < min(max(1, limit), pieces.count) {
                let index = next
                group.addTask { (index, try await body(pieces[index])) }
                next += 1
            }
            while let (index, result) = try await group.next() {
                results[index] = result
                if next < pieces.count {
                    let more = next
                    group.addTask { (more, try await body(pieces[more])) }
                    next += 1
                }
            }
            return results.flatMap { $0 }
        }
    }

    /// Readers run at utility priority, like the compositor they read
    /// through (`TandemUtilityCompositor`).
    static let readerQoS: DispatchQoS.QoSClass = .utility

    /// The composition a scan reads: the built one through the scan's own
    /// compositor.
    static func scanComposition(_ built: BuiltComposition) -> AVVideoComposition {
        built.videoComposition.drawn(by: TandemUtilityCompositor.self)
    }

    /// Reads one stretch on a thread of its own: the reader blocks. It
    /// starts `leadIn` before the stretch (`hdrLeadIn`). `from` overrides
    /// where reading starts, for a test to make a reader stall.
    static func read(_ built: BuiltComposition, tracks: [AVAssetTrack], range: TimeRange, scanlines: Bool, leadIn: Time = .zero, stallLimit: TimeInterval = FrameScanner.stallLimit, from: Time? = nil) async throws -> [FrameStats] {
        let source = Unchecked((built: built, tracks: tracks))
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: readerQoS).async {
                do {
                    continuation.resume(returning: try readNow(source.value.built, tracks: source.value.tracks, range: range, scanlines: scanlines, leadIn: leadIn, stallLimit: stallLimit, from: from))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func readNow(_ built: BuiltComposition, tracks: [AVAssetTrack], range: TimeRange, scanlines: Bool, leadIn: Time, stallLimit: TimeInterval, from start: Time?) throws -> [FrameStats] {
        let reader = try AVAssetReader(asset: built.composition)
        // As an export does: frames that can't be decoded from a seek are
        // read from their keyframe, and those before the range dropped. And
        // from one of the project's frames (`ExportPipeline.onFrame`): a
        // reader's frames step on from where it starts, and a piece from
        // 10 s at 29.97 fps read the timeline 10 ms before each of its
        // frames, so other pictures than an export's, and one too many
        // before the end.
        let step = Time(cmTime: built.videoComposition.frameDuration)
        let from = start ?? ExportPipeline.onFrame(
            ExportPipeline.readStart(ExportPipeline.onFrame(max(.zero, range.start - leadIn), step: step), composition: built.composition, instructions: built.videoComposition.instructions),
            step: step
        )
        reader.timeRange = CMTimeRange(start: from.cmTime, end: range.end.cmTime)
        let output = AVAssetReaderVideoCompositionOutput(videoTracks: tracks, videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        output.videoComposition = scanComposition(built)
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? RenderError.export("couldn't start reading the timeline") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        // copyNextSampleBuffer blocks with no timeout of its own, and
        // cancelling the reader is what makes it return.
        let held = Unchecked(reader)
        let watch = StallWatch(limit: stallLimit) { held.value.cancelReading() }
        defer { watch.stop() }
        var stats: [FrameStats] = []
        while let sample = output.copyNextSampleBuffer() {
            watch.noteProgress()
            let time = Time(cmTime: CMSampleBufferGetPresentationTimeStamp(sample))
            guard time >= range.start, let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
            stats.append(measure(pixels, at: time, scanlines: scanlines))
        }
        if watch.stalled {
            throw RenderError.media(
                "AVFoundation stopped handing over frames while reading \(range.start) to \(range.end): nothing for \(Int(stallLimit)) s, so I gave up on it. "
                    + "`tandem frames` still shows that stretch, and `tandem check --quick` checks what doesn't need frames."
            )
        }
        if reader.status == .failed { throw reader.error ?? RenderError.export("reading the timeline failed") }
        return stats
    }

    /// A BGRA frame's tile grid, and its scanlines when asked for.
    static func measure(_ pixels: CVPixelBuffer, at time: Time, scanlines: Bool = false) -> FrameStats {
        let (grid, lines) = tiles(of: pixels, scanlines: scanlines)
        return FrameStats(time: time, tiles: grid, columns: columns, scanlines: lines)
    }

    /// The tile grid over a BGRA frame, and with `scanlines` the mean luma
    /// of each line in `QualityCheck.scanlineBands` bands across it, band by
    /// band.
    static func tiles(of pixels: CVPixelBuffer, scanlines: Bool = false) -> (tiles: [FrameStats.Tile], scanlines: [UInt8]) {
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        let width = CVPixelBufferGetWidth(pixels)
        let height = CVPixelBufferGetHeight(pixels)
        let rowBytes = CVPixelBufferGetBytesPerRow(pixels)
        guard width > 0, height > 0, let base = CVPixelBufferGetBaseAddress(pixels) else { return ([], []) }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let columns = Self.columns
        let rows = max(1, Int((Double(columns) * Double(height) / Double(width)).rounded()))
        let bands = scanlines ? QualityCheck.scanlineBands : 0
        var red = [UInt32](repeating: 0, count: columns * rows)
        var green = red
        var blue = red
        var luma = red
        var lumaSquared = [UInt64](repeating: 0, count: columns * rows)
        var count = red
        var lines = [UInt32](repeating: 0, count: bands * height)
        var lineCounts = [UInt32](repeating: 0, count: bands * height)
        // Which tile column, and which band's lines, each x falls in.
        let tileColumn = (0..<width).map { $0 * columns / width }
        let bandStart = bands > 0 ? (0..<width).map { $0 * bands / width * height } : []
        for y in 0..<height {
            let row = bytes + y * rowBytes
            let tileRow = y * rows / height * columns
            for x in 0..<width {
                let pixel = row + x * 4
                let b = UInt32(pixel[0]), g = UInt32(pixel[1]), r = UInt32(pixel[2])
                // Rec. 709 weights in 256ths.
                let l = (54 * r + 183 * g + 19 * b) >> 8
                let tile = tileRow + tileColumn[x]
                red[tile] += r
                green[tile] += g
                blue[tile] += b
                luma[tile] += l
                lumaSquared[tile] += UInt64(l * l)
                count[tile] += 1
                if bands > 0 {
                    let line = bandStart[x] + y
                    lines[line] += l
                    lineCounts[line] += 1
                }
            }
        }
        let grid = (0..<(columns * rows)).map { tile in
            let n = Double(max(count[tile], 1))
            let mean = Double(luma[tile]) / n
            let variance = max(0, Double(lumaSquared[tile]) / n - mean * mean)
            return FrameStats.Tile(
                red: Double(red[tile]) / n / 255, green: Double(green[tile]) / n / 255, blue: Double(blue[tile]) / n / 255,
                spread: variance.squareRoot() / 255
            )
        }
        let profile = lines.indices.map { UInt8(clamping: lines[$0] / max(lineCounts[$0], 1)) }
        return (grid, profile)
    }
}

/// Calls `onStall` once if `noteProgress` isn't called for `limit` seconds,
/// for a blocking read that has no timeout of its own. Time inside
/// `paused(_:)` doesn't count, and the wait starts again after it.
final class StallWatch: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: TimeInterval
    private let onStall: @Sendable () -> Void
    private let timer: any DispatchSourceTimer
    private var last = Date()
    private var fired = false
    private var pauses = 0

    init(limit: TimeInterval, onStall: @escaping @Sendable () -> Void) {
        self.limit = limit
        self.onStall = onStall
        timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        let every = max(limit / 4, 0.01)
        timer.schedule(deadline: .now() + every, repeating: every)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
    }

    deinit { timer.cancel() }

    var stalled: Bool { lock.withLock { fired } }

    func noteProgress() { lock.withLock { last = Date() } }

    /// Runs `body` without counting its time against the reader: work of
    /// the caller's own between frames, like reading a frame's text, which
    /// a fresh install's first frame takes 30 to 40 s over.
    func paused<T>(_ body: () throws -> T) rethrows -> T {
        lock.withLock { pauses += 1 }
        defer {
            lock.withLock {
                pauses -= 1
                last = Date()
            }
        }
        return try body()
    }

    func stop() { timer.cancel() }

    func tick(at now: Date = Date()) {
        let due: Bool = lock.withLock {
            guard !fired, pauses == 0, now.timeIntervalSince(last) >= limit else { return false }
            fired = true
            return true
        }
        guard due else { return }
        timer.cancel()
        onStall()
    }
}
