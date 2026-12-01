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

    private func box(_ type: String, _ body: Data) -> Data {
        var data = Data()
        for shift in stride(from: 24, through: 0, by: -8) { data.append(UInt8(((body.count + 8) >> shift) & 0xFF)) }
        return data + Data(type.utf8) + body
    }

    private func words(_ values: [UInt32]) -> Data {
        var data = Data()
        for value in values { for shift in stride(from: 24, through: 0, by: -8) { data.append(UInt8((value >> UInt32(shift)) & 0xFF)) } }
        return data
    }

    /// An HEVC track's sample tables, as `parseVideoTrack` reads them.
    private func track(stts: [UInt32], stss: [UInt32], samples: UInt32) -> LeadingFrameMap? {
        let mdhd = LeadingFrameMap.Box(type: "mdhd", body: words([0, 0, 0, 600, 0]))
        let stsd = box("stsd", words([0, 1, 0]) + Data("hvc1".utf8))
        let table = box("stts", words([0, UInt32(stts.count / 2)] + stts))
        let ctts = box("ctts", words([0, 1, samples, 0]))
        let sync = box("stss", words([0, UInt32(stss.count)] + stss))
        let minf = LeadingFrameMap.Box(type: "minf", body: box("stbl", stsd + table + ctts + sync))
        return LeadingFrameMap.parseVideoTrack(trak: [], mdia: [mdhd, minf], movieTimescale: 600)
    }

    func testCorruptSampleTablesAreRefusedQuickly() {
        // 4 billion samples claimed by one entry would fill memory.
        XCTAssertNil(track(stts: [0xFFFF_FFFF, 20], stss: [1], samples: 100))
        // Keyframes that jump back and forth would rescan the file each time.
        XCTAssertNil(track(stts: [100, 20], stss: [1, 90, 2, 95], samples: 100))
        // A sound table still reads.
        XCTAssertNotNil(track(stts: [100, 20], stss: [1, 50], samples: 100))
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
