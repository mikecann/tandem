import XCTest
@testable import TandemCore

final class TimeTests: XCTestCase {
    func testSecondsRoundTripThroughJSON() throws {
        for seconds in [0, 1.5, 12.345678, 3600.5, 0.000_021] {
            let time = Time(seconds: seconds)
            let data = try JSONEncoder().encode(time)
            XCTAssertEqual(try JSONDecoder().decode(Time.self, from: data), time)
        }
    }

    /// NTSC frames fall between samples. Saved to ten decimals, they read
    /// back exactly; an older file's reader puts them on the nearest sample.
    func testNTSCFramesRoundTripExactly() throws {
        let exact = JSONDecoder()
        let samples = JSONDecoder()
        samples.userInfo[Time.samplesKey] = true
        for rate in [FrameRate(30000, 1001), FrameRate(60000, 1001)] {
            for frames in Int64(0)...600 {
                let frame = Time.frames(frames, at: rate)
                for time in [frame, frame + Time(flicks: Time.flicksPerSample48k), Time.frames(frames * 9_000, at: rate), frame + Time(seconds: 1), frame + Time(flicks: 1)] {
                    let data = try JSONEncoder().encode(time)
                    XCTAssertEqual(try exact.decode(Time.self, from: data), time, "\(frames) frames at \(rate.numerator)/\(rate.denominator)")
                    XCTAssertEqual(try samples.decode(Time.self, from: data), Time(seconds: time.seconds), "read on the nearest sample")
                }
            }
        }
        // Reviewers' cases: an exact time on a whole microsecond, one a few
        // hundred flicks from a sample, a single flick.
        for flicks: Int64 in [776_230_560, 705_600_423, 705_600_635, 1, 212, 70_630_560, 14_817, 14_818, 29_635, 73_383, 705_614_818, -70_630_560, 387_907_833_604_939, -387_907_833_604_939, 635_675_110_630_560] {
            let time = Time(flicks: flicks)
            XCTAssertEqual(try exact.decode(Time.self, from: JSONEncoder().encode(time)), time)
        }
        XCTAssertEqual(String(decoding: try JSONEncoder().encode(Time(seconds: 12.345)), as: UTF8.self), "12.345")
        XCTAssertEqual(String(decoding: try JSONEncoder().encode(Time.frames(1, at: FrameRate(30000, 1001))), as: UTF8.self), "0.0333666667")
        // Six decimals or fewer, as older files and agents write times, is
        // the nearest sample, as it always was.
        for text in ["0.000021", "12.345", "83.5", "0.033375", "12.345678", "0.033367", "0.1001"] {
            XCTAssertEqual(try exact.decode(Time.self, from: Data(text.utf8)), Time(seconds: Double(text)!), text)
        }
        // A frame eleven days into a timeline still comes back to the flick.
        let late = Time.frames(29_970_000, at: FrameRate(30000, 1001)) + Time(flicks: 1)
        XCTAssertEqual(try exact.decode(Time.self, from: JSONEncoder().encode(late)), late)
    }

    /// Older files, and files whose schema says so, read on the nearest
    /// sample, as they always have; newer ones exactly.
    func testOnlyNewFilesReadExactTimes() throws {
        var fixture = Fixture()
        fixture.project.settings.frameRate = FrameRate(30000, 1001)
        let c = ProjectCoordinator(project: fixture.project)
        try c.run("Place", .placeMedia(mediaIDs: ["med_camera"], at: Time.frames(1, at: FrameRate(30000, 1001)), duration: t(4)))
        let data = try ProjectFile.encoder().encode(ProjectFile.Envelope(revision: 1, project: c.project))
        XCTAssertEqual(try ProjectFile.decoder(for: data).decode(ProjectFile.Envelope.self, from: data).project, c.project)
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var project = try XCTUnwrap(old["project"] as? [String: Any])
        project["schemaVersion"] = 3
        old["project"] = project
        let oldData = try JSONSerialization.data(withJSONObject: old)
        let read = try ProjectFile.decoder(for: oldData).decode(ProjectFile.Envelope.self, from: oldData).project
        XCTAssertEqual(read.allTracks.flatMap(\.clips).first?.start, Time(seconds: Time.frames(1, at: FrameRate(30000, 1001)).seconds))
    }

    func testFramesAreExact() {
        XCTAssertEqual(Time.frames(30, at: .fps30), Time(seconds: 1))
        XCTAssertEqual(Time.frames(25, at: .fps25), Time(seconds: 1))
        XCTAssertEqual(Time(seconds: 1.51).frameIndex(at: .fps30), 45)
        XCTAssertEqual(Time(seconds: 1.51).roundedToFrame(.fps30), Time.frames(45, at: .fps30))
    }

    func testDescription() {
        XCTAssertEqual(Time(seconds: 83.25).description, "01:23.250")
        XCTAssertEqual(Time(seconds: 3723).description, "1:02:03.000")
    }

    func testRangeUnionMergesTouchingRanges() {
        let merged = TimeRange.union([
            TimeRange(start: t(5), end: t(8)),
            TimeRange(start: t(0), end: t(2)),
            TimeRange(start: t(2), end: t(3)),
            TimeRange(start: t(7), end: t(9))
        ])
        XCTAssertEqual(merged, [TimeRange(start: t(0), end: t(3)), TimeRange(start: t(5), end: t(9))])
    }
}

final class JSONTests: XCTestCase {
    func testMergePatch() throws {
        let target = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"a": 1, "b": {"c": 2, "d": 3}}"#.utf8))
        let patch = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"b": {"c": null, "e": 4}, "f": "x"}"#.utf8))
        let expected = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"a": 1, "b": {"d": 3, "e": 4}, "f": "x"}"#.utf8))
        XCTAssertEqual(patch.mergePatch(into: target), expected)
    }

    func testMergePatchBetweenTwoValues() throws {
        func json(_ text: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) }
        let old = try json(#"{"id": "med_a", "path": "/x/a.wav", "role": "sfx", "rate": {"n": 30, "d": 1}, "takeID": "t1"}"#)
        let new = try json(#"{"id": "med_a", "path": "a.wav", "role": "sfx", "rate": {"n": 25, "d": 1}, "fingerprint": "f"}"#)
        let patch = try XCTUnwrap(JSONValue.mergePatch(from: old, to: new))
        XCTAssertEqual(patch, try json(#"{"path": "a.wav", "rate": {"n": 25}, "fingerprint": "f", "takeID": null}"#))
        XCTAssertEqual(patch.mergePatch(into: old), new)
        XCTAssertNil(JSONValue.mergePatch(from: old, to: old))
        // Laid over a value changed since, it keeps that change.
        let since = try json(#"{"id": "med_a", "path": "/x/a.wav", "role": "music", "rate": {"n": 30, "d": 1}, "takeID": "t1"}"#)
        XCTAssertEqual(patch.mergePatch(into: since), try json(#"{"id": "med_a", "path": "a.wav", "role": "music", "rate": {"n": 25, "d": 1}, "fingerprint": "f"}"#))
    }

    func testALivePhotosMotionClipIsOptionalAndSurvivesARoundTrip() throws {
        // Files from before Live Photos were paired have no such key, and a
        // still without a motion clip doesn't write one.
        let old = try JSONDecoder().decode(MediaItem.self, from: Data(#"{"id": "med_a", "path": "photos/IMG_0130.HEIC", "kind": "image", "role": "image"}"#.utf8))
        XCTAssertNil(old.livePhotoVideo)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(old), as: UTF8.self).contains("livePhotoVideo"))

        var still = old
        still.livePhotoVideo = "photos/IMG_0130.mov"
        let decoded = try JSONDecoder().decode(MediaItem.self, from: JSONEncoder().encode(still))
        XCTAssertEqual(decoded, still)
        XCTAssertEqual(decoded.livePhotoVideo, "photos/IMG_0130.mov")

        // A scan that finds the clip gone takes it off with a merge patch.
        let patch = try XCTUnwrap(JSONValue.mergePatch(from: try JSONValue.from(still), to: try JSONValue.from(old)))
        XCTAssertEqual(patch, .object(["livePhotoVideo": .null]))
        XCTAssertEqual(try JSONValue.applyMergePatch(patch, to: still), old)
    }

    func testMinimalClipJSONDecodesWithDefaults() throws {
        let json = #"{"content": {"media": {"mediaID": "med_x"}}, "start": 3, "duration": 2}"#
        let clip = try JSONDecoder().decode(Clip.self, from: Data(json.utf8))
        XCTAssertTrue(clip.id.hasPrefix("clip_"))
        XCTAssertEqual(clip.mediaID, "med_x")
        XCTAssertEqual(clip.start, t(3))
        XCTAssertEqual(clip.speed, 1)
        XCTAssertTrue(clip.enabled)
    }

    func testClipContentRoundTrips() throws {
        let contents: [ClipContent] = [
            .media(mediaID: "med_a"),
            .text(TextContent(text: "TIP 1", preset: "sectionHeader")),
            .graphic(GraphicContent(template: "remotion:BarChart", props: ["value": .number(14)])),
            .solid(color: .black),
            .adjustment
        ]
        for content in contents {
            let data = try JSONEncoder().encode(content)
            XCTAssertEqual(try JSONDecoder().decode(ClipContent.self, from: data), content)
        }
        let text = String(data: try JSONEncoder().encode(ClipContent.text(TextContent(text: "Hi"))), encoding: .utf8)!
        XCTAssertTrue(text.hasPrefix(#"{"text":{"#), text)
    }

    func testCommandsDecodeFromShortJSON() throws {
        let json = #"""
        {"label": "Agent cut", "author": "claude", "commands": [
          {"blade": {"at": 12.5}},
          {"removeClips": {"clipIDs": ["clip_a"], "ripple": true}},
          {"updateClip": {"clipID": "clip_b", "patch": {"video": {"opacity": 0.5}}}}
        ]}
        """#
        let batch = try JSONDecoder().decode(EditBatch.self, from: Data(json.utf8))
        XCTAssertEqual(batch.author, "claude")
        XCTAssertEqual(batch.commands[0], .blade(at: t(12.5)))
        XCTAssertEqual(batch.commands[1], .removeClips(clipIDs: ["clip_a"], ripple: true))
    }

    func testProjectRoundTripsThroughFile() throws {
        let (fixture, _) = try Fixture.edited()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("video.tandem")
        try ProjectFile.save(fixture.project, revision: 7, to: url)
        try ProjectFile.save(fixture.project, revision: 8, to: url)
        let loaded = try ProjectFile.load(from: url)
        XCTAssertEqual(loaded.project, fixture.project)
        XCTAssertEqual(loaded.revision, 8)
        let backups = try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent(".tandem/backups").path)
        XCTAssertEqual(backups.count, 1)
    }
}

final class KeyframeTests: XCTestCase {
    func testLinearAndHold() {
        let frames = [
            Keyframe(time: t(0), value: .number(1), interpolation: .linear),
            Keyframe(time: t(2), value: .number(2), interpolation: .hold),
            Keyframe(time: t(4), value: .number(5))
        ]
        XCTAssertEqual(frames.value(at: t(-1)), .number(1))
        XCTAssertEqual(frames.value(at: t(1)), .number(1.5))
        XCTAssertEqual(frames.value(at: t(3)), .number(2))
        XCTAssertEqual(frames.value(at: t(9)), .number(5))
    }

    func testResolvedVideoAppliesKeyframes() {
        var clip = Clip(content: .solid(color: .black), start: t(10), duration: t(4))
        clip.keyframes["video.transform.scale"] = [
            Keyframe(time: t(0), value: .number(1), interpolation: .linear),
            Keyframe(time: t(2), value: .number(1.5))
        ]
        XCTAssertEqual(clip.resolvedVideo(at: t(1)).transform.scale, 1.25, accuracy: 1e-9)
        XCTAssertEqual(clip.resolvedVideo(at: t(3)).transform.scale, 1.5, accuracy: 1e-9)
    }

    func testSplitKeepsTheCurve() {
        var clip = Clip(id: "clip_a", content: .solid(color: .black), start: t(0), duration: t(10))
        clip.keyframes["video.opacity"] = [
            Keyframe(time: t(0), value: .number(0), interpolation: .linear),
            Keyframe(time: t(8), value: .number(1), interpolation: .linear)
        ]
        let (left, right) = clip.split(at: t(4), rightID: "clip_b")!
        XCTAssertEqual(left.resolvedVideo(at: t(2)).opacity, 0.25, accuracy: 1e-6)
        XCTAssertEqual(right.resolvedVideo(at: t(0)).opacity, 0.5, accuracy: 1e-6)
        XCTAssertEqual(right.resolvedVideo(at: t(2)).opacity, 0.75, accuracy: 1e-6)
    }
}
