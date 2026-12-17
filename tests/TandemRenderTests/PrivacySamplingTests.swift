import XCTest
@testable import TandemCore
@testable import TandemRender

/// `tandem check --privacy` by default (17 Dec 2026): every half second,
/// the first frame of each change on screen and every frame of a
/// transition, skipping what shows only the camera. Reading every frame
/// (#135) took over half an hour for 17 minutes of 4K. These hold the
/// sampled read to what it promises; `--every-frame` keeps #135's
/// guarantees (`PrivacyScanTests.testAnExposureEntirelyBetweenHalfSecondSamplesIsFound`).
///
/// In an extension, to share `PrivacyScanTests`' made-up frames.
extension PrivacyScanTests {
    var email: ReadLine { ReadLine(text: "jane@example.com", box: CGRect(x: 0.2, y: 0.3, width: 0.3, height: 0.02)) }

    var camera: MediaItem {
        MediaItem(
            id: "med_camera", path: "source/camera.mov", kind: .video, role: .camera,
            duration: t(120), frameRate: .fps30, width: 3840, height: 2160, hasVideo: true
        )
    }
    var other: MediaItem {
        MediaItem(
            id: "med_other", path: "source/other.mov", kind: .video, role: .screen,
            duration: t(120), frameRate: .fps30, width: 3840, height: 2160, hasVideo: true
        )
    }

    func testASampledReadFindsAnEmailToTheFrameFromAFractionOfTheFrames() async throws {
        let reader = FakeReader()
        // From frame 301 (10.033 s) up to frame 453 (15.1 s), between the
        // half-second samples at both ends.
        reader.shows = [(frame(301), frame(453), email)]
        let found = try await run(project(), reader, reading: .standard)
        XCTAssertEqual(found.problems.count, 1)
        XCTAssertEqual(found.problems.first?.start, frame(301), "every frame between the last sample without it and the first with it is read")
        XCTAssertEqual(found.problems.first?.end, frame(453))
        guard case .redact(let range, _, _, _, _, _, _)? = found.problems.first?.fix else { return XCTFail("a redact") }
        XCTAssertEqual(range, TimeRange(start: frame(301), end: frame(453)))
        // 120 half seconds, and the 14 frames between samples at each edge.
        XCTAssertEqual(found.plan.times.count, 120)
        XCTAssertEqual(found.edgeFrames, 28)
        XCTAssertEqual(reader.asked, 148)
        XCTAssertEqual(found.plan.frames, 1800)
    }

    func testASampledReadReadsAClipShorterThanHalfASecond() async throws {
        var p = project()
        p.media.append(other)
        // Frames 303 to 308: no half-second sample lands on it.
        p.videoTracks.append(Track(id: "trk_flash", kind: .video, name: "Flash", clips: [
            Clip(id: "clip_flash", content: .media(mediaID: "med_other"), start: frame(303), duration: frame(6), sourceStart: .zero)
        ], rippleMode: .cut))
        let reader = FakeReader()
        reader.shows = [(frame(303), frame(309), email)]
        let found = try await run(p, reader, reading: .standard)
        XCTAssertTrue(found.plan.times.contains(frame(303)), "the clip's first frame")
        XCTAssertEqual(found.problems.count, 1)
        XCTAssertEqual(found.problems.first?.start, frame(303))
        XCTAssertEqual(found.problems.first?.end, frame(309))
        XCTAssertTrue(found.problems.first?.message.contains("other.mov") == true, found.problems.first?.message ?? "")
    }

    func testASampledReadReadsEveryFrameOfATransition() async throws {
        var p = project()
        p.videoTracks[0].clips[0].duration = t(2)
        p.media.append(other)
        p.videoTracks[0].clips.append(Clip(id: "clip_other", content: .media(mediaID: "med_other"), start: t(2), duration: t(2), sourceStart: t(1)))
        p.videoTracks[0].transitions = [Transition(type: .wipe, duration: t(1), fromClipID: "clip_screen", toClipID: "clip_other")]
        let window = try XCTUnwrap(p.videoTracks[0].transitions[0].window(on: p.videoTracks[0]))
        // Two frames inside the wipe, off the half-second grid and off the
        // window's own edges: the launch video's leak through a section
        // card's wipe was about this long.
        let inside = frame(Int(window.start.frameIndex(at: .fps30)) + 4)
        XCTAssertNotEqual(inside.flicks % PrivacyCheck.sampleStep.flicks, 0)
        let reader = FakeReader()
        reader.shows = [(inside, inside + frame(2), email)]
        let found = try await run(p, reader, to: 4, reading: .standard)
        // Mixed in the wipe, it's flagged on both pictures, to the frame.
        XCTAssertFalse(found.problems.isEmpty)
        for problem in found.problems {
            XCTAssertEqual(problem.start, inside, problem.message)
            XCTAssertEqual(problem.end, inside + frame(2), problem.message)
        }
        var time = window.start
        while time < window.end {
            XCTAssertTrue(found.plan.times.contains(time), "\(time) in the transition is read")
            time += frame(1)
        }
    }

    /// The price of sampling: one picture showing text for under half a
    /// second between samples isn't read. `--every-frame` reads it.
    func testASampledReadCanMissTextFlashingInsideOnePicture() async throws {
        let reader = FakeReader()
        reader.shows = [(t(0.1), t(0.3), email)]
        let sampled = try await run(project(), reader, to: 1, reading: .standard)
        XCTAssertEqual(sampled.problems, [])
        let every = try await run(project(), reader, to: 1, reading: PrivacyCheck.Reading(everyFrame: true, all: false))
        XCTAssertEqual(every.problems.count, 1)
    }

    /// Camera for 10 s (with a title over it), the screen as a picture in
    /// picture over the camera for 10 s, then the camera again: only the
    /// middle is read, unless `all`.
    func cameraProject() -> Project {
        var p = project()
        p.media = [camera, screen]
        var pip = VideoProperties()
        pip.transform = Transform(position: Point(x: 0.75, y: 0.5), scale: 0.5)
        p.videoTracks = [
            Track(id: "trk_camera", kind: .video, name: "Camera", clips: [
                Clip(id: "clip_camera", content: .media(mediaID: "med_camera"), start: .zero, duration: t(30), sourceStart: .zero)
            ], rippleMode: .cut),
            Track(id: "trk_screen", kind: .video, name: "Screen", clips: [
                Clip(id: "clip_screen", content: .media(mediaID: "med_screen"), start: t(10), duration: t(10), sourceStart: .zero, video: pip)
            ], rippleMode: .cut),
            Track(id: "trk_text", kind: .video, name: "Text", clips: [
                Clip(id: "clip_title", content: .text(TextContent(text: "Hello")), start: t(2), duration: t(4))
            ], rippleMode: .follow)
        ]
        return p
    }

    func testWhatShowsOnlyTheCameraIsSkipped() async throws {
        let reader = FakeReader()
        // On the camera all along (a whiteboard behind Mike, say), and on
        // the screen while it shows.
        reader.shows = [(.zero, t(30), email)]
        let found = try await run(cameraProject(), reader, to: 30, reading: .standard)
        XCTAssertEqual(found.plan.cameraOnly, [TimeRange(start: .zero, end: t(10)), TimeRange(start: t(20), end: t(30))])
        XCTAssertEqual(found.plan.regions, [TimeRange(start: t(10), end: t(20))])
        XCTAssertTrue(reader.askedTimes.allSatisfy { $0 >= t(10) && $0 < t(20) }, "nothing read while only the camera shows")
        XCTAssertFalse(found.problems.isEmpty)
        XCTAssertTrue(found.problems.allSatisfy { $0.start >= t(10) && $0.end <= t(20) }, "\(found.problems.map { "\($0.start)-\($0.end)" })")

        let all = FakeReader()
        all.shows = reader.shows
        let everything = try await run(cameraProject(), all, to: 30, reading: PrivacyCheck.Reading(everyFrame: false, all: true))
        XCTAssertEqual(everything.plan.cameraOnly, [])
        XCTAssertTrue(everything.problems.contains { $0.start < t(10) }, "--all reads the camera too")
    }

    func onlyCamera(_ p: Project, at seconds: Double) -> Bool {
        let plan = RenderPlanner.plan(p, format: nil, assets: nil)
        let instruction = plan.instructions.first { $0.range.contains(t(seconds)) }!
        return PrivacyCheck.showsOnlyCamera(instruction, at: t(seconds), in: p, canvas: CGSize(width: 3840, height: 2160), format: nil)
    }

    func testOnlyCameraFootageAndTandemsOwnTextCountAsCameraOnly() {
        let p = cameraProject()
        XCTAssertTrue(onlyCamera(p, at: 1))
        XCTAssertTrue(onlyCamera(p, at: 3), "with a title over it")
        XCTAssertFalse(onlyCamera(p, at: 15), "a screen recording as a picture in picture")
        for role in [MediaRole.broll, .image, .sticker, .graphic, .screen, .other] {
            var q = p
            q.media[0].role = role
            XCTAssertFalse(onlyCamera(q, at: 1), "\(role)")
        }
    }

    /// Mike's screen recording usually runs on under the camera while he
    /// talks to it full frame (the Threadbear launch video's Screen track
    /// is one recording end to end): the camera hides it then, unless
    /// anything lets it show through.
    func testAFullFrameCameraHidesTheScreenUnderIt() {
        var p = project()
        p.media = [screen, camera]
        p.videoTracks = [
            Track(id: "trk_screen", kind: .video, name: "Screen", clips: [
                Clip(id: "clip_screen", content: .media(mediaID: "med_screen"), start: .zero, duration: t(30), sourceStart: .zero)
            ], rippleMode: .cut),
            Track(id: "trk_camera", kind: .video, name: "Camera", clips: [
                Clip(id: "clip_camera", content: .media(mediaID: "med_camera"), start: .zero, duration: t(30), sourceStart: .zero)
            ], rippleMode: .cut)
        ]
        XCTAssertTrue(onlyCamera(p, at: 5))
        let read = PrivacyCheck.plan(project: p, ranges: [TimeRange(start: .zero, end: t(30))], renderedEnd: t(30), reading: .standard)
        XCTAssertEqual(read.cameraOnly, [TimeRange(start: .zero, end: t(30))])
        XCTAssertEqual(read.times, [])

        func shows(_ change: (inout Clip) -> Void, _ why: String, at seconds: Double = 5) {
            var q = p
            change(&q.videoTracks[1].clips[0])
            XCTAssertFalse(onlyCamera(q, at: seconds), why)
        }
        shows({ $0.video = VideoProperties(transform: Transform(position: Point(x: 0.85, y: 0.8), scale: 0.3)) }, "a picture in picture")
        shows({ $0.video = VideoProperties(cutout: Cutout()) }, "a cutout")
        shows({ $0.video = VideoProperties(opacity: 0.9) }, "see-through")
        shows({ $0.video = VideoProperties(crop: Crop(left: 0.1)) }, "cropped")
        shows({ $0.video = VideoProperties(transform: Transform(rotation: 5)) }, "turned")
        shows({ $0.video = VideoProperties(transform: Transform(position: Point(x: 0.6, y: 0.5))) }, "moved aside")
        shows({ $0.video = VideoProperties(effects: [Effect(type: "dropShadow")]) }, "an effect that moves pixels")
        shows({ $0.keyframes = ["video.opacity": [Keyframe(time: .zero, value: .number(1)), Keyframe(time: t(10), value: .number(0))]] }, "fading out", at: 5)
        var fitted = p
        // A 4:3 camera on a 16:9 frame: the screen shows in the bars.
        fitted.media[1].width = 1440
        fitted.media[1].height = 1080
        XCTAssertFalse(onlyCamera(fitted, at: 5), "pillarboxed")
        var zoomed = p
        zoomed.videoTracks[1].clips[0].video = VideoProperties(transform: Transform(scale: 1.4))
        XCTAssertTrue(onlyCamera(zoomed, at: 5), "zoomed in, it still covers")
        var alpha = p
        alpha.media[1].hasAlpha = true
        XCTAssertFalse(onlyCamera(alpha, at: 5), "a camera with alpha")
        shows({ $0.video = VideoProperties(transform: Transform(scale: -1)) }, "a scale export can't draw")

        // As the export placed it: a camera with no picture (its file
        // missing, or one that can't be decoded) or a 4:3 file under 16:9
        // metadata hides nothing.
        func placed(_ pictures: [String: PlacedPicture]) -> PrivacyCheck.ReadPlan {
            PrivacyCheck.plan(project: p, ranges: [TimeRange(start: .zero, end: t(30))], renderedEnd: t(30), pictures: pictures, reading: .standard)
        }
        XCTAssertEqual(placed(["clip_camera": PlacedPicture(size: CGSize(width: 3840, height: 2160), opaque: true)]).cameraOnly, [TimeRange(start: .zero, end: t(30))])
        XCTAssertEqual(placed([:]).regions, [TimeRange(start: .zero, end: t(30))], "no picture")
        XCTAssertEqual(placed(["clip_camera": PlacedPicture(size: CGSize(width: 3840, height: 2160), opaque: false)]).cameraOnly, [], "alpha")
        XCTAssertEqual(placed(["clip_camera": PlacedPicture(size: CGSize(width: 1440, height: 1080), opaque: true)]).cameraOnly, [], "4:3")
    }

    /// A picture in picture that fades up (and out again) has nothing to
    /// read on its first frame: the frames its keyframes land on are read
    /// too, and every frame round one that shows something.
    func testAPieceThatFadesIsReadOnItsKeyframes() async throws {
        let up = [Keyframe(time: .zero, value: .number(0)), Keyframe(time: frame(1), value: .number(1))]
        let upAndDown = [Keyframe(time: .zero, value: .number(0)), Keyframe(time: frame(3), value: .number(1)), Keyframe(time: frame(6), value: .number(0))]
        // Off the frame grid, held: it shows from the frame after the key.
        let held = [Keyframe(time: .zero, value: .number(0), interpolation: .hold), Keyframe(time: t(0.05), value: .number(1))]
        // Across the frame and off again between keys 5 frames apart.
        let across = [Keyframe(time: .zero, value: .point(Point(x: -0.5, y: 0.5)), interpolation: .linear), Keyframe(time: frame(5), value: .point(Point(x: 1.5, y: 0.5)))]
        let cases: [(Int, Int, String, [Keyframe], Range<Int>)] = [
            (303, 6, "video.opacity", up, 304..<309), (300, 15, "video.opacity", up, 301..<315), (30, 15, "video.opacity", up, 31..<45),
            (303, 7, "video.opacity", upAndDown, 305..<308), (303, 6, "video.opacity", held, 305..<309), (303, 6, "video.transform.position", across, 305..<307),
        ]
        for (start, length, path, keys, shows) in cases {
            var p = cameraProject()
            p.videoTracks[1].clips[0].start = frame(start)
            p.videoTracks[1].clips[0].duration = frame(length)
            p.videoTracks[1].clips[0].keyframes = [path: keys]
            let reader = FakeReader()
            reader.shows = [(frame(shows.lowerBound), frame(shows.upperBound), email)]
            let found = try await run(p, reader, to: 30, reading: .standard)
            let at = "\(start)+\(length): \(found.problems.map { "\($0.start)-\($0.end)" })"
            // Moving, it can be put down to a different picture frame to
            // frame: what matters is that every frame is flagged.
            XCTAssertEqual(found.problems.map(\.start).min(), frame(shows.lowerBound), at)
            XCTAssertEqual(found.problems.map(\.end).max(), frame(shows.upperBound), at)
        }
        // One that doesn't move costs nothing more.
        let still = try await run(cameraProject(), FakeReader(), to: 30, reading: .standard)
        XCTAssertEqual(still.plan.times.count, 20)
    }

    func testAnEstimateCountsWhatItWouldReadWithoutReading() {
        let plan = PrivacyCheck.plan(project: cameraProject(), ranges: [TimeRange(start: .zero, end: t(30))], renderedEnd: t(30), reading: .standard)
        XCTAssertEqual(plan.readDuration, t(10))
        XCTAssertEqual(plan.cameraOnlyDuration, t(20))
        XCTAssertEqual(plan.frames, 300)
        XCTAssertEqual(plan.times.count, 20, "every half second of the picture in picture")
        let every = PrivacyCheck.plan(project: cameraProject(), ranges: [TimeRange(start: .zero, end: t(30))], renderedEnd: t(30), reading: .everything)
        XCTAssertEqual(every.times.count, 900)
    }
}
