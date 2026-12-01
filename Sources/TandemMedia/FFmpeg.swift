import Foundation

/// The ffmpeg command line tool, for what AVFoundation can't read: WebM,
/// QuickTime Animation and PNG video (stock alpha stickers), Ogg audio.
/// Optional: without it those files can't be used, and Tandem says so.
public struct FFmpeg: Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    /// Finds ffmpeg: `TANDEM_FFMPEG`, then the PATH, then the usual install
    /// folders. Apps opened from the Finder get a minimal PATH, so the
    /// folders matter.
    public static func locate(environment: [String: String] = ProcessInfo.processInfo.environment) -> FFmpeg? {
        var candidates: [String] = []
        if let explicit = environment["TANDEM_FFMPEG"], !explicit.isEmpty { candidates.append(explicit) }
        for folder in (environment["PATH"] ?? "").split(separator: ":") {
            candidates.append("\(folder)/ffmpeg")
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        candidates += ["\(home)/.local/bin/ffmpeg", "/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return FFmpeg(url: URL(fileURLWithPath: path))
        }
        return nil
    }

    /// What to tell Mike when a file needs ffmpeg and it isn't there.
    public static let installHint = "install ffmpeg (brew install ffmpeg) or point TANDEM_FFMPEG at it"

    /// ffprobe from the same folder, if it's there.
    public var ffprobe: URL? {
        let url = self.url.deletingLastPathComponent().appendingPathComponent("ffprobe")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    /// Runs ffmpeg and waits. Throws with the end of its error output.
    public func run(_ arguments: [String]) throws {
        _ = try Self.execute(url, arguments)
    }

    /// Runs ffmpeg off the cooperative pool and terminates the subprocess if
    /// the current Task is cancelled.
    public func run(_ arguments: [String], qos: DispatchQoS.QoSClass, onLaunch: (@Sendable (pid_t) -> Void)? = nil) async throws {
        _ = try await Self.executeAsync(url, arguments, qos: qos, onLaunch: onLaunch)
    }

    /// Runs ffmpeg and returns what it wrote to standard output.
    public func output(_ arguments: [String]) throws -> Data {
        try Self.execute(url, arguments)
    }

    /// The streams of a file as ffprobe reports them; empty without ffprobe.
    public func probeStreams(_ file: URL) throws -> [[String: Any]] {
        try probeMedia(file).streams
    }

    /// The streams and container format ffprobe reports; empty without ffprobe.
    public func probeMedia(_ file: URL) throws -> (streams: [[String: Any]], format: [String: Any]) {
        guard let ffprobe else { return ([], [:]) }
        let output = try Self.execute(ffprobe, ["-v", "error", "-show_streams", "-show_format", "-of", "json", file.path])
        let json = try JSONSerialization.jsonObject(with: output) as? [String: Any]
        return (json?["streams"] as? [[String: Any]] ?? [], json?["format"] as? [String: Any] ?? [:])
    }

    /// Cancellation-aware async version of `probeMedia`: terminates ffprobe if
    /// the current Task is cancelled.
    public func probeMedia(_ file: URL, qos: DispatchQoS.QoSClass) async throws -> (streams: [[String: Any]], format: [String: Any]) {
        guard let ffprobe else { return ([], [:]) }
        let output = try await Self.executeAsync(ffprobe, ["-v", "error", "-show_streams", "-show_format", "-of", "json", file.path], qos: qos)
        let json = try JSONSerialization.jsonObject(with: output) as? [String: Any]
        return (json?["streams"] as? [[String: Any]] ?? [], json?["format"] as? [String: Any] ?? [:])
    }

    private final class RunningProcess: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var cancelled = false
        private var exited = false

        func attach(_ process: Process) -> Bool {
            lock.withLock {
                guard !cancelled else { return false }
                self.process = process
                return true
            }
        }

        func markExited() {
            lock.withLock {
                exited = true
                process = nil
            }
        }

        var isCancelled: Bool { lock.withLock { cancelled } }

        func cancel() {
            let running: Process? = lock.withLock {
                cancelled = true
                return exited ? nil : process
            }
            guard let running else { return }
            if running.isRunning { running.terminate() }
            // Fall back to SIGKILL if ffmpeg ignores SIGTERM so a cancelled
            // transcode stops writing to disk promptly.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self else { return }
                let pid: pid_t? = self.lock.withLock {
                    guard !self.exited, let active = self.process, active.isRunning else { return nil }
                    return active.processIdentifier
                }
                if let pid, pid > 0 { kill(pid, SIGKILL) }
            }
        }
    }

    private static func executeAsync(_ tool: URL, _ arguments: [String], qos: DispatchQoS.QoSClass,
                                     onLaunch: (@Sendable (pid_t) -> Void)? = nil) async throws -> Data {
        try Task.checkCancellation()
        let state = RunningProcess()
        return try await withTaskCancellationHandler {
            try await Blocking.run(qos: qos) {
                try Self.execute(tool, arguments, state: state, onLaunch: onLaunch)
            }
        } onCancel: {
            state.cancel()
        }
    }

    private static func execute(_ tool: URL, _ arguments: [String], state: RunningProcess? = nil,
                                onLaunch: (@Sendable (pid_t) -> Void)? = nil) throws -> Data {
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        if let state {
            guard state.attach(process) else { throw CancellationError() }
        }
        defer { state?.markExited() }
        try process.run()
        onLaunch?(process.processIdentifier)
        if state?.isCancelled == true { process.terminate() }
        // Drain both pipes before waiting so a chatty tool can't block on a
        // full pipe.
        var errorData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            errorData = errors.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        let outputData = output.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()
        if state?.isCancelled == true { throw CancellationError() }
        guard process.terminationStatus == 0 else {
            let message = String(data: errorData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw MediaError.failed("\(tool.lastPathComponent) failed (\(process.terminationStatus)): \(message.suffix(500))")
        }
        return outputData
    }
}
