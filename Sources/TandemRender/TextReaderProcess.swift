import CoreGraphics
import Foundation
import TandemCore

/// Reads frames' text in a process of its own: this build's `tandem`
/// command, started for one privacy check and ended with it.
///
/// Vision's text model runs on the Neural Engine, and a process that has
/// run it for hours can lose it for good. Tandem's app, open since 08:29 on
/// 17 Dec 2026, read about 30,000 frames by 09:38, then failed every frame
/// from 10:50 with E5RT "create_precompiled_compute_operation ... (Code:
/// 13)". Every `check --privacy` on a project open in it failed, while
/// `tandem` on its own, a fresh process, read the same frames. Asking
/// Vision for the CPU doesn't get round it: its text recognition loads
/// Neural Engine programs either way. A fresh process for every check does,
/// so the app's own state never matters.
///
/// Frames go down the helper's stdin as BGRA pixels, each with a little
/// header, and what it read comes back on its stdout as a line of JSON.
/// Up to `concurrency` frames are read at once, as `FrameTextReader` reads
/// four stretches at a time.
public final class TextReaderProcess: @unchecked Sendable {
    /// The `tandem` argument that makes it a text reader rather than the CLI.
    public static let command = "_read-text"
    /// Bumped when the frames or replies change shape. An app left running
    /// while a newer build is installed starts the new `tandem`; if they
    /// don't agree, the app reads the frames itself.
    static let protocolVersion = 1
    static let concurrency = 4
    /// Bigger than any frame a privacy check renders: 3840 wide, and a tall
    /// layout's height to match (1080x2400 at 3840 wide is 8533 tall), up
    /// to a 1:3 layout at full width, about 170 MB a frame.
    static let maxSide = 16384
    static let maxPixels = 3840 * 11520

    /// The `tandem` beside this process's executable: in Tandem.app the CLI
    /// sits next to tandem-app, and the CLI is its own. Nil in a test
    /// runner, which reads frames in process.
    static var installed: URL? {
        guard let own = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
        let tandem = own.deletingLastPathComponent().appendingPathComponent("tandem")
        return FileManager.default.isExecutableFile(atPath: tandem.path) ? tandem : nil
    }

    let process: Process
    private let frameTimeout: TimeInterval
    private let input: Stdin
    private let output: FileHandle
    /// Frames are sent one after another here, so a helper that has stopped
    /// reading holds up this queue rather than a caller, who can give up on
    /// it (`frameTimeout`).
    private let sending = DispatchQueue(label: "TextReaderProcess.sending", qos: .utility)
    private let lock = NSLock()
    private var nextID: UInt32 = 0
    private var waiting: [UInt32: Pending] = [:]
    private var gone: String?
    private let hello = DispatchSemaphore(value: 0)
    private var greeted = false
    private var retired = false
    private var ended = false
    private var stuck = false

    private final class Pending: @unchecked Sendable {
        let done = DispatchSemaphore(value: 0)
        var reply: Reply?
    }

    /// The helper's stdin, used only on `sending`.
    private final class Stdin: @unchecked Sendable {
        let handle: FileHandle
        var closed = false
        init(_ handle: FileHandle) { self.handle = handle }

        func send(_ parts: [Data]) -> Bool {
            guard !closed else { return false }
            do {
                for part in parts { try handle.write(contentsOf: part) }
                return true
            } catch {
                // Part of a frame may have gone, so nothing after it could
                // be read in step: send no more.
                close()
                return false
            }
        }

        func close() {
            guard !closed else { return }
            closed = true
            try? handle.close()
        }
    }

    /// Starts `executable` (the installed `tandem` by default) and waits for
    /// it to say it's ready. Nil when there's nothing to start or it isn't
    /// a text reader this build can talk to: the caller reads in process.
    ///
    /// `frameTimeout` is how long a frame can take before the helper is
    /// taken to be stuck and ended: a fresh install's first frame compiles
    /// Vision's model for this Mac, which took 30 to 40 s here.
    static func start(
        executable: URL? = installed, arguments: [String] = [command], ready timeout: TimeInterval = 20, frameTimeout: TimeInterval = 300
    ) -> TextReaderProcess? {
        guard let executable else { return nil }
        let reader = TextReaderProcess(executable: executable, arguments: arguments, frameTimeout: frameTimeout)
        do { try reader.process.run() } catch { return nil }
        reader.listen()
        guard reader.hello.wait(timeout: .now() + timeout) == .success, reader.lock.withLock({ reader.greeted }) else {
            reader.stop(because: "it didn't say it was ready")
            return nil
        }
        return reader
    }

    private init(executable: URL, arguments: [String], frameTimeout: TimeInterval) {
        self.frameTimeout = frameTimeout
        process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.qualityOfService = .utility
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.standardError
        input = Stdin(stdin.fileHandleForWriting)
        output = stdout.fileHandleForReading
        // A helper that died turns a write into an error rather than a
        // SIGPIPE that would end the app.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    }

    deinit { finish() }

    /// Lets the helper go: it reads no more frames and exits.
    private func finish() {
        sending.async { [input] in input.close() }
    }

    /// True once it has crashed, been ended, stopped making sense or been
    /// retired: start another.
    var isGone: Bool { lock.withLock { gone != nil || retired } }

    /// Takes no more frames, as Vision failed in it; those in it still
    /// come back.
    func retire() { lock.withLock { retired = true } }

    /// True once a frame took it over `frameTimeout`: a frame that hangs
    /// Vision may hang it anywhere, so it isn't worth another helper's.
    var timedOut: Bool { lock.withLock { stuck } }

    /// Ends a helper that has gone wrong: SIGTERM, then SIGKILL if that
    /// didn't do it. Its death also fails a frame stuck going to it, which
    /// frees `sending` to close its stdin. Once only.
    private func end() {
        let first: Bool = lock.withLock {
            defer { ended = true }
            return !ended
        }
        guard first, process.isRunning else { return }
        process.terminate()
        let pid = process.processIdentifier
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { [process] in
            // Still this process's child: once reaped, its pid could be
            // another's.
            if process.isRunning, Self.parent(of: pid) == getpid() { kill(pid, SIGKILL) }
        }
    }

    /// What the helper read on `image`, or nil when it has gone (it
    /// crashed, was killed or got stuck), for the caller to read the frame
    /// itself.
    func read(_ image: CGImage, at time: Time) -> ReadFrame? {
        guard let pixels = Self.pixels(image) else { return nil }
        let pending = Pending()
        let id: UInt32? = lock.withLock {
            // Retired since the caller got it: the frame goes to a fresh one.
            guard gone == nil, !retired else { return nil }
            nextID &+= 1
            waiting[nextID] = pending
            return nextID
        }
        guard let id else { return nil }
        var header = Data()
        for value in [id, UInt32(image.width), UInt32(image.height)] {
            withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) }
        }
        sending.async { [input, weak self] in
            if !input.send([header, pixels]) { self?.stop(because: "couldn't send it a frame") }
        }
        if pending.done.wait(timeout: .now() + frameTimeout) == .timedOut {
            lock.withLock { stuck = true }
            stop(because: "it took over \(Int(frameTimeout)) s on a frame")
        }
        guard let reply = lock.withLock({ pending.reply }) else { return nil }
        return ReadFrame(
            time: time,
            lines: reply.lines.map { ReadLine(text: $0.text, box: $0.box.rect, confidence: $0.confidence) },
            codes: reply.codes.map(\.rect),
            recognitionError: reply.error
        )
    }

    /// Reads the helper's replies until it closes its stdout.
    private func listen() {
        let thread = Thread { [weak self, output] in
            var buffer = Data()
            while true {
                // read(2) returns what's there; FileHandle's availableData
                // raises an Objective-C exception on an error, which would
                // end the app, and read(upToCount:) waits for the whole count.
                guard let chunk = Self.readSome(output.fileDescriptor) else { break }
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                    let line = buffer[buffer.startIndex..<newline]
                    buffer = Data(buffer[buffer.index(after: newline)...])
                    guard let self else { return }
                    // Nothing after a line that ended it is worth reading.
                    guard autoreleasepool(invoking: { self.received(Data(line)) }) else { return }
                }
            }
            self?.stop(because: "it exited")
        }
        thread.name = "TextReaderProcess"
        thread.qualityOfService = .utility
        thread.start()
    }

    /// Whatever's waiting on `descriptor`, up to 64 KB, or nil at its end.
    private static func readSome(_ descriptor: Int32) -> Data? {
        var bytes = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let count = Darwin.read(descriptor, &bytes, bytes.count)
            if count > 0 { return Data(bytes[0..<count]) }
            if count < 0, errno == EINTR { continue }
            return nil
        }
    }

    /// Handles a line from the helper; false once it has been ended.
    private func received(_ line: Data) -> Bool {
        let decoder = JSONDecoder()
        if let hello = try? decoder.decode(Hello.self, from: line) {
            let agrees = hello.protocolVersion == Self.protocolVersion
            lock.withLock { greeted = agrees }
            self.hello.signal()
            if !agrees { stop(because: "it speaks protocol \(hello.protocolVersion), not \(Self.protocolVersion)") }
            return agrees
        }
        guard let reply = try? decoder.decode(Reply.self, from: line) else {
            // Something else wrote to its stdout (a library, with fd 1 not
            // moved aside), so what comes next can't be trusted. Its frames
            // go to another helper rather than waiting out frameTimeout.
            stop(because: "it wrote something that isn't a reply")
            return false
        }
        let pending: Pending? = lock.withLock {
            let pending = waiting.removeValue(forKey: reply.id)
            pending?.reply = reply
            return pending
        }
        guard let pending else {
            // A frame it wasn't sent: it's out of step with what was.
            stop(because: "it answered frame \(reply.id), which it wasn't sent")
            return false
        }
        pending.done.signal()
        return true
    }

    /// Fails every frame still waiting, and any sent after, and ends the
    /// helper if it's still running.
    private func stop(because reason: String) {
        let (first, left): (Bool, [Pending]) = lock.withLock {
            let first = gone == nil
            if first { gone = reason }
            defer { waiting.removeAll() }
            return (first, Array(waiting.values))
        }
        // In the app's log, where this bug was found.
        if first { NSLog("TandemRender: the privacy check's text reader stopped, as %@", reason) }
        for pending in left { pending.done.signal() }
        hello.signal()
        end()
    }

    private static func parent(of pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return pid_t(info.pbi_ppid)
    }

    /// The frame as BGRA in sRGB, which the helper rebuilds as it was.
    static func pixels(_ image: CGImage) -> Data? {
        let width = image.width, height = image.height
        guard fits(width, height), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var data = Data(count: width * height * 4)
        let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: space, bitmapInfo: bitmapInfo
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? data : nil
    }

    static let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    static func fits(_ width: Int, _ height: Int) -> Bool {
        width > 0 && height > 0 && width <= maxSide && height <= maxSide && width * height <= maxPixels
    }

    static func image(_ pixels: Data, width: Int, height: Int) -> CGImage? {
        guard pixels.count == width * height * 4, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }

    // MARK: - The helper's side

    /// Runs as the helper (`tandem _read-text`): reads frames from `input`
    /// until it closes and writes what Vision read on each to `output`.
    /// Returns the exit status.
    public static func serve(input: FileHandle, output: FileHandle) -> Int32 {
        serve(input: input, output: output) { FrameTextReader.recognise($0, at: .zero) }
    }

    static func serve(
        input: FileHandle, output: FileHandle, recognise: @escaping @Sendable (CGImage) -> ReadFrame
    ) -> Int32 {
        let encoder = JSONEncoder()
        let writing = NSLock()
        func send(_ data: Data) {
            writing.withLock { try? output.write(contentsOf: data + Data("\n".utf8)) }
        }
        send((try? encoder.encode(Hello(protocolVersion: protocolVersion))) ?? Data())
        let slots = DispatchSemaphore(value: concurrency)
        let reading = DispatchGroup()
        defer { reading.wait() }
        while true {
            guard let header = autoreleasepool(invoking: { readExactly(12, from: input) }) else { return 0 }
            let values = (0..<3).map { index in
                header.subdata(in: index * 4..<index * 4 + 4).withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
            }
            let (id, width, height) = (values[0], Int(values[1]), Int(values[2]))
            guard fits(width, height) else {
                try? FileHandle.standardError.write(contentsOf: Data("tandem \(command): a \(width)x\(height) frame isn't one I read.\n".utf8))
                return 1
            }
            guard let pixels = autoreleasepool(invoking: { readExactly(width * height * 4, from: input) }) else { return 0 }
            slots.wait()
            reading.enter()
            DispatchQueue.global(qos: .utility).async {
                defer {
                    slots.signal()
                    reading.leave()
                }
                let reply: Reply
                if let image = image(pixels, width: width, height: height) {
                    reply = autoreleasepool { Reply(id: id, frame: recognise(image)) }
                } else {
                    reply = Reply(id: id, lines: [], codes: [], error: "The text reader couldn't rebuild a \(width)x\(height) frame.")
                }
                // What can't be written (a NaN box) fails the frame rather
                // than leaving it unanswered.
                let failed = Reply(id: id, lines: [], codes: [], error: "The text reader couldn't send back what it read.")
                send((try? JSONEncoder().encode(reply)) ?? (try? JSONEncoder().encode(failed)) ?? Data())
            }
        }
    }

    /// Exactly `count` bytes, or nil at the end of the input.
    private static func readExactly(_ count: Int, from handle: FileHandle) -> Data? {
        var data = Data(capacity: count)
        while data.count < count {
            guard let chunk = try? handle.read(upToCount: count - data.count), !chunk.isEmpty else { return nil }
            data.append(chunk)
        }
        return data
    }

    // MARK: - What goes back

    struct Hello: Codable {
        var protocolVersion: Int
    }

    struct Reply: Codable {
        struct Box: Codable {
            var x, y, width, height: Double
            init(_ rect: CGRect) {
                (x, y, width, height) = (rect.minX, rect.minY, rect.width, rect.height)
            }
            var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
        }

        struct Line: Codable {
            var text: String
            var box: Box
            var confidence: Double
        }

        var id: UInt32
        var lines: [Line]
        var codes: [Box]
        var error: String?

        init(id: UInt32, lines: [Line], codes: [Box], error: String?) {
            (self.id, self.lines, self.codes, self.error) = (id, lines, codes, error)
        }

        init(id: UInt32, frame: ReadFrame) {
            self.init(
                id: id, lines: frame.lines.map { Line(text: $0.text, box: Box($0.box), confidence: $0.confidence) },
                codes: frame.codes.map(Box.init), error: frame.recognitionError
            )
        }
    }
}
