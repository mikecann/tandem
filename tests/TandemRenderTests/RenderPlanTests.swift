import XCTest
import TandemCore
import TandemMedia
@testable import TandemRender

func t(_ seconds: Double) -> Time { Time(seconds: seconds) }

/// Supplies analysis results straight from a table, for tests.
final class FakeAssets: RenderAssets, @unchecked Sendable {
    var proxies: [String: URL] = [:]
    var mattes: [String: URL] = [:]
    /// Mattes made in the person-only mode, when a test needs both.
    var personMattes: [String: URL] = [:]
    var voices: [String: URL] = [:]
    var loudnesses: [String: Loudness] = [:]
    /// Media whose matte is a stand-in from before an RVM version change.
    var standInMattes: Set<String> = []
    func matteIsStandIn(for item: MediaItem) -> Bool { standInMattes.contains(item.id) }

    func proxyURL(for item: MediaItem) -> URL? { proxies[item.id] }
    func matteURL(for item: MediaItem) -> URL? { mattes[item.id] }
    func matteURL(for item: MediaItem, mode: CutoutMode) -> URL? { mode == .person ? personMattes[item.id] : mattes[item.id] }
    func isolatedVoiceURL(for item: MediaItem) -> URL? { voices[item.id] }
    var separations: [String: SeparationStems] = [:]
    func separation(for item: MediaItem, prompt: String) -> SeparationStems? { separations["\(item.id)|\(prompt)"] }
    func loudness(for item: MediaItem) -> Loudness? { loudnesses[item.id] }
    /// By media ID: copies and the stretches they cover.
    var upscaled: [String: [(span: UpscaleSpan, url: URL)]] = [:]
    func upscaledURL(for item: MediaItem, covering range: TimeRange) -> URL? {
        upscaled[item.id]?.first { $0.span.contains(range) }?.url
    }
    /// By media ID: mattes of stretches, served while the whole file's
    /// isn't there.
    var matteSpans: [String: [(span: UpscaleSpan, url: URL)]] = [:]
    func matteURL(for item: MediaItem, mode: CutoutMode?, covering range: TimeRange) -> URL? {
        let whole = mode.map { matteURL(for: item, mode: $0) } ?? matteURL(for: item)
        return whole ?? matteSpans[item.id]?.first { $0.span.contains(range) }?.url
    }
    func matteIsStandIn(for item: MediaItem, mode: CutoutMode?, covering range: TimeRange) -> Bool { matteIsStandIn(for: item) }
    /// By media ID: converted copies of files macOS can't decode.
    var converted: [String: URL] = [:]
    func convertedURL(for item: MediaItem) -> URL? { converted[item.id] }
}

extension StackNode {
    var clipIDs: [String] { layers.map(\.clipID) }
}

final class RenderPlanTests: XCTestCase {
    var camera = MediaItem(id: "med_cam", path: "cam.mov", kind: .video, role: .camera, duration: t(60), width: 3840, height: 2160, hasVideo: true, hasAudio: true)
    var screen = MediaItem(id: "med_scr", path: "scr.mov", kind: .video, role: .screen, duration: t(60), width: 3200, height: 1800, hasVideo: true, hasAudio: true)
    var image = MediaItem(id: "med_img", path: "shot.png", kind: .image, role: .image, width: 1920, height: 1080, hasVideo: false)
    var music = MediaItem(id: "med_music", path: "bed.m4a", kind: .audio, role: .music, duration: t(120), hasAudio: true)

    func project(video: [Track], audio: [Track] = []) -> Project {
        Project(name: "Plan", media: [camera, screen, image, music], videoTracks: video, audioTracks: audio)
    }

    /// A hold's stretch is planned out to the project's frames, so every
    /// frame showing any of it is held: a slip off the frame grid left the
    /// last frame of a hold playing the flash.
    func testAHoldIsPlannedOutToWholeFrames() {
        var clip = Clip(id: "clip_c", content: .media(mediaID: "med_cam"), start: .zero, duration: t(10), sourceStart: t(0.96))
        let frame = FrameRate.fps30.frameDuration
        // The flash is at file time 2, held for a frame: 1.04 on the timeline.
        clip.holds = [HeldFrame(source: TimeRange(start: t(2), duration: frame), frame: t(2) - frame)]
        let plan = RenderPlanner.plan(project(video: [Track(kind: .video, name: "V1", clips: [clip])]), format: nil, assets: nil)
        let hold = plan.videoSegments.first { $0.role == .picture }?.holds.first?.timeline
        // Frames 31 (1.0333) and 32 (1.0667) each show part of the flash.
        XCTAssertEqual(hold?.start, Time.frames(31, at: .fps30))
        XCTAssertEqual(hold?.end, Time.frames(33, at: .fps30))

        // Half a millisecond past a frame is still that frame showing it.
        clip.sourceStart = t(1) - Time(flicks: 1624 * Time.flicksPerSample48k)
        let late = RenderPlanner.plan(project(video: [Track(kind: .video, name: "V1", clips: [clip])]), format: nil, assets: nil)
        XCTAssertEqual(late.videoSegments.first { $0.role == .picture }?.holds.first?.timeline.end, Time.frames(33, at: .fps30))
    }

    func mediaClip(_ id: String, _ media: String, start: Double, duration: Double, source: Double = 10, speed: Double = 1) -> Clip {
        Clip(id: id, content: .media(mediaID: media), start: t(start), duration: t(duration), sourceStart: t(source), speed: speed)
    }

    func testLayersStackBottomTrackFirst() {
        let v1 = Track(kind: .video, name: "Screen", clips: [mediaClip("clip_s", "med_scr", start: 0, duration: 10)])
        let v2 = Track(kind: .video, name: "Camera", clips: [mediaClip("clip_c", "med_cam", start: 2, duration: 4)])
        let v3 = Track(kind: .video, name: "Text", clips: [Clip(id: "clip_t", content: .text(TextContent(text: "Hi")), start: t(3), duration: t(1))])
        let plan = RenderPlanner.plan(project(video: [v1, v2, v3]), format: nil, assets: nil)

        XCTAssertEqual(plan.duration, t(10))
        XCTAssertEqual(plan.instructions.map(\.range), [
            TimeRange(start: t(0), end: t(2)),
            TimeRange(start: t(2), end: t(3)),
            TimeRange(start: t(3), end: t(4)),
            TimeRange(start: t(4), end: t(6)),
            TimeRange(start: t(6), end: t(10))
        ])
        XCTAssertEqual(plan.instructions[2].stack.flatMap(\.clipIDs), ["clip_s", "clip_c", "clip_t"])
        XCTAssertEqual(plan.instructions[0].stack.flatMap(\.clipIDs), ["clip_s"])
        // Text is drawn by the compositor, so it gets no composition track.
        XCTAssertEqual(plan.videoSegments.map(\.clipID).sorted(), ["clip_c", "clip_s"])
        XCTAssertEqual(plan.videoTrackCount, 2)
    }

    func testAPrivacyCopyWithItsBlurOffIsntDrawn() {
        // The Threadbear launch video: with "Turn off blur" on a privacy
        // copy, the copy still drew the same footage over itself, and its
        // crop edges left a faint seam (up to 30 levels off along a row).
        var video = VideoProperties()
        // Current privacy copies carry their managed role explicitly.
        video.redaction = Rect(x: 0.2, y: 0.2, width: 0.6, height: 0.6)
        video.crop = Crop(left: 0.2, top: 0.2, right: 0.2, bottom: 0.2)
        video.effects = [Effect(type: "blur", enabled: false, params: ["radius": .number(24)])]
        let off = Clip(id: "clip_off", name: "Privacy: email", content: .media(mediaID: "med_scr"), start: t(0), duration: t(4), sourceStart: t(10), video: video)
        var on = off
        on.id = "clip_on"
        on.start = t(5)
        on.video?.effects[0].enabled = true
        var removed = off
        removed.id = "clip_removed"
        removed.start = t(10)
        removed.video?.effects = []
        // A cover put on the privacy track by hand still draws.
        var cover = mediaClip("clip_cover", "med_cam", start: 16, duration: 2)
        cover.name = "Logo over the address"
        let screen = Track(kind: .video, name: "Screen", clips: [mediaClip("clip_s", "med_scr", start: 0, duration: 20)])
        let privacy = Track(kind: .video, name: "Privacy (Screen)", clips: [off, on, removed, cover], rippleMode: .cut)
        let plan = RenderPlanner.plan(project(video: [screen, privacy]), format: nil, assets: nil)
        XCTAssertEqual(plan.videoSegments.map(\.clipID).sorted(), ["clip_cover", "clip_on", "clip_s"], "a copy hides nothing without its blur, so it isn't drawn")
    }

    func testInstructionsCoverTheWholeTimelineIncludingGaps() {
        let v1 = Track(kind: .video, name: "V1", clips: [mediaClip("clip_a", "med_scr", start: 1, duration: 2)])
        let a1 = Track(kind: .audio, name: "Music", clips: [mediaClip("clip_m", "med_music", start: 0, duration: 5, source: 0)])
        let plan = RenderPlanner.plan(project(video: [v1], audio: [a1]), format: nil, assets: nil)
        XCTAssertEqual(plan.instructions.first?.range.start, .zero)
        XCTAssertEqual(plan.instructions.last?.range.end, t(5))
        for (a, b) in zip(plan.instructions, plan.instructions.dropFirst()) {
            XCTAssertEqual(a.range.end, b.range.start)
        }
        XCTAssertEqual(plan.instructions.first?.stack, [])
        XCTAssertEqual(plan.instructions.last?.stack, [])
    }

    func testHiddenTracksDisabledClipsAndFormatHiddenClipsAreSkipped() {
        var hidden = Track(kind: .video, name: "Hidden", clips: [mediaClip("clip_h", "med_scr", start: 0, duration: 5)])
        hidden.hidden = true
        var disabled = mediaClip("clip_d", "med_cam", start: 0, duration: 5)
        disabled.enabled = false
        var portraitOnlyHidden = mediaClip("clip_p", "med_cam", start: 5, duration: 5)
        portraitOnlyHidden.video = VideoProperties(formatOverrides: ["portrait": FormatOverride(hidden: true)])
        let v2 = Track(kind: .video, name: "V2", clips: [disabled, portraitOnlyHidden])
        let p = project(video: [hidden, v2])

        let main = RenderPlanner.plan(p, format: nil, assets: nil)
        XCTAssertEqual(Set(main.instructions.flatMap { $0.stack.flatMap(\.clipIDs) }), ["clip_p"])
        let portrait = RenderPlanner.plan(p, format: "portrait", assets: nil)
        XCTAssertTrue(portrait.instructions.allSatisfy { $0.stack.isEmpty })
        XCTAssertTrue(portrait.videoSegments.isEmpty)
    }

    func testCentredTransitionOverlapsClipsOnDifferentTracks() {
        // A 1 s dissolve on the cut at 5 s: A plays on to 5.5, B starts at 4.5.
        let a = mediaClip("clip_a", "med_cam", start: 0, duration: 5, source: 10)
        let b = mediaClip("clip_b", "med_cam", start: 5, duration: 5, source: 30)
        let dissolve = Transition(id: "tr_x", type: .dissolve, duration: t(1), fromClipID: "clip_a", toClipID: "clip_b")
        let v1 = Track(kind: .video, name: "V1", clips: [a, b], transitions: [dissolve])
        let plan = RenderPlanner.plan(project(video: [v1]), format: nil, assets: nil)

        let segA = plan.videoSegments.first { $0.clipID == "clip_a" }!
        let segB = plan.videoSegments.first { $0.clipID == "clip_b" }!
        XCTAssertEqual(segA.timeline, TimeRange(start: t(0), end: t(5.5)))
        XCTAssertEqual(segA.sourceStart, t(10))
        XCTAssertEqual(segB.timeline, TimeRange(start: t(4.5), end: t(10)))
        XCTAssertEqual(segB.sourceStart, t(29.5))
        XCTAssertNotEqual(segA.track, segB.track)
        XCTAssertEqual(plan.videoTrackCount, 2)

        XCTAssertEqual(plan.instructions.map(\.range), [
            TimeRange(start: t(0), end: t(4.5)),
            TimeRange(start: t(4.5), end: t(5.5)),
            TimeRange(start: t(5.5), end: t(10))
        ])
        guard case .transition(let ref, let from, let to) = plan.instructions[1].stack.first else {
            return XCTFail("expected a transition node")
        }
        XCTAssertEqual(ref.transition.id, "tr_x")
        XCTAssertEqual(ref.window, TimeRange(start: t(4.5), end: t(5.5)))
        XCTAssertEqual(from?.clipIDs, ["clip_a"])
        XCTAssertEqual(to?.clipIDs, ["clip_b"])
        if case .layer(let layer)? = from {
            XCTAssertEqual(layer.pictureTrack, segA.track)
        }
    }

    func testHeadAndTailTransitionsStayInsideTheirClip() {
        let a = mediaClip("clip_a", "med_cam", start: 2, duration: 4)
        let fadeIn = Transition(id: "tr_in", type: .fadeFromBlack, duration: t(1), fromClipID: nil, toClipID: "clip_a")
        let fadeOut = Transition(id: "tr_out", type: .fadeToBlack, duration: t(1.5), fromClipID: "clip_a", toClipID: nil)
        let v1 = Track(kind: .video, name: "V1", clips: [a], transitions: [fadeIn, fadeOut])
        let plan = RenderPlanner.plan(project(video: [v1]), format: nil, assets: nil)
        XCTAssertEqual(plan.videoSegments.first?.timeline, TimeRange(start: t(2), end: t(6)))
        XCTAssertEqual(plan.instructions.map(\.range), [
            TimeRange(start: t(0), end: t(2)),
            TimeRange(start: t(2), end: t(3)),
            TimeRange(start: t(3), end: t(4.5)),
            TimeRange(start: t(4.5), end: t(6))
        ])
        guard case .transition(let head, nil, let to?) = plan.instructions[1].stack.first else {
            return XCTFail("expected a head transition")
        }
        XCTAssertEqual(head.transition.id, "tr_in")
        XCTAssertEqual(to.clipIDs, ["clip_a"])
        guard case .transition(let tail, let from?, nil) = plan.instructions[3].stack.first else {
            return XCTFail("expected a tail transition")
        }
        XCTAssertEqual(tail.transition.id, "tr_out")
        XCTAssertEqual(from.clipIDs, ["clip_a"])
    }

    func testOverlappingTransitionsOnAShortClipNest() {
        // B is 1 s long with 0.8 s transitions at both ends, so for a moment
        // A, B and C all show: (A to B) to C.
        let a = mediaClip("clip_a", "med_cam", start: 0, duration: 2, source: 10)
        let b = mediaClip("clip_b", "med_cam", start: 2, duration: 1, source: 20)
        let c = mediaClip("clip_c", "med_cam", start: 3, duration: 2, source: 30)
        let ab = Transition(id: "tr_ab", type: .dissolve, duration: t(1.6), fromClipID: "clip_a", toClipID: "clip_b")
        let bc = Transition(id: "tr_bc", type: .dissolve, duration: t(1.6), fromClipID: "clip_b", toClipID: "clip_c")
        let v1 = Track(kind: .video, name: "V1", clips: [a, b, c], transitions: [ab, bc])
        let plan = RenderPlanner.plan(project(video: [v1]), format: nil, assets: nil)
        let middle = plan.instructions.first { $0.range.contains(t(2.5)) }!
        guard case .transition(let outer, let from?, let to?) = middle.stack.first else {
            return XCTFail("expected nested transitions")
        }
        XCTAssertEqual(outer.transition.id, "tr_bc")
        XCTAssertEqual(to.clipIDs, ["clip_c"])
        guard case .transition(let inner, _, _) = from else { return XCTFail("expected inner transition") }
        XCTAssertEqual(inner.transition.id, "tr_ab")
        XCTAssertEqual(from.clipIDs, ["clip_a", "clip_b"])
        XCTAssertEqual(plan.videoTrackCount, 3)
    }

    func testSpeedAndFreezeMapping() {
        let fast = mediaClip("clip_f", "med_scr", start: 0, duration: 2, source: 4, speed: 4)
        var frozen = mediaClip("clip_z", "med_cam", start: 2, duration: 3, source: 7)
        frozen.freezeFrame = true
        let into = Transition(id: "tr_z", type: .dissolve, duration: t(1), fromClipID: "clip_f", toClipID: "clip_z")
        let v1 = Track(kind: .video, name: "V1", clips: [fast, frozen], transitions: [into])
        let plan = RenderPlanner.plan(project(video: [v1]), format: nil, assets: nil)
        let f = plan.videoSegments.first { $0.clipID == "clip_f" }!
        XCTAssertEqual(f.speed, 4)
        XCTAssertEqual(f.timeline, TimeRange(start: t(0), end: t(2.5)))
        let z = plan.videoSegments.first { $0.clipID == "clip_z" }!
        XCTAssertTrue(z.freeze)
        // A frozen clip holds its frame through the transition handle.
        XCTAssertEqual(z.sourceStart, t(7))
        XCTAssertEqual(z.timeline, TimeRange(start: t(1.5), end: t(5)))
    }

    /// A clip used from near the start of its file still plays through the
    /// whole transition: the frames before the file starts are its first
    /// frame, held (the assembler holds it), so the plan asks for all of it.
    func testTheFirstFrameHoldsBeforeTheStartOfTheFile() {
        let a = mediaClip("clip_a", "med_cam", start: 0, duration: 5, source: 10)
        let b = mediaClip("clip_b", "med_cam", start: 5, duration: 5, source: 0.2)
        let d = Transition(id: "tr_x", type: .dissolve, duration: t(1), fromClipID: "clip_a", toClipID: "clip_b")
        let plan = RenderPlanner.plan(project(video: [Track(kind: .video, name: "V1", clips: [a, b], transitions: [d])]), format: nil, assets: nil)
        let segB = plan.videoSegments.first { $0.clipID == "clip_b" }!
        XCTAssertEqual(segB.sourceStart, t(-0.3), "0.3 s before the file: its first frame held")
        XCTAssertEqual(segB.timeline.start, t(4.5), "the whole of the transition")
    }

    /// At 29.97 fps a frame time falls between 48 kHz samples, and a clip's
    /// start and duration each snap to a sample when a project loads. A cut
    /// on frame 1173 came back with the clip before it ending one sample
    /// before the frame and the clip after starting one sample after, so
    /// nothing covered frame 1173 and it rendered black (Fireside 3 at
    /// 0:39.139, 4 Nov 2026). Edges that close to a frame are on it.
    func testACutOneSampleEitherSideOfAnNTSCFrameStillCoversTheFrame() throws {
        let rate = FrameRate(30000, 1001)
        let frame = Time.frames(1173, at: rate)
        // As they were on disk.
        let a = mediaClip("clip_a", "med_cam", start: 38.873, duration: 0.266083, source: 20)
        let b = mediaClip("clip_b", "med_cam", start: 39.139104, duration: 1.868896, source: 30)
        XCTAssertLessThan(a.end, frame)
        XCTAssertGreaterThan(b.start, frame)

        // On one track, and with the next shot on a track of its own.
        let tracks = [
            [Track(kind: .video, name: "Camera", clips: [a, b])],
            [Track(kind: .video, name: "V1", clips: [a]), Track(kind: .video, name: "V2", clips: [b])]
        ]
        for video in tracks {
            var p = project(video: video)
            p.settings.frameRate = rate
            let plan = RenderPlanner.plan(p, format: nil, assets: nil)
            let shown = try XCTUnwrap(plan.instructions.first { $0.range.contains(frame) })
            XCTAssertEqual(shown.stack.flatMap(\.clipIDs), ["clip_b"], "frame 1173 is the next shot's first")
            let before = try XCTUnwrap(plan.instructions.first { $0.range.contains(frame - Time(flicks: 1)) })
            XCTAssertEqual(before.stack.flatMap(\.clipIDs), ["clip_a"])
            let segment = try XCTUnwrap(plan.videoSegments.first { $0.clipID == "clip_b" })
            XCTAssertEqual(segment.timeline.start, frame)
            // Started that hair earlier, it's that much earlier in the file.
            XCTAssertEqual(segment.sourceStart, t(30) - (b.start - frame))
            XCTAssertEqual(plan.videoSegments.first { $0.clipID == "clip_a" }?.timeline.end, frame)
        }
    }

    /// An end only moves later: one a hair after a frame still covers that
    /// frame, so the last clip of the timeline keeps its last frame, and
    /// at a cut the next clip, moved back onto the frame, has it.
    func testAnEndJustAfterAFrameKeepsIt() throws {
        let rate = FrameRate(30000, 1001)
        let frame = Time.frames(1173, at: rate)
        let a = mediaClip("clip_a", "med_cam", start: 38.873, duration: 0.266104, source: 20)
        XCTAssertGreaterThan(a.end, frame)
        var p = project(video: [Track(kind: .video, name: "Camera", clips: [a])])
        p.settings.frameRate = rate
        var plan = RenderPlanner.plan(p, format: nil, assets: nil)
        XCTAssertEqual(plan.videoSegments.first?.timeline.end, a.end)
        XCTAssertEqual(try XCTUnwrap(plan.instructions.first { $0.range.contains(frame) }).stack.flatMap(\.clipIDs), ["clip_a"])

        let b = mediaClip("clip_b", "med_cam", start: a.end.seconds, duration: 1, source: 30)
        p.videoTracks[0].clips.append(b)
        plan = RenderPlanner.plan(p, format: nil, assets: nil)
        XCTAssertEqual(try XCTUnwrap(plan.instructions.first { $0.range.contains(frame) }).stack.flatMap(\.clipIDs).last, "clip_b")
    }

    /// Frames end where the exported file's do (`RenderPlanner.framesEnd`):
    /// the render's end rounded to the nearest 600th of a second, less half
    /// a 600th, as a frame whose start rounds to the end isn't in the file.
    /// A last frame starting in what rounds away isn't one; one the end
    /// rounds up past is.
    func testFramesEndWhereTheExportedFileKeepsThem() throws {
        let fps25 = FrameRate.fps25
        let ntsc = FrameRate(30000, 1001)
        for (end, rate, frames) in [
            (1.0407, fps25, 26),   // 0.7 ms past frame 26's start: rounds to 1.040
            (1.041, fps25, 27),    // exactly 1 ms past: rounds to 1.0417, after it
            (1.0415, fps25, 27),
            (1.04, fps25, 26),
            (0.8015, ntsc, 25),    // 0.7 ms past 29.97 fps frame 24 (0.8008 s), rounds to 0.80167
            (0.80082, ntsc, 24),   // 0.02 ms past it, rounds to 0.8, before it
            (1.3007, FrameRate.fps30, 39),
            (1.0017, ntsc, 30)     // frame 30 starts at 1.001 s, which the file rounds to 1.0017 s, the end
        ] {
            let last = FrameRenderer.lastFrameStart(before: t(end), rate: rate)
            XCTAssertEqual(last.frameIndex(at: rate) + 1, Int64(frames), "\(end) s at \(rate.framesPerSecond) fps")
        }
        XCTAssertLessThanOrEqual(RenderPlanner.framesEnd(of: t(1.0415)), t(1.0415), "never past the render's own end")
    }

    /// The render isn't cut for it: a timeline ending 0.7 ms past a frame
    /// keeps its pictures and sound to its end, and a transition's tail
    /// past the last clip, ending 0.7 ms past a frame, keeps it too.
    func testAnEndUnderAMillisecondPastAFrameCutsNothingFromTheRender() throws {
        let rate = FrameRate.fps30
        let a = mediaClip("clip_a", "med_cam", start: 0, duration: 1, source: 0)
        let b = mediaClip("clip_b", "med_cam", start: 1, duration: 0.1, source: 5)
        let dissolve = Transition(id: "tr_x", type: .dissolve, duration: t(0.6014), fromClipID: "clip_a", toClipID: "clip_b")
        let sound = mediaClip("clip_s", "med_music", start: 0, duration: 1.1007, source: 0)
        var p = project(video: [Track(kind: .video, name: "V1", clips: [a, b], transitions: [dissolve])], audio: [Track(kind: .audio, name: "A1", clips: [sound])])
        p.settings.frameRate = rate
        let plan = RenderPlanner.plan(p, format: nil, assets: nil)
        XCTAssertEqual(plan.duration.seconds, 1.3007, accuracy: 0.00001, "the outgoing clip plays on for the dissolve's second half")
        XCTAssertEqual(plan.audioSegments.first?.timeline.end, sound.end)
        XCTAssertEqual(FrameRenderer.lastFrameStart(before: plan.duration, rate: rate), Time.frames(38, at: rate), "frame 39 starts in the sliver")
    }

    /// A transition longer than twice the clip before it (a clip trimmed
    /// after the transition went on) plays its incoming clip from before
    /// the timeline starts. Nothing is placed before 0: the incoming clip
    /// starts there, that far into its head, and the transition plays as
    /// far through as it is by then.
    func testATransitionReachingBackBeforeTheStartPlacesNothingBeforeIt() throws {
        let a = mediaClip("clip_a", "med_cam", start: 0, duration: 0.14, source: 10)
        let b = mediaClip("clip_b", "med_cam", start: 0.14, duration: 0.2, source: 30, speed: 2)
        let dissolve = Transition(id: "tr_x", type: .dissolve, duration: t(0.84), fromClipID: "clip_a", toClipID: "clip_b")
        let plan = RenderPlanner.plan(project(video: [Track(kind: .video, name: "V1", clips: [a, b], transitions: [dissolve])]), format: nil, assets: nil)
        XCTAssertTrue(plan.videoSegments.allSatisfy { $0.timeline.start >= .zero }, "\(plan.videoSegments.map(\.timeline))")
        let incoming = try XCTUnwrap(plan.videoSegments.first { $0.clipID == "clip_b" })
        XCTAssertEqual(incoming.timeline.start, .zero)
        XCTAssertEqual(incoming.sourceStart, t(30) - t(0.14).scaled(by: 2), "0.14 s into its head, at 2x")
        let first = try XCTUnwrap(plan.instructions.first)
        XCTAssertEqual(first.range.start, .zero)
        guard case .transition(let ref, let from, let to)? = first.stack.first else { return XCTFail("the dissolve plays from the start: \(first.stack)") }
        XCTAssertEqual(ref.window.start, t(0.14) - t(0.42), "the window is the transition's own, before 0 and all")
        XCTAssertEqual(from?.clipIDs, ["clip_a"])
        XCTAssertEqual(to?.clipIDs, ["clip_b"])
    }

    /// At a cut a hair after a frame (1.267 s, as Tandem prints frame 38
    /// at 30 fps), the next clip has that frame to itself. The one before
    /// drew under it too, which shows round a PiP or a cutout: one frame
    /// of the footage that was cut out.
    func testACutJustAfterAFrameDrawsOnlyTheNextClipThere() throws {
        let frame = Time.frames(38, at: .fps30)
        let a = mediaClip("clip_a", "med_cam", start: 0, duration: 1.267, source: 10)
        var b = mediaClip("clip_b", "med_cam", start: 1.267, duration: 1, source: 30)
        b.video = VideoProperties(transform: Transform(position: Point(x: 0.75, y: 0.75), scale: 0.5))
        XCTAssertGreaterThan(b.start, frame)
        var p = project(video: [Track(kind: .video, name: "Camera", clips: [a, b])])
        p.settings.frameRate = .fps30
        let plan = RenderPlanner.plan(p, format: nil, assets: nil)
        let shown = try XCTUnwrap(plan.instructions.first { $0.range.contains(frame) })
        XCTAssertEqual(shown.stack.flatMap(\.clipIDs), ["clip_b"], "only the next shot draws on its first frame")
        let before = try XCTUnwrap(plan.instructions.first { $0.range.contains(frame - Time(flicks: 1)) })
        XCTAssertEqual(before.stack.flatMap(\.clipIDs), ["clip_a"])
        XCTAssertEqual(plan.videoSegments.first { $0.clipID == "clip_a" }?.timeline.end, frame)

        // A next clip that draws nothing there (its file is missing) leaves
        // the frame to the one before, as it was.
        var orphan = p
        orphan.videoTracks[0].clips[1] = mediaClip("clip_b", "med_gone", start: 1.267, duration: 1, source: 30)
        let kept = RenderPlanner.plan(orphan, format: nil, assets: nil)
        XCTAssertEqual(try XCTUnwrap(kept.instructions.first { $0.range.contains(frame) }).stack.flatMap(\.clipIDs), ["clip_a"])

        // With a transition between them the two still overlap through it.
        var joined = p
        joined.videoTracks[0].transitions = [Transition(type: .dissolve, duration: t(0.5), fromClipID: "clip_a", toClipID: "clip_b")]
        let dissolved = RenderPlanner.plan(joined, format: nil, assets: nil)
        XCTAssertGreaterThan(try XCTUnwrap(dissolved.videoSegments.first { $0.clipID == "clip_a" }).timeline.end, b.start)
    }

    /// Only edges within a millisecond of a frame move: one 0.4 of a frame
    /// in starts where it says.
    func testEdgesWellOffAFrameStayPut() {
        let rate = FrameRate(30000, 1001)
        let start = Time.frames(100, at: rate) + Time(seconds: 0.4 / 29.97)
        let clip = Clip(id: "clip_a", content: .media(mediaID: "med_cam"), start: start, duration: t(2), sourceStart: t(10))
        var p = project(video: [Track(kind: .video, name: "Camera", clips: [clip])])
        p.settings.frameRate = rate
        let plan = RenderPlanner.plan(p, format: nil, assets: nil)
        XCTAssertEqual(plan.videoSegments.first?.timeline, TimeRange(start: start, duration: t(2)))
        XCTAssertEqual(plan.videoSegments.first?.sourceStart, t(10))
    }

    func testMatteSegmentsMirrorTheirClip() {
        var pip = mediaClip("clip_c", "med_cam", start: 1, duration: 3, source: 12, speed: 2)
        pip.video = VideoProperties(transform: Transform(position: Point(x: 0.87, y: 0.77), scale: 0.5), cutout: Cutout())
        let assets = FakeAssets()
        assets.mattes["med_cam"] = URL(fileURLWithPath: "/tmp/matte.mov")
        let plan = RenderPlanner.plan(project(video: [Track(kind: .video, name: "Camera", clips: [pip])]), format: nil, assets: assets)
        let picture = plan.videoSegments.first { $0.role == .picture }!
        let matte = plan.videoSegments.first { $0.role == .matte }!
        XCTAssertEqual(matte.timeline, picture.timeline)
        XCTAssertEqual(matte.sourceStart, picture.sourceStart)
        XCTAssertEqual(matte.speed, 2)
        XCTAssertNotEqual(matte.track, picture.track)
        guard case .layer(let layer)? = plan.instructions.first(where: { !$0.stack.isEmpty })?.stack.first else {
            return XCTFail("expected a layer")
        }
        XCTAssertEqual(layer.pictureTrack, picture.track)
        XCTAssertEqual(layer.matteTrack, matte.track)

        // Without a matte the clip still renders, uncut, with a warning.
        let bare = RenderPlanner.plan(project(video: [Track(kind: .video, name: "Camera", clips: [pip])]), format: nil, assets: FakeAssets())
        XCTAssertEqual(bare.videoSegments.count, 1)
        XCTAssertFalse(bare.warnings.isEmpty)
    }

    /// A stretch made before the matte job took holds in starts on the
    /// held time (5 s), a millisecond after the frame the hold shows. The
    /// clip is still cut out from it, its hold showing the matte of the
    /// frame under it, rather than the whole clip going uncut.
    func testAStretchMissingAHeldFrameStillMattesItsClip() {
        var clip = mediaClip("clip_h", "med_cam", start: 0, duration: 3, source: 6)
        clip.video = VideoProperties(cutout: Cutout())
        clip.holds = [HeldFrame(source: TimeRange(start: t(5.0333), end: t(7)), frame: t(5))]
        let p = project(video: [Track(kind: .video, name: "Camera", clips: [clip])])
        let old = FakeAssets()
        old.matteSpans["med_cam"] = [(UpscaleSpan(start: 5, end: 10), URL(fileURLWithPath: "/tmp/matte-5-10.mov"))]
        let mattes = RenderPlanner.plan(p, format: nil, assets: old).videoSegments.filter { $0.role == .matte }
        XCTAssertEqual(mattes.map(\.clipID), ["clip_h"])
        XCTAssertEqual(mattes.first?.holds.count, 0)
        // One covering it (as the matte job now makes) mattes the hold too.
        let covering = FakeAssets()
        covering.matteSpans["med_cam"] = [(UpscaleSpan(start: 3, end: 10), URL(fileURLWithPath: "/tmp/matte-3-10.mov"))]
        XCTAssertEqual(RenderPlanner.plan(p, format: nil, assets: covering).videoSegments.first { $0.role == .matte }?.holds.count, 1)
    }

    /// While a long take is matted, a clip whose stretch is done is cut out
    /// from that stretch's matte; one outside it shows the full frame and
    /// says so.
    func testAClipIsCutOutFromItsStretchsMatteBeforeTheWholeFileIsDone() {
        var inside = mediaClip("clip_in", "med_cam", start: 0, duration: 3, source: 12)
        inside.video = VideoProperties(cutout: Cutout())
        var outside = mediaClip("clip_out", "med_cam", start: 3, duration: 3, source: 40)
        outside.video = VideoProperties(cutout: Cutout())
        let assets = FakeAssets()
        let span = URL(fileURLWithPath: "/tmp/matte-11-16.mov")
        assets.matteSpans["med_cam"] = [(UpscaleSpan(start: 11, end: 16), span)]
        let p = project(video: [Track(kind: .video, name: "Camera", clips: [inside, outside])])
        let plan = RenderPlanner.plan(p, format: nil, assets: assets)
        XCTAssertEqual(plan.videoSegments.filter { $0.role == .matte }.map(\.clipID), ["clip_in"])
        XCTAssertEqual(plan.warnings.filter { $0.contains("No cutout matte") }.count, 1, "\(plan.warnings)")
    }

    /// An export while a matte is being remade uses the one before it, and
    /// says so (review: the fallback had hidden the missing-matte warning).
    func testAStandInMatteIsUsedAndSaysSo() {
        var pip = mediaClip("clip_c", "med_cam", start: 1, duration: 3, source: 12)
        pip.video = VideoProperties(transform: Transform(position: Point(x: 0.87, y: 0.77), scale: 0.5), cutout: Cutout())
        let assets = FakeAssets()
        assets.mattes["med_cam"] = URL(fileURLWithPath: "/tmp/matte.mov")
        let current = RenderPlanner.plan(project(video: [Track(kind: .video, name: "Camera", clips: [pip])]), format: nil, assets: assets)
        XCTAssertTrue(current.warnings.isEmpty, "\(current.warnings)")
        assets.standInMattes = ["med_cam"]
        let plan = RenderPlanner.plan(project(video: [Track(kind: .video, name: "Camera", clips: [pip])]), format: nil, assets: assets)
        XCTAssertNotNil(plan.videoSegments.first { $0.role == .matte }, "the stand-in is still used")
        XCTAssertTrue(plan.warnings.contains { $0.contains("previous cutout matte") }, "\(plan.warnings)")
    }

    func testAPictureThatLagsItsSoundIsShownLaterInTheFile() {
        camera.pictureDelay = t(0.08)
        var pip = mediaClip("clip_c", "med_cam", start: 1, duration: 3, source: 12)
        pip.video = VideoProperties(cutout: Cutout())
        let voice = mediaClip("clip_v", "med_cam", start: 1, duration: 3, source: 12)
        let assets = FakeAssets()
        assets.mattes["med_cam"] = URL(fileURLWithPath: "/tmp/matte.mov")
        let plan = RenderPlanner.plan(project(
            video: [Track(kind: .video, name: "Camera", clips: [pip])],
            audio: [Track(kind: .audio, name: "Voice", clips: [voice])]
        ), format: nil, assets: assets)
        XCTAssertEqual(plan.videoSegments.first { $0.role == .picture }?.sourceStart, t(12.08), "the picture from 80 ms later")
        XCTAssertEqual(plan.videoSegments.first { $0.role == .matte }?.sourceStart, t(12.08), "its matte with it")
        XCTAssertEqual(plan.audioSegments.first { $0.role == .sound }?.sourceStart, t(12), "the sound where it was")
        XCTAssertEqual(plan.videoSegments.first?.timeline, TimeRange(start: t(1), end: t(4)), "and the clip where it was")
    }

    /// A composition track keeps its decoder from one file to the next
    /// while the codec and size stay the same, and a plain HEVC decoder
    /// drops the alpha of HEVC with alpha. Every proxy is 1080p HEVC, so an
    /// overlay's proxy after a camera's played black (issue #10). Pictures
    /// with alpha share tracks only with each other.
    func testPicturesWithAlphaGetCompositionTracksOfTheirOwn() {
        let overlay = MediaItem(id: "med_over", path: "overlay.mov", kind: .video, role: .graphic, duration: t(60), width: 3840, height: 2160, hasVideo: true, hasAlpha: true)
        let sticker = MediaItem(id: "med_stk", path: "sticker.mov", kind: .video, role: .sticker, duration: t(60), width: 512, height: 512, hasVideo: true, hasAlpha: true)
        var cam = mediaClip("clip_c", "med_cam", start: 0, duration: 4)
        cam.video = VideoProperties(cutout: Cutout())
        let assets = FakeAssets()
        assets.mattes["med_cam"] = URL(fileURLWithPath: "/tmp/matte.mov")
        let camera = Track(kind: .video, name: "Camera", clips: [cam, mediaClip("clip_s", "med_scr", start: 6, duration: 4)])
        let graphics = Track(kind: .video, name: "Graphics", clips: [
            mediaClip("clip_o", "med_over", start: 4, duration: 2, source: 0),
            mediaClip("clip_k", "med_stk", start: 7, duration: 1, source: 0)
        ])
        var edit = project(video: [camera, graphics])
        edit.media += [overlay, sticker]
        let plan = RenderPlanner.plan(edit, format: nil, assets: assets)

        let alpha = Set(["med_over", "med_stk"])
        let withAlpha = Set(plan.videoSegments.filter { $0.role == .picture && alpha.contains($0.mediaID) }.map(\.track))
        let without = Set(plan.videoSegments.filter { $0.role == .matte || !alpha.contains($0.mediaID) }.map(\.track))
        XCTAssertEqual(plan.videoSegments.count, 5, "four pictures and the camera's matte")
        XCTAssertTrue(withAlpha.isDisjoint(with: without), "pictures with alpha \(withAlpha), the rest \(without)")
        XCTAssertEqual(withAlpha.count, 1, "the overlay and the sticker take turns on one track")
        XCTAssertEqual(plan.videoTrackCount, 3)
    }

    func testImagesAndGraphicsGetNoCompositionTracks() {
        let still = Clip(id: "clip_i", content: .media(mediaID: "med_img"), start: .zero, duration: t(2))
        let graphic = Clip(id: "clip_g", content: .graphic(GraphicContent(template: "remotion:Bar")), start: t(2), duration: t(2))
        let plan = RenderPlanner.plan(project(video: [Track(kind: .video, name: "V1", clips: [still, graphic])]), format: nil, assets: nil)
        XCTAssertTrue(plan.videoSegments.isEmpty)
        XCTAssertEqual(plan.instructions.first?.stack.flatMap(\.clipIDs), ["clip_i"])
        XCTAssertTrue(plan.warnings.contains { $0.contains("Graphic") })
    }

    // MARK: Audio

    func testMuteSoloAndMutedClips() {
        let voice = Track(kind: .audio, name: "Voice", clips: [mediaClip("clip_v", "med_cam", start: 0, duration: 5)])
        var musicTrack = Track(kind: .audio, name: "Music", clips: [mediaClip("clip_m", "med_music", start: 0, duration: 5)])
        var sfx = Track(kind: .audio, name: "SFX", clips: [mediaClip("clip_x", "med_music", start: 1, duration: 1)])

        var plan = RenderPlanner.plan(project(video: [], audio: [voice, musicTrack, sfx]), format: nil, assets: nil)
        XCTAssertEqual(Set(plan.audioSegments.map(\.clipID)), ["clip_v", "clip_m", "clip_x"])

        musicTrack.muted = true
        plan = RenderPlanner.plan(project(video: [], audio: [voice, musicTrack, sfx]), format: nil, assets: nil)
        XCTAssertEqual(Set(plan.audioSegments.map(\.clipID)), ["clip_v", "clip_x"])

        sfx.solo = true
        plan = RenderPlanner.plan(project(video: [], audio: [voice, musicTrack, sfx]), format: nil, assets: nil)
        XCTAssertEqual(plan.audioSegments.map(\.clipID), ["clip_x"])

        sfx.solo = false
        var quiet = mediaClip("clip_v", "med_cam", start: 0, duration: 5)
        quiet.audio = AudioProperties(muted: true)
        plan = RenderPlanner.plan(project(video: [], audio: [Track(kind: .audio, name: "Voice", clips: [quiet]), sfx]), format: nil, assets: nil)
        XCTAssertEqual(plan.audioSegments.map(\.clipID), ["clip_x"])
    }

    func testAudioCrossfadeOverlapsOnSeparateTracks() {
        let a = mediaClip("clip_a", "med_music", start: 0, duration: 5, source: 10)
        let b = mediaClip("clip_b", "med_music", start: 5, duration: 5, source: 40)
        // Any transition type on audio plays as a crossfade.
        let x = Transition(id: "tr_x", type: .push, duration: t(2), fromClipID: "clip_a", toClipID: "clip_b")
        let track = Track(kind: .audio, name: "Music", clips: [a, b], transitions: [x])
        let plan = RenderPlanner.plan(project(video: [], audio: [track]), format: nil, assets: nil)
        let segA = plan.audioSegments.first { $0.clipID == "clip_a" }!
        let segB = plan.audioSegments.first { $0.clipID == "clip_b" }!
        XCTAssertEqual(segA.timeline, TimeRange(start: t(0), end: t(6)))
        XCTAssertEqual(segB.timeline, TimeRange(start: t(4), end: t(10)))
        XCTAssertNotEqual(segA.track, segB.track)
        // Equal power: halfway through, both are at 0.707, so the power sums to 1.
        let gA = gainAt(segA.envelope, t(5))
        let gB = gainAt(segB.envelope, t(5))
        XCTAssertEqual(gA, sqrt(0.5), accuracy: 0.01)
        XCTAssertEqual(gA * gA + gB * gB, 1, accuracy: 0.02)
        XCTAssertEqual(gainAt(segA.envelope, t(6)), 0, accuracy: 1e-9)
        XCTAssertEqual(gainAt(segB.envelope, t(4)), 0, accuracy: 1e-9)
    }

    func testMicroFadesOnHardCutsButNotSeamlessJoins() {
        // clip_a and clip_b continue the same media, so their join is seamless.
        // clip_c jumps, so both sides of that cut get 3 ms fades.
        let a = mediaClip("clip_a", "med_cam", start: 0, duration: 2, source: 10)
        let b = mediaClip("clip_b", "med_cam", start: 2, duration: 2, source: 12)
        let c = mediaClip("clip_c", "med_cam", start: 4, duration: 2, source: 30)
        let plan = RenderPlanner.plan(project(video: [], audio: [Track(kind: .audio, name: "Voice", clips: [a, b, c])]), format: nil, assets: nil)
        let env = Dictionary(uniqueKeysWithValues: plan.audioSegments.map { ($0.clipID, $0.envelope) })

        // Start of the timeline and the jump cut fade in over 3 ms.
        XCTAssertEqual(env["clip_a"]!.first?.gain, 0)
        XCTAssertEqual(gainAt(env["clip_a"]!, t(0.003)), 1, accuracy: 1e-9)
        XCTAssertEqual(env["clip_c"]!.first?.gain, 0)
        XCTAssertEqual(env["clip_b"]!.last?.gain, 0)
        XCTAssertEqual(gainAt(env["clip_b"]!, t(4) - RenderPlanner.microFade), 1, accuracy: 1e-9)
        // The seamless join stays at full level.
        XCTAssertEqual(env["clip_a"]!.last?.gain, 1)
        XCTAssertEqual(env["clip_b"]!.first?.gain, 1)
    }

    /// Sound only shares a composition track with sound in the same audio
    /// format: a tapped track that changes format part way stalls
    /// AVFoundation's reader. The assembler fills the formats in.
    func testSoundInDifferentFormatsKeepsToTracksOfItsOwn() {
        func segment(_ id: String, _ start: Double, _ end: Double, _ format: String) -> PlannedSegment {
            var s = PlannedSegment(clipID: id, mediaID: "m", role: .sound, timeline: TimeRange(start: t(start), end: t(end)), sourceStart: .zero, speed: 1, freeze: false)
            s.format = format
            return s
        }
        var segments = [
            segment("aac_1", 0, 2, "aac 2 ch"), segment("pcm_1", 2, 3, "lpcm 1 ch"), segment("aac_2", 3, 5, "aac 2 ch"),
            segment("aac_3", 5, 6, "aac 2 ch"), segment("pcm_2", 6, 7, "lpcm 1 ch")
        ]
        let count = RenderPlanner.assignTracks(&segments)
        let track = Dictionary(uniqueKeysWithValues: segments.map { ($0.clipID, $0.track) })
        XCTAssertEqual(count, 2)
        XCTAssertEqual(track["aac_1"], track["aac_2"])
        XCTAssertEqual(track["aac_2"], track["aac_3"])
        XCTAssertEqual(track["pcm_1"], track["pcm_2"])
        XCTAssertNotEqual(track["aac_1"], track["pcm_1"])
    }

    func testAClipAfterAMutedOneStillFadesIn() {
        var a = mediaClip("clip_a", "med_cam", start: 0, duration: 2, source: 10)
        a.audio = AudioProperties(muted: true)
        let b = mediaClip("clip_b", "med_cam", start: 2, duration: 2, source: 12)
        let plan = RenderPlanner.plan(project(video: [], audio: [Track(kind: .audio, name: "Voice", clips: [a, b])]), format: nil, assets: nil)
        XCTAssertEqual(plan.audioSegments.map(\.clipID), ["clip_b"])
        XCTAssertEqual(plan.audioSegments[0].envelope.first?.gain, 0)
    }

    func testGainFadesAndKeyframes() {
        var bed = mediaClip("clip_m", "med_music", start: 0, duration: 10, source: 0)
        bed.audio = AudioProperties(gainDB: -31, fadeIn: t(1), fadeOut: t(2))
        let plan = RenderPlanner.plan(project(video: [], audio: [Track(kind: .audio, name: "Music", clips: [bed])]), format: nil, assets: nil)
        let env = plan.audioSegments[0].envelope
        let level = pow(10, -31.0 / 20)
        XCTAssertEqual(gainAt(env, t(5)), level, accuracy: 1e-9)
        XCTAssertEqual(gainAt(env, t(0)), 0, accuracy: 1e-9)
        XCTAssertEqual(gainAt(env, t(10)), 0, accuracy: 1e-9)
        XCTAssertEqual(gainAt(env, t(0.5)), level * sqrt(0.5), accuracy: level * 0.01)

        var ducked = mediaClip("clip_k", "med_music", start: 0, duration: 4, source: 0)
        ducked.keyframes["audio.gainDB"] = [
            Keyframe(time: t(1), value: .number(0), interpolation: .linear),
            Keyframe(time: t(3), value: .number(-20))
        ]
        let keyed = RenderPlanner.plan(project(video: [], audio: [Track(kind: .audio, name: "Music", clips: [ducked])]), format: nil, assets: nil)
        let kenv = keyed.audioSegments[0].envelope
        XCTAssertEqual(gainAt(kenv, t(0.5)), 1, accuracy: 1e-9)
        // Halfway through a linear dB ramp from 0 to -20 is -10 dB.
        XCTAssertEqual(gainAt(kenv, t(2)), pow(10, -10.0 / 20), accuracy: 0.01)
        XCTAssertEqual(gainAt(kenv, t(3.5)), 0.1, accuracy: 1e-6)
        XCTAssertGreaterThan(kenv.count, 20)
    }

    func testNormalisationUsesMeasuredLoudness() {
        var voiceClip = mediaClip("clip_v", "med_cam", start: 0, duration: 4)
        voiceClip.audio = AudioProperties(gainDB: 2, normalizeTo: -16)
        let assets = FakeAssets()
        assets.loudnesses["med_cam"] = Loudness(integratedLUFS: -26, truePeakDBTP: -8, loudnessRange: 5)
        let plan = RenderPlanner.plan(project(video: [], audio: [Track(kind: .audio, name: "Voice", clips: [voiceClip])]), format: nil, assets: assets)
        // +10 dB to reach -16 LUFS, then the clip's own +2 dB.
        XCTAssertEqual(gainAt(plan.audioSegments[0].envelope, t(2)), pow(10, 12.0 / 20), accuracy: 1e-6)

        // Not measured yet: plays at the clip gain and says why.
        let unmeasured = RenderPlanner.plan(project(video: [], audio: [Track(kind: .audio, name: "Voice", clips: [voiceClip])]), format: nil, assets: FakeAssets())
        XCTAssertEqual(gainAt(unmeasured.audioSegments[0].envelope, t(2)), pow(10, 2.0 / 20), accuracy: 1e-6)
        XCTAssertTrue(unmeasured.warnings.contains { $0.contains("loudness") })
    }

    func testNormalisingASilentOrVeryQuietFile() {
        var voiceClip = mediaClip("clip_v", "med_cam", start: 0, duration: 4)
        voiceClip.audio = AudioProperties(gainDB: 2, normalizeTo: -20)
        let voice = [Track(kind: .audio, name: "Voice", clips: [voiceClip])]
        // A screen recording with no sound measures -inf: nothing to level,
        // and nothing to warn about.
        let silent = FakeAssets()
        silent.loudnesses["med_cam"] = Loudness(integratedLUFS: -.infinity, truePeakDBTP: -.infinity, loudnessRange: 0)
        let quiet = RenderPlanner.plan(project(video: [], audio: voice), format: nil, assets: silent)
        XCTAssertEqual(gainAt(quiet.audioSegments[0].envelope, t(2)), pow(10, 2.0 / 20), accuracy: 1e-6)
        XCTAssertEqual(quiet.warnings, [])
        // Very quiet sound gets at most +30 dB, then the clip gain.
        let faint = FakeAssets()
        faint.loudnesses["med_cam"] = Loudness(integratedLUFS: -70, truePeakDBTP: -50, loudnessRange: 0)
        let capped = RenderPlanner.plan(project(video: [], audio: voice), format: nil, assets: faint)
        XCTAssertEqual(gainAt(capped.audioSegments[0].envelope, t(2)), pow(10, 32.0 / 20), accuracy: 1e-6)
    }

    func testVoiceIsolationMixesTheCachedVoice() {
        var voiceClip = mediaClip("clip_v", "med_cam", start: 0, duration: 4)
        voiceClip.audio = AudioProperties(voiceIsolation: 0.75)
        let assets = FakeAssets()
        assets.voices["med_cam"] = URL(fileURLWithPath: "/tmp/voice.wav")
        let plan = RenderPlanner.plan(project(video: [], audio: [Track(kind: .audio, name: "Voice", clips: [voiceClip])]), format: nil, assets: assets)
        let original = plan.audioSegments.first { $0.role == .sound }!
        let isolated = plan.audioSegments.first { $0.role == .isolatedVoice }!
        XCTAssertEqual(gainAt(original.envelope, t(2)), 0.25, accuracy: 1e-9)
        XCTAssertEqual(gainAt(isolated.envelope, t(2)), 0.75, accuracy: 1e-9)
        XCTAssertEqual(isolated.timeline, original.timeline)
        XCTAssertNotEqual(isolated.track, original.track)

        voiceClip.audio = AudioProperties(voiceIsolation: 1)
        let full = RenderPlanner.plan(project(video: [], audio: [Track(kind: .audio, name: "Voice", clips: [voiceClip])]), format: nil, assets: assets)
        XCTAssertEqual(full.audioSegments.map(\.role), [.isolatedVoice])
    }
}

extension RenderPlanTests {
    /// SAM Audio stems replace the clip's sound: the separated target and
    /// everything else, each at the clip's own level, levelling on top.
    func testSeparationMixesTheStemsAtTheClipsLevels() {
        var voiceClip = mediaClip("clip_v", "med_cam", start: 0, duration: 4)
        voiceClip.audio = AudioProperties(normalizeTo: -20, voiceIsolation: 0.7, separation: AudioSeparation(prompt: "speech", target: 1, residual: 0.3))
        let assets = FakeAssets()
        assets.loudnesses["med_cam"] = Loudness(integratedLUFS: -26, truePeakDBTP: -8, loudnessRange: 5)
        assets.voices["med_cam"] = URL(fileURLWithPath: "/tmp/voice.wav")
        assets.separations["med_cam|speech"] = SeparationStems(target: URL(fileURLWithPath: "/tmp/t.wav"), residual: URL(fileURLWithPath: "/tmp/r.wav"))
        let voice = [Track(kind: .audio, name: "Voice", clips: [voiceClip])]
        let plan = RenderPlanner.plan(project(video: [], audio: voice), format: nil, assets: assets)
        // Separation wins over Apple's isolation: only the two stems play.
        XCTAssertEqual(plan.audioSegments.map(\.role), [.separationTarget("speech"), .separationResidual("speech")])
        let level = pow(10, 6.0 / 20)
        XCTAssertEqual(gainAt(plan.audioSegments[0].envelope, t(2)), level, accuracy: 1e-9)
        XCTAssertEqual(gainAt(plan.audioSegments[1].envelope, t(2)), 0.3 * level, accuracy: 1e-9)
        XCTAssertNotEqual(plan.audioSegments[0].track, plan.audioSegments[1].track)
        XCTAssertTrue(plan.warnings.allSatisfy { !$0.contains("separ") })

        // A residual of 0 plays the target alone.
        voiceClip.audio = AudioProperties(separation: AudioSeparation(prompt: "speech", target: 1, residual: 0))
        let alone = RenderPlanner.plan(project(video: [], audio: [Track(kind: .audio, name: "Voice", clips: [voiceClip])]), format: nil, assets: assets)
        XCTAssertEqual(alone.audioSegments.map(\.role), [.separationTarget("speech")])

        // No stems for that prompt yet: the clip plays as it would without
        // separation (here the isolated voice) and says how to make them.
        voiceClip.audio = AudioProperties(voiceIsolation: 1, separation: AudioSeparation(prompt: "crowd chatter", target: 0, residual: 1))
        let missing = RenderPlanner.plan(project(video: [], audio: [Track(kind: .audio, name: "Voice", clips: [voiceClip])]), format: nil, assets: assets)
        XCTAssertEqual(missing.audioSegments.map(\.role), [.isolatedVoice])
        XCTAssertTrue(missing.warnings.contains { $0.contains("tandem separate") && $0.contains("crowd chatter") }, "\(missing.warnings)")
    }
}

/// Linear interpolation of an envelope, the way the gain tap applies it.
func gainAt(_ envelope: [GainPoint], _ time: Time) -> Double {
    guard let first = envelope.first else { return 0 }
    if time <= first.time { return first.gain }
    for (a, b) in zip(envelope, envelope.dropFirst()) where time >= a.time && time <= b.time {
        let span = Double((b.time - a.time).flicks)
        let p = span > 0 ? Double((time - a.time).flicks) / span : 1
        return a.gain + (b.gain - a.gain) * p
    }
    return envelope.last!.gain
}
