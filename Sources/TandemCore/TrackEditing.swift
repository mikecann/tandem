import Foundation

/// Collects side information while a batch runs, and hands out new IDs.
///
/// IDs come from a generator seeded per batch, so replaying a batch from the
/// journal after a crash recreates exactly the same clip IDs.
public struct EditContext: Sendable {
    /// IDs of things the batch created (clips, tracks, transitions,
    /// markers), in creation order.
    public var createdIDs: [String] = []
    /// Things worth telling the user that didn't block the edit.
    public var warnings: [String] = []
    public let seed: UInt64
    private var generator: SplitMix64
    /// When linked clips are split at the same time, their right-hand pieces
    /// join one new link group. Keyed by "<old group>@<flicks>".
    private var splitGroups: [String: String] = [:]
    /// Transition sounds the command being applied put somewhere on
    /// purpose (`addTransition`, a `sound` patch), which keeping sounds in
    /// step with their transitions leaves where they were put.
    var placedSounds: Set<String> = []
    /// The clip each clip cut off another came from, by the new clip's
    /// ID, so a transition's sound that a cut split can be put back whole.
    var cutFrom: [String: String] = [:]
    /// The coordinator validates its private working copy at batch end,
    /// allowing an insert and its redaction to commit as one safe edit.
    var defersPrivacyCoverage = false
    /// Whether `redact` also hides the rest of a file frame its edge splits
    /// (`Editing.splitFrames`), and the timing that goes with it. Off when
    /// replaying an edit from before it did: that would cut clips the edits
    /// after it name whole.
    var redactsWholeFrames = true
    /// Set to leave split frames alone, where hiding them got a batch refused.
    var leavesSplitFrames = false
    /// Relative media paths resolve here when discovering privacy aliases.
    public var sourceFolder: URL?
    /// Media files' resolved paths and identities, shared by the commands
    /// of one batch (`Editing.apply(_ batch:)`) or one preview
    /// (`Editing.preview`), and nil between them, so a context used again
    /// never answers from an earlier look at the disk.
    var privacyFiles: RedactionSafety.FileLookups?

    public init(seed: UInt64 = UInt64.random(in: 0...UInt64.max), sourceFolder: URL? = nil) {
        self.seed = seed
        self.generator = SplitMix64(seed: seed)
        self.sourceFolder = sourceFolder
    }

    public mutating func makeID(_ prefix: String) -> String {
        IDs.make(prefix, using: &generator)
    }

    mutating func linkGroup(afterSplitting group: String, at time: Time) -> String {
        let key = "\(group)@\(time.flicks)"
        if let existing = splitGroups[key] { return existing }
        let new = makeID("lnk")
        splitGroups[key] = new
        return new
    }

    mutating func warn(_ message: String) {
        if !warnings.contains(message) { warnings.append(message) }
    }
}

// MARK: - Clip edits

extension Clip {
    /// Splits at a timeline time strictly inside the clip. The left part
    /// keeps this clip's ID; the right part gets `rightID`.
    func split(at time: Time, rightID: String) -> (left: Clip, right: Clip)? {
        guard time > start, time < end else { return nil }
        var left = self
        var right = self
        right.id = rightID
        left.moveTail(to: time)
        right.moveHead(to: time)
        if let sources = video?.redactionSources, !freezeFrame {
            let original = TimeRange(start: sourceStart, duration: sourceDuration)
            let outside = RedactionSafety.subtract([original], from: sources)
            let leftSource = TimeRange(start: left.sourceStart, duration: left.sourceDuration)
            let rightSource = TimeRange(start: right.sourceStart, duration: right.sourceDuration)
            left.video?.redactionSources = TimeRange.union(outside + sources.compactMap { $0.intersection(leftSource) })
            right.video?.redactionSources = TimeRange.union(outside + sources.compactMap { $0.intersection(rightSource) })
        }
        if var audio = left.audio {
            audio.fadeOut = .zero
            left.audio = audio
        }
        if var audio = right.audio {
            audio.fadeIn = .zero
            right.audio = audio
        }
        // No animation at the cut. Clearing the field isn't enough for a
        // title with a preset, which would bring the preset's back, so
        // those say "none".
        if case .text(var text) = left.content {
            text.animationOut = text.preset == nil ? nil : "none"
            left.content = .text(text)
        }
        if case .text(var text) = right.content {
            text.animationIn = text.preset == nil ? nil : "none"
            right.content = .text(text)
        }
        return (left, right)
    }

    /// Moves the start edge. The content stays where it is on the timeline,
    /// so the clip shows more or less of the media's beginning.
    mutating func moveHead(to newStart: Time) {
        let delta = newStart - start
        guard delta != .zero else { return }
        start = newStart
        duration -= delta
        if !freezeFrame { sourceStart += delta.scaled(by: speed) }
        keyframes = KeyframeEditing.shifted(keyframes, by: -delta)
        tidy()
    }

    /// Moves the end edge.
    mutating func moveTail(to newEnd: Time) {
        duration = newEnd - start
        tidy()
    }

    /// Head trim for a ripple edit: the clip stays where it starts but its
    /// content begins `delta` later (or earlier when negative).
    mutating func rippleHead(by delta: Time) {
        guard delta != .zero else { return }
        duration -= delta
        if !freezeFrame { sourceStart += delta.scaled(by: speed) }
        keyframes = KeyframeEditing.shifted(keyframes, by: -delta)
        tidy()
    }

    /// Keeps fades and keyframes consistent with the current duration.
    mutating func tidy() {
        if var audio = audio {
            audio.fadeIn = min(audio.fadeIn, duration)
            audio.fadeOut = min(audio.fadeOut, duration)
            self.audio = audio
        }
        if !keyframes.isEmpty {
            keyframes = KeyframeEditing.pruned(keyframes, duration: duration)
        }
    }
}

// MARK: - Track edits

extension Track {
    mutating func sortClips() {
        // Nearly always in order already. Sorting anyway made a copy of
        // every clip on the track (they're shared with the project the
        // edit started from), on every video track for every edit. The
        // sort keeps clips that start together in order, so skipping it
        // when nothing is out of place changes nothing.
        guard clips.indices.dropFirst().contains(where: { clips[$0].start < clips[$0 - 1].start }) else { return }
        clips.sort { $0.start < $1.start }
    }

    mutating func add(_ clip: Clip) {
        let index = clips.firstIndex { $0.start > clip.start } ?? clips.endIndex
        clips.insert(clip, at: index)
    }

    /// Where a clip starts less than `Time.overlapTolerance` before the
    /// previous one ends, moves its head to that end so nothing overlaps.
    /// Its content stays where it was on the timeline. Real overlaps are
    /// left for the validator to reject.
    mutating func closeSlivers() {
        // Every command runs this on every track, and almost never finds a
        // sliver. Looking first, without changing anything, keeps the
        // clips shared with the project the edit started from: a loop that
        // might change them makes its own copy of every clip up front.
        guard hasSliver else { return }
        var previousEnd: Time?
        for index in clips.indices {
            let start = clips[index].start
            if let end = previousEnd, start < end, end - start < Time.overlapTolerance, clips[index].end > end {
                clips[index].moveHead(to: end)
            }
            previousEnd = max(previousEnd ?? clips[index].end, clips[index].end)
        }
    }

    /// Whether `closeSlivers` has anything to do. Moving a head keeps its
    /// clip's end, so the first sliver it finds is the first one here.
    private var hasSliver: Bool {
        var previousEnd: Time?
        for clip in clips {
            if let end = previousEnd, clip.start < end, end - clip.start < Time.overlapTolerance, clip.end > end { return true }
            previousEnd = max(previousEnd ?? clip.end, clip.end)
        }
        return false
    }

    /// Splits the clip under `time`. Returns the new right-hand clip's ID.
    @discardableResult
    mutating func split(at time: Time, context: inout EditContext) -> String? {
        guard let i = clips.firstIndex(where: { $0.start < time && time < $0.end }) else { return nil }
        let original = clips[i]
        let rightID = context.makeID("clip")
        context.cutFrom[rightID] = original.id
        guard let parts = original.split(at: time, rightID: rightID) else { return nil }
        var left = parts.left
        var right = parts.right
        if let group = original.linkGroup {
            right.linkGroup = context.linkGroup(afterSplitting: group, at: time)
        }
        left.linkGroup = original.linkGroup
        clips[i] = left
        clips.insert(right, at: i + 1)
        for j in transitions.indices where transitions[j].fromClipID == original.id {
            transitions[j].fromClipID = rightID
        }
        context.createdIDs.append(rightID)
        return rightID
    }

    /// Removes everything inside `range` without moving anything else, like
    /// a lift or an overwrite. Clips crossing the edges are trimmed.
    mutating func clear(_ range: TimeRange, context: inout EditContext) {
        guard !range.isEmpty else { return }
        var result: [Clip] = []
        var removed = Set<String>()
        for clip in clips {
            guard clip.range.overlaps(range) else {
                result.append(clip)
                continue
            }
            let hasLeft = clip.start < range.start
            let hasRight = clip.end > range.end
            if hasLeft {
                var left = clip
                left.moveTail(to: range.start)
                if var audio = left.audio, hasRight {
                    audio.fadeOut = .zero
                    left.audio = audio
                }
                result.append(left)
            }
            if hasRight {
                var right = clip
                right.moveHead(to: range.end)
                if hasLeft {
                    right.id = context.makeID("clip")
                    context.cutFrom[right.id] = clip.id
                    context.createdIDs.append(right.id)
                    if var audio = right.audio {
                        audio.fadeIn = .zero
                        right.audio = audio
                    }
                    for j in transitions.indices where transitions[j].fromClipID == clip.id {
                        transitions[j].fromClipID = right.id
                    }
                }
                if let group = clip.linkGroup {
                    right.linkGroup = context.linkGroup(afterSplitting: group, at: range.end)
                }
                result.append(right)
            }
            if !hasLeft && !hasRight { removed.insert(clip.id) }
        }
        clips = result
        sortClips()
        removeTransitions(referencing: removed)
    }

    /// Moves every clip that starts at or after `time`.
    mutating func shiftClips(from time: Time, by delta: Time, excluding: Set<String> = []) {
        guard delta != .zero else { return }
        for i in clips.indices where clips[i].start >= time && !excluding.contains(clips[i].id) {
            clips[i].start += delta
        }
        sortClips()
    }

    /// Cuts `range` out and closes the gap.
    mutating func cutOut(_ range: TimeRange, context: inout EditContext) {
        guard !range.isEmpty else { return }
        clear(range, context: &context)
        shiftClips(from: range.end, by: -range.duration)
    }

    /// Follows a removal on another track: clips keep their content from the
    /// head and move with the time around them. A clip spanning the removed
    /// time loses that much from its tail; one entirely inside it is removed.
    /// Sound keyframes move with the timeline, picture ones with the content
    /// (`KeyframeEditing.followsTimeline`).
    mutating func followRemoval(of range: TimeRange, context: inout EditContext) {
        guard !range.isEmpty else { return }
        let a = range.start
        let b = range.end
        func map(_ t: Time) -> Time {
            t <= a ? t : (t < b ? a : t - range.duration)
        }
        var result: [Clip] = []
        var removed = Set<String>()
        for var clip in clips {
            let newStart = map(clip.start)
            let newEnd = map(clip.end)
            if newEnd <= newStart {
                removed.insert(clip.id)
                context.warn("Removed \(clip.name ?? clip.id) from \(name): it sat entirely inside the deleted time.")
                continue
            }
            if newStart != clip.start || newEnd != clip.end {
                // Before the tail trim prunes them, so a swell set under a
                // card at the end of a music bed keeps its place.
                clip.keyframes = KeyframeEditing.followingRemoval(clip.keyframes, of: range, oldStart: clip.start, oldEnd: clip.end, newStart: newStart)
                clip.start = newStart
                clip.moveTail(to: newEnd)
            }
            result.append(clip)
        }
        clips = result
        sortClips()
        removeTransitions(referencing: removed)
    }

    /// Opens `duration` of empty time at `time`. With `split` a clip under
    /// `time` is cut and its second half moves too; without, it stays whole
    /// and only clips starting later move.
    mutating func openTime(at time: Time, duration: Time, split: Bool, context: inout EditContext) {
        guard duration > .zero else { return }
        if split { self.split(at: time, context: &context) }
        shiftClips(from: time, by: duration)
    }

    /// Stretches music beds that span `time` across `duration` of time
    /// opened there (after `openTime` without splitting), playing on from
    /// their files, so a bed laid to end with a section card still does and
    /// its swell keeps its place. A bed whose file runs out stretches as far
    /// as it can, with a warning. Other clips stay whole and play across the
    /// new time: a B-roll shot isn't made longer.
    mutating func stretchBeds(across time: Time, by duration: Time, media: [String: MediaItem], context: inout EditContext) {
        guard duration > .zero else { return }
        for index in clips.indices {
            let clip = clips[index]
            guard clip.start < time, time < clip.end, !clip.freezeFrame, clip.speed > 0,
                  let id = clip.mediaID, let item = media[id], item.role == .music else { continue }
            let used = clip.sourceStart + clip.duration.scaled(by: clip.speed)
            // A file whose length isn't known yet is taken to have enough.
            let left = item.duration.map { max($0 - used, .zero).scaled(by: 1 / clip.speed) } ?? duration
            let stretch = min(duration, left)
            if stretch < duration {
                let name = URL(fileURLWithPath: item.path).lastPathComponent
                context.warn("The music bed \(name) on \"\(self.name)\" only had \(Editing.jsonSeconds(left)) s more of its file to play, so it plays \(Editing.jsonSeconds(stretch)) s of the \(Editing.jsonSeconds(duration)) s opened at \(time) and ends that much before it did.")
            }
            guard stretch > .zero else { continue }
            clips[index].duration += stretch
            clips[index].keyframes = KeyframeEditing.followingInsertion(clip.keyframes, at: time - clip.start, duration: duration)
            clips[index].tidy()
        }
    }

    mutating func removeTransitions(referencing ids: Set<String>) {
        guard !ids.isEmpty else { return }
        transitions.removeAll { t in
            (t.fromClipID.map(ids.contains) ?? false) || (t.toClipID.map(ids.contains) ?? false)
        }
    }

    /// Drops transitions whose clips are gone or no longer meet.
    mutating func repairTransitions(context: inout EditContext) {
        // Every edit repairs every track, and a cut over many ranges does
        // it once a range, so this only looks up the clips transitions
        // name rather than indexing every clip on the track each time.
        guard !transitions.isEmpty else { return }
        var named = Set<String>()
        for t in transitions {
            if let id = t.fromClipID { named.insert(id) }
            if let id = t.toClipID { named.insert(id) }
        }
        var byID: [String: TimeRange] = [:]
        for index in clips.indices where named.contains(clips[index].id) {
            byID[clips[index].id] = clips[index].range
        }
        transitions.removeAll { t in
            let from = t.fromClipID.flatMap { byID[$0] }
            let to = t.toClipID.flatMap { byID[$0] }
            let dangling = (t.fromClipID != nil && from == nil) || (t.toClipID != nil && to == nil)
            if dangling { return true }
            if let from, let to, from.end != to.start {
                context.warn("Removed a \(t.type.rawValue) transition on \(name): its clips no longer meet.")
                return true
            }
            return false
        }
    }
}
