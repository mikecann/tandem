import XCTest
@testable import TandemCore

/// Nothing that makes a time from a number, or adds times up, crashes. One
/// agent sending 1e300, a date in milliseconds or "inf" used to crash the
/// app serving its request, and so could a batch of huge moves.
final class TimeLimitTests: XCTestCase {
    func testNotANumberIsRefusedAndHugeTimesSaturateWhenDecoded() throws {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        for json in ["[\"inf\"]", "[\"-inf\"]", "[\"nan\"]"] {
            XCTAssertThrowsError(try decoder.decode([Time].self, from: Data(json.utf8)), "\(json) decoded as a time")
        }
        XCTAssertEqual(try decoder.decode([Time].self, from: Data("[1e300, -2e300]".utf8)), [Time.largest, -Time.largest])
        XCTAssertEqual(try decoder.decode([Time].self, from: Data("[83.5]".utf8)), [Time(seconds: 83.5)])
    }

    /// Whatever an edit can make, a save writes and the next open reads back
    /// the same, however far out it is.
    func testEveryTimeRoundTripsThroughJSON() throws {
        for time in [Time(seconds: 12_000_000), Time(seconds: -3e9), Time.largest, Time(seconds: 1e300), Time(seconds: 1e10) + Time(seconds: 1e10)] {
            let data = try JSONEncoder().encode([time])
            XCTAssertEqual(try JSONDecoder().decode([Time].self, from: data), [time], "\(time.seconds)")
        }
    }

    func testMakingAndAddingTimesDoesntCrash() {
        XCTAssertEqual(Time(seconds: .nan), .zero)
        XCTAssertEqual(Time(seconds: .infinity), Time.largest)
        XCTAssertEqual(Time(seconds: -.infinity), -Time.largest)
        XCTAssertEqual(Time(seconds: 2).scaled(by: 1e300), Time.largest)
        var moved = Time.zero
        for _ in 0..<50 { moved += Time(seconds: 1e10) }
        XCTAssertEqual(moved, Time.largest)
        XCTAssertEqual(Time(flicks: .min) - Time(seconds: 5), -Time.largest)
        XCTAssertEqual(-Time(flicks: .min), Time.largest)
        XCTAssertEqual(Time(seconds: 3) - Time(seconds: 5), Time(seconds: -2))
        XCTAssertNil(Time(checkedSeconds: .nan))
        XCTAssertNil(Time(checkedSeconds: 1e10))
        XCTAssertEqual(Time(checkedSeconds: -3), Time(seconds: -3))
    }
}
