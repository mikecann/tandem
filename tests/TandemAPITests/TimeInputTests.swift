import XCTest
@testable import TandemAPI
@testable import TandemCore

/// A time an agent sends that Tandem can't hold is a bad request, not a
/// crash: the app decodes HTTP requests itself, so one `"inf"` or `1e300`
/// used to take it down.
final class TimeInputTests: XCTestCase {
    func testTimesTooBigOrNotANumberAreBadRequests() {
        for json in [#"{"time": 1e300}"#, #"{"time": "inf"}"#, #"{"time": "nan"}"#, #"{"time": 1764547200000}"#] {
            XCTAssertThrowsError(try ServiceJSON.decodeRequest(FrameRequest.self, from: Data(json.utf8)), json)
        }
        for json in [#"{"at": 1e300, "name": "x"}"#, #"{"at": "-inf", "name": "x"}"#] {
            XCTAssertThrowsError(try ServiceJSON.decodeRequest(HandbackNote.self, from: Data(json.utf8)), json)
        }
        XCTAssertThrowsError(try ServiceJSON.decodeRequest(FramesRequest.self, from: Data(#"{"times": [1, 1e300]}"#.utf8)))
        XCTAssertThrowsError(try ServiceJSON.decodeRequest(TightenRequest.self, from: Data(#"{"protect": [1, "nan"]}"#.utf8)))
        XCTAssertEqual(try ServiceJSON.decodeRequest(FrameRequest.self, from: Data(#"{"time": "01:02.5"}"#.utf8)).time, Time(seconds: 62.5))
    }

    /// Edit commands too: a range in milliseconds would otherwise saturate
    /// and ripple-delete everything after its start.
    func testEditCommandsWithTimesFarOutAreBadRequests() throws {
        let far = #"{"commands": [{"rippleDeleteRange": {"range": {"start": 0, "duration": 1700000000000}}}]}"#
        XCTAssertThrowsError(try ServiceJSON.decodeRequest(ApplyRequest.self, from: Data(far.utf8)))
        for json in [#"{"commands": [{"blade": {"at": "inf"}}]}"#, #"{"commands": [{"updateClip": {"clipID": "clip_a", "patch": {"audio": {"fadeIn": "nan"}}}}]}"#] {
            XCTAssertThrowsError(try ServiceJSON.decodeRequest(ApplyRequest.self, from: Data(json.utf8))) { error in
                XCTAssertEqual((error as? ServiceError)?.code, "badRequest", "\(json): \(error)")
            }
        }
        let near = #"{"commands": [{"rippleDeleteRange": {"range": {"start": 0, "duration": 2}}}]}"#
        XCTAssertEqual(try ServiceJSON.decodeRequest(ApplyRequest.self, from: Data(near.utf8)).commands.count, 1)
        // A project file reads them, saturating, so whatever was saved opens.
        XCTAssertEqual(try JSONDecoder().decode([Time].self, from: Data("[1700000000000]".utf8)), [Time.largest])
    }

    func testEditCommandsDecodedOnTheirOwnRefuseFarOutTimes() throws {
        XCTAssertThrowsError(try CommandJSON.decodeAll(.object(["blade": .object(["at": .number(1e8)])]))) { error in
            XCTAssertEqual((error as? ServiceError)?.code, "badRequest", "\(error)")
        }
        XCTAssertEqual(try CommandJSON.decodeAll(.object(["blade": .object(["at": .number(12)])])).count, 1)
    }

    func testTypedTimesTooBigAreNotTimes() {
        XCTAssertNil(TimeText.parse("99999999999999"))
        XCTAssertNil(TimeText.parse("99999999999:00"))
        XCTAssertEqual(TimeText.parse("1:02:03.5"), Time(seconds: 3723.5))
    }
}
