import Foundation
import TandemCore
import TandemMedia
import TandemRender

/// `tandem check`: looks for what Mike would otherwise catch in review
/// (`QualityCheck`), so an agent can fix it before handing an edit back.
public struct CheckRequest: ServiceCall {
    public static let operation = ServiceOperation.check
    public var from: Time?
    public var to: Time?
    /// Only the stretches agents changed that wait for Mike's review.
    public var changed: Bool?
    /// Only the checks that need no rendering: what's read from the
    /// timeline, the transcript or the take's sound (`QualityCheck.problems`
    /// without frames), with no dead air, page changes or low frame rates.
    public var quick: Bool?
    /// Only the cuts on the speech tracks: does the voice run right up to
    /// one (a clipped word)? Reads the files' sound, renders nothing.
    public var cuts: Bool?
    /// With `cuts`: also render the voice across each join, transcribe it
    /// and compare what's heard with the take's words (`CutListen`).
    public var listen: Bool?
    /// How wide frames are rendered for the scan. Default 384; for
    /// `privacy` 1920, or a `format`'s own width (1080 for a Short), never
    /// under 640.
    public var width: Int?
    /// Only private text a viewer could read (`PrivacyCheck`): reads frames
    /// as export renders them, with Vision on this Mac. By default every
    /// half second, the first frame of each change in what's on screen and
    /// every frame of a transition, skipping what shows only the camera.
    public var privacy: Bool?
    /// With `privacy`: every output frame, not every half second.
    public var everyFrame: Bool?
    /// With `privacy`: stretches that show only the camera too.
    public var all: Bool?
    /// With `privacy`: how much it would read and about how long it would
    /// take, from timing a few seconds of it, without running it.
    public var estimate: Bool?
    /// With `privacy`: an alternate output format to read instead of the
    /// main layout, like `portrait` (a Short), in its own frame.
    public var format: String?
    /// With `privacy`: the `id` on the `check` events it publishes as it
    /// reads, so the caller can follow its own check and not another one
    /// running at the same time. The CLI sets it.
    public var progressID: String?

    public init(
        from: Time? = nil, to: Time? = nil, changed: Bool? = nil, quick: Bool? = nil, cuts: Bool? = nil, listen: Bool? = nil, width: Int? = nil,
        privacy: Bool? = nil, format: String? = nil, progressID: String? = nil, everyFrame: Bool? = nil, all: Bool? = nil, estimate: Bool? = nil
    ) {
        self.from = from
        self.to = to
        self.changed = changed
        self.quick = quick
        self.cuts = cuts
        self.listen = listen
        self.width = width
        self.privacy = privacy
        self.format = format
        self.progressID = progressID
        self.everyFrame = everyFrame
        self.all = all
        self.estimate = estimate
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        from = try c.decodeTime(.from)
        to = try c.decodeTime(.to)
        changed = try c.decodeIfPresent(Bool.self, forKey: .changed)
        quick = try c.decodeIfPresent(Bool.self, forKey: .quick)
        cuts = try c.decodeIfPresent(Bool.self, forKey: .cuts)
        listen = try c.decodeIfPresent(Bool.self, forKey: .listen)
        width = try c.decodeIfPresent(Int.self, forKey: .width)
        privacy = try c.decodeIfPresent(Bool.self, forKey: .privacy)
        format = try c.decodeIfPresent(String.self, forKey: .format)
        progressID = try c.decodeIfPresent(String.self, forKey: .progressID)
        everyFrame = try c.decodeIfPresent(Bool.self, forKey: .everyFrame)
        all = try c.decodeIfPresent(Bool.self, forKey: .all)
        estimate = try c.decodeIfPresent(Bool.self, forKey: .estimate)
    }

    /// How much a privacy check reads (`PrivacyCheck.Reading`).
    public var reading: PrivacyCheck.Reading {
        PrivacyCheck.Reading(everyFrame: everyFrame == true, all: all == true)
    }

    public func run(on service: TandemService, context: CallContext) async throws -> CheckResult {
        try await service.withPresetFonts(try service.prepareCheck(self, author: context.author))()
    }
}

extension CheckRequest: DeferredServiceCall {
    public func prepare(on service: TandemService, context: CallContext) throws -> @Sendable () async throws -> CheckResult {
        service.withPresetFonts(try service.prepareCheck(self, author: context.author))
    }
}

public struct CheckResult: Codable, Sendable {
    /// The stretches checked.
    public var ranges: [TimeRange]
    /// Frames rendered and measured: none for a quick check.
    public var frames: Int
    public var seconds: Double
    /// What's wrong: black frames, gaps, flickers, keys that didn't happen,
    /// double jumps.
    public var problems: [CheckProblem]
    /// Worth knowing but not wrong: pictures zoomed past their own pixels,
    /// clips and gaps shorter than a frame, dead air, page changes with no
    /// transition, and screen recordings at a low frame rate where they move.
    public var notes: [CheckProblem]
    /// Names for the clips the problems mention.
    public var clipNames: [String: String]
    /// Why nothing was checked, when nothing was.
    public var note: String?
    public var warnings: [String]
    /// With `cuts`: how many cut edges on the speech tracks were checked.
    public var cuts: Int?
    /// The edits that fix what the check can fix: with `cuts`, the trims
    /// that move each clipped edge into its pause, latest first (never a
    /// `putBack`, which brings cut words back and is offered on its own);
    /// otherwise the `updateClip` that runs each double jump's shot out to
    /// its cut, then a `holdFrame` for each flicker it can tell the picture
    /// of, latest first, then the `slip` that puts each picture back on its
    /// voice (`QualityCheck.commands(fixing:)`). Pass them to `apply` with
    /// `revision`.
    public var commands: [EditCommand]
    /// The revision the check read, for `commands`.
    public var revision: Int?
    /// With `listen`: what was heard across each join.
    public var listened: ListenSummary?
    /// A privacy check: `frames` counts the frames read (a still screen is
    /// read once). Where the source is known, a problem's `fix` is a redact
    /// to look at first.
    public var privacy: Bool?
    /// A privacy check: what it read, and what it skipped as showing only
    /// the camera.
    public var coverage: PrivacyCoverage?
    /// `estimate`: what a privacy check would read and about how long it
    /// would take. Nothing was checked.
    public var estimate: PrivacyEstimate?

    public var ok: Bool { problems.isEmpty }

    enum CodingKeys: String, CodingKey {
        case ranges, frames, seconds, problems, notes, clipNames, note, warnings, cuts, commands, revision, listened, privacy, coverage, estimate, ok
    }

    public init(
        ranges: [TimeRange], frames: Int, seconds: Double, problems: [CheckProblem], notes: [CheckProblem] = [], clipNames: [String: String],
        note: String? = nil, warnings: [String] = [], cuts: Int? = nil, commands: [EditCommand] = [], revision: Int? = nil,
        listened: ListenSummary? = nil, privacy: Bool? = nil, coverage: PrivacyCoverage? = nil, estimate: PrivacyEstimate? = nil
    ) {
        self.ranges = ranges
        self.frames = frames
        self.seconds = seconds
        self.problems = problems
        self.notes = notes
        self.clipNames = clipNames
        self.note = note
        self.warnings = warnings
        self.cuts = cuts
        self.commands = commands
        self.revision = revision
        self.listened = listened
        self.privacy = privacy
        self.coverage = coverage
        self.estimate = estimate
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ranges = try c.decode([TimeRange].self, forKey: .ranges)
        frames = try c.decode(Int.self, forKey: .frames)
        seconds = try c.decode(Double.self, forKey: .seconds)
        problems = try c.decode([CheckProblem].self, forKey: .problems)
        notes = try c.decodeIfPresent([CheckProblem].self, forKey: .notes) ?? []
        clipNames = try c.decodeIfPresent([String: String].self, forKey: .clipNames) ?? [:]
        note = try c.decodeIfPresent(String.self, forKey: .note)
        warnings = try c.decodeIfPresent([String].self, forKey: .warnings) ?? []
        cuts = try c.decodeIfPresent(Int.self, forKey: .cuts)
        commands = try c.decodeIfPresent([EditCommand].self, forKey: .commands) ?? []
        revision = try c.decodeIfPresent(Int.self, forKey: .revision)
        listened = try c.decodeIfPresent(ListenSummary.self, forKey: .listened)
        privacy = try c.decodeIfPresent(Bool.self, forKey: .privacy)
        coverage = try c.decodeIfPresent(PrivacyCoverage.self, forKey: .coverage)
        estimate = try c.decodeIfPresent(PrivacyEstimate.self, forKey: .estimate)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ranges, forKey: .ranges)
        try c.encode(frames, forKey: .frames)
        try c.encode(seconds, forKey: .seconds)
        try c.encode(problems, forKey: .problems)
        try c.encode(notes, forKey: .notes)
        try c.encode(clipNames, forKey: .clipNames)
        try c.encodeIfPresent(note, forKey: .note)
        if !warnings.isEmpty { try c.encode(warnings, forKey: .warnings) }
        try c.encodeIfPresent(cuts, forKey: .cuts)
        if cuts != nil || !commands.isEmpty { try c.encode(commands, forKey: .commands) }
        try c.encodeIfPresent(revision, forKey: .revision)
        try c.encodeIfPresent(listened, forKey: .listened)
        try c.encodeIfPresent(privacy, forKey: .privacy)
        try c.encodeIfPresent(coverage, forKey: .coverage)
        try c.encodeIfPresent(estimate, forKey: .estimate)
        try c.encode(ok, forKey: .ok)
    }
}

extension CheckResult: ReadableResult {
    /// "Checked 05:40.000-06:20.000 (1200 frames) in 8.2 s: 2 problems:"
    /// and a line a problem, with the clips it's on.
    public var readableText: String {
        if ranges.isEmpty { return note ?? "Nothing to check." }
        if let estimate { return estimate.readableText(ranges: ranges, warnings: warnings) }
        let stretches = ranges.map { "\($0.start)-\($0.end)" }.joined(separator: ", ")
        let scanned = cuts.map { "\($0) cut edge\($0 == 1 ? "" : "s")" }
            ?? (privacy == true ? "\(frames) frames read" : frames > 0 ? "\(frames) frames" : "quick: no frames rendered")
        let verdict = problems.isEmpty ? "no problems." : "\(problems.count) problem\(problems.count == 1 ? "" : "s"):"
        var lines = ["Checked \(stretches) (\(scanned)) in \(String(format: "%.1f", seconds)) s: \(verdict)"]
        if let coverage { lines += coverage.lines }
        // Each put-back offered once: both sides of a join can name the
        // same trim.
        var offered: [EditCommand] = []
        func line(_ problem: CheckProblem) -> String {
            let when = problem.start == problem.end ? "\(problem.start)" : "\(problem.start)-\(problem.end)"
            var line = "  \(when)  \(problem.message)"
            if !problem.clipIDs.isEmpty {
                let clips = problem.clipIDs.prefix(3).map { id in clipNames[id].map { "\(id) \($0)" } ?? id }
                line += "  On: " + clips.joined(separator: ", ")
            }
            // A privacy problem's redact, on its own: each is looked at
            // (and often widened) before it's applied, never all at once.
            if problem.kind == .privateText, let fix = problem.fix {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                let json = (try? encoder.encode(fix)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                let expect = revision.map { " --expect \($0)" } ?? ""
                line += "\n    hide it: tandem apply\(expect) --label \"Blur private text\" '\(json)'"
            }
            // Putting a cut back undoes what may be a cut made on purpose,
            // so it's never in the Fix batch: it's offered here, on its own.
            if !problem.kind.isNote, problem.cut?.fixKind == .putBack, let fix = problem.cut?.fix, !offered.contains(fix) {
                offered.append(fix)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                let json = (try? encoder.encode([fix])).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
                let expect = revision.map { " --expect \($0)" } ?? ""
                line += "\n    puts back the cut words: tandem apply\(expect) --label \"Put back a cut\" '\(json)'"
            }
            return line
        }
        lines += problems.map(line)
        if !notes.isEmpty {
            lines.append("Notes (not problems):")
            lines += notes.map(line)
            // The hand-back asks for a reason for each note that stays, by
            // its kind, which the lines above don't name.
            if privacy != true {
                let kept = notes.filter { $0.kind != .heardWhole }
                var named = kept.prefix(6).map { "\($0.kind.rawValue) \($0.start)" }
                if kept.count > named.count { named.append("\(kept.count - named.count) more") }
                if !named.isEmpty {
                    lines.append("Fix each note, or say why it stays when you hand back: --reason \"<kind> <time> <why>\" (\(named.joined(separator: "; "))).")
                }
            }
        }
        if let listened {
            // Every join's words, so an agent can read each one as the Ian
            // session did: what reads wrong there is worth a listen too.
            let timing = listened.secondsPerJoin.map { String(format: ", %.1f s a join", $0) } ?? ""
            lines.append("Heard across \(listened.joins.count) join\(listened.joins.count == 1 ? "" : "s") with \(listened.engine) (\(listened.heard) heard\(timing), \(listened.cached) unchanged since the last check):")
            for join in listened.joins {
                let mark = join.skipped.map { "  not compared: \($0)" } ?? (join.clipped ? "  cut off" : join.findings.isEmpty ? "" : "  differs")
                lines.append("  \(join.time)\(mark)")
                lines.append("    take:  \(join.said)")
                lines.append("    heard: \(join.heard)")
            }
        }
        lines += warnings.map { "Warning: \($0)" }
        if !commands.isEmpty {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let batch = (try? encoder.encode(commands)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
            let expect = revision.map { " --expect \($0)" } ?? ""
            let label = cuts == nil ? QualityCheck.fixLabel(for: problems) : CutCheck.label
            lines.append("Fix: tandem apply\(expect) --label \"\(label)\" '\(batch)'")
        }
        return lines.joined(separator: "\n")
    }
}

extension TandemService {
    /// A check reaches this far past each changed stretch, to see the cuts
    /// into and out of it.
    static let checkMargin = Time(seconds: 0.5)

    /// Works out what to check from the open project and returns the slow
    /// part (rendering the frames), so a headless caller can close the
    /// project first.
    ///
    /// Each check is kept in the edit history once it's done (`CheckRun`),
    /// with what it covered and found, for `handback`'s gate.
    public func prepareCheck(_ request: CheckRequest, author: String = "agent") throws -> @Sendable () async throws -> CheckResult {
        let (project, revision) = coordinator.snapshot()
        let log = session.review.log
        let (ranges, note) = try checkRanges(request, project: project, log: log)
        let work = try prepareCheck(request, project: project, ranges: ranges, note: note, author: author)
        // An estimate checks nothing, so it isn't one of the checks the
        // history keeps.
        if request.estimate == true { return work }
        let mode: CheckRun.Mode = request.privacy == true ? .privacy : request.listen == true ? .listen : request.cuts == true ? .cuts : request.quick == true ? .quick : .full
        let scope: CheckRun.Scope = request.changed == true ? .changed : request.from == nil && request.to == nil ? .timeline : .stretch
        let covers: [Int]
        switch mode {
        case .full: covers = CheckRun.covered(by: ranges, log: log, in: project, takeCutsOnly: false)
        case .cuts, .listen: covers = CheckRun.covered(by: ranges, log: log, in: project, takeCutsOnly: true)
        case .quick, .privacy: covers = []
        }
        let history = session.history
        return {
            let result = try await work()
            // A listen check that had nothing to listen with, or couldn't
            // hear some joins (the engine failed, or the take's words there
            // aren't known), only read the levels there, so it counts as the
            // cuts check it was.
            let unheard = result.listened?.joins.contains { $0.skipped == "couldn't listen" || $0.skipped == "no transcript" } ?? true
            let ran = mode == .listen && unheard ? .cuts : mode
            let run = CheckRun(scope: scope, mode: ran, ranges: ranges, problems: result.problems.count, found: result.problems.map(CheckRun.Note.init), notes: result.notes.map(CheckRun.Note.init), covers: covers)
            var label = run.command
            if mode == .privacy {
                if request.everyFrame == true { label += " --every-frame" }
                if request.all == true { label += " --all" }
            }
            var record = HistoryRecord(revision: revision, kind: .check, label: label, author: author)
            record.check = run
            history.note(record)
            return result
        }
    }

    /// What a check looks at, and why it's nothing when it is.
    func checkRanges(_ request: CheckRequest, project: Project, log: ReviewLog) throws -> (ranges: [TimeRange], note: String?) {
        let timeline = TimeRange(start: .zero, end: project.duration)
        var ranges: [TimeRange] = []
        var note: String?
        if request.changed == true {
            if request.from != nil || request.to != nil {
                throw ServiceError(.badRequest, "Check what changed, or a stretch with from and to, not both.")
            }
            ranges = log.changedRegions(in: project).compactMap { region in
                TimeRange(start: region.start - Self.checkMargin, end: region.end + Self.checkMargin).intersection(timeline)
            }
            if ranges.isEmpty { note = "Nothing is waiting for Mike's review, so there was nothing to check." }
        } else {
            let start = request.from ?? .zero
            let end = min(request.to ?? project.duration, project.duration)
            guard start >= .zero else { throw ServiceError(.badRequest, "from can't be negative.") }
            guard end > start else { throw ServiceError(.badRequest, "Nothing to check between \(start) and \(end): the timeline is \(project.duration) long.") }
            ranges = [TimeRange(start: start, end: end)]
        }
        return (QualityCheck.merge(ranges), note)
    }

    private func prepareCheck(_ request: CheckRequest, project: Project, ranges: [TimeRange], note: String?, author: String) throws -> @Sendable () async throws -> CheckResult {
        if request.privacy == true {
            if request.quick == true || request.cuts == true || request.listen == true {
                throw ServiceError(.badRequest, "A privacy check is a check of its own: it doesn't go with quick, cuts or listen.")
            }
            return try privacyCheck(
                project: project, ranges: ranges, width: request.width, format: request.format, note: note, reading: request.reading,
                estimate: request.estimate == true, author: author, progressID: request.progressID
            )
        }
        if request.everyFrame == true || request.all == true || request.estimate == true {
            throw ServiceError(.badRequest, "everyFrame, all and estimate go with a privacy check (--privacy --every-frame, --all, --estimate); the other checks read every frame already.")
        }
        if request.format != nil {
            throw ServiceError(.badRequest, "format goes with a privacy check (--privacy --format portrait), which reads that layout; the other checks read the main one.")
        }
        if request.cuts == true || request.listen == true {
            if request.quick == true { throw ServiceError(.badRequest, "A cuts check renders nothing already, so it doesn't take quick.") }
            let folder = self.folder
            let revision = coordinator.revision
            let toCheck = ranges
            let why = note
            let words = toCheck.isEmpty ? [:] : CutCheck.words(in: project, analysis: analysis)
            let listens = request.listen == true && !toCheck.isEmpty
            let said = listens ? CutCheck.said(in: project, analysis: analysis) : CutCheck.Said()
            let playsSpeech = !CutCheck.playedSpeechTracks(project).isEmpty
            let listening = cutListening
            let mediaAnalysis = session.analysis
            return {
                let started = Date()
                var outcome = toCheck.isEmpty ? CutCheck.Outcome() : await CutCheck.run(project: project, folder: folder, ranges: toCheck, words: words)
                var listened: ListenSummary?
                if listens, !playsSpeech {
                    outcome.warnings.append("Nothing was listened to: a soloed track that isn't speech plays alone, so export plays no voice.")
                } else if listens {
                    var mix = listening?.mix
                    if mix == nil {
                        do {
                            mix = try await CutCheck.Mix.speech(project, folder: folder, analysis: mediaAnalysis)
                        } catch {
                            outcome.warnings.append("Couldn't render the voice to listen to it: \((error as? LocalizedError)?.errorDescription ?? "\(error)")")
                        }
                    }
                    let ears = listening?.ears ?? CutCheck.Ear.standard()
                    if let mix, !ears.isEmpty {
                        let heard = await CutCheck.listen(
                            project: project, edges: CutCheck.edges(in: project, ranges: toCheck), said: said, words: words, mix: mix, ears: ears,
                            cache: CutListenCache(project: folder)
                        )
                        listened = heard.summary
                        outcome.warnings += heard.warnings
                        // What's heard confirms or dismisses what the levels
                        // and the transcript's rules flagged (`CutEvidence`).
                        let combined = CutCheck.combine(problems: outcome.problems, notes: outcome.notes, summary: heard.summary)
                        outcome.problems = combined.problems
                        outcome.notes = combined.notes
                        outcome.commands = combined.commands
                        listened?.joins = combined.joins
                    } else if mix != nil {
                        outcome.warnings.append("Nothing to listen with: \(BarkListener.engine) isn't downloaded, and SpeechAnalyzer needs macOS 26.")
                    }
                }
                var names: [String: String] = [:]
                for id in Set((outcome.problems + outcome.notes).flatMap(\.clipIDs)) {
                    guard let clip = project.clip(id) else { continue }
                    names[id] = Self.checkName(clip, in: project)
                }
                return CheckResult(
                    ranges: toCheck, frames: 0, seconds: Date().timeIntervalSince(started), problems: outcome.problems, notes: outcome.notes,
                    clipNames: names, note: why, warnings: outcome.warnings, cuts: outcome.checked, commands: outcome.commands, revision: revision,
                    listened: listened
                )
            }
        }
        let width = request.width ?? 384
        guard (64...1920).contains(width) else { throw ServiceError(.badRequest, "width is 64 to 1920 pixels.") }
        // Proxies where they're ready: the check looks for what's wrong in
        // the edit, which they show the same, and they read far faster.
        let context = RenderContext(project: project, folder: folder, analysis: session.analysis, useProxies: true)
        let renderer = self.renderer
        let scans = request.quick != true && !ranges.isEmpty
        let toCheck = ranges
        let why = note
        let (speech, untranscribed) = Self.checkSpeech(project, analysis: analysis)
        var warnings: [String] = []
        if scans, !untranscribed.isEmpty {
            let names = untranscribed.compactMap { project.media($0).map { URL(fileURLWithPath: $0.path).lastPathComponent } }
            warnings.append("No transcript yet for \(names.joined(separator: ", ")), so dead air isn't checked where it plays.")
        }
        // Page changes are judged from the screen recordings on their own,
        // scanned beside the composite.
        var screenContext: RenderContext?
        var screenRanges: [TimeRange] = []
        if scans, let screens = QualityCheck.screenOnly(project) {
            screenRanges = QualityCheck.screenRanges(in: project, within: toCheck)
            if !screenRanges.isEmpty {
                screenContext = context
                screenContext?.project = screens
            }
        }
        let screenScan = screenContext
        let screenStretches = screenRanges
        // The screen recordings that play there, whose own frame times say
        // where they drop to a low frame rate.
        let recordings = screenScan == nil ? [] : project.media.filter { item in
            item.role == .screen && item.hasVideo && project.videoTracks.contains { track in
                !track.hidden && track.clips.contains { $0.enabled && $0.mediaID == item.id && screenStretches.contains(where: $0.range.overlaps) }
            }
        }
        let projectFolder = folder
        // The words with their clips, for the pauses left mid-sentence,
        // listened to in the take's sound: the transcript's gaps can be
        // 0.4 s off what's heard either way.
        let pauseMap = speech.words.isEmpty ? nil : TranscriptTools.speechMap(project, analysis: self.analysis)
        let cache = CheckCache(folder: folder)
        let analysis = self.analysis
        // The answers in the claims list (`tandem claims`): a claim answered
        // with why nothing needs showing isn't noted bare.
        let claimAnswers = Self.claimAnswers(for: session.fileURL, warnings: &warnings)
        let notices = warnings
        let revision = coordinator.revision
        let service = self
        return {
            let started = Date()
            var frames: [FrameStats]?
            var screenFrames: [FrameStats]?
            var frameTimes: [String: [Time]] = [:]
            for item in recordings {
                frameTimes[item.id] = await FrameTimes.read(item, in: projectFolder)
            }
            if scans {
                do {
                    // The pictures run on past the last clip while a
                    // transition's tail plays (an export has those frames,
                    // and the privacy check reads them), so a stretch
                    // reaching the end is scanned to where the render's
                    // frames end, worked out from the files the render
                    // plays (a converted copy draws a tail a plan without
                    // it leaves out).
                    let framesEnd = await FrameRenderer.framesEnd(of: context)
                    let pictureRanges = toCheck.map { range in
                        range.end >= project.duration && framesEnd > range.end ? TimeRange(start: range.start, end: framesEnd) : range
                    }
                    // Side by side: the screen recording on its own reads far
                    // less than the composite (no camera, no mattes), so it's
                    // done first and adds little to the wait.
                    // Each from the cache where nothing in a piece has
                    // changed since the last check (`CheckCache`).
                    async let composite = cache.scan(project: project, analysis: analysis, ranges: pictureRanges, framesEnd: framesEnd, width: width, scanlines: false) { ranges in
                        try await renderer.scan(context: context, ranges: ranges, width: width, scanlines: false)
                    }
                    if let screenScan {
                        let screenEnd = await FrameRenderer.framesEnd(of: screenScan)
                        screenFrames = try await cache.scan(project: screenScan.project, analysis: analysis, ranges: screenStretches, framesEnd: screenEnd, width: width, scanlines: true) { ranges in
                            try await renderer.scan(context: screenScan, ranges: ranges, width: width, scanlines: true)
                        }
                    }
                    frames = try await composite
                } catch {
                    throw ServiceError.wrap(error)
                }
            }
            var pauses: [QualityCheck.HeardPause]?
            var taste: PauseTaste?
            if let pauseMap {
                // What Mike trimmed himself since the last check goes into
                // his taste first, so this check already holds to it.
                taste = (try? await service.updatePauseTaste())?.taste ?? PauseTasteStore.load()
                pauses = await Self.checkPauses(map: pauseMap, project: project, folder: projectFolder, ranges: toCheck, taste: taste ?? PauseTaste())
            }
            // How long each join's clip runs before his first word, heard in
            // the take's sound (`LeadRoll`): his face waiting to talk.
            let waits = await LeadRoll.waits(
                project: project, folder: projectFolder, ranges: toCheck, lead: LeadIn.lead, map: pauseMap,
                words: CutCheck.words(in: project, analysis: analysis)
            ).waits
            let found = QualityCheck.problems(
                in: project, ranges: toCheck, frames: frames, screenFrames: screenFrames, speech: speech, pauses: pauses, taste: taste, faceWaits: waits,
                frameTimes: frameTimes
            ) + Self.unlevelledProblems(in: project, analysis: analysis, folder: projectFolder, ranges: toCheck)
                + QualityCheck.bareClaims(in: project, ranges: toCheck, speech: speech, answers: claimAnswers)
            var names: [String: String] = [:]
            for id in Set(found.flatMap(\.clipIDs)) {
                guard let clip = project.clip(id) else { continue }
                names[id] = Self.checkName(clip, in: project)
            }
            // The double jumps' patches first, then holds latest first, so
            // a hold that cuts a clip never takes the ID off the piece an
            // earlier hold names (`QualityCheck.commands(fixing:)`).
            let fixes = QualityCheck.commands(fixing: found)
            return CheckResult(
                ranges: toCheck, frames: frames?.count ?? 0, seconds: Date().timeIntervalSince(started),
                problems: found.filter { !$0.kind.isNote }, notes: found.filter(\.kind.isNote), clipNames: names, note: why,
                warnings: notices, commands: fixes, revision: fixes.isEmpty ? nil : revision
            )
        }
    }

    /// `check --privacy`: reads the frames as export renders them, and finds
    /// private text. Reads original media, as `reading` says
    /// (`PrivacyCheck.Reading`); a proxy can lose the small text that this
    /// check needs to see. With `estimate`, it times a few seconds of what
    /// it would read instead (`PrivacyEstimate`).
    ///
    /// `format` reads an alternate layout (a Short) in its own frame, as its
    /// export renders it: the screen in a Short's top window can show text
    /// the main layout crops off. Without one, a project that has formats
    /// gets a warning naming them.
    ///
    /// It publishes `check` events as it reads, with `progressID` as their
    /// `id` when there is one, so the CLI that asked can show how far it's got.
    func privacyCheck(
        project: Project, ranges: [TimeRange], width requested: Int?, format: String?, note: String?, reading: PrivacyCheck.Reading = .standard,
        estimate: Bool = false, author: String = "agent", progressID: String? = nil
    ) throws -> @Sendable () async throws -> CheckResult {
        let formats = project.settings.alternateFormats
        var layout: OutputFormat?
        if let format {
            guard let found = formats.first(where: { $0.id == format }) else {
                let known = formats.map(\.id).joined(separator: ", ")
                throw ServiceError(.notFound, "No format \"\(format)\" in this project\(known.isEmpty ? "; it has only the main layout" : ". Formats: \(known)").")
            }
            layout = found
        }
        // A Short's own width (1080) by default, the main layout's 1920.
        let width = requested ?? max(640, min(1920, layout?.width ?? 1920))
        guard (640...3840).contains(width) else { throw ServiceError(.badRequest, "width is 640 to 3840 pixels for a privacy check.") }
        var context = RenderContext(project: project, folder: folder, analysis: session.analysis, useProxies: false)
        context.format = format
        var warnings: [String] = []
        if format == nil, !formats.isEmpty {
            let names = formats.map { "--format \($0.id) (\($0.name))" }.joined(separator: ", ")
            warnings.append("This read the main layout only. The project also exports as \(names): check each, as its layout can show text this one crops off.")
        }
        let revision = coordinator.revision
        let projectFolder = folder
        let notices = warnings
        let renderContext = context
        let hub = events
        return {
            let started = Date()
            let last = ranges.map(\.end).max() ?? .zero
            let progress = CheckProgressPublisher(hub: hub, id: progressID, author: author, format: format, start: ranges.map(\.start).min() ?? .zero, end: last, stretches: ranges.count)
            guard !ranges.isEmpty else {
                if !estimate { progress.end(.done) }
                return CheckResult(ranges: [], frames: 0, seconds: 0, problems: [], clipNames: [:], note: note, warnings: notices, privacy: true)
            }
            let reader = FrameTextReader(context: renderContext, width: width)
            if estimate {
                let renderedEnd = try await reader.renderedEnd()
                let plan = PrivacyCheck.plan(project: project, ranges: ranges, format: format, renderedEnd: renderedEnd, pictures: try await reader.pictures(), reading: reading)
                let setup = Date().timeIntervalSince(started)
                let sample = try await Self.timePrivacyRead(plan, reader: reader)
                return CheckResult(
                    ranges: ranges, frames: 0, seconds: Date().timeIntervalSince(started), problems: [], clipNames: [:], note: note, warnings: notices,
                    privacy: true, estimate: PrivacyEstimate(plan: plan, reading: reading, format: format, sample: sample, setup: setup)
                )
            }
            // Progress is the first pass's: the frames read round what it
            // found after that are a few, and counting them would start
            // the count again.
            let passes = PassCounter()
            let found: PrivacyCheck.Findings
            do {
                let renderedEnd = try await reader.renderedEnd()
                // Where it reads to, as `PrivacyCheck.run` works it out: a
                // stretch to the project's end reads to where export ends
                // (sooner, when sound runs on past the pictures), and one
                // asked past it reads on as far as the pictures do.
                let end = last > project.duration ? max(last, renderedEnd) : last == project.duration ? renderedEnd : min(last, renderedEnd)
                // Never before where it starts: a stretch of sound alone
                // after the pictures end has no frames to read.
                progress.end = max(end, ranges.first?.start ?? .zero)
                let pictures = try await reader.pictures()
                found = try await PrivacyCheck.run(
                    project: project, ranges: ranges, folder: projectFolder, format: format, renderedEnd: renderedEnd, pictures: pictures, reading: reading
                ) { times, sequential in
                    let first = sequential && passes.next() == 0
                    return try await reader.read(times, sequential: sequential, progress: first ? progress.report : nil)
                }
            } catch {
                progress.end(.failed)
                throw error
            }
            progress.end(.done)
            var names: [String: String] = [:]
            for id in Set((found.problems + found.notes).flatMap(\.clipIDs)) {
                guard let clip = project.clip(id) else { continue }
                names[id] = Self.checkName(clip, in: project)
            }
            // No batch of fixes: each redact is for a person to look at
            // first, and widen, before applying it.
            return CheckResult(
                ranges: ranges, frames: reader.framesRead, seconds: Date().timeIntervalSince(started), problems: found.problems, notes: found.notes,
                clipNames: names, note: note, warnings: notices, revision: found.problems.isEmpty ? nil : revision, privacy: true,
                coverage: PrivacyCoverage(plan: found.plan, reading: reading, edgeFrames: found.edgeFrames)
            )
        }
    }

    /// Reads about 10 s of what a privacy check would read, as it would
    /// (stretches side by side, each from its own place in the video), and
    /// times it: `tandem check --privacy --estimate`. Vision is woken with
    /// a frame first, as its first read can take half a minute after an
    /// install to get its model ready.
    static func timePrivacyRead(_ plan: PrivacyCheck.ReadPlan, reader: FrameTextReader) async throws -> PrivacyEstimate.Sample {
        let windows = TimeRange.union(privacySampleWindows(plan))
        let times = plan.times.filter { time in windows.contains { $0.contains(time) } }
        guard let first = times.first else { return PrivacyEstimate.Sample(seconds: 0, frames: 0, took: 0) }
        let waking = Date()
        _ = try await reader.read([first], sequential: true)
        let warmup = Date().timeIntervalSince(waking)
        let started = Date()
        let frames = try await reader.read(times, sequential: true)
        let took = Date().timeIntervalSince(started)
        // A read that failed went faster than a real one would.
        if frames.count < times.count {
            throw RenderError.media("The privacy estimate's sample read came back short (\(frames.count) of \(times.count) frames), so there's no estimate.")
        }
        if let failure = frames.first(where: { $0.recognitionError != nil }) {
            throw RenderError.media("Text recognition failed at \(failure.time) in the privacy estimate's sample read: \(failure.recognitionError!).")
        }
        // The video it went through: the parts of the windows it would
        // read, so a sample of all of it scales by one.
        let seconds = windows.reduce(0.0) { total, window in
            total + plan.regions.reduce(0.0) { $0 + ($1.intersection(window)?.duration.seconds ?? 0) }
        }
        return PrivacyEstimate.Sample(seconds: seconds, frames: times.count, took: took, warmup: warmup)
    }

    /// Where `timePrivacyRead` reads: four windows of 2.5 s spread evenly
    /// through what the check would read, or all of it when that's 10 s or
    /// less.
    static func privacySampleWindows(_ plan: PrivacyCheck.ReadPlan) -> [TimeRange] {
        let window = Time(seconds: 2.5), count = 4
        let total = plan.readDuration
        guard total > window.scaled(by: Double(count)) else { return plan.regions }
        var windows: [TimeRange] = []
        for index in 0..<count {
            // Where this window's middle is, counting only what's read.
            var at = total.scaled(by: (Double(index) + 0.5) / Double(count))
            for region in plan.regions {
                guard at >= region.duration else {
                    let start = max(region.start, region.start + at - window.scaled(by: 0.5))
                    windows.append(TimeRange(start: start, end: min(region.end, start + window)))
                    break
                }
                at = at - region.duration
            }
        }
        return windows
    }

    /// What the check hears said, for dead air: the words `tandem pauses`
    /// reads (edges on the voice), and the voice clips they come from. A
    /// sound effect on a voice track isn't a voice, so it counts as sound
    /// for as long as it plays, as does a voice whose transcript isn't
    /// ready. Also returns the voices' media with no transcript yet.
    static func checkSpeech(_ project: Project, analysis: AnalysisSource) -> (speech: QualityCheck.Speech, untranscribed: [String]) {
        let map = TranscriptTools.speechMap(project, analysis: analysis)
        let missing = Set(map.missing)
        func isVoice(_ mediaID: String?) -> Bool {
            guard let mediaID, let item = project.media(mediaID) else { return false }
            return item.role != .sfx && item.role != .music
        }
        let voices = Set(map.clips.filter { isVoice($0.mediaID) && !missing.contains($0.mediaID ?? "") }.map(\.id))
        let words = map.words.filter { voices.contains($0.clipID) }.map {
            QualityCheck.Speech.Word(text: $0.text, start: $0.start, end: $0.end)
        }
        return (QualityCheck.Speech(words: words, clipIDs: voices, takes: checkTakes(project, voices: map.clips.filter { voices.contains($0.id) }, analysis: analysis)), map.missing.filter(isVoice))
    }

    /// Each voice file the speech tracks play, with every word in it and
    /// where the edit plays it, for the note on talk cut from a take.
    static func checkTakes(_ project: Project, voices: [Clip], analysis: AnalysisSource) -> [QualityCheck.Speech.Take] {
        var order: [String] = []
        var byMedia: [String: [Clip]] = [:]
        for clip in voices {
            guard let mediaID = clip.mediaID else { continue }
            if byMedia[mediaID] == nil { order.append(mediaID) }
            byMedia[mediaID, default: []].append(clip)
        }
        let tracks = TranscriptTools.speechTracks(project)
        return order.compactMap { mediaID in
            guard let item = project.media(mediaID), let transcript = analysis.transcript(for: item), let clips = byMedia[mediaID] else { return nil }
            var words = transcript.words.map { QualityCheck.Speech.Take.Word(text: $0.text, start: $0.start, end: $0.end) }
            let ids = Set(clips.map(\.id))
            // Placed a track at a time, as `speechMap` does; a word two
            // tracks play takes the earlier.
            for track in tracks {
                let mine = track.clips.filter { ids.contains($0.id) }
                guard !mine.isEmpty else { continue }
                for placed in transcript.placements(on: mine) where placed.index < words.count {
                    if let played = words[placed.index].played, played <= placed.start { continue }
                    words[placed.index].played = placed.start
                    words[placed.index].clipID = placed.clipID
                }
            }
            return QualityCheck.Speech.Take(mediaID: mediaID, words: words)
        }
    }

    /// The pauses in `ranges` that could be ones to close: mid-sentence
    /// (`QualityCheck.midSentencePauses`) or longer than Mike leaves for
    /// their kind (`QualityCheck.longPauses`), as they're heard: the
    /// silence from where his voice stops to where it starts again (a
    /// breath or a low bump is silence to him), the longest real quiet in
    /// it, and the transcript's gap. A word the transcript has where the
    /// sound has only the room is left out, as tighten leaves it, and a
    /// gap the voice runs through with no silence isn't a pause.
    static func checkPauses(map: TranscriptTools.SpeechMap, project: Project, folder: ProjectFolder, ranges: [TimeRange], taste: PauseTaste = PauseTaste()) async -> [QualityCheck.HeardPause] {
        guard let first = ranges.map(\.start).min(), let last = ranges.map(\.end).max() else { return [] }
        // Wide enough to take in a pause that only overlaps the stretches:
        // `pauses` keeps only the gaps wholly between from and to.
        let reach = max(QualityCheck.midSentencePauseLongest, QualityCheck.longPauseLongest)
        let from = max(.zero, first - reach), to = last + reach
        let cleaned = await SoundTightening.withoutPhantoms(map, from: from, to: to, project: project, folder: folder)
        let lowest = taste.rules.map(\.flag).min() ?? QualityCheck.midSentencePauseMinimum.seconds
        let shortest = SoundTightening.shortestToListen(for: min(QualityCheck.midSentencePauseMinimum, Time(seconds: lowest)))
        let candidates = TranscriptTools.pauses(in: cleaned.map, minimum: shortest, from: from, to: to).filter { pause in
            ranges.contains { $0.overlaps(TimeRange(start: pause.start, end: pause.end)) }
        }
        guard !candidates.isEmpty else { return [] }
        let heard = await SoundTightening.listened(candidates, map: cleaned.map, project: project, folder: folder)
        return heard.pauses.compactMap { pause in
            let gap = TimeRange(start: pause.start, end: pause.end)
            guard let sound = pause.sound else {
                return QualityCheck.HeardPause(start: pause.start, end: pause.end, before: pause.before, after: pause.after, clipIDs: pause.clipIDs)
            }
            if sound.runsThrough && sound.silence == nil { return nil }
            // The longest real pause in it: the span can hold a breath or a
            // click, which `tandem pauses` hears as sound.
            let quiet = sound.quiet.max { $0.duration < $1.duration } ?? TimeRange(start: sound.start, end: sound.start)
            return QualityCheck.HeardPause(
                start: quiet.start, end: quiet.end, gap: gap, before: pause.before, after: pause.after, clipIDs: pause.clipIDs, quiets: sound.quiet,
                silence: sound.silence
            )
        }
    }

    /// What a problem's clip is called in the check's words.
    static func checkName(_ clip: Clip, in project: Project) -> String {
        if let name = clip.name, !name.isEmpty { return name }
        switch clip.content {
        case .media(let id): return project.media(id).map { URL(fileURLWithPath: $0.path).lastPathComponent } ?? id
        case .text(let text): return "title \"\(text.text.prefix(30))\""
        case .graphic(let graphic): return graphic.template == SectionCard.template ? "section card" : "graphic \(graphic.template)"
        case .solid: return "solid"
        case .adjustment: return "adjustment layer"
        }
    }
}

/// Publishes a privacy check's `check` events: whenever it has read
/// another 1% of its frames, and once at the end.
final class CheckProgressPublisher: @unchecked Sendable {
    private let hub: EventHub
    private let author: String
    private let lock = NSLock()
    private var last: CheckProgress
    private var step = -1
    private let stretches: Int

    /// Where the stretch it reads ends, once it knows.
    var end: Time {
        get { lock.withLock { last.end } }
        set { lock.withLock { last.end = newValue } }
    }

    init(hub: EventHub, id: String?, author: String, format: String?, start: Time, end: Time, stretches: Int) {
        self.hub = hub
        self.author = author
        self.stretches = stretches
        last = CheckProgress(id: id ?? "check_" + UUID().uuidString.prefix(8).lowercased(), read: 0, frames: 0, readTo: stretches == 1 ? start : nil, start: start, end: end, format: format)
    }

    var report: @Sendable (ReadProgress) -> Void {
        { [self] progress in
            let event: CheckProgress? = lock.withLock {
                last.read = progress.read
                last.frames = progress.total
                last.readTo = stretches == 1 ? progress.readTo : nil
                let now = last.percent
                guard now > step else { return nil }
                step = now
                return last
            }
            if let event { publish(event) }
        }
    }

    func end(_ state: CheckProgress.State) {
        let event: CheckProgress = lock.withLock {
            last.state = state
            if state == .done { last.read = last.frames; last.readTo = nil }
            if stretches != 1 { last.readTo = nil }
            return last
        }
        publish(event)
    }

    private func publish(_ progress: CheckProgress) {
        hub.publish { ServiceEvent(seq: $0, kind: .check, author: author, check: progress) }
    }
}
