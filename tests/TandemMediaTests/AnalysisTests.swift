import AVFoundation
import TandemCore
import XCTest
@testable import TandemMedia

/// Presentation times of every sample in a movie's first video track.
func videoSampleTimes(_ url: URL) async throws -> [CMTime] {
    let asset = AVURLAsset(url: url)
    let tracks = try await asset.loadTracks(withMediaType: .video)
    let track = try XCTUnwrap(tracks.first)
    let cursor = try XCTUnwrap(track.makeSampleCursorAtFirstSampleInDecodeOrder())
    var times: [CMTime] = []
    repeat { times.append(cursor.presentationTimeStamp) } while cursor.stepInDecodeOrder(byCount: 1) == 1
    return times.sorted { CMTimeCompare($0, $1) < 0 }
}

/// Average luma and chroma of a movie's first frame, 0...255, read as full range.
func firstFrameAverages(_ url: URL) async throws -> (luma: Double, chroma: Double) {
    let asset = AVURLAsset(url: url)
    let tracks = try await asset.loadTracks(withMediaType: .video)
    let track = try XCTUnwrap(tracks.first)
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange])
    reader.add(output)
    reader.startReading()
    let sample = try XCTUnwrap(output.copyNextSampleBuffer())
    let buffer = try XCTUnwrap(CMSampleBufferGetImageBuffer(sample))
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
    let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
    var total = 0
    for y in 0..<CVPixelBufferGetHeightOfPlane(buffer, 0) {
        for x in 0..<CVPixelBufferGetWidthOfPlane(buffer, 0) { total += Int(base[y * stride + x]) }
    }
    let chromaBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt8.self)
    let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
    var chroma = 0
    for y in 0..<CVPixelBufferGetHeightOfPlane(buffer, 1) {
        for x in 0..<(CVPixelBufferGetWidthOfPlane(buffer, 1) * 2) { chroma += Int(chromaBase[y * chromaStride + x]) }
    }
    return (
        Double(total) / Double(CVPixelBufferGetWidthOfPlane(buffer, 0) * CVPixelBufferGetHeightOfPlane(buffer, 0)),
        Double(chroma) / Double(CVPixelBufferGetWidthOfPlane(buffer, 1) * 2 * CVPixelBufferGetHeightOfPlane(buffer, 1))
    )
}

final class AnalysisTests: TempFolderTestCase {
    var folder: ProjectFolder { ProjectFolder(root: temp) }

    /// Mattes fall back to Vision here unless a test gives RVM a model:
    /// tests never download it.
    func analysis() -> MediaAnalysis {
        let analysis = MediaAnalysis(folder: folder, encoderLock: EncoderLock())
        analysis.rvmStore = RVMModelStore(folder: folder.root.appendingPathComponent("no-models", isDirectory: true), fileName: "model.mlmodel",
                                          remote: URL(string: "https://example.invalid/model.mlmodel")!, sha256: String(repeating: "0", count: 64),
                                          fetch: { _ in throw URLError(.notConnectedToInternet) })
        return analysis
    }

    func item(_ path: String) async throws -> MediaItem {
        try await MediaScanner.probe(file(path), folder: folder)
    }

    func testDefaultKindsFollowRolesAndSizes() {
        let camera = MediaItem(path: "source/a-camera.mov", kind: .video, role: .camera, width: 3840, height: 2160, hasVideo: true, hasAudio: true)
        XCTAssertEqual(MediaAnalysis.defaultKinds(for: camera), [.thumbnails, .waveform, .loudness, .proxy, .transcript, .isolatedVoice, .matte])
        let screen = MediaItem(path: "source/a-screen.mov", kind: .video, role: .screen, width: 3200, height: 1800, hasVideo: true, hasAudio: false)
        XCTAssertEqual(MediaAnalysis.defaultKinds(for: screen), [.thumbnails, .proxy])
        let broll = MediaItem(path: "broll/b.mp4", kind: .video, role: .broll, width: 1920, height: 1080, hasVideo: true, hasAudio: true)
        XCTAssertEqual(MediaAnalysis.defaultKinds(for: broll), [.thumbnails, .waveform, .loudness])
        let portrait = MediaItem(path: "p.mov", kind: .video, role: .other, width: 1080, height: 1920, hasVideo: true)
        XCTAssertEqual(MediaAnalysis.defaultKinds(for: portrait), [.thumbnails])
        let music = MediaItem(path: "music/bed.mp3", kind: .audio, role: .music, hasAudio: true)
        XCTAssertEqual(MediaAnalysis.defaultKinds(for: music), [.waveform, .loudness])
        let image = MediaItem(path: "graphics/logo.png", kind: .image, role: .graphic, width: 100, height: 100, hasVideo: true)
        XCTAssertEqual(MediaAnalysis.defaultKinds(for: image), [.thumbnails])
    }

    func testRequestDefaultsQueuesTimelineMediaFirst() async throws {
        try SyntheticMedia.writeAudioFile(to: file("music/bed.wav"), segments: [(1, 0.2)])
        try await SyntheticMedia.writeMovie(to: file("source/t-camera.mov"), .init(duration: 0.5))
        let bed = try await item("music/bed.wav")
        let camera = try await item("source/t-camera.mov")
        let analysis = analysis()
        // Hold everything in the queue so its order can be read.
        var limits = JobScheduler.Limits.standard
        limits.total = 0
        analysis.scheduler.limits = limits
        analysis.requestDefaults(for: [bed, camera], usedOnTimeline: [camera.id])
        let queued = analysis.jobs.map { "\($0.mediaID == camera.id ? "camera" : "bed") \($0.kind.rawValue)" }
        XCTAssertEqual(queued, [
            "camera waveform", "camera loudness", "camera thumbnails", "camera transcript", "camera isolatedVoice", "camera matte",
            "bed waveform", "bed loudness"
        ])
        XCTAssertEqual(analysis.state(.matte, for: camera), .queued)
        analysis.cancelAll()
        XCTAssertEqual(analysis.state(.matte, for: camera), .missing)
    }

    func testFittedSizesKeepAspectAndNeverUpscale() {
        XCTAssertTrue(fittedSize(width: 3840, height: 2160, maxWidth: 1920, maxHeight: 1080) == (1920, 1080))
        XCTAssertTrue(fittedSize(width: 3200, height: 1800, maxWidth: 1920, maxHeight: 1080) == (1920, 1080))
        XCTAssertTrue(fittedSize(width: 2160, height: 3840, maxWidth: 1920, maxHeight: 1080) == (1080, 1920))
        XCTAssertTrue(fittedSize(width: 4096, height: 1716, maxWidth: 1920, maxHeight: 1080) == (1920, 804))
        XCTAssertTrue(fittedSize(width: 640, height: 360, maxWidth: 1920, maxHeight: 1080) == (640, 360))
    }

    func testSettingsOnlyChangeTheKindsThatUseThem() {
        var settings = AnalysisSettings()
        let before = AnalysisKind.allCases.map { settings.canonical(for: $0) }
        settings.transcriptLocale = "en-AU"
        let after = AnalysisKind.allCases.map { settings.canonical(for: $0) }
        let changed = AnalysisKind.allCases.indices.filter { before[$0] != after[$0] }.map { AnalysisKind.allCases[$0] }
        XCTAssertEqual(changed, [.transcript])
    }

    func testProxyKeyFollowsItsKeyframesAndQuality() {
        let standard = AnalysisSettings()
        XCTAssertEqual(standard.canonical(for: .proxy), "{\"box\":\"1920x1080\",\"keyframes\":\"15\",\"quality\":\"0.78\"}")
        var intra = standard
        intra.proxyKeyFrameInterval = 1
        XCTAssertNotEqual(intra.canonical(for: .proxy), standard.canonical(for: .proxy))
        let changed = AnalysisKind.allCases.filter { intra.canonical(for: $0) != standard.canonical(for: $0) }
        XCTAssertEqual(changed, [.proxy])
        // Version 3 rebuilds the all-intra proxies whatever their settings.
        XCTAssertEqual(AnalysisKind.proxy.algorithmVersion, 3)
    }

    func testWaveformHasAPeakEveryHundredthOfASecond() async throws {
        try SyntheticMedia.writeAudioFile(to: file("music/tone.wav"), segments: [(1, 0), (1, 0.5)])
        let tone = try await item("music/tone.wav")
        let analysis = analysis()
        XCTAssertNil(analysis.waveform(for: tone))
        let state = await analysis.waitFor(.waveform, for: tone)
        XCTAssertEqual(state, .ready)

        let waveform = try XCTUnwrap(analysis.waveform(for: tone))
        XCTAssertEqual(waveform.samplesPerSecond, 100)
        XCTAssertEqual(waveform.peaks.count, 200)
        XCTAssertEqual(waveform.peaks[0..<100].max() ?? 1, 0, accuracy: 0.001)
        for peak in waveform.peaks[101..<200] { XCTAssertEqual(peak, 0.5, accuracy: 0.01) }

        let entry = try XCTUnwrap(analysis.cache.lookup(kind: .waveform, key: try XCTUnwrap(analysis.cacheKey(.waveform, for: tone))))
        XCTAssertEqual(try Data(contentsOf: entry.appendingPathComponent(WaveformJob.peaksFile)).count, 800)
    }

    func testWaveformDoesNotDriftAtRatesWithFractionalBuckets() async throws {
        // 22.05 kHz is 220.5 samples per bucket; a click at 18 s must land
        // in bucket 1800.
        try SyntheticMedia.writeAudioFile(to: file("old.wav"), segments: [(18, 0), (0.02, 0.8), (1.98, 0)], sampleRate: 22_050, channels: 1)
        let old = try await item("old.wav")
        let analysis = analysis()
        await analysis.waitFor(.waveform, for: old)
        let peaks = try XCTUnwrap(analysis.waveform(for: old)).peaks
        XCTAssertEqual(peaks.count, 2000)
        XCTAssertEqual(peaks.firstIndex { $0 > 0.5 }, 1800)
        XCTAssertEqual(peaks.lastIndex { $0 > 0.5 }, 1801)
    }

    func testLoudnessOfTheEBUReferenceTone() async throws {
        let amplitude = pow(10, -23.0 / 20)
        try SyntheticMedia.writeAudioFile(to: file("ref.wav"), segments: [(4, amplitude)])
        let reference = try await item("ref.wav")
        let analysis = analysis()
        await analysis.waitFor(.loudness, for: reference)
        let loudness = try XCTUnwrap(analysis.loudness(for: reference))
        XCTAssertEqual(loudness.integratedLUFS, -23, accuracy: 0.1)
        XCTAssertEqual(loudness.truePeakDBTP, -23, accuracy: 0.3)
    }

    func testSilenceStoresMinusInfinity() async throws {
        try SyntheticMedia.writeAudioFile(to: file("silence.wav"), segments: [(1, 0)])
        let silence = try await item("silence.wav")
        let analysis = analysis()
        await analysis.waitFor(.loudness, for: silence)
        XCTAssertEqual(analysis.loudness(for: silence)?.integratedLUFS, -.infinity)
    }

    func testThumbnailStripForAMovie() async throws {
        try await SyntheticMedia.writeMovie(to: file("broll/clip.mov"), .init(width: 640, height: 360, duration: 5, audio: nil))
        let clip = try await item("broll/clip.mov")
        let analysis = analysis()
        await analysis.waitFor(.thumbnails, for: clip)
        let (strip, folder) = try XCTUnwrap(analysis.thumbnails(for: clip))
        XCTAssertEqual(strip.interval, 2)
        XCTAssertEqual(strip.files.count, 3)
        XCTAssertEqual(strip.width, 320)
        XCTAssertEqual(strip.height, 180)
        for name in strip.files {
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(folder.appendingPathComponent(name) as CFURL, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(image.width, 320)
            XCTAssertEqual(image.height, 180)
        }
    }

    func testThumbnailForAnImage() async throws {
        try SyntheticMedia.writePNG(to: file("graphics/card.png"), width: 640, height: 480, alpha: true)
        let card = try await item("graphics/card.png")
        let analysis = analysis()
        await analysis.waitFor(.thumbnails, for: card)
        let (strip, _) = try XCTUnwrap(analysis.thumbnails(for: card))
        XCTAssertEqual(strip.files.count, 1)
        XCTAssertEqual(strip.width, 320)
        XCTAssertEqual(strip.height, 240)
    }

    func testProxyIsSmallerWithRegularKeyframesAndKeepsEveryTimestamp() async throws {
        // A variable frame rate "screen recording" bigger than 1080p.
        var times: [Double] = []
        var t = 0.0
        for i in 0..<24 {
            times.append(t)
            t += i % 6 == 5 ? 0.9 : 1.0 / 30
        }
        try await SyntheticMedia.writeMovie(to: file("source/demo-screen.mov"), .init(width: 2400, height: 1350, frameTimes: times))
        let screen = try await item("source/demo-screen.mov")
        XCTAssertTrue(screen.variableFrameRate)
        let analysis = analysis()
        let state = await analysis.waitFor(.proxy, for: screen)
        XCTAssertEqual(state, .ready)

        let proxy = try XCTUnwrap(analysis.proxyURL(for: screen))
        let asset = AVURLAsset(url: proxy)
        let tracks = try await asset.load(.tracks)
        XCTAssertEqual(tracks.map(\.mediaType), [.video], "video only")
        let (size, formats) = try await tracks[0].load(.naturalSize, .formatDescriptions)
        XCTAssertEqual(size, CGSize(width: 1920, height: 1080))
        XCTAssertEqual(formats.first.map(CMFormatDescriptionGetMediaSubType), kCMVideoCodecType_HEVC, "plain HEVC: the screen has no alpha")

        let sourceTimes = try await videoSampleTimes(file("source/demo-screen.mov"))
        let proxyTimes = try await videoSampleTimes(proxy)
        XCTAssertEqual(proxyTimes.count, sourceTimes.count)
        for (a, b) in zip(sourceTimes, proxyTimes) { XCTAssertEqual(CMTimeCompare(a, b), 0, "\(a.seconds) vs \(b.seconds)") }

        // A keyframe every `proxyKeyFrameInterval` frames, P-frames between,
        // decoded in the order they're shown.
        let interval = AnalysisSettings.standard.proxyKeyFrameInterval
        XCTAssertGreaterThan(interval, 1)
        let cursor = try XCTUnwrap(tracks[0].makeSampleCursorAtFirstSampleInDecodeOrder())
        var keyframes: [Int] = []
        var decodeOrder: [CMTime] = []
        repeat {
            if cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue { keyframes.append(decodeOrder.count) }
            decodeOrder.append(cursor.presentationTimeStamp)
        } while cursor.stepInDecodeOrder(byCount: 1) == 1
        XCTAssertEqual(keyframes, Array(stride(from: 0, to: sourceTimes.count, by: interval)))
        XCTAssertEqual(decodeOrder, decodeOrder.sorted { CMTimeCompare($0, $1) < 0 }, "no frame reordering")

        let sourceEnd = try await AVURLAsset(url: file("source/demo-screen.mov")).loadTracks(withMediaType: .video)[0].load(.timeRange).end
        let proxyEnd = try await tracks[0].load(.timeRange).end
        XCTAssertEqual(proxyEnd.seconds, sourceEnd.seconds, accuracy: 0.001, "the last frame lasts as long as in the source")
    }

    /// Overlays and stickers bigger than 1080p get proxies too, and those
    /// keep the alpha, straight or premultiplied as the source has it, so
    /// the viewer shows the track below through them.
    func testProxyOfVideoWithAlphaKeepsTheAlpha() async throws {
        // ProRes 4444 from ffmpeg, straight alpha: the left third opaque,
        // the middle third at half alpha, the right third clear.
        guard let ffmpeg = FFmpeg.locate() else { throw XCTSkip("ffmpeg isn't installed") }
        try ffmpeg.run([
            "-y", "-v", "error", "-f", "lavfi",
            "-i", "color=c=white:s=2400x1350:d=1:r=30,format=rgba,geq=r='255':g='255':b='255':a='if(lt(X,W/3),255,if(lt(X,2*W/3),128,0))'",
            "-c:v", "prores_ks", "-profile:v", "4444", "-pix_fmt", "yuva444p10le", "-alpha_bits", "16", file("overlays/leak.mov").path
        ])
        // HEVC with alpha from AVAssetWriter, premultiplied.
        try await SyntheticMedia.writeMovie(to: file("stickers/pop.mov"), .init(width: 2400, height: 1350, duration: 0.5, codec: .hevcWithAlpha, audio: nil))
        let analysis = analysis()
        let modes = ["overlays/leak.mov": kCMFormatDescriptionAlphaChannelMode_StraightAlpha, "stickers/pop.mov": kCMFormatDescriptionAlphaChannelMode_PremultipliedAlpha]
        for (path, mode) in modes.sorted(by: { $0.key < $1.key }) {
            let source = try await item(path)
            XCTAssertTrue(source.hasAlpha, path)
            let state = await analysis.waitFor(.proxy, for: source)
            XCTAssertEqual(state, .ready, path)
            let proxy = try XCTUnwrap(analysis.proxyURL(for: source))
            let track = try await AVURLAsset(url: proxy).loadTracks(withMediaType: .video)[0]
            let (size, formats) = try await track.load(.naturalSize, .formatDescriptions)
            XCTAssertEqual(size, CGSize(width: 1920, height: 1080), path)
            // HEVC with an alpha layer ("hvc1" with ContainsAlphaChannel).
            let format = try XCTUnwrap(formats.first)
            XCTAssertEqual(CMFormatDescriptionGetMediaSubType(format), kCMVideoCodecType_HEVC, path)
            XCTAssertTrue(MediaProbe.containsAlpha(format), path)
            let extensions = CMFormatDescriptionGetExtensions(format) as? [String: Any] ?? [:]
            XCTAssertEqual(extensions[kCMFormatDescriptionExtension_AlphaChannelMode as String] as? String, mode as String, path)

            // Keyframes and P-frames as every proxy has them.
            let cursor = try XCTUnwrap(track.makeSampleCursorAtFirstSampleInDecodeOrder())
            var keyframes: [Int] = []
            var decodeOrder: [CMTime] = []
            repeat {
                if cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue { keyframes.append(decodeOrder.count) }
                decodeOrder.append(cursor.presentationTimeStamp)
            } while cursor.stepInDecodeOrder(byCount: 1) == 1
            let sourceTimes = try await videoSampleTimes(file(path))
            XCTAssertEqual(decodeOrder, sourceTimes, "every frame at its source time, no reordering, \(path)")
            XCTAssertEqual(keyframes, Array(stride(from: 0, to: sourceTimes.count, by: AnalysisSettings.standard.proxyKeyFrameInterval)), path)
        }

        let overlay = try await item("overlays/leak.mov")
        let leak = try XCTUnwrap(analysis.proxyURL(for: overlay))
        var alphas: [Int] = []
        for x in [320, 960, 1600] { alphas.append(try await firstFramePixel(leak, x: x, y: 540).alpha) }
        // HEVC's alpha layer brings opaque back as 251 to 253, the
        // original HEVC stickers' included.
        XCTAssertEqual(alphas[0], 255, accuracy: 4)
        XCTAssertEqual(alphas[1], 128, accuracy: 4)
        XCTAssertEqual(alphas[2], 0, accuracy: 2)
    }

    /// Proxies made before they kept alpha are rebuilt for video with
    /// alpha, whose key now says so. Every other proxy keeps its key, and
    /// the file it has.
    func testOnlyProxiesOfVideoWithAlphaChangeTheirKey() throws {
        let standard = AnalysisSettings.standard
        let screen = MediaItem(path: "source/a-screen.mov", kind: .video, role: .screen, width: 3200, height: 1800, hasVideo: true)
        let overlay = MediaItem(path: "overlays/leak.mov", kind: .video, role: .broll, width: 3840, height: 2160, hasVideo: true, hasAlpha: true)
        for kind in AnalysisKind.allCases {
            XCTAssertEqual(standard.canonical(for: kind, item: screen), standard.canonical(for: kind), "\(kind)")
            if kind != .proxy { XCTAssertEqual(standard.canonical(for: kind, item: overlay), standard.canonical(for: kind), "\(kind)") }
        }
        XCTAssertEqual(standard.canonical(for: .proxy, item: overlay), "{\"alpha\":\"1\",\"box\":\"1920x1080\",\"keyframes\":\"15\",\"quality\":\"0.78\"}")

        // Version 3 proxies as they were cached before, keyed without alpha.
        touch(screen.path, contents: "screen")
        touch(overlay.path, contents: "overlay")
        let analysis = analysis()
        for item in [screen, overlay] {
            let fingerprint = try XCTUnwrap(analysis.fingerprint(for: item))
            let settings = standard.canonical(for: .proxy)
            let pending = try analysis.cache.begin(kind: .proxy, key: AnalysisCache.key(fingerprint: fingerprint, kind: .proxy, algorithmVersion: 3, settings: settings))
            try Data([1]).write(to: pending.folder.appendingPathComponent(ProxyJob.file))
            try analysis.cache.commit(pending, fingerprint: fingerprint, algorithmVersion: 3, settings: settings, source: item.path)
        }
        XCTAssertEqual(analysis.state(.proxy, for: screen), .ready, "the screen's proxy stays")
        XCTAssertNotNil(analysis.proxyURL(for: screen))
        XCTAssertEqual(analysis.state(.proxy, for: overlay), .missing, "the overlay's proxy lost its alpha, so it's made again")
        XCTAssertNil(analysis.proxyURL(for: overlay))
    }

    func testMatteIsGreyscaleWithTheSourceFrameTimes() async throws {
        var times: [Double] = []
        var t = 0.0
        for i in 0..<12 {
            times.append(t)
            t += i % 4 == 3 ? 0.5 : 1.0 / 30
        }
        try await SyntheticMedia.writeMovie(to: file("source/take-camera.mov"), .init(width: 320, height: 180, frameTimes: times))
        let camera = try await item("source/take-camera.mov")
        let analysis = analysis()
        // Vision's mattes differ by cutout mode; RVM's don't.
        analysis.settings.matteModel = .vision
        let state = await analysis.waitFor(.matte, for: camera)
        XCTAssertEqual(state, .ready)

        let matte = try XCTUnwrap(analysis.matteURL(for: camera))
        let track = try await AVURLAsset(url: matte).loadTracks(withMediaType: .video)[0]
        let size = try await track.load(.naturalSize)
        XCTAssertEqual(size, CGSize(width: 320, height: 180))
        let sourceTimes = try await videoSampleTimes(file("source/take-camera.mov"))
        let matteTimes = try await videoSampleTimes(matte)
        XCTAssertEqual(matteTimes.count, sourceTimes.count)
        for (a, b) in zip(sourceTimes, matteTimes) { XCTAssertEqual(CMTimeCompare(a, b), 0) }
        // Vision's guess on flat colour is noise, so only the format is
        // checked here; the real footage tests look at a real person.
        let averages = try await firstFrameAverages(matte)
        XCTAssertEqual(averages.chroma, 128, accuracy: 2, "neutral chroma: a greyscale matte")
        XCTAssertNil(analysis.matteURL(for: camera, mode: .person), "a different mode is a different result")
        var personOnly = analysis.settings
        personOnly.matteMode = .person
        let personState = await analysis.waitFor(.matte, for: camera, settings: personOnly)
        XCTAssertEqual(personState, .ready)
        XCTAssertNotNil(analysis.matteURL(for: camera, mode: .person))
        XCTAssertNotEqual(analysis.matteURL(for: camera, mode: .person), analysis.matteURL(for: camera))
    }

    /// After the clean plate (RVM version 3) every RVM matte rebuilds; the
    /// version 2 matte keeps the corner cut out until the new one is done,
    /// rather than the whole camera frame showing for an hour.
    func testTheMatteBeforeAVersionChangeServesUntilTheNewOneIsMade() async throws {
        try await SyntheticMedia.writeMovie(to: file("source/take-camera.mov"), .init(width: 320, height: 180, duration: 0.5))
        let camera = try await item("source/take-camera.mov")
        let analysis = analysis()
        XCTAssertEqual(analysis.settings.matteModel, .robustVideoMatting)
        XCTAssertNil(analysis.matteURL(for: camera), "nothing made yet")
        var previous = analysis.settings
        previous.matteVersion = RVMMatte.version - 1
        let fingerprint = try XCTUnwrap(analysis.fingerprint(for: camera))
        let canonical = previous.canonical(for: .matte, item: camera)
        let key = AnalysisCache.key(fingerprint: fingerprint, kind: .matte, algorithmVersion: AnalysisKind.matte.algorithmVersion, settings: canonical)
        XCTAssertEqual(key, analysis.cacheKey(.matte, for: camera, settings: previous))
        XCTAssertNotEqual(key, analysis.cacheKey(.matte, for: camera), "version 3 has its own key")
        let pending = try analysis.cache.begin(kind: .matte, key: key)
        try Data([1]).write(to: pending.folder.appendingPathComponent(MatteJob.file))
        let old = try analysis.cache.commit(pending, fingerprint: fingerprint, algorithmVersion: AnalysisKind.matte.algorithmVersion, settings: canonical, source: camera.path)

        XCTAssertEqual(analysis.state(.matte, for: camera), .missing, "version 3 still has to be made")
        XCTAssertEqual(analysis.matteURL(for: camera), old.appendingPathComponent(MatteJob.file), "the version 2 matte serves meanwhile")
        XCTAssertEqual(analysis.matteURL(for: camera, mode: .personAndProps), old.appendingPathComponent(MatteJob.file))
        XCTAssertTrue(analysis.matteIsStandIn(for: camera), "exports say so")
        XCTAssertTrue(analysis.servedMatte(for: camera)?.hasPrefix(old.lastPathComponent + "/") ?? false, "checks key on the matte served")
        var off = analysis.settings
        off.matteCleanPlate = false
        analysis.settings = off
        XCTAssertNil(analysis.matteURL(for: camera), "with the plate off it's a different key, and no stand-in")
    }

    /// Installing a local custom RVM model (such as Mike's studio fine-tune)
    /// switches to a new matte cache key and serves the stock RVM matte as a
    /// stand-in until the custom matte (or a clip's stretch) is ready.
    func testStockRVMMatteServesAsStandInUntilCustomModelMatteIsMade() async throws {
        try await SyntheticMedia.writeMovie(to: file("source/take-camera.mov"), .init(width: 320, height: 180, duration: 8, audio: nil))
        let camera = try await item("source/take-camera.mov")
        let analysis = analysis()
        let fingerprint = try XCTUnwrap(analysis.fingerprint(for: camera))

        func commit(span: UpscaleSpan? = nil, settings: AnalysisSettings) throws -> URL {
            let canonical = span.map { analysis.matteSpanCanonical(camera, settings: settings, span: $0) } ?? settings.canonical(for: .matte, item: camera)
            let key = AnalysisCache.key(fingerprint: fingerprint, kind: .matte, algorithmVersion: AnalysisKind.matte.algorithmVersion, settings: canonical)
            let pending = try analysis.cache.begin(kind: .matte, key: key)
            try Data([1]).write(to: pending.folder.appendingPathComponent(MatteJob.file))
            return try analysis.cache.commit(pending, fingerprint: fingerprint, algorithmVersion: AnalysisKind.matte.algorithmVersion, settings: canonical, source: camera.path)
        }

        // Start with a cached stock RVM v3 matte.
        let stock = try commit(settings: analysis.settings)
        XCTAssertEqual(analysis.state(.matte, for: camera), .ready)
        XCTAssertEqual(analysis.matteURL(for: camera), stock.appendingPathComponent(MatteJob.file))
        XCTAssertFalse(analysis.matteIsStandIn(for: camera))

        // Drop a custom.mlpackage into the RVM model store.
        let package = analysis.rvmStore.folder.appendingPathComponent("custom.mlpackage", isDirectory: true)
        let weightsDir = package.appendingPathComponent("Data/com.apple.CoreML/weights", isDirectory: true)
        try FileManager.default.createDirectory(at: weightsDir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: package.appendingPathComponent("Manifest.json"))
        let weightFile = weightsDir.appendingPathComponent("weight.bin")
        try Data("studio-v1".utf8).write(to: weightFile)

        XCTAssertEqual(analysis.state(.matte, for: camera), .missing, "custom model needs its own matte")
        XCTAssertEqual(analysis.matteURL(for: camera), stock.appendingPathComponent(MatteJob.file), "stock RVM serves as stand-in meanwhile")
        XCTAssertTrue(analysis.matteIsStandIn(for: camera))

        let played = TimeRange(start: Time(seconds: 2), end: Time(seconds: 4))
        XCTAssertEqual(analysis.matteURL(for: camera, mode: nil, covering: played), stock.appendingPathComponent(MatteJob.file))
        XCTAssertTrue(analysis.matteIsStandIn(for: camera, mode: nil, covering: played))

        // A stretch matte made with the custom model takes over for that clip ahead of the stand-in.
        var customSettings = analysis.settings
        customSettings.rvmCustomModel = try XCTUnwrap(analysis.rvmStore.customModelID())
        let stretch = try commit(span: UpscaleSpan(start: 1, end: 5), settings: customSettings)
        XCTAssertEqual(analysis.matteURL(for: camera, mode: nil, covering: played), stretch.appendingPathComponent(MatteJob.file))
        XCTAssertFalse(analysis.matteIsStandIn(for: camera, mode: nil, covering: played))
        XCTAssertTrue(analysis.matteIsStandIn(for: camera), "whole file still uses stand-in until finished")

        // Once the whole custom matte lands, it serves everywhere.
        let whole = try commit(settings: customSettings)
        XCTAssertEqual(analysis.state(.matte, for: camera), .ready)
        XCTAssertEqual(analysis.matteURL(for: camera), whole.appendingPathComponent(MatteJob.file))
        XCTAssertFalse(analysis.matteIsStandIn(for: camera))

        // Updating the custom weights changes the cache key and triggers a rebuild, falling back to stock stand-in.
        try Data("studio-v2-updated".utf8).write(to: weightFile)
        XCTAssertEqual(analysis.state(.matte, for: camera), .missing)
        XCTAssertEqual(analysis.matteURL(for: camera), stock.appendingPathComponent(MatteJob.file))
        XCTAssertTrue(analysis.matteIsStandIn(for: camera))

        // Removing the custom model reverts cleanly to the cached stock matte.
        try FileManager.default.removeItem(at: package)
        XCTAssertEqual(analysis.state(.matte, for: camera), .ready)
        XCTAssertEqual(analysis.matteURL(for: camera), stock.appendingPathComponent(MatteJob.file))
        XCTAssertFalse(analysis.matteIsStandIn(for: camera))
    }

    /// A matte job queued for stock RVM must not run or commit under the stock
    /// cache key if a custom RVM model is installed before it starts.
    func testMatteJobRefusesToCommitWhenCustomModelChangesAfterQueueing() async throws {
        try await SyntheticMedia.writeMovie(to: file("source/take-camera.mov"), .init(width: 320, height: 180, duration: 0.5))
        let camera = try await item("source/take-camera.mov")
        let analysis = analysis()
        let fingerprint = try XCTUnwrap(analysis.fingerprint(for: camera))
        let stockSettings = analysis.settings
        let stockKey = try XCTUnwrap(analysis.cacheKey(.matte, for: camera, settings: stockSettings))

        // Install a custom model after the stock key was computed.
        let package = analysis.rvmStore.folder.appendingPathComponent("custom.mlpackage", isDirectory: true)
        let weightsDir = package.appendingPathComponent("Data/com.apple.CoreML/weights", isDirectory: true)
        try FileManager.default.createDirectory(at: weightsDir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: package.appendingPathComponent("Manifest.json"))
        try Data("studio-v1".utf8).write(to: weightsDir.appendingPathComponent("weight.bin"))

        let context = JobContext(id: "stale-stock", kind: .matte, qos: .utility, scheduler: nil)
        do {
            try await MediaAnalysis.make(
                .matte,
                item: camera,
                source: file("source/take-camera.mov"),
                input: file("source/take-camera.mov"),
                fingerprint: fingerprint,
                key: stockKey,
                settings: stockSettings,
                cache: analysis.cache,
                rvmStore: analysis.rvmStore,
                ffmpeg: nil,
                context: context
            )
            XCTFail("stock-keyed job must abort when a custom model was installed after queueing")
        } catch MediaError.fileChanged {
            // Expected: aborted without poisoning the stock cache key.
        }
        XCTAssertFalse(analysis.cache.contains(kind: .matte, key: stockKey))
    }

    /// Installing a custom model on a long take whose only cached matte is a
    /// stock stretch must keep serving that stock stretch as a stand-in until
    /// a custom stretch or whole matte lands.
    func testStockStretchMatteServesAsStandInWhenCustomModelIsInstalled() async throws {
        try await SyntheticMedia.writeMovie(to: file("source/take-camera.mov"), .init(width: 320, height: 180, duration: 8, audio: nil))
        let camera = try await item("source/take-camera.mov")
        let analysis = analysis()
        let fingerprint = try XCTUnwrap(analysis.fingerprint(for: camera))
        let span = UpscaleSpan(start: 2, end: 5)
        let played = TimeRange(start: Time(seconds: 2.5), end: Time(seconds: 4.5))

        // Commit only a stock RVM stretch matte (no whole-file matte yet).
        let canonical = analysis.matteSpanCanonical(camera, settings: analysis.settings, span: span)
        let key = AnalysisCache.key(fingerprint: fingerprint, kind: .matte, algorithmVersion: AnalysisKind.matte.algorithmVersion, settings: canonical)
        let pending = try analysis.cache.begin(kind: .matte, key: key)
        try Data([1]).write(to: pending.folder.appendingPathComponent(MatteJob.file))
        let stockStretch = try analysis.cache.commit(pending, fingerprint: fingerprint, algorithmVersion: AnalysisKind.matte.algorithmVersion, settings: canonical, source: camera.path)

        XCTAssertEqual(analysis.matteURL(for: camera, mode: nil, covering: played), stockStretch.appendingPathComponent(MatteJob.file))
        XCTAssertFalse(analysis.matteIsStandIn(for: camera, mode: nil, covering: played))

        // Install a custom model: the stock stretch must still serve as a stand-in.
        let package = analysis.rvmStore.folder.appendingPathComponent("custom.mlpackage", isDirectory: true)
        let weightsDir = package.appendingPathComponent("Data/com.apple.CoreML/weights", isDirectory: true)
        try FileManager.default.createDirectory(at: weightsDir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: package.appendingPathComponent("Manifest.json"))
        try Data("studio-v1".utf8).write(to: weightsDir.appendingPathComponent("weight.bin"))

        XCTAssertEqual(analysis.matteURL(for: camera, mode: nil, covering: played), stockStretch.appendingPathComponent(MatteJob.file))
        XCTAssertTrue(analysis.matteIsStandIn(for: camera, mode: nil, covering: played))
        XCTAssertNil(analysis.matteURL(for: camera, mode: nil, covering: TimeRange(start: Time(seconds: 6), end: Time(seconds: 7))))
        let servedWithStandIn = try XCTUnwrap(analysis.servedMatte(for: camera))
        XCTAssertTrue(servedWithStandIn.contains("standin:\(key)"), "servedMatte must track stock stand-in stretch: \(servedWithStandIn)")

        // A shorter Vision fallback stretch on the custom key must not hide a longer real custom stretch.
        var customSettings = analysis.settings
        customSettings.rvmCustomModel = try XCTUnwrap(analysis.rvmStore.customModelID())
        let shortFallbackCanonical = analysis.matteSpanCanonical(camera, settings: customSettings, span: UpscaleSpan(start: 2, end: 5))
        let shortKey = AnalysisCache.key(fingerprint: fingerprint, kind: .matte, algorithmVersion: AnalysisKind.matte.algorithmVersion, settings: shortFallbackCanonical)
        let pShort = try analysis.cache.begin(kind: .matte, key: shortKey)
        try Data([1]).write(to: pShort.folder.appendingPathComponent(MatteJob.file))
        try MatteFallback(reason: "broken", model: analysis.rvmStore.stamp()).write(to: pShort.folder)
        _ = try analysis.cache.commit(pShort, fingerprint: fingerprint, algorithmVersion: AnalysisKind.matte.algorithmVersion, settings: shortFallbackCanonical, source: camera.path)

        let longRealCanonical = analysis.matteSpanCanonical(camera, settings: customSettings, span: UpscaleSpan(start: 1, end: 6))
        let longKey = AnalysisCache.key(fingerprint: fingerprint, kind: .matte, algorithmVersion: AnalysisKind.matte.algorithmVersion, settings: longRealCanonical)
        let pLong = try analysis.cache.begin(kind: .matte, key: longKey)
        try Data([1]).write(to: pLong.folder.appendingPathComponent(MatteJob.file))
        let longReal = try analysis.cache.commit(pLong, fingerprint: fingerprint, algorithmVersion: AnalysisKind.matte.algorithmVersion, settings: longRealCanonical, source: camera.path)

        XCTAssertEqual(analysis.matteURL(for: camera, mode: nil, covering: played), longReal.appendingPathComponent(MatteJob.file),
                       "real overlapping custom stretch must be chosen ahead of shorter fallback stretch")
        XCTAssertFalse(analysis.matteIsStandIn(for: camera, mode: nil, covering: played))
    }

    /// When a broken custom model fails to compile and commits a Vision
    /// fallback under the custom key, Tandem must keep serving an existing
    /// cached stock RVM matte as a stand-in instead of downgrading to Vision.
    func testBrokenCustomModelKeepsServingStockRVMStandInInsteadOfVision() async throws {
        try await SyntheticMedia.writeMovie(to: file("source/take-camera.mov"), .init(width: 320, height: 180, duration: 0.5))
        let camera = try await item("source/take-camera.mov")
        let analysis = analysis()
        let fingerprint = try XCTUnwrap(analysis.fingerprint(for: camera))

        // Commit a real stock RVM v3 matte (no fallback.json).
        let stockCanonical = analysis.settings.canonical(for: .matte, item: camera)
        let stockKey = AnalysisCache.key(fingerprint: fingerprint, kind: .matte, algorithmVersion: AnalysisKind.matte.algorithmVersion, settings: stockCanonical)
        let pending = try analysis.cache.begin(kind: .matte, key: stockKey)
        try Data([1]).write(to: pending.folder.appendingPathComponent(MatteJob.file))
        let stockFolder = try analysis.cache.commit(pending, fingerprint: fingerprint, algorithmVersion: AnalysisKind.matte.algorithmVersion, settings: stockCanonical, source: camera.path)

        // Drop a broken custom.mlpackage that Core ML cannot compile.
        let package = analysis.rvmStore.folder.appendingPathComponent("custom.mlpackage", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data("not a valid package".utf8).write(to: package.appendingPathComponent("Manifest.json"))

        let state = await analysis.waitFor(.matte, for: camera)
        XCTAssertEqual(state, .ready, "fallback is recorded so it does not loop")
        XCTAssertNil(analysis.submit(.matte, for: camera), "no rebuild loop while broken package is unchanged")
        XCTAssertEqual(analysis.matteURL(for: camera), stockFolder.appendingPathComponent(MatteJob.file),
                       "cached stock RVM matte stays served ahead of Vision fallback")
        XCTAssertTrue(analysis.matteIsStandIn(for: camera), "exports still know the custom matte isn't ready")
        let played = TimeRange(start: .zero, end: Time(seconds: 0.5))
        XCTAssertEqual(analysis.matteURL(for: camera, mode: nil, covering: played), stockFolder.appendingPathComponent(MatteJob.file))
        XCTAssertTrue(analysis.matteIsStandIn(for: camera, mode: nil, covering: played))
    }

    func testTheMatteFallsBackToVisionSayingSoAndRebuildsOnceWhenRVMArrives() async throws {
        try await SyntheticMedia.writeMovie(to: file("source/take-camera.mov"), .init(width: 320, height: 180, duration: 0.5))
        let camera = try await item("source/take-camera.mov")
        let analysis = analysis()
        let models = folder.root.appendingPathComponent("models", isDirectory: true)
        analysis.rvmStore = RVMModelStore(folder: models, fileName: "model.mlmodel", remote: URL(string: "https://example.invalid/model.mlmodel")!,
                                          sha256: String(repeating: "0", count: 64), fetch: { _ in throw URLError(.notConnectedToInternet) })
        XCTAssertEqual(analysis.settings.matteModel, .robustVideoMatting)
        let state = await analysis.waitFor(.matte, for: camera)
        XCTAssertEqual(state, .ready, "offline: a Vision matte rather than none")
        let status = try XCTUnwrap(analysis.jobs.first { $0.kind == .matte })
        XCTAssertTrue(status.message?.contains("Vision") ?? false, "not silently: \(status.message ?? "no message")")
        XCTAssertNotNil(analysis.matteURL(for: camera))
        XCTAssertNil(analysis.submit(.matte, for: camera), "nothing new to try yet")

        // The model turns up (here a file that won't load): one rebuild, and
        // the fallback keeps serving until it's done.
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        try Data("not a model".utf8).write(to: models.appendingPathComponent("model.mlmodel"))
        XCTAssertEqual(analysis.state(.matte, for: camera), .missing)
        XCTAssertNotNil(analysis.matteURL(for: camera))
        let rebuild = await analysis.waitFor(.matte, for: camera)
        XCTAssertEqual(rebuild, .ready)
        XCTAssertNil(analysis.submit(.matte, for: camera), "no rebuild loop while the model stays as it is")
    }

    /// A clip in the corner plays a few seconds of a long take: the matte
    /// of that stretch is made first and cuts the clip out at once, at the
    /// file's own frame times, then the whole file is matted behind it.
    func testTheStretchAClipPlaysIsMattedFirstAndServesAtOnce() async throws {
        try await SyntheticMedia.writeMovie(to: file("source/take-camera.mov"), .init(width: 320, height: 180, duration: 8, audio: nil))
        var camera = try await item("source/take-camera.mov")
        camera.id = "med_cam"
        camera.role = .camera
        let analysis = analysis()
        var project = Project.standard(name: "Spans")
        project.media = [camera]
        let track = try XCTUnwrap(project.location(ofTrack: try XCTUnwrap(project.track(named: "Camera")).id))
        var clip = Clip(id: "clip_cam", content: .media(mediaID: camera.id), start: .zero, duration: Time(seconds: 1), sourceStart: Time(seconds: 5))
        clip.video = VideoProperties(cutout: Cutout(enabled: true, mode: .personAndProps))
        project[track].clips = [clip]
        let need = try XCTUnwrap(AnalysisNeeds.needs(for: project).first { $0.kind == .matte })
        XCTAssertEqual(need.matteSpans, [UpscaleSpan(start: 4, end: 7)])

        let finished = Finished()
        let token = analysis.observe { statuses in
            for status in statuses where status.kind == .matte && status.state == .done { finished.add(status.id) }
        }
        defer { analysis.removeObserver(token) }
        analysis.requestNeeded(for: project)
        let played = TimeRange(start: Time(seconds: 5), end: Time(seconds: 6))
        let settings = analysis.matteSettings(mode: .personAndProps)
        let fingerprint = try XCTUnwrap(analysis.fingerprint(for: camera))
        let spanKey = AnalysisCache.key(fingerprint: fingerprint, kind: .matte, algorithmVersion: AnalysisKind.matte.algorithmVersion,
                                        settings: analysis.matteSpanCanonical(camera, settings: settings, span: UpscaleSpan(start: 4, end: 7)))
        let spanJob = MediaAnalysis.jobID(.matte, key: spanKey)
        let wholeJob = MediaAnalysis.jobID(.matte, key: try XCTUnwrap(analysis.cacheKey(.matte, for: camera, settings: settings)))
        XCTAssertNotNil(analysis.scheduler.status(id: wholeJob), "the whole file follows, behind it")
        _ = await analysis.scheduler.wait(for: spanJob)
        XCTAssertEqual(analysis.matteState(for: camera, spans: need.matteSpans), .ready, "ready for the edit")
        let spanMatte = try XCTUnwrap(analysis.matteURL(for: camera, mode: .personAndProps, covering: played))
        XCTAssertNil(analysis.matteURL(for: camera, mode: .personAndProps, covering: TimeRange(start: Time(seconds: 2), end: Time(seconds: 3))),
                     "nothing yet for what no clip plays")
        XCTAssertFalse(analysis.matteIsStandIn(for: camera, mode: .personAndProps, covering: played))
        XCTAssertNotNil(analysis.servedMatte(for: camera), "a cached check sees the stretch land")
        let sourceTimes = try await videoSampleTimes(file("source/take-camera.mov")).filter { $0.seconds >= 4 && $0.seconds < 7 }
        // A frame of nothing from zero holds the times in place.
        let matteTimes = try await videoSampleTimes(spanMatte)
        XCTAssertEqual(matteTimes.map(\.seconds), [0] + sourceTimes.map(\.seconds), "the file's own times")
        XCTAssertNil(analysis.submitMatteSpan(for: camera, span: UpscaleSpan(start: 5, end: 6)), "covered already")

        _ = await analysis.scheduler.wait(for: wholeJob)
        // Observers hear on their own queue, a moment later.
        for _ in 0..<50 where finished.ids.count < 2 { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertEqual(finished.ids, [spanJob, wholeJob])
        let whole = try XCTUnwrap(analysis.matteURL(for: camera))
        XCTAssertEqual(analysis.matteURL(for: camera, mode: .personAndProps, covering: played), whole, "the whole file's once it's made")
        XCTAssertNil(analysis.submitMatteSpan(for: camera, span: UpscaleSpan(start: 1, end: 2)), "the whole file covers every stretch")
    }

    /// Review of the stretches (10 Nov 2026): a clip to the end of its
    /// file asks for a little past it; a Vision stand-in stretch serves
    /// but is remade once RVM is here; a stretch landing while an old RVM
    /// version's whole matte serves still changes what checks key on.
    func testStretchesAtTheEndOfTheFileFallbacksAndStandIns() async throws {
        try await SyntheticMedia.writeMovie(to: file("source/take-camera.mov"), .init(width: 320, height: 180, duration: 8, audio: nil))
        let camera = try await item("source/take-camera.mov")
        let analysis = analysis()
        let settings = analysis.settings
        let fingerprint = try XCTUnwrap(analysis.fingerprint(for: camera))
        func commit(span: UpscaleSpan?, settings: AnalysisSettings, fallback: MatteFallback? = nil) throws -> URL {
            let canonical = span.map { analysis.matteSpanCanonical(camera, settings: settings, span: $0) } ?? settings.canonical(for: .matte, item: camera)
            let key = AnalysisCache.key(fingerprint: fingerprint, kind: .matte, algorithmVersion: AnalysisKind.matte.algorithmVersion, settings: canonical)
            let pending = try analysis.cache.begin(kind: .matte, key: key)
            try Data([1]).write(to: pending.folder.appendingPathComponent(MatteJob.file))
            try fallback?.write(to: pending.folder)
            return try analysis.cache.commit(pending, fingerprint: fingerprint, algorithmVersion: AnalysisKind.matte.algorithmVersion, settings: canonical, source: camera.path)
        }
        var previous = settings
        previous.matteVersion = RVMMatte.version - 1
        let old = try commit(span: nil, settings: previous)
        let before = analysis.servedMatte(for: camera)

        // A Vision stretch made while RVM's model wasn't here (it still isn't).
        let made = try commit(span: UpscaleSpan(start: 5, end: 8), settings: settings, fallback: MatteFallback(reason: "offline", model: analysis.rvmStore.stamp()))
        let tail = TimeRange(start: Time(seconds: 6), end: Time(seconds: 8.6))
        XCTAssertEqual(analysis.matteURL(for: camera, mode: nil, covering: tail), made.appendingPathComponent(MatteJob.file), "past the end is the end")
        XCTAssertFalse(analysis.matteIsStandIn(for: camera, mode: nil, covering: tail))
        XCTAssertEqual(analysis.matteURL(for: camera, mode: nil, covering: TimeRange(start: Time(seconds: 1), end: Time(seconds: 2))), old.appendingPathComponent(MatteJob.file),
                       "the old version's whole matte elsewhere")
        XCTAssertNotEqual(analysis.servedMatte(for: camera), before, "checks see the stretch land beside a stand-in")
        XCTAssertNil(analysis.submitMatteSpan(for: camera, span: UpscaleSpan(start: 5, end: 8)), "nothing new to try while RVM's model is as it was")

        // The model arrives: the stretch is remade, and serves until then.
        let models = analysis.rvmStore.folder
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        try Data("not a model".utf8).write(to: models.appendingPathComponent(analysis.rvmStore.fileName))
        XCTAssertEqual(analysis.matteURL(for: camera, mode: nil, covering: tail), made.appendingPathComponent(MatteJob.file))
        XCTAssertEqual(analysis.matteState(for: camera, spans: [UpscaleSpan(start: 5, end: 8)]), .missing, "not ready for the edit")
        analysis.scheduler.limits.perKind[.matte] = 0
        XCTAssertNotNil(analysis.submitMatteSpan(for: camera, span: UpscaleSpan(start: 5, end: 8)))
        XCTAssertEqual(analysis.matteState(for: camera, spans: [UpscaleSpan(start: 5, end: 8)]), .queued)
        analysis.cancelAll()
    }

    func testAStretchNoClipPlaysAnyMoreIsDroppedBeforeItStarts() async throws {
        try await SyntheticMedia.writeMovie(to: file("source/take-camera.mov"), .init(width: 320, height: 180, duration: 8, audio: nil))
        let camera = try await item("source/take-camera.mov")
        let analysis = analysis()
        analysis.scheduler.limits.perKind[.matte] = 0
        let early = try XCTUnwrap(analysis.submitMatteSpan(for: camera, span: UpscaleSpan(start: 0, end: 2)))
        let late = try XCTUnwrap(analysis.submitMatteSpan(for: camera, span: UpscaleSpan(start: 5, end: 7)))
        analysis.dropUnwantedMatteSpans(keeping: [late])
        XCTAssertEqual(analysis.scheduler.status(id: early)?.state, .cancelled)
        XCTAssertEqual(analysis.scheduler.status(id: late)?.state, .queued)
        analysis.cancelAll()
    }

    func testRVMMattesATakeWhenItsModelIsHere() async throws {
        let model = RVMModelStore.standard.folder.appendingPathComponent(RVMModelStore.standard.fileName)
        let hasModel = RVMModelStore.standard.hasCustomModel || FileManager.default.fileExists(atPath: model.path)
        try XCTSkipUnless(hasModel, "the RVM model isn't on this Mac (tests never download it)")
        try await SyntheticMedia.writeMovie(to: file("source/take-camera.mov"), .init(width: 320, height: 180, duration: 0.5))
        let camera = try await item("source/take-camera.mov")
        let analysis = analysis()
        analysis.rvmStore = .standard
        let state = await analysis.waitFor(.matte, for: camera)
        XCTAssertEqual(state, .ready)
        let matte = try XCTUnwrap(analysis.matteURL(for: camera))
        XCTAssertNil(MatteFallback.read(from: matte.deletingLastPathComponent()), "made by RVM")
        let matteTimes = try await videoSampleTimes(matte)
        let sourceTimes = try await videoSampleTimes(file("source/take-camera.mov"))
        XCTAssertEqual(matteTimes.count, sourceTimes.count)
        XCTAssertEqual(analysis.matteURL(for: camera, mode: .person), matte, "both cutout modes share one RVM matte")
    }

    func testIsolatedVoiceKeepsTheLengthAtFortyEightKilohertz() async throws {
        try SyntheticMedia.writeAudioFile(to: file("voice.wav"), segments: [(1.5, 0.3)], sampleRate: 48_000, channels: 2)
        try SyntheticMedia.writeAudioFile(to: file("phone.wav"), segments: [(1.5, 0.3)], sampleRate: 44_100, channels: 1)
        let analysis = analysis()
        for (path, channels) in [("voice.wav", 2), ("phone.wav", 1)] {
            let voice = try await item(path)
            let state = await analysis.waitFor(.isolatedVoice, for: voice)
            XCTAssertEqual(state, .ready)
            let url = try XCTUnwrap(analysis.isolatedVoiceURL(for: voice))
            let file = try AVAudioFile(forReading: url)
            XCTAssertEqual(file.fileFormat.sampleRate, 48_000)
            XCTAssertEqual(Int(file.fileFormat.channelCount), channels)
            XCTAssertEqual(file.length, 72_000, path)
        }
    }

    func testIsolatedVoiceIsExactlyAsLongAsTheSourceAtAnyLength() async throws {
        // Lengths that end part way through a render, in mono (2,705 samples
        // of latency) and stereo (3,665).
        let analysis = analysis()
        for (index, frames) in [69_732, 49_391, 100_003].enumerated() {
            for channels in [1, 2] {
                let path = "len\(index)-\(channels).wav"
                try SyntheticMedia.writeAudioFile(to: file(path), segments: [(Double(frames) / 48_000, 0.3)], sampleRate: 48_000, channels: channels)
                let voice = try await item(path)
                let state = await analysis.waitFor(.isolatedVoice, for: voice)
                XCTAssertEqual(state, .ready)
                let result = try AVAudioFile(forReading: try XCTUnwrap(analysis.isolatedVoiceURL(for: voice)))
                XCTAssertEqual(result.length, AVAudioFramePosition(frames), path)
            }
        }
    }

    func testResultsSurviveARenameAndAreNotRedone() async throws {
        try SyntheticMedia.writeAudioFile(to: file("music/a.wav"), segments: [(1, 0.25)])
        var a = try await item("music/a.wav")
        let analysis = analysis()
        await analysis.waitFor(.waveform, for: a)
        XCTAssertNil(analysis.submit(.waveform, for: a), "cached, nothing to do")

        try FileManager.default.moveItem(at: file("music/a.wav"), to: file("music/renamed.wav"))
        let scanned = try await MediaScanner.scan(folder, known: [a])
        a = try XCTUnwrap(scanned.first)
        XCTAssertEqual(a.path, "music/renamed.wav")
        XCTAssertNotNil(analysis.waveform(for: a))

        // New content means a new result.
        try SyntheticMedia.writeAudioFile(to: file("music/renamed.wav"), segments: [(2, 0.25)])
        let changed = try await MediaScanner.scan(folder, known: [a])
        XCTAssertNil(analysis.waveform(for: try XCTUnwrap(changed.first)))
    }

    func testTranscriptsAreAlignedToTheWaveformWhenRead() async throws {
        // Quiet, voice, quiet, voice, quiet: a second each.
        try SyntheticMedia.writeAudioFile(to: file("source/take-camera.wav"), segments: [(1, 0), (1, 0.3), (1, 0), (1, 0.3), (1, 0)])
        let take = try await item("source/take-camera.wav")
        let analysis = analysis()
        // A transcript in the cache the way the engine times words: end to
        // end, "one" running on over the pause.
        let raw = Transcript(language: "en-US", engine: "SpeechAnalyzer", words: [
            TranscriptWord(text: "one", start: Time(seconds: 1), end: Time(seconds: 2.9)),
            TranscriptWord(text: "two", start: Time(seconds: 2.9), end: Time(seconds: 4))
        ])
        let key = try XCTUnwrap(analysis.cacheKey(.transcript, for: take))
        let pending = try analysis.cache.begin(kind: .transcript, key: key)
        try CacheJSON.write(raw, to: pending.folder.appendingPathComponent(TranscriptJob.file))
        try analysis.cache.commit(pending, fingerprint: try XCTUnwrap(take.fingerprint), algorithmVersion: AnalysisKind.transcript.algorithmVersion,
                                  settings: analysis.settings.canonical(for: .transcript, item: take), source: take.path)
        XCTAssertEqual(analysis.transcript(for: take), raw, "no waveform yet: the engine's times")

        await analysis.waitFor(.waveform, for: take)
        let aligned = try XCTUnwrap(analysis.transcript(for: take))
        XCTAssertEqual(aligned.words.map(\.text), ["one", "two"])
        XCTAssertEqual(aligned.words[0].end.seconds, 2, accuracy: 0.011)
        XCTAssertEqual(aligned.words[1].start.seconds, 3, accuracy: 0.011)
        XCTAssertEqual(aligned.pauses(longerThan: Time(seconds: 0.9)).count, 1)
        XCTAssertEqual(analysis.rawTranscript(for: take), raw, "the cache keeps the engine's times")
    }

    func testFingerprintIsComputedForItemsWithoutOne() async throws {
        try SyntheticMedia.writeAudioFile(to: file("sfx/ping.wav"), segments: [(0.5, 0.5)])
        var ping = try await item("sfx/ping.wav")
        ping.fingerprint = nil
        let analysis = analysis()
        await analysis.waitFor(.loudness, for: ping)
        XCTAssertNotNil(analysis.loudness(for: ping))
    }

    func testNotApplicableAndUnreadable() async throws {
        let analysis = analysis()
        let music = MediaItem(path: "music/missing.mp3", kind: .audio, role: .music, hasAudio: true)
        XCTAssertEqual(analysis.state(.matte, for: music), .notApplicable)
        XCTAssertEqual(analysis.state(.waveform, for: music), .unreadable)
        XCTAssertNil(analysis.submit(.waveform, for: music))
    }

    func testCancelAllStopsWorkAndLeavesNoHalfResults() async throws {
        try skipTimingSensitiveTestOnCI()
        try await SyntheticMedia.writeMovie(to: file("source/long-camera.mov"), .init(width: 320, height: 180, duration: 20, audio: nil))
        let camera = try await item("source/long-camera.mov")
        let analysis = analysis()
        let running = expectation(description: "matte running")
        running.assertForOverFulfill = false
        let token = analysis.observe { jobs in
            if jobs.contains(where: { $0.kind == .matte && $0.state == .running && $0.progress > 0 }) { running.fulfill() }
        }
        let id = try XCTUnwrap(analysis.submit(.matte, for: camera, priority: .interactive))
        await fulfillment(of: [running], timeout: 20)
        analysis.cancelAll()
        let final = await analysis.scheduler.wait(for: id)
        analysis.removeObserver(token)
        XCTAssertEqual(final?.state, .cancelled)
        XCTAssertEqual(analysis.state(.matte, for: camera), .missing)
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: analysis.cache.root.appendingPathComponent("matte").path)) ?? []
        XCTAssertEqual(leftovers, [])
    }
}

final class TranscriptTests: TempFolderTestCase {
    func testSpokenWordsComeBackWithMediaTimes() async throws {
        // SpeechAnalyzer may install a language model and needs the Mac's
        // speech services. Keep that out of the default, offline CI suite.
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TANDEM_SPEECH_TESTS"] == "1",
                          "set TANDEM_SPEECH_TESTS=1 to test speech services and allow model installation")
        guard #available(macOS 26, *) else { throw XCTSkip("SpeechAnalyzer needs macOS 26") }
        let url = file("source/said-camera.wav")
        let spoken = try await SyntheticMedia.writeSpeech("Convex keeps every word of the take in sync with the timeline.", to: url, leadIn: 1.5)
        try XCTSkipUnless(spoken, "no system voice to make test speech with")
        let folder = ProjectFolder(root: temp)
        let item = try await MediaScanner.probe(url, folder: folder)
        // SpeechAnalyzer's own path; BarkTranscriptionTests has Bark's.
        let analysis = MediaAnalysis(folder: folder, settings: AnalysisSettings(transcriptEngine: .speechAnalyzer), encoderLock: EncoderLock())
        let state = await analysis.waitFor(.transcript, for: item)
        XCTAssertEqual(state, .ready)

        let transcript = try XCTUnwrap(analysis.transcript(for: item))
        XCTAssertEqual(transcript.engine, "SpeechAnalyzer")
        XCTAssertEqual(transcript.language, "en-US")
        let words = transcript.words.map { $0.text.lowercased().trimmingCharacters(in: .punctuationCharacters) }
        XCTAssertTrue(words.contains("every"), words.description)
        XCTAssertTrue(words.contains("timeline"), words.description)
        let first = try XCTUnwrap(transcript.words.first)
        XCTAssertEqual(first.start.seconds, 1.5, accuracy: 0.1, "the lead-in silence is in media time, not in the word")
        for (a, b) in zip(transcript.words, transcript.words.dropFirst()) {
            XCTAssertLessThanOrEqual(a.start, b.start)
            XCTAssertLessThanOrEqual(a.start, a.end)
        }
        XCTAssertLessThanOrEqual(transcript.words.last!.end.seconds, item.duration!.seconds + 0.05)
    }
}

final class EncodedMovieWriterTests: TempFolderTestCase {
    func testKeepsTimesAndDurationsAndSkipsARepeatedTime() async throws {
        let url = file("out.mov")
        let writer = try EncodedMovieWriter(url: url, settings: .init(width: 64, height: 64, timescale: 600))
        let times: [Int64] = [0, 20, 20, 50, 400]
        for (index, time) in times.enumerated() {
            let frame = try SyntheticMedia.makeFrame(width: 64, height: 64, index: index, pool: nil)
            try writer.append(frame, at: CMTime(value: time, timescale: 600))
        }
        try await writer.finish(endTime: CMTime(value: 430, timescale: 600))
        XCTAssertEqual(writer.framesDropped, 1)
        let written = try await videoSampleTimes(url).map(\.value)
        XCTAssertEqual(written, [0, 20, 50, 400])
        let range = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)[0].load(.timeRange)
        XCTAssertEqual(range.end, CMTime(value: 430, timescale: 600), "the last frame lasts until the end time")
    }
}

final class PCMFillTests: XCTestCase {
    let samples: [Float] = [0.5, -0.5, 0.25, -0.25, 1.5, -1.5]  // three stereo frames

    func testInterleavedAndPlanarInt16() throws {
        for interleaved in [true, false] {
            let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 2, interleaved: interleaved)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 3)!
            try samples.withUnsafeBufferPointer { try PCMFill.fill(buffer, from: $0.baseAddress!, frames: 3) }
            XCTAssertEqual(buffer.frameLength, 3)
            let data = buffer.int16ChannelData!
            let left = interleaved ? [data[0][0], data[0][2], data[0][4]] : [data[0][0], data[0][1], data[0][2]]
            let right = interleaved ? [data[0][1], data[0][3], data[0][5]] : [data[1][0], data[1][1], data[1][2]]
            XCTAssertEqual(left, [16_384, 8192, 32_767], "clipped at full scale")
            XCTAssertEqual(right, [-16_384, -8192, -32_768])
        }
    }

    func testPlanarFloat32() throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 3)!
        try samples.withUnsafeBufferPointer { try PCMFill.fill(buffer, from: $0.baseAddress!, frames: 3) }
        XCTAssertEqual(Array(UnsafeBufferPointer(start: buffer.floatChannelData![1], count: 3)), [-0.5, -0.25, -1.5])
    }
}


/// Job IDs in the order they finished, from an observer's thread.
private final class Finished: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [String] = []
    func add(_ id: String) { lock.withLock { if !seen.contains(id) { seen.append(id) } } }
    var ids: [String] { lock.withLock { seen } }
}
