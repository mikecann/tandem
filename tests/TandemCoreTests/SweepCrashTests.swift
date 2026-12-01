import XCTest
@testable import TandemCore

/// Inputs that used to trap the process applying them (the app, when it has
/// the project open), now refused or handled.
final class SweepCrashTests: XCTestCase {
    func testATemplateNamingAFieldTwiceInsertsWithTheFirst() throws {
        let (_, c) = try Fixture.edited()
        let json = #"""
        {"id": "twice", "name": "Twice", "duration": 2,
         "fields": [{"key": "title", "label": "Title", "defaultValue": "ONE"}, {"key": "title", "label": "Again", "defaultValue": "TWO"}],
         "clips": [{"track": "Text", "clip": {"content": {"text": {"text": "{{title}}"}}, "duration": 2}}]}
        """#
        let template = try JSONDecoder().decode(Template.self, from: Data(json.utf8))
        try c.run("Card", .insertTemplate(template: template, at: t(30)))
        guard case .text(let text) = c.clips("Text")[0].content else { return XCTFail("not text") }
        XCTAssertEqual(text.text, "ONE")
    }

    func testShowingAnAngleWhereEveryPictureOfTheTakeIsBlurredIsRefused() throws {
        // The clip menu tries showAngle on every right-clicked video clip.
        let c = try SyncedPlacementTests.project()
        let camera = try XCTUnwrap(c.clips("Camera").first)
        try c.run("Blur", .addEffect(clipID: camera.id, effect: Effect(type: "pixelate", params: ["scale": .number(40)])))
        XCTAssertTrue(c.clips("Camera")[0].isObscured)
        XCTAssertThrowsError(try c.run("Angle", .showAngle(range: TimeRange(start: t(10), end: t(20)), trackID: "Camera")))
    }

    func testKeyframesOutOfOrderStillInterpolate() {
        let keyframes = [Keyframe(time: t(2), value: .number(10), interpolation: .linear), Keyframe(time: t(0), value: .number(0), interpolation: .linear)]
        XCTAssertEqual(keyframes.value(at: t(1)), .number(5))
        XCTAssertEqual(keyframes.value(at: t(-1)), .number(0))
        XCTAssertEqual(keyframes.value(at: t(3)), .number(10))
    }
}
