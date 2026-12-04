import XCTest
@testable import TandemCore

/// A long project shaped like Mike's real ones, for timing the paths every
/// edit and every pointer move of a drag go through: a two hour take cut
/// into pieces (screen, camera and voice, linked), B-roll with its sound,
/// a caption every few seconds, sound effects, a music bed, transitions
/// (some with sounds) and a few redactions.
enum LongProject {
    struct Shape {
        var pieces = 600
        var broll = 150
        var captions = 1000
        var sfx = 200
        /// Where each redaction starts (20 s each), clear of the big edits
        /// below so none of them cuts one.
        var redactions: [Double] = [300, 900, 1_500, 2_100, 2_700, 3_300, 3_900, 7_100]
    }

    static let length = t(2 * 3_600)

    static func make(_ shape: Shape = Shape()) throws -> Project {
        var p = Project.standard(name: "Long")
        // Fixed IDs, and seeded edits below, so every run builds the same
        // project.
        p.id = "prj_long"
        for location in p.trackLocations { p[location].id = "trk_" + p[location].name.lowercased().replacingOccurrences(of: "-", with: "") }
        p.settings.width = 1920
        p.settings.height = 1080
        let camera = MediaItem(id: "med_camera", path: "source/take1-camera.mov", kind: .video, role: .camera, takeID: "take1",
                               takeOffset: .zero, duration: length + t(400), frameRate: .fps30, width: 3840, height: 2160, hasVideo: true, hasAudio: true)
        let screen = MediaItem(id: "med_screen", path: "source/take1-screen.mov", kind: .video, role: .screen, takeID: "take1",
                               takeOffset: .zero, duration: length + t(400), frameRate: .fps30, width: 3840, height: 2160, hasVideo: true, hasAudio: true)
        let music = MediaItem(id: "med_music", path: "music/bed.m4a", kind: .audio, role: .music, duration: t(600), hasAudio: true)
        let broll = (0..<shape.broll).map { i in
            MediaItem(id: "med_broll_\(i)", path: "broll/shot \(i).mp4", kind: .video, role: .broll, duration: t(10),
                      frameRate: .fps30, width: 1920, height: 1080, hasVideo: true, hasAudio: true)
        }
        let sfx = (0..<20).map { i in
            MediaItem(id: "med_sfx_\(i)", path: "sfx/whoosh \(i).wav", kind: .audio, role: .sfx, duration: t(1), hasAudio: true)
        }
        p.media = [camera, screen, music] + broll + sfx

        let piece = Time(flicks: length.flicks / Int64(shape.pieces))
        func pieces(_ track: String, _ mediaID: String) -> [Clip] {
            (0..<shape.pieces).map { i in
                let start = Time(flicks: piece.flicks * Int64(i))
                // Each piece shows a later part of the take, as a cut-down
                // talk does: half a second of it is gone at each cut.
                return Clip(id: "clip_\(track)_\(i)", content: .media(mediaID: mediaID), start: start, duration: piece,
                            sourceStart: start + t(Double(i) * 0.5), linkGroup: "lnk_take_\(i)",
                            video: track == "voice" ? nil : VideoProperties())
            }
        }
        func set(_ name: String, _ clips: [Clip], _ transitions: [Transition] = []) {
            let location = p.location(ofTrack: p.track(named: name)!.id)!
            p[location].clips = clips
            p[location].transitions = transitions
        }
        let screenClips = pieces("screen", "med_screen")
        // A dissolve at every tenth cut of the screen recording.
        let dissolves = stride(from: 10, to: shape.pieces, by: 10).map { i in
            Transition(id: "tr_screen_\(i)", type: .dissolve, duration: t(0.5), fromClipID: screenClips[i - 1].id, toClipID: screenClips[i].id)
        }
        set("Screen", screenClips, dissolves)
        set("Camera", pieces("camera", "med_camera"))
        set("Voice", pieces("voice", "med_camera"))

        let gap = Time(flicks: length.flicks / Int64(shape.broll))
        let shots = (0..<shape.broll).map { i in
            Clip(id: "clip_broll_\(i)", content: .media(mediaID: broll[i].id), start: Time(flicks: gap.flicks * Int64(i)) + t(2),
                 duration: t(4), sourceStart: t(1), linkGroup: "lnk_broll_\(i)", video: VideoProperties())
        }
        set("B-roll", shots, shots.enumerated().compactMap { i, shot in
            i % 3 == 0 ? Transition(id: "tr_broll_\(i)", type: .dissolve, duration: t(0.3), fromClipID: nil, toClipID: shot.id) : nil
        })
        p.audioTracks.insert(Track(id: "trk_broll_sound", kind: .audio, name: "B-roll sound", clips: shots.map { shot in
            Clip(id: shot.id + "_sound", content: .media(mediaID: shot.mediaID!), start: shot.start, duration: shot.duration,
                 sourceStart: shot.sourceStart, linkGroup: shot.linkGroup)
        }, rippleMode: .follow), at: 1)

        let every = Time(flicks: length.flicks / Int64(shape.captions))
        set("Text", (0..<shape.captions).map { i in
            Clip(id: "clip_caption_\(i)", content: .text(TextContent(text: "Caption number \(i) says something", preset: "caption")),
                 start: Time(flicks: every.flicks * Int64(i)), duration: Time(flicks: every.flicks * 3 / 4))
        })
        let sfxEvery = Time(flicks: length.flicks / Int64(shape.sfx))
        set("SFX", (0..<shape.sfx).map { i in
            Clip(id: "clip_sfx_\(i)", content: .media(mediaID: sfx[i % sfx.count].id), start: Time(flicks: sfxEvery.flicks * Int64(i)) + t(5),
                 duration: t(1), audio: AudioProperties(gainDB: -15))
        })
        set("Music", (0..<12).map { i in
            Clip(id: "clip_music_\(i)", content: .media(mediaID: "med_music"), start: t(Double(i) * 600), duration: t(590))
        })
        p.markers = (0..<20).map { i in Marker(id: "mk_\(i)", time: t(Double(i) * 360), name: "Section \(i)", kind: .section) }
        let invalid = ProjectValidator.validate(p).filter { $0.severity == .error }
        guard invalid.isEmpty else { throw EditError.invalid(invalid.map(\.message).joined(separator: "; ")) }

        // Redactions and transition sounds go through the editor, so they're
        // made the way the app makes them. Seeds well clear of the ones the
        // tests edit with, so no edit makes an ID the build already used.
        var seed: UInt64 = 1_000_000
        func apply(_ command: EditCommand) throws {
            seed += 1
            var context = EditContext(seed: seed)
            try Editing.apply(EditBatch(label: "Build", commands: [command]), to: &p, context: &context)
        }
        for (i, start) in shape.redactions.enumerated() {
            try apply(.redact(range: TimeRange(start: t(start), duration: t(20)),
                rect: Rect(x: 0.1 + 0.1 * Double(i % 4), y: 0.1 + 0.2 * Double(i / 4), width: 0.1, height: 0.1), mediaID: "med_screen", style: .blur, size: 48))
        }
        for i in stride(from: 50, to: shape.pieces, by: 100) {
            try apply(.addTransition(trackID: "trk_camera",
                transition: Transition(id: "tr_camera_\(i)", type: .push, duration: t(0.5), fromClipID: "clip_camera_\(i - 1)", toClipID: "clip_camera_\(i)"),
                sound: TransitionSound(mediaID: "med_sfx_0")))
        }
        return p
    }

    static func clipCount(_ p: Project) -> Int { p.allTracks.reduce(0) { $0 + $1.clips.count } }

    /// A folder holding an empty file for each of the project's media, so
    /// the privacy checks resolve and stat real files as they do in the app.
    static func folder(for p: Project) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("long-project-\(UUID().uuidString)")
        for item in p.media {
            let url = folder.appendingPathComponent(item.path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: url.path, contents: Data())
        }
        return folder
    }
}

/// Times `body` a few times and reports the median, so a run prints
/// numbers that can be compared between builds.
@discardableResult
func timeHotPath(_ name: String, runs: Int = 7, _ body: () throws -> Void) rethrows -> TimeInterval {
    var times: [TimeInterval] = []
    for _ in 0..<runs {
        let started = Date()
        try body()
        times.append(Date().timeIntervalSince(started))
    }
    times.sort()
    let median = times[times.count / 2]
    print(String(format: "HOTPATH %@: median %.2f ms, min %.2f ms over %d runs", name, median * 1_000, times[0] * 1_000, runs))
    return median
}

/// Regression guards for the edit paths that run on every commit and every
/// drag preview, on a long project. Each bound sits between the time it
/// takes now on a busy Mac (the M5 at background priority) and what it
/// took before the speedups on Tinker Desk, so losing one fails here; the
/// printed medians are the numbers to compare. They
/// skip on CI like other timing tests (`skipTimingSensitiveTestOnCI`).
final class HotPathBenchmarks: XCTestCase {
    nonisolated(unsafe) static var cached: Project?
    func long() throws -> Project {
        if let cached = Self.cached { return cached }
        let p = try LongProject.make()
        Self.cached = p
        return p
    }

    func testValidatingALongProject() throws {
        try skipTimingSensitiveTestOnCI()
        let p = try long()
        XCTAssertGreaterThan(LongProject.clipCount(p), 3_000)
        let median = try timeHotPath("validate (\(LongProject.clipCount(p)) clips)", runs: 21) { _ = ProjectValidator.validate(p) }
        XCTAssertLessThan(median, 0.004, "main took about 2.9 ms on Tinker Desk")
    }

    /// What the app does with an ordinary edit: a commit through the
    /// coordinator, which validates, checks privacy and works out which
    /// warnings are new.
    func testCommittingOneEditOnALongProject() throws {
        try skipTimingSensitiveTestOnCI()
        let p = try long()
        let folder = try LongProject.folder(for: p)
        defer { try? FileManager.default.removeItem(at: folder) }
        let c = ProjectCoordinator(project: p, sourceFolder: folder)
        var forward = true
        let move = try timeHotPath("commit: move a sound effect") {
            try? c.apply(EditBatch(label: "Nudge", commands: [.moveClips(clipIDs: ["clip_sfx_100"], delta: forward ? t(0.5) : t(-0.5))]))
            forward.toggle()
        }
        let trim = try timeHotPath("commit: trim a linked take piece") {
            let end = c.project.clip("clip_camera_300")!.end
            try? c.apply(EditBatch(label: "Trim", commands: [.trim(clipID: "clip_camera_300", edge: .end, to: end - t(0.1))]))
        }
        let caption = try timeHotPath("commit: retype a caption") {
            try? c.apply(EditBatch(label: "Retype", commands: [.updateClip(clipID: "clip_caption_500", patch: .object(["content": .object(["text": .object(["text": .string("New words \(UUID().uuidString)")])])]))]))
        }
        XCTAssertEqual(c.revision, 21, "every edit committed")
        for median in [move, trim, caption] { XCTAssertLessThan(median, 0.04, "main took about 64 ms on Tinker Desk") }
    }

    /// What each pointer move of a drag does: plan aside, it previews the
    /// batch on a copy of the project with the drag's file lookups, and
    /// without a source folder, as `EditPreview` does.
    func testPreviewingADragOnALongProject() throws {
        try skipTimingSensitiveTestOnCI()
        let p = try long()
        let files = RedactionSafety.FileLookups()
        func preview(_ commands: [EditCommand]) throws {
            var working = p
            var context = EditContext(seed: 1)
            try Editing.preview(commands, to: &working, context: &context, files: files)
        }
        let shot = try timeHotPath("preview: move linked B-roll") {
            try preview([.moveClips(clipIDs: ["clip_broll_40"], delta: t(0.5))])
        }
        let sound = try timeHotPath("preview: move a sound effect") {
            try preview([.moveClips(clipIDs: ["clip_sfx_100"], delta: t(0.5))])
        }
        let trim = try timeHotPath("preview: trim a linked take piece") {
            try preview([.trim(clipID: "clip_camera_300", edge: .end, to: p.clip("clip_camera_300")!.end - t(0.2))])
        }
        for median in [shot, sound, trim] { XCTAssertLessThan(median, 0.025, "main took about 50 ms on Tinker Desk") }
    }

    /// Commands that touch many clips at once.
    func testBigEditsOnALongProject() throws {
        try skipTimingSensitiveTestOnCI()
        let p = try long()
        func batch(_ label: String, _ commands: [EditCommand]) throws {
            var working = p
            var context = EditContext(seed: 1)
            try Editing.apply(EditBatch(label: label, commands: commands), to: &working, context: &context)
        }
        let blade = try timeHotPath("blade every track") { try batch("Blade", [.blade(at: t(3_000.3))]) }
        let ranges = (0..<50).map { i in TimeRange(start: t(4_500 + Double(i) * 50), duration: t(1.5)) }
        let cut = try timeHotPath("cutRanges x50") { try batch("Cut", [.cutRanges(ranges: ranges)]) }
        let ripple = try timeHotPath("ripple delete a range") { try batch("Ripple", [.rippleDeleteRange(range: TimeRange(start: t(5_000), duration: t(30)))]) }
        let removed = (200..<300).map { "clip_caption_\($0)" }
        let remove = try timeHotPath("remove 100 captions") { try batch("Remove", [.removeClips(clipIDs: removed)]) }
        for median in [blade, ripple, remove] { XCTAssertLessThan(median, 0.04, "main took about 60 ms on Tinker Desk") }
        XCTAssertLessThan(cut, 0.14, "main took about 141 ms on Tinker Desk")
    }

    /// What opening the project (and recovering a journal snapshot) does
    /// besides decoding: it remembers the redactions' sources and files.
    func testMigratingALongProject() throws {
        try skipTimingSensitiveTestOnCI()
        let p = try long()
        let folder = try LongProject.folder(for: p)
        defer { try? FileManager.default.removeItem(at: folder) }
        let median = try timeHotPath("migrate on load") { _ = try ProjectFile.migrate(p, sourceFolder: folder) }
        XCTAssertLessThan(median, 0.02, "main took about 19 ms on Tinker Desk")
    }

    func testSavingAndLoadingALongProject() throws {
        try skipTimingSensitiveTestOnCI()
        let p = try long()
        let encoder = ProjectFile.encoder()
        var data = Data()
        let save = try timeHotPath("encode project") { data = try encoder.encode(p) }
        let load = try timeHotPath("decode project") { _ = try JSONDecoder().decode(Project.self, from: data) }
        XCTAssertLessThan(save, 5)
        XCTAssertLessThan(load, 5)
    }
}

/// The coordinator keeps the warnings of the project it holds, rather than
/// validating the old project again on each commit, to tell which of a
/// commit's warnings are new. It must say exactly what working them out
/// afresh says, after edits, undo, redo and a reload.
final class CommitWarningTests: XCTestCase {
    func testNewWarningsMatchRevalidatingThroughUndoRedoAndReload() throws {
        let (fixture, c) = try Fixture.edited()
        let voice = fixture.track("Voice").id
        let music = fixture.track("Music").id
        @discardableResult
        func commit(_ commands: EditCommand...) throws -> [String] {
            let before = c.project
            let result = try c.apply(EditBatch(label: "Step", commands: commands))
            let expected = ProjectValidator.newWarnings(ProjectValidator.validate(c.project), since: before)
            XCTAssertEqual(Array(result.warnings.suffix(expected.count)), expected)
            let validator = Set(ProjectValidator.validate(c.project).map(\.message))
            XCTAssertEqual(result.warnings.filter(validator.contains), expected)
            return result.warnings
        }
        // An audio push plays as a crossfade, which validation warns about.
        try commit(.blade(at: t(10), trackIDs: [voice]))
        let left = c.project.track(voice)!.clips.first { $0.end == t(10) }!
        let right = c.project.track(voice)!.clips.first { $0.start == t(10) }!
        let bed = c.project.track(music)!.clips.map(\.id)
        let pushed = try commit(.addTransition(trackID: voice, transition: Transition(type: .push, duration: t(0.5), fromClipID: left.id, toClipID: right.id)))
        XCTAssertTrue(pushed.contains { $0.hasPrefix("Audio transitions are always crossfades") })
        XCTAssertEqual(try commit(.moveClips(clipIDs: bed, delta: t(1))), [])
        XCTAssertNotNil(c.undo())
        try commit(.moveClips(clipIDs: bed, delta: t(2)))
        XCTAssertNotNil(c.undo())
        XCTAssertNotNil(c.undo())
        XCTAssertNotNil(c.redo())
        try commit(.moveClips(clipIDs: bed, delta: t(3)))
        c.reload(c.project)
        XCTAssertEqual(try commit(.moveClips(clipIDs: bed, delta: t(4))), [])
        try commit(.addTransition(trackID: voice, transition: Transition(type: .wipe, duration: t(0.5), fromClipID: right.id, toClipID: nil)))
    }
}
