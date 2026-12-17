import Foundation
import TandemCore

/// Follows a privacy check's `check` events for the CLI that asked for it:
/// a line each time it has read another 10%, and how far it had got if the
/// request is cut off. A whole-film check is one request that can run for
/// over half an hour, so without these it looks hung.
public final class CheckFollower: @unchecked Sendable {
    /// The `progressID` to send with the check, which its events carry.
    public let id: String
    private let lock = NSLock()
    private var latest: CheckProgress?
    private var step = -1

    public init(id: String = "check_" + UUID().uuidString.prefix(8).lowercased()) {
        self.id = id
    }

    /// The lines to print for `event`: nothing but this check's progress.
    public func lines(for event: ServiceEvent) -> [String] {
        guard event.kind == .check, let progress = event.check, progress.id == id else { return [] }
        return lock.withLock {
            // Fewer frames read than before: the CLI sent it again (the
            // app went away and came back), so it's counting from the start.
            if let latest, progress.read < latest.read { step = -1 }
            latest = progress
            guard progress.state == .running else { return [] }
            let now = progress.percent / 10
            guard now > step, now < 10, progress.frames > 0 else { return [] }
            step = now
            return ["Privacy check: \(Self.reach(progress))."]
        }
    }

    /// `error`, saying how far the check had got, when the connection to
    /// the app dropped before it answered.
    public func explain(_ error: Error) -> Error {
        guard let error = error as? ServiceError, error.code == ServiceError.Code.interrupted.rawValue,
              let progress = lock.withLock({ latest }) else { return error }
        if progress.state == .done {
            return ServiceError(.interrupted, "The privacy check finished reading, but the Tandem API stopped answering before it sent what it found. Run it again to see the result.")
        }
        return ServiceError(.interrupted, "The Tandem API stopped answering before the privacy check finished: \(Self.reach(progress)). It only reports what it found at the end, so run it again, or in sections with --from and --to.")
    }

    /// `read 40% (12000 of 30000 frames), every frame to 6:40 of 16:40`,
    /// or `of 2:00-4:00` for a stretch.
    static func reach(_ progress: CheckProgress) -> String {
        guard progress.frames > 0 else { return "it hadn't started reading frames" }
        var text = "read \(progress.percent)% (\(progress.read) of \(progress.frames) frames)"
        if let readTo = progress.readTo {
            let span = progress.start > .zero ? "\(clock(progress.start))-\(clock(progress.end))" : clock(progress.end)
            text += ", every frame to \(clock(readTo)) of \(span)"
        }
        return text
    }

    static func clock(_ time: Time) -> String {
        let seconds = Int(time.seconds.rounded(.down))
        return seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}
