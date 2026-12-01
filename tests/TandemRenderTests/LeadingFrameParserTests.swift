import XCTest
@testable import TandemRender

/// The leading-frame map reads box headers of every video file on every
/// composition build, so a corrupt size must end the walk, not crash the
/// app at each rebuild and every export.
final class LeadingFrameParserTests: XCTestCase {
    private func box64(_ type: String, size: UInt64) -> Data {
        var data = Data([0, 0, 0, 1]) + Data(type.utf8)
        for shift in stride(from: 56, through: 0, by: -8) { data.append(UInt8((size >> UInt64(shift)) & 0xFF)) }
        return data + Data(count: 16)
    }

    func testCorruptLargeBoxSizesEndTheWalk() {
        for size: UInt64 in [0x8000_0000_0000_0000, 0x7FFF_FFFF_FFFF_FFF0, .max] {
            XCTAssertEqual(LeadingFrameMap.boxes(in: box64("free", size: size)).count, 0, "size \(size)")
        }
        let free = Data([0, 0, 0, 8]) + Data("free".utf8)
        XCTAssertEqual(LeadingFrameMap.boxes(in: free + box64("moov", size: .max)).map(\.type), ["free"])
    }

    /// An export's unfinished file, and the name it's for (which counts as
    /// taken while it runs).
    func testUnfinishedExportsAreHiddenBesideTheirName() {
        let output = URL(fileURLWithPath: "/v/exports/Video r41.mp4")
        let partial = RenderOutputs.partial(for: output)
        XCTAssertEqual(partial.path, "/v/exports/.Video r41.partial.mp4")
        XCTAssertEqual(RenderOutputs.output(ofPartial: partial.lastPathComponent), "Video r41.mp4")
        XCTAssertNil(RenderOutputs.output(ofPartial: "Video r41.mp4"))
        XCTAssertNil(RenderOutputs.output(ofPartial: ".DS_Store"))
    }

    func testAFileWhoseBoxRunsPastTheEndHasNoMap() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("leading-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let free = Data([0, 0, 0, 8]) + Data("free".utf8)
        try (free + box64("mdat", size: .max)).write(to: url)
        XCTAssertNil(LeadingFrameMap.read(url))
    }
}
