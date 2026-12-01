import XCTest
@testable import TandemCore

/// Times from outside (an agent's JSON, a typed number) that Tandem can't
/// hold are refused, and nothing that makes a time from a number crashes.
/// One agent sending 1e300, a date in milliseconds or "inf" used to crash
/// the app serving its request.
final class TimeLimitTests: XCTestCase {
    func testTimesTooBigOrNotANumberAreRefusedWhenDecoded() {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        for json in ["[1e300]", "[1764547200000]", "[-2e10]", "[\"inf\"]", "[\"-inf\"]", "[\"nan\"]"] {
            XCTAssertThrowsError(try decoder.decode([Time].self, from: Data(json.utf8)), "\(json) decoded as a time")
        }
        XCTAssertEqual(try decoder.decode([Time].self, from: Data("[83.5]".utf8)), [Time(seconds: 83.5)])
    }

    func testMakingATimeFromAnyNumberDoesntCrash() {
        XCTAssertEqual(Time(seconds: .nan), .zero)
        XCTAssertEqual(Time(seconds: .infinity), Time(seconds: Time.largestSeconds))
        XCTAssertEqual(Time(seconds: -.infinity), Time(seconds: -Time.largestSeconds))
        XCTAssertEqual(Time(seconds: 1e300), Time(seconds: Time.largestSeconds))
        XCTAssertEqual(Time(seconds: 2).scaled(by: 1e300), Time(seconds: Time.largestSeconds))
        XCTAssertNil(Time(checkedSeconds: .nan))
        XCTAssertNil(Time(checkedSeconds: 1e10))
        XCTAssertEqual(Time(checkedSeconds: -3), Time(seconds: -3))
    }
}
