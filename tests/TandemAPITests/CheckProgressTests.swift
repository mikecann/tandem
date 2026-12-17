import XCTest
@testable import TandemAPI
@testable import TandemCore
import TandemRender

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
        // The other checks render small and quick, so a hung app still
        // fails them in half an hour.
        XCTAssertEqual(TandemHTTPClient.timeout(for: .check, call: CheckRequest(quick: true)), 1800)
    }

    func testPercentagesAreWholeNumbersRoundedDown() {
        // 29 of 100 is 28.999... as a fraction.
        XCTAssertEqual(CheckProgress(id: "a", read: 29, frames: 100, readTo: nil, start: .zero, end: t(1)).percent, 29)
        XCTAssertEqual(CheckProgress(id: "a", read: 58, frames: 100, readTo: nil, start: .zero, end: t(1)).percent, 58)
        XCTAssertEqual(CheckProgress(id: "a", read: 199, frames: 200, readTo: nil, start: .zero, end: t(1)).percent, 99)
    }

    /// Nothing waiting for review: the check reads nothing, and says it's
    /// done, so a caller following it isn't left waiting.
    func testACheckOfNothingSaysItsDone() async throws {
        let h = try ServiceHarness()
        defer { h.close() }
        _ = try await CheckRequest(changed: true, privacy: true, progressID: "check_none").run(on: h.service, context: h.context)
        let checks = h.service.events.events(after: 0).compactMap(\.check).filter { $0.id == "check_none" }
        XCTAssertEqual(checks.last?.state, .done)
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
        XCTAssertEqual(follower.lines(for: progress("check_a", read: 300, readTo: 10)), ["Privacy check: read 1% (300 of 30000 frames), up to 0:10 of 16:40."])
        XCTAssertEqual(follower.lines(for: progress("check_a", read: 600, readTo: 20)), [], "still under 10%")
        XCTAssertEqual(follower.lines(for: ServiceEvent(seq: 0, kind: .edit, revision: 2)), [])
        XCTAssertEqual(follower.lines(for: progress("check_a", read: 12_100, readTo: 400)), ["Privacy check: read 40% (12100 of 30000 frames), up to 6:40 of 16:40."])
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
        XCTAssertTrue(explained?.message.contains("read 54% (16200 of 30000 frames), up to 9:00 of 16:40") == true, explained?.message ?? "")
        XCTAssertFalse(explained?.message.contains("If this was an edit") == true)
        // It finished reading and only the answer was lost.
        _ = follower.lines(for: progress("check_a", read: 30_000, readTo: nil, state: .done))
        let lost = follower.explain(dropped) as? ServiceError
        XCTAssertTrue(lost?.message.contains("finished reading") == true, lost?.message ?? "")
        // Anything else is left alone.
        let refused = ServiceError(.badRequest, "width is 640 to 3840 pixels for a privacy check.")
        XCTAssertEqual(follower.explain(refused) as? ServiceError, refused)
    }

    /// Collects the events a call's `onEvent` hears.
    final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [ServiceEvent] = []
        func add(_ event: ServiceEvent) { lock.withLock { events.append(event) } }
        func progress(_ id: String) -> [CheckProgress] { lock.withLock { events.compactMap(\.check).filter { $0.id == id } } }
    }

    /// With the app open, the CLI's check goes through its API, and its
    /// first events come within milliseconds of the request: the CLI is
    /// listening before it asks.
    func testTheCLIHearsItsCheckThroughTheAPI() async throws {
        // Stands in for the app: a server advertised in this project's lock
        // by another process.
        let folder = TempFolder()
        let url = try APIFixture.write(to: folder.url)
        let app = try await HTTPTests.Served()
        defer { app.stop() }
        let lockURL = ProjectSession.lockURL(for: url)
        try FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let owner = ProjectSession.Lock(pid: 1, owner: .app, started: Date(), port: app.port, token: app.server.token)
        guard case .acquired(let lock) = try LockHandle.acquire(lockURL, lock: owner) else { return XCTFail("couldn't take the lock") }
        defer { lock.release() }
        let client = ProjectClient(projectURL: url, author: "claude")
        XCTAssertEqual(client.route, .remote(port: app.port, owner: "app", pid: 1))
        let heard = Heard()
        _ = try await client.call(CheckRequest(from: t(0), to: t(0.5), privacy: true, progressID: "check_api"), onEvent: heard.add)
        let first = try XCTUnwrap(heard.progress("check_api").first, "heard nothing")
        XCTAssertEqual(first.read, 0, "the start, with the frames to read")
        // Half a second of one picture: its first frame, read on the
        // half-second grid.
        XCTAssertEqual(first.frames, 1)
    }

    /// With the project closed, the check runs in the CLI's own process
    /// and still says how far it's got.
    func testTheCLIHearsItsCheckWithTheProjectClosed() async throws {
        let folder = TempFolder()
        let url = try APIFixture.write(to: folder.url)
        let client = ProjectClient(projectURL: url, author: "claude")
        client.analysis = FakeAnalysis()
        client.renderer = FakeRenderer()
        XCTAssertEqual(client.route, .headless)
        let heard = Heard()
        _ = try await client.call(CheckRequest(from: t(0), to: t(0.5), privacy: true, progressID: "check_here"), onEvent: heard.add)
        let heardHere = heard.progress("check_here")
        _ = try await client.call(CheckRequest(from: t(0), to: t(0.5), privacy: true, progressID: "check_every", everyFrame: true), onEvent: heard.add)
        XCTAssertEqual(heardHere.first?.frames, 1)
        XCTAssertEqual(heard.progress("check_every").first?.frames, 15, "every frame with --every-frame")
        XCTAssertEqual(heardHere.last?.state, .done, "the last event is heard too")
    }

    /// `--changed` reads stretches with time between them it doesn't read,
    /// so "up to 10:00" would be untrue.
    func testSeveralStretchesSayNoReadToTime() {
        let hub = EventHub()
        let one = CheckProgressPublisher(hub: hub, id: "check_one", author: "claude", format: nil, start: t(10), end: t(20), stretches: 1)
        let two = CheckProgressPublisher(hub: hub, id: "check_two", author: "claude", format: nil, start: t(10), end: t(610), stretches: 2)
        one.report(ReadProgress(read: 300, total: 600, readTo: t(15)))
        two.report(ReadProgress(read: 300, total: 600, readTo: t(600)))
        let events = hub.events(after: 0).compactMap(\.check)
        XCTAssertEqual(events.first { $0.id == "check_one" }?.readTo, t(15))
        XCTAssertEqual(events.first { $0.id == "check_two" }?.readTo, nil)
        XCTAssertEqual(CheckFollower.reach(events.first { $0.id == "check_two" }!), "read 50% (300 of 600 frames)")
    }

    /// A check that fails before it reads a frame hasn't read 100% of none.
    func testNothingReadIsNoProgress() {
        let failed = CheckProgress(id: "check_a", read: 0, frames: 0, readTo: nil, start: .zero, end: t(60), state: .failed)
        XCTAssertEqual(failed.fraction, 0)
        XCTAssertEqual(CheckFollower.reach(failed), "it hadn't started reading frames")
        var done = failed
        done.state = .done
        XCTAssertEqual(done.fraction, 1, "an empty check that finished read all of nothing")
    }

    /// The CLI sends a check again when the app went away in its first
    /// minute and came back; it counts from the start again.
    func testASecondTryCountsFromTheStartAgain() {
        let follower = CheckFollower(id: "check_a")
        XCTAssertEqual(follower.lines(for: progress("check_a", read: 9_000, readTo: 300)).count, 1)
        XCTAssertEqual(follower.lines(for: progress("check_a", read: 0, readTo: 0)), ["Privacy check: read 0% (0 of 30000 frames), up to 0:00 of 16:40."])
        XCTAssertEqual(follower.lines(for: progress("check_a", read: 3_100, readTo: 100)).count, 1)
    }
}
