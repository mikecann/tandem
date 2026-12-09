import AVFoundation
import CoreImage
import Foundation
import TandemCore
import TandemMedia

/// A media file loaded for composition: its first video and audio tracks
/// with the properties the builder needs.
struct LoadedSource: @unchecked Sendable {
    var asset: AVURLAsset
    var video: AVAssetTrack?
    var videoRange: CMTimeRange = .zero
    var timing: SourcePrivacyTiming = .allFrames
    var naturalSize: CGSize = .zero
    var preferredTransform: CGAffineTransform = .identity
    var audio: AVAssetTrack?
    var audioRange: CMTimeRange = .zero
    /// The audio's format, as a key: a composition track only plays sound
    /// in one format (see `RenderPlanner.assignTracks`).
    var audioFormat = ""
    /// Set, and `video` left nil, when AVFoundation can't decode the video
    /// track (QuickTime Animation, PNG in a MOV): the codec's four
    /// characters. One such track would fail the whole composition.
    var undecodableCodec: String?
    var opaque = false
}

/// Loaded sources by file, reused across builds (the viewer rebuilds the
/// composition after every edit). Entries are dropped when the file changes.
final class SourceCache: @unchecked Sendable {
    static let shared = SourceCache()
    private let lock = NSLock()
    private var entries: [String: (stamp: String, source: LoadedSource)] = [:]

    func source(for url: URL) async throws -> LoadedSource {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard let attributes else { throw RenderError.media("Missing media file \(url.path).") }
        let stamp = "\((attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)|\(attributes[.size] as? Int ?? 0)"
        let cached: LoadedSource? = lock.withLock {
            guard let entry = entries[url.path], entry.stamp == stamp else { return nil }
            return entry.source
        }
        if let cached { return cached }

        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        var source = LoadedSource(asset: asset)
        if let video = try await asset.loadTracks(withMediaType: .video).first {
            let (size, transform, range, decodable, formats) = try await video.load(.naturalSize, .preferredTransform, .timeRange, .isDecodable, .formatDescriptions)
            if decodable {
                source.video = video
                source.opaque = FramePrivacyEvidence.provesOpaque(formats)
                source.timing = SourcePrivacyTiming(await FrameTimes.read(video))
            } else {
                source.undecodableCodec = formats.first.map { MediaItem.fourCharacterCode(CMFormatDescriptionGetMediaSubType($0)) } ?? "????"
            }
            source.naturalSize = size
            source.preferredTransform = transform
            source.videoRange = range
        }
        if let audio = try await asset.loadTracks(withMediaType: .audio).first {
            source.audio = audio
            let (range, formats) = try await audio.load(.timeRange, .formatDescriptions)
            source.audioRange = range
            source.audioFormat = Self.formatKey(formats)
        }
        lock.withLock { entries[url.path] = (stamp, source) }
        return source
    }

    /// Codec, rate, channels and sample layout of each of a track's
    /// formats.
    static func formatKey(_ formats: [CMFormatDescription]) -> String {
        formats.map { format in
            guard let d = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else { return "?" }
            return "\(MediaItem.fourCharacterCode(d.mFormatID)) \(d.mSampleRate) Hz \(d.mChannelsPerFrame) ch \(d.mBitsPerChannel) bit flags \(d.mFormatFlags) frames \(d.mFramesPerPacket)"
        }.joined(separator: " | ")
    }
}

/// A tiny black movie that underlies every composition, so the video always
/// spans the whole timeline, even when it holds only titles or ends in a
/// gap. The compositor never asks for its frames.
actor BaseVideo {
    static let shared = BaseVideo()
    private var ready: URL?

    func url() async throws -> URL {
        // The temporary folder can be cleaned while the app runs.
        if let ready, FileManager.default.fileExists(atPath: ready.path) { return ready }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("TandemRender", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("base-black-v1.mov")
        if await Self.usable(url) {
            ready = url
            return url
        }
        let temporary = folder.appendingPathComponent("base-black-\(UUID().uuidString).mov")
        try await Self.write(to: temporary)
        // Another process (the CLI next to the app) may be doing the same:
        // if the shared name is taken by then, use it, or keep our own copy.
        if (try? FileManager.default.moveItem(at: temporary, to: url)) != nil || FileManager.default.fileExists(atPath: url.path) {
            if FileManager.default.fileExists(atPath: temporary.path) { try? FileManager.default.removeItem(at: temporary) }
            ready = url
        } else {
            ready = temporary
        }
        return ready!
    }

    private static func usable(_ url: URL) async -> Bool {
        guard FileManager.default.fileExists(atPath: url.path),
              let tracks = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video) else { return false }
        return !tracks.isEmpty
    }

    /// One black 64x64 frame lasting a second.
    private static func write(to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 64,
            AVVideoHeightKey: 64
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 64,
            kCVPixelBufferHeightKey as String: 64
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? RenderError.media("Couldn't write the base video.") }
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer)
        guard let buffer else { throw RenderError.media("Couldn't make a pixel buffer.") }
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer), 0, CVPixelBufferGetDataSize(buffer))
        for i in stride(from: 3, to: CVPixelBufferGetDataSize(buffer), by: 4) {
            CVPixelBufferGetBaseAddress(buffer)!.storeBytes(of: 255, toByteOffset: i, as: UInt8.self)
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
        adaptor.append(buffer, withPresentationTime: .zero)
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: 1, timescale: 1))
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? RenderError.media("Couldn't write the base video.") }
    }
}

/// Turns a render plan into AVFoundation objects.
enum CompositionAssembler {
    static func build(_ context: RenderContext) async throws -> BuiltComposition {
        let project = context.project
        // The project's own fonts first, so a font added to assets/font/
        // while the app is open is drawn from the next build on.
        ProjectFonts.registerNew(in: context.folder)
        let plan = RenderPlanner.plan(project, format: context.format, assets: context.assets)
        guard plan.duration > .zero else { throw RenderError.emptyTimeline }
        var warnings = RenderPlanner.Warnings()
        plan.warnings.forEach { warnings.add($0) }
        for font in ProjectFonts.missing(in: project, drawnOnly: true, format: context.format) {
            warnings.add(font.warning)
        }
        UnreadableInputs.warnings(in: project, folder: context.folder, format: context.format).forEach { warnings.add($0) }
        let media = Dictionary(project.media.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let clips = Dictionary(project.videoTracks.flatMap(\.clips).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let frameDuration = project.settings.frameRate.frameDuration

        // Which file each segment reads.
        func url(for segment: PlannedSegment) -> URL? {
            guard let item = media[segment.mediaID] else { return nil }
            switch segment.role {
            case .picture:
                if context.useProxies, let proxy = context.assets?.proxyURL(for: item) { return proxy }
                // The planner leaves such a clip out until its copy exists.
                if item.undecodableCodec != nil { return context.assets?.convertedURL(for: item) }
                // Twice the size, it fits the canvas like the original (the
                // compositor scales by the frame's own size), sharper.
                if let clip = clips[segment.clipID], let copy = ZoomUpscaling.copy(for: segment, clip: clip, item: item, context: context) { return copy }
                return context.folder.url(for: item)
            case .matte:
                let cutout = clips[segment.clipID]?.video?.cutout ?? Cutout()
                return context.assets?.matteURL(for: item, cutout: cutout, covering: ZoomUpscaling.sourceRange(of: segment))
            case .sound: return context.folder.url(for: item)
            case .isolatedVoice: return context.assets?.isolatedVoiceURL(for: item)
            case .separationTarget(let prompt): return context.assets?.separation(for: item, prompt: prompt)?.target
            case .separationResidual(let prompt): return context.assets?.separation(for: item, prompt: prompt)?.residual
            }
        }
        var sources: [URL: LoadedSource] = [:]
        for segment in plan.videoSegments + plan.audioSegments {
            guard let u = url(for: segment), sources[u] == nil else { continue }
            do {
                sources[u] = try await SourceCache.shared.source(for: u)
            } catch {
                warnings.add("Couldn't open \(u.lastPathComponent): \(error)")
            }
        }

        let composition = AVMutableComposition()
        // The black base spans the whole timeline.
        let baseURL = try await BaseVideo.shared.url()
        let base = try await SourceCache.shared.source(for: baseURL)
        if let baseTrack = base.video, let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try track.insertTimeRange(base.videoRange, of: baseTrack, at: .zero)
            track.scaleTimeRange(CMTimeRange(start: .zero, duration: base.videoRange.duration), toDuration: plan.duration.cmTime)
        }

        // Video pool.
        var videoTracks: [AVMutableCompositionTrack] = []
        for _ in 0..<plan.videoTrackCount {
            guard let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw RenderError.compositor("couldn't add a video track")
            }
            videoTracks.append(track)
        }
        var videoEnds = Array(repeating: Time.zero, count: videoTracks.count)
        var pictureTransforms: [String: CGAffineTransform] = [:]
        var matteTransforms: [String: CGAffineTransform] = [:]
        var pictureSources: [String: SourceTrack] = [:]
        var pictureTimings: [String: SourcePrivacyTiming] = [:]
        var matteSources: [String: SourceTrack] = [:]
        var pictureRecovery: [String: TimeRange] = [:]
        var matteRecovery: [String: TimeRange] = [:]
        var picturePlacements: [String: [SpeedPlacement]] = [:]
        var mattePlacements: [String: [SpeedPlacement]] = [:]
        for segment in plan.videoSegments.sorted(by: { $0.timeline.start < $1.timeline.start }) {
            guard let u = url(for: segment), let source = sources[u] else { continue }
            guard let assetTrack = source.video else {
                // Scanned before Tandem checked, so nothing converted it.
                if let codec = source.undecodableCodec {
                    let path = media[segment.mediaID]?.path ?? u.lastPathComponent
                    warnings.add("Left out \(path): macOS can't decode its \(MediaItem.codecName(codec)). Rescan the folder (tandem media --refresh) and Tandem converts it.")
                }
                continue
            }
            do {
                let leading = LeadingFrameCache.shared.map(for: u)
                // A freeze frame isn't on the track at all: the compositor
                // decodes its picture once and draws it on every frame. As
                // one source frame stretched, a reader or player starting
                // partway through it could stall before asking for a frame,
                // and a run of them of one proxy P-frame played black (the
                // coordinators Schedules Short, 20 Nov 2026).
                // A segment that starts on leading frames AVFoundation can't
                // decode from a seek (it shows a stale frame, or a reader
                // stalls) goes in from their keyframe; the compositor decodes
                // the frames before it directly.
                let bad: (timeline: TimeRange, rest: PlannedSegment?)? = segment.freeze
                    ? (segment.timeline, nil)
                    : leading.flatMap { Self.undecodableStart(of: segment, in: $0) }
                // On the track: the segment, or what's left of it past
                // leading frames the compositor decodes itself.
                let placed: PlannedSegment? = bad == nil ? segment : bad?.rest
                var placement: SpeedPlacement?
                if let placed {
                    let lead = Self.speedLead(for: placed, timing: source.timing, frameDuration: frameDuration)
                    try insert(placed, into: videoTracks[segment.track], from: assetTrack, available: source.videoRange,
                               end: &videoEnds[segment.track], holdLastFrame: true, frameDuration: frameDuration, timing: source.timing, lead: lead)
                    if placed.speed != 1, !placed.freeze, !source.timing.protectsEveryFrame {
                        placement = SpeedPlacement(timeline: placed.timeline, sourceStart: placed.sourceStart, speed: placed.speed, lead: lead, timing: source.timing)
                    }
                }
                let direct = SourceTrack(url: u, asset: source.asset, track: assetTrack, timeRange: source.videoRange, leading: leading, alpha: segment.alpha, opaque: source.opaque)
                if segment.role == .picture {
                    pictureTransforms[segment.clipID] = source.preferredTransform
                    pictureSources[segment.clipID] = direct
                    pictureTimings[segment.clipID] = source.timing
                    pictureRecovery[segment.clipID] = bad?.timeline
                    if let placement { picturePlacements[segment.clipID, default: []].append(placement) }
                } else {
                    matteTransforms[segment.clipID] = source.preferredTransform
                    matteSources[segment.clipID] = direct
                    matteRecovery[segment.clipID] = bad?.timeline
                    if let placement { mattePlacements[segment.clipID, default: []].append(placement) }
                }
            } catch {
                warnings.add("Couldn't place \(u.lastPathComponent) for clip \(segment.clipID): \(error)")
            }
        }

        // Sound. First the file each segment plays: a pitch shift plays a
        // rendered copy that starts at the segment's source start.
        struct Sound {
            var segment: PlannedSegment
            var file: String
            var sourceTrack: AVAssetTrack
            var available: CMTimeRange
            var sourceStart: Time
        }
        var sounds: [Sound] = []
        let audioClips = Dictionary(project.audioTracks.flatMap(\.clips).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for planned in plan.audioSegments.sorted(by: { $0.timeline.start < $1.timeline.start }) {
            guard let u = url(for: planned), let source = sources[u], let assetTrack = source.audio else {
                if url(for: planned) != nil { warnings.add("No sound in the file for clip \(planned.clipID).") }
                continue
            }
            var sound = Sound(segment: planned, file: u.lastPathComponent, sourceTrack: assetTrack, available: source.audioRange, sourceStart: planned.sourceStart)
            sound.segment.format = source.audioFormat
            // Dynamics first, over the whole file, then any pitch shift
            // from what they made.
            var playing = (url: u, segment: planned)
            let dynamics = audioClips[planned.clipID].map { AudioEffects.effects(of: $0, registry: context.effects) } ?? []
            if !planned.freeze, !dynamics.isEmpty {
                do {
                    let processed = try await AudioEffects.file(source: u, levelDB: planned.levelDB, effects: dynamics, registry: context.effects)
                    let loaded = try await SourceCache.shared.source(for: processed)
                    if let processedTrack = loaded.audio {
                        // The processed file starts where the source's sound does.
                        let start = Time(cmTime: loaded.audioRange.start) + planned.sourceStart - Time(cmTime: source.audioRange.start)
                        sound.sourceTrack = processedTrack
                        sound.available = loaded.audioRange
                        sound.sourceStart = start
                        sound.segment.format = loaded.audioFormat
                        playing = (processed, planned)
                        playing.segment.sourceStart = start
                    }
                } catch {
                    let names = dynamics.compactMap { context.effects.definition($0.type)?.name.lowercased() }
                    warnings.add("Couldn't run the \(names.joined(separator: " and ")) on clip \(planned.clipID), playing it as it is: \(error)")
                }
            }
            if !planned.freeze, let clip = audioClips[planned.clipID], let effect = PitchShift.effect(of: clip, registry: context.effects) {
                do {
                    let pitched = try await PitchShift.file(for: playing.segment, clip: clip, effect: effect, source: playing.url, registry: context.effects)
                    let shifted = try await SourceCache.shared.source(for: pitched)
                    if let shiftedTrack = shifted.audio {
                        sound.sourceTrack = shiftedTrack
                        sound.available = shifted.audioRange
                        sound.sourceStart = Time(cmTime: shifted.audioRange.start)
                        sound.segment.format = shifted.audioFormat
                    }
                } catch {
                    warnings.add("Couldn't shift the pitch of clip \(planned.clipID), playing it as it is: \(error)")
                }
            }
            sounds.append(sound)
        }

        // The audio pool, now that each segment's format is known: a track
        // keeps to one format (see `RenderPlanner.assignTracks`). Each
        // track's gain is applied to its samples by a tap on its mix input,
        // not by AVAudioMix's volume ramps, which lag (see `GainTap`).
        var soundSegments = sounds.map(\.segment)
        let audioTrackCount = RenderPlanner.assignTracks(&soundSegments)
        var audioTracks: [AVMutableCompositionTrack] = []
        for _ in 0..<audioTrackCount {
            guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw RenderError.compositor("couldn't add an audio track")
            }
            audioTracks.append(track)
        }
        var audioEnds = Array(repeating: Time.zero, count: audioTrackCount)
        var placedSound = Array(repeating: [PlannedSegment](), count: audioTrackCount)
        for (sound, segment) in zip(sounds, soundSegments) {
            var placed = segment
            placed.sourceStart = sound.sourceStart
            do {
                try insert(placed, into: audioTracks[segment.track], from: sound.sourceTrack, available: sound.available,
                           end: &audioEnds[segment.track], holdLastFrame: false, frameDuration: frameDuration)
                placedSound[segment.track].append(segment)
            } catch {
                warnings.add("Couldn't place \(sound.file) for clip \(segment.clipID): \(error)")
            }
        }
        let audioGains = placedSound.map { segments in
            TrackGain(context.flatAudioGain ? segments.map(\.flattened) : segments, frameDuration: frameDuration)
        }
        var mixParameters: [AVMutableAudioMixInputParameters] = []
        for (track, gain) in zip(audioTracks, audioGains) {
            let parameters = AVMutableAudioMixInputParameters(track: track)
            // Speed changes keep their pitch.
            parameters.audioTimePitchAlgorithm = .spectral
            parameters.audioTapProcessor = try GainTap.make(gain)
            mixParameters.append(parameters)
        }
        let audioMix = AVMutableAudioMix()
        audioMix.inputParameters = mixParameters

        // The compositor's view of the clips.
        var sceneClips = RenderEngine.sceneClips(project, folder: context.folder)
        for id in Array(sceneClips.keys) {
            guard var clip = sceneClips[id], !clip.redactions.isEmpty,
                  let item = clip.media, item.kind == .video, !item.variableFrameRate else { continue }
            // The same actual file clock selects held samples and protects
            // their pixels. An unreadable table must remain conservative in
            // both paths, even if a later retry could read it.
            let timing = pictureTimings[id] ?? .allFrames
            clip.privacyTiming = timing
            clip.redactions = clip.redactions.map { scope in
                var expanded = scope
                expanded.sources = timing.expanding(scope.sources, media: item, frame: frameDuration)
                return expanded
            }
            sceneClips[id] = clip
        }
        for (id, transform) in pictureTransforms { sceneClips[id]?.pictureTransform = transform }
        for (id, transform) in matteTransforms { sceneClips[id]?.matteTransform = transform }
        for (id, source) in pictureSources { sceneClips[id]?.picture = source }
        for (id, source) in matteSources { sceneClips[id]?.matte = source }
        for (id, range) in pictureRecovery { sceneClips[id]?.pictureRecovery = range }
        for (id, range) in matteRecovery { sceneClips[id]?.matteRecovery = range }
        for (id, placements) in picturePlacements { sceneClips[id]?.picturePlacements = placements }
        for (id, placements) in mattePlacements { sceneClips[id]?.mattePlacements = placements }
        let canvas = context.renderSize
        let scene = RenderScene(
            canvas: canvas, frameDuration: frameDuration, format: context.format,
            clips: sceneClips, registry: context.effects, folder: context.folder,
            recovery: .shared, overrides: context.liveOverrides, collectPrivacyEvidence: context.collectPrivacyEvidence
        )
        let trackIDs = videoTracks.map(\.trackID)
        let videoComposition = AVMutableVideoComposition()
        videoComposition.customVideoCompositorClass = TandemCompositor.self
        videoComposition.renderSize = canvas
        let rate = project.settings.frameRate
        videoComposition.frameDuration = CMTime(value: rate.denominator, timescale: CMTimeScale(rate.numerator))
        // No colour properties here: with them AVFoundation hands the
        // compositor every source frame tagged BT.709 without converting
        // it, so BT.601 footage (Mike's camera) decoded with the wrong
        // matrix (red 180/40/50 came out 192/54/48). Frames keep their own
        // tags, and the compositor tags its output BT.709 itself.
        videoComposition.instructions = plan.instructions.map {
            TandemInstruction(range: $0.range, stack: $0.stack, scene: scene, trackIDs: trackIDs)
        }
        // An AVPlayer given a video composition AVFoundation finds invalid
        // shows no picture at all and says nothing, while exports and
        // stills render as usual (the coordinators Shorts, 20 Nov 2026). So
        // it's checked here, and a problem shows in the viewer's status bar
        // and in what `tandem frame` prints.
        if let problem = await Self.invalidity(of: videoComposition, in: composition) {
            warnings.add("The viewer can't play this cut: AVFoundation finds \(problem). Exports and stills still render.")
        }

        var built = BuiltComposition(
            composition: composition,
            videoComposition: videoComposition,
            audioMix: audioMix,
            renderSize: canvas,
            duration: plan.duration,
            warnings: warnings.list
        )
        built.audioGains = audioGains
        return built
    }

    /// What AVFoundation's own check finds wrong with a video composition,
    /// or nil when it plays.
    static func invalidity(of videoComposition: AVVideoComposition, in composition: AVComposition) async -> String? {
        final class Problems: NSObject, AVVideoCompositionValidationHandling, @unchecked Sendable {
            var found: [String] = []
            func span(_ range: CMTimeRange) -> String {
                String(format: "%.4f-%.4f s", range.start.seconds, range.end.seconds)
            }
            func videoComposition(_ videoComposition: AVVideoComposition, shouldContinueValidatingAfterFindingInvalidValueForKey key: String) -> Bool {
                found.append("an invalid \(key)")
                return true
            }
            func videoComposition(_ videoComposition: AVVideoComposition, shouldContinueValidatingAfterFindingEmptyTimeRange timeRange: CMTimeRange) -> Bool {
                found.append("no instruction for \(span(timeRange))")
                return true
            }
            func videoComposition(_ videoComposition: AVVideoComposition, shouldContinueValidatingAfterFindingInvalidTimeRangeIn videoCompositionInstruction: any AVVideoCompositionInstructionProtocol) -> Bool {
                found.append("an instruction with a bad time range, \(span(videoCompositionInstruction.timeRange))")
                return true
            }
            func videoComposition(_ videoComposition: AVVideoComposition, shouldContinueValidatingAfterFindingInvalidTrackIDIn videoCompositionInstruction: any AVVideoCompositionInstructionProtocol, layerInstruction: AVVideoCompositionLayerInstruction, asset: AVAsset) -> Bool {
                found.append("an instruction naming a missing track at \(span(videoCompositionInstruction.timeRange))")
                return true
            }
        }
        let problems = Problems()
        let range = CMTimeRange(start: .zero, duration: composition.duration)
        guard let valid = try? await videoComposition.isValid(for: composition, timeRange: range, validationDelegate: problems), !valid else { return nil }
        return problems.found.isEmpty ? "it invalid" : problems.found.prefix(3).joined(separator: "; ")
    }

    /// How far inside a file frame a frame of a picture at another speed
    /// must land for an AVAssetReader to show that file frame. Reading a
    /// scaled edit, it works out a file time between 10 and 100 µs short of
    /// the real one (stills and the player don't), so a frame landing on a
    /// file frame's start (at 1.5x, every other frame of a 30 fps file in a
    /// 30 fps project) came out as the file frame before in exports and the
    /// check. Twice the worst seen, and well under any real file frame.
    static let speedMargin = Time(seconds: 0.0002)

    /// How a picture segment at another speed was placed (`insert`): `lead`
    /// later in its file than its clip says, so its frames land inside
    /// their file frames. The compositor decodes the frames that still land
    /// too near an edge itself (`landsInside`).
    struct SpeedPlacement: Sendable {
        var timeline: TimeRange
        /// The file time at `timeline.start`, as the clip says, and the speed.
        var sourceStart: Time
        var speed: Double
        var lead: Time
        var timing: SourcePrivacyTiming

        /// The file time the clip shows at `time` (`Clip.pictureTime`,
        /// without holds, which the compositor draws anyway).
        func source(at time: Time) -> Time {
            sourceStart + (time - timeline.start).scaled(by: speed)
        }

        /// Whether the frame at `time` lands far enough inside the file
        /// frame it should show for every path to show that one.
        func landsInside(at time: Time) -> Bool {
            CompositionAssembler.landsInside(source(at: time), lead: lead, timing: timing)
        }
    }

    /// Whether file time `time`, placed `lead` later, is at least
    /// `speedMargin` inside the file frame showing at `time`. Before the
    /// file's first frame or in its last one it's that frame anyway (the
    /// track holds them past the file's ends).
    static func landsInside(_ time: Time, lead: Time, timing: SourcePrivacyTiming) -> Bool {
        guard let (start, next) = timing.frame(at: time) else { return true }
        let into = time - start
        guard into >= .zero else { return true }
        guard into + lead >= speedMargin else { return false }
        guard let next else { return true }
        return next - time - lead >= speedMargin
    }

    /// The lead for a picture segment at another speed: the smallest that
    /// lands the most of its frames well inside the file frames they show.
    /// No single lead does for every frame where the file's frames and the
    /// project's don't line up (a 29.97 fps file at 1.5x in a 30 fps
    /// project); the compositor decodes the rest itself.
    static func speedLead(for segment: PlannedSegment, timing: SourcePrivacyTiming, frameDuration: Time) -> Time {
        let speed = segment.speed > 0 ? segment.speed : 1
        guard speed != 1, !segment.freeze, frameDuration > .zero, !timing.protectsEveryFrame else { return .zero }
        // Each frame's leads that keep it inside, as an interval; the lead
        // is the smallest point in the most of them.
        var events: [(at: Time, change: Int)] = []
        var index = (segment.timeline.start.flicks + frameDuration.flicks - 1).floorDivided(by: frameDuration.flicks)
        while true {
            let time = Time(flicks: index * frameDuration.flicks)
            guard time < segment.timeline.end else { break }
            index += 1
            if segment.holds.contains(where: { $0.timeline.contains(time) }) { continue }
            let source = segment.sourceStart + (time - segment.timeline.start).scaled(by: speed)
            guard let (start, next) = timing.frame(at: source), source >= start else { continue }
            let low = max(.zero, speedMargin - (source - start))
            let high = next.map { $0 - source - speedMargin }
            if let high, high < low { continue }
            events.append((low, 1))
            if let high { events.append((high, -1)) }
        }
        // Openings before closings at the same lead: the intervals are closed.
        events.sort { $0.at != $1.at ? $0.at < $1.at : $0.change > $1.change }
        var count = 0, best = 0
        var lead = Time.zero
        for event in events {
            count += event.change
            if count > best {
                best = count
                lead = event.at
            }
        }
        return lead
    }

    /// When a segment starts on leading frames AVFoundation can't decode
    /// from a seek: the stretch of timeline until their keyframe (the whole
    /// segment for a freeze frame), and the rest of the segment, starting
    /// on that keyframe, if any is left.
    static func undecodableStart(of segment: PlannedSegment, in map: LeadingFrameMap) -> (timeline: TimeRange, rest: PlannedSegment?)? {
        // A segment that starts before the file holds its first frame,
        // so the file's first frames are what it starts on.
        guard let window = map.window(containing: max(segment.sourceStart, .zero)) else { return nil }
        if segment.freeze { return (segment.timeline, nil) }
        let speed = segment.speed > 0 ? segment.speed : 1
        let source = window.end - segment.sourceStart
        let length = speed == 1 ? source : source.scaled(by: 1 / speed)
        let end = min(segment.timeline.start + length, segment.timeline.end)
        var rest: PlannedSegment?
        if end < segment.timeline.end {
            var after = segment
            after.timeline = TimeRange(start: end, end: segment.timeline.end)
            after.sourceStart = window.end
            rest = after
        }
        return (TimeRange(start: segment.timeline.start, end: end), rest)
    }

    /// Places one segment on its composition track: speed through
    /// `scaleTimeRange`, frozen sound as one frame stretched (frozen
    /// pictures stay off the tracks, see `build`), and media
    /// that runs out holding its first or last frame (video, for a
    /// transition past the file's ends) or going quiet (audio).
    static func insert(
        _ segment: PlannedSegment,
        into track: AVMutableCompositionTrack,
        from source: AVAssetTrack,
        available: CMTimeRange,
        end trackEnd: inout Time,
        holdLastFrame: Bool,
        frameDuration: Time,
        timing: SourcePrivacyTiming = .allFrames,
        lead: Time = .zero
    ) throws {
        let start = segment.timeline.start
        let end = segment.timeline.end
        guard end > start else { return }
        if trackEnd < start {
            track.insertEmptyTimeRange(CMTimeRange(start: trackEnd.cmTime, end: start.cmTime))
        }
        let first = Time(cmTime: available.start)
        let last = Time(cmTime: available.end)
        let frame = min(frameDuration, max(last - first, Time(flicks: 1)))
        let still = min(Time(seconds: 0.001), frame)
        func heldSample(at requested: Time) -> TimeRange {
            if let sample = timing.slice(at: requested, within: TimeRange(start: first, end: last)) {
                let duration = min(still, sample.duration)
                return TimeRange(start: min(max(requested, sample.start), sample.end - duration), duration: duration)
            }
            return TimeRange(start: min(max(requested, first), last - still), duration: still)
        }

        // Frames held over a flash (`Clip.holds`) aren't on the track: it
        // plays straight through them, and the compositor draws the held
        // frame itself (`FrameComposer.frame`), as it does a freeze. Each
        // used to be a millisecond of one sample stretched over the hold,
        // and after it readers and the player kept handing over that stale
        // sample, or one a few frames behind, for frames after the hold
        // ended: on an 8-bit HLG file an export showed the file's frame 44
        // where a still showed 47, and the player held a 2x clip's held
        // frame a frame longer than the export. Played straight through,
        // nothing on the track jumps, so there's nothing to catch up on.
        if segment.freeze {
            let sample = holdLastFrame ? heldSample(at: segment.sourceStart)
                : TimeRange(start: min(max(segment.sourceStart, first), last - frame), duration: frame)
            try track.insertTimeRange(sample.cmTimeRange, of: source, at: start.cmTime)
            track.scaleTimeRange(TimeRange(start: start, duration: sample.duration).cmTimeRange, toDuration: (end - start).cmTime)
            trackEnd = end
            return
        }

        let speed = segment.speed > 0 ? segment.speed : 1
        let wanted = speed == 1 ? end - start : (end - start).scaled(by: speed)
        var sourceStart = segment.sourceStart
        // A picture at another speed goes on a little later in its file
        // (`speedLead`), so each frame lands inside the file frame its clip
        // says, not on its edge.
        sourceStart += lead
        var position = start
        if sourceStart < first {
            // Asked for time before the file starts: video holds its first
            // frame (a transition into a clip used from its first frame);
            // an audio track starting a few samples in leaves that bit empty.
            let skipped = first - sourceStart
            let skippedTimeline = speed == 1 ? skipped : skipped.scaled(by: 1 / speed)
            let gap = min(skippedTimeline, end - start)
            if holdLastFrame && last - still >= first {
                let sample = heldSample(at: first)
                try track.insertTimeRange(sample.cmTimeRange, of: source, at: position.cmTime)
                track.scaleTimeRange(TimeRange(start: position, duration: sample.duration).cmTimeRange, toDuration: gap.cmTime)
            } else {
                track.insertEmptyTimeRange(TimeRange(start: position, duration: gap).cmTimeRange)
            }
            position += gap
            sourceStart = first
        }
        let usable = min(wanted - (position - start).scaled(by: speed), last - sourceStart)
        if usable > .zero {
            try track.insertTimeRange(TimeRange(start: sourceStart, duration: usable).cmTimeRange, of: source, at: position.cmTime)
            let timeline: Time
            if position == start && usable == wanted {
                timeline = end - start
            } else {
                timeline = speed == 1 ? usable : usable.scaled(by: 1 / speed)
            }
            if timeline != usable {
                track.scaleTimeRange(TimeRange(start: position, duration: usable).cmTimeRange, toDuration: min(timeline, end - position).cmTime)
            }
            position += min(timeline, end - position)
        }
        if position < end {
            if holdLastFrame && last - still >= first {
                let sample = heldSample(at: last - Time(flicks: 1))
                try track.insertTimeRange(sample.cmTimeRange, of: source, at: position.cmTime)
                track.scaleTimeRange(TimeRange(start: position, duration: sample.duration).cmTimeRange, toDuration: (end - position).cmTime)
            } else {
                track.insertEmptyTimeRange(TimeRange(start: position, end: end).cmTimeRange)
            }
        }
        trackEnd = end
    }
}
