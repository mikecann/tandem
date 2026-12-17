import XCTest
@testable import TandemAPI
@testable import TandemCore
@testable import TandemRender

/// `tandem check --privacy --estimate`, and what a sampled check says it
/// read. Since 17 Dec 2026 an agent asks Mike before running the privacy
/// check, with how long it would take, instead of running it before every
/// export.
final class PrivacyEstimateTests: XCTestCase {
    func testEveryFrameAllAndEstimateGoWithPrivacy() throws {
        let h = try ServiceHarness()
        defer { h.close() }
        assertServiceError(.badRequest) { _ = try h.service.prepareCheck(CheckRequest(everyFrame: true)) }
        assertServiceError(.badRequest) { _ = try h.service.prepareCheck(CheckRequest(all: true)) }
        assertServiceError(.badRequest) { _ = try h.service.prepareCheck(CheckRequest(quick: true, estimate: true)) }
        XCTAssertNoThrow(try h.service.prepareCheck(CheckRequest(privacy: true, everyFrame: true, all: true, estimate: true)))
    }

    func testTheRequestDecodesItsReading() throws {
        let request = try ServiceJSON.decoder().decode(CheckRequest.self, from: Data(#"{"privacy": true, "everyFrame": true, "all": true, "estimate": true}"#.utf8))
        XCTAssertEqual(request.reading, .everything)
        XCTAssertEqual(request.estimate, true)
        XCTAssertEqual(CheckRequest(privacy: true).reading, .standard)
    }

    func testAnEstimateTimesAFewSecondsAndChecksNothing() async throws {
        let h = try ServiceHarness()
        defer { h.close() }
        let before = h.session.history.records().count
        let result = try await CheckRequest(from: t(0), to: t(12), privacy: true, estimate: true).run(on: h.service, context: h.context)
        let estimate = try XCTUnwrap(result.estimate)
        XCTAssertTrue(result.problems.isEmpty)
        XCTAssertEqual(result.frames, 0, "nothing checked")
        XCTAssertEqual(estimate.readSeconds + estimate.cameraOnlySeconds, 12, accuracy: 0.05)
        XCTAssertGreaterThan(estimate.frames, 0)
        XCTAssertGreaterThan(estimate.sample.frames, 0)
        XCTAssertLessThan(estimate.sample.frames, estimate.frames, "a sample, not the whole read")
        XCTAssertGreaterThan(estimate.estimatedSeconds, 0)
        XCTAssertEqual(h.session.history.records().count, before, "an estimate isn't a check the history keeps")
        XCTAssertTrue(result.readableText.contains("This is an estimate"), result.readableText)
        XCTAssertTrue(result.readableText.contains("nothing was checked"), result.readableText)
    }

    /// Ten seconds or less is timed whole, so it scales by one: the sample
    /// is the read.
    func testAShortReadIsTimedWhole() async throws {
        let h = try ServiceHarness()
        defer { h.close() }
        let result = try await CheckRequest(from: t(0), to: t(6), privacy: true, estimate: true).run(on: h.service, context: h.context)
        let estimate = try XCTUnwrap(result.estimate)
        XCTAssertEqual(estimate.sample.frames, estimate.frames)
        XCTAssertEqual(estimate.sample.seconds, estimate.readSeconds, accuracy: 0.001)
    }

    func testTheSampleIsSpreadThroughWhatsRead() {
        let plan = PrivacyCheck.ReadPlan(
            stretches: [TimeRange(start: .zero, end: t(60))], regions: [TimeRange(start: .zero, end: t(4)), TimeRange(start: t(50), end: t(60))],
            cameraOnly: [TimeRange(start: t(4), end: t(50))], times: [], frames: 420
        )
        let windows = TandemService.privacySampleWindows(plan)
        XCTAssertEqual(windows.count, 4)
        for window in windows {
            XCTAssertTrue(plan.regions.contains { $0.start <= window.start && window.end <= $0.end }, "\(window) is in what's read")
            XCTAssertLessThanOrEqual(window.duration, t(2.5))
        }
        XCTAssertEqual(Set(windows.map(\.start)).count, 4, "four places")
        // 10 s or less is read whole.
        var short = plan
        short.regions = [TimeRange(start: .zero, end: t(8))]
        XCTAssertEqual(TandemService.privacySampleWindows(short), short.regions)
    }

    func testTheEstimateScalesTheSampleByWhicheverIsFurtherOff() {
        let sample = PrivacyEstimate.Sample(seconds: 10, frames: 30, took: 5)
        // 60 times the video, 50 times the frames: 60 times the time.
        XCTAssertEqual(PrivacyEstimate.estimate(readSeconds: 600, frames: 1500, sample: sample, setup: 2), 302, accuracy: 0.001)
        // A sample with fewer frames a second than the whole.
        XCTAssertEqual(PrivacyEstimate.estimate(readSeconds: 600, frames: 3000, sample: sample, setup: 2), 502, accuracy: 0.001)
        XCTAssertEqual(PrivacyEstimate.estimate(readSeconds: 0, frames: 0, sample: PrivacyEstimate.Sample(seconds: 0, frames: 0, took: 0), setup: 1), 1)
        XCTAssertEqual(PrivacyEstimate.duration(40), "40 s")
        XCTAssertEqual(PrivacyEstimate.duration(302), "5 min")
        XCTAssertEqual(PrivacyEstimate.duration(4800), "1 h 20 min")
    }

    func testASampledResultSaysWhatItSkipped() {
        let plan = PrivacyCheck.ReadPlan(
            stretches: [TimeRange(start: .zero, end: t(60))], regions: [TimeRange(start: t(20), end: t(60))],
            cameraOnly: [TimeRange(start: .zero, end: t(20))], times: [t(20)], frames: 1200
        )
        let result = CheckResult(
            ranges: [TimeRange(start: .zero, end: t(60))], frames: 80, seconds: 12, problems: [], clipNames: [:], privacy: true,
            coverage: PrivacyCoverage(plan: plan, reading: .standard, edgeFrames: 0)
        )
        XCTAssertTrue(result.readableText.contains("Read every half second"), result.readableText)
        XCTAssertTrue(result.readableText.contains("Skipped 0:20 that shows only the camera (0:00-0:20): --all reads it too."), result.readableText)
        let every = CheckResult(
            ranges: [TimeRange(start: .zero, end: t(60))], frames: 1800, seconds: 12, problems: [], clipNames: [:], privacy: true,
            coverage: PrivacyCoverage(plan: plan, reading: PrivacyCheck.Reading(everyFrame: true, all: false), edgeFrames: 0)
        )
        XCTAssertFalse(every.readableText.contains("half second"), every.readableText)
    }
}
