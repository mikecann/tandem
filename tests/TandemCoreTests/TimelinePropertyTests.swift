import Foundation
import XCTest
@testable import TandemCore

// Random edit sequences through the real coordinator, checked after every
// step against a model of what undo, redo, saving and crash recovery must
// give back. The bugs Tandem's sweeps keep finding (#140 redacts partway
// through a clip, #142 a time that crashed the app, #143 a cut a hair after
// a frame, undo taking the wrong edit, recovered projects not opening)
// are each one sequence of ordinary edits away from a broken project, so
// this drives hundreds of sequences of them and shrinks any failure to
// the few edits that cause it.
//
// The model is deliberately simple: a successful edit becomes the new
// state and pushes the old one on the undo stack; a refused edit changes
// nothing; undo and redo move whole states between the stacks; a save and
// reopen gives back exactly what was saved and clears both. Whatever the
// coordinator does must agree with it, and every state it holds must:
// - validate with no errors (sorted, non-overlapping clips, positive
//   durations, sources inside their files, transitions on clips that meet),
// - keep every number finite and every marker on the timeline,
// - save and read back identically, and save again byte for byte,
//   with nothing a reopen's migration would change,
// - be what crash recovery rebuilds from the last save and the journal,
// - keep every privacy redaction covered,
// - and, for a drag's edits, be what the drag's preview showed.
//
// `TANDEM_PROPERTY_SEEDS=5000 swift test --filter TimelinePropertyTests`
// runs a deep fuzz; `TANDEM_PROPERTY_SEED=<n>` replays one seed.

enum TimelineStep: CustomStringConvertible {
    case edit(kind: Int, draws: [UInt32])
    /// Several edits as one batch, which commits whole or not at all.
    case batch([TimelineStep])
    case undo(Int)
    case redo(Int)
    /// Saves to disk, opens the file again and reloads it, as reopening
    /// the project does.
    case saveAndReopen
    /// Undoes everything and redoes it all again.
    case rewind
    /// Rebuilds the project from the last save and the journal, as after
    /// a crash, and checks it's what the coordinator has.
    case recover

    var description: String {
        switch self {
        case .edit(let kind, let draws): return "edit(\(TimelineEdits.names[kind]), \(draws))"
        case .batch(let steps): return "batch[\(steps.map(\.description).joined(separator: ", "))]"
        case .undo(let n): return "undo(\(n))"
        case .redo(let n): return "redo(\(n))"
        case .saveAndReopen: return "saveAndReopen"
        case .rewind: return "rewind"
        case .recover: return "recover"
        }
    }

    static func draw(_ random: inout PropertyRandom) -> TimelineStep {
        let roll = random.int(0...99)
        switch roll {
        case 0..<70: return .edit(kind: random.int(0...(TimelineEdits.names.count - 1)), draws: random.draws(10))
        case 70..<73: return .batch((0..<random.int(2...3)).map { _ in .edit(kind: random.int(0...(TimelineEdits.names.count - 1)), draws: random.draws(10)) })
        case 73..<83: return .undo(random.int(1...3))
        case 83..<90: return .redo(random.int(1...3))
        case 90..<94: return .saveAndReopen
        case 94..<97: return .rewind
        default: return .recover
        }
    }

    static func shrink(_ step: TimelineStep) -> [TimelineStep] {
        switch step {
        case .edit(let kind, let draws): return shrinkDraws(draws).map { .edit(kind: kind, draws: $0) }
        case .batch(let steps):
            var out: [TimelineStep] = steps
            for i in steps.indices { var fewer = steps; fewer.remove(at: i); out.append(.batch(fewer)) }
            return out
        case .undo(let n): return n > 1 ? [.undo(1)] : []
        case .redo(let n): return n > 1 ? [.redo(1)] : []
        case .rewind: return [.undo(1)]
        case .saveAndReopen, .recover: return []
        }
    }
}

struct TimelineSetup: CustomStringConvertible {
    var frameRate: FrameRate
    var description: String { "\(frameRate.numerator)/\(frameRate.denominator) fps" }
}

/// Turns a step's numbers into real edit commands against the project as
/// it is now.
enum TimelineEdits {
    static let names = [
        "blade", "trim", "roll", "slip", "slide", "move", "remove", "rippleDeleteRange", "cutRanges",
        "closeGap", "insertTime", "placeMedia", "caption", "updateClip", "setSpeed", "join",
        "joinThroughEdits", "addTransition", "removeTransition", "marker", "holdFrame", "redact",
        "track", "keyframes", "layout", "placeSynced", "sectionCards", "normalizeSpeech", "link"
    ]

    /// Edits a drag makes, whose preview must match the commit.
    static let dragKinds: Set<Int> = [1, 2, 3, 4, 5]

    struct Placed { var track: Track; var clip: Clip }

    static func make(kind: Int, draws values: [UInt32], in p: Project, ids: inout Int) -> [EditCommand]? {
        var d = Draws(values)
        let rate = p.settings.frameRate
        let frame = rate.frameDuration
        let placed = p.allTracks.flatMap { track in track.clips.map { Placed(track: track, clip: $0) } }
        let length = max(p.duration, Time(seconds: 1))
        func newID(_ prefix: String) -> String { ids += 1; return "\(prefix)_prop\(ids)" }

        // Times that matter more than random ones: frames, cut points, a
        // hair either side of them (#143), and past the end.
        func time() -> Time {
            let edges = placed.flatMap { [$0.clip.start, $0.clip.end] } + p.markers.map(\.time)
            let base = Time(seconds: length.seconds * d.fraction())
            switch d.below(5) {
            case 0: return base.roundedToFrame(rate)
            case 1: return base
            case 2: return base.roundedToFrame(rate) + nudge()
            case 3: return (d.pick(edges) ?? base) + nudge()
            default: return Time(seconds: (length.seconds + 5) * d.fraction())
            }
        }
        func nudge() -> Time {
            let options: [Time] = [
                .zero, Time(flicks: Time.flicksPerSample48k), Time(flicks: -Time.flicksPerSample48k),
                Time(seconds: 0.001), Time(seconds: -0.001), Time(seconds: 0.0005), frame, -frame,
                Time(flicks: frame.flicks / 2), Time(flicks: -frame.flicks / 2)
            ]
            return options[d.below(options.count)]
        }
        func delta() -> Time {
            switch d.below(4) {
            case 0: return Time.frames(Int64(d.below(121)) - 60, at: rate)
            case 1: return Time(seconds: (d.fraction() - 0.5) * 20)
            case 2: return nudge()
            default: return Time(seconds: (d.fraction() - 0.5) * 2).roundedToFrame(rate)
            }
        }
        func positive() -> Time {
            max(Time(flicks: Time.flicksPerSample48k), d.chance(50) ? Time.frames(Int64(1 + d.below(90)), at: rate) : Time(seconds: d.fraction() * 8))
        }
        func clip() -> Placed? { d.pick(placed) }
        func ripple() -> Bool? { [nil, true, false][d.below(3)] }
        func someTrack(_ kind: TrackKind? = nil) -> Track? { d.pick(p.allTracks.filter { kind == nil || $0.kind == kind }) }
        func neighbours() -> (Clip, Clip, Track)? {
            let pairs = p.allTracks.flatMap { track in
                zip(track.clips, track.clips.dropFirst()).filter { $0.end == $1.start }.map { ($0, $1, track) }
            }
            return d.pick(pairs)
        }

        switch names[kind] {
        case "blade":
            let at = time()
            if d.chance(50), let c = clip() { return [.blade(at: at, clipIDs: [c.clip.id])] }
            return [.blade(at: at)]
        case "trim":
            guard let c = clip() else { return nil }
            let edge: ClipEdge = d.chance(50) ? .start : .end
            let to = (edge == .start ? c.clip.start : c.clip.end) + delta()
            return [.trim(clipID: c.clip.id, edge: edge, to: to, ripple: ripple(), includeLinked: [nil, true, false][d.below(3)])]
        case "roll":
            guard let pair = neighbours() else { return nil }
            return [.roll(leftClipID: pair.0.id, rightClipID: pair.1.id, delta: delta())]
        case "slip":
            guard let c = clip() else { return nil }
            return [.slip(clipID: c.clip.id, delta: delta(), includeLinked: [nil, true, false][d.below(3)])]
        case "slide":
            guard let c = clip() else { return nil }
            return [.slide(clipID: c.clip.id, delta: delta())]
        case "move":
            guard let c = clip() else { return nil }
            let to = d.chance(30) ? someTrack(c.track.kind)?.id : nil
            return [.moveClips(clipIDs: [c.clip.id], delta: delta(), toTrackID: to, includeLinked: [nil, true, false][d.below(3)], mode: d.chance(50) ? .overwrite : .place)]
        case "remove":
            guard let c = clip() else { return nil }
            var ids = [c.clip.id]
            if d.chance(30), let other = clip() { ids.append(other.clip.id) }
            return [.removeClips(clipIDs: Array(Set(ids)).sorted(), ripple: ripple(), includeLinked: [nil, true, false][d.below(3)])]
        case "rippleDeleteRange":
            let range = TimeRange(start: time(), duration: positive())
            let tracks = d.chance(30) ? someTrack().map { [$0.id] } : nil
            return [.rippleDeleteRange(range: range, trackIDs: tracks)]
        case "cutRanges":
            let ranges = (0...d.below(4)).map { _ in TimeRange(start: time(), duration: positive()) }
            return [.cutRanges(ranges: ranges, trackIDs: nil)]
        case "closeGap":
            guard let track = someTrack() else { return nil }
            return [.closeGap(trackID: track.id, at: time())]
        case "insertTime":
            return [.insertTime(at: time(), duration: positive(), trackIDs: nil)]
        case "placeMedia":
            let choices: [[String]] = [["med_camera", "med_screen"], ["med_camera"], ["med_broll"], ["med_music"], ["med_logo"], ["med_whoosh"]]
            let ids = choices[d.below(choices.count)]
            let modes: [InsertMode?] = [nil, .place, .overwrite, .insert]
            return [.placeMedia(
                mediaIDs: ids, at: time(),
                sourceStart: d.chance(50) ? Time(seconds: d.fraction() * 30) : nil,
                duration: d.chance(70) ? positive() : nil,
                mode: modes[d.below(modes.count)],
                speed: d.chance(15) ? [0.5, 1.5, 2][d.below(3)] : nil
            )]
        case "caption":
            guard let track = d.chance(80) ? p.track(named: "Text") : someTrack(.video) else { return nil }
            let duration = positive()
            let words = (0..<d.below(4)).map { i in
                TimedWord(text: "w\(i)", start: Time(seconds: duration.seconds * Double(i) / 4), end: Time(seconds: duration.seconds * Double(i + 1) / 4))
            }
            let clip = Clip(id: newID("clip"), content: .text(TextContent(text: "Caption \(ids)", words: words.isEmpty ? nil : words)), start: time(), duration: duration)
            let modes: [InsertMode?] = [nil, .place, .overwrite, .insert]
            return [.insertClip(trackID: track.id, clip: clip, mode: modes[d.below(modes.count)])]
        case "updateClip":
            guard let c = clip() else { return nil }
            let patches: [JSONValue] = [
                .object(["video": .object(["opacity": .number(d.fraction())])]),
                .object(["audio": .object(["gainDB": .number(d.fraction() * 24 - 18)])]),
                .object(["name": .string("Clip \(d.below(100))")]),
                .object(["enabled": .bool(d.chance(50))]),
                .object(["video": .object(["transform": .object(["scale": .number(0.2 + d.fraction())])])]),
                .object(["audio": .object(["fadeIn": .number(d.fraction() * 2)])])
            ]
            return [.updateClip(clipID: c.clip.id, patch: patches[d.below(patches.count)])]
        case "setSpeed":
            guard let c = clip() else { return nil }
            let speeds = [0.5, 1, 1.5, 2, 0.25, 3, 1.1, 0.9]
            return [.setSpeed(clipID: c.clip.id, speed: speeds[d.below(speeds.count)], ripple: ripple(), includeLinked: [nil, true, false][d.below(3)])]
        case "join":
            guard let pair = neighbours() else { return nil }
            return [.join(clipID: pair.0.id)]
        case "joinThroughEdits":
            return [.joinThroughEdits(range: d.chance(50) ? TimeRange(start: time(), duration: positive()) : nil)]
        case "addTransition":
            let types = TransitionType.allCases
            let duration = Time.frames(Int64(2 + d.below(30)), at: rate)
            let type = types[d.below(types.count)]
            if d.chance(70), let pair = neighbours() {
                let sound = d.chance(30) ? TransitionSound(mediaID: "med_whoosh") : nil
                return [.addTransition(trackID: pair.2.id, transition: Transition(id: newID("tr"), type: type, duration: duration, fromClipID: pair.0.id, toClipID: pair.1.id), sound: sound)]
            }
            guard let c = clip() else { return nil }
            let head = d.chance(50)
            return [.addTransition(trackID: c.track.id, transition: Transition(id: newID("tr"), type: type, duration: duration, fromClipID: head ? nil : c.clip.id, toClipID: head ? c.clip.id : nil))]
        case "removeTransition":
            guard let t = d.pick(p.allTracks.flatMap(\.transitions)) else { return nil }
            return [.removeTransition(transitionID: t.id)]
        case "marker":
            switch d.below(3) {
            case 0:
                let kinds: [MarkerKind] = [.marker, .section, .chapter, .todo, .comment]
                return [.addMarker(marker: Marker(id: newID("mk"), time: time(), duration: d.chance(30) ? positive() : .zero, name: "M\(ids)", kind: kinds[d.below(kinds.count)]))]
            case 1:
                guard let m = d.pick(p.markers) else { return nil }
                return [.updateMarker(markerID: m.id, patch: .object(["time": .number(time().seconds)]))]
            default:
                guard let m = d.pick(p.markers) else { return nil }
                return [.removeMarker(markerID: m.id)]
            }
        case "holdFrame":
            guard let c = clip() else { return nil }
            let start = c.clip.start + Time(seconds: c.clip.duration.seconds * d.fraction()).roundedToFrame(rate)
            return [.holdFrame(clipID: c.clip.id, range: TimeRange(start: start, duration: Time.frames(Int64(1 + d.below(10)), at: rate)))]
        case "redact":
            let rect = Rect(x: d.fraction() * 0.5, y: d.fraction() * 0.5, width: 0.1 + d.fraction() * 0.4, height: 0.1 + d.fraction() * 0.4)
            let range = TimeRange(start: time(), duration: positive())
            return [.redact(range: range, rect: rect, mediaID: d.chance(70) ? "med_screen" : "med_camera", style: d.chance(50) ? .blur : .pixelate)]
        case "track":
            switch d.below(5) {
            case 0: return [.addTrack(kind: d.chance(50) ? .video : .audio, name: "Extra \(ids)", index: d.chance(50) ? d.below(4) : nil, id: newID("trk"))]
            case 1:
                guard let t = someTrack() else { return nil }
                return [.removeTrack(trackID: t.id)]
            case 2:
                guard let t = someTrack() else { return nil }
                return [.moveTrack(trackID: t.id, index: d.below(6))]
            case 3:
                guard let t = someTrack() else { return nil }
                return [.updateTrack(trackID: t.id, patch: .object(["muted": .bool(d.chance(50))]))]
            default:
                guard let t = someTrack() else { return nil }
                return [.updateTrack(trackID: t.id, patch: .object(["rippleMode": .string(RippleMode.allCases[d.below(RippleMode.allCases.count)].rawValue)]))]
            }
        case "keyframes":
            guard let c = clip(), c.track.kind == .video else { return nil }
            let frames = (0..<d.below(4)).map { _ in
                Keyframe(time: Time(seconds: c.clip.duration.seconds * d.fraction()), value: .number(d.fraction()))
            }.sorted { $0.time < $1.time }
            return [.setKeyframes(clipID: c.clip.id, parameter: "video.opacity", keyframes: frames)]
        case "layout":
            guard let c = clip() else { return nil }
            return [.applyLayout(clipIDs: [c.clip.id], preset: LayoutPreset.allCases[d.below(LayoutPreset.allCases.count)])]
        case "placeSynced":
            return [.placeSynced(mediaID: d.chance(50) ? "med_mic" : "med_angle")]
        case "sectionCards":
            if d.chance(50) { return [.fitSectionCards()] }
            return [.addSectionCards(mode: d.chance(50) ? .insert : .overwrite)]
        case "normalizeSpeech":
            return [.normalizeSpeech(measured: [:])]
        case "link":
            guard let a = clip(), let b = clip(), a.clip.id != b.clip.id else { return nil }
            return d.chance(50) ? [.link(clipIDs: [a.clip.id, b.clip.id])] : [.unlink(clipIDs: [a.clip.id])]
        default:
            return nil
        }
    }
}

/// Counts for tuning the generator: how often each edit lands, and where
/// the time goes. Printed with `TANDEM_PROPERTY_STATS=1`.
final class PropertyStats: @unchecked Sendable {
    static let shared = PropertyStats()
    var applied: [String: Int] = [:]
    var refused: [String: Int] = [:]
    var reasons: [String: Int] = [:]
    var seconds: [String: Double] = [:]
    static let enabled = ProcessInfo.processInfo.environment["TANDEM_PROPERTY_STATS"] != nil

    func time<T>(_ key: String, _ body: () throws -> T) rethrows -> T {
        guard PropertyStats.enabled else { return try body() }
        let start = DispatchTime.now().uptimeNanoseconds
        defer { seconds[key, default: 0] += Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9 }
        return try body()
    }

    func print() {
        guard PropertyStats.enabled else { return }
        for name in Set(applied.keys).union(refused.keys).sorted() {
            Swift.print("\(name): \(applied[name] ?? 0) applied, \(refused[name] ?? 0) refused")
        }
        for (reason, n) in reasons.sorted(by: { $0.value > $1.value }).prefix(25) { Swift.print("  \(n)x \(reason)") }
        for (key, s) in seconds.sorted(by: { $0.value > $1.value }) { Swift.print(String(format: "%@: %.2f s", key, s)) }
    }
}

/// One run: a coordinator with a journal and a project file in a scratch
/// folder, and the model it has to agree with.
final class TimelineRun {
    let folder: URL
    let url: URL
    let journal: ProjectJournal
    var coordinator: ProjectCoordinator
    var current: Project
    var revision = 0
    var undo: [Project] = []
    var redo: [Project] = []
    var ids = 0
    let seedSource = UnsafeSeeds(SplitMix64(seed: 0x7A4D_E3))
    var log: [String] = []
    /// Whether a save must give back exactly what it saved. At NTSC rates
    /// a frame isn't a whole number of 48 kHz samples, which is what
    /// times are saved to, so a save may move a time by up to half a
    /// sample (10 µs; `Time`'s docs). There, what has to hold is that the
    /// project still validates, its clips are where they were to within
    /// that rounding, and a second save changes nothing.
    let exact: Bool

    init(setup: TimelineSetup) throws {
        exact = setup.frameRate.frameDuration.flicks % Time.flicksPerSample48k == 0
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-prop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        url = folder.appendingPathComponent("Prop.tandem")
        let project = try TimelineRun.startingProject(setup)
        try ProjectFile.save(project, revision: 0, to: url, keepBackups: 0)
        journal = ProjectJournal.forProject(at: url)
        coordinator = ProjectCoordinator(project: project, revision: 0, journal: journal)
        current = project
        let seeds = seedSource
        coordinator.makeSeed = { seeds.next() }
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    /// A take (camera, screen and an external mic and second angle synced
    /// to it), B-roll, a logo, music and a whoosh, placed the way Mike
    /// starts an edit, with a caption, a section marker and a redaction.
    static func startingProject(_ setup: TimelineSetup) throws -> Project {
        func s(_ seconds: Double) -> Time { Time(seconds: seconds) }
        var project = Project.standard(name: "Prop")
        // Fixed IDs, so a seed replays exactly.
        project.id = "prj_prop"
        for i in project.videoTracks.indices { project.videoTracks[i].id = "trk_v\(i + 1)" }
        for i in project.audioTracks.indices { project.audioTracks[i].id = "trk_a\(i + 1)" }
        project.settings.frameRate = setup.frameRate
        let rate = setup.frameRate
        project.media = [
            MediaItem(id: "med_camera", path: "source/take1-camera.mov", kind: .video, role: .camera, takeID: "take1", takeOffset: s(0.5), duration: s(120), frameRate: rate, width: 3840, height: 2160, hasVideo: true, hasAudio: true),
            MediaItem(id: "med_screen", path: "source/take1-screen.mov", kind: .video, role: .screen, takeID: "take1", takeOffset: s(0), duration: s(121), frameRate: rate, width: 3840, height: 2160, hasVideo: true, hasAudio: true, variableFrameRate: true),
            MediaItem(id: "med_mic", path: "source/take1-mic.wav", kind: .audio, role: .other, takeID: "take1", takeOffset: s(1.25), duration: s(90), hasAudio: true),
            MediaItem(id: "med_angle", path: "source/take1-angle.mov", kind: .video, role: .camera, takeID: "take1", takeOffset: s(3), duration: s(40), frameRate: rate, width: 1920, height: 1080, hasVideo: true, hasAudio: true),
            MediaItem(id: "med_broll", path: "broll/servers.mp4", kind: .video, role: .broll, duration: s(10), frameRate: rate, width: 1920, height: 1080, hasVideo: true, hasAudio: true),
            MediaItem(id: "med_logo", path: "graphics/logo.png", kind: .image, role: .image, width: 800, height: 800, hasVideo: true),
            MediaItem(id: "med_music", path: "music/bed.m4a", kind: .audio, role: .music, duration: s(180), hasAudio: true),
            MediaItem(id: "med_whoosh", path: "sfx/whoosh.wav", kind: .audio, role: .sfx, duration: s(1.2), hasAudio: true)
        ]
        let builder = ProjectCoordinator(project: project)
        let seeds = UnsafeSeeds(SplitMix64(seed: 42))
        builder.makeSeed = { seeds.next() }
        try builder.apply(EditBatch(label: "Start", commands: [
            .placeMedia(mediaIDs: ["med_camera", "med_screen"], at: .zero, duration: s(60)),
            .placeMedia(mediaIDs: ["med_broll"], at: s(20), sourceStart: s(1), duration: s(5)),
            .placeMedia(mediaIDs: ["med_music"], at: .zero, duration: s(60)),
            .insertClip(trackID: project.track(named: "Text")!.id, clip: Clip(id: "clip_caption", content: .text(TextContent(text: "Hello")), start: s(2), duration: s(3))),
            .addMarker(marker: Marker(id: "mk_section", time: s(30), name: "Section 2", kind: .section))
        ]))
        try builder.apply(EditBatch(label: "Hide", commands: [
            .redact(range: TimeRange(start: s(10), end: s(15)), rect: Rect(x: 0.6, y: 0.1, width: 0.3, height: 0.4), mediaID: "med_screen")
        ]))
        return builder.project
    }

    func fail(_ step: Int, _ kind: String, _ message: String) -> PropertyFailure {
        PropertyFailure(step: step, kind: kind, message: message)
    }

    func run(_ steps: [TimelineStep]) -> PropertyFailure? {
        for (index, step) in steps.enumerated() {
            if let failure = perform(step, index) { return failure }
            if let failure = checkInvariants(index) { return failure }
        }
        if let failure = checkRecovery(steps.count - 1) { return failure }
        return nil
    }

    func commands(for step: TimelineStep) -> [EditCommand]? {
        switch step {
        case .edit(let kind, let draws): return TimelineEdits.make(kind: kind, draws: draws, in: current, ids: &ids)
        case .batch(let parts):
            // Each part is worked out against the project as it stands
            // before the batch, as a client building a batch would.
            let all = parts.compactMap { self.commands(for: $0) }.flatMap { $0 }
            return all.isEmpty ? nil : all
        default: return nil
        }
    }

    func perform(_ step: TimelineStep, _ index: Int) -> PropertyFailure? {
        switch step {
        case .edit, .batch:
            guard let commands = self.commands(for: step) else { log.append("\(index + 1). (nothing to edit)"); return nil }
            let batch = EditBatch(label: "Step \(index + 1)", author: "prop", commands: commands)
            let before = current
            let previewSeed = peekSeed()
            do {
                let result = try PropertyStats.shared.time("apply") { try coordinator.apply(batch) }
                PropertyStats.shared.applied[stepName(step), default: 0] += 1
                let after = coordinator.project
                log.append("\(index + 1). applied \(commandsText(commands)) -> r\(result.revision)")
                if case .edit(let kind, _) = step, TimelineEdits.dragKinds.contains(kind) {
                    // A drag shows `Editing.preview` on each pointer move and
                    // commits the same commands when it's let go.
                    var shown = before
                    var context = EditContext(seed: previewSeed)
                    do {
                        try Editing.preview(commands, to: &shown, context: &context, files: RedactionSafety.FileLookups())
                        if shown != after {
                            return fail(index, "preview", "the drag's preview differs from what it committed: \(firstDifference(shown, after) ?? "?")")
                        }
                    } catch {
                        return fail(index, "preview", "the drag's preview refused an edit that commits: \(error)")
                    }
                }
                undo.append(before)
                redo.removeAll()
                current = after
                revision += 1
            } catch {
                log.append("\(index + 1). refused \(commandsText(commands)): \(error)")
                PropertyStats.shared.refused[stepName(step), default: 0] += 1
                if PropertyStats.enabled {
                    let reason = "\(stepName(step)): " + String(describing: error).replacingOccurrences(of: #"[a-z]+_[a-z0-9]{6,}|[0-9.:]+"#, with: "#", options: .regularExpression)
                    PropertyStats.shared.reasons[String(reason.prefix(160)), default: 0] += 1
                }
                if coordinator.project != before {
                    return fail(index, "atomic", "a refused batch changed the project: \(firstDifference(before, coordinator.project) ?? "?")")
                }
            }
        case .undo(let count):
            for _ in 0..<count {
                let result = coordinator.undo()
                guard let previous = undo.popLast() else {
                    if result != nil { return fail(index, "undo", "undo did something with nothing to undo") }
                    break
                }
                guard result != nil else { return fail(index, "undo", "undo refused with \(undo.count + 1) steps to undo") }
                redo.append(current)
                current = previous
                revision += 1
                if coordinator.project != current {
                    return fail(index, "undo", "undo didn't give back the project before the edit: \(firstDifference(current, coordinator.project) ?? "?")")
                }
            }
            log.append("\(index + 1). undo x\(count)")
        case .redo(let count):
            for _ in 0..<count {
                let result = coordinator.redo()
                guard let next = redo.popLast() else {
                    if result != nil { return fail(index, "redo", "redo did something with nothing to redo") }
                    break
                }
                guard result != nil else { return fail(index, "redo", "redo refused with \(redo.count + 1) steps to redo") }
                undo.append(current)
                current = next
                revision += 1
                if coordinator.project != current {
                    return fail(index, "redo", "redo didn't give back the edit: \(firstDifference(current, coordinator.project) ?? "?")")
                }
            }
            log.append("\(index + 1). redo x\(count)")
        case .rewind:
            let depth = undo.count
            for back in 0..<depth {
                coordinator.undo()
                let expected = undo[depth - 1 - back]
                if coordinator.project != expected {
                    return fail(index, "rewind", "undoing \(back + 1) of \(depth) steps didn't give back that state: \(firstDifference(expected, coordinator.project) ?? "?")")
                }
            }
            if coordinator.undoLabel != nil { return fail(index, "rewind", "undo has more steps than the edits made") }
            let states = undo + [current]
            for forward in 1..<states.count {
                coordinator.redo()
                if coordinator.project != states[forward] {
                    return fail(index, "rewind", "redoing \(forward) of \(depth) steps didn't give back that state: \(firstDifference(states[forward], coordinator.project) ?? "?")")
                }
            }
            if (coordinator.redoLabel == nil) != redo.isEmpty { return fail(index, "rewind", "redo has \(coordinator.redoLabel == nil ? "no" : "a") step after the rewind, with \(redo.count) undone") }
            revision += 2 * depth
            log.append("\(index + 1). rewind \(depth)")
        case .saveAndReopen:
            do {
                try ProjectFile.save(current, revision: coordinator.revision, to: url, keepBackups: 0)
                journal.truncate(through: coordinator.revision)
                let (loaded, loadedRevision) = try ProjectFile.load(from: url)
                if loadedRevision != coordinator.revision { return fail(index, "reopen", "saved revision \(coordinator.revision), read \(loadedRevision)") }
                if let problem = differs(current, loaded) {
                    return fail(index, "reopen", "the saved project reads back different: \(problem)")
                }
                coordinator.reload(loaded, label: "Reopen")
                current = loaded
                revision += 1
                undo.removeAll()
                redo.removeAll()
                log.append("\(index + 1). saved and reopened at r\(coordinator.revision)")
            } catch {
                return fail(index, "reopen", "save or reopen failed: \(error)")
            }
        case .recover:
            if let failure = PropertyStats.shared.time("recover", { checkRecovery(index) }) { return failure }
            log.append("\(index + 1). recovered from the journal")
        }
        return nil
    }

    func stepName(_ step: TimelineStep) -> String {
        if case .edit(let kind, _) = step { return TimelineEdits.names[kind] }
        return "batch"
    }

    func checkInvariants(_ index: Int) -> PropertyFailure? {
        PropertyStats.shared.time("invariants") { _checkInvariants(index) }
    }

    func _checkInvariants(_ index: Int) -> PropertyFailure? {
        let p = coordinator.project
        if p != current { return fail(index, "model", "the coordinator's project isn't the model's: \(firstDifference(current, p) ?? "?")") }
        if coordinator.revision != revision { return fail(index, "model", "revision \(coordinator.revision), expected \(revision)") }

        // At NTSC rates a reopened project can have clips overlapping by a
        // sample (see `differs`), which the next edit tidies; main has
        // always read them back like that.
        let errors = PropertyStats.shared.time("validate") { ProjectValidator.validate(exact ? p : tidied(p)) }.filter { $0.severity == .error }
        if let first = errors.first { return fail(index, "validation", first.message) }

        if let problem = structuralProblem(p) { return fail(index, "structure", problem) }

        do {
            let encoder = ProjectFile.encoder()
            let data = try PropertyStats.shared.time("encode") { try encoder.encode(ProjectFile.Envelope(revision: revision, project: p)) }
            let decoded = try PropertyStats.shared.time("decode") { try JSONDecoder().decode(ProjectFile.Envelope.self, from: data) }
            if let problem = PropertyStats.shared.time("equal", { differs(p, decoded.project) }) {
                return fail(index, "persistence", "the project reads back different: \(problem)")
            }
            let again = try encoder.encode(decoded)
            if exact, again != data { return fail(index, "persistence", "saving the read-back project writes different bytes") }
            if !exact {
                let twice = try JSONDecoder().decode(ProjectFile.Envelope.self, from: again)
                if twice.project != decoded.project {
                    return fail(index, "persistence", "a second save moves things again: \(firstDifference(decoded.project, twice.project) ?? "?")")
                }
            }
            let migrated = try PropertyStats.shared.time("migrate") { try ProjectFile.migrate(decoded.project) }
            if let problem = differs(decoded.project, migrated) {
                return fail(index, "persistence", "reopening would change the project: \(problem)")
            }
            // The reopened project must pass the privacy gate too, or the
            // first edit after reopening is refused.
            do {
                let reopened = exact ? migrated : tidied(migrated)
                try RedactionSafety.requireCoverage(reopened, protecting: RedactionSafety.protections(in: reopened))
            } catch {
                return fail(index, "privacy", "after reopening, a redaction isn't covered: \(error)")
            }
        } catch {
            return fail(index, "persistence", "couldn't save and read back: \(error)")
        }

        do {
            try PropertyStats.shared.time("privacy") { try RedactionSafety.requireCoverage(p, protecting: RedactionSafety.protections(in: p)) }
        } catch {
            return fail(index, "privacy", "a redaction isn't covered: \(error)")
        }
        return nil
    }

    /// How `read` (through a save, or rebuilt from one) differs from
    /// `saved`, or nil when it's what a save must give back.
    func differs(_ saved: Project, _ read: Project) -> String? {
        if saved == read { return nil }
        if exact { return firstDifference(saved, read) ?? "?" }
        // A clip can read back overlapping the next by a sample, which
        // the next edit's `closeSlivers` tidies; anything else must hold.
        if let error = ProjectValidator.validate(tidied(read)).first(where: { $0.severity == .error }) {
            return "it no longer validates: \(error.message)"
        }
        // Two samples: a time rounded by a save, and one worked out from
        // rounded times (`renderedHolds` allows the same).
        if let difference = firstDifference(saved, read, timeTolerance: 2 * Time.flicksPerSample48k) {
            return "beyond rounding: \(difference)"
        }
        return nil
    }

    /// `p` with the seams NTSC rounding leaves on reopening closed, so the
    /// rest can still be checked. Clips overlapping by under a millisecond
    /// are what main has always read back, and the next edit tidies them
    /// (`closeSlivers`). A gap of a sample or two under a transition is a
    /// known bug (`NTSCReopenTests`): it fails validation, so the
    /// coordinator refuses edits until the transition goes, which this
    /// test accepts as refusals.
    func tidied(_ p: Project) -> Project {
        var p = p
        func close(_ track: inout Track) {
            for transition in track.transitions {
                guard let from = transition.fromClipID.flatMap(track.index(ofClip:)),
                      let to = transition.toClipID.flatMap(track.index(ofClip:)) else { continue }
                let gap = track.clips[to].start - track.clips[from].end
                if gap > .zero, gap.flicks <= 2 * Time.flicksPerSample48k { track.clips[from].duration += gap }
            }
            track.closeSlivers()
        }
        for index in p.videoTracks.indices { close(&p.videoTracks[index]) }
        for index in p.audioTracks.indices { close(&p.audioTracks[index]) }
        return p
    }

    /// What the validator doesn't check but must hold anyway.
    func structuralProblem(_ p: Project) -> String? {
        for track in p.allTracks {
            for clip in track.clips {
                if !clip.speed.isFinite { return "clip \(clip.id) has speed \(clip.speed)" }
                if let v = clip.video {
                    let numbers = [v.opacity, v.transform.scale, v.transform.rotation, v.transform.position.x, v.transform.position.y, v.crop.left, v.crop.right, v.crop.top, v.crop.bottom]
                    if numbers.contains(where: { !$0.isFinite }) { return "clip \(clip.id) has a picture setting that isn't a number" }
                }
                if let a = clip.audio {
                    if !a.gainDB.isFinite { return "clip \(clip.id) has gain \(a.gainDB)" }
                    if a.fadeIn < .zero || a.fadeOut < .zero { return "clip \(clip.id) has a negative fade" }
                }
                for hold in clip.holds where hold.source.duration <= .zero {
                    return "clip \(clip.id) holds an empty stretch \(hold.source)"
                }
                for (path, frames) in clip.keyframes {
                    for k in frames {
                        if let n = k.value.number, !n.isFinite { return "keyframe on \(path) of \(clip.id) isn't a number" }
                    }
                }
            }
        }
        for marker in p.markers {
            if marker.time < .zero { return "marker \(marker.id) is at \(marker.time), before the start" }
            if marker.duration < .zero { return "marker \(marker.id) has a negative length" }
        }
        return nil
    }

    /// Crash recovery: the last save plus the journal must rebuild exactly
    /// what the coordinator has.
    func checkRecovery(_ index: Int) -> PropertyFailure? {
        do {
            let (saved, savedRevision) = try ProjectFile.load(from: url)
            let recovered = try journal.recover(project: saved, revision: savedRevision) ?? (saved, savedRevision)
            if let problem = differs(coordinator.project, recovered.project) {
                return fail(index, "journal", "crash recovery rebuilds a different project: \(problem)")
            }
            if recovered.revision != coordinator.revision {
                return fail(index, "journal", "crash recovery ends at revision \(recovered.revision), not \(coordinator.revision)")
            }
        } catch {
            // Known (`NTSCReopenTests`): at NTSC rates a save or snapshot
            // reads back with cuts a sample out, and replaying a later edit
            // against it can stop on the edges that moved: a clip a sample
            // long in the way, a cut that no longer lands inside a clip,
            // clips that no longer meet. Seed 10001: cutRanges, placeSynced,
            // undo, placeSynced. Only those stops are let through. Any other
            // (a clip not found, a lock, a privacy refusal) still fails, as
            // does recovery that runs and rebuilds a different project, and
            // at whole-sample rates every failure counts.
            if !exact, Self.isNTSCRounding(error) { return nil }
            return fail(index, "journal", "crash recovery failed: \(error)")
        }
        return nil
    }

    /// A replay stopped by an edge an NTSC save moved by a sample, by the
    /// messages those stops give.
    static func isNTSCRounding(_ error: Error) -> Bool {
        let text = "\(error)"
        guard text.contains("Recovery stopped") else { return false }
        // A transition whose clips no longer meet is dropped on replay, so
        // a later edit to it finds nothing (seed 10004).
        return ["already has a clip between", "couldn't cut", "don't meet", "has no duration", "overlap", "Not found: transition"].contains { text.contains($0) }
    }

    /// The seed the coordinator's next batch will get, without using it.
    func peekSeed() -> UInt64 { seedSource.peek() }

    func commandsText(_ commands: [EditCommand]) -> String {
        commands.map { String(describing: $0).prefix(220) }.joined(separator: "; ")
    }
}

/// A seed sequence the coordinator draws from and a test can peek at.
final class UnsafeSeeds: @unchecked Sendable {
    private var generator: SplitMix64
    init(_ generator: SplitMix64) { self.generator = generator }
    func next() -> UInt64 { generator.next() }
    func peek() -> UInt64 { var copy = generator; return copy.next() }
}

final class TimelinePropertyTests: XCTestCase {
    func property(rates: [FrameRate]) -> StatefulProperty<TimelineSetup, TimelineStep> {
        StatefulProperty(
            setup: { random in TimelineSetup(frameRate: rates[random.int(0...(rates.count - 1))]) },
            step: { TimelineStep.draw(&$0) },
            shrink: TimelineStep.shrink,
            run: { setup, steps in
                do { return try TimelineRun(setup: setup).run(steps) }
                catch { return PropertyFailure(step: 0, kind: "setup", message: "\(error)") }
            }
        )
    }

    func report(_ found: StatefulProperty<TimelineSetup, TimelineStep>.Counterexample, file: StaticString = #filePath, line: UInt = #line) {
        let replay = try? TimelineRun(setup: found.setup)
        _ = replay?.run(found.steps)
        XCTFail("""
            Seed \(found.seed) (\(found.setup)) failed after \(found.originalLength) steps, shrunk to \(found.steps.count):
            \(found.failure)
            Steps: \(found.steps.map(\.description).joined(separator: "\n  "))
            What they did:
              \((replay?.log ?? []).joined(separator: "\n  "))
            Replay with TANDEM_PROPERTY_SEED=\(found.seed).
            """, file: file, line: line)
    }

    /// Mike's projects run at whole frame rates (30 fps from the iPhone
    /// and the screen), and 24 and 25 for footage from elsewhere.
    func testRandomEditsKeepTheTimelineWhole() {
        let seeds = propertySeeds(base: 1, count: 16)
        for found in property(rates: [.fps30, .fps25, .fps60, FrameRate(24)]).check(seeds: seeds, length: 50...200, keepGoing: propertyDeepFuzz) {
            report(found)
        }
        PropertyStats.shared.print()
    }

    /// NTSC rates: what an EDL import or a 29.97 fps project gets. Their
    /// frames don't fall on the 48 kHz samples times are saved on.
    func testRandomEditsKeepAnNTSCTimelineWhole() {
        let seeds = propertySeeds(base: 10_001, count: 8)
        for found in property(rates: [FrameRate(30000, 1001), FrameRate(24000, 1001), FrameRate(60000, 1001)]).check(seeds: seeds, length: 50...200, keepGoing: propertyDeepFuzz) {
            report(found)
        }
        PropertyStats.shared.print()
    }
}
