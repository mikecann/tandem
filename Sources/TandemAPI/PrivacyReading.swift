import Foundation
import TandemCore
import TandemRender

/// What a privacy check read: by default every half second, the first
/// frame of each change in what's on screen and every frame of a
/// transition, skipping what shows only the camera (`PrivacyCheck.Reading`).
/// The result says so, so nobody takes a sampled read for every frame.
public struct PrivacyCoverage: Codable, Equatable, Sendable {
    /// Every output frame (`--every-frame`), not a sample.
    public var everyFrame: Bool
    /// Stretches showing only the camera were read too (`--all`).
    public var all: Bool
    /// Seconds of video read, and skipped as showing only the camera.
    public var readSeconds: Double
    public var cameraOnlySeconds: Double
    /// The stretches skipped as showing only the camera.
    public var cameraOnly: [TimeRange]
    /// Frames read round what it found, to find its edges to the frame.
    public var edgeFrames: Int

    public init(plan: PrivacyCheck.ReadPlan, reading: PrivacyCheck.Reading, edgeFrames: Int) {
        everyFrame = reading.everyFrame
        all = reading.all
        readSeconds = plan.readDuration.seconds
        cameraOnlySeconds = plan.cameraOnlyDuration.seconds
        cameraOnly = plan.cameraOnly
        self.edgeFrames = edgeFrames
    }

    /// "Read every half second, ..." and what it skipped, for the result.
    var lines: [String] {
        var lines: [String] = []
        if everyFrame {
            lines.append("Read every frame\(all ? " of the video" : " of what it read").")
        } else {
            lines.append("Read every half second, the first frame of each change on screen and every frame of each transition\(edgeFrames > 0 ? ", and every frame round what it found" : ""): --every-frame reads every frame, for text shown for under half a second.")
        }
        if !cameraOnly.isEmpty {
            lines.append("Skipped \(PrivacyEstimate.clock(cameraOnlySeconds)) that shows only the camera (\(Self.list(cameraOnly))): --all reads it too.")
        }
        return lines
    }

    /// "0:00-0:45, 3:10-5:00 and 12 more".
    static func list(_ ranges: [TimeRange]) -> String {
        let shown = ranges.prefix(3).map { "\(PrivacyEstimate.clock($0.start.seconds))-\(PrivacyEstimate.clock($0.end.seconds))" }
        let more = ranges.count > shown.count ? " and \(ranges.count - shown.count) more" : ""
        return shown.joined(separator: ", ") + more
    }
}

/// `tandem check --privacy --estimate`: what a privacy check would read and
/// about how long it would take on this Mac, from timing a few seconds of
/// that read just now. Nothing is checked.
public struct PrivacyEstimate: Codable, Equatable, Sendable {
    /// What it timed (`TandemService.timePrivacyRead`).
    public struct Sample: Codable, Equatable, Sendable {
        /// Seconds of video it went through, and frames it read in them.
        public var seconds: Double
        public var frames: Int
        /// How long that took, and waking Vision before it, which the
        /// check does too (half a minute the first time after an install).
        public var took: Double
        public var warmup: Double = 0
    }

    public var everyFrame: Bool
    public var all: Bool
    /// The alternate format it would read, if not the main layout.
    public var format: String?
    /// Seconds of video it would read, and skip as showing only the camera.
    public var readSeconds: Double
    public var cameraOnlySeconds: Double
    public var cameraOnly: [TimeRange]
    /// Frames it would read with Vision, not counting the few round
    /// anything it finds.
    public var frames: Int
    public var sample: Sample
    /// Getting the video ready to read, which the check does too.
    public var setupSeconds: Double
    /// About how long the check would take.
    public var estimatedSeconds: Double

    public init(plan: PrivacyCheck.ReadPlan, reading: PrivacyCheck.Reading, format: String?, sample: Sample, setup: Double) {
        everyFrame = reading.everyFrame
        all = reading.all
        self.format = format
        readSeconds = plan.readDuration.seconds
        cameraOnlySeconds = plan.cameraOnlyDuration.seconds
        cameraOnly = plan.cameraOnly
        frames = plan.times.count
        self.sample = sample
        setupSeconds = setup
        estimatedSeconds = Self.estimate(readSeconds: readSeconds, frames: frames, sample: sample, setup: setup)
    }

    /// The sample's time scaled up to the whole read, by whichever is
    /// further off: the video it goes through (every frame is decoded) or
    /// the frames it reads with Vision. A sample with a transition in it
    /// reads more frames a second than the whole does, and one without
    /// fewer, so taking the larger errs long.
    static func estimate(readSeconds: Double, frames: Int, sample: Sample, setup: Double) -> Double {
        guard sample.seconds > 0, sample.frames > 0 else { return setup + sample.warmup }
        let scale = max(readSeconds / sample.seconds, Double(frames) / Double(sample.frames))
        return setup + sample.warmup + sample.took * max(1, scale)
    }

    func readableText(ranges: [TimeRange], warnings: [String]) -> String {
        let stretches = ranges.map { "\($0.start)-\($0.end)" }.joined(separator: ", ")
        let how = everyFrame ? "every frame" : "every half second, the first frame of each change on screen and every frame of each transition"
        var lines = ["Privacy check estimate for \(stretches)\(format.map { " (format \($0))" } ?? ""): nothing was checked."]
        if frames == 0 {
            lines.append("  Nothing to read\(cameraOnly.isEmpty ? "" : ": it all shows only the camera (--all reads it)").")
        } else {
            lines.append("  Would read \(Self.clock(readSeconds)) of video: \(frames) frames, \(how).")
        }
        if !cameraOnly.isEmpty, frames > 0 {
            lines.append("  Would skip \(Self.clock(cameraOnlySeconds)) that shows only the camera (\(PrivacyCoverage.list(cameraOnly))): --all reads it too.")
        }
        if frames > 0 {
            lines.append("  About \(Self.duration(estimatedSeconds)) on this Mac: it read \(String(format: "%.1f", sample.seconds)) s of it (\(sample.frames) frames) in \(String(format: "%.1f", sample.took)) s just now.")
            lines.append("This is an estimate: text-heavy stretches read slower than the rest, and it reads a few more frames round anything it finds.")
        }
        lines += warnings.map { "Warning: \($0)" }
        return lines.joined(separator: "\n")
    }

    /// "4:05", or "1:02:10" for an hour or more.
    static func clock(_ seconds: Double) -> String {
        let whole = Int(seconds.rounded())
        return whole >= 3600
            ? String(format: "%d:%02d:%02d", whole / 3600, whole / 60 % 60, whole % 60)
            : String(format: "%d:%02d", whole / 60, whole % 60)
    }

    /// "40 s", "6 min", "1 h 20 min".
    static func duration(_ seconds: Double) -> String {
        if seconds < 90 { return "\(max(1, Int(seconds.rounded()))) s" }
        let minutes = Int((seconds / 60).rounded())
        if minutes < 60 { return "\(minutes) min" }
        return "\(minutes / 60) h \(minutes % 60) min"
    }
}

/// Counts the reads a check makes, from any thread.
final class PassCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    /// How many came before this one.
    func next() -> Int {
        lock.withLock {
            defer { count += 1 }
            return count
        }
    }
}
