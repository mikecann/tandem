import Foundation

/// Who made an edit. Mike's edits in the app are credited to "user",
/// Tandem's own (new media found in the folder, a reload) to "system", and
/// anything else is an agent or a command line tool, whose edits wait in
/// the review log until he's looked at them.
public enum EditAuthor {
    public static let person = "user"
    public static let system = "system"

    /// Old files and journals can have an empty author, which was Mike too.
    public static func isPerson(_ author: String) -> Bool {
        author == person || author.isEmpty
    }

    public static func isAgent(_ author: String) -> Bool {
        !isPerson(author) && author != system
    }

    /// A name a caller gave, trimmed, or nil when it's blank. A blank
    /// `--author`, `TANDEM_AUTHOR=` (often an unset variable exported) or
    /// `"author": ""` is no name, not the empty author that means Mike.
    /// Trimmed the way HTTP headers are, so a name is the same on every route.
    public static func given(_ name: String?) -> String? {
        guard let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

/// A place an agent took something out: a stretch of the take cut by a
/// ripple delete, a clip lifted or deleted, a transition removed. There's
/// no clip left to highlight, so the timeline marks the join, pinned to
/// the clip after it so the mark moves when that clip does.
public struct ReviewRemoval: Codable, Equatable, Sendable {
    public var trackID: String
    /// Where the join was when it was recorded, for when the clip it's
    /// pinned to has gone as well.
    public var time: Time
    /// How much was taken out.
    public var duration: Time
    /// The clip the mark stays with: the one after the join, or the one
    /// before it when nothing follows.
    public var anchorClipID: String?
    /// The anchor's start for the clip after the join, its end for the one
    /// before.
    public var anchorEdge: ClipEdge?
    /// From that edge to the mark. Zero at a ripple delete's join; the
    /// width of the gap before the next clip for a lift.
    public var offset: Time
    /// The clips (or transition) it took from, so an undo that puts them
    /// back can be told apart from later edits.
    public var from: [String]

    public init(trackID: String, time: Time, duration: Time, anchorClipID: String? = nil, anchorEdge: ClipEdge? = nil, offset: Time = .zero, from: [String]) {
        self.trackID = trackID
        self.time = time
        self.duration = duration
        self.anchorClipID = anchorClipID
        self.anchorEdge = anchorEdge
        self.offset = offset
        self.from = from
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        trackID = try c.decode(String.self, forKey: .trackID)
        time = try c.decode(.time, or: .zero)
        duration = try c.decode(.duration, or: .zero)
        anchorClipID = try c.decodeIfPresent(String.self, forKey: .anchorClipID)
        anchorEdge = try c.decodeIfPresent(ClipEdge.self, forKey: .anchorEdge)
        offset = try c.decode(.offset, or: .zero)
        from = try c.decode(.from, or: [])
    }

    /// Where the mark is in `project`: beside its anchor wherever that has
    /// moved, or where it was recorded when the anchor's gone.
    public func time(in project: Project) -> Time {
        time(anchor: anchorClipID.flatMap { project.clip($0) }, end: project.duration)
    }

    /// The same, with the project's clips by ID: `project.clip` searches
    /// every track, which adds up over hundreds of cuts. `end` is the
    /// project's end (`Project.duration`).
    public func time(clips: [String: Clip], end: Time) -> Time {
        time(anchor: anchorClipID.flatMap { clips[$0] }, end: end)
    }

    /// Never past the end of the timeline. Cutting the ending off lifts
    /// the pieces after the new end, and each lift's offset says where its
    /// piece used to sit, which is now time that isn't there: the marks
    /// floated off past the last frame, where play can't reach to clear
    /// them. What was cut is cut from the end, so the mark goes there.
    ///
    /// Nor before the start: trims can bring an anchor closer to it than
    /// the offset back from it reaches (`stretch`).
    private func time(anchor clip: Clip?, end: Time) -> Time {
        max(min(position(anchor: clip), end), .zero)
    }

    /// What has to be checked to have checked this removal: the mark. One
    /// that would sit before the start no longer says where its gap is, only
    /// that it's between there and its anchor, so it's all of that. (Left at
    /// -0.27 s, no check could cover it and its batch was never handed back;
    /// held at zero alone, a check of the first second would do.)
    public func stretch(in project: Project) -> TimeRange {
        stretch(anchor: anchorClipID.flatMap { project.clip($0) }, end: project.duration)
    }

    func stretch(clips: [String: Clip], end: Time) -> TimeRange {
        stretch(anchor: anchorClipID.flatMap { clips[$0] }, end: end)
    }

    private func stretch(anchor clip: Clip?, end: Time) -> TimeRange {
        let mark = time(anchor: clip, end: end)
        guard let clip, position(anchor: clip) < .zero else { return TimeRange(start: mark, end: mark) }
        return TimeRange(start: .zero, end: min(anchorEdge == .end ? clip.end : clip.start, end))
    }

    /// Where the mark would be with the end not in the way. Re-pinning a
    /// mark whose anchor went uses this, so a mark held at the end goes
    /// back to its own place if the timeline grows past it again.
    func position(in project: Project) -> Time {
        position(anchor: anchorClipID.flatMap { project.clip($0) })
    }

    private func position(anchor clip: Clip?) -> Time {
        clip.map { (anchorEdge == .end ? $0.end : $0.start) + offset } ?? time
    }
}

/// One agent batch waiting for Mike's review: who, what and when, and the
/// clips it touched by ID, so the highlight follows them through later
/// moves and ripples.
public struct ReviewEntry: Codable, Equatable, Identifiable, Sendable {
    /// The revision the batch made. Revisions only go up, so it names the
    /// batch within the project.
    public var revision: Int
    public var label: String
    public var author: String
    public var date: Date
    public var added: [String]
    public var changed: [String]
    /// The clips in `added` and `changed` that have gone from the timeline
    /// since. They stay listed, out of sight, so one an undo puts back is
    /// highlighted again.
    public var away: [String]
    public var transitions: [String]
    public var removals: [ReviewRemoval]
    /// Fingerprints of the changed clips and transitions, and of what the
    /// removals took from, as they were before the batch (`ReviewDiff`). A
    /// clip changed because a highlighted one was joined onto it has its
    /// fingerprint from before that join (`ReviewLog.follow`).
    public var before: [String: String]

    public var id: Int { revision }

    public init(revision: Int, label: String, author: String, date: Date, changes: ReviewChanges) {
        self.revision = revision
        self.label = label
        self.author = author
        self.date = date
        added = changes.added
        changed = changes.changed
        away = []
        transitions = changes.transitions
        removals = changes.removals
        before = changes.before
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        revision = try c.decode(.revision, or: 0)
        label = try c.decode(.label, or: "Edit")
        author = try c.decode(.author, or: "agent")
        date = try c.decode(.date, or: Date(timeIntervalSince1970: 0))
        added = try c.decode(.added, or: [])
        changed = try c.decode(.changed, or: [])
        away = try c.decode(.away, or: [])
        transitions = try c.decode(.transitions, or: [])
        removals = try c.decode(.removals, or: [])
        before = try c.decode(.before, or: [:])
    }

    /// Nothing left to show: its clips are gone or were put back.
    public var isEmpty: Bool {
        clipIDs.isEmpty && transitions.isEmpty && removals.isEmpty
    }

    /// The clips it highlights: the ones on the timeline.
    public var clipIDs: [String] {
        guard !away.isEmpty else { return added + changed }
        let away = Set(away)
        return (added + changed).filter { !away.contains($0) }
    }
}

/// A thing an agent asks Mike to look at when it hands a round back: a
/// stretch of the timeline, a line saying what's there, and perhaps a
/// sentence more or a question. A round's edits can touch hundreds of
/// clips, and these are the few places the agent would have him watch
/// first. They live in the review log, not the project, so watching one
/// clears it the way it clears a highlight, Mark reviewed clears them all,
/// and nothing lands in his undo stack or an export.
public struct ReviewNote: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var author: String
    public var date: Date
    /// The revision the round was handed back at.
    public var revision: Int
    public var start: Time
    public var end: Time
    /// A few words: what to look at (at most 40 characters, so the card
    /// reads at a glance; the service refuses longer).
    public var name: String
    /// One short line more (at most 80 characters), or the question being asked.
    public var note: String?
    /// True when the agent wants an answer (a comment) rather than a look.
    public var question: Bool

    public init(id: String = IDs.make("look"), author: String, date: Date = Date(), revision: Int, start: Time, end: Time, name: String, note: String? = nil, question: Bool = false) {
        self.id = id
        self.author = author
        // Whole seconds, so the log reads back exactly as it was written.
        self.date = Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
        self.revision = revision
        self.start = start
        self.end = max(start, end)
        self.name = name
        self.note = note
        self.question = question
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(.id, or: IDs.make("look"))
        author = try c.decode(.author, or: "agent")
        date = try c.decode(.date, or: Date(timeIntervalSince1970: 0))
        revision = try c.decode(.revision, or: 0)
        start = try c.decode(.start, or: .zero)
        end = max(start, try c.decode(.end, or: start))
        name = try c.decode(.name, or: "Look here")
        note = try c.decodeIfPresent(String.self, forKey: .note)
        question = try c.decode(.question, or: false)
    }

    public var range: TimeRange { TimeRange(start: start, end: end) }
}

/// The agent edits Mike hasn't reviewed yet, kept in
/// `.tandem/<name>.review.json` beside the journal so it survives
/// restarts. `ReviewRecorder` keeps it as edits commit; Mark reviewed in
/// the app clears it. The things agents asked him to look at when they
/// handed back (`notes`) wait here too.
public struct ReviewLog: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    /// Oldest first.
    public var entries: [ReviewEntry]
    /// In timeline order.
    public var notes: [ReviewNote]

    public init(entries: [ReviewEntry] = [], notes: [ReviewNote] = []) {
        version = Self.currentVersion
        self.entries = entries
        self.notes = notes.sorted(by: Self.noteOrder)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(.version, or: Self.currentVersion)
        entries = try c.decode(.entries, or: [])
        notes = try c.decode(.notes, or: []).sorted(by: Self.noteOrder)
    }

    /// Nothing waits for Mike: no edits to review and nothing to look at.
    public var isEmpty: Bool { entries.isEmpty && notes.isEmpty }

    static func noteOrder(_ a: ReviewNote, _ b: ReviewNote) -> Bool {
        (a.start, a.end, a.id) < (b.start, b.end, b.id)
    }

    /// An agent handed a round back with these things to look at. They
    /// take the place of what the same agent handed back before, so the
    /// walkthrough is always about the latest round: anything it still
    /// wants looked at, it hands back again.
    public mutating func handBack(_ given: [ReviewNote], by author: String) {
        notes.removeAll { $0.author == author }
        notes += given
        notes.sort(by: Self.noteOrder)
    }

    /// Records a batch if an agent made it and it changed the timeline.
    /// Mike's own edits (and Tandem's) never are. A batch already here (the
    /// journal replaying one the log heard before a crash) isn't recorded
    /// twice.
    @discardableResult
    public mutating func record(label: String, author: String, revision: Int, date: Date = Date(), before: Project, after: Project) -> Bool {
        guard EditAuthor.isAgent(author) else { return false }
        guard !entries.contains(where: { $0.revision == revision && $0.label == label && $0.author == author }) else { return false }
        let changes = ReviewDiff.between(before, after)
        guard !changes.isEmpty else { return false }
        // Whole seconds, so the log reads back exactly as it was written.
        let second = Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
        entries.append(ReviewEntry(revision: revision, label: label, author: author, date: second, changes: changes))
        return true
    }

    /// Carries the highlights through an edit, whoever made it: both
    /// halves of a highlighted clip that was cut in two stay highlighted,
    /// a highlighted clip put back unchanged with a new ID (an agent
    /// rebuilding a track) stays highlighted, a highlighted clip joined
    /// onto the clip before it (a through-edit joined) highlights the clip
    /// that plays it now, and a removal whose anchor went is pinned again
    /// where its join is now.
    ///
    /// After an undo or a reload (`reverts`) only removals are pinned
    /// again, and a highlight a join takes in (a headless redo of one is a
    /// reload) only goes to a clip that was there already. The clips it
    /// puts back were all on the timeline before, and the ones that were
    /// highlighted then are still listed (`away`), so the rest are
    /// nobody's other half, however they line up: a clip a join took out
    /// comes back looking like the far half of the clip that was stretched
    /// over it.
    @discardableResult
    public mutating func follow(from before: Project, to after: Project, reverts: Bool = false) -> Bool {
        let movedNotes = followNotes(from: before, to: after)
        return followEntries(from: before, to: after, reverts: reverts) || movedNotes
    }

    /// Carries the things to look at through an edit the way the take
    /// moves: a stretch after a ripple delete comes up with it, one the
    /// delete took out closes to the join, and an undo puts it back.
    private mutating func followNotes(from before: Project, to after: Project) -> Bool {
        guard !notes.isEmpty, before.allTracks != after.allTracks else { return false }
        let take = before.allTracks.filter { $0.rippleMode == .cut }
        // The time map only knows the pieces an edit cut, so an undo that
        // puts a whole clip back is beyond it: it's the fallback, for a
        // moment whose media is no longer on the timeline at all.
        let map = ReviewDiff.Correspondence(before, after).map
        /// Where the frame of the take that played at `time` plays now.
        /// An end belongs to the clip before it, a start to the one after.
        func place(_ time: Time, end: Bool) -> Time {
            for track in take {
                guard let was = track.clips.first(where: { end ? $0.start < time && time <= $0.end : $0.start <= time && time < $0.end }),
                      case .media(let mediaID) = was.content, !was.freezeFrame, was.speed > 0,
                      let now = after.track(track.id) else { continue }
                let source = was.sourceStart + (time - was.start).scaled(by: was.speed)
                let plays = now.clips.first { clip in
                    guard case .media(let id) = clip.content, id == mediaID, !clip.freezeFrame, clip.speed > 0 else { return false }
                    return end ? clip.sourceStart < source && source <= clip.sourceEnd : clip.sourceStart <= source && source < clip.sourceEnd
                }
                if let plays { return ReviewDiff.timelineTime(ofSource: source, in: plays) }
            }
            return end ? map.end(time) : map.start(time)
        }
        var changed = false
        for index in notes.indices {
            let start = place(notes[index].start, end: false)
            let end = max(start, place(notes[index].end, end: true))
            guard start != notes[index].start || end != notes[index].end else { continue }
            notes[index].start = start
            notes[index].end = end
            changed = true
        }
        if changed { notes.sort(by: Self.noteOrder) }
        return changed
    }

    private mutating func followEntries(from before: Project, to after: Project, reverts: Bool) -> Bool {
        guard !entries.isEmpty else { return false }
        let remaining = Set(after.allTracks.flatMap { $0.clips.map(\.id) })
        let beforeIDs = Set(before.allTracks.flatMap { $0.clips.map(\.id) })
        // Highlights carry when something's new or a highlighted clip went,
        // and marks when a clip they're pinned to went. Otherwise there's
        // nothing to do.
        let tracked = Set(entries.flatMap(\.clipIDs))
        let anchors = Set(entries.flatMap { $0.removals.compactMap(\.anchorClipID) })
        let went = !tracked.isSubset(of: remaining)
        let carries = !reverts && (!remaining.subtracting(beforeIDs).isEmpty || went)
        guard carries || went || !anchors.isSubset(of: remaining) else { return false }
        let c = ReviewDiff.Correspondence(before, after)
        var changed = false
        // New clips that carry on a highlighted one: its right half, or it
        // put back the same.
        var successors: [(new: String, old: String)] = []
        if carries { successors = c.pieces.map { ($0.key, $0.value) } + c.replacements.map { ($0.key, $0.value) } }
        successors = successors.filter { tracked.contains($0.old) }.sorted { $0.new < $1.new }
        for (successor, original) in successors {
            for index in entries.indices {
                if entries[index].added.contains(original), !entries[index].added.contains(successor) {
                    entries[index].added.append(successor)
                    changed = true
                }
                if entries[index].changed.contains(original), !entries[index].changed.contains(successor) {
                    entries[index].changed.append(successor)
                    changed = true
                }
            }
        }
        // A highlighted clip joined onto the clip before it plays on in
        // that clip, which is highlighted as changed. Its fingerprint from
        // before the join lets an undo of the join take that off again
        // (`prune`), leaving the joined-on clip highlighted, back in place.
        let heirs = c.heirs.filter { tracked.contains($0.old) && (!reverts || beforeIDs.contains($0.new)) }
        if !heirs.isEmpty {
            let objects = ReviewFingerprint.Objects(before)
            for (heir, original) in heirs {
                for index in entries.indices where entries[index].added.contains(original) || entries[index].changed.contains(original) {
                    guard !entries[index].added.contains(heir), !entries[index].changed.contains(heir) else { continue }
                    entries[index].changed.append(heir)
                    if entries[index].before[heir] == nil { entries[index].before[heir] = objects.fingerprint(heir) }
                    changed = true
                }
            }
        }
        for index in entries.indices {
            for slot in entries[index].removals.indices {
                let removal = entries[index].removals[slot]
                guard let anchor = removal.anchorClipID, !remaining.contains(anchor) else { continue }
                var moved = removal
                moved.time = c.map.start(removal.position(in: before))
                entries[index].removals[slot] = ReviewDiff.pinned(moved, in: after)
                changed = true
            }
        }
        return changed
    }

    /// Drops what's no longer on the timeline to review: transitions that
    /// have gone. Clips that have gone are set aside (`away`) rather than
    /// dropped, since an undo can put them back. After an undo or a reload
    /// (`reverts`) it also drops changes whose clips are back as they were
    /// before the agent's batch, and removals whose clips came back, which
    /// is what undoing the batch does. Entries with nothing left to show go.
    @discardableResult
    public mutating func prune(in project: Project, reverts: Bool) -> Bool {
        guard !entries.isEmpty else { return false }
        let objects = ReviewFingerprint.Objects(project)
        var changed = false
        for index in entries.indices.reversed() {
            var entry = entries[index]
            let fingerprints = entry.before
            func putBack(_ id: String) -> Bool {
                guard reverts, let was = fingerprints[id] else { return false }
                return objects.fingerprint(id) == was
            }
            entry.changed.removeAll(where: putBack)
            entry.away = (entry.added + entry.changed).filter { !objects.hasClip($0) }
            entry.transitions.removeAll { !objects.hasTransition($0) || putBack($0) }
            if reverts {
                entry.removals.removeAll { !$0.from.isEmpty && $0.from.allSatisfy(putBack) }
            }
            let referenced = Set(entry.changed + entry.transitions + entry.removals.flatMap(\.from))
            entry.before = entry.before.filter { referenced.contains($0.key) }
            if entry.isEmpty {
                entries.remove(at: index)
                changed = true
            } else if entry != entries[index] {
                entries[index] = entry
                changed = true
            }
        }
        return changed
    }
}

// MARK: - Where the changes are

extension ReviewLog {
    /// One thing an agent changed, where it is on the timeline now.
    public struct Change: Equatable, Sendable {
        public enum Subject: Equatable, Sendable {
            case clip(String)
            case transition(String)
            /// Where it took something out of a track.
            case removal(trackID: String)
        }

        public var subject: Subject
        public var start: Time
        public var end: Time
        public var entry: ReviewEntry
    }

    /// The changes still waiting for review, where they are now, entry by
    /// entry: each entry's clips, then its transitions, then its removals.
    /// Clips and transitions that have gone since don't count.
    public func changes(in project: Project) -> [Change] {
        guard !isEmpty else { return [] }
        var clips: [String: Clip] = [:]
        var transitions: [String: Transition] = [:]
        for track in project.allTracks {
            for clip in track.clips { clips[clip.id] = clip }
            for transition in track.transitions { transitions[transition.id] = transition }
        }
        let end = clips.values.map(\.end).max() ?? .zero
        var found: [Change] = []
        for entry in entries {
            for id in entry.clipIDs {
                guard let clip = clips[id] else { continue }
                found.append(Change(subject: .clip(id), start: clip.start, end: clip.end, entry: entry))
            }
            for id in entry.transitions {
                guard let transition = transitions[id], let span = Self.span(of: transition, clips: clips) else { continue }
                found.append(Change(subject: .transition(id), start: span.start, end: span.end, entry: entry))
            }
            for removal in entry.removals {
                let stretch = removal.stretch(clips: clips, end: end)
                found.append(Change(subject: .removal(trackID: removal.trackID), start: stretch.start, end: stretch.end, entry: entry))
            }
        }
        return found
    }

    /// The stretches with changes in them, by start, merged where they're
    /// closer than `mergeGap`: the ruler's violet band, and what
    /// `tandem check --changed` looks at.
    public func changedRegions(in project: Project, mergeGap: Time = Time(seconds: 2)) -> [TimeRange] {
        let spans = changes(in: project).map { (start: $0.start, end: $0.end) }.sorted { ($0.start, $0.end) < ($1.start, $1.end) }
        var regions: [TimeRange] = []
        for span in spans {
            if let last = regions.last, span.start <= last.end + mergeGap {
                regions[regions.count - 1] = TimeRange(start: last.start, end: max(last.end, span.end))
            } else {
                regions.append(TimeRange(start: span.start, end: span.end))
            }
        }
        return regions
    }

    /// Clears what Mike has watched in the app: each clip and transition
    /// whose whole stretch lies in `watched` (give or take `slack` at
    /// either end, for starting play a moment late), and each cut he played
    /// across. Entries with nothing left go. Returns whether anything did.
    @discardableResult
    public mutating func markWatched(_ watched: [TimeRange], in project: Project, slack: Time = Time(seconds: 0.5)) -> Bool {
        guard !isEmpty, !watched.isEmpty else { return false }
        let seen = TimeRange.union(watched)
        func covered(_ start: Time, _ end: Time) -> Bool {
            // A stretch shorter than the slack needs its middle watched.
            var from = start + slack
            var to = end - slack
            if to <= from {
                from = start + Time(flicks: (end - start).flicks / 2)
                to = from
            }
            return seen.contains { $0.start <= from && to <= $0.end }
        }
        var clips: [String: Clip] = [:]
        var transitions: [String: Transition] = [:]
        for track in project.allTracks {
            for clip in track.clips { clips[clip.id] = clip }
            for transition in track.transitions { transitions[transition.id] = transition }
        }
        let end = project.duration
        var changed = false
        for index in entries.indices {
            var entry = entries[index]
            let watchedClips = Set(entry.clipIDs.filter { id in clips[id].map { covered($0.start, $0.end) } ?? false })
            entry.added.removeAll(where: watchedClips.contains)
            entry.changed.removeAll(where: watchedClips.contains)
            entry.transitions.removeAll { id in
                guard let transition = transitions[id], let span = Self.span(of: transition, clips: clips) else { return false }
                return covered(span.start, span.end)
            }
            // A cut is a moment: watched when play went across it. This
            // runs every frame while playing, so the clips come from the
            // table above rather than a search of the project per cut.
            // A cut at the very end can't be played across, only up to,
            // so reaching the end is enough there, give or take a frame or
            // two, as play can stop just short of the last one. A cut just
            // before the end still has to be reached.
            // One that's a whole stretch (`ReviewRemoval.stretch`) is watched
            // like a clip.
            entry.removals.removeAll { removal in
                let stretch = removal.stretch(clips: clips, end: end)
                if stretch.start < stretch.end { return covered(stretch.start, stretch.end) }
                let at = removal.time(clips: clips, end: end)
                let reach = Time(seconds: 0.25)
                let slack = Time(seconds: 0.1)
                let before = max(at - reach, .zero)
                let after = at >= end ? end - slack : min(at + reach, max(at, end - slack))
                return seen.contains { $0.start <= before && after <= $0.end }
            }
            if entry != entries[index] {
                entries[index] = entry
                changed = true
            }
        }
        let before = entries.count
        entries.removeAll(where: \.isEmpty)
        // A thing to look at is looked at once its stretch has been watched.
        let notesBefore = notes.count
        notes.removeAll { covered($0.start, $0.end) }
        return changed || entries.count != before || notes.count != notesBefore
    }

    /// The time a transition plays over: centred on its cut, or at the
    /// head or tail it fades.
    static func span(of transition: Transition, clips: [String: Clip]) -> (start: Time, end: Time)? {
        let from = transition.fromClipID.flatMap { clips[$0] }
        let to = transition.toClipID.flatMap { clips[$0] }
        switch (from, to) {
        case let (from?, _?):
            let start = from.end - Time(flicks: transition.duration.flicks / 2)
            return (start, start + transition.duration)
        case let (from?, nil):
            return (from.end - transition.duration, from.end)
        case let (nil, to?):
            return (to.start, to.start + transition.duration)
        case (nil, nil):
            return nil
        }
    }
}

// MARK: - Reading and writing

extension ReviewLog {
    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    /// The log at `url`, or an empty one when there's none or it can't be
    /// read: a broken review log mustn't stop a project opening.
    public static func load(from url: URL) -> ReviewLog {
        guard let data = try? Data(contentsOf: url), let log = try? decoder().decode(ReviewLog.self, from: data) else { return ReviewLog() }
        return log
    }

    /// Writes the log atomically, or removes the file once nothing waits.
    public func save(to url: URL) throws {
        if isEmpty {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            return
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.encoder().encode(self).write(to: url, options: .atomic)
    }
}

// MARK: - What a batch did

/// What one batch did to the timeline, clip by clip.
public struct ReviewChanges: Equatable, Sendable {
    /// Clips it put on the timeline.
    public var added: [String] = []
    /// Clips whose content changed, or whose timing did beyond riding
    /// along with a ripple.
    public var changed: [String] = []
    /// Transitions it added or changed.
    public var transitions: [String] = []
    /// Places it took something out.
    public var removals: [ReviewRemoval] = []
    /// Fingerprints of the changed clips and transitions, and of what the
    /// removals took from, as they were before.
    public var before: [String: String] = [:]

    public init() {}

    public var isEmpty: Bool {
        added.isEmpty && changed.isEmpty && transitions.isEmpty && removals.isEmpty
    }
}

/// Works out what a batch did by comparing the project before and after
/// it, clip by clip.
///
/// The hard part is telling an edit from its side effects. A ripple delete
/// in the take moves every clip after it, cuts the take clip it runs
/// through in two (the right half gets a new ID) and shortens a music bed
/// over it; none of that is news, only the join is. So:
///
/// - A new clip that carries on the media of a clip that's still there,
///   with the same settings, is that clip's other half, not an addition.
/// - The take (the `cut` tracks) is what everything else is placed
///   against. Its surviving media gives a map from old times to new ones,
///   and a clip off the take that moved exactly as the take around it did
///   rode along with a ripple. One that moved any other way was moved.
/// - Media the take lost is a removal at the join, where the map puts it.
/// - An agent that rebuilds a track puts most clips back as they were with
///   new IDs. One put back the same, where it was, is the same clip.
/// - Joining a through-edit (`ThroughEdits`) plays exactly what was there,
///   so the old timeline is read as if the clips an edit joined were one
///   clip already (`Joins`): the joined clip is that clip, and the clips it
///   took in haven't gone.
public enum ReviewDiff {
    /// Differences smaller than this are rounding, not edits.
    static let tolerance = Time(seconds: 0.002)

    struct Placed {
        var clip: Clip
        var trackID: String
    }

    struct PlacedTransition {
        var transition: Transition
        var trackID: String
    }

    /// A stretch of take media that went, in the old timeline's time.
    struct TakeCut {
        var trackID: String
        var range: TimeRange
        var clipID: String
    }

    /// How the clips and transitions before an edit correspond to the ones
    /// after it.
    struct Correspondence {
        let old: [String: Placed]
        let new: [String: Placed]
        /// The `cut` tracks, before the edit.
        let take: Set<String>
        /// New clip ID to the clip it's the right half of.
        let pieces: [String: String]
        /// Clip ID to the right halves it was cut into.
        let families: [String: [Clip]]
        let map: ReviewTimeMap
        let takeCuts: [TakeCut]
        /// New clip ID to the clip it was put back in place of, the same.
        let replacements: [String: String]
        let oldTransitions: [String: PlacedTransition]
        let newTransitions: [String: PlacedTransition]
        /// New transition ID to the one it was put back in place of.
        let transitionReplacements: [String: String]
        /// Clips the edit joined onto the clip before them (`Joins`), to
        /// that clip's ID. They're in `old` as part of it.
        let onto: [String: String]
        /// New clips that play what one of those played: the clip it was
        /// joined onto, a piece of that, or the clip put back in its place.
        let heirs: [(new: String, old: String)]

        init(_ before: Project, _ after: Project) {
            var old = ReviewDiff.index(before)
            let new = ReviewDiff.index(after)
            // Through-edits the edit joined count as joined before it.
            let joins = Joins(before, after, old: old, new: new)
            let joinedOn = joins.onto.keys.compactMap { old[$0] }
            if !joins.onto.isEmpty { old = ReviewDiff.index(joins.before) }
            let take = Set(before.allTracks.filter { $0.rippleMode == .cut }.map(\.id))
            var pieces: [String: String] = [:]
            for track in after.allTracks {
                guard let oldTrack = joins.before.track(track.id) else { continue }
                for clip in track.clips where old[clip.id] == nil {
                    if let original = ReviewDiff.original(ofPiece: clip, among: oldTrack.clips, new: new) { pieces[clip.id] = original }
                }
            }
            var families: [String: [Clip]] = [:]
            for (pieceID, originalID) in pieces.sorted(by: { $0.key < $1.key }) {
                if let piece = new[pieceID] { families[originalID, default: []].append(piece.clip) }
            }
            let (map, cuts) = ReviewDiff.timeMap(before: joins.before, take: take, new: new, families: families)

            // Clips that went and clips that came, paired where one was put
            // back as the other was, where it was.
            var gone: [String: [Placed]] = [:]
            for (id, was) in old where new[id] == nil && families[id] == nil { gone[was.trackID, default: []].append(was) }
            var replacements: [String: String] = [:]
            if !gone.isEmpty {
                let fresh = new.values.filter { old[$0.clip.id] == nil && pieces[$0.clip.id] == nil }.sorted { ($0.clip.start, $0.clip.id) < ($1.clip.start, $1.clip.id) }
                for now in fresh {
                    guard let candidates = gone[now.trackID],
                          let match = candidates.firstIndex(where: { ReviewDiff.same($0.clip, now.clip, map: map) }) else { continue }
                    replacements[now.clip.id] = candidates[match].clip.id
                    gone[now.trackID]?.remove(at: match)
                }
            }
            let replaced = Set(replacements.values)

            let oldTransitions = ReviewDiff.transitions(in: before)
            let newTransitions = ReviewDiff.transitions(in: after)
            var transitionReplacements: [String: String] = [:]
            var goneTransitions = oldTransitions.filter { newTransitions[$0.key] == nil }
            if !goneTransitions.isEmpty {
                for (id, now) in newTransitions.sorted(by: { $0.key < $1.key }) where oldTransitions[id] == nil {
                    guard let cut = ReviewDiff.cutTime(of: now.transition, in: after) else { continue }
                    let match = goneTransitions.sorted { $0.key < $1.key }.first { _, was in
                        was.trackID == now.trackID && ReviewDiff.looksSame(was.transition, now.transition)
                            && ReviewDiff.cutTime(of: was.transition, in: before).map { ReviewDiff.near(map.start($0), cut) } == true
                    }
                    guard let match else { continue }
                    transitionReplacements[id] = match.key
                    goneTransitions.removeValue(forKey: match.key)
                }
            }

            // What became of the clip each joined-on clip went into: it's
            // still there, cut into pieces or put back with a new ID. Those
            // that play some of what the joined-on clip played now hold it.
            var heirs: [(new: String, old: String)] = []
            if !joinedOn.isEmpty {
                var line: [String: [String]] = [:]
                for (piece, original) in pieces { line[original, default: []].append(piece) }
                for (now, original) in replacements { line[original, default: []].append(now) }
                for was in joinedOn {
                    guard let first = joins.onto[was.clip.id] else { continue }
                    var candidates = line[first] ?? []
                    if new[first]?.trackID == was.trackID { candidates.append(first) }
                    for id in candidates where new[id].map({ ReviewDiff.plays($0.clip, someOf: was.clip) }) == true {
                        heirs.append((id, was.clip.id))
                    }
                }
                heirs.sort { ($0.new, $0.old) < ($1.new, $1.old) }
            }

            self.old = old
            self.new = new
            self.take = take
            self.pieces = pieces
            self.families = families
            self.map = map
            self.takeCuts = cuts.filter { !replaced.contains($0.clipID) }
            self.replacements = replacements
            self.oldTransitions = oldTransitions
            self.newTransitions = newTransitions
            self.transitionReplacements = transitionReplacements
            self.onto = joins.onto
            self.heirs = heirs
        }
    }

    /// The through-edits an edit joined (`ThroughEdits`): runs of clips that
    /// played one file straight through, which one clip plays now. The join
    /// command makes them, and so does lifting the clip after a cut and
    /// trimming the one before it over where it was.
    struct Joins {
        /// The timeline before the edit with each run as the one clip
        /// joining it makes, under the ID of its first clip.
        private(set) var before: Project
        /// The clips joined onto the first of their run, to its ID.
        private(set) var onto: [String: String] = [:]

        init(_ before: Project, _ after: Project, old: [String: Placed], new: [String: Placed]) {
            self.before = before
            // Joining takes clips off the timeline: an edit that took none
            // off joined none.
            guard old.keys.contains(where: { new[$0] == nil }) else { return }
            // What `ThroughEdits` would join, on the timeline before the
            // edit. A transition the edit took away is reviewed as a removal
            // of its own, so only those still there can stop a join, and a
            // lock doesn't change what plays.
            var judged = before
            let kept = Set(after.allTracks.flatMap { $0.transitions.map(\.id) })
            for location in judged.trackLocations {
                judged[location].locked = false
                judged[location].transitions.removeAll { !kept.contains($0.id) }
            }
            let joiner = ThroughEdits.Joiner(judged)
            var joined: [String: [Clip]] = [:]
            for (t, track) in joiner.tracks.enumerated() where track.clips.contains(where: { new[$0.id] == nil }) {
                guard let now = after.track(track.id) else { continue }
                // A run plays on in the clip still under its first clip's
                // ID, or in a new one.
                let fresh = now.clips.filter { old[$0.id] == nil }
                var clips: [Clip] = []
                var index = 0
                while index < track.clips.count {
                    var run = track.clips[index]
                    let players = new[run.id].map { $0.trackID == track.id ? fresh + [$0.clip] : fresh } ?? fresh
                    var next = index + 1
                    // Each clip after it that went joins the run when a clip
                    // plays the file on across the cut into it, and joining
                    // it on plays the same.
                    while next < track.clips.count, new[track.clips[next].id] == nil {
                        let right = track.clips[next]
                        guard players.contains(where: { ReviewDiff.plays($0, across: run, right) }),
                              case .success(let clip) = joiner.pair(run, right, on: t) else { break }
                        onto[right.id] = run.id
                        run = clip
                        next += 1
                    }
                    clips.append(run)
                    index = next
                }
                if clips.count < track.clips.count { joined[track.id] = clips }
            }
            for location in self.before.trackLocations {
                if let clips = joined[self.before[location].id] { self.before[location].clips = clips }
            }
        }
    }

    public static func between(_ before: Project, _ after: Project) -> ReviewChanges {
        let c = Correspondence(before, after)
        let (old, new, map) = (c.old, c.new, c.map)
        let replaced = Set(c.replacements.values)

        var changed = Set<String>()
        for (id, was) in old {
            guard let now = new[id] else { continue }
            if isChanged(was, now, pieces: c.families[id] ?? [], isTake: c.take.contains(was.trackID), map: map) {
                changed.insert(id)
            }
        }
        // Halves of a clip off the take that didn't stay with their media.
        for (originalID, list) in c.families {
            guard let original = old[originalID], !c.take.contains(original.trackID) else { continue }
            for piece in list where !stayed(piece, from: original.clip, map: map) { changed.insert(piece.id) }
        }
        // A new look on a file changes every clip of it.
        let relooked = Set(after.media.filter { item in before.media(item.id).map { $0.look != item.look } ?? false }.map(\.id))
        if !relooked.isEmpty {
            for (id, now) in new where (old[id] != nil || c.replacements[id] != nil) && now.clip.mediaID.map(relooked.contains) == true {
                changed.insert(id)
            }
        }
        let added = Set(new.keys.filter { old[$0] == nil && c.pieces[$0] == nil && c.replacements[$0] == nil })

        var changes = ReviewChanges()
        func position(_ id: String) -> (Time, String) { (new[id]?.clip.start ?? .zero, id) }
        changes.added = added.sorted { position($0) < position($1) }
        changes.changed = changed.sorted { position($0) < position($1) }
        let beforeObjects = ReviewFingerprint.Objects(before)
        for id in changes.changed where old[id] != nil {
            changes.before[id] = beforeObjects.fingerprint(id)
        }

        // Transitions added or changed. Their clip IDs change when a clip is
        // cut, so only what they look like counts.
        var transitionIDs: [String] = []
        for (id, now) in c.newTransitions where c.transitionReplacements[id] == nil {
            guard let was = c.oldTransitions[id] else {
                transitionIDs.append(id)
                continue
            }
            if !looksSame(was.transition, now.transition) {
                transitionIDs.append(id)
                changes.before[id] = beforeObjects.fingerprint(id)
            }
        }
        changes.transitions = transitionIDs.sorted()

        // Removals: what the take lost, clips off the take that went, and
        // transitions that went. Taking from clips the edit joined (`Joins`)
        // took from all of them.
        let runs = Dictionary(grouping: c.onto.sorted { $0.key < $1.key }, by: { $0.value }).mapValues { $0.map(\.key) }
        func from(_ id: String) -> [String] { [id] + (runs[id] ?? []) }
        var removals: [ReviewRemoval] = c.takeCuts.map {
            ReviewRemoval(trackID: $0.trackID, time: map.start($0.range.start), duration: $0.range.duration, from: from($0.clipID))
        }
        for (id, was) in old where new[id] == nil && c.families[id] == nil && !c.take.contains(was.trackID) && !replaced.contains(id) {
            removals.append(ReviewRemoval(trackID: was.trackID, time: map.start(was.clip.start), duration: was.clip.duration, from: from(id)))
        }
        let replacedTransitions = Set(c.transitionReplacements.values)
        for (id, was) in c.oldTransitions where c.newTransitions[id] == nil && !replacedTransitions.contains(id) {
            guard let cut = cutTime(of: was.transition, in: before) else { continue }
            removals.append(ReviewRemoval(trackID: was.trackID, time: map.start(cut), duration: .zero, from: [id]))
        }
        removals = merged(removals)
        // Something new starting where something went replaced it; the new
        // clip's highlight says so.
        let addedByTrack = Dictionary(grouping: added.compactMap { new[$0] }, by: \.trackID)
        removals.removeAll { removal in
            addedByTrack[removal.trackID]?.contains { $0.clip.start - tolerance <= removal.time && removal.time < $0.clip.end - tolerance } ?? false
        }
        changes.removals = removals.map { pinned($0, in: after) }.sorted { ($0.time, $0.trackID) < ($1.time, $1.trackID) }
        for removal in changes.removals {
            for id in removal.from where changes.before[id] == nil {
                changes.before[id] = beforeObjects.fingerprint(id)
            }
        }
        return changes
    }

    // MARK: Pieces

    static func index(_ project: Project) -> [String: Placed] {
        var result: [String: Placed] = [:]
        for track in project.allTracks {
            for clip in track.clips { result[clip.id] = Placed(clip: clip, trackID: track.id) }
        }
        return result
    }

    /// The clip `piece` was cut from: one on the same track, still there,
    /// with the same settings, whose media carries on into the piece.
    private static func original(ofPiece piece: Clip, among candidates: [Clip], new: [String: Placed]) -> String? {
        let shape = splitSignature(piece)
        for was in candidates {
            guard let survivor = new[was.id]?.clip, piece.start >= survivor.start else { continue }
            guard splitSignature(was) == shape || splitSignature(survivor) == shape else { continue }
            if was.freezeFrame {
                if near(piece.sourceStart, was.sourceStart) { return was.id }
                continue
            }
            if piece.sourceStart >= survivor.sourceEnd - tolerance, piece.sourceEnd <= was.sourceEnd + tolerance {
                return was.id
            }
        }
        return nil
    }

    /// Whether `clip` plays the file on across the cut between `left` and
    /// `right`: from before `left` stops in it to after `right` starts.
    static func plays(_ clip: Clip, across left: Clip, _ right: Clip) -> Bool {
        clip.mediaID == left.mediaID && !clip.freezeFrame && clip.speed == left.speed
            && clip.sourceStart < left.sourceEnd - tolerance && clip.sourceEnd > right.sourceStart + tolerance
    }

    /// Whether `clip` plays any of the part of the file `other` played.
    static func plays(_ clip: Clip, someOf other: Clip) -> Bool {
        clip.mediaID == other.mediaID && !clip.freezeFrame
            && clip.sourceStart < other.sourceEnd - tolerance && clip.sourceEnd > other.sourceStart + tolerance
    }

    /// Whether `now` is `was` put back unchanged, where the edit moved its
    /// time to.
    private static func same(_ was: Clip, _ now: Clip, map: ReviewTimeMap) -> Bool {
        // The cheap tests first: a rebuilt track pairs dozens of clips.
        near(now.duration, was.duration) && near(now.sourceStart, was.sourceStart) && now.content == was.content
            && near(now.start, map.start(was.start))
            && signature(was) == signature(now) && was.keyframes == now.keyframes
            && was.audio?.fadeIn ?? .zero == now.audio?.fadeIn ?? .zero && was.audio?.fadeOut ?? .zero == now.audio?.fadeOut ?? .zero
    }

    // MARK: The take

    /// The map from the take's surviving media, and the take media that
    /// went.
    private static func timeMap(before: Project, take: Set<String>, new: [String: Placed], families: [String: [Clip]]) -> (ReviewTimeMap, [TakeCut]) {
        var segments: [ReviewTimeMap.Segment] = []
        var cuts: [TakeCut] = []
        for track in before.allTracks where take.contains(track.id) {
            for was in track.clips {
                var family = families[was.id] ?? []
                if let survivor = new[was.id], survivor.trackID == track.id { family.append(survivor.clip) }
                // A clip still where it was hasn't moved the time around it,
                // whatever it shows now (a slip): the rest stays put too.
                if family.count == 1, let survivor = family.first, survivor.id == was.id,
                   near(survivor.start, was.start), near(survivor.duration, was.duration) {
                    segments.append(ReviewTimeMap.Segment(oldStart: was.start, oldEnd: was.end, newStart: survivor.start, newEnd: survivor.end))
                    continue
                }
                // A still frame has no media to follow; its own clip is all.
                if was.freezeFrame || was.speed <= 0 || was.sourceDuration <= tolerance {
                    if let survivor = family.first(where: { $0.id == was.id }) {
                        segments.append(ReviewTimeMap.Segment(oldStart: was.start, oldEnd: was.end, newStart: survivor.start, newEnd: survivor.end))
                    } else if family.isEmpty {
                        cuts.append(TakeCut(trackID: track.id, range: was.range, clipID: was.id))
                    }
                    continue
                }
                var kept: [(Time, Time)] = []
                for member in family where !member.freezeFrame && member.speed > 0 {
                    let lower = max(was.sourceStart, member.sourceStart)
                    let upper = min(was.sourceEnd, member.sourceEnd)
                    guard upper > lower else { continue }
                    kept.append((lower, upper))
                    segments.append(ReviewTimeMap.Segment(
                        oldStart: timelineTime(ofSource: lower, in: was), oldEnd: timelineTime(ofSource: upper, in: was),
                        newStart: timelineTime(ofSource: lower, in: member), newEnd: timelineTime(ofSource: upper, in: member)
                    ))
                }
                // Media only counts as taken out when the clip got shorter:
                // a slip shows other media in the same time, which makes
                // the clip changed rather than leaving a join.
                let playing = family.reduce(Time.zero) { $0 + $1.duration }
                guard playing < was.duration - tolerance else { continue }
                for gap in uncovered(was.sourceStart, was.sourceEnd, kept) where gap.1 - gap.0 > tolerance {
                    let range = TimeRange(start: timelineTime(ofSource: gap.0, in: was), end: timelineTime(ofSource: gap.1, in: was))
                    cuts.append(TakeCut(trackID: track.id, range: range, clipID: was.id))
                }
            }
        }
        return (ReviewTimeMap(segments), cuts)
    }

    /// Where media time `source` plays on the timeline in `clip`.
    static func timelineTime(ofSource source: Time, in clip: Clip) -> Time {
        guard !clip.freezeFrame, clip.speed > 0 else { return clip.start }
        return clip.start + (source - clip.sourceStart).scaled(by: 1 / clip.speed)
    }

    /// The parts of `lower..<upper` that none of `kept` covers.
    private static func uncovered(_ lower: Time, _ upper: Time, _ kept: [(Time, Time)]) -> [(Time, Time)] {
        var gaps: [(Time, Time)] = []
        var cursor = lower
        for (start, end) in kept.sorted(by: { $0.0 < $1.0 }) {
            if start > cursor { gaps.append((cursor, min(start, upper))) }
            cursor = max(cursor, end)
        }
        if cursor < upper { gaps.append((cursor, upper)) }
        return gaps
    }

    // MARK: Changed or not

    private static func isChanged(_ was: Placed, _ now: Placed, pieces: [Clip], isTake: Bool, map: ReviewTimeMap) -> Bool {
        if was.trackID != now.trackID { return true }
        let a = was.clip
        let b = now.clip
        if signature(a) != signature(b) { return true }
        let retimed = a.duration != b.duration || a.sourceStart != b.sourceStart || !pieces.isEmpty
        if !fadesExplained(a, b, retimed: retimed) || !keyframesExplained(a, b, retimed: retimed) { return true }
        if isTake {
            // The take is what everything else is measured against, so its
            // moving is the map itself. New media showing (an end pulled
            // out, a slip) is a change.
            return ([b] + pieces).contains { showsMore(than: a, $0) }
        }
        guard near(b.start, map.start(a.start)), near(b.sourceStart, a.sourceStart) else { return true }
        // The halves of a cut clip are checked on their own.
        guard pieces.isEmpty else { return false }
        // Where a ripple cut the take under it, a clip loses as much from
        // its end; where time opened after its start, it keeps its length.
        return !(near(b.end, map.end(a.end)) || near(b.duration, a.duration))
    }

    private static func showsMore(than original: Clip, _ member: Clip) -> Bool {
        member.sourceStart < original.sourceStart - tolerance || member.sourceEnd > original.sourceEnd + tolerance
    }

    /// Whether the right half of a clip off the take stayed where its
    /// media was, as the take moved.
    private static func stayed(_ piece: Clip, from original: Clip, map: ReviewTimeMap) -> Bool {
        near(piece.start, map.start(timelineTime(ofSource: piece.sourceStart, in: original)))
    }

    /// Everything about a clip but where it is and which part of the media
    /// it plays, and the things edits change as a side effect: fades and
    /// keyframes (checked on their own), the link group, name and tags.
    static func signature(_ clip: Clip) -> Clip {
        var shape = clip
        shape.id = ""
        shape.name = nil
        shape.start = .zero
        shape.duration = .zero
        shape.sourceStart = .zero
        shape.linkGroup = nil
        shape.keyframes = [:]
        shape.tags = []
        if var audio = shape.audio {
            audio.fadeIn = .zero
            audio.fadeOut = .zero
            shape.audio = audio
        }
        return shape
    }

    /// The signature a cut leaves the same on both halves: a cut also
    /// drops the title animations at the cut.
    static func splitSignature(_ clip: Clip) -> Clip {
        var shape = signature(clip)
        if case .text(var text) = shape.content {
            text.animationIn = nil
            text.animationOut = nil
            shape.content = .text(text)
        }
        return shape
    }

    /// Fades a cut or a trim cleared or shortened, which isn't news.
    private static func fadesExplained(_ a: Clip, _ b: Clip, retimed: Bool) -> Bool {
        let old = (a.audio?.fadeIn ?? .zero, a.audio?.fadeOut ?? .zero)
        let new = (b.audio?.fadeIn ?? .zero, b.audio?.fadeOut ?? .zero)
        if old == new { return true }
        guard retimed else { return false }
        func shortened(_ was: Time, _ now: Time) -> Bool { now == was || now == .zero || now == min(was, b.duration) }
        return shortened(old.0, new.0) && shortened(old.1, new.1)
    }

    /// Keyframes a trim or a cut moved with the clip's media and dropped
    /// where the clip no longer reaches: the same keyframes, measured from
    /// the media rather than the clip's start.
    private static func keyframesExplained(_ a: Clip, _ b: Clip, retimed: Bool) -> Bool {
        if a.keyframes == b.keyframes { return true }
        guard retimed else { return false }
        func anchored(_ keyframe: Keyframe, in clip: Clip) -> Time {
            clip.freezeFrame ? clip.start + keyframe.time : clip.sourceStart + keyframe.time.scaled(by: clip.speed)
        }
        for (path, list) in b.keyframes {
            guard let olds = a.keyframes[path] else { return false }
            for keyframe in list {
                let at = anchored(keyframe, in: b)
                let same = olds.contains { near(anchored($0, in: a), at) && $0.value == keyframe.value && $0.interpolation == keyframe.interpolation }
                if !same { return false }
            }
        }
        return true
    }

    // MARK: Transitions and removals

    private static func transitions(in project: Project) -> [String: PlacedTransition] {
        var result: [String: PlacedTransition] = [:]
        for track in project.allTracks {
            for transition in track.transitions { result[transition.id] = PlacedTransition(transition: transition, trackID: track.id) }
        }
        return result
    }

    /// What a transition looks like: its clips don't count, since cutting
    /// one of them hands the transition to its right half.
    private static func looksSame(_ a: Transition, _ b: Transition) -> Bool {
        a.type == b.type && a.direction == b.direction && a.duration == b.duration
    }

    /// The cut a transition sits on, or the head or tail it fades.
    private static func cutTime(of transition: Transition, in project: Project) -> Time? {
        if let from = transition.fromClipID.flatMap(project.clip) { return from.end }
        if let to = transition.toClipID.flatMap(project.clip) { return to.start }
        return nil
    }

    /// One removal per track and place: a ripple delete across two clips
    /// of a track takes from both.
    private static func merged(_ removals: [ReviewRemoval]) -> [ReviewRemoval] {
        var result: [ReviewRemoval] = []
        for removal in removals.sorted(by: { ($0.trackID, $0.time) < ($1.trackID, $1.time) }) {
            if let last = result.last, last.trackID == removal.trackID, near(last.time, removal.time) {
                result[result.count - 1].duration += removal.duration
                result[result.count - 1].from += removal.from.filter { !last.from.contains($0) }
            } else {
                result.append(removal)
            }
        }
        return result
    }

    /// Pins a removal to the clip after its join on its track, or the clip
    /// before it when nothing follows.
    static func pinned(_ removal: ReviewRemoval, in project: Project) -> ReviewRemoval {
        var removal = removal
        removal.anchorClipID = nil
        removal.anchorEdge = nil
        removal.offset = .zero
        guard let track = project.track(removal.trackID) else { return removal }
        let time = removal.time
        if let next = track.clips.first(where: { $0.start >= time - tolerance }) {
            removal.anchorClipID = next.id
            removal.anchorEdge = .start
            removal.offset = time - next.start
        } else if let previous = track.clips.last(where: { $0.end <= time + tolerance }) {
            removal.anchorClipID = previous.id
            removal.anchorEdge = .end
            removal.offset = time - previous.end
        }
        return removal
    }

    static func near(_ a: Time, _ b: Time) -> Bool {
        abs(a.flicks - b.flicks) <= tolerance.flicks
    }
}

/// Where old times land after an edit, from the take's surviving media:
/// each piece of it is a segment from where it played to where it plays
/// now. Between segments, time keeps the shift of the take before it
/// unless that would run past the take after it, which is where a ripple
/// delete collapses the time it removed to the join.
struct ReviewTimeMap {
    struct Segment {
        var oldStart: Time
        var oldEnd: Time
        var newStart: Time
        var newEnd: Time

        func map(_ time: Time) -> Time {
            let oldLength = oldEnd - oldStart
            let newLength = newEnd - newStart
            if oldLength == newLength { return newStart + (time - oldStart) }
            guard oldLength > .zero else { return newStart }
            let fraction = Double((time - oldStart).flicks) / Double(oldLength.flicks)
            return newStart + Time(flicks: Int64((Double(newLength.flicks) * fraction).rounded()))
        }
    }

    let segments: [Segment]

    init(_ segments: [Segment]) {
        // The take's tracks are cut together, so most segments come three
        // times over; one of each is enough.
        var unique: [Segment] = []
        for segment in segments.sorted(by: { ($0.oldStart, $0.newStart, $0.oldEnd) < ($1.oldStart, $1.newStart, $1.oldEnd) }) {
            if let last = unique.last, last.oldStart == segment.oldStart, last.oldEnd == segment.oldEnd,
               last.newStart == segment.newStart, last.newEnd == segment.newEnd { continue }
            unique.append(segment)
        }
        self.segments = unique
    }

    /// Where a clip starting at `time` would start now.
    func start(_ time: Time) -> Time {
        if let segment = segments.first(where: { $0.oldStart <= time && time < $0.oldEnd }) { return segment.map(time) }
        return between(time)
    }

    /// Where a clip ending at `time` would end now: the same, but an end
    /// belongs to the take before it.
    func end(_ time: Time) -> Time {
        if let segment = segments.first(where: { $0.oldStart < time && time <= $0.oldEnd }) { return segment.map(time) }
        return between(time)
    }

    private func between(_ time: Time) -> Time {
        var before: Segment?
        var after: Segment?
        for segment in segments {
            if segment.oldEnd <= time, before.map({ segment.oldEnd > $0.oldEnd }) ?? true { before = segment }
            if segment.oldStart > time, after == nil { after = segment }
        }
        switch (before, after) {
        case let (before?, after?):
            return min(time + (before.newEnd - before.oldEnd), after.newStart)
        case let (before?, nil):
            return time + (before.newEnd - before.oldEnd)
        case let (nil, after?):
            return max(.zero, time + (after.newStart - after.oldStart))
        case (nil, nil):
            return time
        }
    }
}

/// A stable fingerprint of a clip or transition, to recognise one put back
/// exactly as it was. A clip's includes its file's look, which changes how
/// it looks without changing the clip.
enum ReviewFingerprint {
    /// A project's clips and transitions by ID, for fingerprinting several.
    struct Objects {
        private var clips: [String: Clip] = [:]
        private var transitions: [String: Transition] = [:]
        private var looks: [String: [Effect]] = [:]
        private let encoder: JSONEncoder = {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return encoder
        }()

        init(_ project: Project) {
            for track in project.allTracks {
                for clip in track.clips { clips[clip.id] = clip }
                for transition in track.transitions { transitions[transition.id] = transition }
            }
            for item in project.media where !item.look.isEmpty { looks[item.id] = item.look }
        }

        func hasClip(_ id: String) -> Bool { clips[id] != nil }
        func hasTransition(_ id: String) -> Bool { transitions[id] != nil }

        func fingerprint(_ id: String) -> String? {
            if let clip = clips[id] {
                guard var data = try? encoder.encode(clip) else { return nil }
                if let look = clip.mediaID.flatMap({ looks[$0] }), let encoded = try? encoder.encode(look) { data.append(encoded) }
                return ReviewFingerprint.hash(data)
            }
            if let transition = transitions[id], let data = try? encoder.encode(transition) {
                return ReviewFingerprint.hash(data)
            }
            return nil
        }
    }

    /// FNV-1a, 64 bits, as hex: stable across launches, unlike `Hasher`.
    static func hash(_ data: Data) -> String {
        var value: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in data {
            value ^= UInt64(byte)
            value = value &* 0x0000_0100_0000_01b3
        }
        return String(value, radix: 16)
    }
}
