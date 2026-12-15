import AVFoundation
import Foundation
import TandemCore

/// Background analysis for one project folder: thumbnails, waveforms,
/// loudness, proxies, transcripts, cutout mattes and isolated voice. Results
/// are cached under `.tandem/cache`, keyed by the file's fingerprint, the
/// analysis kind, its algorithm version and its settings, so they survive
/// renames and are rebuilt when the algorithm changes.
///
/// Reads (`transcript(for:)`, `proxyURL(for:)`...) are synchronous and only
/// look at the cache: nil means "not made yet". `request` and
/// `requestDefaults` queue the work; `observe` reports progress.
public final class MediaAnalysis: @unchecked Sendable {
    public let folder: ProjectFolder
    public let cache: AnalysisCache
    let scheduler: JobScheduler

    private let lock = NSLock()
    private var storedSettings: AnalysisSettings
    private var storedRVMStore = RVMModelStore.standard
    private var storedBarkStore = BarkModelStore.standard
    private var storedFFmpeg = FFmpeg.locate()
    /// Requests for the picture of a file that's still being converted,
    /// by media ID: submitted once its `converted` copy lands.
    private var afterConversion: [String: [(kind: AnalysisKind, item: MediaItem, priority: JobPriority, settings: AnalysisSettings?)]] = [:]
    /// Exports waiting on each upscale job, so one stopping cancels the
    /// job only when nobody else is waiting for it.
    private var upscaleWaiters: [String: Int] = [:]
    /// Jobs making mattes of stretches (`submitMatteSpan`), so ones the
    /// edit no longer plays can be dropped before they start.
    private var matteSpanJobs: Set<String> = []
    /// Stretch mattes of files still being converted, by media ID:
    /// submitted once the converted copy lands.
    private var spansAfterConversion: [String: [(span: UpscaleSpan, priority: JobPriority, settings: AnalysisSettings?)]] = [:]
    /// Fingerprints computed for items that didn't carry one, by path.
    private var fingerprints: [String: (stat: FileStat, value: String)] = [:]
    /// Decoded transcripts and waveforms by cache key, and transcripts
    /// aligned to their waveforms.
    private let decoded = NSCache<NSString, DecodedResult>()

    public convenience init(folder: ProjectFolder) {
        self.init(folder: folder, settings: .standard)
    }

    /// - Parameters:
    ///   - encoderLock: shared with exports so they take turns on the
    ///     hardware encoder. Tests pass their own.
    public init(folder: ProjectFolder, settings: AnalysisSettings = .standard, cacheSizeLimit: Int64 = AnalysisCache.defaultSizeLimit, encoderLock: EncoderLock = .shared) {
        self.folder = folder
        storedSettings = settings
        cache = AnalysisCache(folder: folder, sizeLimit: cacheSizeLimit)
        scheduler = JobScheduler(encoderLock: encoderLock)
        decoded.countLimit = 64
        // Leftovers from a crash; never touches anything being written now.
        let cache = self.cache
        DispatchQueue.global(qos: .background).async { cache.removeStaleTemporaryFolders() }
    }

    /// How analyses are made. Changing a setting makes the affected kinds
    /// look uncached (their keys change); request them again to rebuild.
    public var settings: AnalysisSettings {
        get { lock.withLock { storedSettings } }
        set { lock.withLock { storedSettings = newValue } }
    }

    /// Where RVM mattes get their model. Tests point it elsewhere.
    var rvmStore: RVMModelStore {
        get { lock.withLock { storedRVMStore } }
        set { lock.withLock { storedRVMStore = newValue } }
    }

    /// Where Bark transcripts get their model. Tests point it elsewhere.
    var barkStore: BarkModelStore {
        get { lock.withLock { storedBarkStore } }
        set { lock.withLock { storedBarkStore = newValue } }
    }

    /// Whether transcripts wait for Bark's model to download rather than
    /// have SpeechAnalyzer stand in meanwhile. `tandem` commands turn it on:
    /// they exit when they're done, which would end the download, so the
    /// app's way (download in the background, remake the transcript once
    /// it's here) would never get there.
    public var waitsForTranscriptModel: Bool {
        get { lock.withLock { storedBarkStore.waitsForModel } }
        set { lock.withLock { storedBarkStore.waitsForModel = newValue } }
    }

    /// Converts video macOS can't decode; nil when it isn't installed.
    var ffmpeg: FFmpeg? {
        get { lock.withLock { storedFFmpeg } }
        set { lock.withLock { storedFFmpeg = newValue } }
    }

    // MARK: - Cached results

    /// The transcript with its word edges pulled in to the voice by the
    /// file's waveform (`TranscriptAlignment`), which is what everything
    /// that finds pauses or places words on the timeline wants. Until the
    /// waveform is made, the transcript as the engine timed it.
    public func transcript(for item: MediaItem) -> Transcript? {
        guard let raw = rawTranscript(for: item) else { return nil }
        // Keyed by both results, so a replaced transcript or a waveform that
        // lands later makes a fresh copy, and by the pass's version.
        guard let transcriptKey = cacheKey(.transcript, for: item), let waveformKey = cacheKey(.waveform, for: item),
              let waveform = waveform(for: item) else { return raw }
        let memoKey = "aligned-\(TranscriptAlignment.version)/\(transcriptKey)/\(waveformKey)" as NSString
        // The copy remembers what it was made from (`rawTranscript` reads
        // the entry there now), so it follows a transcript replaced under
        // the same key.
        if let hit = decoded.object(forKey: memoKey)?.value as? (raw: Transcript, aligned: Transcript), hit.raw == raw { return hit.aligned }
        let aligned = raw.aligned(to: waveform)
        decoded.setObject(DecodedResult((raw: raw, aligned: aligned)), forKey: memoKey)
        return aligned
    }

    /// The transcript exactly as it's cached: the engine's own word times,
    /// which run end to end and swallow the pauses.
    public func rawTranscript(for item: MediaItem) -> Transcript? {
        decodedResult(.transcript, for: item) { TranscriptJob.read(from: $0) }
    }

    public func waveform(for item: MediaItem) -> Waveform? {
        decodedResult(.waveform, for: item) { WaveformJob.read(from: $0) }
    }

    public func loudness(for item: MediaItem) -> Loudness? {
        entryFolder(.loudness, for: item).flatMap { LoudnessJob.read(from: $0) }
    }

    /// The strip and the folder its files are relative to.
    public func thumbnails(for item: MediaItem) -> (strip: ThumbnailStrip, folder: URL)? {
        guard let folder = entryFolder(.thumbnails, for: item), let strip = ThumbnailJob.read(from: folder) else { return nil }
        return (strip, folder)
    }

    /// 1080p HEVC with the source's exact frame times (video only): P-frames
    /// with a keyframe every `proxyKeyFrameInterval` frames, no reordering.
    /// HEVC with alpha for video with alpha.
    public func proxyURL(for item: MediaItem) -> URL? {
        entryFolder(.proxy, for: item)?.appendingPathComponent(ProxyJob.file)
    }

    /// Greyscale HEVC matte with the source's exact frame times: the luma
    /// of full-range frames is the alpha (0 background, 255 person).
    public func matteURL(for item: MediaItem) -> URL? {
        matte(for: item, settings: settings)
    }

    /// The matte made in a particular mode, if it has been.
    public func matteURL(for item: MediaItem, mode: CutoutMode) -> URL? {
        var settings = self.settings
        settings.matteMode = mode
        return matte(for: item, settings: settings)
    }

    /// True while the matte served is a stand-in from before an RVM version
    /// change (or a stock matte standing in for a custom RVM model that is
    /// still building or fell back to Vision); exports say so.
    public func matteIsStandIn(for item: MediaItem) -> Bool {
        let resolved = resolvedSettings(for: .matte, settings: settings)
        if let folder = entryFolder(.matte, for: item, settings: resolved),
           !(resolved.rvmCustomModel != nil && MatteFallback.read(from: folder) != nil) {
            return false
        }
        return standInMatteURL(for: item, resolved: resolved) != nil
    }

    /// Which mattes are served for `item`, in both cutout modes, so a cached
    /// check knows the picture changed when a stand-in or the new one
    /// arrives. Each by its entry folder's inode and creation time as well as
    /// its name: a fallback rebuilt under the same key commits a new folder
    /// (as `decodedResult` tells them apart).
    public func servedMatte(for item: MediaItem) -> String? {
        let mattes = [matteURL(for: item), matteURL(for: item, mode: .person)].map { url -> String in
            guard let folder = url?.deletingLastPathComponent() else { return "-" }
            var info = stat()
            guard stat(folder.path, &info) == 0 else { return folder.lastPathComponent }
            return "\(folder.lastPathComponent)/\(info.st_ino)-\(info.st_birthtimespec.tv_sec).\(info.st_birthtimespec.tv_nsec)"
        }
        // Stretches count until the whole file's current matte is made: a
        // clip there is cut out from one as soon as it lands.
        let spans = servedMatteSpans(for: item)
        if mattes == ["-", "-"] && spans.isEmpty { return nil }
        return (mattes + spans).joined(separator: "|")
    }

    /// Older/stock RVM settings that can stand in while a newer or custom RVM
    /// matte is still building (or if a custom model fell back to Vision).
    private func standInMatteSettings(for resolved: AnalysisSettings) -> [AnalysisSettings] {
        guard resolved.matteModel == .robustVideoMatting else { return [] }
        var candidates: [AnalysisSettings] = []
        if resolved.rvmCustomModel != nil {
            var stock = resolved
            stock.rvmCustomModel = nil
            stock.matteVersion = RVMMatte.version
            candidates.append(stock)
            if stock.matteCleanPlate, RVMMatte.version > 2 {
                stock.matteVersion = RVMMatte.version - 1
                candidates.append(stock)
            }
        } else if resolved.matteCleanPlate, RVMMatte.version > 2 {
            var previous = resolved
            previous.matteVersion = RVMMatte.version - 1
            candidates.append(previous)
        }
        return candidates
    }

    /// A cached stand-in RVM matte (whole file, or a stretch covering `range`
    /// when supplied). Skips Vision fallbacks so a broken custom model never
    /// prefers an old Vision fallback over a real RVM matte.
    private func standInMatteURL(for item: MediaItem, resolved: AnalysisSettings, covering range: TimeRange? = nil) -> URL? {
        for candidate in standInMatteSettings(for: resolved) {
            if let folder = entryFolder(.matte, for: item, settings: candidate),
               MatteFallback.read(from: folder) == nil {
                return folder.appendingPathComponent(MatteJob.file)
            }
            if let range,
               let span = matteSpanURL(for: item, settings: candidate, covering: range, current: true, excludingFallbacks: true) {
                return span
            }
        }
        return nil
    }

    /// The matte for these settings, or while it's being made after an RVM
    /// version change (or installing a local custom RVM model), the previous
    /// RVM matte. When a custom model fails and falls back to Vision, any
    /// cached stock RVM matte still serves ahead of the Vision fallback.
    private func matte(for item: MediaItem, settings: AnalysisSettings) -> URL? {
        let resolved = resolvedSettings(for: .matte, settings: settings)
        if let folder = entryFolder(.matte, for: item, settings: resolved) {
            if resolved.rvmCustomModel != nil, MatteFallback.read(from: folder) != nil,
               let standIn = standInMatteURL(for: item, resolved: resolved) {
                return standIn
            }
            return folder.appendingPathComponent(MatteJob.file)
        }
        return standInMatteURL(for: item, resolved: resolved)
    }

    /// 48 kHz ALAC, same length as the source audio and lined up to the
    /// sample (the unit's latency is already removed).
    public func isolatedVoiceURL(for item: MediaItem) -> URL? {
        entryFolder(.isolatedVoice, for: item)?.appendingPathComponent(IsolatedVoiceJob.file)
    }

    /// For a file macOS can't decode (`undecodableCodec`): its HEVC copy,
    /// alpha kept, at the original's size and frame times. Video only.
    public func convertedURL(for item: MediaItem) -> URL? {
        guard AnalysisKind.converted.applies(to: item) else { return nil }
        return entryFolder(.converted, for: item)?.appendingPathComponent(ConvertJob.file)
    }

    public func isCached(_ kind: AnalysisKind, for item: MediaItem) -> Bool {
        guard let key = cacheKey(kind, for: item) else { return false }
        return cache.contains(kind: kind, key: key) && !needsRebuild(kind, key: key, settings: settings)
    }

    /// A matte Vision made in RVM's place (`MatteFallback`) is due for a
    /// rebuild once the RVM model file has changed since: it arrived, or
    /// was replaced. Until then it keeps serving, and if the rebuild falls
    /// back again it records the new state, so there's one try per change.
    /// A transcript SpeechAnalyzer made in Bark's place (`TranscriptFallback`)
    /// goes the same way once Bark's model is ready (or ready again).
    func needsRebuild(_ kind: AnalysisKind, key: String, settings: AnalysisSettings) -> Bool {
        switch kind {
        case .matte where settings.matteModel == .robustVideoMatting:
            guard let folder = cache.lookup(kind: kind, key: key),
                  let fallback = MatteFallback.read(from: folder) else { return false }
            return fallback.model != rvmStore.stamp()
        case .transcript where settings.usesBark:
            guard let folder = cache.lookup(kind: kind, key: key),
                  let fallback = TranscriptFallback.read(from: folder) else { return false }
            return fallback.model != barkStore.stamp()
        default:
            return false
        }
    }

    /// Attaches the active custom RVM model's content ID to matte settings so
    /// every cache lookup, job submission and span check agrees on the key.
    /// Requests naming a specific `matteVersion` (stand-in lookups) stay on
    /// stock RVM.
    private func resolvedSettings(for kind: AnalysisKind, settings: AnalysisSettings?) -> AnalysisSettings {
        var resolved = settings ?? self.settings
        if kind == .matte, resolved.matteModel == .robustVideoMatting,
           resolved.matteVersion == nil, resolved.rvmCustomModel == nil {
            resolved.rvmCustomModel = rvmStore.customModelID()
        }
        return resolved
    }

    /// The cache key for one analysis of one item, or nil when the file
    /// can't be read.
    public func cacheKey(_ kind: AnalysisKind, for item: MediaItem, settings: AnalysisSettings? = nil) -> String? {
        guard let fingerprint = fingerprint(for: item) else { return nil }
        let settings = resolvedSettings(for: kind, settings: settings)
        return AnalysisCache.key(fingerprint: fingerprint, kind: kind, algorithmVersion: kind.algorithmVersion, settings: settings.canonical(for: kind, item: item))
    }

    // MARK: - Requests

    /// Queues one analysis. Cheap if the result is already cached.
    public func request(_ kind: AnalysisKind, for item: MediaItem, priority: JobPriority = .background) {
        submit(kind, for: item, priority: priority)
    }

    /// Queues one analysis and returns its job ID, or nil when there's
    /// nothing to do (cached, not applicable or unreadable).
    ///
    /// - Parameter settings: make it with other settings than the current
    ///   ones, for example a `.person` matte for a clip whose cutout mode
    ///   asks for one (read it back with `matteURL(for:mode:)`).
    ///
    /// For a file macOS can't decode, the kinds that read the picture
    /// (thumbnails, proxy, matte) are made from its converted copy: asking
    /// for one before the copy exists queues the conversion, returns its job
    /// ID, and queues the kind asked for once the copy lands.
    @discardableResult
    public func submit(_ kind: AnalysisKind, for item: MediaItem, priority: JobPriority = .background, settings requested: AnalysisSettings? = nil) -> String? {
        guard kind.applies(to: item), kind != .upscale, let fingerprint = fingerprint(for: item) else { return nil }
        // A transcript is read aligned to the file's waveform, so asking for
        // one asks for that too (it's quick, and usually made already).
        if kind == .transcript { submit(.waveform, for: item, priority: priority) }
        let settings = resolvedSettings(for: kind, settings: requested)
        let canonical = settings.canonical(for: kind, item: item)
        let key = AnalysisCache.key(fingerprint: fingerprint, kind: kind, algorithmVersion: kind.algorithmVersion, settings: canonical)
        guard !cache.contains(kind: kind, key: key) || needsRebuild(kind, key: key, settings: settings) else {
            // A SpeechAnalyzer stand-in waits for Bark's model; if its
            // download failed, asking again is what tries it again.
            if kind == .transcript, settings.usesBark, barkStore.autoPrepare, let folder = cache.lookup(kind: kind, key: key),
               TranscriptFallback.read(from: folder) != nil {
                let store = barkStore
                Task { await BarkModelPreparer.shared.start(store) }
            }
            return nil
        }
        let source = folder.url(for: item)
        let input: URL
        if kind.readsPicture, AnalysisKind.converted.applies(to: item) {
            guard let converted = convertedURL(for: item) else {
                lock.withLock {
                    var waiting = afterConversion[item.id] ?? []
                    if !waiting.contains(where: { $0.kind == kind && $0.settings == requested }) { waiting.append((kind, item, priority, requested)) }
                    afterConversion[item.id] = waiting
                }
                if let id = submit(.converted, for: item, priority: priority) { return id }
                // It was converted a moment ago, after the look above.
                conversionFinished(item, succeeded: true)
                return convertedURL(for: item) == nil ? nil : submit(kind, for: item, priority: priority, settings: requested)
            }
            input = converted
        } else {
            input = source
        }
        let cache = self.cache
        let rvmStore = self.rvmStore
        let barkStore = self.barkStore
        let ffmpeg = self.ffmpeg
        let job = JobScheduler.Job(id: Self.jobID(kind, key: key), kind: kind, mediaID: item.id, priority: priority) { [weak self] context in
            do {
                try await Self.make(kind, item: item, source: source, input: input, fingerprint: fingerprint, key: key, settings: settings, cache: cache,
                                    rvmStore: rvmStore, barkStore: barkStore, ffmpeg: ffmpeg, context: context)
            } catch {
                if kind == .converted { self?.conversionFinished(item, succeeded: false) }
                throw error
            }
            if kind == .converted { self?.conversionFinished(item, succeeded: true) }
        }
        return scheduler.submit(job)
    }

    /// Queues what waited for a file's converted copy, or drops it when
    /// the conversion failed (its status says why).
    private func conversionFinished(_ item: MediaItem, succeeded: Bool) {
        let (waiting, spans) = lock.withLock { (afterConversion.removeValue(forKey: item.id) ?? [], spansAfterConversion.removeValue(forKey: item.id) ?? []) }
        guard succeeded else { return }
        // The clips' stretches first, as `requestNeeded` queues them.
        for request in spans {
            if let id = submitMatteSpan(for: item, span: request.span, priority: request.priority, settings: request.settings) {
                lock.withLock { _ = matteSpanJobs.insert(id) }
            }
        }
        for request in waiting {
            submit(request.kind, for: request.item, priority: request.priority, settings: request.settings)
        }
    }

    /// Queues the usual analyses for a set of media, timeline media first:
    /// thumbnails, waveform and loudness for everything they apply to, a
    /// proxy for video bigger than the proxy size, and a transcript, matte
    /// and isolated voice for camera files.
    public func requestDefaults(for items: [MediaItem], usedOnTimeline: Set<String>) {
        let settings = self.settings
        let ordered = items.filter { usedOnTimeline.contains($0.id) } + items.filter { !usedOnTimeline.contains($0.id) }
        for item in ordered {
            let priority: JobPriority = usedOnTimeline.contains(item.id) ? .timeline : .background
            for kind in Self.defaultKinds(for: item, settings: settings) {
                submit(kind, for: item, priority: priority)
            }
        }
    }

    /// The analyses `requestDefaults` asks for.
    public static func defaultKinds(for item: MediaItem, settings: AnalysisSettings = .standard) -> [AnalysisKind] {
        var kinds: [AnalysisKind] = [.converted, .thumbnails, .waveform, .loudness].filter { $0.applies(to: item) }
        if item.kind == .video, item.hasVideo, let width = item.width, let height = item.height {
            let fitted = fittedSize(width: width, height: height, maxWidth: settings.proxyMaxWidth, maxHeight: settings.proxyMaxHeight)
            if fitted.width < width || fitted.height < height { kinds.append(.proxy) }
        }
        if item.role == .camera {
            kinds += [AnalysisKind.transcript, .isolatedVoice, .matte].filter { $0.applies(to: item) }
        }
        return kinds
    }

    /// Requests an analysis (if needed) and waits for it to finish. For a
    /// kind made from a file's converted copy, a failed conversion is the
    /// answer.
    @discardableResult
    public func waitFor(_ kind: AnalysisKind, for item: MediaItem, priority: JobPriority = .interactive, settings: AnalysisSettings? = nil) async -> ResultState {
        // A transcript isn't aligned to the voice until the waveform is made.
        if kind == .transcript, AnalysisKind.waveform.applies(to: item) {
            await waitFor(.waveform, for: item, priority: priority)
        }
        if kind.readsPicture, kind.applies(to: item), AnalysisKind.converted.applies(to: item) {
            let conversion = await waitFor(.converted, for: item, priority: priority)
            guard conversion == .ready else { return conversion }
        }
        if let id = submit(kind, for: item, priority: priority, settings: settings) {
            _ = await scheduler.wait(for: id)
        }
        return state(kind, for: item, settings: settings)
    }

    /// Where one analysis of one item stands.
    public func state(_ kind: AnalysisKind, for item: MediaItem, settings: AnalysisSettings? = nil) -> ResultState {
        guard kind.applies(to: item) else { return .notApplicable }
        let resolved = resolvedSettings(for: kind, settings: settings)
        guard let key = cacheKey(kind, for: item, settings: resolved) else { return .unreadable }
        let ready = cache.contains(kind: kind, key: key) && !needsRebuild(kind, key: key, settings: resolved)
        if ready { return .ready }
        guard let status = scheduler.status(id: Self.jobID(kind, key: key)) else { return .missing }
        switch status.state {
        case .queued: return .queued
        case .running: return .running(progress: status.progress)
        case .done: return ready ? .ready : .missing
        case .failed: return .failed(status.message ?? "failed")
        case .cancelled: return .missing
        }
    }

    public var jobs: [JobStatus] { scheduler.statuses }

    /// Called on an arbitrary queue whenever job status changes.
    @discardableResult
    public func observe(_ handler: @escaping @Sendable ([JobStatus]) -> Void) -> UUID {
        scheduler.observe(handler)
    }

    public func removeObserver(_ token: UUID) {
        scheduler.removeObserver(token)
    }

    public func cancelAll() {
        scheduler.cancelAll()
    }

    public func cancel(jobID: String) {
        scheduler.cancel(id: jobID)
    }

    /// Cancels every job for one media item, for example when it's removed.
    public func cancelJobs(for mediaID: String) {
        scheduler.cancel(mediaID: mediaID)
    }

    // MARK: - Internals

    static func jobID(_ kind: AnalysisKind, key: String) -> String {
        "\(kind.rawValue)-\(key.prefix(16))"
    }

    /// Makes one analysis into a private folder and commits it, checking the
    /// file didn't change underneath.
    /// `input` is the file to read: the source, or for the picture of a
    /// file macOS can't decode, its converted copy.
    static func make(_ kind: AnalysisKind, item: MediaItem, source: URL, input: URL, fingerprint: String, key: String, settings: AnalysisSettings, cache: AnalysisCache,
                     rvmStore: RVMModelStore = .standard, barkStore: BarkModelStore = .standard, ffmpeg: FFmpeg?, context: JobContext,
                     timeRange: CMTimeRange? = nil, canonical: String? = nil) async throws {
        guard let expected = Fingerprint(fingerprint), expected.matchesStat(of: source) else {
            throw MediaError.fileChanged(item.path)
        }
        let checksRVM = kind == .matte && settings.matteModel == .robustVideoMatting
        if checksRVM && rvmStore.customModelID() != settings.rvmCustomModel {
            throw MediaError.fileChanged("RVM model")
        }
        var jobRVMStore = rvmStore
        if checksRVM && settings.rvmCustomModel == nil {
            jobRVMStore.allowCustomModel = false
        }
        if kind == .converted { cache.removeStaleTemporaryFolders() }
        let pending = try cache.begin(kind: kind, key: key)
        do {
            try await AnalysisJobs.run(kind, source: input, item: item, settings: settings, into: pending.folder, context: context, timeRange: timeRange,
                                       rvmStore: jobRVMStore, barkStore: barkStore, ffmpeg: ffmpeg)
            try context.checkCancellation()
            guard expected.matchesStat(of: source) else { throw MediaError.fileChanged(item.path) }
            if checksRVM && rvmStore.customModelID() != settings.rvmCustomModel {
                throw MediaError.fileChanged("RVM model")
            }
            // Only a fallback matte or transcript due for a rebuild is still there.
            if cache.contains(kind: kind, key: key) { cache.remove(kind: kind, key: key) }
            try cache.commit(pending, fingerprint: fingerprint, algorithmVersion: kind.algorithmVersion, settings: canonical ?? settings.canonical(for: kind, item: item), source: item.path)
        } catch {
            cache.discard(pending)
            throw error
        }
    }

    private func entryFolder(_ kind: AnalysisKind, for item: MediaItem, settings: AnalysisSettings? = nil) -> URL? {
        guard let key = cacheKey(kind, for: item, settings: settings) else { return nil }
        return cache.lookup(kind: kind, key: key)
    }

    /// Memoized by the entry folder as well as its key: a fallback rebuilt
    /// under the same key (a Bark transcript replacing SpeechAnalyzer's),
    /// here or by a `tandem` command, commits a new folder, so the copy
    /// decoded from the old one isn't served in its place.
    private func decodedResult<T>(_ kind: AnalysisKind, for item: MediaItem, _ load: (URL) -> T?) -> T? {
        guard let key = cacheKey(kind, for: item), let folder = cache.lookup(kind: kind, key: key) else { return nil }
        var info = stat()
        guard stat(folder.path, &info) == 0 else { return nil }
        let created = "\(info.st_birthtimespec.tv_sec).\(info.st_birthtimespec.tv_nsec)"
        let memoKey = "\(kind.rawValue)/\(key)/\(info.st_ino)-\(created)" as NSString
        if let hit = decoded.object(forKey: memoKey)?.value as? T { return hit }
        guard let value = load(folder) else { return nil }
        decoded.setObject(DecodedResult(value), forKey: memoKey)
        return value
    }

    /// The item's fingerprint, or one computed from the file (remembered
    /// while the file's size and date don't change).
    func fingerprint(for item: MediaItem) -> String? {
        if let stored = item.fingerprint, Fingerprint(stored) != nil { return stored }
        let url = folder.url(for: item)
        guard let stat = try? FileStat(url) else { return nil }
        if let known = lock.withLock({ fingerprints[item.path] }), known.stat == stat { return known.value }
        guard let computed = try? Fingerprint.compute(for: url).description else { return nil }
        lock.withLock { fingerprints[item.path] = (stat, computed) }
        return computed
    }
}

// MARK: - Mattes of stretches

extension MediaAnalysis {
    /// Between a matte's own settings and its stretch in a stretch's
    /// canonical settings.
    static let matteSpanMarker = "|span:"

    /// The settings for a matte in `mode` (the analysis's own when nil).
    func matteSettings(mode: CutoutMode?) -> AnalysisSettings {
        var settings = self.settings
        if let mode { settings.matteMode = mode }
        return settings
    }

    /// The canonical settings, and so the cache key, of a matte of one
    /// stretch of a file: the whole file's matte settings and the stretch.
    func matteSpanCanonical(_ item: MediaItem, settings: AnalysisSettings, span: UpscaleSpan) -> String {
        resolvedSettings(for: .matte, settings: settings).canonical(for: .matte, item: item) + Self.matteSpanMarker + span.canonical
    }

    /// The committed mattes of stretches of `item` made with `settings`.
    private func matteSpans(for item: MediaItem, settings: AnalysisSettings) -> [(key: String, span: UpscaleSpan)] {
        guard let fingerprint = fingerprint(for: item) else { return [] }
        let prefix = resolvedSettings(for: .matte, settings: settings).canonical(for: .matte, item: item) + Self.matteSpanMarker
        return cache.manifests(kind: .matte)
            .filter { $0.fingerprint == fingerprint && $0.algorithmVersion == AnalysisKind.matte.algorithmVersion && $0.settings.hasPrefix(prefix) }
            .compactMap { manifest in
                guard let span = try? JSONDecoder().decode(UpscaleSpan.self, from: Data(manifest.settings.dropFirst(prefix.count).utf8)) else { return nil }
                return (manifest.key, span)
            }
            .sorted { $0.key < $1.key }
    }

    /// A matte of a stretch covering `range` of the file's media time: one
    /// that isn't due for a rebuild first (a Vision stand-in for RVM,
    /// `needsRebuild`), then the shortest. `current` leaves those out.
    ///
    /// The range is cut to the file's length first: a clip playing to the
    /// end of its file with a transition, a picture delay or held edges
    /// asks for a little past it, the stretches stop at the end
    /// (`MatteSpans.ordered`), and the composition holds the last frame.
    private func matteSpanURL(for item: MediaItem, settings: AnalysisSettings, covering range: TimeRange, current: Bool = false, excludingFallbacks: Bool = false) -> URL? {
        var range = range
        if let duration = item.duration, duration > .zero {
            range = TimeRange(start: min(range.start, duration), end: min(range.end, duration))
        }
        struct Candidate {
            var key: String
            var length: Int
            var stale: Bool
        }
        var candidates: [Candidate] = []
        for made in matteSpans(for: item, settings: settings) where made.span.contains(range) {
            if excludingFallbacks,
               let folder = cache.lookup(kind: .matte, key: made.key),
               MatteFallback.read(from: folder) != nil {
                continue
            }
            let stale = needsRebuild(.matte, key: made.key, settings: settings)
            if current && stale { continue }
            candidates.append(Candidate(key: made.key, length: made.span.end - made.span.start, stale: stale))
        }
        let best = candidates.min { a, b in
            if a.stale != b.stale { return !a.stale }
            return a.length < b.length
        }
        guard let best else { return nil }
        return cache.lookup(kind: .matte, key: best.key)?.appendingPathComponent(MatteJob.file)
    }

    /// The matte for a cutout clip that plays `range` of the file, in
    /// `mode` (the analysis's own when nil): the whole file's when it's
    /// made, else a stretch's that covers the clip (`MatteSpans`), else
    /// a stock/previous-version stand-in (whole file or covering stretch),
    /// else a Vision fallback on the current key.
    public func matteURL(for item: MediaItem, mode: CutoutMode?, covering range: TimeRange) -> URL? {
        let resolved = resolvedSettings(for: .matte, settings: matteSettings(mode: mode))
        let isCustom = resolved.rvmCustomModel != nil
        let currentWhole = entryFolder(.matte, for: item, settings: resolved)
        if let folder = currentWhole, !(isCustom && MatteFallback.read(from: folder) != nil) {
            return folder.appendingPathComponent(MatteJob.file)
        }
        if let span = matteSpanURL(for: item, settings: resolved, covering: range, excludingFallbacks: isCustom) {
            return span
        }
        if let standIn = standInMatteURL(for: item, resolved: resolved, covering: range) {
            return standIn
        }
        return currentWhole?.appendingPathComponent(MatteJob.file) ?? matteSpanURL(for: item, settings: resolved, covering: range)
    }

    /// True when the matte `matteURL(for:mode:covering:)` serves is a stand-in
    /// from before an RVM version change or a stock RVM matte standing in for a
    /// custom RVM model.
    public func matteIsStandIn(for item: MediaItem, mode: CutoutMode?, covering range: TimeRange) -> Bool {
        let resolved = resolvedSettings(for: .matte, settings: matteSettings(mode: mode))
        let isCustom = resolved.rvmCustomModel != nil
        if let folder = entryFolder(.matte, for: item, settings: resolved),
           !(isCustom && MatteFallback.read(from: folder) != nil) {
            return false
        }
        if matteSpanURL(for: item, settings: resolved, covering: range, excludingFallbacks: isCustom) != nil {
            return false
        }
        return standInMatteURL(for: item, resolved: resolved, covering: range) != nil
    }

    /// Names the stretches' mattes made for `item`, for `servedMatte`,
    /// while they can serve: until the whole file's current matte is made
    /// in both cutout modes (including stock stand-in stretches that can serve
    /// before a custom whole matte or custom stretch lands).
    func servedMatteSpans(for item: MediaItem) -> [String] {
        let modes = [matteSettings(mode: nil), matteSettings(mode: .person)].map { resolvedSettings(for: .matte, settings: $0) }
        func wholeIsReady(_ settings: AnalysisSettings) -> Bool {
            guard let folder = entryFolder(.matte, for: item, settings: settings) else { return false }
            return !(settings.rvmCustomModel != nil && MatteFallback.read(from: folder) != nil)
        }
        guard modes.contains(where: { !wholeIsReady($0) }) else { return [] }
        var keys = modes.flatMap { matteSpans(for: item, settings: $0).map(\.key) }
        for mode in modes where !wholeIsReady(mode) {
            for candidate in standInMatteSettings(for: mode) {
                for span in matteSpans(for: item, settings: candidate) {
                    if let folder = cache.lookup(kind: .matte, key: span.key),
                       MatteFallback.read(from: folder) == nil {
                        keys.append("standin:\(span.key)")
                    }
                }
            }
        }
        return keys
    }

    /// Queues the matte of one stretch of a file and returns its job ID,
    /// or nil when there's nothing to do: the whole file's matte or a
    /// stretch's covering it is made, or the file isn't converted yet.
    @discardableResult
    public func submitMatteSpan(for item: MediaItem, span: UpscaleSpan, priority: JobPriority = .timeline, settings requested: AnalysisSettings? = nil) -> String? {
        let settings = resolvedSettings(for: .matte, settings: requested)
        guard AnalysisKind.matte.applies(to: item), let fingerprint = fingerprint(for: item),
              entryFolder(.matte, for: item, settings: settings) == nil,
              matteSpanURL(for: item, settings: settings, covering: span.timeRange, current: true) == nil else { return nil }
        let source = folder.url(for: item)
        let input: URL
        if AnalysisKind.converted.applies(to: item) {
            guard let converted = convertedURL(for: item) else {
                // Made from the converted copy: queued once it lands.
                lock.withLock {
                    var waiting = spansAfterConversion[item.id] ?? []
                    if !waiting.contains(where: { $0.span == span && $0.settings == requested }) { waiting.append((span, priority, requested)) }
                    spansAfterConversion[item.id] = waiting
                }
                submit(.converted, for: item, priority: priority)
                return nil
            }
            input = converted
        } else {
            input = source
        }
        let canonical = matteSpanCanonical(item, settings: settings, span: span)
        let key = AnalysisCache.key(fingerprint: fingerprint, kind: .matte, algorithmVersion: AnalysisKind.matte.algorithmVersion, settings: canonical)
        let range = CMTimeRange(start: CMTime(seconds: Double(span.start), preferredTimescale: 600), end: CMTime(seconds: Double(span.end), preferredTimescale: 600))
        let cache = self.cache
        let rvmStore = self.rvmStore
        let id = Self.jobID(.matte, key: key)
        let job = JobScheduler.Job(id: id, kind: .matte, mediaID: item.id, priority: priority) { context in
            context.note("Seconds \(span.start) to \(span.end), for the clips there")
            try await Self.make(.matte, item: item, source: source, input: input, fingerprint: fingerprint, key: key, settings: settings, cache: cache,
                                rvmStore: rvmStore, ffmpeg: nil, context: context, timeRange: range, canonical: canonical)
        }
        lock.withLock { _ = matteSpanJobs.insert(id) }
        return scheduler.submit(job)
    }

    /// Cancels queued stretch mattes that aren't in `wanted`: a clip was
    /// trimmed, moved or cut out of the edit. One already running finishes,
    /// as it's partly done and may still cover what's there now.
    func dropUnwantedMatteSpans(keeping wanted: Set<String>) {
        let unwanted = lock.withLock { () -> Set<String> in
            let gone = matteSpanJobs.subtracting(wanted)
            matteSpanJobs = matteSpanJobs.intersection(wanted)
            return gone
        }
        for id in unwanted where scheduler.status(id: id)?.state == .queued {
            scheduler.cancel(id: id)
        }
    }

    /// Where a needed matte stands for what the edit plays: ready once the
    /// whole file's matte, or a stretch's for each of `spans`, is made.
    /// While stretches are being made it's their progress.
    public func matteState(for item: MediaItem, settings requested: AnalysisSettings? = nil, spans: [UpscaleSpan]) -> ResultState {
        let whole = state(.matte, for: item, settings: requested)
        guard whole != .ready, !spans.isEmpty else { return whole }
        let settings = resolvedSettings(for: .matte, settings: requested)
        let missing = spans.filter { matteSpanURL(for: item, settings: settings, covering: $0.timeRange, current: true) == nil }
        if missing.isEmpty { return .ready }
        guard let fingerprint = fingerprint(for: item) else { return whole }
        let statuses = missing.compactMap { span -> JobStatus? in
            let key = AnalysisCache.key(fingerprint: fingerprint, kind: .matte, algorithmVersion: AnalysisKind.matte.algorithmVersion,
                                        settings: matteSpanCanonical(item, settings: settings, span: span))
            return scheduler.status(id: Self.jobID(.matte, key: key))
        }
        if let running = statuses.first(where: { $0.state == .running }) { return .running(progress: running.progress) }
        if statuses.contains(where: { $0.state == .queued }) { return .queued }
        return whole
    }
}

// MARK: - Upscaled copies

extension MediaAnalysis {
    /// The cache key of a screen recording's twice-the-size copy of `span`.
    func upscaleKey(for item: MediaItem, span: UpscaleSpan) -> String? {
        guard AnalysisKind.upscale.applies(to: item), let fingerprint = fingerprint(for: item) else { return nil }
        return AnalysisCache.key(fingerprint: fingerprint, kind: .upscale, algorithmVersion: UpscaleJob.version, settings: span.canonical)
    }

    /// A twice-the-size copy (`UpscaleJob`) of the file covering `range`
    /// of its media time, at the file's own frame times, if one's been
    /// made: the shortest, when copies overlap. Any copy that covers it
    /// will do, so a clip trimmed or split after its copy was made still
    /// finds it.
    public func upscaledURL(for item: MediaItem, covering range: TimeRange) -> URL? {
        guard AnalysisKind.upscale.applies(to: item), let fingerprint = fingerprint(for: item) else { return nil }
        let best = cache.manifests(kind: .upscale)
            .filter { $0.fingerprint == fingerprint && $0.algorithmVersion == UpscaleJob.version }
            .compactMap { manifest -> (key: String, span: UpscaleSpan)? in
                guard let span = try? JSONDecoder().decode(UpscaleSpan.self, from: Data(manifest.settings.utf8)), span.contains(range) else { return nil }
                return (manifest.key, span)
            }
            .min { $0.span.end - $0.span.start < $1.span.end - $1.span.start }
        guard let best else { return nil }
        return cache.lookup(kind: .upscale, key: best.key)?.appendingPathComponent(UpscaleJob.file)
    }

    /// Queues the copy of `span` and returns its job ID, or nil when there's
    /// nothing to do (made already, or not a screen recording).
    @discardableResult
    public func submitUpscale(for item: MediaItem, span: UpscaleSpan, priority: JobPriority = .interactive) -> String? {
        guard let key = upscaleKey(for: item, span: span), let fingerprint = fingerprint(for: item),
              upscaledURL(for: item, covering: span.timeRange) == nil else { return nil }
        let source = folder.url(for: item)
        let cache = self.cache
        let settings = self.settings
        let range = CMTimeRange(start: CMTime(seconds: Double(span.start), preferredTimescale: 600), end: CMTime(seconds: Double(span.end), preferredTimescale: 600))
        let job = JobScheduler.Job(id: Self.jobID(.upscale, key: key), kind: .upscale, mediaID: item.id, priority: priority) { context in
            try await Self.make(.upscale, item: item, source: source, input: source, fingerprint: fingerprint, key: key, settings: settings, cache: cache,
                                ffmpeg: nil, context: context, timeRange: range, canonical: span.canonical)
        }
        return scheduler.submit(job)
    }

    /// Makes the copy of `span` if need be and waits for it: ready, or why
    /// not. `progress` hears the job's own progress, 0...1, as it runs.
    /// When `cancelled` turns true (the export was stopped) the job is
    /// cancelled and the answer is `.missing`.
    public func waitForUpscale(of item: MediaItem, span: UpscaleSpan, priority: JobPriority = .interactive,
                               cancelled: @escaping @Sendable () -> Bool = { false },
                               progress: (@Sendable (Double, String?) -> Void)? = nil) async -> ResultState {
        guard let key = upscaleKey(for: item, span: span) else { return AnalysisKind.upscale.applies(to: item) ? .unreadable : .notApplicable }
        // A job another export stopped can still be winding down when this
        // one joins it; it ends cancelled, so it's asked for again.
        for _ in 0..<3 {
            // A stopped export never starts a copy, first time or again.
            guard !cancelled(), let id = submitUpscale(for: item, span: span, priority: priority) else { break }
            var token: UUID?
            if let progress {
                token = observe { statuses in
                    if let status = statuses.first(where: { $0.id == id }) { progress(status.progress, status.message) }
                }
            }
            lock.withLock { upscaleWaiters[id, default: 0] += 1 }
            // Polled rather than awaited, so a stopped export stops waiting,
            // and stops the job unless another export is waiting on it.
            var gaveUp = false
            while let status = scheduler.status(id: id), status.state == .queued || status.state == .running {
                if cancelled() {
                    gaveUp = true
                    break
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            let others: Int = lock.withLock {
                let left = (upscaleWaiters[id] ?? 1) - 1
                upscaleWaiters[id] = left > 0 ? left : nil
                return left
            }
            if let token { removeObserver(token) }
            if gaveUp {
                if others == 0 { scheduler.cancel(id: id) }
                break
            }
            guard scheduler.status(id: id)?.state == .cancelled else { break }
        }
        if upscaledURL(for: item, covering: span.timeRange) != nil { return .ready }
        if let status = scheduler.status(id: Self.jobID(.upscale, key: key)), status.state == .failed {
            return .failed(status.message ?? "failed")
        }
        return .missing
    }
}

extension MediaAnalysis {
    /// Where one analysis of one media item stands. (Nested because the API
    /// module has its own `AnalysisState` for JSON.)
    public enum ResultState: Equatable, Sendable {
        /// The kind doesn't apply (a matte for audio, a waveform for silence).
        case notApplicable
        /// The file can't be read.
        case unreadable
        /// Not made and not queued.
        case missing
        case queued
        case running(progress: Double)
        case ready
        case failed(String)
    }
}

private final class DecodedResult {
    let value: Any
    init(_ value: Any) { self.value = value }
}

/// Runs one kind of analysis into a folder.
enum AnalysisJobs {
    static func run(_ kind: AnalysisKind, source: URL, item: MediaItem, settings: AnalysisSettings, into folder: URL, context: JobContext, timeRange: CMTimeRange? = nil,
                    rvmStore: RVMModelStore = .standard, barkStore: BarkModelStore = .standard, ffmpeg: FFmpeg?) async throws {
        switch kind {
        case .thumbnails:
            try await ThumbnailJob.run(source: source, kind: item.kind, interval: settings.thumbnailInterval, width: settings.thumbnailWidth, into: folder, context: context, timeRange: timeRange)
        case .waveform:
            try await WaveformJob.run(source: source, rate: settings.waveformRate, into: folder, context: context, timeRange: timeRange)
        case .loudness:
            try await LoudnessJob.run(source: source, into: folder, context: context, timeRange: timeRange)
        case .proxy:
            try await ProxyJob.run(source: source, settings: settings, into: folder, context: context, timeRange: timeRange)
        case .transcript:
            try await TranscriptJob.run(source: source, settings: settings, into: folder, context: context, timeRange: timeRange, barkStore: barkStore)
        case .matte:
            var tuning = MatteJob.Tuning()
            tuning.rvmStore = rvmStore
            try await MatteJob.run(source: source, settings: settings, into: folder, context: context, timeRange: timeRange, tuning: tuning)
        case .isolatedVoice:
            try await IsolatedVoiceJob.run(source: source, model: settings.voiceModel, into: folder, context: context, timeRange: timeRange)
        case .converted:
            try await ConvertJob.run(source: source, item: item, ffmpeg: ffmpeg, into: folder, context: context)
        case .upscale:
            // Copies are of a stretch; `submitUpscale` makes them.
            guard let timeRange else { throw MediaError.notApplicable("an upscaled copy needs a stretch of the file") }
            let span = UpscaleSpan(covering: TimeRange(start: Time(seconds: timeRange.start.seconds), end: Time(seconds: timeRange.end.seconds)))
            try await UpscaleJob.run(source: source, span: span, into: folder, context: context)
        }
    }
}
