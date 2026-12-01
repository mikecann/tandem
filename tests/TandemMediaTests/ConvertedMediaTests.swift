import AVFoundation
import TandemCore
import XCTest
@testable import TandemMedia

/// The first frame's pixel at (x, y), top-left origin, as BGRA read by
/// AVFoundation.
func firstFramePixel(_ url: URL, x: Int, y: Int) async throws -> (red: Int, green: Int, blue: Int, alpha: Int) {
    let asset = AVURLAsset(url: url)
    let tracks = try await asset.loadTracks(withMediaType: .video)
    let track = try XCTUnwrap(tracks.first)
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
    reader.add(output)
    reader.startReading()
    let sample = try XCTUnwrap(output.copyNextSampleBuffer(), "\(reader.error as Any)")
    reader.cancelReading()
    let buffer = try XCTUnwrap(CMSampleBufferGetImageBuffer(sample))
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
    let offset = y * CVPixelBufferGetBytesPerRow(buffer) + x * 4
    return (Int(base[offset + 2]), Int(base[offset + 1]), Int(base[offset]), Int(base[offset + 3]))
}

/// Stock stickers come as QuickTime Animation or PNG in a MOV, which macOS
/// can't decode. The probe notices, a `converted` analysis makes an HEVC
/// copy with the alpha kept, and the analyses that read the picture read
/// that copy.
final class ConvertedMediaTests: TempFolderTestCase {
    var folder: ProjectFolder { ProjectFolder(root: temp) }

    func analysis() -> MediaAnalysis {
        MediaAnalysis(folder: folder, encoderLock: EncoderLock())
    }

    func sticker(_ codec: String) async throws -> MediaItem {
        let url = file("stickers/\(codec).mov")
        try SyntheticMedia.writeUndecodableSticker(to: url, codec: codec)
        return try await MediaScanner.probe(url, folder: folder)
    }

    func testProbeFlagsCodecsMacOSCantDecode() async throws {
        let animation = try await sticker("qtrle")
        XCTAssertEqual(animation.undecodableCodec, "rle ")
        XCTAssertEqual(animation.undecodableCodecName, "QuickTime Animation")
        XCTAssertEqual(animation.kind, .video)
        XCTAssertTrue(animation.hasAlpha)
        XCTAssertEqual(animation.width, 96)
        XCTAssertEqual(animation.height, 64)
        XCTAssertEqual(animation.duration?.seconds ?? 0, 0.5, accuracy: 0.05)

        let png = try await sticker("png")
        XCTAssertEqual(png.undecodableCodec, "png ")
        XCTAssertEqual(png.undecodableCodecName, "PNG video")
        XCTAssertTrue(png.hasAlpha)

        // H.264 and ProRes 4444 play as they are.
        let camera = file("camera.mov")
        try await SyntheticMedia.writeMovie(to: camera, .init(duration: 0.5))
        let cameraItem = try await MediaScanner.probe(camera, folder: folder)
        XCTAssertNil(cameraItem.undecodableCodec)
        XCTAssertNil(cameraItem.undecodableCodecName)
        let prores = file("stickers/prores.mov")
        try XCTUnwrap(FFmpeg.locate()).run([
            "-y", "-v", "error", "-f", "lavfi", "-i", "color=c=red:s=96x64:d=0.5:r=30,format=rgba",
            "-c:v", "prores_ks", "-profile:v", "4444", "-pix_fmt", "yuva444p10le", prores.path
        ])
        let proresItem = try await MediaScanner.probe(prores, folder: folder)
        XCTAssertNil(proresItem.undecodableCodec)
        XCTAssertTrue(proresItem.hasAlpha)
    }

    func testTheFlagSurvivesJSONAndARescan() async throws {
        _ = try await sticker("qtrle")
        let first = try await MediaScanner.scan(folder, known: [])
        XCTAssertEqual(first.map(\.undecodableCodec), ["rle "])
        let decoded = try JSONDecoder().decode([MediaItem].self, from: JSONEncoder().encode(first))
        XCTAssertEqual(decoded, first)
        let again = try await MediaScanner.scan(folder, known: decoded)
        XCTAssertEqual(again, first)
    }

    func testARescanMarksStickersScannedBeforeTandemLooked() async throws {
        _ = try await sticker("qtrle")
        var scanned = try await MediaScanner.scan(folder, known: [])
        scanned[0].undecodableCodec = nil
        let again = try await MediaScanner.scan(folder, known: scanned)
        XCTAssertEqual(again.map(\.id), scanned.map(\.id))
        XCTAssertEqual(again.first?.undecodableCodec, "rle ")
    }

    func testPlayableVideoNeedsNoConversion() async throws {
        let url = file("camera.mov")
        try await SyntheticMedia.writeMovie(to: url, .init(duration: 0.5))
        let item = try await MediaScanner.probe(url, folder: folder)
        XCTAssertFalse(AnalysisKind.converted.applies(to: item))
        XCTAssertEqual(analysis().state(.converted, for: item), .notApplicable)
        XCTAssertNil(analysis().convertedURL(for: item))
        XCTAssertFalse(MediaAnalysis.defaultKinds(for: item).contains(.converted))
    }

    func testConvertedCopyIsHEVCWithAlphaAtTheSameTimes() async throws {
        for codec in ["qtrle", "png"] {
            let item = try await sticker(codec)
            let analysis = analysis()
            XCTAssertEqual(analysis.state(.converted, for: item), .missing, codec)
            let state = await analysis.waitFor(.converted, for: item)
            XCTAssertEqual(state, .ready, codec)
            let copy = try XCTUnwrap(analysis.convertedURL(for: item), codec)

            let asset = AVURLAsset(url: copy)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let track = try XCTUnwrap(tracks.first)
            let (decodable, formats, size) = try await track.load(.isDecodable, .formatDescriptions, .naturalSize)
            XCTAssertTrue(decodable, codec)
            XCTAssertEqual(formats.map(CMFormatDescriptionGetMediaSubType), [kCMVideoCodecType_HEVC], codec)
            XCTAssertTrue(formats.allSatisfy(MediaProbe.containsAlpha), codec)
            let tags = CMFormatDescriptionGetExtensions(formats[0]) as? [String: Any] ?? [:]
            XCTAssertEqual(tags[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String, kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2 as String, codec)
            XCTAssertEqual(tags[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String, kCMFormatDescriptionColorPrimaries_ITU_R_709_2 as String, codec)
            XCTAssertEqual(size, CGSize(width: 96, height: 64), codec)
            let audio = try await asset.loadTracks(withMediaType: .audio)
            XCTAssertTrue(audio.isEmpty, "the copy is video only; sound comes from the original")

            // Every frame at the original's time.
            let times = try await videoSampleTimes(copy).map(\.seconds)
            XCTAssertEqual(times.count, 15, codec)
            for (index, time) in times.enumerated() {
                XCTAssertEqual(time, Double(index) / 30, accuracy: 0.001, codec)
            }

            let opaque = try await firstFramePixel(copy, x: 16, y: 32)
            XCTAssertGreaterThan(opaque.alpha, 245, codec)
            XCTAssertGreaterThan(opaque.red, 235, codec)
            XCTAssertLessThan(opaque.green, 20, codec)
            // Straight alpha: the colour isn't darkened by it.
            let half = try await firstFramePixel(copy, x: 48, y: 32)
            XCTAssertEqual(Double(half.alpha), 128, accuracy: 8, codec)
            XCTAssertGreaterThan(half.red, 235, codec)
            let clear = try await firstFramePixel(copy, x: 80, y: 32)
            XCTAssertLessThan(clear.alpha, 8, codec)
        }
    }

    func testThumbnailsAreMadeFromTheConvertedCopy() async throws {
        let item = try await sticker("qtrle")
        let analysis = analysis()
        let state = await analysis.waitFor(.thumbnails, for: item)
        XCTAssertEqual(state, .ready)
        XCTAssertEqual(analysis.state(.converted, for: item), .ready)
        let thumbnails = try XCTUnwrap(analysis.thumbnails(for: item))
        XCTAssertFalse(thumbnails.strip.files.isEmpty)
    }

    func testABackgroundRequestConvertsFirstThenMakesTheThumbnails() async throws {
        let item = try await sticker("png")
        let analysis = analysis()
        analysis.requestDefaults(for: [item], usedOnTimeline: [])
        let deadline = Date().addingTimeInterval(60)
        while !analysis.isCached(.thumbnails, for: item), Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(analysis.isCached(.converted, for: item))
        XCTAssertTrue(analysis.isCached(.thumbnails, for: item))
    }

    func testWithoutFFmpegTheConversionFailsAndSaysWhy() async throws {
        let item = try await sticker("qtrle")
        let analysis = analysis()
        analysis.ffmpeg = nil
        let state = await analysis.waitFor(.converted, for: item)
        guard case .failed(let message) = state else { return XCTFail("\(state)") }
        XCTAssertTrue(message.contains("QuickTime Animation"), message)
        XCTAssertTrue(message.contains("ffmpeg"), message)
        XCTAssertNil(analysis.convertedURL(for: item))
        // The analyses that need the picture can't start either.
        let thumbnails = await analysis.waitFor(.thumbnails, for: item)
        XCTAssertEqual(thumbnails, state)
    }

    func testOpaqueVP9UsesDirectHEVCPlanWithoutProResIntermediate() {
        let input = URL(fileURLWithPath: "/tmp/te-m5ant0ec.mp4")
        let stream: [String: Any] = [
            "codec_name": "vp9",
            "codec_type": "video",
            "width": 3840,
            "height": 2160,
            "pix_fmt": "yuv420p",
            "color_range": "tv",
            "color_space": "bt709",
            "color_transfer": "bt709",
            "color_primaries": "bt709",
            "avg_frame_rate": "30/1",
            "duration": "2650.900000"
        ]
        let plan = HEVCTranscoder.plan(input: input, videoStream: stream, format: [:], includeAudio: false, alphaHint: false)

        XCTAssertFalse(plan.hasAlpha)
        XCTAssertEqual(plan.mode, .directHEVC)
        XCTAssertNil(plan.estimatedIntermediateBytes)
        XCTAssertTrue(plan.ffmpegArguments.contains("hevc_videotoolbox"))
        XCTAssertTrue(plan.ffmpegArguments.contains("hvc1"))
        XCTAssertTrue(plan.ffmpegArguments.contains("main"))
        XCTAssertTrue(plan.ffmpegArguments.contains("-copyts"))
        XCTAssertTrue(plan.ffmpegArguments.contains("-avoid_negative_ts"))
        XCTAssertTrue(plan.ffmpegArguments.contains("make_non_negative"))
        XCTAssertTrue(plan.ffmpegArguments.contains("-fps_mode"))
        XCTAssertTrue(plan.ffmpegArguments.contains("passthrough"))
        XCTAssertTrue(plan.ffmpegArguments.contains("-an"))
        XCTAssertFalse(plan.ffmpegArguments.contains("prores_ks"))
        XCTAssertFalse(plan.ffmpegArguments.contains("libvpx-vp9"))
        XCTAssertFalse(plan.ffmpegArguments.contains("yuv422p10le"))
        XCTAssertFalse(plan.ffmpegArguments.contains("yuva444p10le"))
    }

    func testOpaque10BitAV1UsesMain10DirectHEVCPlan() {
        let input = URL(fileURLWithPath: "/tmp/hdr-av1.mp4")
        let stream: [String: Any] = [
            "codec_name": "av1",
            "codec_type": "video",
            "width": 3840,
            "height": 2160,
            "pix_fmt": "yuv420p10le",
            "color_range": "tv",
            "color_space": "bt2020nc",
            "color_transfer": "smpte2084",
            "color_primaries": "bt2020",
            "avg_frame_rate": "30/1",
            "duration": "976.3"
        ]
        let plan = HEVCTranscoder.plan(input: input, videoStream: stream, format: [:], includeAudio: false, alphaHint: false)

        XCTAssertFalse(plan.hasAlpha)
        XCTAssertEqual(plan.mode, .directHEVC)
        XCTAssertNil(plan.estimatedIntermediateBytes)
        XCTAssertTrue(plan.ffmpegArguments.contains("hevc_videotoolbox"))
        XCTAssertTrue(plan.ffmpegArguments.contains("main10"))
        XCTAssertTrue(plan.ffmpegArguments.contains("p010le"))
        XCTAssertTrue(plan.ffmpegArguments.contains("bt2020nc"))
        XCTAssertTrue(plan.ffmpegArguments.contains("smpte2084"))
        XCTAssertFalse(plan.ffmpegArguments.contains("prores_ks"))
    }

    func testAlphaVideoUsesProResIntermediateWithSizeEstimateAndDiskGuard() throws {
        let input = URL(fileURLWithPath: "/tmp/giant-alpha.webm")
        let stream: [String: Any] = [
            "codec_name": "vp9",
            "codec_type": "video",
            "width": 3840,
            "height": 2160,
            "pix_fmt": "yuv420p",
            "avg_frame_rate": "30/1",
            "tags": ["alpha_mode": "1"]
        ]
        let format: [String: Any] = ["duration": "2650.9"]
        let plan = HEVCTranscoder.plan(input: input, videoStream: stream, format: format, includeAudio: false, alphaHint: nil)

        XCTAssertTrue(plan.hasAlpha)
        XCTAssertEqual(plan.mode, .proResIntermediate)
        XCTAssertTrue(plan.ffmpegArguments.contains("libvpx-vp9"))
        XCTAssertTrue(plan.ffmpegArguments.contains("prores_ks"))
        XCTAssertTrue(plan.ffmpegArguments.contains("4444"))
        let estimated = try XCTUnwrap(plan.estimatedIntermediateBytes)
        XCTAssertGreaterThan(estimated, 500_000_000_000, "44 min of 4K ProRes 4444 with alpha needs hundreds of GB")

        // 65 GB free must be rejected before starting ffmpeg.
        XCTAssertThrowsError(try HEVCTranscoder.checkDiskSpace(estimatedBytes: estimated, availableBytes: 65_000_000_000, fileName: input.lastPathComponent)) { error in
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("giant-alpha.webm"), message)
            XCTAssertTrue(message.lowercased().contains("disk space") || message.lowercased().contains("free"), message)
        }
        // Plenty of free space passes.
        XCTAssertNoThrow(try HEVCTranscoder.checkDiskSpace(estimatedBytes: 50_000_000, availableBytes: 20_000_000_000, fileName: "sticker.webm"))
    }

    func testOpaqueVP9TranscodeProducesDecodableHEVCWithoutProResIntermediate() async throws {
        guard let ffmpeg = FFmpeg.locate() else { throw XCTSkip("ffmpeg isn't installed") }
        let source = file("source/opaque-vp9.mp4")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        let picture = "color=c=black:s=96x64:d=0.5:r=30,format=rgba,"
            + "geq=r='if(lt(X,48),255,192)':g='if(lt(X,48),0,64)':b='if(lt(X,48),0,32)':a='255'"
        try ffmpeg.run([
            "-y", "-v", "error",
            "-f", "lavfi", "-i", "\(picture),scale=out_color_matrix=bt709:out_range=tv,format=yuv420p,setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=tv",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=0.5:sample_rate=48000",
            "-c:v", "libvpx-vp9", "-pix_fmt", "yuv420p", "-c:a", "libopus", source.path
        ])
        let item = try await MediaScanner.probe(source, folder: folder)
        XCTAssertEqual(item.undecodableCodec, "vp09")
        XCTAssertEqual(item.undecodableCodecName, "VP9")
        XCTAssertFalse(item.hasAlpha)

        let analysis = analysis()
        let state = await analysis.waitFor(.converted, for: item)
        XCTAssertEqual(state, .ready)
        let copy = try XCTUnwrap(analysis.convertedURL(for: item))

        let asset = AVURLAsset(url: copy)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let (decodable, formats, size) = try await track.load(.isDecodable, .formatDescriptions, .naturalSize)
        XCTAssertTrue(decodable)
        XCTAssertEqual(formats.map(CMFormatDescriptionGetMediaSubType), [kCMVideoCodecType_HEVC])
        XCTAssertFalse(formats.contains(where: MediaProbe.containsAlpha))
        XCTAssertEqual(size, CGSize(width: 96, height: 64))
        let tags = CMFormatDescriptionGetExtensions(formats[0]) as? [String: Any] ?? [:]
        XCTAssertEqual(tags[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String, kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2 as String)
        XCTAssertEqual(tags[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String, kCMFormatDescriptionColorPrimaries_ITU_R_709_2 as String)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertTrue(audio.isEmpty, "the converted cache copy is video only")

        let times = try await videoSampleTimes(copy).map(\.seconds)
        XCTAssertEqual(times.count, 15)
        for (index, time) in times.enumerated() {
            XCTAssertEqual(time, Double(index) / 30, accuracy: 0.002)
        }

        let left = try await firstFramePixel(copy, x: 24, y: 32)
        let right = try await firstFramePixel(copy, x: 72, y: 32)
        XCTAssertTrue(zip([left.red, left.green, left.blue], [255, 0, 0]).allSatisfy { abs($0 - $1) <= 6 }, "left: \(left)")
        XCTAssertTrue(zip([right.red, right.green, right.blue], [192, 64, 32]).allSatisfy { abs($0 - $1) <= 6 }, "right: \(right)")

        // No leftover .tmp-* staging folders or intermediate files.
        let convertedParent = folder.cacheFolder.appendingPathComponent("converted")
        let entries = try FileManager.default.contentsOfDirectory(atPath: convertedParent.path)
        XCTAssertFalse(entries.contains { $0.hasPrefix(".tmp-") }, "leftover staging folders: \(entries)")
    }

    func testCancellingConversionKillsFFmpegAndRemovesStagingFolder() async throws {
        // Fake ffmpeg that creates a partial output file and then hangs until killed.
        let script = file("bin/fake-ffmpeg")
        try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
        let body = """
        #!/bin/sh
        out=""
        for arg in "$@"; do out="$arg"; done
        printf "partial" > "$out"
        exec /bin/sleep 30
        """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let source = file("source/hang.mp4")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("stub".utf8).write(to: source)
        let item = MediaItem(
            id: "med_hang", path: "source/hang.mp4", kind: .video, role: .broll,
            duration: Time(seconds: 10), width: 1920, height: 1080, hasVideo: true, hasAlpha: false, undecodableCodec: "vp09"
        )

        let analysis = analysis()
        analysis.ffmpeg = FFmpeg(url: script)
        let jobID = try XCTUnwrap(analysis.submit(.converted, for: item, priority: .interactive))

        // Wait until the fake ffmpeg has written its partial file inside `.tmp-*`.
        let convertedDir = folder.cacheFolder.appendingPathComponent("converted")
        let deadline = Date().addingTimeInterval(5)
        var sawStaging = false
        while Date() < deadline {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: convertedDir.path)) ?? []
            if let tmp = names.first(where: { $0.hasPrefix(".tmp-") }),
               FileManager.default.fileExists(atPath: convertedDir.appendingPathComponent(tmp).appendingPathComponent("video.mov").path) {
                sawStaging = true
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(sawStaging, "expected fake ffmpeg to create partial file in .tmp-* staging folder")

        let cancelStart = Date()
        analysis.cancel(jobID: jobID)
        let finalStatus = await analysis.scheduler.wait(for: jobID)
        XCTAssertEqual(finalStatus?.state, .cancelled)
        XCTAssertLessThan(Date().timeIntervalSince(cancelStart), 5, "cancellation should terminate ffmpeg promptly")

        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: convertedDir.path)) ?? []
        XCTAssertFalse(remaining.contains { $0.hasPrefix(".tmp-") }, "cancelled job left staging folder behind: \(remaining)")
    }

    func testRuntimeDiskSpaceGuardAbortsFFmpegWhenFreeSpaceDrops() async throws {
        let script = file("bin/slow-ffmpeg")
        try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\nexec /bin/sleep 30\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let fakeFFmpeg = FFmpeg(url: script)
        let probePath = file("intermediate.mov")
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var calls = 0
            func next() -> Int {
                lock.withLock {
                    calls += 1
                    return calls
                }
            }
        }
        let counter = Counter()
        let start = Date()
        do {
            try await HEVCTranscoder.runWithDiskSpaceGuard(
                monitoring: probePath,
                fileName: "unknown-duration.webm",
                minimumFreeBytes: 2 * 1024 * 1024 * 1024,
                pollIntervalNanoseconds: 30_000_000,
                availableSpace: { _ in
                    counter.next() <= 2 ? 10 * 1024 * 1024 * 1024 : 500 * 1024 * 1024
                }
            ) {
                try await fakeFFmpeg.run([], qos: .utility)
            }
            XCTFail("expected runtime disk space guard to abort ffmpeg")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("unknown-duration.webm"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.lowercased().contains("free disk space"), error.localizedDescription)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5, "guard should terminate ffmpeg promptly when free space drops")
    }

    func testCancellingDuringFFprobeKillsProbeAndRemovesStagingFolder() async throws {
        let bin = file("probe-bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let marker = file("ffprobe-started")
        let fakeFFmpeg = bin.appendingPathComponent("ffmpeg")
        let fakeFFprobe = bin.appendingPathComponent("ffprobe")
        try "#!/bin/sh\nexit 0\n".write(to: fakeFFmpeg, atomically: true, encoding: .utf8)
        try "#!/bin/sh\nprintf started > \"\(marker.path)\"\nexec /bin/sleep 30\n".write(to: fakeFFprobe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeFFmpeg.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeFFprobe.path)

        let source = file("source/probe-hang.mp4")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("stub".utf8).write(to: source)
        let item = MediaItem(
            id: "med_probe_hang", path: "source/probe-hang.mp4", kind: .video, role: .broll,
            duration: Time(seconds: 10), width: 1920, height: 1080, hasVideo: true, hasAlpha: false, undecodableCodec: "vp09"
        )

        let analysis = analysis()
        analysis.ffmpeg = FFmpeg(url: fakeFFmpeg)
        let jobID = try XCTUnwrap(analysis.submit(.converted, for: item, priority: .interactive))

        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, !FileManager.default.fileExists(atPath: marker.path) {
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), "expected fake ffprobe to start")

        let cancelStart = Date()
        analysis.cancel(jobID: jobID)
        let finalStatus = await analysis.scheduler.wait(for: jobID)
        XCTAssertEqual(finalStatus?.state, .cancelled)
        XCTAssertLessThan(Date().timeIntervalSince(cancelStart), 5, "cancellation should interrupt ffprobe promptly")

        let convertedDir = folder.cacheFolder.appendingPathComponent("converted")
        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: convertedDir.path)) ?? []
        XCTAssertFalse(remaining.contains { $0.hasPrefix(".tmp-") }, "cancelled probe left staging folder behind: \(remaining)")
    }

    func testOpaqueVP9WithNonZeroStartTimePreservesSourceTimestamps() async throws {
        guard let ffmpeg = FFmpeg.locate() else { throw XCTSkip("ffmpeg isn't installed") }
        let source = file("source/late-start-vp9.mp4")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Audio starts at 0.725s while picture starts at 0.767s; the converted
        // video copy must keep picture near 0.767s so it stays aligned with the
        // original file's audio track instead of rebasing to ~0.042s.
        try ffmpeg.run([
            "-y", "-v", "error",
            "-f", "lavfi", "-i", "color=c=red:s=64x64:r=30:d=0.5",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=0.5",
            "-vf", "setpts=PTS+0.767/TB",
            "-af", "asetpts=PTS+0.725/TB",
            "-c:v", "libvpx-vp9", "-pix_fmt", "yuv420p", "-c:a", "libopus",
            "-copyts", source.path
        ])

        let item = try await MediaScanner.probe(source, folder: folder)
        XCTAssertEqual(item.undecodableCodec, "vp09")

        let analysis = analysis()
        let state = await analysis.waitFor(.converted, for: item)
        XCTAssertEqual(state, .ready)
        let copy = try XCTUnwrap(analysis.convertedURL(for: item))

        // FrameTimes applies the QuickTime edit list, matching what AVAssetReader
        // and CompositionAssembler present when pairing video with original audio.
        let readTimes = await FrameTimes.read(copy)
        let times = try XCTUnwrap(readTimes)
        let first = try XCTUnwrap(times.first).seconds
        XCTAssertEqual(first, 0.766, accuracy: 0.05, "converted copy rebased late-starting video timestamps: \(first)")
    }
}
