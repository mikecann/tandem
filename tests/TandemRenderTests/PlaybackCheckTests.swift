import AVFoundation
import CoreImage
import XCTest
import TandemCore
import TandemMedia
@testable import TandemRender

// The playback check: random small timelines, each drawn through every way
// Tandem draws a timeline, which must all agree.
//
// Five bugs in a row (#132, #133, #134, #136, #138) were the same kind: one
// of those ways disagreed with the others on a timeline that was a little
// awkward, and Mike found each by hand while editing. The viewer played
// black on a timeline ending 0.7 ms short of a frame and inside a run of
// one-frame freezes; it stalled in a freeze; iPhone HDR looked different
// paused than exported; the privacy check failed on a video whose last frame
// was 14 ms long; and SDR footage changed colour once an HLG clip was
// anywhere in the project. Each fix came with a test for its own case. This
// builds timelines with those awkward cases mixed together (ends just off a
// frame, short last frames and clips, runs of one-frame freezes and holds,
// HLG next to SDR, speed changes, transitions near the end, 29.97 next to
// 30 and 60 fps) and draws each one through:
//
// - the viewer's player (AVPlayer and AVPlayerItemVideoOutput), paused at a
//   few frames and playing for a moment,
// - paused stills, which `tandem frame` and the viewer's paused frame use,
// - an export, read back from the file,
// - `tandem check`'s reader (`FrameScanner`), every frame,
// - the privacy check's reader (`FrameTextReader` through `PrivacyCheck`),
//   every frame.
//
// A run fails when a path throws, stalls (each has a deadline), misses
// frames the export has, shows a different frame of a file, is black where
// another has a picture, or is further off in colour than encoding explains.
// Paths can all be wrong together (#138 was), so stills of SDR footage are
// also held to the colours their files were drawn with.
// A failing timeline is shrunk to the fewest, simplest steps that still fail
// the same way, and printed with its seed.
//
// By default six seeds run, about 2 minutes on tinker-desk. For a deep run:
// `TANDEM_PLAYBACK_SEEDS=50 swift test --filter PlaybackCheckTests`, and
// `TANDEM_PLAYBACK_SEED=<n>` replays one seed. tests/nightly-playback.sh runs
// it with many seeds on tinker-desk.

/// One step towards a timeline. Each carries plain numbers that are turned
/// into a clip, a transition or an overlay against the timeline as it is at
/// that step, so a step still means something once the steps before it are
/// shrunk away, and smaller numbers make simpler edits.
enum PlaybackStep: CustomStringConvertible {
    /// A clip on the main track, after the last one.
    case clip([UInt32])
    /// A run of one-frame freezes on the main track, as an agent leaves when
    /// it cuts the talk under a held screen (#132).
    case freezes([UInt32])
    /// A transition between the last two clips on the main track, or a fade
    /// at the end of the last one.
    case transition([UInt32])
    /// A picture in picture on a track above.
    case overlay([UInt32])
    /// Moves the end of the last clip on the main track off its frame by a
    /// hair (0.7 ms short, as the coordinators Shorts ended, or 14 ms into
    /// the next frame, as the Sammy cam video did).
    case endOffFrame([UInt32])

    var description: String {
        switch self {
        case .clip(let d): return "clip(\(d))"
        case .freezes(let d): return "freezes(\(d))"
        case .transition(let d): return "transition(\(d))"
        case .overlay(let d): return "overlay(\(d))"
        case .endOffFrame(let d): return "endOffFrame(\(d))"
        }
    }

    static func draw(_ random: inout PlaybackRandom) -> PlaybackStep {
        let draws = random.draws(8)
        switch random.int(0...99) {
        case 0..<45: return .clip(draws)
        case 45..<58: return .freezes(draws)
        case 58..<75: return .transition(draws)
        case 75..<88: return .overlay(draws)
        default: return .endOffFrame(draws)
        }
    }

    static func shrink(_ step: PlaybackStep) -> [PlaybackStep] {
        switch step {
        case .clip(let d): return shrinkPlaybackDraws(d).map(PlaybackStep.clip)
        case .freezes(let d): return [.clip(d)] + shrinkPlaybackDraws(d).map(PlaybackStep.freezes)
        case .transition(let d): return shrinkPlaybackDraws(d).map(PlaybackStep.transition)
        case .overlay(let d): return shrinkPlaybackDraws(d).map(PlaybackStep.overlay)
        case .endOffFrame(let d): return shrinkPlaybackDraws(d).map(PlaybackStep.endOffFrame)
        }
    }
}

struct PlaybackSetup: CustomStringConvertible {
    var frameRate: FrameRate
    var description: String {
        frameRate.denominator == 1 ? "\(frameRate.numerator) fps" : String(format: "%.3f fps", frameRate.framesPerSecond)
    }
}

/// The test films, made once a run and shared by every timeline: one
/// colour on the left of the frame and another on the right of each, and
/// the frame's index in binary along the bottom, so a frame read back says
/// which file and which frame of it it shows.
struct PlaybackLibrary {
    struct File {
        var id: String
        var url: URL
        var rate: FrameRate
        var duration: Time
        var hlg: Bool
        /// The colours drawn on each half, R'G'B' 0...1.
        var left: [CGFloat]
        var right: [CGFloat]
    }

    var files: [File]
    static let size = CGSize(width: 320, height: 180)
    /// The bottom quarter holds the index; the rest is the picture compared.
    /// On an even row, so 4:2:0 chroma doesn't bleed across it.
    static let band: CGFloat = 136

    static func draw(_ index: Int, _ context: CGContext, left: [CGFloat], right: [CGFloat]) {
        context.setFillColor(CGColor(srgbRed: left[0], green: left[1], blue: left[2], alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: size.width / 2, height: band))
        context.setFillColor(CGColor(srgbRed: right[0], green: right[1], blue: right[2], alpha: 1))
        context.fill(CGRect(x: size.width / 2, y: 0, width: size.width / 2, height: band))
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: band, width: size.width, height: size.height - band))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        for bit in 0..<8 where index & (1 << bit) != 0 {
            context.fill(CGRect(x: CGFloat(bit) * size.width / 8, y: band, width: size.width / 8, height: size.height - band))
        }
    }

    static func make(_ media: TestMedia) async throws -> PlaybackLibrary {
        // Colours well clear of black, and skin and orange, which #138's
        // round trip through HLG moved the most.
        let specs: [(id: String, name: String, fps: Int32, ntsc: Bool, seconds: Double, partFrame: Bool, codec: AVVideoCodecType, hlg: Bool, tenBit: Bool, left: [CGFloat], right: [CGFloat])] = [
            ("med_a", "a30.mov", 30, false, 4, false, .h264, false, true, [0.75, 0.58, 0.5], [0.2, 0.5, 0.55]),
            ("med_b", "b2997.mov", 30, true, 4, false, .h264, false, true, [0.85, 0.45, 0.2], [0.45, 0.5, 0.6]),
            ("med_c", "c60.mov", 60, false, 3, false, .hevc, false, true, [0.3, 0.65, 0.3], [0.7, 0.3, 0.6]),
            // Ends 14 ms into its 49th frame.
            ("med_d", "d24.mov", 24, false, 2.014, true, .h264, false, true, [0.8, 0.75, 0.3], [0.7, 0.25, 0.25]),
            // An iPhone's HDR take, and an 8-bit HLG file like its proxy.
            ("med_h", "h30.mov", 30, false, 3, false, .hevc, true, true, [0.6, 0.45, 0.3], [0.3, 0.5, 0.6]),
            ("med_p", "p30.mov", 30, false, 2.5, false, .hevc, true, false, [0.5, 0.55, 0.35], [0.65, 0.35, 0.4])
        ]
        var files: [File] = []
        for spec in specs {
            let url = try await media.movie(spec.name, seconds: spec.seconds, size: size, fps: spec.fps, codec: spec.codec, hlg: spec.hlg, tenBit: spec.tenBit,
                                            ntsc: spec.ntsc, partFrame: spec.partFrame, draw: { index, context in draw(index, context, left: spec.left, right: spec.right) })
            // The file's real length, as a scan of the folder would probe it.
            let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)[0]
            let range = try await track.load(.timeRange)
            let rate = spec.ntsc ? FrameRate(Int64(spec.fps) * 1000, 1001) : FrameRate(Int64(spec.fps))
            files.append(File(id: spec.id, url: url, rate: rate, duration: Time(cmTime: range.end), hlg: spec.hlg, left: spec.left, right: spec.right))
        }
        return PlaybackLibrary(files: files)
    }

    func item(_ file: File) -> MediaItem {
        MediaItem(id: file.id, path: file.url.path, kind: .video, role: .broll, duration: file.duration, frameRate: file.rate,
                  width: Int(Self.size.width), height: Int(Self.size.height), hasVideo: true)
    }
}

/// Builds a project from steps. A step that would leave the project with a
/// validation error is skipped, as the editor would refuse it.
struct PlaybackTimeline {
    let library: PlaybackLibrary
    let setup: PlaybackSetup
    var main: [Clip] = []
    var mainTransitions: [Transition] = []
    var overlays: [Clip] = []
    var ids = 0
    /// Timelines are kept short so a run stays quick.
    static let longest = Time(seconds: 6)

    init(library: PlaybackLibrary, setup: PlaybackSetup) {
        self.library = library
        self.setup = setup
    }

    var rate: FrameRate { setup.frameRate }
    var frame: Time { rate.frameDuration }
    var mainEnd: Time { main.last?.end ?? .zero }

    var project: Project {
        var video = [Track(kind: .video, name: "Main", clips: main, transitions: mainTransitions)]
        if !overlays.isEmpty { video.append(Track(kind: .video, name: "PiP", clips: overlays)) }
        let used = Set((main + overlays).compactMap(\.mediaID))
        return Project(name: "Playback check", settings: ProjectSettings(width: Int(PlaybackLibrary.size.width), height: Int(PlaybackLibrary.size.height), frameRate: rate),
                       media: library.files.filter { used.contains($0.id) }.map(library.item), videoTracks: video, audioTracks: [])
    }

    mutating func newID(_ prefix: String) -> String {
        ids += 1
        return "\(prefix)_\(ids)"
    }

    static func build(_ library: PlaybackLibrary, _ setup: PlaybackSetup, _ steps: [PlaybackStep]) -> PlaybackTimeline {
        var timeline = PlaybackTimeline(library: library, setup: setup)
        for step in steps {
            var next = timeline
            next.apply(step)
            if !ProjectValidator.validate(next.project).contains(where: { $0.severity == .error }) { timeline = next }
        }
        return timeline
    }

    /// A time in `file` on its own frame grid, or a hair off it.
    func sourceTime(_ d: inout PlaybackDraws, in file: PlaybackLibrary.File, before end: Time) -> Time {
        let frames = max(1, end.frameIndex(at: file.rate))
        var time = Time.frames(Int64(d.below(Int(frames))), at: file.rate)
        if d.chance(15) { time += Time(flicks: Int64(d.fraction() * Double(file.rate.flicksPerFrame) * 0.9)) }
        return time
    }

    mutating func apply(_ step: PlaybackStep) {
        switch step {
        case .clip(let values):
            var d = PlaybackDraws(values)
            guard mainEnd < Self.longest, let file = d.pick(library.files) else { return }
            // Very short (a frame or three, the last clip of #132's
            // transitions), short, or longer.
            let frames: Int
            switch d.below(4) {
            case 0: frames = 1 + d.below(3)
            case 1: frames = 4 + d.below(12)
            default: frames = 15 + d.below(45)
            }
            let speed = d.chance(25) ? d.pick([0.5, 1.5, 2, 0.75])! : 1
            let freeze = d.chance(12)
            let holdEdges = !freeze && d.chance(10)
            let gap = d.chance(10) ? Time.frames(Int64(1 + d.below(8)), at: rate) : .zero
            var duration = Time.frames(Int64(frames), at: rate)
            var source: Time
            if freeze {
                source = sourceTime(&d, in: file, before: file.duration - file.rate.frameDuration)
            } else {
                // Fit the clip into its file, unless it holds the file's edges.
                let fits = Time(seconds: file.duration.seconds / speed) - frame
                if duration > fits, !holdEdges { duration = max(frame, Time.frames(fits.frameIndex(at: rate), at: rate)) }
                let room = file.duration - duration.scaled(by: speed)
                source = room > .zero ? sourceTime(&d, in: file, before: room) : .zero
                if holdEdges {
                    // Run past the file's end, or start before its first frame.
                    let over = Time.frames(Int64(1 + d.below(12)), at: file.rate)
                    source = d.chance(70) ? max(.zero, file.duration - duration.scaled(by: speed) + over) : -over
                }
            }
            var clip = Clip(id: newID("clip"), content: .media(mediaID: file.id), start: mainEnd + gap, duration: duration,
                            sourceStart: source, speed: speed, freezeFrame: freeze, holdEdges: holdEdges)
            if !freeze, !holdEdges, d.chance(20) {
                // A held frame (`holdFrame`) over part of the clip.
                let used = clip.sourceDuration
                let from = clip.sourceStart + Time(seconds: used.seconds * d.fraction() * 0.5)
                let to = min(clip.sourceEnd, from + Time(seconds: used.seconds * (0.1 + d.fraction() * 0.4)))
                if to > from { clip.holds = [HeldFrame(source: TimeRange(start: from, end: to), frame: from)] }
            }
            main.append(clip)
        case .freezes(let values):
            var d = PlaybackDraws(values)
            guard mainEnd < Self.longest, let file = d.pick(library.files) else { return }
            // One frame each, of one held frame or of two by turns.
            let count = 2 + d.below(24)
            let first = sourceTime(&d, in: file, before: file.duration - file.rate.frameDuration)
            let second = d.chance(50) ? sourceTime(&d, in: file, before: file.duration - file.rate.frameDuration) : first
            var start = mainEnd
            for i in 0..<count {
                main.append(Clip(id: newID("freeze"), content: .media(mediaID: file.id), start: start, duration: frame,
                                 sourceStart: i % 2 == 0 ? first : second, freezeFrame: true))
                start += frame
            }
        case .transition(let values):
            var d = PlaybackDraws(values)
            guard let last = main.last else { return }
            let type = d.pick([TransitionType.dissolve, .fadeToBlack, .wipe, .push, .fadeFromBlack, .slide])!
            let duration = Time.frames(Int64(2 + d.below(29)), at: rate)
            let direction: Direction? = type == .wipe || type == .push || type == .slide ? d.pick([Direction.left, .right, .up, .down]) : nil
            if main.count >= 2, main[main.count - 2].end == last.start, type != .fadeToBlack, type != .fadeFromBlack, d.chance(80) {
                mainTransitions.append(Transition(id: newID("tr"), type: type, direction: direction, duration: duration, fromClipID: main[main.count - 2].id, toClipID: last.id))
            } else if type == .fadeFromBlack {
                mainTransitions.append(Transition(id: newID("tr"), type: .fadeFromBlack, duration: duration, fromClipID: nil, toClipID: last.id))
            } else {
                mainTransitions.append(Transition(id: newID("tr"), type: .fadeToBlack, duration: duration, fromClipID: last.id, toClipID: nil))
            }
        case .overlay(let values):
            var d = PlaybackDraws(values)
            guard mainEnd > .zero, let file = d.pick(library.files) else { return }
            let start = Time.frames(mainEnd.frameIndex(at: rate) * Int64(d.below(100)) / 100, at: rate)
            var duration = Time.frames(Int64(3 + d.below(40)), at: rate)
            duration = min(duration, file.duration - frame)
            let freeze = d.chance(20)
            let room = file.duration - duration
            let source = freeze ? sourceTime(&d, in: file, before: file.duration - file.rate.frameDuration) : (room > .zero ? sourceTime(&d, in: file, before: room) : .zero)
            // In the top three quarters, so the main track's frame index
            // along the bottom stays readable.
            let place = Transform(position: Point(x: 0.25 + 0.5 * d.fraction(), y: 0.32), scale: 0.4)
            overlays.append(Clip(id: newID("pip"), content: .media(mediaID: file.id), start: start, duration: duration, sourceStart: source,
                                 freezeFrame: freeze, video: VideoProperties(transform: place)))
            overlays.sort { $0.start < $1.start }
        case .endOffFrame(let values):
            var d = PlaybackDraws(values)
            guard let last = main.last else { return }
            // Seconds: 0.7 ms short of the frame (the coordinators Shorts),
            // 0.7 ms over, 14 ms into the next (the Sammy cam), 1.5 ms over
            // (just past the millisecond `RenderPlanner.onFrames` snaps),
            // and half a frame.
            let shift = d.pick([-0.0007, 0.0007, 0.014, 0.0015, -0.005, frame.seconds / 2])!
            let duration = last.duration + Time(seconds: shift)
            guard duration > Time(seconds: 0.002) else { return }
            main[main.count - 1].duration = duration
        }
    }

    /// Whether a transition on the main track could be drawing at `time`,
    /// with a frame either side to spare.
    func inTransition(_ time: Time) -> Bool {
        mainTransitions.contains { transition in
            let from = main.first { $0.id == transition.fromClipID }, to = main.first { $0.id == transition.toClipID }
            let cut = to?.start ?? from?.end ?? .zero
            let reach = transition.duration + frame + frame
            return time >= cut - reach && time <= cut + reach
        }
    }

    /// The timeline, a line a clip, for a failure's report.
    var summary: String {
        func line(_ clip: Clip) -> String {
            var words = [String(format: "%.4f-%.4f", clip.start.seconds, clip.end.seconds), clip.mediaID ?? "?", String(format: "from %.4f", clip.sourceStart.seconds)]
            if clip.speed != 1 { words.append("speed \(clip.speed)") }
            if clip.freezeFrame { words.append("freeze") }
            if clip.holdEdges { words.append("holds edges") }
            for hold in clip.holds { words.append(String(format: "holds %.4f over %.4f-%.4f", hold.frame.seconds, hold.source.start.seconds, hold.source.end.seconds)) }
            return words.joined(separator: " ")
        }
        var lines = ["\(setup), \(main.count) clips, ends at \(String(format: "%.4f", project.duration.seconds)) s"]
        lines += main.map { "  main " + line($0) }
        lines += mainTransitions.map { "  transition \($0.type.rawValue)\($0.direction.map { " \($0.rawValue)" } ?? "") \(String(format: "%.4f", $0.duration.seconds)) s from \($0.fromClipID ?? "-") to \($0.toClipID ?? "-")" }
        lines += overlays.map { "  pip " + line($0) }
        return lines.joined(separator: "\n")
    }
}

/// What a path showed for one frame: a 32 by 18 grid of cells (the check
/// scan's own tile grid), each cell's mean R'G'B' (0...255), or only its
/// luma for the scan, which keeps no more; and, but for the scan, the luma
/// of every pixel, to read the frame indexes of the files in it.
struct PlaybackLook {
    static let columns = 32, rows = 18
    /// Rows above the frame index band, the picture compared.
    static let pictureRows = 13
    var rgb: [Double]?
    var luma: [Double]
    var fine: Levels?

    init(_ grid: Levels, fine: Levels?) {
        rgb = grid.rgb
        luma = grid.lumas
        self.fine = fine
    }

    init(scan: FrameStats) {
        rgb = nil
        luma = scan.thumbnail.map(Double.init)
    }

    static let size = (width: Int(PlaybackLibrary.size.width), height: Int(PlaybackLibrary.size.height))

    static func of(_ buffer: CVPixelBuffer) -> PlaybackLook { of(fine: Levels(buffer, width: size.width, height: size.height)) }
    static func of(_ image: CGImage) -> PlaybackLook { of(fine: Levels(image, width: size.width, height: size.height)) }

    /// The grid as the mean of every pixel in each cell. Not `Levels` made
    /// at grid size, which samples a few pixels a cell: those can land on
    /// the edge of a colour, where 4:2:0 paths and the RGB stills differ
    /// by tens of levels in a pixel or two.
    static func of(fine: Levels) -> PlaybackLook {
        var sums = [Double](repeating: 0, count: columns * rows * 3), counts = [Double](repeating: 0, count: columns * rows)
        for y in 0..<fine.height {
            for x in 0..<fine.width {
                let cell = (y * rows / fine.height) * columns + x * columns / fine.width
                for c in 0..<3 { sums[cell * 3 + c] += fine.rgb[(y * fine.width + x) * 3 + c] }
                counts[cell] += 1
            }
        }
        let grid = Levels(width: columns, height: rows, rgb: sums.indices.map { sums[$0] / max(counts[$0 / 3], 1) })
        return PlaybackLook(grid, fine: fine)
    }

    /// Mean luma of the picture above the band.
    var pictureLuma: Double { luma.prefix(Self.pictureRows * Self.columns).reduce(0, +) / Double(Self.pictureRows * Self.columns) }

    /// The index the stripes along the bottom of a file's frame spell, its
    /// frame drawn over `rect` of the canvas (y down), or nil where they
    /// aren't clearly black and white (a dissolve or fade over them). The
    /// scan reads only the whole frame's, from its tiles.
    func index(in rect: CGRect = CGRect(origin: .zero, size: PlaybackLibrary.size)) -> Int? {
        var value = 0
        for bit in 0..<8 {
            let mean: Double
            if let fine {
                let x = Int(rect.minX + rect.width * (CGFloat(bit) + 0.5) / 8), y = Int(rect.minY + rect.height * 7 / 8)
                var total = 0.0, n = 0.0
                let lumas = fine.lumas
                for dy in -1...1 {
                    for dx in -1...1 {
                        let px = min(max(x + dx, 0), fine.width - 1), py = min(max(y + dy, 0), fine.height - 1)
                        total += lumas[py * fine.width + px]
                        n += 1
                    }
                }
                mean = total / n
            } else {
                guard rect.width >= PlaybackLibrary.size.width else { return nil }
                var total = 0.0
                for row in 15...16 { for column in (bit * 4 + 1)...(bit * 4 + 2) { total += luma[row * Self.columns + column] } }
                mean = total / 4
            }
            if mean > 170 { value |= 1 << bit } else if mean > 60 { return nil }
        }
        return value
    }

    /// How far apart two looks are over the picture: the mean difference
    /// per cell and channel, and the worst cell's. In luma when either has
    /// only that.
    func difference(_ other: PlaybackLook) -> (mean: Double, worst: Double) {
        let cells = Self.pictureRows * Self.columns
        var total = 0.0, worst = 0.0
        if let a = rgb, let b = other.rgb {
            for cell in 0..<cells {
                let d = (0..<3).map { abs(a[cell * 3 + $0] - b[cell * 3 + $0]) }
                total += d.reduce(0, +) / 3
                worst = max(worst, d.max()!)
            }
        } else {
            for cell in 0..<cells {
                let d = abs(luma[cell] - other.luma[cell])
                total += d
                worst = max(worst, d)
            }
        }
        return (total / Double(cells), worst)
    }

    var colour: String {
        guard let rgb else { return String(format: "luma %.0f", pictureLuma) }
        func mean(_ from: Int, _ to: Int) -> String {
            var sums = [0.0, 0.0, 0.0], n = 0.0
            for row in 0..<Self.pictureRows {
                for column in from..<to {
                    for c in 0..<3 { sums[c] += rgb[(row * Self.columns + column) * 3 + c] }
                    n += 1
                }
            }
            return sums.map { String(format: "%.0f", $0 / n) }.joined(separator: "/")
        }
        return "left \(mean(0, 16)), right \(mean(16, 32))"
    }
}

final class PlaybackCheckTests: XCTestCase {
    // Encoding a frame of flat colours moves it a level or two; anything
    // over these is a path drawing it differently. The worst cell allows for
    // edges an encoder softens (a picture in picture's, a wipe's).
    static let meanTolerance = 5.0
    static let cellTolerance = 40.0
    /// How far the still may be from the colours a file was drawn with:
    /// H.264 and HEVC at these bitrates keep flat colours within a few levels.
    static let sourceTolerance = 8.0

    /// Seeds that fail for bugs this check found and that aren't fixed
    /// yet, skipped unless replayed with TANDEM_PLAYBACK_SEED. Take a seed
    /// out once its bug is fixed, with what it was in the commit. The first
    /// runs' other seeds (3, 5, 9, 12, 33, 44, 53, 56, 60) were held frames
    /// showing another frame of the file in exports and the check, a
    /// timeline ending under a millisecond past a frame, and a transition
    /// reaching back before 0, all fixed.
    static let knownFailures: [UInt64: String] = [
        // Shrunk: one clip of a 30 fps file at 1.5x from 0, 0 to 0.1333 s
        // in a 30 fps project (the hold over its first 0.02 s of the file
        // plays no part). Reading a scaled edit, an AVAssetReader (exports
        // and the check's scan) works out a file time 10 to 100 µs short of
        // the real one, so where a frame's exact file time is a file frame's
        // start (frame 2 here, 0.1 s into the file, frame 3's start) it
        // shows the frame before, while stills and the player, which are
        // exact, show the frame itself, as `Clip.pictureTime` says. Placing
        // the picture a little later in its file was tried and dropped: the
        // lead's own rounding could disagree with `pictureTime`, no lead fits
        // every frame of a 29.97 fps file in a 30 fps project, files without
        // a frame table escaped it, and decoding the leftover frames directly
        // opened a reader per layer per frame. A real fix needs every path to
        // work out a scaled frame's file time the same exact way: Tandem
        // mapping each output frame to its file frame itself (one edit per
        // frame stalls AVFoundation, #132 and #133), or AVFoundation fixing
        // the reader. Seldom seen: it takes a frame landing exactly on a file
        // frame's start, and the frame it shows instead is the one before.
        1: "at 1.5x, the export and the check's readers show the file's frame 2 at 0.0667 s (0.1 s into the file, frame 3's start), the stills and the player frame 3",
        // Found by a 60-seed run after the speed lead was dropped, though
        // nothing here plays at another speed: it fails about one run in
        // three, so it's the playing player's timing, not the timeline. A
        // 24 fps clip from 0.3333 s (with a hold over its first 0.108 s), at
        // 24 fps, under a fade from black and a picture in picture. At
        // 0.5833 s the clip is 0.9167 s into its file, exactly frame 22's
        // start, and the player, playing, sometimes still shows frame 21.
        20: "now and then, the player playing shows the main clip's file frame 21 at 0.5833 s (0.9167 s into a 24 fps file, frame 22's start), where the export and stills show 22"
    ]

    func testEveryPathDrawsRandomTimelinesAlike() async throws {
        let env = ProcessInfo.processInfo.environment
        let deep = env["TANDEM_PLAYBACK_SEEDS"] != nil
        // From 13, past the first runs' failures (above). Fewer on CI: a seed takes
        // 5 to 40 s on a Mac and a few times that on a shared runner.
        let seeds = playbackSeeds(base: 13, count: env["CI"] == "true" ? 2 : 6)
        let media = try TestMedia()
        let library = try await PlaybackLibrary.make(media)
        let started = Date()
        var failures = 0
        var reported = Set<String>()
        for seed in seeds {
            if let why = Self.knownFailures[seed], env["TANDEM_PLAYBACK_SEED"] == nil {
                print("Playback check: seed \(seed) skipped, a known failure: \(why)")
                continue
            }
            var random = PlaybackRandom(seed: seed)
            let rates = [FrameRate.fps30, FrameRate(30000, 1001), .fps60, .fps25, FrameRate(24)]
            let setup = PlaybackSetup(frameRate: rates[random.int(0...(rates.count - 1))])
            let steps = (0..<random.int(2...8)).map { _ in PlaybackStep.draw(&random) }
            let began = Date()
            let outcome = await run(library, setup, steps, in: media.folder)
            let timeline = PlaybackTimeline.build(library, setup, steps)
            print(String(format: "Playback check: seed %llu (%@, %d clips, %.2f s) %@ in %.1f s", seed, setup.description, timeline.main.count + timeline.overlays.count,
                         timeline.project.duration.seconds, outcome.failure == nil ? "passed" : "FAILED", Date().timeIntervalSince(began)))
            guard let failure = outcome.failure else { continue }
            failures += 1
            // A deep run shrinks one seed of each kind of failure, as
            // `StatefulProperty.check` does, and lists the rest.
            if reported.contains(failure.group) {
                print("Playback check: seed \(seed) fails as an earlier seed did: \(failure.description.prefix(200))")
                continue
            }
            reported.insert(failure.group)
            let budget = env["TANDEM_PLAYBACK_SHRINK"].flatMap(Int.init) ?? 40
            let (shrunk, last) = await minimise(library, setup, steps, failure, budget: budget, in: media.folder)
            let small = PlaybackTimeline.build(library, setup, shrunk)
            XCTFail("""
            Playback check: seed \(seed) (\(setup)) failed with \(steps.count) steps, shrunk to \(shrunk.count):
            \(last)
            Steps: \(shrunk.map(\.description).joined(separator: ", "))
            Timeline:
            \(small.summary)
            As first drawn:
            \(timeline.summary)
            Replay with TANDEM_PLAYBACK_SEED=\(seed).
            """)
            // A deep run reports every failing seed; an ordinary one stops at
            // the first, as each shrink takes a while.
            if !deep { break }
        }
        print(String(format: "Playback check: %d seeds, %d failed, %.0f s", seeds.count, failures, Date().timeIntervalSince(started)))
    }

    /// Cuts the steps down while the run still fails the same way, as
    /// `StatefulProperty.minimise` in TandemCoreTests does, with a run per
    /// candidate: drop chunks of steps (halves down to single ones), then
    /// simplify each step's numbers.
    func minimise(_ library: PlaybackLibrary, _ setup: PlaybackSetup, _ steps: [PlaybackStep], _ failure: PlaybackFailure, budget: Int, in folder: URL) async -> ([PlaybackStep], PlaybackFailure) {
        var best = steps
        var bestFailure = failure
        var runs = 0
        func attempt(_ candidate: [PlaybackStep]) async -> Bool {
            guard runs < budget, !candidate.isEmpty else { return false }
            runs += 1
            guard let found = await run(library, setup, candidate, in: folder).failure, found.group == bestFailure.group else { return false }
            best = candidate
            bestFailure = found
            return true
        }
        var improved = true
        while improved && runs < budget {
            improved = false
            var chunk = max(1, best.count / 2)
            while chunk >= 1 {
                var at = 0
                while at < best.count {
                    var candidate = best
                    candidate.removeSubrange(at..<min(at + chunk, best.count))
                    if await attempt(candidate) { improved = true } else { at += chunk }
                }
                if chunk == 1 { break }
                chunk /= 2
            }
            var index = 0
            while index < best.count {
                for simpler in PlaybackStep.shrink(best[index]) {
                    var candidate = best
                    candidate[index] = simpler
                    if await attempt(candidate) { improved = true; break }
                }
                index += 1
            }
        }
        return (best, bestFailure)
    }

    struct Outcome {
        var failure: PlaybackFailure?
    }

    /// Builds the timeline and draws it every way, returning the first
    /// disagreement.
    func run(_ library: PlaybackLibrary, _ setup: PlaybackSetup, _ steps: [PlaybackStep], in folder: URL) async -> Outcome {
        let timeline = PlaybackTimeline.build(library, setup, steps)
        guard !timeline.main.isEmpty || !timeline.overlays.isEmpty else { return Outcome() }
        let scratch = folder.appendingPathComponent("run-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        do {
            try await check(timeline, scratch: scratch)
            return Outcome()
        } catch let failure as PlaybackFailure {
            return Outcome(failure: failure)
        } catch {
            return Outcome(failure: PlaybackFailure(kind: "error", message: "\(error)"))
        }
    }

    func check(_ timeline: PlaybackTimeline, scratch: URL) async throws {
        let project = timeline.project
        let rate = timeline.rate
        let context = RenderContext(project: project, folder: ProjectFolder(root: scratch))
        let built = try await guarded("building the composition", 30) { try await CompositionBuilder.build(context) }
        if let problem = built.warnings.first(where: { $0.contains("can't play") }) {
            throw PlaybackFailure(kind: "player", message: problem)
        }
        // Every frame an export writes, the last one part way through a
        // frame when the timeline ends there.
        let end = built.duration
        let count = Int(FrameRenderer.lastFrameStart(before: end, rate: rate).frameIndex(at: rate)) + 1
        func index(_ time: Time) -> Int { Int((time.seconds * rate.framesPerSecond).rounded()) }
        func clock(_ frame: Int) -> String { String(format: "frame %d (%.4f s)", frame, Time.frames(Int64(frame), at: rate).seconds) }
        // Where a frame starts, as Mike steps to it paused and an export
        // renders it. Not part way in: in a clip at 1.5x a quarter frame on
        // is another frame of its file. Exact at NTSC rates too, as a flick
        // divides their frames.
        func inside(_ frame: Int) -> Time { Time.frames(Int64(frame), at: rate) }

        // The frames looked at closely: the ends, each clip's first, middle
        // and last, and inside every freeze and picture in picture.
        var picked = Set([0, count - 1, max(0, count - 2)])
        for clip in timeline.main + timeline.overlays {
            let first = Int(clip.start.frameIndex(at: rate)), last = Int((clip.end - Time(flicks: 1)).frameIndex(at: rate))
            picked.formUnion([first, (first + last) / 2, last])
        }
        var frames = picked.filter { $0 >= 0 && $0 < count }.sorted()
        if frames.count > 16 { frames = (0..<16).map { frames[$0 * frames.count / 16] } + [count - 1] }
        frames = Array(Set(frames)).sorted()

        let times = frames.map(inside)

        // Paused stills (the viewer paused, `tandem frame`).
        let renderer = FrameRenderer(context: context)
        let stills = try await guarded("stills", 60) { try await renderer.images(at: times).map { PlaybackLook.of($0.image) } }
        guard stills.count == frames.count else { throw PlaybackFailure(kind: "still", message: "\(stills.count) stills for \(frames.count) frames") }
        let still = Dictionary(uniqueKeysWithValues: zip(frames, stills))

        // The viewer's player, paused at each frame.
        let player = try await guarded("the player, paused", 90) { try await Self.playerLooks(built, at: times) }

        // Export, read back from the file.
        let exported = scratch.appendingPathComponent("export.mp4")
        let preset = ExportPreset(name: "Check", codec: .h264, videoBitrate: 8_000_000, audioBitrate: 128_000, loudnessTarget: nil, truePeakCeiling: nil)
        try await guarded("export", 120) { _ = try await Exporter(context: context, preset: preset, output: exported).run() }
        let export = try await guarded("reading the export back", 60) { try await Self.fileLooks(exported) }
        try? FileManager.default.removeItem(at: exported)
        var exportByFrame: [Int: PlaybackLook] = [:]
        for (time, look) in export { exportByFrame[index(time)] = look }

        // `tandem check`'s reader, every frame.
        let scan = try await guarded("the check's scan", 120) {
            try await FrameScanner.scan(context, ranges: [TimeRange(start: .zero, end: end)], width: Int(PlaybackLibrary.size.width))
        }
        var scanByFrame: [Int: PlaybackLook] = [:]
        for stats in scan { scanByFrame[index(stats.time)] = PlaybackLook(scan: stats) }

        // The privacy check's reader, every frame, as `tandem check --privacy`.
        let privacy = try await guarded("the privacy check", 180) { try await Self.privacyFrames(project, context: context) }

        // The player playing, from a frame drawn from the timeline: a moment
        // of what it shows.
        // A second or more from the end where there's room: a busy Mac can
        // start playing so late that a shorter stretch is over before a
        // frame is looked at. One more go before calling it nothing.
        let from = min(frames[frames.count / 2], max(0, count - Int(rate.framesPerSecond.rounded())))
        let fromTime = inside(from)
        var playing = try await guarded("the player, playing", 30) { try await Self.playingLooks(built, from: fromTime) }
        if playing.isEmpty { playing = try await guarded("the player, playing", 30) { try await Self.playingLooks(built, from: fromTime) } }

        // Every frame there, in each path that reads them all.
        let counts = [("export", exportByFrame.count), ("check scan", scanByFrame.count), ("privacy reader", Set(privacy.frames.map { index($0.time) }).count)]
        let short = counts.filter { $0.1 != count }
        if !short.isEmpty {
            throw PlaybackFailure(kind: short.map(\.0).joined(separator: ", "), message: String(format: "frames don't add up: the timeline ends at %.4f s, %d frames; ", end.seconds, count)
                                  + counts.map { "the \($0.0) has \($0.1)" }.joined(separator: ", "))
        }

        // The files showing at a frame, and where each is drawn: the main
        // track's over the whole canvas, each picture in picture's in its box.
        func subjects(_ frame: Int) -> [(name: String, rect: CGRect)] {
            let time = Time.frames(Int64(frame), at: rate)
            var out = [(name: "main", rect: CGRect(origin: .zero, size: PlaybackLibrary.size))]
            for clip in timeline.overlays where clip.range.contains(time) {
                let place = clip.video?.transform ?? Transform()
                let size = CGSize(width: PlaybackLibrary.size.width * place.scale, height: PlaybackLibrary.size.height * place.scale)
                out.append((clip.id, CGRect(x: place.position.x * PlaybackLibrary.size.width - size.width / 2,
                                            y: place.position.y * PlaybackLibrary.size.height - size.height / 2, width: size.width, height: size.height)))
            }
            return out
        }
        // Each path's colours and the frame of each file it shows, so a
        // failure says which path is the odd one out.
        func table(_ frame: Int, _ seen: [(String, PlaybackLook?)]) -> String {
            seen.map { name, look in
                guard let look else { return "  \(name): nothing" }
                let frames = subjects(frame).map { "\($0.name) \(look.index(in: $0.rect).map(String.init) ?? "-")" }.joined(separator: ", ")
                return "  \(name): \(look.colour); file frames \(frames)"
            }.joined(separator: "\n")
        }
        // The first of `seen` is the reference the others are held to.
        func judge(_ frame: Int, _ seen: [(String, PlaybackLook?)]) throws {
            guard let head = seen.first, let reference = head.1 else { return }
            let referenceName = head.0
            for (name, look) in seen.dropFirst() {
                func fail(_ what: String) -> PlaybackFailure {
                    Self.dump(frame, seen)
                    return PlaybackFailure(kind: name, message: "the \(name) \(what) at \(clock(frame)):\n\(table(frame, seen))")
                }
                guard let look else { throw fail("has no frame") }
                if reference.pictureLuma > 40, look.pictureLuma < 15 { throw fail("is black where the \(referenceName) has a picture") }
                for subject in subjects(frame) {
                    if let a = look.index(in: subject.rect), let b = reference.index(in: subject.rect), a != b {
                        throw fail("shows another frame of \(subject.name == "main" ? "the main track's file" : "a picture in picture's file") than the \(referenceName)")
                    }
                }
                let off = look.difference(reference)
                if off.mean > Self.meanTolerance || off.worst > Self.cellTolerance {
                    throw fail(String(format: "is %.1f levels off the %@ (worst cell %.0f)", off.mean, referenceName, off.worst))
                }
            }
        }
        // Agreeing isn't enough: #138 turned SDR footage pink in every path
        // at once, once an HLG clip was anywhere in the project. So where
        // an SDR file fills the frame on its own (no transition, and away
        // from any picture in picture), the still has to show the colours
        // the file was drawn with, as its own decode does (`MixedHDRColourTests`).
        // The main track's clip at a frame as the plan draws it, not by the
        // clips' own times: at a cut under a millisecond past a frame, the
        // next clip has that frame (`RenderPlanner.onFrames`).
        let plan = RenderPlanner.plan(project, format: nil, assets: nil)
        func mainClip(at time: Time) -> Clip? {
            guard let instruction = plan.instructions.first(where: { $0.range.contains(time) }) else { return nil }
            for case .layer(let ref) in instruction.stack where ref.trackIndex == 0 {
                return timeline.main.first { $0.id == ref.clipID }
            }
            return nil
        }
        for frame in frames {
            let time = Time.frames(Int64(frame), at: rate)
            guard let look = still[frame], let rgb = look.rgb,
                  let clip = mainClip(at: time),
                  let file = timeline.library.files.first(where: { $0.id == clip.mediaID }), !file.hlg,
                  !timeline.inTransition(time) else { continue }
            let covered = subjects(frame).dropFirst().map(\.rect)
            for (half, drawn) in [(0..<16, file.left), (16..<32, file.right)] {
                var sums = [0.0, 0.0, 0.0], n = 0.0
                for row in 0..<PlaybackLook.pictureRows {
                    for column in half {
                        let cell = CGRect(x: CGFloat(column) * 10, y: CGFloat(row) * 10, width: 10, height: 10).insetBy(dx: -2, dy: -2)
                        guard !covered.contains(where: { $0.intersects(cell) }) else { continue }
                        for c in 0..<3 { sums[c] += rgb[(row * PlaybackLook.columns + column) * 3 + c] }
                        n += 1
                    }
                }
                guard n > 0 else { continue }
                let shown = sums.map { $0 / n }, expected = drawn.map { Double($0) * 255 }
                let off = zip(shown, expected).map { abs($0 - $1) }.max()!
                if off > Self.sourceTolerance {
                    throw PlaybackFailure(kind: "still", message: String(format: "the still shows %@ as %.0f/%.0f/%.0f at %@ where the file has %.0f/%.0f/%.0f",
                                                                          file.url.lastPathComponent, shown[0], shown[1], shown[2], clock(frame), expected[0], expected[1], expected[2]))
                }
            }
        }
        for frame in frames {
            try judge(frame, [("still", still[frame]), ("player", player[frame]), ("export", exportByFrame[frame]), ("check scan", scanByFrame[frame])])
        }
        for frame in 0..<count {
            try judge(frame, [("export", exportByFrame[frame]), ("check scan", scanByFrame[frame])])
        }
        if playing.isEmpty {
            throw PlaybackFailure(kind: "player playing", message: "the player played nothing from \(clock(from))")
        }
        for (time, look) in playing {
            try judge(index(time), [("export", exportByFrame[index(time)]), ("player playing", look)])
        }
        // Last, as the pictures say more: the privacy reader's own account
        // of which inputs reached the compositor. A clip it says sent no
        // frame is one whose picture the check can't vouch for.
        if let missing = privacy.frames.first(where: { !$0.unavailableClipIDs.isEmpty }) {
            throw PlaybackFailure(kind: "privacy reader", message: "the privacy reader got no picture from \(missing.unavailableClipIDs.sorted()) at \(clock(index(missing.time)))")
        }
    }

    /// With `TANDEM_PLAYBACK_DUMP=<folder>`, each path's picture of a frame
    /// that failed, as PNGs, to look at.
    static func dump(_ frame: Int, _ seen: [(String, PlaybackLook?)]) {
        guard let folder = ProcessInfo.processInfo.environment["TANDEM_PLAYBACK_DUMP"] else { return }
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        for (name, look) in seen {
            guard let fine = look?.fine else { continue }
            let bytes = fine.rgb.map { UInt8(max(0, min(255, $0.rounded()))) }
            guard let provider = CGDataProvider(data: Data(bytes) as CFData),
                  let image = CGImage(width: fine.width, height: fine.height, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: fine.width * 3,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { continue }
            let url = URL(fileURLWithPath: folder).appendingPathComponent("frame\(frame)-\(name.replacingOccurrences(of: " ", with: "-")).png")
            guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(destination, image, nil)
            CGImageDestinationFinalize(destination)
        }
    }

    /// `body`, or a failure naming `what` if it throws or takes longer than
    /// `seconds` (a stalled reader never returns).
    func guarded<T: Sendable>(_ what: String, _ seconds: Double, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
        do {
            return try await withDeadline(seconds: seconds, what, body)
        } catch let failure as PlaybackFailure {
            throw failure
        } catch let error as DeadlineError {
            throw PlaybackFailure(kind: what, message: "\(what) stalled: \(error)")
        } catch {
            throw PlaybackFailure(kind: what, message: "\(what) failed: \(error)")
        }
    }

    /// The frames an AVPlayer shows paused at `times`, as the viewer's
    /// layer gets them, by frame index.
    static func playerLooks(_ built: BuiltComposition, at times: [Time]) async throws -> [Int: PlaybackLook] {
        let rate = 1 / built.videoComposition.frameDuration.seconds
        var looks: [Int: PlaybackLook] = [:]
        // A player per frame: a seek to a frame showing the same picture as
        // the last one may hand over no new buffer.
        for time in times {
            let item = built.makePlayerItem()
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
            item.add(output)
            let player = AVPlayer(playerItem: item)
            player.isMuted = true
            defer { player.replaceCurrentItem(with: nil) }
            await player.seek(to: time.cmTime, toleranceBefore: .zero, toleranceAfter: .zero)
            let deadline = Date().addingTimeInterval(10)
            var shown: CVPixelBuffer?
            while shown == nil, Date() < deadline {
                if item.status == .failed { throw PlaybackFailure(kind: "player", message: "the player failed: \(item.error.map { "\($0)" } ?? "no error")") }
                if output.hasNewPixelBuffer(forItemTime: time.cmTime) { shown = output.copyPixelBuffer(forItemTime: time.cmTime, itemTimeForDisplay: nil) }
                if shown == nil { try await Task.sleep(nanoseconds: 5_000_000) }
            }
            guard let shown else { throw PlaybackFailure(kind: "player", message: String(format: "the player showed nothing paused at %.4f s", time.seconds)) }
            looks[Int((time.seconds * rate).rounded())] = .of(shown)
        }
        return looks
    }

    /// What the player shows playing from `time` for about a second, by the
    /// time each frame is for.
    static func playingLooks(_ built: BuiltComposition, from time: Time) async throws -> [(Time, PlaybackLook)] {
        let item = built.makePlayerItem()
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        item.add(output)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.automaticallyWaitsToMinimizeStalling = false
        defer { player.replaceCurrentItem(with: nil) }
        await player.seek(to: time.cmTime, toleranceBefore: .zero, toleranceAfter: .zero)
        player.play()
        var looks: [(Time, PlaybackLook)] = []
        let started = Date()
        let end = min(built.duration.seconds, time.seconds + 1)
        // Up to 4 s of wall time: a busy machine starts playing late.
        while Date().timeIntervalSince(started) < 4 {
            let now = output.itemTime(forHostTime: CACurrentMediaTime())
            var display = CMTime.invalid
            if output.hasNewPixelBuffer(forItemTime: now), let pixels = output.copyPixelBuffer(forItemTime: now, itemTimeForDisplay: &display), display.isValid {
                looks.append((Time(cmTime: display), .of(pixels)))
            }
            if player.currentTime().seconds >= end - 0.01, !looks.isEmpty { break }
            if item.status == .failed { throw PlaybackFailure(kind: "playing", message: "the player failed: \(item.error.map { "\($0)" } ?? "no error")") }
            try await Task.sleep(nanoseconds: 4_000_000)
        }
        player.pause()
        return looks
    }

    /// Every frame of a file, decoded, by presentation time.
    static func fileLooks(_ url: URL) async throws -> [(Time, PlaybackLook)] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw PlaybackFailure(kind: "export", message: "the export has no video") }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? PlaybackFailure(kind: "export", message: "couldn't read the export") }
        var looks: [(Time, PlaybackLook)] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
            looks.append((Time(cmTime: CMSampleBufferGetPresentationTimeStamp(sample)), .of(pixels)))
        }
        if reader.status == .failed { throw reader.error ?? PlaybackFailure(kind: "export", message: "reading the export failed") }
        return looks
    }

    /// The frames the privacy check reads over the whole timeline, called
    /// as `TandemService.privacyCheck` calls it.
    static func privacyFrames(_ project: Project, context: RenderContext) async throws -> PrivacyRead {
        let reader = FrameTextReader(context: context, width: Int(PlaybackLibrary.size.width))
        let read = PrivacyRead()
        _ = try await PrivacyCheck.run(project: project, ranges: [TimeRange(start: .zero, end: project.duration)], folder: context.folder,
                                       renderedEnd: try await reader.renderedEnd()) { wanted, sequential in
            let frames = try await reader.read(wanted, sequential: sequential)
            read.add(frames)
            return frames
        }
        return read
    }
}

final class PrivacyRead: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [ReadFrame] = []
    var frames: [ReadFrame] { lock.withLock { all } }
    func add(_ more: [ReadFrame]) { lock.withLock { all += more } }
}

/// Why a timeline failed: the path (`kind`) and what it showed.
struct PlaybackFailure: Error, CustomStringConvertible {
    var kind: String
    var message: String
    var description: String { "[\(kind)] \(message)" }

    /// Which failure this is, for keeping a shrink on the same bug: the
    /// path and the words of the message, numbers aside.
    var group: String {
        kind + ":" + message.split(whereSeparator: { $0 == " " || $0 == ":" })
            .map { $0.trimmingCharacters(in: .punctuationCharacters) }
            .filter { !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0 == "'" } }.joined(separator: " ")
    }
}

// A small copy of TandemCoreTests' PropertyTesting.swift (`PropertyRandom`,
// `Draws`, `shrinkDraws`, `propertySeeds`): test targets can't share a
// file, and this one's runs are async, so its shrinking loop (above) is
// its own too.

struct PlaybackRandom {
    private var generator: SplitMix64
    init(seed: UInt64) { generator = SplitMix64(seed: seed) }
    mutating func next() -> UInt64 { generator.next() }
    mutating func int(_ range: ClosedRange<Int>) -> Int { range.lowerBound + Int(next() % UInt64(range.upperBound - range.lowerBound + 1)) }
    mutating func draws(_ count: Int) -> [UInt32] { (0..<count).map { _ in UInt32(truncatingIfNeeded: next()) } }
}

/// A step's numbers, read one at a time; past the end they're 0, the
/// simplest choice.
struct PlaybackDraws {
    private let values: [UInt32]
    private var index = 0
    init(_ values: [UInt32]) { self.values = values }
    mutating func next() -> UInt32 {
        defer { index += 1 }
        return index < values.count ? values[index] : 0
    }
    mutating func below(_ n: Int) -> Int { n <= 0 ? 0 : Int(next() % UInt32(n)) }
    mutating func pick<T>(_ items: [T]) -> T? { items.isEmpty ? nil : items[below(items.count)] }
    mutating func chance(_ percent: UInt32) -> Bool { next() % 100 < percent }
    mutating func fraction() -> Double { Double(next() % 10_001) / 10_000 }
}

/// Simpler versions of a step's numbers: all 0, then each one towards 0.
func shrinkPlaybackDraws(_ values: [UInt32]) -> [[UInt32]] {
    var out: [[UInt32]] = []
    if values.contains(where: { $0 != 0 }) { out.append(Array(repeating: 0, count: values.count)) }
    for (i, v) in values.enumerated() where v != 0 {
        for smaller in [0, v / 2, v - 1] where smaller < v {
            var copy = values
            copy[i] = smaller
            out.append(copy)
        }
    }
    return out
}

/// `count` seeds from `base`, or `TANDEM_PLAYBACK_SEEDS` of them for a deep
/// run (from `TANDEM_PLAYBACK_SEED_BASE` if set), or the one in
/// `TANDEM_PLAYBACK_SEED` to replay it.
func playbackSeeds(base: UInt64, count: Int) -> [UInt64] {
    let env = ProcessInfo.processInfo.environment
    if let one = env["TANDEM_PLAYBACK_SEED"].flatMap(UInt64.init) { return [one] }
    let total = max(0, env["TANDEM_PLAYBACK_SEEDS"].flatMap(Int.init) ?? count)
    let start = env["TANDEM_PLAYBACK_SEED_BASE"].flatMap(UInt64.init) ?? base
    return (0..<UInt64(total)).map { start &+ $0 }
}
