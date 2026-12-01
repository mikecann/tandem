import Foundation
import XCTest
@testable import TandemApp
import TandemCore
import TandemMedia
import TandemRender

/// The Export dialog's queue. It runs the hardware encoder, so run it on
/// tinker-desk, not Mike's Mac.
@MainActor
final class ExportQueueTests: XCTestCase {
    /// A B-roll file that's gone by the time Mike exports (a drive
    /// unplugged, a file moved) renders as black and the export still
    /// finishes. The render says so in its warnings, and the job has to
    /// keep them, or the window only ever says "Exported".
    func testAFinishedExportKeepsWhatTheRenderLeftOut() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ExportQueueTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let gone = MediaItem(id: "med_gone", path: "broll/gone.mov", kind: .video, role: .broll, duration: t(2), frameRate: .fps30,
                             width: 320, height: 180, hasVideo: true)
        let black = Clip(content: .solid(color: .black), start: .zero, duration: t(2))
        let broll = Clip(content: .media(mediaID: gone.id), start: t(1), duration: t(1))
        let project = Project(name: "Gone", settings: ProjectSettings(width: 320, height: 180), media: [gone],
                              videoTracks: [Track(kind: .video, name: "V1", clips: [black]), Track(kind: .video, name: "V2", clips: [broll])])
        let preset = ExportPreset(name: "Test", codec: .h264, videoBitrate: 2_000_000, loudnessTarget: nil, truePeakCeiling: nil)

        let exports = ExportQueue()
        var finished: ExportJob?
        exports.onFinish = { finished = $0 }
        exports.enqueue(preset: preset, output: folder.appendingPathComponent("exports/Gone.mp4"),
                        context: RenderContext(project: project, folder: ProjectFolder(root: folder)))
        let deadline = Date().addingTimeInterval(60)
        while finished == nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        guard let job = finished, case .done = job.state else {
            return XCTFail("the export didn't finish: \(String(describing: finished?.state))")
        }
        XCTAssertTrue(job.warnings.contains { $0.contains("gone.mov") }, "the missing B-roll is reported: \(job.warnings)")
        XCTAssertEqual(exports.jobs.last?.warnings, job.warnings, "and stays on the job's row")
        XCTAssertTrue(ExportJobList.state(job).hasSuffix(" · \(job.warnings.count) warning\(job.warnings.count == 1 ? "" : "s")"),
                      "the row says it: \(ExportJobList.state(job))")
        XCTAssertEqual(ExportJobList.colour(job), Theme.amber)
    }
}
