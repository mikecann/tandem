import Foundation

public struct ValidationIssue: Codable, Equatable, Sendable {
    public enum Severity: String, Codable, Sendable { case error, warning }

    public var severity: Severity
    public var message: String
    /// The clip, track, transition or media the issue is about.
    public var objectID: String?

    public init(_ severity: Severity, _ message: String, objectID: String? = nil) {
        self.severity = severity
        self.message = message
        self.objectID = objectID
    }
}

/// Checks the invariants every command must keep. The coordinator refuses a
/// batch that leaves any `.error` behind; `tandem validate` prints them all.
public enum ProjectValidator {
    /// The warnings among `issues` (the project after an edit) that weren't
    /// there before it, so an edit is told about what it did, not again
    /// about something it never touched (a fade at the end of the video, on
    /// every batch), which teaches agents to skim warnings. `tandem
    /// validate` still lists them all.
    public static func newWarnings(_ issues: [ValidationIssue], since before: Project) -> [String] {
        newWarnings(issues, since: warningKeys(validate(before)))
    }

    /// `newWarnings(_:since:)` against the warnings a project had, from
    /// `warningKeys` of its issues, for a caller that already validated
    /// it (the coordinator keeps them from the last commit).
    public static func newWarnings(_ issues: [ValidationIssue], since old: Set<String>) -> [String] {
        issues.filter { $0.severity == .warning && !old.contains(warningKey($0)) }.map(\.message)
    }

    /// What identifies each warning among `issues`, for `newWarnings`.
    public static func warningKeys(_ issues: [ValidationIssue]) -> Set<String> {
        Set(issues.filter { $0.severity == .warning }.map(warningKey))
    }

    private static func warningKey(_ issue: ValidationIssue) -> String { "\(issue.objectID ?? "")|\(issue.message)" }

    public static func validate(_ p: Project) -> [ValidationIssue] {
        var issues: [ValidationIssue] = []
        func error(_ message: String, _ id: String? = nil) { issues.append(ValidationIssue(.error, message, objectID: id)) }
        func warning(_ message: String, _ id: String? = nil) { issues.append(ValidationIssue(.warning, message, objectID: id)) }

        if p.settings.width <= 0 || p.settings.height <= 0 { error("Canvas size must be positive.") }
        if !p.settings.frameRate.isUsable { error("Frame rate must be between 0.01 and 10,000 fps.") }
        for item in p.media where item.frameRate.map({ !$0.isUsable }) == true {
            error("\(item.path)'s frame rate must be between 0.01 and 10,000 fps.", item.id)
        }

        // IDs are unique across the project. This and the checks below run
        // on every edit and every drag preview, over every clip, so they
        // hash each ID once and read clips where they are rather than
        // copying them.
        var seen = Set<String>(minimumCapacity: p.media.count + p.markers.count + p.allTracks.reduce(0) { $0 + 1 + $1.clips.count + $1.transitions.count })
        func claim(_ id: String, _ what: String) {
            if !seen.insert(id).inserted { error("Duplicate ID \(id) (\(what)).", id) }
        }
        for index in p.media.indices { claim(p.media[index].id, "media") }
        for track in p.allTracks {
            claim(track.id, "track")
            for index in track.clips.indices { claim(track.clips[index].id, "clip") }
            for transition in track.transitions { claim(transition.id, "transition") }
        }
        for marker in p.markers { claim(marker.id, "marker") }

        var mediaByID: [String: Int] = [:]
        for index in p.media.indices where mediaByID[p.media[index].id] == nil { mediaByID[p.media[index].id] = index }
        let frame = p.settings.frameRate.frameDuration
        // One clip's checks, after `previous` on the same track. A
        // function so the clip is borrowed from its track, not copied.
        // Clips in a row mostly play the same file: remember the last one.
        var lastMedia: (id: String, index: Int)?
        func check(_ clip: Clip, on track: Track, after previous: (id: String, start: Time, end: Time)?) {
            if clip.duration <= .zero { error("Clip \(clip.id) on \"\(track.name)\" has no duration.", clip.id) }
            if clip.start < .zero { error("Clip \(clip.id) starts before 0.", clip.id) }
            if clip.end > Time.longestTimeline { error("Clip \(clip.id) ends after \(Time.longestTimeline): check the time is in seconds.", clip.id) }
            if clip.speed <= 0 { error("Clip \(clip.id) has speed \(clip.speed).", clip.id) }
            if let previous {
                if clip.start < previous.start {
                    error("Clips on \"\(track.name)\" are out of order.", clip.id)
                } else if clip.start < previous.end {
                    error("Clips \(previous.id) and \(clip.id) overlap on \"\(track.name)\".", clip.id)
                }
            }
            if let effects = clip.video?.effects, effects.count > 1, Set(effects.map(\.id)).count != effects.count {
                error("Clip \(clip.id) has two effects with the same ID.", clip.id)
            }
            switch clip.content {
            case .media(let mediaID):
                guard let index = lastMedia?.id == mediaID ? lastMedia?.index : mediaByID[mediaID] else {
                    error("Clip \(clip.id) uses missing media \(mediaID).", clip.id)
                    return
                }
                lastMedia = (mediaID, index)
                if track.kind == .video && !(p.media[index].hasVideo || p.media[index].kind == .image) {
                    error("Clip \(clip.id) on video track \"\(track.name)\" has no picture.", clip.id)
                }
                if track.kind == .audio && !p.media[index].hasAudio {
                    error("Clip \(clip.id) on audio track \"\(track.name)\" has no sound.", clip.id)
                }
                // A clip that holds its edges runs past its file on purpose.
                if p.media[index].kind != .image && !clip.holdEdges {
                    if clip.sourceStart < -frame {
                        error("Clip \(clip.id) starts before the beginning of \(p.media[index].path).", clip.id)
                    }
                    if let length = p.media[index].duration, clip.sourceEnd.flicks - frame.flicks > length.flicks {
                        error("Clip \(clip.id) runs past the end of \(p.media[index].path).", clip.id)
                    }
                }
            case .text, .graphic, .solid, .adjustment:
                if track.kind == .audio { error("Audio track \"\(track.name)\" holds a non-media clip \(clip.id).", clip.id) }
            }
            for (path, list) in clip.keyframes where list != list.sorted(by: { $0.time < $1.time }) {
                warning("Keyframes for \(path) on clip \(clip.id) are out of order.", clip.id)
            }
        }
        for track in p.allTracks {
            var previous: (id: String, start: Time, end: Time)?
            for index in track.clips.indices {
                check(track.clips[index], on: track, after: previous)
                previous = (track.clips[index].id, track.clips[index].start, track.clips[index].end)
            }

            var tails = Set<String>()
            var heads = Set<String>()
            // Only the clips transitions name, found in one pass, rather
            // than every clip on the track copied into a dictionary: this
            // runs on every edit and every drag preview.
            var clips: [String: Clip] = [:]
            if !track.transitions.isEmpty {
                var named = Set<String>()
                for t in track.transitions {
                    if let id = t.fromClipID { named.insert(id) }
                    if let id = t.toClipID { named.insert(id) }
                }
                for index in track.clips.indices where named.contains(track.clips[index].id) && clips[track.clips[index].id] == nil {
                    clips[track.clips[index].id] = track.clips[index]
                }
            }
            for t in track.transitions {
                if t.duration <= .zero { error("Transition \(t.id) has no duration.", t.id) }
                let from = t.fromClipID.flatMap { clips[$0] }
                let to = t.toClipID.flatMap { clips[$0] }
                if t.fromClipID == nil && t.toClipID == nil { error("Transition \(t.id) isn't attached to a clip.", t.id) }
                if t.fromClipID != nil && from == nil { error("Transition \(t.id) refers to a clip that isn't on \"\(track.name)\".", t.id) }
                if t.toClipID != nil && to == nil { error("Transition \(t.id) refers to a clip that isn't on \"\(track.name)\".", t.id) }
                if let from, let to, from.end != to.start {
                    error("Transition \(t.id) joins clips that don't meet.", t.id)
                }
                if let id = t.fromClipID {
                    if tails.contains(id) { error("Clip \(id) has two transitions at its end.", t.id) }
                    tails.insert(id)
                }
                if let id = t.toClipID {
                    if heads.contains(id) { error("Clip \(id) has two transitions at its start.", t.id) }
                    heads.insert(id)
                }
                if track.kind == .audio && t.type != .dissolve {
                    warning("Audio transitions are always crossfades; \(t.type.rawValue) plays as one.", t.id)
                }
            }
        }

        // A transition's sound is a clip on an audio track, and only its.
        let soundTies = p.allTracks.flatMap(\.transitions).filter { $0.soundClipID != nil }
        if !soundTies.isEmpty {
            // Only whether each sound is on an audio track matters.
            let wanted = Set(soundTies.compactMap(\.soundClipID))
            var audioClips = Set<String>()
            for track in p.audioTracks {
                for index in track.clips.indices where wanted.contains(track.clips[index].id) { audioClips.insert(track.clips[index].id) }
            }
            var sounds = Set<String>()
            for transition in soundTies {
                guard let soundID = transition.soundClipID else { continue }
                if !audioClips.contains(soundID) {
                    error("Transition \(transition.id)'s sound \(soundID) isn't a clip on an audio track.", transition.id)
                }
                if !sounds.insert(soundID).inserted {
                    error("Clip \(soundID) is the sound of two transitions.", transition.id)
                }
            }
        }

        // How many clips each group has, and its first.
        var groups: [String: (count: Int, first: String)] = [:]
        for track in p.allTracks {
            for index in track.clips.indices {
                guard let group = track.clips[index].linkGroup else { continue }
                groups[group, default: (0, track.clips[index].id)].count += 1
            }
        }
        for (group, members) in groups where members.count == 1 {
            warning("Link group \(group) has only one clip.", members.first)
        }
        return issues
    }
}
