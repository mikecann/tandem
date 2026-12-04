import Foundation

/// Where a track lives: `videoTracks[index]` or `audioTracks[index]`.
public struct TrackLocation: Hashable, Sendable {
    public var kind: TrackKind
    public var index: Int

    public init(kind: TrackKind, index: Int) {
        self.kind = kind
        self.index = index
    }
}

extension Project {
    /// Every track, video first (bottom to top), then audio.
    public var trackLocations: [TrackLocation] {
        videoTracks.indices.map { TrackLocation(kind: .video, index: $0) }
            + audioTracks.indices.map { TrackLocation(kind: .audio, index: $0) }
    }

    public subscript(location: TrackLocation) -> Track {
        get { location.kind == .video ? videoTracks[location.index] : audioTracks[location.index] }
        set {
            if location.kind == .video {
                videoTracks[location.index] = newValue
            } else {
                audioTracks[location.index] = newValue
            }
        }
        // Edits change a clip in place (`p[location].clips[i] = clip`).
        // Through get and set, the track's clips were shared with the copy
        // the getter made, so each change copied every clip on the track.
        _modify {
            if location.kind == .video {
                yield &videoTracks[location.index]
            } else {
                yield &audioTracks[location.index]
            }
        }
    }

    public func location(ofTrack id: String) -> TrackLocation? {
        if let i = videoTracks.firstIndex(where: { $0.id == id }) { return TrackLocation(kind: .video, index: i) }
        if let i = audioTracks.firstIndex(where: { $0.id == id }) { return TrackLocation(kind: .audio, index: i) }
        return nil
    }

    public func track(_ id: String) -> Track? {
        location(ofTrack: id).map { self[$0] }
    }

    /// Finds a track by name, ignoring case.
    public func track(named name: String, kind: TrackKind? = nil) -> Track? {
        allTracks.first { $0.name.caseInsensitiveCompare(name) == .orderedSame && (kind == nil || $0.kind == kind) }
    }

    public func location(ofClip id: String) -> (track: TrackLocation, index: Int)? {
        for location in trackLocations {
            if let index = self[location].clips.firstIndex(where: { $0.id == id }) {
                return (location, index)
            }
        }
        return nil
    }

    public func clip(_ id: String) -> Clip? {
        location(ofClip: id).map { self[$0.track].clips[$0.index] }
    }

    public func track(containingClip id: String) -> Track? {
        location(ofClip: id).map { self[$0.track] }
    }

    public func media(_ id: String) -> MediaItem? {
        media.first { $0.id == id }
    }

    /// The clip plus every clip sharing its link group, in timeline order.
    public func linkedClipIDs(of id: String) -> [String] {
        guard let clip = clip(id) else { return [] }
        guard let group = clip.linkGroup else { return [id] }
        // A loop rather than flatMap: copying every clip to find a few was
        // most of a selection box's time on a 500 clip timeline.
        var ids: [String] = []
        for track in allTracks {
            for clip in track.clips where clip.linkGroup == group { ids.append(clip.id) }
        }
        return ids
    }

    public func location(ofTransition id: String) -> (track: TrackLocation, index: Int)? {
        for location in trackLocations {
            if let index = self[location].transitions.firstIndex(where: { $0.id == id }) {
                return (location, index)
            }
        }
        return nil
    }

    /// Clips under `time` on every track, bottom video track first.
    public func clips(at time: Time) -> [(track: Track, clip: Clip)] {
        allTracks.compactMap { track in track.clip(at: time).map { (track, $0) } }
    }

    /// How much media a clip can use, or nil when it can't run out (text,
    /// solids, stills, and files that haven't been probed yet).
    public func sourceLimit(for clip: Clip) -> Time? {
        guard let mediaID = clip.mediaID, let item = media(mediaID), item.kind != .image else { return nil }
        return item.duration
    }

    /// Where a clip that holds its edges shows a held frame, in timeline
    /// time: before its file starts (`head`) and after it ends (`tail`).
    /// Nil where it plays its media, and for clips that don't hold.
    public func heldStretches(of clip: Clip) -> (head: TimeRange?, tail: TimeRange?) {
        guard clip.holdEdges, !clip.freezeFrame, clip.mediaID != nil, clip.speed > 0 else { return (nil, nil) }
        var head: TimeRange?
        if clip.sourceStart < .zero {
            let length = min((.zero - clip.sourceStart).scaled(by: 1 / clip.speed), clip.duration)
            head = TimeRange(start: clip.start, duration: length)
        }
        var tail: TimeRange?
        if let limit = sourceLimit(for: clip), clip.sourceEnd > limit {
            let runsOut = max(clip.start + (limit - clip.sourceStart).scaled(by: 1 / clip.speed), clip.start)
            if runsOut < clip.end { tail = TimeRange(start: runsOut, end: clip.end) }
        }
        return (head, tail)
    }

    /// Every ID in use, for uniqueness checks.
    public var allIDs: Set<String> {
        var ids = Set<String>()
        ids.insert(id)
        for item in media { ids.insert(item.id) }
        for track in allTracks {
            ids.insert(track.id)
            for clip in track.clips { ids.insert(clip.id) }
            for transition in track.transitions { ids.insert(transition.id) }
        }
        for marker in markers { ids.insert(marker.id) }
        return ids
    }

    /// Clears link groups with only one member left.
    mutating func normalizeLinkGroups() {
        // Every command ends here, so it reads each clip's group in place
        // rather than copying every clip into one list first.
        var counts: [String: Int] = [:]
        for tracks in [videoTracks, audioTracks] {
            for track in tracks {
                for index in track.clips.indices {
                    if let group = track.clips[index].linkGroup { counts[group, default: 0] += 1 }
                }
            }
        }
        guard counts.values.contains(1) else { return }
        for location in trackLocations {
            var track = self[location]
            var changed = false
            for i in track.clips.indices {
                if let group = track.clips[i].linkGroup, counts[group] == 1 {
                    track.clips[i].linkGroup = nil
                    changed = true
                }
            }
            if changed { self[location] = track }
        }
    }
}

extension Track {
    public func index(ofClip id: String) -> Int? {
        clips.firstIndex { $0.id == id }
    }

    /// The clip playing at `time` (start inclusive, end exclusive).
    public func clip(at time: Time) -> Clip? {
        clips.first { $0.start <= time && time < $0.end }
    }

    public func clips(intersecting range: TimeRange) -> [Clip] {
        clips.filter { $0.range.overlaps(range) }
    }

    /// Whether `range` fits without clashing. An overlap under
    /// `Time.overlapTolerance` fits, and `closeSlivers` tidies it afterwards.
    public func isFree(_ range: TimeRange, ignoring: Set<String> = []) -> Bool {
        !clips.contains { !ignoring.contains($0.id) && $0.range.clashes(with: range) }
    }

    /// The clip that ends exactly where `clip` starts.
    public func clip(endingAt time: Time, excluding id: String? = nil) -> Clip? {
        clips.first { $0.end == time && $0.id != id }
    }

    /// The clip that starts exactly at `time`.
    public func clip(startingAt time: Time, excluding id: String? = nil) -> Clip? {
        clips.first { $0.start == time && $0.id != id }
    }

    public var end: Time { clips.map(\.end).max() ?? .zero }
}

extension TimeRange {
    /// Merges overlapping or touching ranges into a sorted list.
    public static func union(_ ranges: [TimeRange]) -> [TimeRange] {
        let sorted = ranges.filter { !$0.isEmpty }.sorted { $0.start < $1.start }
        var result: [TimeRange] = []
        for range in sorted {
            if let last = result.last, range.start <= last.end {
                result[result.count - 1] = TimeRange(start: last.start, end: max(last.end, range.end))
            } else {
                result.append(range)
            }
        }
        return result
    }
}
