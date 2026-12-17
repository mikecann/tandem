import AVFoundation
import XCTest
import TandemCore
@testable import TandemRender

/// The scanner reads every frame of the composed timeline, and what it
/// measures is enough for `QualityCheck` to find planted problems.
final class FrameScannerTests: XCTestCase {
    func testReadsEveryFrameAndFindsAFlashAndAGreenScreen() async throws {
        let media = try TestMedia()
        // Grey, one white frame at 15, then a green screen box for frames
        // 40 to 49 over the grey.
        try await media.movie("planted.mov", seconds: 2, draw: { frame, c in
            TestMedia.fill(c, 0.4, 0.4, 0.4)
            if frame == 15 { TestMedia.fill(c, 1, 1, 1) }
            if (40..<50).contains(frame) {
                c.setFillColor(CGColor(srgbRed: 0.05, green: 0.85, blue: 0.1, alpha: 1))
                c.fill(CGRect(x: 40, y: 30, width: 120, height: 80))
            }
        })
        let clip = Clip(id: "clip_p", content: .media(mediaID: "med_p"), start: .zero, duration: t(2))
        let project = smallProject(video: [Track(kind: .video, name: "V1", clips: [clip])], media: [media.item("med_p", "planted.mov", seconds: 2)])
        let context = RenderContext(project: project, folder: media.projectFolder)
        let frames = try await FrameScanner.scan(context, ranges: [TimeRange(start: .zero, end: t(2))], width: 192)
        XCTAssertEqual(frames.count, 60, "every frame at 30 fps")
        XCTAssertEqual(frames.first?.thumbnail.count, 32 * 18)

        let problems = QualityCheck.frameProblems(frames, in: project)
        XCTAssertEqual(problems.map(\.kind), [.whiteBlock, .unkeyed], "\(problems.map(\.message))")
        let flash = try XCTUnwrap(problems.first)
        XCTAssertEqual(flash.start.seconds, 0.5, accuracy: 0.001)
        XCTAssertEqual(flash.frames, 1)
        let green = try XCTUnwrap(problems.last)
        XCTAssertEqual(green.start.seconds, 40.0 / 30, accuracy: 0.001)
        XCTAssertEqual(green.frames, 10)
        XCTAssertEqual(green.clipIDs, ["clip_p"])
    }

    /// A frame held over a flash (`holdFrame`, kept on the clip by media
    /// time) renders as the frame before it, in a clip that isn't cut.
    func testAHeldFrameCoversTheFlash() async throws {
        let media = try TestMedia()
        try await media.movie("flash.mov", seconds: 2, draw: { frame, c in
            TestMedia.fill(c, 0.4, 0.4, 0.4)
            if frame == 15 { TestMedia.fill(c, 1, 1, 1) }
        })
        let clip = Clip(id: "clip_p", content: .media(mediaID: "med_p"), start: .zero, duration: t(2))
        var project = smallProject(video: [Track(kind: .video, name: "V1", clips: [clip])], media: [media.item("med_p", "flash.mov", seconds: 2)])
        var context = EditContext(seed: 1)
        let frame = project.settings.frameRate.frameDuration
        try Editing.apply(.holdFrame(clipID: "clip_p", range: TimeRange(start: frame.scaled(by: 15), duration: frame)), to: &project, context: &context)
        XCTAssertEqual(project.videoTracks[0].clips.count, 1)
        let frames = try await FrameScanner.scan(RenderContext(project: project, folder: media.projectFolder), ranges: [TimeRange(start: .zero, end: t(2))], width: 128)
        XCTAssertEqual(frames.count, 60)
        XCTAssertLessThan(frames[15].difference(from: frames[14]), 0.01, "frame 15 shows frame 14, not the white flash")
        XCTAssertTrue(QualityCheck.frameProblems(frames, in: project).isEmpty, "\(QualityCheck.frameProblems(frames, in: project).map(\.message))")
    }

    /// A reader that starts partway through a held frame could stall forever
    /// (the Convex 1.49 release edit: `tandem check` hung silently on 1:00
    /// to 1:10, where a push went between two clips holding their edges).
    /// Whether it does depends on the exact start, so this tries many.
    func testScanningFromInsideAFreezeFrameDoesntStall() async throws {
        let media = try TestMedia()
        try await media.movie("grey.mov", seconds: 3, draw: { _, c in TestMedia.fill(c, 0.5, 0.5, 0.5) })
        // A freeze, and a clip that runs out of file and holds its last frame.
        for clip in [
            Clip(id: "clip_f", content: .media(mediaID: "med_g"), start: .zero, duration: t(1.7), sourceStart: t(1), freezeFrame: true),
            Clip(id: "clip_r", content: .media(mediaID: "med_g"), start: .zero, duration: t(1.7), sourceStart: t(2.9))
        ] {
            let project = smallProject(video: [Track(kind: .video, name: "V1", clips: [clip])], media: [media.item("med_g", "grey.mov", seconds: 3)])
            let context = RenderContext(project: project, folder: media.projectFolder)
            for start in [1.335, 1.343, 1.5, 0.5, 0.75, 1.2] {
                let range = TimeRange(start: t(start), end: t(start + 0.1))
                let frames = try await withDeadline(seconds: 30, "reading from \(start)") {
                    try await FrameScanner.scan(context, ranges: [range], width: 64)
                }
                XCTAssertFalse(frames.isEmpty, "from \(start)")
                // From the frame showing at the start.
                let showing = Time.frames(range.start.frameIndex(at: .fps30), at: .fps30)
                XCTAssertTrue(frames.allSatisfy { $0.time >= showing }, "the frames read to get there are dropped")
            }
        }
    }

    func testAHeldFrameIsReadFromItsStart() async throws {
        let media = try TestMedia()
        try await media.movie("grey.mov", seconds: 3, draw: { _, c in TestMedia.fill(c, 0.5, 0.5, 0.5) })
        let clips = [
            Clip(id: "clip_a", content: .media(mediaID: "med_g"), start: .zero, duration: t(1)),
            // Runs out of file at 1.5 s and holds its last frame.
            Clip(id: "clip_r", content: .media(mediaID: "med_g"), start: t(1), duration: t(2), sourceStart: t(2.5)),
            Clip(id: "clip_s", content: .media(mediaID: "med_g"), start: t(3), duration: t(2), sourceStart: t(1), speed: 0.5),
            Clip(id: "clip_f", content: .media(mediaID: "med_g"), start: t(5), duration: t(2), sourceStart: t(1), freezeFrame: true)
        ]
        let project = smallProject(video: [Track(kind: .video, name: "V1", clips: clips)], media: [media.item("med_g", "grey.mov", seconds: 3)])
        let built = try await CompositionAssembler.build(RenderContext(project: project, folder: media.projectFolder))
        func start(_ seconds: Double) -> Double {
            ExportPipeline.readStart(t(seconds), composition: built.composition, instructions: built.videoComposition.instructions).seconds
        }
        XCTAssertEqual(start(0.5), 0.5, accuracy: 0.001, "playing normally, it starts where it's asked")
        XCTAssertEqual(start(2.5), 1.5, accuracy: 0.001, "partway through the held last frame")
        XCTAssertEqual(start(1.5), 1.5, accuracy: 0.001, "already on its start")
        XCTAssertEqual(start(4), 4, accuracy: 0.001, "a slow clip isn't a held frame")
        XCTAssertEqual(start(6), 6, accuracy: 0.001, "a freeze isn't on the tracks, the compositor draws it")
    }

    /// At 29.97 fps a clip ending at 5 s ends between two frames. Backed up
    /// to the start of the next clip's held first frame (5 s) and only then
    /// moved onto a frame (4.9716 s), reading started inside the held last
    /// frame of the clip before. Each start it backs up to is on a frame
    /// and checked again.
    func testABackedUpStartOnAFrameIsCheckedAgain() async throws {
        let media = try TestMedia()
        try await media.movie("grey.mov", seconds: 3, draw: { _, c in TestMedia.fill(c, 0.5, 0.5, 0.5) })
        var early = Clip(id: "clip_e", content: .media(mediaID: "med_g"), start: t(5), duration: t(2), sourceStart: t(-1))
        early.holdEdges = true
        let clips = [
            // Runs out of file at 3 s and holds its last frame to 5 s.
            Clip(id: "clip_r", content: .media(mediaID: "med_g"), start: .zero, duration: t(5)),
            // Holds its first frame from 5 s to 6 s.
            early
        ]
        var project = smallProject(video: [Track(kind: .video, name: "V1", clips: clips)], media: [media.item("med_g", "grey.mov", seconds: 3)])
        let ntsc = FrameRate(30000, 1001)
        project.settings.frameRate = ntsc
        let built = try await CompositionAssembler.build(RenderContext(project: project, folder: media.projectFolder))
        let start = ExportPipeline.readStart(ExportPipeline.onFrame(t(5.5), step: ntsc.frameDuration), composition: built.composition, instructions: built.videoComposition.instructions)
        XCTAssertLessThan(start, t(2.97), "before the first clip's held last frame")
        XCTAssertEqual(start, ExportPipeline.onFrame(start, step: ntsc.frameDuration))
    }

    /// Nine clips each holding their first frame for their whole second:
    /// backing up from 8.5 s crosses all nine. It gave up after eight
    /// steps, inside the first clip's hold.
    func testABackedUpStartCrossesAsManyHoldsAsItTakes() async throws {
        let media = try TestMedia()
        try await media.movie("grey.mov", seconds: 3, draw: { _, c in TestMedia.fill(c, 0.5, 0.5, 0.5) })
        let clips = (0..<9).map { index -> Clip in
            var clip = Clip(id: "clip_\(index)", content: .media(mediaID: "med_g"), start: t(Double(index) + 0.01), duration: t(1), sourceStart: t(-1))
            clip.holdEdges = true
            return clip
        }
        var project = smallProject(video: [Track(kind: .video, name: "V1", clips: clips)], media: [media.item("med_g", "grey.mov", seconds: 3)])
        let ntsc = FrameRate(30000, 1001)
        project.settings.frameRate = ntsc
        let built = try await CompositionAssembler.build(RenderContext(project: project, folder: media.projectFolder))
        let start = ExportPipeline.readStart(ExportPipeline.onFrame(t(8.5), step: ntsc.frameDuration), composition: built.composition, instructions: built.videoComposition.instructions)
        XCTAssertLessThan(start, t(0.01), "before the first clip's hold")
    }

    /// When AVFoundation stalls anyway, the scan says so instead of waiting
    /// forever. Starting inside a held frame, which the scan no longer does,
    /// is a real stall to try it on: here a clip that runs out of file.
    func testAStalledReaderFailsWithAClearMessage() async throws {
        let media = try TestMedia()
        try await media.movie("grey.mov", seconds: 3, draw: { _, c in TestMedia.fill(c, 0.5, 0.5, 0.5) })
        let clip = Clip(id: "clip_r", content: .media(mediaID: "med_g"), start: .zero, duration: t(1.7), sourceStart: t(2.9))
        let project = smallProject(video: [Track(kind: .video, name: "V1", clips: [clip])], media: [media.item("med_g", "grey.mov", seconds: 3)])
        var context = RenderContext(project: project, folder: media.projectFolder)
        context.sizeOverride = CGSize(width: 64, height: 36)
        let built = try await CompositionAssembler.build(context)
        let tracks = try await built.composition.loadTracks(withMediaType: .video)
        let source = Unchecked((built: built, tracks: tracks))
        var stalls = 0
        for start in [1.335, 1.343, 1.5, 0.5, 0.75, 1.2] {
            let range = TimeRange(start: t(start), end: t(start + 0.1))
            do {
                _ = try await withDeadline(seconds: 20, "the stall watch, from \(start)") {
                    try await FrameScanner.read(source.value.built, tracks: source.value.tracks, range: range, scanlines: false, stallLimit: 2, from: range.start)
                }
            } catch {
                XCTAssertTrue("\(error)".contains("stopped handing over frames"), "\(error)")
                XCTAssertTrue("\(error)".contains("\(range.start)"), "says where: \(error)")
                stalls += 1
            }
        }
        try XCTSkipIf(stalls == 0, "AVFoundation didn't stall from any of these starts on this macOS")
    }

    /// The clock is passed in: real sleeps this short are flaky on a busy Mac.
    func testTheStallWatchLeavesAReadThatKeepsGoing() {
        let fired = LockedCount()
        let watch = StallWatch(limit: 1000) { fired.add() }
        defer { watch.stop() }
        watch.tick(at: Date() + 900)
        watch.noteProgress()
        watch.tick(at: Date() + 900)
        XCTAssertFalse(watch.stalled, "each frame starts the wait again")
        watch.tick(at: Date() + 1001)
        XCTAssertTrue(watch.stalled)
        watch.tick(at: Date() + 2001)
        XCTAssertEqual(fired.count, 1, "once")
    }

    /// The privacy reader reads each frame's text between samples, which a
    /// fresh install's first frame takes 30 to 40 s over: that isn't
    /// AVFoundation stalling, and the wait starts again after it.
    func testTheStallWatchDoesntCountWorkBetweenFrames() {
        let fired = LockedCount()
        let watch = StallWatch(limit: 1000) { fired.add() }
        defer { watch.stop() }
        watch.paused {
            watch.tick(at: Date() + 5000)
            XCTAssertFalse(watch.stalled, "not while the caller works")
        }
        watch.tick(at: Date() + 900)
        XCTAssertFalse(watch.stalled, "the wait starts again after it")
        watch.tick(at: Date() + 1001)
        XCTAssertTrue(watch.stalled)
    }

    func testOnlyTheRangesAskedForAreRead() async throws {
        let media = try TestMedia()
        try await media.movie("grey.mov", seconds: 3, draw: { _, c in TestMedia.fill(c, 0.5, 0.5, 0.5) })
        let clip = Clip(id: "clip_g", content: .media(mediaID: "med_g"), start: .zero, duration: t(3))
        let project = smallProject(video: [Track(kind: .video, name: "V1", clips: [clip])], media: [media.item("med_g", "grey.mov", seconds: 3)])
        let ranges = [TimeRange(start: t(0.5), end: t(1)), TimeRange(start: t(2), end: t(2.5))]
        let frames = try await FrameScanner.scan(RenderContext(project: project, folder: media.projectFolder), ranges: ranges, width: 128)
        XCTAssertEqual(frames.count, 30)
        XCTAssertEqual(frames.first?.time.seconds ?? 0, 0.5, accuracy: 0.001)
        XCTAssertTrue(QualityCheck.frameProblems(frames, in: project).isEmpty, "the jump between the two isn't a flicker")
    }

    func testALongStretchIsReadInPiecesSideBySideWithEveryFrameOnce() async throws {
        let media = try TestMedia()
        // Grey for 24 s, with one white frame at 12 s, across the grid
        // the pieces are cut on.
        try await media.movie("long.mov", seconds: 24, draw: { frame, c in
            TestMedia.fill(c, 0.4, 0.4, 0.4)
            if frame == 360 { TestMedia.fill(c, 1, 1, 1) }
        })
        let clip = Clip(id: "clip_l", content: .media(mediaID: "med_l"), start: .zero, duration: t(24))
        let project = smallProject(video: [Track(kind: .video, name: "V1", clips: [clip])], media: [media.item("med_l", "long.mov", seconds: 24)])
        let frames = try await FrameScanner.scan(RenderContext(project: project, folder: media.projectFolder), ranges: [TimeRange(start: t(3), end: t(23))], width: 128)
        XCTAssertEqual(frames.count, 600)
        XCTAssertEqual(frames.first?.time.seconds ?? 0, 3, accuracy: 0.001)
        XCTAssertTrue(zip(frames, frames.dropFirst()).allSatisfy { $1.time > $0.time }, "in order, none twice")
        XCTAssertEqual(QualityCheck.frameProblems(frames, in: project).map(\.start.seconds), [12])
    }

    /// A range inside one frame (1.010 to 1.025 s at 30 fps) measures the
    /// frame showing at its start, as an export of it writes and the
    /// privacy check reads; it measured nothing.
    func testARangeInsideAFrameMeasuresTheFrameShowing() async throws {
        let media = try TestMedia()
        try await media.movie("grey.mov", seconds: 2, draw: { _, c in TestMedia.fill(c, 0.5, 0.5, 0.5) })
        let clip = Clip(id: "clip_g", content: .media(mediaID: "med_g"), start: .zero, duration: t(2))
        let project = smallProject(video: [Track(kind: .video, name: "V1", clips: [clip])], media: [media.item("med_g", "grey.mov", seconds: 2)])
        let frames = try await FrameScanner.scan(RenderContext(project: project, folder: media.projectFolder), ranges: [TimeRange(start: t(1.01), end: t(1.025))], width: 128)
        XCTAssertEqual(frames.map(\.time), [t(1)])
    }

    /// The piece from 10 s at 29.97 fps was read from 10 s itself, off the
    /// project's frames, so it read the timeline 10 ms before each of them,
    /// and only one before the end of a timeline ending at 10.015 s: the
    /// picture at 10 s, not the last frame (10.01 s) an export draws. Every
    /// piece reads the project's own frames.
    func testPiecesReadTheProjectsFramesAtNTSCRates() async throws {
        let media = try TestMedia()
        try await media.movie("grey.mov", seconds: 11, draw: { _, c in TestMedia.fill(c, 0.5, 0.5, 0.5) })
        let end = t(10.015)
        let clip = Clip(id: "clip_g", content: .media(mediaID: "med_g"), start: .zero, duration: end)
        var project = smallProject(video: [Track(kind: .video, name: "V1", clips: [clip])], media: [media.item("med_g", "grey.mov", seconds: 11)])
        let ntsc = FrameRate(30000, 1001)
        project.settings.frameRate = ntsc
        let frames = try await FrameScanner.scan(RenderContext(project: project, folder: media.projectFolder), ranges: [TimeRange(start: t(9.5), end: end)], width: 128)
        let first = t(9.5).frameIndex(at: ntsc)
        XCTAssertEqual(frames.map(\.time), (first...300).map { Time.frames($0, at: ntsc) }, "the frames from the one showing at 9.5 s to the last, at 10.01 s")
    }

    /// AVFoundation's HDR to SDR conversion settles over a reader's first
    /// frames, so a piece read from its own start began a tenth brighter
    /// than the frame before it: the workbench short (an iPhone's HLG take,
    /// 19 Nov 2026) showed a flicker at every 10 s mark the scan's pieces
    /// are cut on, which moved with the grid when the timeline moved.
    func testHDRPiecesReadTheSameAsOneStretch() async throws {
        let media = try TestMedia()
        // A gradient with a bright window, moving a little each frame, in
        // 10-bit HLG.
        try await media.movie("hlg.mov", seconds: 12, hlg: true, draw: { frame, c in
            for x in stride(from: 0, to: 320, by: 8) {
                let v = 0.15 + 0.5 * Double(x) / 320
                c.setFillColor(CGColor(srgbRed: v, green: v * 0.9, blue: v * 0.8, alpha: 1))
                c.fill(CGRect(x: x, y: 0, width: 8, height: 180))
            }
            c.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            c.fill(CGRect(x: 40 + frame % 40, y: 30, width: 90, height: 60))
        })
        let clip = Clip(id: "clip_h", content: .media(mediaID: "med_h"), start: .zero, duration: t(12))
        let project = smallProject(video: [Track(kind: .video, name: "V1", clips: [clip])], media: [media.item("med_h", "hlg.mov", seconds: 12)])
        let context = RenderContext(project: project, folder: media.projectFolder)
        let range = TimeRange(start: t(9), end: t(11))
        let frames = try await FrameScanner.scan(context, ranges: [range], width: 128)
        XCTAssertEqual(frames.count, 60)

        // The same stretch read straight through from the start, as an
        // export reads it.
        var small = context
        small.sizeOverride = CGSize(width: 128, height: 72)
        let built = try await CompositionAssembler.build(await ConvertedMedia.prepare(small).0)
        let hdr = await FrameScanner.hasHDR(built.composition)
        XCTAssertTrue(hdr)
        let tracks = try await built.composition.loadTracks(withMediaType: .video)
        let straight = try await FrameScanner.read(built, tracks: tracks, range: range, scanlines: false, from: .zero)
        XCTAssertEqual(straight.map(\.time), frames.map(\.time))
        for (scanned, read) in zip(frames, straight) {
            XCTAssertLessThan(scanned.difference(from: read), 0.01, "\(scanned.time) differs from reading straight through")
        }
        XCTAssertTrue(QualityCheck.frameProblems(frames, in: project).isEmpty, "\(QualityCheck.frameProblems(frames, in: project).map(\.message))")

    }

    /// A proxy of an HDR take is 8-bit HEVC still tagged HLG, which
    /// AVFoundation converts the same way, so it counts as HDR too (and
    /// `containsHDRVideo`, which wants 10 bits, would miss it).
    func testAnEightBitHLGProxyIsHDR() async throws {
        let media = try TestMedia()
        try await media.movie("proxy.mov", seconds: 1, hlg: true, tenBit: false, draw: { _, c in TestMedia.fill(c, 0.5, 0.5, 0.5) })
        try await media.movie("sdr.mov", seconds: 1, codec: .hevc, draw: { _, c in TestMedia.fill(c, 0.5, 0.5, 0.5) })
        for (name, hdr) in [("proxy.mov", true), ("sdr.mov", false)] {
            let clip = Clip(id: "clip_p", content: .media(mediaID: "med_p"), start: .zero, duration: t(1))
            let project = smallProject(video: [Track(kind: .video, name: "V1", clips: [clip])], media: [media.item("med_p", name, seconds: 1)])
            let built = try await CompositionAssembler.build(await ConvertedMedia.prepare(RenderContext(project: project, folder: media.projectFolder)).0)
            let found = await FrameScanner.hasHDR(built.composition)
            XCTAssertEqual(found, hdr, name)
        }
    }

    func testPiecesComeBackInOrderWhateverFinishesFirst() async throws {
        let pieces = (0..<7).map { TimeRange(start: t(Double($0) * 10), end: t(Double($0 + 1) * 10)) }
        let joined = try await FrameScanner.inParallel(pieces, limit: 3) { piece -> [Int] in
            let index = Int(piece.start.seconds / 10)
            try await Task.sleep(nanoseconds: UInt64((7 - index) * 3_000_000))
            return [index * 2, index * 2 + 1]
        }
        XCTAssertEqual(joined, Array(0..<14))
    }
}

/// Checks scan at utility priority so they give way to Mike's own work;
/// the viewer and exports keep theirs.
final class ScanPriorityTests: XCTestCase {
    func testScansGiveWayToOtherWork() {
        XCTAssertEqual(TandemUtilityCompositor().queue.qos, .utility)
        XCTAssertEqual(TandemCompositor().queue.qos, .userInitiated)
        XCTAssertEqual(TandemRGBCompositor().queue.qos, .userInitiated)
        XCTAssertEqual(FrameScanner.readerQoS, .utility)
    }

    /// The scan reads through its own compositor, not the viewer's.
    func testTheScanReadsThroughTheScanCompositor() async throws {
        let media = try TestMedia()
        try await media.movie("a.mov", seconds: 1, draw: { _, context in TestMedia.fill(context, 1, 0, 0) })
        let clip = Clip(id: "clip_a", content: .media(mediaID: "med_a"), start: .zero, duration: t(1))
        let project = Project(name: "Scan", settings: ProjectSettings(width: 320, height: 180, frameRate: .fps30),
                              media: [media.item("med_a", "a.mov", seconds: 1)], videoTracks: [Track(kind: .video, name: "V1", clips: [clip])], audioTracks: [])
        let built = try await CompositionAssembler.build(RenderContext(project: project, folder: media.projectFolder))
        XCTAssertTrue(FrameScanner.scanComposition(built).customVideoCompositorClass == TandemUtilityCompositor.self)
    }
}
