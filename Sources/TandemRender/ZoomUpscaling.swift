import CoreGraphics
import Foundation
import TandemCore
import TandemMedia

/// Which clips an export plays from a twice-the-size copy of their screen
/// recording (`UpscaleJob`), and making those copies first.
///
/// A clip gets one when a zoom draws its source pixels at least
/// `threshold` times their size at the export's size. Mike's 3200 px
/// recordings sit at 1.2x on a 4K timeline unzoomed, which the Lanczos
/// resample handles; zoomed in they go soft. A 1080p review render of the
/// same zoom draws them smaller, so it doesn't wait for copies it doesn't
/// need. The copy is of the stretch of the file the clip's picture plays,
/// transition handles included, and a second past each end (`margin`) so a
/// small trim stays inside it.
enum ZoomUpscaling {
    static let threshold = 1.3
    static let margin = Time(seconds: 1)

    /// The most `clip` ever scales its source, in output pixels per source
    /// pixel. Between two keyframes the scale eases from one to the other,
    /// so the most is at a keyframe or an end.
    static func maxScale(_ clip: Clip, item: MediaItem, canvas: CGSize, format: String?) -> Double {
        guard let width = item.width, let height = item.height, width > 0, height > 0 else { return 0 }
        var times: [Time] = [.zero, clip.duration]
        times += (clip.keyframes["video.transform.scale"] ?? []).map(\.time).filter { $0 > .zero && $0 < clip.duration }
        let source = CGSize(width: width, height: height)
        return times.compactMap { clip.resolvedVideo(at: $0, format: format) }
            .map { Double(LayerMath.totalScale(source: source, canvas: canvas, transform: $0.transform)) }
            .max() ?? 0
    }

    static func wants(_ clip: Clip, item: MediaItem, canvas: CGSize, format: String?) -> Bool {
        guard AnalysisKind.upscale.applies(to: item), clip.enabled, !clip.isHidden(inFormat: format) else { return false }
        return maxScale(clip, item: item, canvas: canvas, format: format) >= threshold
    }

    /// The copies an export of `range` (all of it when nil) needs: the
    /// stretch each zoomed clip's picture plays (`span(for:)`, which covers
    /// its transitions' handles as the planner lays them), joined where
    /// they overlap or nearly meet. A take cut tightly into several zoomed
    /// clips then makes one copy rather than several that each redo the
    /// seconds they share.
    /// `pictureStarts`: segments `copy` would refuse (`pictureStarts`) get
    /// none, so an export doesn't wait on a copy it then plays around.
    static func wanted(_ context: RenderContext, range: TimeRange?, pictureStarts: [String: Time] = [:]) -> [(item: MediaItem, span: UpscaleSpan)] {
        let project = context.project
        let canvas = context.renderSize
        let clips = Dictionary(project.videoTracks.flatMap(\.clips).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let plan = RenderPlanner.plan(project, format: context.format, assets: context.assets)
        var spans: [String: [UpscaleSpan]] = [:]
        var items: [String: MediaItem] = [:]
        for segment in plan.videoSegments where segment.role == .picture {
            if let range, segment.timeline.end <= range.start || segment.timeline.start >= range.end { continue }
            guard let clip = clips[segment.clipID], let item = project.media(segment.mediaID),
                  wants(clip, item: item, canvas: canvas, format: context.format),
                  sourceRange(of: segment).start >= pictureStarts[item.id] ?? .zero else { continue }
            spans[item.id, default: []].append(span(for: segment))
            items[item.id] = item
        }
        var wanted: [(item: MediaItem, span: UpscaleSpan)] = []
        for (id, list) in spans.sorted(by: { $0.key < $1.key }) {
            for span in joined(list) { wanted.append((items[id]!, span)) }
        }
        return wanted
    }

    /// The file's media time a picture segment plays, transition handles
    /// included.
    static func sourceRange(of segment: PlannedSegment) -> TimeRange {
        let length = segment.freeze ? .zero : segment.timeline.duration.scaled(by: abs(segment.speed))
        let start = max(.zero, segment.sourceStart)
        // With the frames held over it (`RenderedHold.pictureRange`, which
        // the matte job's stretches come from too).
        return RenderedHold.pictureRange(playing: TimeRange(start: start, end: start + length), holding: segment.holds.map(\.frame))
    }

    /// A segment's copy: its stretch and a second more each way, so a small
    /// trim afterwards still finds it.
    static func span(for segment: PlannedSegment) -> UpscaleSpan {
        let range = sourceRange(of: segment)
        return UpscaleSpan(covering: TimeRange(start: max(.zero, range.start - margin), end: range.end + margin))
    }

    /// Spans less than `joinGap` seconds apart become one: decoding a
    /// second between them costs less than starting another copy.
    static let joinGap = 2

    static func joined(_ spans: [UpscaleSpan]) -> [UpscaleSpan] {
        var result: [UpscaleSpan] = []
        for span in spans.sorted(by: { $0.start < $1.start }) {
            if let last = result.last, span.start <= last.end + joinGap {
                result[result.count - 1].end = max(last.end, span.end)
            } else {
                result.append(span)
            }
        }
        return result
    }

    /// Where each zoomed file's own picture starts: its first frame's
    /// time, from its frame table, or where its video track starts. Its
    /// copy holds black before the first frame of its stretch, where the
    /// file itself (and `FrameRecovery`, and so the privacy check) shows
    /// its first picture; a picture asking for a time before this plays the
    /// original (`copy`).
    static func pictureStarts(_ context: RenderContext, plan: RenderPlan) async -> [String: Time] {
        let media = Dictionary(context.project.media.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let clips = Dictionary(context.project.videoTracks.flatMap(\.clips).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var starts: [String: Time] = [:]
        for segment in plan.videoSegments where segment.role == .picture && starts[segment.mediaID] == nil {
            guard let item = media[segment.mediaID], let clip = clips[segment.clipID],
                  wants(clip, item: item, canvas: context.renderSize, format: context.format),
                  let loaded = try? await SourceCache.shared.source(for: context.folder.url(for: item)) else { continue }
            var start = Time(cmTime: loaded.videoRange.start)
            if case .samples(let times, _) = loaded.timing, let first = times.first { start = max(start, first) }
            starts[item.id] = start
        }
        return starts
    }

    /// The copy a picture segment plays from, when its clip wants one and
    /// a copy covering the segment has been made. Not when the segment
    /// shows a time before `pictureStart`, where the file's picture starts
    /// (`pictureStarts`; a recording whose sound starts first, or a hold of
    /// its first frame): the file shows its first picture there, while the
    /// copy holds black before its frames.
    static func copy(for segment: PlannedSegment, clip: Clip, item: MediaItem, context: RenderContext, pictureStart: Time) -> URL? {
        guard context.upscalesZooms, wants(clip, item: item, canvas: context.renderSize, format: context.format) else { return nil }
        let range = sourceRange(of: segment)
        guard range.start >= pictureStart else { return nil }
        return context.assets?.upscaledURL(for: item, covering: range)
    }

    static func missingCopies(_ context: RenderContext, range: TimeRange?, pictureStarts: [String: Time] = [:]) -> [(item: MediaItem, span: UpscaleSpan)] {
        guard context.upscalesZooms, let analysis = context.analysis else { return [] }
        return wanted(context, range: range, pictureStarts: pictureStarts).filter { analysis.upscaledURL(for: $0.item, covering: $0.span.timeRange) == nil }
    }

    /// Makes the copies an export of `range` needs, one after another, and
    /// waits for them. `progress` goes from 0 to 1 over the ones missing.
    /// Returns what couldn't be made.
    static func prepare(_ context: RenderContext, range: TimeRange?, pictureStarts: [String: Time] = [:], priority: JobPriority = .interactive,
                        cancelled: @escaping @Sendable () -> Bool = { false }, progress: @escaping @Sendable (Double) -> Void) async -> [String] {
        guard context.upscalesZooms, let analysis = context.analysis else { return [] }
        let missing = missingCopies(context, range: range, pictureStarts: pictureStarts)
        var notes: [String] = []
        for (index, copy) in missing.enumerated() {
            if cancelled() { break }
            let done = Double(index), count = Double(missing.count)
            let state = await analysis.waitForUpscale(of: copy.item, span: copy.span, priority: priority, cancelled: cancelled) { fraction, _ in
                progress((done + fraction) / count)
            }
            if state != .ready, !cancelled() {
                let why: String
                if case .failed(let reason) = state { why = reason } else { why = "it wasn't made" }
                notes.append("Couldn't sharpen \(copy.item.path) for its zoom (\(copy.span.start) to \(copy.span.end) s): \(why). That stretch plays from the original.")
            }
            progress(Double(index + 1) / count)
        }
        return notes
    }
}
