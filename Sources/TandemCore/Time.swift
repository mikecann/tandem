import Foundation

/// A point in time or a duration, stored as an integer number of flicks.
///
/// A flick is 1/705,600,000 of a second. That divides evenly into every
/// common frame rate (24, 25, 30, 48, 50, 60) and every common audio sample
/// rate (44.1 kHz, 48 kHz, 96 kHz), so frame and sample boundaries are exact
/// integers and edits never accumulate floating point drift.
///
/// In JSON a `Time` is written as seconds (a number rounded to 6 decimals) so
/// people and agents can read it. Decoding snaps back to the 48 kHz sample
/// grid, which makes the round trip exact for any sample-aligned value.
public struct Time: Hashable, Comparable, Sendable {
    public static let flicksPerSecond: Int64 = 705_600_000
    /// Flicks per sample at the project audio rate (48 kHz).
    public static let flicksPerSample48k: Int64 = 14_700

    public var flicks: Int64

    public init(flicks: Int64) {
        self.flicks = flicks
    }

    public init(seconds: Double) {
        self.flicks = Time.snapToSampleGrid(seconds: seconds)
    }

    public static let zero = Time(flicks: 0)

    /// Clips that overlap by less than this count as touching. Agents'
    /// rounding leaves overlaps of a few microseconds, and nobody can see
    /// or hear a millisecond.
    public static let overlapTolerance = Time(flicks: flicksPerSecond / 1000)

    public var seconds: Double {
        Double(flicks) / Double(Time.flicksPerSecond)
    }

    /// The whole frame index this time falls in (floor), at `rate`.
    public func frameIndex(at rate: FrameRate) -> Int64 {
        let perFrame = rate.flicksPerFrame
        return flicks >= 0 ? flicks / perFrame : -((-flicks + perFrame - 1) / perFrame)
    }

    /// This time moved to the nearest frame boundary at `rate`.
    public func roundedToFrame(_ rate: FrameRate) -> Time {
        let perFrame = rate.flicksPerFrame
        let half = perFrame / 2
        let adjusted = flicks >= 0 ? (flicks + half) / perFrame : -((-flicks + half) / perFrame)
        return Time(flicks: adjusted * perFrame)
    }

    public static func frames(_ count: Int64, at rate: FrameRate) -> Time {
        Time(flicks: count * rate.flicksPerFrame)
    }

    // Saturating rather than trapping: an agent's batch of huge moves
    // overflowing here would crash the app applying it.
    public static func + (lhs: Time, rhs: Time) -> Time { saturated(lhs.flicks.addingReportingOverflow(rhs.flicks), towards: rhs.flicks) }
    public static func - (lhs: Time, rhs: Time) -> Time { saturated(lhs.flicks.subtractingReportingOverflow(rhs.flicks), towards: rhs.flicks == .min ? 1 : -rhs.flicks) }
    public static prefix func - (value: Time) -> Time { value.flicks == .min ? largest : Time(flicks: min(max(-value.flicks, -largest.flicks), largest.flicks)) }
    public static func += (lhs: inout Time, rhs: Time) { lhs = lhs + rhs }
    public static func -= (lhs: inout Time, rhs: Time) { lhs = lhs - rhs }

    /// Within ±`largest`, which leaves frame maths (rounding, ceilings) room
    /// to work without overflowing.
    private static func saturated(_ result: (partialValue: Int64, overflow: Bool), towards direction: Int64) -> Time {
        if result.overflow { return direction > 0 ? largest : -largest }
        return Time(flicks: min(max(result.partialValue, -largest.flicks), largest.flicks))
    }
    public static func < (lhs: Time, rhs: Time) -> Bool { lhs.flicks < rhs.flicks }

    /// Scales a duration, for example by a clip speed. Rounds to the sample grid.
    public func scaled(by factor: Double) -> Time {
        Time(seconds: seconds * factor)
    }

    /// The most samples a time can be from zero: 1e10 seconds' worth.
    static let largestSamples: Int64 = 480_000_000_000_000

    /// The furthest from zero a time can be, about 317 years. Times further
    /// out saturate here rather than trap. It's three quarters of what fits
    /// in flicks, leaving room for frame maths on top, and on the sample
    /// grid, so it reads back the same.
    public static let largest = Time(flicks: largestSamples * flicksPerSample48k)
    public static var largestSeconds: Double { largest.seconds }

    /// How far into the timeline anything can be: about 115 days. Edits that
    /// would put a clip past it (an agent's time in milliseconds, 1e300)
    /// are refused (`ProjectValidator`).
    public static let longestTimeline = Time(seconds: largestRequestedSeconds)

    /// Set to true in a decoder's `userInfo` for an agent's request, whose
    /// times are refused past `largestRequestedSeconds`.
    public static let requestKey = CodingUserInfoKey(rawValue: "tandem.request")!

    /// The longest time an agent can type or send in a request: about 115
    /// days, far past any video. Beyond it is a mistake (a date in
    /// milliseconds, 1e300), better refused than quietly saturated.
    public static let largestRequestedSeconds = 1e7

    /// A time from seconds an agent typed or sent, or nil when it isn't one:
    /// not a number, or beyond `largestRequestedSeconds`.
    public init?(checkedSeconds seconds: Double) {
        guard seconds.isFinite, abs(seconds) <= Time.largestRequestedSeconds else { return nil }
        // Read the way a saved time is, so a time copied from a project
        // (a 29.97 fps cut, to ten decimals) lands where it was.
        self.init(flicks: Time.readFlicks(seconds: seconds))
    }

    static func snapToSampleGrid(seconds: Double) -> Int64 {
        // Saturates rather than traps: an agent's 1e300 or "inf" reaching
        // here would otherwise crash the app serving it. Not a number is 0.
        guard !seconds.isNaN else { return 0 }
        let limit = Double(largestSamples)
        let samples = min(max((seconds * 48_000).rounded(), -limit), limit)
        return Int64(samples) * flicksPerSample48k
    }
}

extension Time: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let seconds = try container.decode(Double.self)
        // Not a number is refused. In an agent's request (`requestKey`), so
        // is anything past `largestRequestedSeconds`: a time in milliseconds
        // or 1e300 is a mistake. A project file reads anything finite,
        // saturating at `largest`, so whatever an edit saved opens again.
        let request = decoder.userInfo[Time.requestKey] as? Bool == true
        guard seconds.isFinite, !request || abs(seconds) <= Time.largestRequestedSeconds else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "\(seconds) isn't a time Tandem can use. Give seconds, like 83.5.")
        }
        self.init(flicks: Time.readFlicks(seconds: seconds))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(writtenSeconds)
    }

    /// The seconds a time is saved as. A time on the 48 kHz sample grid is
    /// written to six decimals (1 µs, well inside half a sample), as it
    /// always has been, so whole-rate projects' files read the same. Any
    /// other time, such as a 29.97 or 59.94 fps frame, which falls between
    /// samples, is written to ten decimals, enough to read back its exact
    /// flick: rounding both to samples left clips cut on those frames a
    /// sample apart after reopening, and under a transition that refused
    /// every edit ("joins clips that don't meet").
    var writtenSeconds: Double {
        // Past about ten days a Double can't hold ten decimals; nothing
        // real is that long, and it's written as it always was.
        let exact = flicks % Time.flicksPerSample48k != 0 && abs(seconds) < 900_000
        let places: Double = exact ? 10_000_000_000 : 1_000_000
        return (seconds * places).rounded() / places
    }

    /// Reads saved seconds back.
    /// - Within half a microsecond of a sample, it's that sample: what six
    ///   decimals wrote for a time on the grid, and what an agent types (83.5).
    /// - Written to more than six decimals, it's its own flick: an off-grid
    ///   time `writtenSeconds` saved exactly, or one an agent copied from it.
    /// - Six decimals within half a microsecond of a 59.94 fps frame (which
    ///   takes in every 29.97 one) is that frame: how files and journals
    ///   from before exact times hold NTSC cuts, so they open with their
    ///   clips meeting again.
    /// - Anything else is the nearest sample, as it always was.
    /// NTSC frames are never that close to a sample they aren't on: they
    /// fall a multiple of a fifth of a sample (4.2 µs) from the grid.
    /// Older Tandem builds read every time on the nearest sample.
    static func readFlicks(seconds: Double) -> Int64 {
        let sample = snapToSampleGrid(seconds: seconds)
        let limit = Double(largest.flicks)
        let exact = min(max((seconds * Double(flicksPerSecond)).rounded(), -limit), limit)
        // Half a microsecond is 352.8 flicks.
        let halfMicrosecond = 353.0
        guard abs(exact - Double(sample)) > halfMicrosecond else { return sample }
        let micros = seconds * 1_000_000
        guard abs(micros - micros.rounded()) < 0.001 else { return Int64(exact) }
        let perFrame = Double(FrameRate(60000, 1001).flicksPerFrame)
        let frame = (exact / perFrame).rounded() * perFrame
        return abs(exact - frame) <= halfMicrosecond ? Int64(frame) : sample
    }
}

extension Time: CustomStringConvertible {
    /// `mm:ss.mmm`, or `h:mm:ss.mmm` past an hour. Used in logs and the CLI.
    public var description: String {
        let totalMillis = Int64((seconds * 1000).rounded())
        let sign = totalMillis < 0 ? "-" : ""
        let millis = abs(totalMillis)
        let hours = millis / 3_600_000
        let minutes = (millis / 60_000) % 60
        let secs = (millis / 1000) % 60
        let ms = millis % 1000
        if hours > 0 {
            return String(format: "%@%lld:%02lld:%02lld.%03lld", sign, hours, minutes, secs, ms)
        }
        return String(format: "%@%02lld:%02lld.%03lld", sign, minutes, secs, ms)
    }
}

/// A frame rate as an exact fraction, for example 30/1 or 30000/1001.
public struct FrameRate: Codable, Hashable, Sendable {
    public var numerator: Int64
    public var denominator: Int64

    public init(_ numerator: Int64, _ denominator: Int64 = 1) {
        self.numerator = numerator
        self.denominator = denominator
    }

    public static let fps30 = FrameRate(30)
    public static let fps25 = FrameRate(25)
    public static let fps60 = FrameRate(60)

    public var framesPerSecond: Double { Double(numerator) / Double(denominator) }

    /// Flicks per frame. Exact for integer rates. NTSC rates (1001
    /// denominators) round to the nearest flick, which is fine for display
    /// but the project should use an integer rate.
    ///
    /// Never traps: a non-positive rate reads as one frame a second, and a
    /// frame is at most an hour long, so a bad `updateSettings` or
    /// `updateMedia` patch reaches validation (which refuses anything
    /// outside `usableRange`) rather than overflowing time maths and
    /// crashing the editor.
    public var flicksPerFrame: Int64 {
        guard numerator > 0, denominator > 0 else { return Time.flicksPerSecond }
        let longest = Time.flicksPerSecond * 3600
        let (scaled, overflow) = Time.flicksPerSecond.multipliedReportingOverflow(by: denominator)
        let (rounded, carry) = scaled.addingReportingOverflow(numerator / 2)
        guard !overflow, !carry else {
            let exact = (Double(Time.flicksPerSecond) * Double(denominator) / Double(numerator)).rounded()
            return exact >= Double(longest) ? longest : max(1, Int64(exact))
        }
        return min(longest, max(1, rounded / numerator))
    }

    /// Rates a project or file may have: a frame every 100 s up to 10,000 fps.
    public static let usableRange: ClosedRange<Double> = 0.01...10_000

    public var isUsable: Bool {
        // AVFoundation keeps rates as 32-bit timescales, so an unreduced
        // fraction like 3000000000/100000000 is refused even though it's 30.
        numerator > 0 && denominator > 0 && numerator <= Int64(Int32.max) && denominator <= Int64(Int32.max)
            && FrameRate.usableRange.contains(framesPerSecond)
    }

    public var frameDuration: Time { Time(flicks: flicksPerFrame) }
}

/// A half-open range `[start, start + duration)`.
public struct TimeRange: Codable, Hashable, Sendable {
    public var start: Time
    public var duration: Time

    public init(start: Time, duration: Time) {
        self.start = start
        self.duration = duration
    }

    public init(start: Time, end: Time) {
        self.start = start
        self.duration = end - start
    }

    public var end: Time { start + duration }
    public var isEmpty: Bool { duration.flicks <= 0 }

    public func contains(_ time: Time) -> Bool {
        time >= start && time < end
    }

    public func overlaps(_ other: TimeRange) -> Bool {
        start < other.end && other.start < end
    }

    /// Overlaps by `Time.overlapTolerance` or more. Ranges that only stagger
    /// by less than that are touching. One range inside another, or two
    /// sharing an edge, always clash however short they are.
    public func clashes(with other: TimeRange) -> Bool {
        guard overlaps(other) else { return false }
        let staggered = (start < other.start && end < other.end) || (other.start < start && other.end < end)
        guard staggered else { return true }
        return min(end, other.end) - max(start, other.start) >= Time.overlapTolerance
    }

    public func intersection(_ other: TimeRange) -> TimeRange? {
        let s = max(start, other.start)
        let e = min(end, other.end)
        return s < e ? TimeRange(start: s, end: e) : nil
    }
}
