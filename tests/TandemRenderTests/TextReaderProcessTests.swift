import AppKit
import XCTest
@testable import TandemCore
@testable import TandemRender

/// `check --privacy` reads its frames' text in a `tandem` of its own
/// (`TextReaderProcess`). Tandem's app, up since the morning of 17 Dec
/// 2026, lost Vision's text model (E5RT "Code: 13" on every frame), so
/// every privacy check on a project open in it failed, while a fresh
/// `tandem` read the same frames.
final class TextReaderProcessTests: XCTestCase {
    /// The `tandem` this test run built, beside the test bundle.
    var tandem: URL {
        Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("tandem")
    }

    func testAFreshTandemReadsTheFrame() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: tandem.path), "no tandem built beside the tests")
        let reader = try XCTUnwrap(TextReaderProcess.start(executable: tandem))
        let image = try Self.emailAndQRCode()
        let frame = try XCTUnwrap(reader.read(image, at: t(3)))
        XCTAssertNil(frame.recognitionError)
        XCTAssertEqual(frame.time, t(3))
        let line = try XCTUnwrap(frame.lines.first { $0.text.contains("jane@example.com") }, "\(frame.lines.map(\.text))")
        XCTAssertEqual(line.box.midY, 115.0 / 720, accuracy: 0.03, "from the top, as read in process")
        XCTAssertEqual(frame.codes.count, 1)
        // The same as this process reads, box for box.
        let here = FrameTextReader.recognise(image, at: t(3))
        XCTAssertEqual(frame.lines.map(\.text), here.lines.map(\.text))
        for (a, b) in zip(frame.lines, here.lines) {
            XCTAssertEqual(a.box.minX, b.box.minX, accuracy: 0.002)
            XCTAssertEqual(a.box.minY, b.box.minY, accuracy: 0.002)
        }
    }

    /// FrameTextReader reads four stretches at once, so four frames can be
    /// in the helper together; each comes back to the one that sent it.
    func testFramesReadAtOnceComeBackToTheirOwnCaller() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: tandem.path), "no tandem built beside the tests")
        let reader = try XCTUnwrap(TextReaderProcess.start(executable: tandem))
        let words = ["alpha@example.com", "bravo@example.com", "charlie@example.com", "delta@example.com", "echo@example.com", "foxtrot@example.com"]
        let images = try words.map { try Self.picture(of: $0) }
        var read = [String?](repeating: nil, count: words.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: words.count) { index in
            let frame = reader.read(images[index], at: t(Double(index)))
            lock.withLock { read[index] = frame?.lines.map(\.text).joined(separator: " ") }
        }
        for (index, word) in words.enumerated() {
            XCTAssertTrue(read[index]?.contains(word) == true, "frame \(index): \(read[index] ?? "nothing")")
        }
    }

    /// Without a helper that answers, the frames are read in this process:
    /// nothing to start, one that exits, or one from a build that speaks
    /// another protocol (an app left running over a newer install).
    func testNoHelperLeavesTheFramesToThisProcess() throws {
        XCTAssertNil(TextReaderProcess.start(executable: nil))
        let other = #"printf '{"protocolVersion":99}\n'; sleep 5"#
        XCTAssertNil(TextReaderProcess.start(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", other], ready: 5))
        XCTAssertNil(TextReaderProcess.start(executable: URL(fileURLWithPath: "/usr/bin/false"), arguments: [], ready: 5))

        // One that greets and then dies: the frame comes back nil, for
        // FrameTextReader to read here, rather than hanging the check.
        let dies = #"printf '{"protocolVersion":1}\n'; exit 0"#
        let reader = try XCTUnwrap(TextReaderProcess.start(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", dies], ready: 5))
        XCTAssertNil(reader.read(try Self.emailAndQRCode(), at: .zero))
        XCTAssertNil(reader.read(try Self.emailAndQRCode(), at: .zero), "and every frame after")

        // One that greets and then never answers is ended, not waited on
        // for ever.
        let stuck = #"printf '{"protocolVersion":1}\n'; exec sleep 600"#
        let quiet = try XCTUnwrap(TextReaderProcess.start(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", stuck], ready: 5, frameTimeout: 1))
        let asked = Date()
        XCTAssertNil(quiet.read(try Self.picture(of: "jane@example.com"), at: .zero))
        XCTAssertLessThan(Date().timeIntervalSince(asked), 10)
        XCTAssertTrue(quiet.isGone, "for FrameTextReader to start another")
    }

    /// A stuck helper that ignores SIGTERM, with a frame stuck going to it
    /// (it never reads its stdin), is killed, which frees that frame.
    func testAStuckHelperThatIgnoresSIGTERMIsKilled() throws {
        let deaf = #"trap '' TERM; printf '{"protocolVersion":1}\n'; exec sleep 600"#
        let reader = try XCTUnwrap(TextReaderProcess.start(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", deaf], ready: 5, frameTimeout: 1))
        // Bigger than a pipe's buffer, so the write blocks.
        XCTAssertNil(reader.read(try Self.picture(of: "jane@example.com"), at: .zero))
        let killed = Date() + 15
        while reader.process.isRunning, Date() < killed { Thread.sleep(forTimeInterval: 0.2) }
        XCTAssertFalse(reader.process.isRunning, "SIGKILL after SIGTERM didn't do it")
    }

    /// A line that isn't a reply (a library writing to the helper's stdout)
    /// ends the helper at once rather than leaving frames to time out.
    func testAHelperThatWritesSomethingElseIsLeft() throws {
        let noisy = #"printf '{"protocolVersion":1}\nE5RT encountered an STL exception\n'; exec sleep 600"#
        let reader = try XCTUnwrap(TextReaderProcess.start(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", noisy], ready: 5))
        let asked = Date()
        XCTAssertNil(reader.read(try Self.picture(of: "jane@example.com"), at: .zero))
        XCTAssertLessThan(Date().timeIntervalSince(asked), 10, "not frameTimeout's 300 s")
        XCTAssertTrue(reader.isGone)
        let ended = Date() + 10
        while reader.process.isRunning, Date() < ended { Thread.sleep(forTimeInterval: 0.2) }
        XCTAssertFalse(reader.process.isRunning, "and ended, not just left")

        // So is one answering a frame it wasn't sent: it's out of step.
        let lost = #"printf '{"protocolVersion":1}\n{"id":999,"lines":[],"codes":[]}\n'; exec sleep 600"#
        let confused = try XCTUnwrap(TextReaderProcess.start(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", lost], ready: 5))
        let sent = Date()
        XCTAssertNil(confused.read(try Self.picture(of: "jane@example.com"), at: .zero))
        XCTAssertLessThan(Date().timeIntervalSince(sent), 10)
        XCTAssertTrue(confused.isGone)
    }

    /// One Vision failed in takes no more frames (FrameTextReader starts
    /// another), but it isn't ended under the frames still in it.
    func testARetiredHelperTakesNoMoreFramesButFinishesItsOwn() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: tandem.path), "no tandem built beside the tests")
        let reader = try XCTUnwrap(TextReaderProcess.start(executable: tandem))
        XCTAssertFalse(reader.isGone)
        reader.retire()
        XCTAssertTrue(reader.isGone)
        XCTAssertTrue(reader.process.isRunning, "not ended under frames still in it")
        XCTAssertNil(reader.read(try Self.picture(of: "jane@example.com"), at: .zero), "it refuses a new frame, for FrameTextReader to send it to a fresh one")
    }

    /// A helper that a frame stalls is marked, so FrameTextReader doesn't
    /// try that frame again in another helper only to stall it too.
    func testAStalledFrameMarksItsHelper() throws {
        let stuck = #"printf '{"protocolVersion":1}\n'; exec sleep 600"#
        let reader = try XCTUnwrap(TextReaderProcess.start(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", stuck], ready: 5, frameTimeout: 1))
        XCTAssertNil(reader.read(try Self.picture(of: "jane@example.com"), at: .zero))
        XCTAssertTrue(reader.timedOut)
    }

    /// A tall layout's height read 3840 wide (1080x2400 is 8533 tall) still
    /// goes to the helper; one past the pixel cap doesn't.
    func testATallFrameGoesAcross() throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 16, height: 8533, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let tall = try XCTUnwrap(context.makeImage())
        XCTAssertNotNil(TextReaderProcess.pixels(tall))
        XCTAssertTrue(TextReaderProcess.fits(3840, 8533))
        XCTAssertFalse(TextReaderProcess.fits(16384, 16384), "a GB a frame")
    }

    /// The helper's side, in this process: frames in, what was read on
    /// each out, then it ends when its input does.
    func testServeAnswersEachFrameByItsID() throws {
        let frames = Pipe(), replies = Pipe()
        let finished = expectation(description: "serve returns at the end of its input")
        let status = LockedBox<Int32?>(nil)
        Thread {
            status.value = TextReaderProcess.serve(input: frames.fileHandleForReading, output: replies.fileHandleForWriting) { image in
                ReadFrame(time: .zero, lines: [ReadLine(text: "\(image.width)x\(image.height)", box: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4), confidence: 0.9)])
            }
            try? replies.fileHandleForWriting.close()
            finished.fulfill()
        }.start()
        for (id, width, height) in [(UInt32(7), 64, 36), (UInt32(9), 32, 18)] {
            var header = Data()
            for value in [id, UInt32(width), UInt32(height)] {
                withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) }
            }
            frames.fileHandleForWriting.write(header + Data(count: width * height * 4))
        }
        try frames.fileHandleForWriting.close()
        wait(for: [finished], timeout: 10)
        XCTAssertEqual(status.value, 0)
        let lines = String(decoding: replies.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n")
        XCTAssertEqual(lines.count, 3, "a hello, then a reply to each frame")
        let hello = try JSONDecoder().decode(TextReaderProcess.Hello.self, from: Data(lines[0].utf8))
        XCTAssertEqual(hello.protocolVersion, TextReaderProcess.protocolVersion)
        let answers = try lines.dropFirst().map { try JSONDecoder().decode(TextReaderProcess.Reply.self, from: Data($0.utf8)) }
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: answers.map { ($0.id, $0.lines.first?.text) }), [7: "64x36", 9: "32x18"])
        XCTAssertEqual(answers.first?.lines.first?.box.rect, CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4))
    }

    func testPixelsGoAcrossUnchanged() throws {
        let image = try Self.emailAndQRCode()
        let pixels = try XCTUnwrap(TextReaderProcess.pixels(image))
        let rebuilt = try XCTUnwrap(TextReaderProcess.image(pixels, width: image.width, height: image.height))
        XCTAssertEqual(TextReaderProcess.pixels(rebuilt), pixels)
        XCTAssertNil(TextReaderProcess.image(pixels.dropLast(4), width: image.width, height: image.height), "short of a frame")
    }

    // MARK: - Pictures

    static func emailAndQRCode() throws -> CGImage {
        let size = CGSize(width: 1280, height: 720)
        let image = NSImage(size: size, flipped: true) { _ in
            NSColor.white.setFill()
            NSRect(origin: .zero, size: size).fill()
            ("Owner  jane@example.com  Admin" as NSString).draw(at: CGPoint(x: 100, y: 100), withAttributes: [.font: NSFont.systemFont(ofSize: 28), .foregroundColor: NSColor.black])
            if let filter = CIFilter(name: "CIQRCodeGenerator", parameters: ["inputMessage": Data("https://example.com/pair".utf8)]),
               let qr = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) {
                let rep = NSCIImageRep(ciImage: qr)
                let picture = NSImage(size: rep.size)
                picture.addRepresentation(rep)
                picture.draw(in: NSRect(x: 900, y: 300, width: rep.size.width, height: rep.size.height))
            }
            return true
        }
        return try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
    }

    static func picture(of text: String) throws -> CGImage {
        let size = CGSize(width: 960, height: 540)
        let image = NSImage(size: size, flipped: true) { _ in
            NSColor.white.setFill()
            NSRect(origin: .zero, size: size).fill()
            (text as NSString).draw(at: CGPoint(x: 80, y: 200), withAttributes: [.font: NSFont.systemFont(ofSize: 32), .foregroundColor: NSColor.black])
            return true
        }
        return try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
