import AVFoundation
import CoreImage
import IOKit.pwr_mgt
import XCTest
import TandemCore
import TandemMedia
@testable import TandemRender

final class ExportTests: XCTestCase {
    /// A small, fast preset. It has no resolution class, so it renders the
    /// canvas at its own size.
    func preset(codec: ExportPreset.Codec = .h264, loudness: Double? = -14, range: TimeRange? = nil, format: String? = nil) -> ExportPreset {
        ExportPreset(name: "Test", codec: codec, videoBitrate: 4_000_000, audioBitrate: 192_000, loudnessTarget: loudness, truePeakCeiling: loudness == nil ? nil : -1, range: range, format: format)
    }

    func duration(_ url: URL) async throws -> Double {
        try await AVURLAsset(url: url).load(.duration).seconds
    }

    /// Presentation time of the first frame whose centre is bright.
    func firstBrightFrame(_ url: URL) async throws -> Double? {
        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .video)[0]
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        reader.add(output)
        reader.startReading()
        var best: Double?
        while let sample = output.copyNextSampleBuffer() {
            guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
            CVPixelBufferLockBaseAddress(pixels, .readOnly)
            let row = CVPixelBufferGetHeight(pixels) / 2
            let luma = CVPixelBufferGetBaseAddressOfPlane(pixels, 0)!
                .load(fromByteOffset: row * CVPixelBufferGetBytesPerRowOfPlane(pixels, 0) + CVPixelBufferGetWidth(pixels) / 2, as: UInt8.self)
            CVPixelBufferUnlockBaseAddress(pixels, .readOnly)
            let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            if luma > 128, best.map({ time < $0 }) ?? true { best = time }
        }
        return best
    }

    func testExportMakesATaggedFileWithASnapshot() async throws {
        let media = try TestMedia()
        try await media.movie("av.mov", seconds: 3, draw: { TestMedia.fill($1, 0.2, 0.4, 0.8) }, sound: { i in Float(0.1 * sin(2 * Double.pi * 440 * Double(i) / 48_000)) })
        let item = media.item("med_av", "av.mov", seconds: 3, audio: true)
        let picture = Clip(id: "clip_v", content: .media(mediaID: "med_av"), start: .zero, duration: t(2), linkGroup: "lnk_1")
        let sound = Clip(id: "clip_a", content: .media(mediaID: "med_av"), start: .zero, duration: t(2), linkGroup: "lnk_1")
        let project = smallProject(video: [Track(kind: .video, name: "V1", clips: [picture])], audio: [Track(kind: .audio, name: "A1", clips: [sound])], media: [item])
        let out = media.folder.appendingPathComponent("exports/Test.mp4")
        final class Reports: @unchecked Sendable { var values: [Double] = [] }
        let reports = Reports()
        let result = try await Exporter(context: RenderContext(project: project, folder: media.projectFolder), preset: preset(codec: .hevc), output: out)
            .run { reports.values.append($0) }

        XCTAssertEqual(result.duration, t(2))
        XCTAssertGreaterThan(result.elapsed, 0)
        let fileDuration = try await duration(out)
        XCTAssertEqual(fileDuration, 2, accuracy: 0.05)
        XCTAssertEqual(reports.values.last, 1)
        XCTAssertEqual(reports.values, reports.values.sorted())

        let asset = AVURLAsset(url: out)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(videoTracks.count, 1)
        XCTAssertEqual(audioTracks.count, 1)
        let video = try await videoTracks[0].load(.formatDescriptions)[0]
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(video), kCMVideoCodecType_HEVC)
        let dims = CMVideoFormatDescriptionGetDimensions(video)
        XCTAssertEqual(dims.width, 320)
        XCTAssertEqual(dims.height, 180)
        let ext = CMFormatDescriptionGetExtensions(video) as? [String: Any] ?? [:]
        XCTAssertEqual(ext[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String, kCMFormatDescriptionColorPrimaries_ITU_R_709_2 as String)
        XCTAssertEqual(ext[kCMFormatDescriptionExtension_TransferFunction as String] as? String, kCMFormatDescriptionTransferFunction_ITU_R_709_2 as String)
        XCTAssertEqual(ext[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String, kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2 as String)
        XCTAssertNotEqual(ext[kCMFormatDescriptionExtension_FullRangeVideo as String] as? Bool, true)
        let audio = try await audioTracks[0].load(.formatDescriptions)[0]
        let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(audio)!.pointee
        XCTAssertEqual(asbd.mFormatID, kAudioFormatMPEG4AAC)
        XCTAssertEqual(asbd.mSampleRate, 48_000)
        XCTAssertEqual(asbd.mChannelsPerFrame, 2)

        // The snapshot beside the file reopens as a project.
        let snapshot = URL(fileURLWithPath: out.path + ".tandem")
        let (saved, _) = try ProjectFile.load(from: snapshot)
        XCTAssertEqual(saved.media[0].path, media.folder.appendingPathComponent("av.mov").standardizedFileURL.path)
        XCTAssertEqual(saved.metadata["export.preset"], "Test")
        XCTAssertTrue(saved.metadata["export.loudness"]?.hasSuffix("dBTP") ?? false)
        XCTAssertEqual(saved.videoTracks[0].clips, project.videoTracks[0].clips)

        // Colours come through: the frame is the source's blue-ish grey.
        let frame = Bitmap(try await AVAssetImageGenerator(asset: asset).image(at: CMTime(value: 1, timescale: 1)).image)
        assertColor(frame[160, 90], [51, 102, 204], tolerance: 8)
    }

    func testFlashAndBeepStayInSync() async throws {
        let media = try TestMedia()
        // A white flash at 1.5 s (frames 45 to 47) and a 1 kHz beep at the
        // same moment, in one file like a camera recording.
        try await media.movie("sync.mov", seconds: 3, draw: { i, c in
            let on = (45...47).contains(i)
            TestMedia.fill(c, on ? 1 : 0, on ? 1 : 0, on ? 1 : 0)
        }, sound: { i in
            (72_000..<74_400).contains(i) ? Float(0.25 * sin(2 * Double.pi * 1000 * Double(i) / 48_000)) : 0
        })
        let item = media.item("med_s", "sync.mov", seconds: 3, audio: true)
        // Placed 0.2 s in, from 0.5 s into the file: the flash lands at 1.2 s.
        let picture = Clip(id: "clip_v", content: .media(mediaID: "med_s"), start: t(0.2), duration: t(2.3), sourceStart: t(0.5), linkGroup: "lnk_1")
        let sound = Clip(id: "clip_a", content: .media(mediaID: "med_s"), start: t(0.2), duration: t(2.3), sourceStart: t(0.5), linkGroup: "lnk_1")
        let project = smallProject(video: [Track(kind: .video, name: "V1", clips: [picture])], audio: [Track(kind: .audio, name: "A1", clips: [sound])], media: [item])
        let out = media.folder.appendingPathComponent("sync.mp4")
        _ = try await Exporter(context: RenderContext(project: project, folder: media.projectFolder), preset: preset(), output: out).run()

        let flash = try await firstBrightFrame(out)
        let samples = try await decodeAudio(out)
        let beepIndex = stride(from: 0, to: samples.count, by: 2).first { abs(samples[$0]) > 0.05 }
        let flashTime = try XCTUnwrap(flash)
        let beepTime = Double(try XCTUnwrap(beepIndex) / 2) / 48_000
        XCTAssertEqual(flashTime, 1.2, accuracy: 0.034)
        XCTAssertEqual(beepTime, 1.2, accuracy: 0.034)
        XCTAssertLessThan(abs(flashTime - beepTime), 1.0 / 30)
    }

    func testLoudnessIsMasteredToTheTarget() async throws {
        let media = try TestMedia()
        // A quiet tone at -30 dBFS with loud clicks: +16 dB of gain brings it
        // to -14 LUFS, and the limiter has to catch the clicks.
        try await media.movie("quiet.mov", seconds: 2.5, draw: { TestMedia.fill($1, 0, 0, 0) }, sound: { i in
            if i % 12_000 == 6_000 { return 0.9 }
            return Float(pow(10, -30.0 / 20) * sin(2 * Double.pi * 1000 * Double(i) / 48_000))
        })
        let item = media.item("med_q", "quiet.mov", seconds: 2.5, audio: true)
        let sound = Clip(id: "clip_a", content: .media(mediaID: "med_q"), start: .zero, duration: t(2.5))
        let project = smallProject(video: [], audio: [Track(kind: .audio, name: "A1", clips: [sound])], media: [item])
        let out = media.folder.appendingPathComponent("loud.m4v")
        let result = try await Exporter(context: RenderContext(project: project, folder: media.projectFolder), preset: preset(), output: out).run()

        let reported = try XCTUnwrap(result.integratedLUFS)
        XCTAssertEqual(reported, -14, accuracy: 0.5)
        XCTAssertLessThanOrEqual(try XCTUnwrap(result.truePeakDBTP), -1 + 0.05)
        var meter = LoudnessMeter(sampleRate: 48_000, channels: 2)
        meter.process(interleaved: try await decodeAudio(out))
        XCTAssertEqual(meter.integrated, -14, accuracy: 0.5)
        XCTAssertLessThanOrEqual(meter.truePeak, -1)
    }

    /// The preset says -14, the project -16: the export masters to the
    /// project's (mikecann/tandem#3).
    func testTheMasterFollowsTheProjectsLoudnessTarget() async throws {
        let media = try TestMedia()
        try await media.movie("quiet.mov", seconds: 2.5, draw: { TestMedia.fill($1, 0, 0, 0) }, sound: { i in
            Float(pow(10, -30.0 / 20) * sin(2 * Double.pi * 1000 * Double(i) / 48_000))
        })
        let item = media.item("med_q", "quiet.mov", seconds: 2.5, audio: true)
        let sound = Clip(id: "clip_a", content: .media(mediaID: "med_q"), start: .zero, duration: t(2.5))
        var project = smallProject(video: [], audio: [Track(kind: .audio, name: "A1", clips: [sound])], media: [item])
        project.settings.loudnessTarget = -16
        let out = media.folder.appendingPathComponent("sixteen.m4v")
        let result = try await Exporter(context: RenderContext(project: project, folder: media.projectFolder), preset: preset(loudness: -14), output: out).run()
        XCTAssertEqual(try XCTUnwrap(result.integratedLUFS), -16, accuracy: 0.5)
        var meter = LoudnessMeter(sampleRate: 48_000, channels: 2)
        meter.process(interleaved: try await decodeAudio(out))
        XCTAssertEqual(meter.integrated, -16, accuracy: 0.5)
    }

    /// AAC overshoots the limited mix by a tenth of a dB or more, which put
    /// finished files over -1 dBTP when measured with ffmpeg. The limiter
    /// aims under the ceiling by enough that the file itself stays under.
    func testTheAACFileStaysUnderTheCeiling() async throws {
        let media = try TestMedia()
        var seed: UInt64 = 7
        func noise() -> Double {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let u = max(Double(seed >> 11) / Double(1 << 53), 1e-12)
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return sqrt(-2 * log(u)) * cos(2 * .pi * Double(seed >> 11) / Double(1 << 53))
        }
        // Bright snare-like hits ten times a second over a tone: every hit
        // reaches the limiter, and AAC at the presets' 320 kbps put this
        // file at -0.73 dBTP before the margin.
        var previous = 0.0
        let samples = (0..<(6 * 48_000)).map { i -> Float in
            let beat = i % 4_800
            let white = noise()
            let bright = white - 0.5 * previous
            previous = white
            let hit = exp(-Double(beat) / 900) * (0.5 * sin(2 * .pi * 180 * Double(beat) / 48_000) + 0.35 * bright)
            return Float(hit + 0.12 * sin(2 * .pi * 330 * Double(i) / 48_000))
        }
        try await media.movie("hits.mov", seconds: 6, draw: { TestMedia.fill($1, 0, 0, 0) }, sound: { samples[$0] })
        let item = media.item("med_h", "hits.mov", seconds: 6, audio: true)
        let sound = Clip(id: "clip_a", content: .media(mediaID: "med_h"), start: .zero, duration: t(6))
        let project = smallProject(video: [], audio: [Track(kind: .audio, name: "A1", clips: [sound])], media: [item])
        let out = media.folder.appendingPathComponent("hits.mp4")
        var loud = preset()
        loud.audioBitrate = ExportPreset.youtube1080.audioBitrate
        let result = try await Exporter(context: RenderContext(project: project, folder: media.projectFolder), preset: loud, output: out).run()
        var meter = LoudnessMeter(sampleRate: 48_000, channels: 2)
        meter.process(interleaved: try await decodeAudio(out))
        XCTAssertLessThanOrEqual(meter.truePeak, -1, "the file peaks at \(meter.truePeak) dBTP, the mix before AAC at \(result.truePeakDBTP ?? 0)")
        XCTAssertGreaterThan(meter.truePeak, -2, "still close to the ceiling, not squashed")
        // So much of it is limited that the loudness falls a little short.
        XCTAssertEqual(meter.integrated, -14, accuracy: 0.5)
    }

    /// Dominant frequency by counting zero crossings on the left channel.
    func frequency(_ samples: [Float], from start: Int, frames: Int) -> Double {
        var crossings = 0
        for i in stride(from: start * 2 + 2, to: (start + frames) * 2, by: 2) where (samples[i - 2] < 0) != (samples[i] < 0) {
            crossings += 1
        }
        return Double(crossings) / 2 / (Double(frames) / 48_000)
    }

    func tone(_ hz: Double, _ level: Double = 0.2) -> (Int) -> Float {
        { i in Float(level * sin(2 * Double.pi * hz * Double(i) / 48_000)) }
    }

    func testSpeedChangesKeepTheirPitch() async throws {
        let media = try TestMedia()
        try await media.movie("tone.mov", seconds: 4, draw: { TestMedia.fill($1, 0, 0, 0) }, sound: tone(440))
        let item = media.item("med_t", "tone.mov", seconds: 4, audio: true)
        let fast = Clip(id: "clip_a", content: .media(mediaID: "med_t"), start: .zero, duration: t(1.5), speed: 2)
        let project = smallProject(video: [], audio: [Track(kind: .audio, name: "A1", clips: [fast])], media: [item])
        let out = media.folder.appendingPathComponent("fast.mp4")
        _ = try await Exporter(context: RenderContext(project: project, folder: media.projectFolder), preset: preset(loudness: nil), output: out).run()
        let samples = try await decodeAudio(out)
        XCTAssertEqual(frequency(samples, from: 12_000, frames: 48_000), 440, accuracy: 15)
    }

    func testVoiceIsolationUsesTheIsolatedFile() async throws {
        let media = try TestMedia()
        // The "original" is a 440 Hz tone, the "isolated voice" 880 Hz.
        try await media.movie("take.mov", seconds: 2, draw: { TestMedia.fill($1, 0, 0, 0) }, sound: tone(440))
        let voice = try await media.movie("voice.mov", seconds: 2, draw: { TestMedia.fill($1, 0, 0, 0) }, sound: tone(880))
        let item = media.item("med_take", "take.mov", seconds: 2, audio: true)
        var clip = Clip(id: "clip_v", content: .media(mediaID: "med_take"), start: .zero, duration: t(2))
        clip.audio = AudioProperties(voiceIsolation: 1)
        let project = smallProject(video: [], audio: [Track(kind: .audio, name: "Voice", clips: [clip])], media: [item])
        let assets = FakeAssets()
        assets.voices["med_take"] = voice
        let out = media.folder.appendingPathComponent("isolated.mp4")
        _ = try await Exporter(context: RenderContext(project: project, folder: media.projectFolder, assets: assets), preset: preset(loudness: nil), output: out).run()
        let samples = try await decodeAudio(out)
        XCTAssertEqual(frequency(samples, from: 12_000, frames: 48_000), 880, accuracy: 15)
    }

    func testRangeExport() async throws {
        let media = try TestMedia()
        try await media.movie("index.mov", seconds: 3, draw: { TestMedia.drawIndex($0, $1) })
        let clip = Clip(id: "clip_i", content: .media(mediaID: "med_i"), start: .zero, duration: t(3))
        let project = smallProject(video: [Track(kind: .video, name: "V1", clips: [clip])], media: [media.item("med_i", "index.mov", seconds: 3)])
        let out = media.folder.appendingPathComponent("range.mp4")
        let result = try await Exporter(
            context: RenderContext(project: project, folder: media.projectFolder),
            preset: preset(range: TimeRange(start: t(0.5), duration: t(1))),
            output: out
        ).run()
        XCTAssertEqual(result.duration, t(1))
        let fileDuration = try await duration(out)
        XCTAssertEqual(fileDuration, 1, accuracy: 0.05)
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: out))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let first = Bitmap(try await generator.image(at: .zero).image)
        XCTAssertEqual(TestMedia.readIndex(first, in: CGRect(x: 0, y: 0, width: 320, height: 180)), 15)
    }

    /// The indexes drawn on every picture in an exported file, in order.
    func fileIndexes(_ url: URL) async throws -> [Int] {
        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .video)[0]
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var indexes: [Int] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
            indexes.append(TestMedia.readIndex(Bitmap(CIImage(cvPixelBuffer: pixels), size: CGSize(width: 320, height: 180)), in: CGRect(x: 0, y: 0, width: 320, height: 180)))
        }
        return indexes
    }

    /// The pictures in an export of part of the timeline are the project's
    /// frames, the ones the privacy check reads. At 2x a 30 fps project's
    /// frames show the file's even frames; read from 1.53 s, between two of
    /// them, an export showed odd ones (91, 93, ...) that the privacy check
    /// never read. Its sound still starts at 1.53 s, as asked.
    func testAPartExportStartingBetweenFramesShowsTheProjectsFrames() async throws {
        let media = try TestMedia()
        try await media.movie("index.mov", seconds: 8, draw: { TestMedia.drawIndex($0 % 256, $1) })
        let clip = Clip(id: "clip_i", content: .media(mediaID: "med_i"), start: .zero, duration: t(3), speed: 2)
        let project = smallProject(video: [Track(kind: .video, name: "V1", clips: [clip])], media: [media.item("med_i", "index.mov", seconds: 8)])
        let out = media.folder.appendingPathComponent("part.mp4")
        let result = try await Exporter(
            context: RenderContext(project: project, folder: media.projectFolder),
            preset: preset(loudness: nil, range: TimeRange(start: t(1.53), end: t(2))),
            output: out
        ).run()
        XCTAssertEqual(result.duration, t(2) - t(1.53), "the range as asked")
        let indexes = try await fileIndexes(out)
        XCTAssertEqual(indexes, Array(stride(from: 90, to: 120, by: 2)), "frames 45 to 59 of the project, from the one showing at 1.53 s")
    }

    /// A frame the privacy check doesn't read isn't in an export's file at
    /// all, not even trimmed off by its edit list. At 29.97 fps frame 30
    /// starts at 1.001 s; in a timeline ending at 1.0017083 s the file
    /// rounds it onto the end, so the check stops before it. Exported from
    /// frame 24 (0.8008 s), the file's own clock rounds the two apart and
    /// kept it, or kept its sample in the file.
    func testAPartExportHoldsNoFrameThePrivacyCheckSkips() async throws {
        let media = try TestMedia()
        try await media.movie("ntsc.mov", seconds: 2, ntsc: true, draw: { TestMedia.drawIndex($0 % 256, $1) })
        let ntsc = FrameRate(30000, 1001)
        let end = Time.frames(30, at: ntsc) + Time(flicks: Time.flicksPerSample48k * 34)
        let clip = Clip(id: "clip_i", content: .media(mediaID: "med_i"), start: .zero, duration: end)
        var project = smallProject(video: [Track(kind: .video, name: "V1", clips: [clip])], media: [media.item("med_i", "ntsc.mov", seconds: 2)])
        project.settings.frameRate = ntsc
        XCTAssertEqual(FrameRenderer.lastFrameStart(before: end, rate: ntsc), Time.frames(29, at: ntsc), "the checks stop at frame 29")
        let out = media.folder.appendingPathComponent("part.mov")
        _ = try await Exporter(
            context: RenderContext(project: project, folder: media.projectFolder),
            preset: preset(loudness: nil, range: TimeRange(start: Time.frames(24, at: ntsc), end: end)),
            output: out
        ).run()
        let track = try await AVURLAsset(url: out).loadTracks(withMediaType: .video)[0]
        var samples = 0
        if let cursor = track.makeSampleCursorAtFirstSampleInDecodeOrder() {
            repeat { samples += 1 } while cursor.stepInDecodeOrder(byCount: 1) == 1
        }
        XCTAssertEqual(samples, 6, "frames 24 to 29")
        let indexes = try await fileIndexes(out)
        XCTAssertEqual(indexes, Array(24...29))
    }

    /// From under half a 600th of a second before a frame (1.033 s at 30
    /// fps, 0.33 ms before frame 31: a third of all times written to the
    /// millisecond), the frame showing at the start and the next one both
    /// landed on the file's first tick. Frame 31 goes in at the start.
    func testAPartExportStartingJustBeforeAFrameWritesIt() async throws {
        let media = try TestMedia()
        try await media.movie("index.mov", seconds: 3, draw: { TestMedia.drawIndex($0, $1) })
        let clip = Clip(id: "clip_i", content: .media(mediaID: "med_i"), start: .zero, duration: t(3))
        let project = smallProject(video: [Track(kind: .video, name: "V1", clips: [clip])], media: [media.item("med_i", "index.mov", seconds: 3)])
        let out = media.folder.appendingPathComponent("close.mp4")
        _ = try await Exporter(
            context: RenderContext(project: project, folder: media.projectFolder),
            preset: preset(loudness: nil, range: TimeRange(start: t(1.033), end: t(1.5))),
            output: out
        ).run()
        let indexes = try await fileIndexes(out)
        XCTAssertEqual(indexes, Array(31...44))
        // Every picture the file holds, on a time of its own.
        let times = try await sampleTimes(out)
        XCTAssertEqual(times.count, indexes.count, "\(times)")
        XCTAssertEqual(Set(times).count, times.count, "\(times)")
    }

    /// The presentation times of a file's video samples as stored, in its
    /// track's timescale, without decoding them.
    func sampleTimes(_ url: URL) async throws -> [CMTimeValue] {
        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .video)[0]
        let scale = try await track.load(.naturalTimeScale)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var times: [CMTimeValue] = []
        while let sample = output.copyNextSampleBuffer() {
            guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
            times.append(CMTimeConvertScale(CMSampleBufferGetPresentationTimeStamp(sample), timescale: scale, method: .roundHalfAwayFromZero).value)
        }
        return times.sorted()
    }

    /// A part export too short for a frame the file keeps is refused before
    /// anything is encoded. One that holds a single frame (a 25 fps
    /// timeline ending at 1.0408125 s, exported from 1.0395 s: one 600th
    /// long) writes the frame showing at its start, which the privacy check
    /// reads at 1.0 s.
    func testAPartExportTooShortForAFrameIsRefusedAndOneFrameLongWritesIt() async throws {
        let media = try TestMedia()
        try await media.movie("index.mov", seconds: 2, fps: 25, draw: { TestMedia.drawIndex($0, $1) })
        let end = t(1.0408125)
        let clip = Clip(id: "clip_i", content: .media(mediaID: "med_i"), start: .zero, duration: end)
        var project = smallProject(video: [Track(kind: .video, name: "V1", clips: [clip])], media: [media.item("med_i", "index.mov", seconds: 2)])
        project.settings.frameRate = .fps25
        let context = RenderContext(project: project, folder: media.projectFolder)
        do {
            _ = try await Exporter(context: context, preset: preset(loudness: nil, range: TimeRange(start: t(0.5), end: t(0.5005))), output: media.folder.appendingPathComponent("sliver.mp4")).run()
            XCTFail("a 0.5 ms export was written")
        } catch {
            XCTAssertTrue("\(error)".contains("too short to hold a frame"), "\(error)")
        }
        let out = media.folder.appendingPathComponent("one.mp4")
        _ = try await Exporter(context: context, preset: preset(loudness: nil, range: TimeRange(start: t(1.0395), end: end)), output: out).run()
        let indexes = try await fileIndexes(out)
        XCTAssertEqual(indexes, [25])
    }

    func testAlternateFormatAndSilentAudio() async throws {
        let media = try TestMedia()
        let title = Clip(id: "clip_t", content: .text(TextContent(text: "Short", preset: "label")), start: .zero, duration: t(1))
        var project = smallProject(video: [Track(kind: .video, name: "Text", clips: [title])], media: [])
        project.settings.alternateFormats = [OutputFormat(id: "portrait", name: "Short", width: 180, height: 320)]
        let out = media.folder.appendingPathComponent("short.mp4")
        let result = try await Exporter(context: RenderContext(project: project, folder: media.projectFolder), preset: preset(format: "portrait"), output: out).run()
        let asset = AVURLAsset(url: out)
        let video = try await asset.loadTracks(withMediaType: .video)[0]
        let size = try await video.load(.naturalSize)
        XCTAssertEqual(size, CGSize(width: 180, height: 320))
        // There's always a sound track, silent here.
        let samples = try await decodeAudio(out)
        XCTAssertGreaterThan(samples.count, 90_000)
        XCTAssertEqual(samples.map(abs).max() ?? 1, 0, accuracy: 1e-4)
        XCTAssertNil(result.integratedLUFS)
    }

    func testPresetSizeOverridesTheCanvas() async throws {
        let media = try TestMedia()
        try await media.movie("red.mov", seconds: 1, draw: { TestMedia.fill($1, 1, 0, 0) })
        let clip = Clip(id: "clip_s", content: .media(mediaID: "med_r"), start: .zero, duration: t(1))
        let project = smallProject(video: [Track(kind: .video, name: "V1", clips: [clip])], media: [media.item("med_r", "red.mov", seconds: 1)])
        let out = media.folder.appendingPathComponent("small.mp4")
        var small = preset(loudness: nil)
        small.width = 160
        small.height = 90
        _ = try await Exporter(context: RenderContext(project: project, folder: media.projectFolder), preset: small, output: out).run()
        let size = try await AVURLAsset(url: out).loadTracks(withMediaType: .video)[0].load(.naturalSize)
        XCTAssertEqual(size, CGSize(width: 160, height: 90))
    }

    /// A preset with a resolution class keeps the canvas's shape, and the
    /// short renders a canvas that's already 9:16 (docs/RENDER.md).
    func testPresetsKeepTheCanvasShape() async throws {
        let media = try TestMedia()
        try await media.movie("red.mov", seconds: 1, draw: { TestMedia.fill($1, 1, 0, 0) })
        let clip = Clip(id: "clip_s", content: .media(mediaID: "med_r"), start: .zero, duration: t(1))
        var portrait = smallProject(video: [Track(kind: .video, name: "V1", clips: [clip])], media: [media.item("med_r", "red.mov", seconds: 1)])
        portrait.settings.width = 180
        portrait.settings.height = 320
        let context = RenderContext(project: portrait, folder: media.projectFolder)
        func size(_ url: URL) async throws -> CGSize {
            try await AVURLAsset(url: url).loadTracks(withMediaType: .video)[0].load(.naturalSize)
        }

        let small = ExportPreset(name: "Small", resolution: 90, codec: .h264, videoBitrate: 1_000_000, loudnessTarget: nil, truePeakCeiling: nil)
        let smallOut = media.folder.appendingPathComponent("small.mp4")
        _ = try await Exporter(context: context, preset: small, output: smallOut).run()
        let smallSize = try await size(smallOut)
        XCTAssertEqual(smallSize, CGSize(width: 90, height: 160), "90 on the short side, still portrait")

        var short = small
        short.name = "Short"
        short.resolution = 180
        short.format = OutputFormat.portrait.id
        let shortOut = media.folder.appendingPathComponent("short.mp4")
        _ = try await Exporter(context: context, preset: short, output: shortOut).run()
        let shortSize = try await size(shortOut)
        XCTAssertEqual(shortSize, CGSize(width: 180, height: 320), "the 9:16 canvas is the short")

        // A landscape canvas without a portrait format has no short to render.
        var landscape = portrait
        landscape.settings.width = 320
        landscape.settings.height = 180
        let refused = Exporter(context: RenderContext(project: landscape, folder: media.projectFolder), preset: short, output: media.folder.appendingPathComponent("none.mp4"))
        do {
            _ = try await refused.run()
            XCTFail("a landscape project without a portrait format has no short")
        } catch {
            XCTAssertEqual(error as? ExportPlanError, .noPortrait(width: 320, height: 180))
        }
    }

    func testRefusesOutputsThatCouldDestroyWork() async throws {
        let media = try TestMedia()
        let source = try await media.movie("red.mov", seconds: 1, draw: { TestMedia.fill($1, 1, 0, 0) })
        let clip = Clip(id: "clip_s", content: .media(mediaID: "med_r"), start: .zero, duration: t(1))
        let project = smallProject(video: [Track(kind: .video, name: "V1", clips: [clip])], media: [media.item("med_r", "red.mov", seconds: 1)])
        let context = RenderContext(project: project, folder: media.projectFolder)
        var outputs = [source, media.folder.appendingPathComponent("Video")]
        // The same file spelled differently, on a volume that ignores case
        // (APFS's default): replacing it would delete the source.
        let shouted = media.folder.appendingPathComponent("RED.MOV")
        if FileManager.default.fileExists(atPath: shouted.path) { outputs.append(shouted) }
        for out in outputs {
            do {
                _ = try await Exporter(context: context, preset: preset(loudness: nil), output: out).run()
                XCTFail("expected \(out.lastPathComponent) to be refused")
            } catch {
                XCTAssertTrue("\(error)".contains("export"), "\(error)")
            }
        }
        // The source is untouched.
        let size = (try FileManager.default.attributesOfItem(atPath: source.path)[.size] as? Int) ?? 0
        XCTAssertGreaterThan(size, 1_000)
    }

    func testOnlyReplacesEarlierTandemExports() async throws {
        let media = try TestMedia()
        _ = try await media.movie("red.mov", seconds: 1, draw: { TestMedia.fill($1, 1, 0, 0) })
        let clip = Clip(id: "clip_s", content: .media(mediaID: "med_r"), start: .zero, duration: t(1))
        let project = smallProject(video: [Track(kind: .video, name: "V1", clips: [clip])], media: [media.item("med_r", "red.mov", seconds: 1)])
        let context = RenderContext(project: project, folder: media.projectFolder)
        // Someone else's render at the path: refused, and left alone.
        let foreign = media.folder.appendingPathComponent("Filmora render.mp4")
        try Data("not ours".utf8).write(to: foreign)
        do {
            _ = try await Exporter(context: context, preset: preset(loudness: nil), output: foreign).run()
            XCTFail("expected an existing file that isn't a Tandem export to be refused")
        } catch {
            XCTAssertTrue("\(error)".contains("isn't a Tandem export"), "\(error)")
        }
        XCTAssertEqual(try Data(contentsOf: foreign), Data("not ours".utf8))
        // Our own export, snapshot and all, can be replaced.
        let ours = media.folder.appendingPathComponent("review.mp4")
        _ = try await Exporter(context: context, preset: preset(loudness: nil), output: ours).run()
        _ = try await Exporter(context: context, preset: preset(loudness: nil), output: ours).run()
    }

    /// A re-export that doesn't finish (cancelled, failed, or its process
    /// killed) leaves the earlier export as it was: the new file is written
    /// hidden beside it and only takes its place once it's whole.
    func testAReExportThatDoesntFinishKeepsTheEarlierOne() async throws {
        let media = try TestMedia()
        _ = try await media.movie("red.mov", seconds: 2, draw: { TestMedia.fill($1, 1, 0, 0) })
        let clip = Clip(id: "clip_s", content: .media(mediaID: "med_r"), start: .zero, duration: t(2))
        let project = smallProject(video: [Track(kind: .video, name: "V1", clips: [clip])], media: [media.item("med_r", "red.mov", seconds: 2)])
        let context = RenderContext(project: project, folder: media.projectFolder)
        let out = media.folder.appendingPathComponent("final.mp4")
        _ = try await Exporter(context: context, preset: preset(loudness: nil), output: out).run()
        let before = try Data(contentsOf: out)

        for threshold in [0.01, 0.5, 0.9] {
            let exporter = Exporter(context: context, preset: preset(loudness: nil), output: out)
            do {
                _ = try await exporter.run { progress in
                    if progress > threshold { exporter.cancel() }
                }
                XCTFail("expected cancellation at \(threshold)")
            } catch {
                XCTAssertEqual(error as? RenderError, .cancelled, "at \(threshold)")
            }
            XCTAssertEqual(try? Data(contentsOf: out), before, "cancelling a re-export at \(threshold) lost the earlier export")
        }

        // Cancelled while it waited for the encoder (another export had it):
        // it deleted the earlier export before it saw the cancel.
        await EncoderLock.shared.acquire(priority: .export)
        let queued = Exporter(context: context, preset: preset(loudness: nil), output: out)
        let running = Task { try await queued.run() }
        let deadline = Date().addingTimeInterval(30)
        while await EncoderLock.shared.waitingCount == 0, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let waiting = await EncoderLock.shared.waitingCount
        XCTAssertEqual(waiting, 1, "the re-export never queued for the encoder, so this didn't test the wait")
        queued.cancel()
        await EncoderLock.shared.release()
        do {
            _ = try await running.value
            XCTFail("expected cancellation")
        } catch {
            XCTAssertEqual(error as? RenderError, .cancelled)
        }
        XCTAssertEqual(try? Data(contentsOf: out), before, "cancelling a re-export waiting for the encoder lost the earlier export")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: media.folder.path).filter { $0.contains(".partial") }
        XCTAssertEqual(leftovers, [], "the unfinished file is cleaned up")

        // Finished, it replaces the earlier one.
        let replacing = Exporter(context: context, preset: preset(codec: .hevc, loudness: nil), output: out)
        _ = try await replacing.run()
        XCTAssertNotEqual(try Data(contentsOf: out), before)
        XCTAssertTrue(FileManager.default.fileExists(atPath: out.path + ".tandem"))
    }

    func testCancellingStopsAndRemovesTheFile() async throws {
        let media = try TestMedia()
        try await media.movie("long.mov", seconds: 4, draw: { TestMedia.drawIndex($0, $1) }, sound: { i in (i / 6_000) % 2 == 0 ? 0.3 : 0.01 })
        let item = media.item("med_l", "long.mov", seconds: 4, audio: true)
        let clip = Clip(id: "clip_l", content: .media(mediaID: "med_l"), start: .zero, duration: t(4))
        let sound = Clip(id: "clip_s", content: .media(mediaID: "med_l"), start: .zero, duration: t(4))
        let project = smallProject(video: [Track(kind: .video, name: "V1", clips: [clip])], audio: [Track(kind: .audio, name: "A1", clips: [sound])], media: [item])
        let out = media.folder.appendingPathComponent("cancelled.mp4")
        // During the loudness pass, just after encoding starts, midway and
        // near the end.
        // The Export dialog's (user-initiated) and an agent's (utility, in
        // its own task).
        for qos in [DispatchQoS.QoSClass.userInitiated, .utility] {
            for threshold in [0.01, 0.12, 0.5, 0.9] {
                let loudness: Double? = threshold < 0.1 ? -14 : nil
                let exporter = Exporter(context: RenderContext(project: project, folder: media.projectFolder), preset: preset(loudness: loudness), output: out, qos: qos)
                do {
                    _ = try await exporter.run { progress in
                        if progress > threshold { exporter.cancel() }
                    }
                    XCTFail("expected cancellation at \(threshold), \(qos)")
                } catch {
                    XCTAssertEqual(error as? RenderError, .cancelled, "at \(threshold), \(qos)")
                }
                XCTAssertFalse(FileManager.default.fileExists(atPath: out.path), "at \(threshold), \(qos)")
            }
        }

        // An agent's export whose caller is cancelled (the request dropped).
        let dropped = Exporter(context: RenderContext(project: project, folder: media.projectFolder), preset: preset(loudness: -14), output: out, qos: .utility)
        let running = Task { try await dropped.run() }
        try await Task.sleep(nanoseconds: 200_000_000)
        running.cancel()
        do {
            _ = try await running.value
            XCTFail("expected cancellation")
        } catch {
            XCTAssertEqual(error as? RenderError, .cancelled)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: out.path))

        // Cancelled before it starts: nothing happens.
        let early = Exporter(context: RenderContext(project: project, folder: media.projectFolder), preset: preset(loudness: nil), output: out)
        early.cancel()
        do {
            _ = try await early.run()
            XCTFail("expected cancellation")
        } catch {
            XCTAssertEqual(error as? RenderError, .cancelled)
        }
    }

    /// A long export carries on when the Mac is left alone: it holds a
    /// PreventUserIdleSystemSleep assertion while it runs, so the Mac
    /// doesn't sleep partway through, though the display still can. It
    /// lets go when the export finishes, is cancelled or fails. The app's
    /// export queue and the CLI and API all export through `Exporter`.
    func testTheMacStaysAwakeWhileAnExportRuns() async throws {
        let media = try TestMedia()
        try await media.movie("red.mov", seconds: 3, draw: { TestMedia.fill($1, 1, 0, 0) }, sound: tone(440))
        let item = media.item("med_r", "red.mov", seconds: 3, audio: true)
        let clip = Clip(id: "clip_r", content: .media(mediaID: "med_r"), start: .zero, duration: t(3))
        let sound = Clip(id: "clip_s", content: .media(mediaID: "med_r"), start: .zero, duration: t(3))
        let project = smallProject(video: [Track(kind: .video, name: "V1", clips: [clip])], audio: [Track(kind: .audio, name: "A1", clips: [sound])], media: [item])
        let context = RenderContext(project: project, folder: media.projectFolder)
        XCTAssertFalse(HeldAssertions.held(kIOPMAssertionTypePreventUserIdleSystemSleep), "nothing held before")

        final class Seen: @unchecked Sendable {
            let lock = NSLock()
            var held: [Bool] = []
        }
        let seen = Seen()
        _ = try await Exporter(context: context, preset: preset(), output: media.folder.appendingPathComponent("awake.mp4")).run { _ in
            let held = HeldAssertions.held(kIOPMAssertionTypePreventUserIdleSystemSleep)
            seen.lock.withLock { seen.held.append(held) }
        }
        XCTAssertFalse(seen.held.isEmpty)
        XCTAssertTrue(seen.held.allSatisfy { $0 }, "held all the way through: \(seen.held)")
        XCTAssertFalse(HeldAssertions.held(kIOPMAssertionTypePreventUserIdleSystemSleep), "done, the Mac can sleep again")
        XCTAssertFalse(HeldAssertions.held(kIOPMAssertionTypePreventUserIdleDisplaySleep), "the display was free to sleep all along")

        let cancelled = Exporter(context: context, preset: preset(loudness: nil), output: media.folder.appendingPathComponent("cancelled.mp4"))
        do {
            _ = try await cancelled.run { progress in
                if progress > 0.3 { cancelled.cancel() }
            }
            XCTFail("expected cancellation")
        } catch {
            XCTAssertEqual(error as? RenderError, .cancelled)
        }
        XCTAssertFalse(HeldAssertions.held(kIOPMAssertionTypePreventUserIdleSystemSleep), "let go when cancelled")

        do {
            _ = try await Exporter(context: context, preset: preset(), output: media.folder.appendingPathComponent("red.mov")).run()
            XCTFail("the source can't be exported over")
        } catch {
            XCTAssertFalse(HeldAssertions.held(kIOPMAssertionTypePreventUserIdleSystemSleep), "let go when it fails")
        }
    }
}

/// The power assertions this process holds, as macOS sees them.
enum HeldAssertions {
    static func held(_ type: String) -> Bool {
        var assertions: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&assertions) == kIOReturnSuccess,
              let byProcess = assertions?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return false }
        let mine = byProcess[NSNumber(value: getpid())] ?? []
        return mine.contains { ($0[kIOPMAssertionTypeKey] as? String) == type }
    }
}
