import Foundation
import XCTest
@testable import TandemMedia

/// A transcript that steps aside for a more urgent one (Mike puts another
/// take on the timeline) gives Bark's model back while it waits. It held it,
/// so the urgent transcript waited for the model and the paused one waited
/// for the urgent one: no transcript landed again until Tandem restarted.
///
/// Runs the real model: opt in with TANDEM_BARK_INSTALLED=<a model folder
/// Tandem has made ready>, like ~/Library/Application Support/Tandem/Models/bark-3.0-pro.
final class BarkPreemptionTests: TempFolderTestCase {
    func testATranscriptSteppingAsideGivesTheModelToTheMoreUrgentOne() async throws {
        guard let path = ProcessInfo.processInfo.environment["TANDEM_BARK_INSTALLED"] else {
            throw XCTSkip("set TANDEM_BARK_INSTALLED to a ready Bark model folder")
        }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let store = BarkModelStore(folder: root, compiledFolder: root.appendingPathComponent("compiled", isDirectory: true))
        let models = try XCTUnwrap(store.readyFolder(), "the model in \(path) isn't ready")
        let vocabulary = root.appendingPathComponent(BarkModelStore.vocabulary)

        let long = temp.appendingPathComponent("background.wav")
        let urgent = temp.appendingPathComponent("timeline.wav")
        try SyntheticMedia.writeAudioFile(to: long, segments: [(seconds: 90, amplitude: 0.2)], sampleRate: 16_000, channels: 1)
        try SyntheticMedia.writeAudioFile(to: urgent, segments: [(seconds: 5, amplitude: 0.2)], sampleRate: 16_000, channels: 1)
        func transcribe(_ url: URL) -> @Sendable (JobContext) async throws -> Void {
            { context in
                _ = try await BarkTranscription.transcribe(source: url, context: context, timeRange: nil, models: models, vocabulary: vocabulary)
            }
        }

        let scheduler = JobScheduler(encoderLock: EncoderLock())
        defer { scheduler.cancelAll() }
        scheduler.submit(JobScheduler.Job(id: "background", kind: .transcript, mediaID: "med_a", priority: .background, work: transcribe(long)))
        // Past its first piece, so it holds the model.
        let loading = Date().addingTimeInterval(300)
        while (scheduler.status(id: "background")?.progress ?? 0) == 0, Date() < loading,
              [.queued, .running].contains(scheduler.status(id: "background")?.state ?? .queued) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(scheduler.status(id: "background")?.state, .running, "the background transcript didn't get going")

        scheduler.submit(JobScheduler.Job(id: "timeline", kind: .transcript, mediaID: "med_b", priority: .timeline, work: transcribe(urgent)))
        func finishes(_ id: String) async throws -> JobStatus? {
            let done = Gate()
            let result = ResultBox()
            Task {
                result.status = await scheduler.wait(for: id)
                done.open()
            }
            let deadline = Date().addingTimeInterval(180)
            while !done.opened, Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
            return result.status
        }
        let timeline = try await finishes("timeline")
        XCTAssertEqual(timeline?.state, .done, "the more urgent transcript never finished: the one that stepped aside for it kept Bark's model")
        XCTAssertGreaterThan(scheduler.pauses, 0, "the background transcript didn't step aside, so this didn't test anything")
        let background = try await finishes("background")
        XCTAssertEqual(background?.state, .done, "the background transcript didn't carry on afterwards")
    }
}

private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: JobStatus?
    var status: JobStatus? {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}
