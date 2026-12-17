import XCTest
import TandemCore
@testable import TandemRender

/// A sequential privacy read reports how far it's got as its pieces finish,
/// a few at once and not quite in order.
final class ReadProgressTests: XCTestCase {
    func testReadToIsWhereTheFirstUnfinishedPieceStarts() {
        let pieces = [[t(0), t(1)], [t(10), t(11), t(12)], [t(20)]]
        let reports = LockedReports()
        let tally = ReadTally(pieces: pieces) { reports.append($0) }
        tally.start()
        tally.finished(1)
        tally.finished(0)
        tally.finished(1)
        tally.finished(2)
        XCTAssertEqual(reports.value, [
            ReadProgress(read: 0, total: 6, readTo: t(0)),
            ReadProgress(read: 3, total: 6, readTo: t(0)),
            ReadProgress(read: 5, total: 6, readTo: t(20)),
            ReadProgress(read: 5, total: 6, readTo: t(20)),
            ReadProgress(read: 6, total: 6, readTo: nil),
        ])
    }

    /// A piece that came back short (the reader stopped early) counts only
    /// the frames it read.
    func testAShortPieceCountsOnlyWhatItRead() {
        let pieces = [[t(0), t(1), t(2)], [t(10)]]
        let reports = LockedReports()
        let tally = ReadTally(pieces: pieces) { reports.append($0) }
        tally.start()
        tally.finished(0, count: 1)
        tally.finished(1, count: 5)
        XCTAssertEqual(reports.value.map(\.read), [0, 1, 2])
        // It never read 1 s and 2 s, so it can't say it read up to 10 s.
        XCTAssertEqual(reports.value.map(\.readTo), [t(0), t(0), t(0)])
    }
}

private final class LockedReports: @unchecked Sendable {
    private let lock = NSLock()
    private var reports: [ReadProgress] = []
    func append(_ report: ReadProgress) { lock.withLock { reports.append(report) } }
    var value: [ReadProgress] { lock.withLock { reports } }
}
