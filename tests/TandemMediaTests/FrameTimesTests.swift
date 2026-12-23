import AVFoundation
import XCTest
@testable import TandemCore
@testable import TandemMedia

/// A file's frame times, read from its sample table for `tandem check`'s
/// low frame rate note, and cached per file.
final class FrameTimesTests: TempFolderTestCase {
    func testReadsAScreenRecordingsUnevenFramesAndCachesThem() async throws {
        // 30 fps, then 5 a second, as a screen recording slows down while
        // nothing much changes.
        let times = (0..<30).map { Double($0) / 30 } + (0..<10).map { 1 + Double($0) / 5 }
        let url = file("source/demo-screen.mov")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await SyntheticMedia.writeMovie(to: url, .init(frameTimes: times, audio: nil))
        let folder = ProjectFolder(root: temp)
        var item = MediaItem(id: "med_s", path: "source/demo-screen.mov", kind: .video, role: .screen, hasVideo: true)
        // Scanned media always has one, and it keys the cache without the file.
        item.fingerprint = "demo-fingerprint"

        let first = await FrameTimes.read(item, in: folder)
        let read = try XCTUnwrap(first)
        XCTAssertEqual(read.count, times.count)
        for (got, wanted) in zip(read, times) { XCTAssertEqual(got.seconds, wanted, accuracy: 0.002) }

        let cached = try FileManager.default.contentsOfDirectory(atPath: folder.cacheFolder.appendingPathComponent("frametimes").path)
        XCTAssertEqual(cached.count, 1, "cached per file")
        // Read back from the cache, not the file.
        try FileManager.default.removeItem(at: url)
        let gone = await FrameTimes.read(url)
        XCTAssertNil(gone)
        let again = await FrameTimes.read(item, in: folder)
        XCTAssertEqual(again, read)
    }

    private func encoded(_ name: String, _ arguments: [String]) throws -> URL {
        guard let ffmpeg = FFmpeg.locate() else { throw XCTSkip("ffmpeg isn't installed") }
        let url = file(name)
        try ffmpeg.run(["-y", "-v", "error"] + arguments + [url.path])
        return url
    }

    private func editStart(_ url: URL) async throws -> CMTime {
        let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first
        let segments = try await XCTUnwrap(track).load(.segments)
        return try XCTUnwrap(segments.first { !$0.isEmpty }).timeMapping.source.start
    }

    /// A camera's MP4 with B-frames: its first picture is a frame or so into
    /// the media, and its edit starts there. The times are the ones the
    /// decoder hands over.
    func testAnEditStartingOnTheFirstFrameIsAShift() async throws {
        for (rate, scale) in [("30000/1001", "90000"), ("25", "12800")] {
            let url = try encoded("camera-\(scale).mp4", ["-f", "lavfi", "-i", "testsrc=s=64x64:r=\(rate):d=2", "-c:v", "libx264", "-bf", "2", "-pix_fmt", "yuv420p", "-video_track_timescale", scale])
            let start = try await editStart(url)
            XCTAssertGreaterThan(start, .zero, "the file has the edit this is about")
            let read = await FrameTimes.read(url)
            let times = try XCTUnwrap(read)

            let asset = AVURLAsset(url: url)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first), outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            reader.add(output)
            XCTAssertTrue(reader.startReading())
            var shown: [Time] = []
            while let sample = output.copyNextSampleBuffer() {
                guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
                shown.append(Time(flicks: CMTimeConvertScale(CMSampleBufferGetOutputPresentationTimeStamp(sample), timescale: CMTimeScale(Time.flicksPerSecond), method: .roundHalfAwayFromZero).value))
            }
            XCTAssertEqual(times, shown)
            XCTAssertEqual(times.first, .zero)
        }
    }

    /// An edit that trims frames off the head isn't: which of them a decoder
    /// shows isn't known, so there are no times to go by.
    func testAnEditThatTrimsFramesHasNoTimes() async throws {
        let whole = try encoded("whole.mp4", ["-f", "lavfi", "-i", "testsrc=s=64x64:r=30:d=3", "-c:v", "libx264", "-bf", "0", "-g", "60", "-pix_fmt", "yuv420p"])
        let url = try encoded("trimmed.mp4", ["-ss", "1", "-i", whole.path, "-c", "copy"])
        let start = try await editStart(url)
        XCTAssertGreaterThan(start, .zero)
        let times = await FrameTimes.read(url)
        XCTAssertNil(times)
    }
}
