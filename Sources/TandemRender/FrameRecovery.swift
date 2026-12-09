import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import TandemCore

/// A media track the compositor can decode frames from itself.
struct SourceTrack: @unchecked Sendable {
    var url: URL
    var asset: AVAsset
    var track: AVAssetTrack
    /// The track's media time range, for clamping.
    var timeRange: CMTimeRange
    /// Leading frames AVFoundation can't seek to, when the file doesn't
    /// mark them (see `LeadingFrameMap`).
    var leading: LeadingFrameMap?
    /// The picture has transparency (a sticker in HEVC with alpha, ProRes
    /// 4444, a converted QuickTime Animation): decoded with alpha.
    var alpha = false
    var opaque = false
}

/// Decodes a source frame when AVFoundation hands the compositor nothing.
///
/// HEVC with open GOPs has keyframes (CRA pictures) whose leading frames
/// show before them but decode after them, referring back to the previous
/// GOP. A file has to say which keyframes are like that (a `sync` sample
/// group); record-it's files do, but copies remuxed by other tools lose it
/// (ffmpeg's `-c copy`, which made decision-models' `edit/main-screen.mov`).
/// AVFoundation then starts decoding at the keyframe, the leading frames
/// fail ("Cannot Decode"), and a seek or frame grab there shows nothing:
/// about 4% of that file's time. Decoding on from a little earlier gets
/// them right, which is why exports, reading straight through, were fine.
///
/// So when a layer's frame is missing this reads the file from a second
/// before the wanted time, backing off further if the start itself lands on
/// undecodable leading frames, and returns the last frame at or before the
/// time (so gaps in variable frame rate footage hold the frame before them).
/// Readers stay open for a moment: the next few frames continue from where
/// the last one stopped instead of decoding the run again.
final class FrameRecovery: @unchecked Sendable {
    static let shared: FrameRecovery = {
        let recovery = FrameRecovery()
        // What it keeps is only a cache: let it go when memory runs short.
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        pressure.setEventHandler { [weak recovery] in recovery?.reset() }
        pressure.resume()
        recovery.pressure = pressure
        return recovery
    }()
    private var pressure: DispatchSourceMemoryPressure?

    /// Guards the lists, flags and counters only: readers are opened, read
    /// and cancelled outside it, so the check's four parallel readers, each
    /// decoding held and frozen frames of their own, don't wait on each
    /// other.
    private let lock = NSLock()
    /// Open readers not in use, most recently used last, several of one
    /// file at different places (two layers of one recording, or the
    /// check's readers each in its own piece). One in use is taken out of
    /// the list, so it's only ever read by one ask at a time.
    private var sessions: [Session] = []
    private let maxSessions = 6
    /// Frames asked for, and readers opened to decode them, since launch.
    private var requestCount = 0
    private var openCount = 0
    var requests: Int { lock.withLock { requestCount } }
    var readersOpened: Int { lock.withLock { openCount } }
    /// Off shows what AVFoundation alone produces, for diagnostics.
    private var isEnabled = true
    var enabled: Bool {
        get { lock.withLock { isEnabled } }
        set { lock.withLock { isEnabled = newValue } }
    }
    /// Freeze frames' pictures, by file and time, most recently used last.
    /// Copies, so they don't hold a reader's buffers.
    /// A frame that couldn't be decoded is kept too, as nil, for a moment
    /// (`failureLife`), so a broken file isn't read again for every frame
    /// of an export, but is tried again later.
    /// Kept up to `maxStillBytes`, which is plenty: a held or frozen frame
    /// is the same picture for its whole stretch, so once a frame is in it
    /// stays useful. Eight pictures used to be the limit, and nine layers
    /// held at once (or the check's four readers between them) each pushed
    /// out the next one's every frame, and opened a reader again for it.
    /// Expired failures go when the next still is kept, and no more than
    /// `maxStills` are kept in all, so thousands of holds on a broken file
    /// don't pile up entries that hold its asset and slow every lookup.
    private var stills: [(asset: AVAsset, path: String, time: CMTime, alpha: Bool, pixels: CVPixelBuffer?, bytes: Int, at: Date)] = []
    private let maxStillBytes = 512 * 1024 * 1024
    private let maxStills = 256
    /// Stills being decoded, by key: an ask for one already on its way
    /// waits for it rather than decoding it again (a freeze asked for by
    /// several frames at once on the compositor's concurrent queue).
    private var decoding: [StillKey: DispatchGroup] = [:]
    /// Counts `reset`s. A decode that started before one doesn't keep its
    /// picture or reader after it, which would undo letting them go.
    private var generation = 0
    private struct StillKey: Hashable {
        var path: String
        var asset: ObjectIdentifier
        var alpha: Bool
        var flicks: Int64
    }
    static let failureLife: TimeInterval = 2

    /// An open reader positioned just after the last frame it returned.
    /// Its state is only touched by the one ask holding it (taken out of
    /// `sessions`), or under `lock` while it's in the list; an ask takes
    /// what it returns before putting it back.
    private final class Session {
        let path: String
        /// The file as loaded: a file replaced at the same path is a new
        /// asset (`SourceCache`), and mustn't continue the old one's reader.
        let asset: AVAsset
        let alpha: Bool
        let reader: AVAssetReader
        let output: AVAssetReaderTrackOutput
        let end: CMTime
        /// `FrameRecovery.generation` when it was opened: one opened before a
        /// `reset` isn't kept after it.
        var generation = 0
        /// The latest presentation time the last ask took a frame up to.
        var lastLimit: CMTime
        var current: CVPixelBuffer
        /// The first sample after `lastLimit`, read but not used yet.
        var pending: CMSampleBuffer?

        init(path: String, asset: AVAsset, alpha: Bool, reader: AVAssetReader, output: AVAssetReaderTrackOutput, end: CMTime, time: CMTime, current: CVPixelBuffer, pending: CMSampleBuffer?) {
            self.path = path
            self.asset = asset
            self.alpha = alpha
            self.reader = reader
            self.output = output
            self.end = end
            self.lastLimit = time
            self.current = current
            self.pending = pending
        }
    }

    /// How far back each attempt starts reading, in seconds.
    static let lookbacks: [Double] = [1, 4, 16, 64]
    /// How far past the wanted time a reader runs, so later frames can
    /// continue from it.
    static let readAhead = 2.0
    static let tolerance = CMTime(value: 1, timescale: 1000)
    /// How late a file's first frame can start and still be the one shown
    /// before it.
    private static let firstFrameSlack = CMTime(value: 1, timescale: 4)

    static func clampedTime(_ requested: CMTime, within range: CMTimeRange) -> CMTime {
        CMTimeMaximum(range.start, CMTimeMinimum(requested, CMTimeSubtract(range.end, tolerance)))
    }

    /// Privacy must follow the same boundary clamp and look-ahead as the
    /// decoder, including negative transition handles on fast source files.
    static func sampleLimit(at requested: CMTime, within range: CMTimeRange) -> CMTime {
        CMTimeAdd(clampedTime(requested, within: range), tolerance)
    }

    /// A reader with no decodable opening image can hold a later frame in
    /// this window. Privacy must include every sample it could choose.
    static func openingWindow(at requested: CMTime, within range: CMTimeRange) -> TimeRange? {
        let end = CMTimeMinimum(range.end, CMTimeAdd(range.start, firstFrameSlack))
        guard CMTimeCompare(clampedTime(requested, within: range), end) <= 0 else { return nil }
        return TimeRange(start: Time(cmTime: range.start), end: Time(cmTime: end) + Time(flicks: 1))
    }

    /// Where a time is clamped to before looking `ahead`: inside the file,
    /// and far enough short of its end that the look-ahead doesn't run past
    /// it. Without looking ahead, just short of the end, so a time past it
    /// shows the last frame however short that is (a 2000 fps track ending
    /// before its sound), as the file's own sample table says.
    static func clamped(_ requested: CMTime, within range: CMTimeRange, ahead: CMTime) -> CMTime {
        let short = CMTimeCompare(ahead, .zero) > 0 ? ahead : CMTime(value: 1, timescale: CMTimeScale(Time.flicksPerSecond))
        return CMTimeMaximum(range.start, CMTimeMinimum(requested, CMTimeSubtract(range.end, short)))
    }

    /// The frame shown at media time `time`: the last one at or before it,
    /// looking `ahead` (a millisecond unless asked otherwise) past it.
    /// Times past the end hold the last frame; before the start, the first.
    func frame(_ source: SourceTrack, at requested: CMTime, ahead: CMTime = FrameRecovery.tolerance) -> CVPixelBuffer? {
        let range = source.timeRange
        guard enabled, range.duration > .zero, requested.isNumeric else { return nil }
        let time = Self.clamped(requested, within: range, ahead: ahead)
        let limit = CMTimeAdd(time, ahead)
        let taken: Session? = lock.withLock {
            requestCount += 1
            return takeSession(for: source, to: time, limit: limit)
        }
        if let taken {
            if let frame = continueSession(taken, source, to: time, limit: limit) {
                keepOutsideLock(taken)
                return frame
            }
            taken.reader.cancelReading()
        }
        for lookback in Self.lookbacks {
            let start = CMTimeMaximum(range.start, CMTimeSubtract(time, CMTime(seconds: lookback, preferredTimescale: 600)))
            let atFileStart = CMTimeCompare(start, range.start) == 0
            guard let session = open(source, from: start, to: time, limit: limit) else {
                if atFileStart { break }
                continue
            }
            if session.decodedFromStart || atFileStart {
                // Taken before it's back in the list, where another ask
                // can take it and move it on.
                let frame = session.session.current
                keepOutsideLock(session.session)
                return frame
            }
            // The first frames were undecodable leading frames, and so
            // may the wanted one have been: start further back.
            session.session.reader.cancelReading()
            if atFileStart { break }
        }
        return nil
    }

    /// The frame showing at `time` itself, without the millisecond `frame`
    /// looks ahead, kept as `still` keeps it: a held frame's
    /// (`RenderedHold.shownTime`), as a track playing that moment shows it.
    /// Without looking ahead at all, rather than asking a millisecond
    /// earlier: a time at the file's start would be clamped back up to it,
    /// and then looking ahead could take a sample after the first.
    func still(_ source: SourceTrack, containing time: CMTime) -> CVPixelBuffer? {
        still(source, at: time, ahead: .zero)
    }

    /// The frame shown at `time`, as `frame`, kept for the next ask. A
    /// freeze frame asks for the same picture on every frame it shows, while
    /// other frames of its file come and go between (a run of cuts over
    /// two held screens), so it doesn't wait on a reader's single frame.
    func still(_ source: SourceTrack, at requested: CMTime, ahead: CMTime = FrameRecovery.tolerance) -> CVPixelBuffer? {
        let range = source.timeRange
        guard enabled, range.duration > .zero, requested.isNumeric else { return nil }
        // Kept by the latest time the frame was taken up to.
        let clamped = Self.clamped(requested, within: range, ahead: ahead)
        let time = CMTimeAdd(clamped, ahead)
        let path = source.url.path
        let key = StillKey(path: path, asset: ObjectIdentifier(source.asset), alpha: source.alpha, flicks: Time(cmTime: time).flicks)
        enum Found { case kept(CVPixelBuffer?), wait(DispatchGroup), decode(DispatchGroup, Int) }
        while true {
            let found: Found = lock.withLock {
                if let index = stills.firstIndex(where: { $0.path == path && $0.asset === source.asset && $0.alpha == source.alpha && CMTimeCompare($0.time, time) == 0 }),
                   stills[index].pixels != nil || Date().timeIntervalSince(stills[index].at) <= Self.failureLife {
                    let entry = stills.remove(at: index)
                    stills.append(entry)
                    return .kept(entry.pixels)
                }
                if let group = decoding[key] { return .wait(group) }
                let group = DispatchGroup()
                group.enter()
                decoding[key] = group
                return .decode(group, generation)
            }
            switch found {
            case .kept(let pixels): return pixels
            case .wait(let group):
                // Then it's kept, or failed and kept as a failure: look again.
                group.wait()
                continue
            case .decode(let group, let started):
                defer {
                    lock.withLock { decoding[key] = nil }
                    group.leave()
                }
                let decoded = frame(source, at: clamped, ahead: ahead)
                // Without a buffer for the copy (memory short), show the
                // decoded frame and keep nothing: the next frame tries again.
                let copy = decoded.flatMap(Self.copy)
                if let decoded, copy == nil { return decoded }
                lock.withLock {
                    // Switched off meanwhile: nothing was tried, so nothing
                    // failed. Reset meanwhile: what was let go stays gone.
                    guard isEnabled, generation == started else { return }
                    let now = Date()
                    stills.removeAll { ($0.path == path && $0.alpha == source.alpha && CMTimeCompare($0.time, time) == 0)
                        || ($0.pixels == nil && now.timeIntervalSince($0.at) > Self.failureLife) }
                    stills.append((source.asset, path, time, source.alpha, copy, copy.map(CVPixelBufferGetDataSize) ?? 0, now))
                    var bytes = stills.reduce(0) { $0 + $1.bytes }
                    while bytes > maxStillBytes || stills.count > maxStills, stills.count > 1 {
                        bytes -= stills.removeFirst().bytes
                    }
                }
                return copy
            }
        }
    }

    /// A pixel buffer's own copy, with its attachments (colour tags).
    static func copy(_ buffer: CVPixelBuffer) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Int](),
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        var made: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, width, height, CVPixelBufferGetPixelFormatType(buffer), attributes as CFDictionary, &made) == kCVReturnSuccess,
              let copy = made else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        CVPixelBufferLockBaseAddress(copy, [])
        defer {
            CVPixelBufferUnlockBaseAddress(copy, [])
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
        }
        if CVPixelBufferIsPlanar(buffer) {
            for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
                guard let from = CVPixelBufferGetBaseAddressOfPlane(buffer, plane),
                      let to = CVPixelBufferGetBaseAddressOfPlane(copy, plane) else { return nil }
                let rows = CVPixelBufferGetHeightOfPlane(buffer, plane)
                let fromStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
                let toStride = CVPixelBufferGetBytesPerRowOfPlane(copy, plane)
                for row in 0..<rows {
                    memcpy(to + row * toStride, from + row * fromStride, min(fromStride, toStride))
                }
            }
        } else {
            guard let from = CVPixelBufferGetBaseAddress(buffer), let to = CVPixelBufferGetBaseAddress(copy) else { return nil }
            let fromStride = CVPixelBufferGetBytesPerRow(buffer)
            let toStride = CVPixelBufferGetBytesPerRow(copy)
            for row in 0..<height {
                memcpy(to + row * toStride, from + row * fromStride, min(fromStride, toStride))
            }
        }
        CVBufferPropagateAttachments(buffer, copy)
        // Its colour tags too, even ones set not to carry over (a decoder
        // of HDR video with alpha tags them so): without them the copy
        // isn't converted to SDR as the frames around it are
        // (`HDRFrames.sdr`, which copies them the same way).
        for key in [kCVImageBufferTransferFunctionKey, kCVImageBufferColorPrimariesKey, kCVImageBufferYCbCrMatrixKey, kCVImageBufferCGColorSpaceKey] {
            if let value = CVBufferCopyAttachment(buffer, key, nil) { CVBufferSetAttachment(copy, key, value, .shouldPropagate) }
        }
        return copy
    }

    /// Takes an open reader of `source`'s file that can go on to `time`
    /// (`canContinue`) out of the list, for one ask to use: the one closest
    /// behind it. Under `lock`. One that can't is left for the ask it
    /// suits: taking it and cancelling it, two layers or readers in one
    /// file each threw away the other's reader on every frame; and the
    /// closest, as a stream at 6 s could take the reader a stream at 5 s
    /// had just used (it reads 2 s on), leaving that one behind every
    /// reader there was.
    private func takeSession(for source: SourceTrack, to time: CMTime, limit: CMTime) -> Session? {
        var best: Int?
        for (index, session) in sessions.enumerated()
        where session.path == source.url.path && session.asset === source.asset && session.alpha == source.alpha && Self.canContinue(session, source, to: time, limit: limit) {
            if let current = best, CMTimeCompare(sessions[current].lastLimit, session.lastLimit) >= 0 { continue }
            best = index
        }
        return best.map { sessions.remove(at: $0) }
    }

    /// Whether an open reader can give the frame at `time`, looking to
    /// `limit` (`continueSession`): the same ask again, or a little later
    /// than the last one and no later than it reads to. A reader stopping
    /// short of the look-ahead (its range ends at 3 s, the ask looks to
    /// 3.0005 s) would give the frame before the one starting there,
    /// unless that's the file's end anyway.
    private static func canContinue(_ session: Session, _ source: SourceTrack, to time: CMTime, limit: CMTime) -> Bool {
        if CMTimeCompare(limit, session.lastLimit) == 0 { return true }
        let reaches = CMTimeCompare(limit, session.end) < 0 || CMTimeCompare(session.end, source.timeRange.end) >= 0
        return CMTimeCompare(limit, session.lastLimit) > 0 && CMTimeCompare(time, session.end) < 0 && reaches
    }

    /// Continues an open reader when it can (`canContinue`).
    private func continueSession(_ session: Session, _ source: SourceTrack, to time: CMTime, limit: CMTime) -> CVPixelBuffer? {
        if CMTimeCompare(limit, session.lastLimit) == 0 { return session.current }
        guard Self.canContinue(session, source, to: time, limit: limit) else { return nil }
        while true {
            let sample = session.pending ?? session.output.copyNextSampleBuffer()
            session.pending = nil
            guard let sample else { break }
            if CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sample), limit) > 0 {
                session.pending = sample
                break
            }
            if let pixels = CMSampleBufferGetImageBuffer(sample) { session.current = pixels }
        }
        session.lastLimit = limit
        return session.current
    }

    private func open(_ source: SourceTrack, from start: CMTime, to time: CMTime, limit: CMTime) -> (session: Session, decodedFromStart: Bool)? {
        // Taken before reading: a reset while this decodes makes the reader
        // stale, so it mustn't look as new as the reset.
        let openedIn = lock.withLock { generation }
        lock.withLock { openCount += 1 }
        guard let reader = try? AVAssetReader(asset: source.asset) else { return nil }
        let end = CMTimeMinimum(source.timeRange.end, CMTimeAdd(time, CMTime(seconds: Self.readAhead, preferredTimescale: 600)))
        reader.timeRange = CMTimeRange(start: start, end: end)
        let settings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: source.alpha ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Int]()
        ]
        let output = AVAssetReaderTrackOutput(track: source.track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        var first: CMTime?
        var best: CVPixelBuffer?
        var pending: CMSampleBuffer?
        while let sample = output.copyNextSampleBuffer() {
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            if first == nil { first = pts }
            if CMTimeCompare(pts, limit) > 0 {
                pending = sample
                break
            }
            if let pixels = CMSampleBufferGetImageBuffer(sample) { best = pixels }
        }
        // Asked for a time before the file's first frame shows (its first
        // sample a little after the track's start, B-frames' delay): that
        // first frame. Not a frame further on, after leading frames that
        // failed to decode.
        if best == nil, CMTimeCompare(start, source.timeRange.start) == 0, let opening = pending,
           CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(opening), CMTimeAdd(source.timeRange.start, Self.firstFrameSlack)) <= 0,
           let pixels = CMSampleBufferGetImageBuffer(opening) {
            best = pixels
            pending = nil
        }
        guard let best else {
            reader.cancelReading()
            return nil
        }
        // A reader gives the frame showing at its start time that time, so
        // a first frame later than the start means frames there failed.
        let decodedFromStart = first.map { CMTimeCompare($0, CMTimeAdd(start, Self.tolerance)) <= 0 } ?? false
        let session = Session(path: source.url.path, asset: source.asset, alpha: source.alpha, reader: reader, output: output, end: end, time: limit, current: best, pending: pending)
        session.generation = openedIn
        return (session, decodedFromStart)
    }

    /// Puts a reader back in the list, most recently used last, beside
    /// others of the same file. Readers of a file replaced at the same path
    /// (a new asset) go, and the least recently used past `maxSessions`;
    /// they're cancelled after the lock is let go.
    private func keepOutsideLock(_ session: Session) {
        let dropped: [Session] = lock.withLock {
            // Opened before a reset: let go, as the reset meant.
            guard session.generation == generation else { return [session] }
            var dropped = sessions.filter { $0.path == session.path && $0.asset !== session.asset }
            sessions.removeAll { $0.path == session.path && $0.asset !== session.asset }
            sessions.append(session)
            while sessions.count > maxSessions { dropped.append(sessions.removeFirst()) }
            return dropped
        }
        dropped.forEach { $0.reader.cancelReading() }
    }

    /// Closes every open reader and lets the kept pictures go: when memory
    /// runs short, and when the last project closes
    /// (`FrameRenderer.releaseCachedFrames`).
    func reset() {
        let dropped: [Session] = lock.withLock {
            let dropped = sessions
            sessions.removeAll()
            stills.removeAll()
            generation += 1
            return dropped
        }
        dropped.forEach { $0.reader.cancelReading() }
    }
}
