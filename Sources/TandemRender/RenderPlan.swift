import Foundation
import TandemCore
import TandemMedia

// The render plan is a pure description of how a project maps onto
// AVFoundation: which media plays on which composition track and when, what
// the compositor draws in each stretch of time, and the volume of every
// piece of sound. Keeping it free of AVFoundation makes the timeline rules
// testable without media, and the builder a thin translation.

/// A stretch of one file on one composition track.
struct PlannedSegment: Equatable {
    enum Role: Equatable {
        /// A video clip's picture.
        case picture
        /// The cutout matte for a video clip, mirroring its time mapping.
        case matte
        /// An audio clip's sound.
        case sound
        /// The cached isolated voice for an audio clip.
        case isolatedVoice
        /// SAM Audio's stem for a prompt, and everything else.
        case separationTarget(String)
        case separationResidual(String)
    }

    var clipID: String
    var mediaID: String
    var role: Role
    /// Where the segment plays on the timeline, including transition handles.
    var timeline: TimeRange
    /// Media time at `timeline.start`.
    var sourceStart: Time
    var speed: Double
    var freeze: Bool
    /// Picture only: stretches of the timeline that show one held frame
    /// (`Clip.holds`), each with the media time of the frame.
    var holds: [PlannedHold] = []
    /// The picture of video with alpha, which only shares composition
    /// tracks with other such pictures (see `assignTracks`).
    var alpha = false
    /// Index of the composition track within its pool (video or audio).
    var track: Int = 0
    /// Sound only: volume breakpoints on the timeline, linear gain, applied
    /// to the samples by a tap on the segment's track (`GainTap`).
    var envelope: [GainPoint] = []
    /// Sound only: the audio format of the file the segment plays, which
    /// the assembler fills in once it has opened it. Segments in different
    /// formats never share a composition track (see `assignTracks`).
    var format = ""
    /// Sound only: the clip's steady level in dB, its levelling plus its
    /// clip gain, which its dynamics effects run at (`AudioEffectChain`).
    var levelDB = 0.0
}

typealias PlannedHold = RenderedHold

struct GainPoint: Equatable {
    var time: Time
    var gain: Double
}

/// One clip drawn by the compositor.
struct LayerRef: Equatable {
    var clipID: String
    /// Index into `project.videoTracks`.
    var trackIndex: Int
    /// Composition track (video pool index) with the clip's picture, for
    /// video media.
    var pictureTrack: Int?
    /// Composition track with the clip's matte, when it has a cutout and the
    /// matte exists.
    var matteTrack: Int?
}

struct TransitionRef: Equatable {
    var transition: Transition
    /// When the transition plays on the timeline.
    var window: TimeRange
    var trackIndex: Int
}

/// What one video track contributes to a frame: a clip, or a transition
/// between two (either side may be missing at a clip's head or tail).
indirect enum StackNode: Equatable {
    case layer(LayerRef)
    case transition(TransitionRef, from: StackNode?, to: StackNode?)

    /// True for a transition, with either clip or both.
    var isTransition: Bool {
        if case .transition = self { return true }
        return false
    }

    /// Every clip drawn by this node.
    var layers: [LayerRef] {
        switch self {
        case .layer(let ref): return [ref]
        case .transition(_, let from, let to): return (from?.layers ?? []) + (to?.layers ?? [])
        }
    }
}

/// A stretch of the timeline with one layer stack, bottom track first.
struct PlannedInstruction: Equatable {
    var range: TimeRange
    var stack: [StackNode]
}

struct RenderPlan {
    var duration: Time
    var videoSegments: [PlannedSegment]
    var audioSegments: [PlannedSegment]
    var videoTrackCount: Int
    var audioTrackCount: Int
    var instructions: [PlannedInstruction]
    var warnings: [String]
}

enum RenderPlanner {
    /// Hard cuts on audio get a fade this long each side so nothing clicks.
    static let microFade = Time(seconds: 0.003)

    /// A video clip's edges within a millisecond of a frame boundary (what
    /// `Time.overlapTolerance` already calls touching) moved onto it: its
    /// start to the nearest one, its end only ever later.
    ///
    /// Frames are drawn at their start times, and at 29.97 fps those fall
    /// between 48 kHz samples, which every time in a saved project snaps
    /// to. A clip's start and duration snap separately, so two clips cut on
    /// the same frame can come back one ending a sample before it and the
    /// next starting a sample after: nothing covers the frame and it draws
    /// black (four cuts in the Abstract talk Shorts, 4 Nov 2026). On the
    /// frame, the next clip has it. A start moving later passes no frame's
    /// time, but an end moving earlier would uncover the frame it moves to
    /// (the last frame of the timeline, with nothing after it), so clips
    /// only ever grow.
    static func onFrames(_ range: TimeRange, rate: FrameRate) -> TimeRange {
        let tolerance = Time.overlapTolerance.flicks
        let nearest = range.start.roundedToFrame(rate)
        let start = abs(nearest.flicks - range.start.flicks) <= tolerance ? nearest : range.start
        let perFrame = rate.flicksPerFrame
        let later = Time(flicks: (range.end.flicks + perFrame - 1).floorDivided(by: perFrame) * perFrame)
        let end = later.flicks - range.end.flicks <= tolerance ? later : range.end
        let snapped = TimeRange(start: start, end: end)
        return snapped.isEmpty ? range : snapped
    }

    /// The movie timescale exports are written in (`AVAssetWriter.movieTimeScale`),
    /// 600ths of a second, which is AVFoundation's own default.
    static let fileTimescale: Int64 = 600

    /// Where the frames of a render that runs to `duration` end, as the
    /// exported file keeps them: frames starting before this are in it.
    ///
    /// Where the frames an export keeps end. Its file keeps time in 600ths
    /// of a second (`fileTimescale`), its end and each frame's start
    /// rounded to the nearest: a frame is in it if its start rounds to
    /// before the end, so starts up to half a 600th before the rounded end.
    /// A last frame starting 0.7 ms past 1.04 s at 25 fps isn't in it (the
    /// end rounds back to 1.04 s); one 1 ms past is (it rounds up to
    /// 1.0417 s). At 29.97 fps a frame's start rounds too: frame 30 (1.001
    /// s) rounds to 1.0017 s, so a timeline ending at 1.0017 s doesn't keep
    /// it. Stills, the check's scan, the privacy check and the test of them
    /// all count frames starting before this, so they read the frames the
    /// file has. Nothing is cut from the render: clips and sound play on to
    /// `duration`.
    static func framesEnd(of duration: Time) -> Time {
        let tick = Time.flicksPerSecond / fileTimescale
        let rounded = (duration.flicks + tick / 2).floorDivided(by: tick) * tick
        return min(duration, Time(flicks: rounded - tick / 2))
    }

    static func plan(_ project: Project, format: String?, assets: RenderAssets?) -> RenderPlan {
        var warnings = Warnings()
        // The end moves onto its frame as the clips' ends do (`onFrames`),
        // and further if a picture runs on past it (below).
        var duration = onFrames(TimeRange(start: .zero, end: project.duration), rate: project.settings.frameRate).end
        let mediaByID = Dictionary(project.media.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

        // MARK: Video

        var planned: [[PlannedClip]] = Array(repeating: [], count: project.videoTracks.count)
        var windows: [[TransitionRef]] = Array(repeating: [], count: project.videoTracks.count)
        var videoSegments: [PlannedSegment] = []

        for (trackIndex, track) in project.videoTracks.enumerated() where !track.hidden {
            let trackWindows = transitionWindows(track, trackIndex: trackIndex)
            // On frames as the clips' edges are, so a transition starts and
            // ends with the clips it plays over.
            windows[trackIndex] = trackWindows.map { ref in
                var ref = ref
                ref.window = onFrames(ref.window, rate: project.settings.frameRate)
                return ref
            }
            let (heads, tails) = extensions(track, trackWindows)
            // At a cut a hair after a frame, the incoming clip moves back
            // onto that frame and the outgoing one, whose end only grows,
            // still covers it, so both drew there. Under a picture that
            // doesn't fill the frame (a cutout, a PiP, a title, a clip
            // turned down) the outgoing shot flashed round the new one for
            // that frame. A clip that cuts straight to the next one ends
            // where that one starts, when that one draws a picture there
            // (one the loop below leaves out would leave the frame empty).
            var cutTo: [String: Time] = [:]
            let drawn = track.clips
                .filter { clip in
                    guard clip.enabled, !clip.isHidden(inFormat: format), !track.isSwitchedOffRedaction(clip) else { return false }
                    switch clip.content {
                    case .graphic(let graphic): return BuiltInGraphics.renders(graphic.template)
                    case .media(let mediaID):
                        guard let item = mediaByID[mediaID], item.kind == .image || item.hasVideo else { return false }
                        return item.kind != .video || item.undecodableCodecName == nil || assets?.convertedURL(for: item) != nil
                    case .text, .solid, .adjustment: return true
                    }
                }
                .sorted { $0.start < $1.start }
            for (a, b) in zip(drawn, drawn.dropFirst())
            where abs((a.end - b.start).flicks) <= Time.overlapTolerance.flicks && tails[a.id] == nil && heads[b.id] == nil {
                cutTo[a.id] = onFrames(b.range, rate: project.settings.frameRate).start
            }

            for clip in track.clips where clip.enabled && !clip.isHidden(inFormat: format) {
                // A privacy copy with its blur turned off or removed hides
                // nothing, and drawn it's the same footage over itself
                // with a faint seam along its crop (the launch video: up
                // to 30 levels off along a 4K row). So it isn't drawn.
                if track.isSwitchedOffRedaction(clip) { continue }
                var item: MediaItem?
                switch clip.content {
                case .graphic(let graphic):
                    // Built-in templates (the section card) are drawn by the
                    // compositor like titles; others have nothing to draw yet.
                    guard BuiltInGraphics.renders(graphic.template) else {
                        warnings.add("Graphic clips aren't rendered yet (\(graphic.template)).")
                        continue
                    }
                case .media(let mediaID):
                    guard let found = mediaByID[mediaID] else {
                        warnings.add("Clip \(clip.id) uses missing media \(mediaID).")
                        continue
                    }
                    guard found.kind == .image || found.hasVideo else { continue }
                    item = found
                case .text, .solid, .adjustment:
                    break
                }

                // A transition plays the clip past its edges. Where the file
                // runs out (before its first frame or after its last) the
                // assembler holds the edge frame, as Premiere and Filmora do,
                // so the clip is there for the whole transition.
                let isMovingVideo = item.map { $0.kind == .video } ?? false
                var visible = onFrames(
                    TimeRange(start: clip.start - (heads[clip.id] ?? .zero), end: clip.end + (tails[clip.id] ?? .zero)),
                    rate: project.settings.frameRate
                )
                if let next = cutTo[clip.id], next > visible.start, next < visible.end {
                    visible = TimeRange(start: visible.start, end: next)
                }
                // Nothing before the timeline's start is drawn, and a
                // composition track can't hold anything there. A transition
                // longer than twice the clip before it (one trimmed after
                // the transition went on) plays its incoming clip from
                // before 0, and placed from there that clip went missing,
                // so a dissolve at the start faded from black.
                visible = TimeRange(start: max(visible.start, .zero), end: visible.end)
                // What it plays before its start, after moving onto frames.
                let head = clip.start - visible.start
                planned[trackIndex].append(PlannedClip(clip: clip, trackIndex: trackIndex, visible: visible))

                guard let item, isMovingVideo else { continue }
                if let codec = item.undecodableCodecName, assets?.convertedURL(for: item) == nil {
                    warnings.add("\(item.path) is \(codec), which macOS can't decode, and it isn't converted yet, so it's left out.")
                    continue
                }
                // A file whose picture lags its sound (a webcam) shows its
                // picture that much later in the file; the matte follows.
                let delay = item.pictureDelay ?? .zero
                let lead = clip.speed == 1 ? head : head.scaled(by: clip.speed)
                let sourceStart = (clip.freezeFrame ? clip.sourceStart : clip.sourceStart - lead) + delay
                // The proxy and the converted copy keep the file's alpha.
                var picture = PlannedSegment(
                    clipID: clip.id, mediaID: item.id, role: .picture, timeline: visible,
                    sourceStart: sourceStart, speed: clip.speed, freeze: clip.freezeFrame, alpha: item.hasAlpha
                )
                // Frames held over a flash, where they land on the timeline.
                if !clip.freezeFrame {
                    picture.holds = clip.renderedHolds(rate: project.settings.frameRate, within: visible).map { hold in
                        PlannedHold(timeline: hold.timeline, frame: hold.frame + delay)
                    }
                }
                videoSegments.append(picture)
                if let cutout = clip.video?.cutout, cutout.enabled {
                    // While a long take is matted, a clip is cut out as soon
                    // as the stretch it plays is (`MatteSpans`).
                    var matte = picture
                    matte.role = .matte
                    matte.alpha = false
                    // A stretch made before the matte job took holds in
                    // (`MatteSpans.span`) can miss a held frame from
                    // outside what the clip plays. It still mattes the clip:
                    // its holds show the matte of the frame playing under
                    // them, rather than the whole clip going uncut until the
                    // file's matte is done.
                    if !matte.holds.isEmpty, assets?.matteURL(for: item, cutout: cutout, covering: ZoomUpscaling.sourceRange(of: matte)) == nil {
                        var bare = matte
                        bare.holds = []
                        let plays = ZoomUpscaling.sourceRange(of: bare)
                        if assets?.matteURL(for: item, cutout: cutout, covering: plays) != nil { matte = bare }
                    }
                    let played = ZoomUpscaling.sourceRange(of: matte)
                    if assets?.matteURL(for: item, cutout: cutout, covering: played) != nil {
                        videoSegments.append(matte)
                        if assets?.matteIsStandIn(for: item, cutout: cutout, covering: played) == true {
                            warnings.add("The cutout matte for \(item.path) is still being remade with the clean plate; this uses the one before it.")
                        }
                    } else {
                        // Per clip: while a long take is matted stretch by stretch, some of
                        // its clips are cut out and some aren't, and a frame should only
                        // warn about the clip it shows (`RenderWarnings.relevant`).
                        warnings.add("No cutout matte for \(item.path) yet (clip \(clip.id)), showing the full frame.")
                    }
                }
            }
        }
        let videoTrackCount = assignTracks(&videoSegments)
        // Instructions have to cover every picture on the composition's
        // tracks. With a stretch of track past the last one, AVFoundation
        // calls the whole video composition invalid and the viewer plays
        // black, while exports and stills look fine: the coordinators
        // Shorts ended at 66.666 s, under a millisecond short of the frame
        // their last clips' ends moved onto (20 Nov 2026). A transition's
        // handle past a last clip shorter than its half can do the same.
        duration = max(duration, videoSegments.map(\.timeline.end).max() ?? .zero)

        // MARK: Instructions

        var tracksOfClip: [String: (picture: Int?, matte: Int?)] = [:]
        for segment in videoSegments {
            var entry = tracksOfClip[segment.clipID] ?? (nil, nil)
            if segment.role == .picture { entry.picture = segment.track } else { entry.matte = segment.track }
            tracksOfClip[segment.clipID] = entry
        }

        var bounds = Set<Time>([.zero, duration])
        for clips in planned {
            for p in clips {
                bounds.insert(p.visible.start)
                bounds.insert(p.visible.end)
            }
        }
        for list in windows {
            for w in list {
                bounds.insert(w.window.start)
                bounds.insert(w.window.end)
            }
        }
        let times = bounds.filter { $0 >= .zero && $0 <= duration }.sorted()
        var instructions: [PlannedInstruction] = []
        for (a, b) in zip(times, times.dropFirst()) where a < b {
            let middle = Time(flicks: a.flicks + (b.flicks - a.flicks) / 2)
            var stack: [StackNode] = []
            for trackIndex in planned.indices {
                stack += nodes(
                    at: middle, clips: planned[trackIndex], windows: windows[trackIndex],
                    tracksOfClip: tracksOfClip
                )
            }
            if var last = instructions.last, last.stack == stack, last.range.end == a {
                last.range = TimeRange(start: last.range.start, end: b)
                instructions[instructions.count - 1] = last
            } else {
                instructions.append(PlannedInstruction(range: TimeRange(start: a, end: b), stack: stack))
            }
        }

        // MARK: Audio

        var audioSegments: [PlannedSegment] = []
        let soloing = project.audioTracks.contains { $0.solo && !$0.muted }
        for track in project.audioTracks where !track.muted && (!soloing || track.solo) {
            let trackWindows = transitionWindows(track, trackIndex: 0)
            let (heads, tails) = extensions(track, trackWindows)
            // Muted clips are left out entirely, so they never count as the
            // neighbour of a seamless join.
            let enabled = track.clips.filter { $0.enabled && !($0.audio?.muted ?? false) }
            for (index, clip) in enabled.enumerated() {
                guard case .media(let mediaID) = clip.content, let item = mediaByID[mediaID], item.hasAudio else { continue }
                let audio = clip.audio ?? AudioProperties()

                var head = heads[clip.id] ?? .zero
                let tail = tails[clip.id] ?? .zero
                if !clip.freezeFrame {
                    head = min(head, Time(seconds: max(0, clip.sourceStart.seconds) / clip.speed))
                }
                // Not before the timeline starts, as pictures (above).
                head = min(head, clip.start)
                let timeline = TimeRange(start: clip.start - head, end: clip.end + tail)
                let headWindow = trackWindows.first { $0.transition.toClipID == clip.id }?.window
                let tailWindow = trackWindows.first { $0.transition.fromClipID == clip.id }?.window
                let previous = index > 0 ? enabled[index - 1] : nil
                let next = index + 1 < enabled.count ? enabled[index + 1] : nil
                let seamlessIn = previous.map { isSeamless($0, clip) } ?? false
                let seamlessOut = next.map { isSeamless(clip, $0) } ?? false

                // Normalising is a constant gain from the file's measured
                // loudness; the clip gain (and its keyframes) go on top in
                // the envelope. The viewer, review clips and export all take
                // their sound from this plan, so they level the same.
                var constant = 1.0
                var levelDB = audio.gainDB
                if let target = audio.normalizeTo {
                    let measured = assets?.loudness(for: item)?.integratedLUFS
                    if let gain = AudioLevels.normalizeGainDB(target: target, measuredLUFS: measured) {
                        constant *= AudioEnvelope.gain(dB: gain)
                        levelDB += gain
                    } else {
                        warnings.add("No loudness measurement for \(item.path) yet, so it isn't normalised.")
                    }
                }
                // A separation, once its stems exist, replaces the clip's
                // sound (and Apple's isolation) entirely.
                let separation = audio.separation.flatMap { s in assets?.separation(for: item, prompt: s.prompt).map { _ in s } }
                if let wanted = audio.separation, separation == nil {
                    warnings.add("No SAM Audio separation of \(item.path) by \"\(wanted.prompt)\" yet, so it plays without it: `tandem separate \"\(item.path)\" \"\(wanted.prompt)\"` makes it.")
                }
                let isolation = separation == nil ? min(max(audio.voiceIsolation, 0), 1) : 0
                let isolated = isolation > 0 && assets?.isolatedVoiceURL(for: item) != nil
                if isolation > 0 && !isolated {
                    warnings.add("No isolated voice for \(item.path) yet, playing the original.")
                }

                let shape = AudioEnvelope.Shape(
                    clip: clip, segment: timeline, headWindow: headWindow, tailWindow: tailWindow,
                    microFadeIn: headWindow == nil && !seamlessIn && audio.fadeIn < microFade,
                    microFadeOut: tailWindow == nil && !seamlessOut && audio.fadeOut < microFade
                )
                let sourceStart = clip.freezeFrame ? clip.sourceStart : clip.sourceStart - head.scaled(by: clip.speed)
                let original = PlannedSegment(
                    clipID: clip.id, mediaID: item.id, role: .sound, timeline: timeline,
                    sourceStart: sourceStart, speed: clip.speed, freeze: clip.freezeFrame,
                    envelope: AudioEnvelope.points(shape, constantGain: constant * (isolated ? 1 - isolation : 1)),
                    levelDB: levelDB
                )
                if let separation {
                    let levels = [(PlannedSegment.Role.separationTarget(separation.prompt), separation.target),
                                  (.separationResidual(separation.prompt), separation.residual)]
                    for (role, level) in levels where level > 0 {
                        var stem = original
                        stem.role = role
                        stem.envelope = AudioEnvelope.points(shape, constantGain: constant * min(level, 2))
                        audioSegments.append(stem)
                    }
                    continue
                }
                if !isolated || isolation < 1 {
                    audioSegments.append(original)
                }
                if isolated {
                    var voice = original
                    voice.role = .isolatedVoice
                    voice.envelope = AudioEnvelope.points(shape, constantGain: constant * isolation)
                    audioSegments.append(voice)
                }
            }
        }
        // Without the files' formats, which the assembler reads and then
        // assigns tracks again with (`PlannedSegment.format`).
        let audioTrackCount = assignTracks(&audioSegments)

        return RenderPlan(
            duration: duration,
            videoSegments: videoSegments,
            audioSegments: audioSegments,
            videoTrackCount: videoTrackCount,
            audioTrackCount: audioTrackCount,
            instructions: instructions,
            warnings: warnings.list
        )
    }

    // MARK: - Helpers

    struct PlannedClip {
        var clip: Clip
        var trackIndex: Int
        /// The clip's range plus any transition handles it plays through.
        var visible: TimeRange
    }

    /// When each transition on a track plays. A transition between two clips
    /// is centred on the cut; one at a clip's head or tail sits inside it.
    static func transitionWindows(_ track: Track, trackIndex: Int) -> [TransitionRef] {
        // One rule for when a transition plays (`Transition.window(on:)`),
        // shared with the timeline's drawing and the transition's sound.
        track.transitions.compactMap { t in
            t.window(on: track).map { TransitionRef(transition: t, window: $0, trackIndex: trackIndex) }
        }
        .sorted { $0.window.start < $1.window.start }
    }

    /// How far each clip plays past its edges to cover centred transitions.
    static func extensions(_ track: Track, _ windows: [TransitionRef]) -> (heads: [String: Time], tails: [String: Time]) {
        var heads: [String: Time] = [:]
        var tails: [String: Time] = [:]
        let clips = Dictionary(track.clips.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for w in windows {
            guard let fromID = w.transition.fromClipID, let toID = w.transition.toClipID,
                  let from = clips[fromID], let to = clips[toID] else { continue }
            tails[fromID] = w.window.end - from.end
            heads[toID] = to.start - w.window.start
        }
        return (heads, tails)
    }

    /// Two clips that continue the same media without a jump, so the cut
    /// between them is inaudible and needs no micro-fade.
    static func isSeamless(_ a: Clip, _ b: Clip) -> Bool {
        guard a.end == b.start, let media = a.mediaID, media == b.mediaID,
              a.speed == b.speed, !a.freezeFrame, !b.freezeFrame,
              abs((a.sourceEnd - b.sourceStart).flicks) <= Time.flicksPerSample48k else { return false }
        let x = a.audio ?? AudioProperties()
        let y = b.audio ?? AudioProperties()
        return x.gainDB == y.gainDB && x.normalizeTo == y.normalizeTo && x.voiceIsolation == y.voiceIsolation && x.separation == y.separation
            && x.effects.map(\.withoutID) == y.effects.map(\.withoutID)
            && x.fadeOut == .zero && y.fadeIn == .zero
            && a.keyframes["audio.gainDB"] == nil && b.keyframes["audio.gainDB"] == nil
    }

    /// Interval partitioning: each segment goes on the first composition
    /// track that's free when it starts. Clips joined by a transition
    /// overlap, so they land on different tracks (the classic A/B roll).
    /// Returns the number of tracks used.
    ///
    /// Pictures with alpha only go on tracks with other pictures with
    /// alpha. AVFoundation decodes a track's files with one decoder while
    /// their codec and size match, and a plain HEVC decoder drops the alpha
    /// of HEVC with alpha, even across a gap or when reading starts after
    /// the plain file. Every proxy is 1080p HEVC, so an overlay's proxy on a
    /// track after a camera's showed black wherever it was clear, while
    /// playing and in `tandem check` (issue #10). Alpha after alpha, and
    /// plain after alpha, decode fine.
    ///
    /// Sound only shares a track with sound in the same audio format. With
    /// a gain tap on the track (`GainTap`), a track that changes format
    /// part way, say from a camera's AAC to a sound effect's PCM or from
    /// mono to stereo, stalls AVFoundation's reader for good or reads the
    /// wrong number of samples. Files in the same format share fine.
    static func assignTracks(_ segments: inout [PlannedSegment]) -> Int {
        let order = segments.indices.sorted {
            segments[$0].timeline.start == segments[$1].timeline.start ? $0 < $1 : segments[$0].timeline.start < segments[$1].timeline.start
        }
        var ends: [Time] = []
        var kinds: [(alpha: Bool, format: String)] = []
        for i in order {
            let range = segments[i].timeline
            let kind = (alpha: segments[i].alpha, format: segments[i].format)
            if let free = ends.indices.first(where: { ends[$0] <= range.start && kinds[$0] == kind }) {
                segments[i].track = free
                ends[free] = range.end
            } else {
                segments[i].track = ends.count
                ends.append(range.end)
                kinds.append(kind)
            }
        }
        return ends.count
    }

    /// The stack nodes one track contributes at `time`: its visible clips,
    /// folded into transition nodes for every transition playing then.
    static func nodes(
        at time: Time,
        clips: [PlannedClip],
        windows: [TransitionRef],
        tracksOfClip: [String: (picture: Int?, matte: Int?)]
    ) -> [StackNode] {
        var groups: [(node: StackNode, clips: Set<String>)] = clips
            .filter { $0.visible.contains(time) }
            .map { planned in
                let tracks = tracksOfClip[planned.clip.id]
                let ref = LayerRef(
                    clipID: planned.clip.id, trackIndex: planned.trackIndex,
                    pictureTrack: tracks?.picture ?? nil, matteTrack: tracks?.matte ?? nil
                )
                return (StackNode.layer(ref), [planned.clip.id])
            }
        for w in windows where w.window.contains(time) {
            let fromIndex = w.transition.fromClipID.flatMap { id in groups.firstIndex { $0.clips.contains(id) } }
            let toIndex = w.transition.toClipID.flatMap { id in groups.firstIndex { $0.clips.contains(id) } }
            if fromIndex == nil && toIndex == nil { continue }
            if let fromIndex, let toIndex, fromIndex == toIndex { continue }
            let node = StackNode.transition(w, from: fromIndex.map { groups[$0].node }, to: toIndex.map { groups[$0].node })
            let indices = [fromIndex, toIndex].compactMap { $0 }
            let members = indices.reduce(into: Set<String>()) { $0.formUnion(groups[$1].clips) }
            let insertAt = indices.min() ?? 0
            for i in indices.sorted(by: >) { groups.remove(at: i) }
            groups.insert((node, members), at: insertAt)
        }
        return groups.map(\.node)
    }

    /// Collects warnings without repeating any.
    struct Warnings {
        private(set) var list: [String] = []
        private var seen = Set<String>()

        mutating func add(_ message: String) {
            if seen.insert(message).inserted { list.append(message) }
        }
    }
}

extension Effect {
    /// The effect with its ID blanked, to compare what two clips' effects
    /// do (a split gives the halves their own IDs).
    var withoutID: Effect {
        var copy = self
        copy.id = ""
        return copy
    }
}

extension Int64 {
    /// Division rounding towards minus infinity.
    func floorDivided(by divisor: Int64) -> Int64 {
        let q = self / divisor
        return (self % divisor != 0 && (self < 0) != (divisor < 0)) ? q - 1 : q
    }
}
