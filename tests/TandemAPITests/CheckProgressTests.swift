import XCTest
@testable import TandemAPI
@testable import TandemCore

/// `tandem check --privacy` over a whole film is one long request. On the
/// Sammy cam video (16:40 of 4K, 26 Nov 2026) it ran past the 30 minutes
/// the CLI gave a check and failed with "The request timed out" while the
/// app was still reading. These keep it from timing out and make it say how
/// far it's got.
final class CheckProgressTests: XCTestCase {
    func testACheckWaitsAsLongAsAnExport() {
        let check = TandemHTTPClient.timeout(for: .check, call: CheckRequest(privacy: true))
        let export = TandemHTTPClient.timeout(for: .export, call: ExportRequest())
        XCTAssertGreaterThanOrEqual(check, export)
        XCTAssertGreaterThanOrEqual(check, 24 * 3600)
    }

    func testAPrivacyCheckPublishesHowFarItHasRead() async throws {
        let h = try ServiceHarness()
        defer { h.close() }
        let result = try await CheckRequest(from: t(0), to: t(0.5), privacy: true, progressID: "check_mine").run(on: h.service, context: h.context)
        XCTAssertEqual(result.privacy, true)
        let checks = h.service.events.events(after: 0).filter { $0.kind == .check }
        XCTAssertFalse(checks.isEmpty, "no check events")
        XCTAssertTrue(checks.allSatisfy { $0.author == "claude" && $0.check?.id == "check_mine" })
        let last = try XCTUnwrap(checks.last?.check)
        XCTAssertEqual(last.state, .done)
        XCTAssertEqual(last.read, last.frames)
        XCTAssertNil(last.readTo)
        XCTAssertEqual(last.start, t(0))
        XCTAssertEqual(last.end, t(0.5))
        // Progress isn't an edit, so history and `watch --once` skip it.
        XCTAssertFalse(checks.contains { $0.isChange })
    }

    func progress(_ id: String, read: Int, readTo: Double?, state: CheckProgress.State = .running) -> ServiceEvent {
        ServiceEvent(seq: 0, kind: .check, author: "claude", check: CheckProgress(
            id: id, read: read, frames: 30_000, readTo: readTo.map(t), start: .zero, end: t(1000), state: state
        ))
    }

    func testTheCLIPrintsEveryTenthOfItsOwnCheck() {
        let follower = CheckFollower(id: "check_a")
        // Another check running at the same time, maybe the same agent's
        // on another format, isn't this one.
        XCTAssertEqual(follower.lines(for: progress("check_b", read: 29_000, readTo: 990)), [])
        XCTAssertEqual(follower.lines(for: progress("check_a", read: 300, readTo: 10)), ["Privacy check: read 1% (300 of 30000 frames), every frame to 0:10 of 16:40."])
        XCTAssertEqual(follower.lines(for: progress("check_a", read: 600, readTo: 20)), [], "still under 10%")
        XCTAssertEqual(follower.lines(for: ServiceEvent(seq: 0, kind: .edit, revision: 2)), [])
        XCTAssertEqual(follower.lines(for: progress("check_a", read: 12_100, readTo: 400)), ["Privacy check: read 40% (12100 of 30000 frames), every frame to 6:40 of 16:40."])
        XCTAssertEqual(follower.lines(for: progress("check_a", read: 30_000, readTo: nil, state: .done)), [], "the result says the rest")
    }

    func testACutOffCheckSaysHowFarItGot() {
        let follower = CheckFollower(id: "check_a")
        let dropped = ServiceError(.interrupted, "The Tandem API stopped answering before it replied (The request timed out.).")
        // Before any progress (an app older than these events), as it was.
        XCTAssertEqual(follower.explain(dropped) as? ServiceError, dropped)
        _ = follower.lines(for: progress("check_b", read: 29_000, readTo: 990))
        XCTAssertEqual(follower.explain(dropped) as? ServiceError, dropped, "another check's progress")
        _ = follower.lines(for: progress("check_a", read: 16_200, readTo: 540))
        let explained = follower.explain(dropped) as? ServiceError
        XCTAssertEqual(explained?.code, ServiceError.Code.interrupted.rawValue)
        XCTAssertTrue(explained?.message.contains("read 54% (16200 of 30000 frames), every frame to 9:00 of 16:40") == true, explained?.message ?? "")
        XCTAssertFalse(explained?.message.contains("If this was an edit") == true)
        // Anything else is left alone.
        let refused = ServiceError(.badRequest, "width is 640 to 3840 pixels for a privacy check.")
        XCTAssertEqual(follower.explain(refused) as? ServiceError, refused)
    }
}
