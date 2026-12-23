import Accelerate
import AVFoundation
import CoreML
import CoreVideo
import CryptoKit
import Foundation
import VideoToolbox

/// Robust Video Matting as a matte method (`MatteModel.robustVideoMatting`).
///
/// RVM (Lin et al. 2021, https://github.com/PeterL1n/RobustVideoMatting) is
/// a video matting network with a recurrent state: each frame's matte is
/// made knowing the frames before it, so it holds still where Vision's
/// per-frame masks flicker, with no smoothing afterwards. Tandem uses the
/// project's own Core ML export of the MobileNetV3 model with 1280x720
/// input and the downsample ratio 0.375 built in: the network sees 480x270
/// and its refiner brings the matte back to 1280x720, scaled up to the
/// matte box. The 1920x1080 export scored the same on Mike's takes and
/// looked the same at 1:1, but ran at 22 to 30 fps against 35 to 37. On
/// his takes it keeps the handheld mic like version 2 does (docs/MEDIA.md
/// has the scores).
///
/// Licence: the RVM repository is GPL-3.0. The model file's own metadata
/// says Apache 2.0; Tandem goes by the repository. So the weights are never
/// committed or bundled: `RVMModelStore` downloads them from the official
/// v1.0.0 release on first use, into
/// ~/Library/Application Support/Tandem/Models/rvm/, and checks the SHA-256.
enum RVMMatte {
    /// Bump when RVM mattes change; it's in their cache key, apart from
    /// Vision's. 2: `cleanEdge`. 3: tightened against a `CleanPlate`.
    static let version = 3
    static let modelFile = "rvm_mobilenetv3_1280x720_s0.375_fp16.mlmodel"
    static let modelURL = URL(string: "https://github.com/PeterL1n/RobustVideoMatting/releases/download/v1.0.0/rvm_mobilenetv3_1280x720_s0.375_fp16.mlmodel")!
    static let modelSHA256 = "b1b60ff93d57ba4c3c0eeedd1d38590ccbd498144d4ddcdaf8624dbe69e901ad"
    static let inputWidth = 1280
    static let inputHeight = 720

    /// RVM's soft edge takes some of the wall with it: the source's own
    /// colours under a partial alpha, a light rim around the cap and
    /// shoulders that shows most over dark UI. `cleanEdge` pulls the edge in
    /// by this many pixels at 1080p (scaled with the matte), then clears
    /// alpha below `fringeFloor` and stretches the rest back to 0...1.
    ///
    /// Measured on the two test ranges (docs/MEDIA.md): the rim's light is
    /// cut to 30% while 98% of the alpha where hands move stays. Two pixels
    /// took it to 26% but shaved the ear; a higher floor starts on fine hair.
    static let chokeAt1080 = 1
    static let fringeFloor = 0.3
    static let fringeCurve: [UInt8] = (0..<256).map { value in
        let x = (Double(value) / 255 - fringeFloor) / (1 - fringeFloor)
        return UInt8((min(1, max(0, x)) * 255).rounded())
    }

    /// The edge fix, in place on a width x height alpha plane.
    static func cleanEdge(_ alpha: inout [UInt8], width: Int, height: Int) {
        let radius = max(1, Int((Double(chokeAt1080) * Double(height) / 1080).rounded()))
        alpha = MatteBlender.morphology(alpha, width, height, kernel: 2 * radius + 1, grow: false)
        fringeCurve.withUnsafeBufferPointer { table in
            _ = MatteBlender.withImage(&alpha, width, height) { image in
                vImageTableLookUp_Planar8(&image, &image, table.baseAddress!, vImage_Flags(kvImageNoFlags))
            }
        }
    }

    /// Where a width x height frame lands in the model's input when it's
    /// scaled to fit (letterboxed or pillarboxed, centred).
    static func contentRect(width: Int, height: Int, inputWidth: Int = inputWidth, inputHeight: Int = inputHeight) -> CGRect {
        guard width > 0, height > 0 else { return CGRect(x: 0, y: 0, width: inputWidth, height: inputHeight) }
        let scale = min(Double(inputWidth) / Double(width), Double(inputHeight) / Double(height))
        let fittedWidth = min(inputWidth, Int((Double(width) * scale).rounded()))
        let fittedHeight = min(inputHeight, Int((Double(height) * scale).rounded()))
        return CGRect(x: (inputWidth - fittedWidth) / 2, y: (inputHeight - fittedHeight) / 2, width: fittedWidth, height: fittedHeight)
    }

    /// CleanPlate fixes stock RVM's light-wall bulge around Mike's cap logo,
    /// at the cost of eating light skin against the wooden desk. A local
    /// fine-tuned model (`store.hasCustomModel`) has already learned the room
    /// and runs faster and cleaner without it.
    static func usesCleanPlate(settings: AnalysisSettings, store: RVMModelStore) -> Bool {
        settings.matteCleanPlate && !store.hasCustomModel
    }

    /// Validates that `model` matches the RVM Core ML contract Tandem expects:
    /// an image `src` input and an 8-bit greyscale `pha` image output of the
    /// exact same dimensions. Custom models that violate this are rejected
    /// before matting starts rather than writing zeros or reading past buffers.
    static func validateModel(_ model: MLModel) throws {
        try validateModelDescription(model.modelDescription)
    }

    static func validateModelDescription(_ description: MLModelDescription) throws {
        let src = description.inputDescriptionsByName["src"]?.imageConstraint
        let pha = description.outputDescriptionsByName["pha"]?.imageConstraint
        try validateModelContract(
            srcFormat: src?.pixelFormatType,
            srcSize: src.map { CGSize(width: $0.pixelsWide, height: $0.pixelsHigh) },
            phaFormat: pha?.pixelFormatType,
            phaSize: pha.map { CGSize(width: $0.pixelsWide, height: $0.pixelsHigh) }
        )
    }

    static func validateModelContract(srcFormat: OSType?, srcSize: CGSize?, phaFormat: OSType?, phaSize: CGSize?) throws {
        guard let srcFormat, let srcSize, srcSize.width > 0, srcSize.height > 0,
              srcFormat == kCVPixelFormatType_32BGRA || srcFormat == kCVPixelFormatType_32ARGB else {
            throw Unavailable(reason: "the RVM model is missing a valid 32-bit colour src image input")
        }
        guard let phaFormat, let phaSize,
              phaFormat == kCVPixelFormatType_OneComponent8,
              Int(phaSize.width) == Int(srcSize.width),
              Int(phaSize.height) == Int(srcSize.height) else {
            throw Unavailable(reason: "the RVM model's pha output must be an 8-bit greyscale image matching src (\(Int(srcSize.width))x\(Int(srcSize.height)))")
        }
    }

    /// Makes `matte.mov` like `MatteJob`, frame by frame in order (the
    /// recurrent state needs them in order, so there is one worker).
    static func run(source: URL, settings: AnalysisSettings, into folder: URL, context: JobContext, timeRange: CMTimeRange?, store: RVMModelStore) async throws {
        let expectsCustom = settings.rvmCustomModel != nil
        context.progress(0, message: (expectsCustom || store.hasCustomModel) ? "Loading custom RVM" : "Loading RVM")
        let loaded: (model: MLModel, compiled: URL, usedCustom: Bool)
        do {
            loaded = try await store.loadModel(expectedCustomModelID: settings.rvmCustomModel)
            try validateModel(loaded.model)
        } catch let error as CancellationError {
            throw error
        } catch let error as Unavailable {
            throw error
        } catch let error as MediaError {
            if case .fileChanged = error { throw error }
            throw Unavailable(reason: error.localizedDescription)
        } catch {
            throw Unavailable(reason: error.localizedDescription)
        }
        defer { try? FileManager.default.removeItem(at: loaded.compiled) }
        let usingCustom = loaded.usedCustom
        let reader = try await VideoFrameReader(url: source, timeRange: timeRange)
        let width = Int(reader.size.width), height = Int(reader.size.height)
        let size = fittedSize(width: width, height: height, maxWidth: settings.matteMaxWidth, maxHeight: settings.matteMaxHeight)
        let writer = try MatteJob.makeWriter(reader: reader, width: size.width, height: size.height, folder: folder)
        let runner = try RVMRunner(model: loaded.model, sourceWidth: width, sourceHeight: height, outputWidth: size.width, outputHeight: size.height)
        // The empty room first, from frames across the take; a take whose
        // camera moves gets none, and says so. Across the whole take even
        // for a matte of one stretch (`MatteSpans`): ten seconds of someone
        // sitting still never show the wall behind them, and the stretch
        // then cuts out the same as the whole file's matte will.
        if settings.matteCleanPlate && !usingCustom {
            switch try await runner.makePlate(source: source, timeRange: reader.trackRange, context: context) {
            case .success(let plate): runner.plate = plate
            case .failure(let refusal): context.note("No clean plate: \(refusal)")
            }
        }
        let frames = FramePrefetcher(reader: reader)
        frames.start(qos: context.qos)
        defer { frames.stop() }
        await context.acquireEncoder()
        do {
            while true {
                let more = try await Blocking.run(qos: context.qos) { try runner.step(frames: 15, from: frames, into: writer) }
                let label = usingCustom ? "custom RVM" : "RVM"
                var message = "Frame \(runner.done) of \(reader.frameCount) (\(label))"
                if runner.failures > 0 { message += ", \(runner.failures) held from the frame before" }
                context.progress(Double(runner.done) / Double(max(1, reader.frameCount)), message: message)
                if !more { break }
                try await context.checkpoint()
            }
            if runner.done > 0 && runner.failures == runner.done {
                throw Unavailable(reason: "RVM failed to matte every frame")
            }
            try await writer.finish(endTime: reader.endTime)
        } catch {
            reader.cancel()
            writer.cancel()
            throw error
        }
    }
}

extension RVMMatte {
    /// The model couldn't be downloaded or loaded; `MatteJob` falls back to
    /// Vision.
    struct Unavailable: Error, LocalizedError {
        var reason: String
        var errorDescription: String? { "The RVM model isn't available: \(reason)" }
    }
}

/// Written next to a matte Vision made because RVM's model wasn't there to
/// use, with the state the model file was in. Once that changes (the model
/// arrived, or was replaced), `MediaAnalysis` rebuilds the matte once.
struct MatteFallback: Codable, Equatable {
    static let file = "fallback.json"
    var reason: String
    /// `RVMModelStore.stamp()` when it fell back.
    var model: String

    static func read(from folder: URL) -> MatteFallback? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(file)) else { return nil }
        return try? JSONDecoder().decode(MatteFallback.self, from: data)
    }

    func write(to folder: URL) throws {
        try JSONEncoder().encode(self).write(to: folder.appendingPathComponent(Self.file))
    }
}

/// Where the RVM model lives and how it gets there: a local fine-tuned model
/// (`custom.mlpackage` or `custom.mlmodel`) in the same folder takes
/// precedence; otherwise the official release is downloaded on first use (or
/// when the file there doesn't match its checksum), checked, then compiled for
/// this Mac for each job.
struct RVMModelStore: Sendable {
    /// Local fine-tuned Core ML override names checked in order inside `folder`.
    static let customNames = ["custom.mlpackage", "custom.mlmodel"]

    var folder: URL
    var fileName: String
    var remote: URL
    var sha256: String
    /// Downloads `remote` to a temporary file the store may delete. Tests
    /// swap in a copy so they never touch the network.
    var fetch: @Sendable (URL) async throws -> URL
    /// Whether `custom.mlpackage` / `custom.mlmodel` in `folder` overrides the
    /// downloaded stock model. Off only in tests comparing stock RVM directly.
    var allowCustomModel: Bool = true
    /// Compiles a Core ML model URL. Tests swap this to exercise mid-compile
    /// swap/removal guards without needing a real `.mlmodel` fixture.
    var compile: @Sendable (URL) async throws -> URL = { try await MLModel.compileModel(at: $0) }

    static let standard = RVMModelStore(
        folder: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Tandem/Models/rvm", isDirectory: true),
        fileName: RVMMatte.modelFile,
        remote: RVMMatte.modelURL,
        sha256: RVMMatte.modelSHA256,
        fetch: { url in
            // Tests never download: without the model they get Vision.
            if NSClassFromString("XCTestCase") != nil { throw MediaError.failed("downloads are off while testing") }
            return try await download(url)
        }
    )

    /// The local custom RVM model package or file in `folder`, if present.
    func customModelURL() -> URL? {
        guard allowCustomModel else { return nil }
        for name in Self.customNames {
            let candidate = folder.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate.resolvingSymlinksInPath()
            }
        }
        return nil
    }

    var hasCustomModel: Bool { customModelURL() != nil }

    /// Short content hash (16 hex characters) of the active custom RVM model,
    /// or nil when using stock RVM. Always non-nil whenever `hasCustomModel`
    /// is true (falling back to the stat signature if a file is unreadable),
    /// and memoized by file inode, size and date so cache lookups stay fast.
    func customModelID() -> String? {
        guard let custom = customModelURL() else { return nil }
        let stamp = Self.entryStamp(of: custom) ?? "unreadable-\(custom.lastPathComponent)"
        return Self.customIDCache.id(for: custom, stamp: stamp)
    }

    /// The model file's size and date, or "absent": cheap enough to check on
    /// every lookup, unlike its checksum.
    func stamp() -> String {
        if let custom = customModelURL(), let stamp = Self.entryStamp(of: custom.resolvingSymlinksInPath()) {
            return "custom-\(stamp)"
        }
        let file = folder.appendingPathComponent(fileName)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              let size = attributes[.size] as? Int, let date = attributes[.modificationDate] as? Date else { return "absent" }
        return "\(size)-\(date.timeIntervalSince1970)"
    }

    static func download(_ url: URL) async throws -> URL {
        let (file, response) = try await URLSession.shared.download(from: url)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw MediaError.failed("Downloading \(url.lastPathComponent) failed (HTTP \(http.statusCode))")
        }
        // URLSession's file goes when this call returns.
        let kept = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-rvm-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: file, to: kept)
        return kept
    }

    static func checksum(of file: URL) throws -> String {
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The model file, preferring a local custom override or fetching the
    /// official release if it's missing or damaged.
    func modelFile() async throws -> URL {
        if let custom = customModelURL() { return custom }
        return try await stockModelFile()
    }

    private func stockModelFile() async throws -> URL {
        let target = folder.appendingPathComponent(fileName)
        if (try? Self.checksum(of: target)) == sha256 { return target }
        let downloaded = try await fetch(remote)
        defer { try? FileManager.default.removeItem(at: downloaded) }
        guard try Self.checksum(of: downloaded) == sha256 else {
            throw MediaError.failed("The RVM model download didn't match its checksum")
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Staged next to the target and swapped in, so a half-written model
        // is never where the next job looks.
        let staged = folder.appendingPathComponent(".\(fileName).\(UUID().uuidString)")
        try FileManager.default.copyItem(at: downloaded, to: staged)
        if FileManager.default.fileExists(atPath: target.path) {
            _ = try FileManager.default.replaceItemAt(target, withItemAt: staged)
        } else {
            try FileManager.default.moveItem(at: staged, to: target)
        }
        return target
    }

    /// Regular files (including symlinked files and files inside symlinked
    /// subdirectories) under `url`, or `url` itself when it's a file, sorted by
    /// relative path so `.mlpackage` directories hash and stamp reliably.
    private static func regularFiles(at url: URL) -> [(relative: String, url: URL)] {
        struct DirID: Hashable {
            var dev: dev_t
            var ino: ino_t
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return [] }
        if !isDirectory.boolValue { return [(url.lastPathComponent, url)] }
        var files: [(String, URL)] = []
        var visited = Set<DirID>()

        func walk(_ dir: URL, prefix: String) {
            var dirStat = stat()
            if stat(dir.path, &dirStat) == 0 {
                let id = DirID(dev: dirStat.st_dev, ino: dirStat.st_ino)
                guard visited.insert(id).inserted else { return }
            }
            guard let children = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ) else { return }
            for child in children {
                let name = child.lastPathComponent
                let relative = prefix.isEmpty ? name : "\(prefix)/\(name)"
                let resolvedTarget = child.resolvingSymlinksInPath()
                var targetIsDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: resolvedTarget.path, isDirectory: &targetIsDir) {
                    if targetIsDir.boolValue {
                        walk(resolvedTarget, prefix: relative)
                    } else {
                        files.append((relative, resolvedTarget))
                    }
                } else if (try? child.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                    files.append((relative, child))
                }
            }
        }

        walk(url, prefix: "")
        return files.sorted { $0.0 < $1.0 }
    }

    /// Cheap stat signature of a custom `.mlpackage` or `.mlmodel`, including
    /// permissions (`st_mode`) and metadata change time (`st_ctimespec`) so
    /// `chmod` invalidates cached IDs and fallback markers immediately.
    private static func entryStamp(of url: URL) -> String? {
        func statPart(_ path: String) -> String? {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            return "\(info.st_ino):\(info.st_size):\(info.st_mode):\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec):\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)"
        }
        let files = regularFiles(at: url)
        if files.isEmpty {
            guard let dirPart = statPart(url.path) else { return nil }
            return "empty-\(dirPart)"
        }
        let parts = files.map { entry -> String in
            if let part = statPart(entry.url.path) {
                return "\(entry.relative):\(part)"
            }
            return "\(entry.relative):missing"
        }
        return parts.joined(separator: "|")
    }

    /// First 16 hex chars of SHA-256 over the full contents of every file in a
    /// custom model (streamed in 256 KB chunks and memoized by `entryStamp`).
    /// Falls back to hashing `stamp` if a file cannot be read so
    /// `customModelID()` stays non-nil whenever `hasCustomModel` is true;
    /// unreadable results are not memoized so fixing permissions takes effect.
    private static func contentID(of url: URL, stamp: String) -> (id: String, readable: Bool) {
        let chunkSize = 256 * 1024
        var hasher = SHA256()
        for entry in regularFiles(at: url) {
            hasher.update(data: Data(entry.relative.utf8))
            hasher.update(data: Data([0]))
            do {
                let handle = try FileHandle(forReadingFrom: entry.url)
                defer { try? handle.close() }
                while true {
                    let chunk = try handle.read(upToCount: chunkSize)
                    guard let chunk, !chunk.isEmpty else { break }
                    hasher.update(data: chunk)
                }
            } catch {
                let fallback = SHA256.hash(data: Data(stamp.utf8)).map { String(format: "%02x", $0) }.joined()
                return (String(fallback.prefix(16)), false)
            }
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (String(hex.prefix(16)), true)
    }

    private final class CustomIDCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (stamp: String, id: String)] = [:]

        func id(for url: URL, stamp: String) -> String {
            let key = url.path
            if let hit = lock.withLock({ entries[key] }), hit.stamp == stamp { return hit.id }
            let computed = RVMModelStore.contentID(of: url, stamp: stamp)
            lock.withLock {
                if computed.readable {
                    entries[key] = (stamp, computed.id)
                } else {
                    entries.removeValue(forKey: key)
                }
            }
            return computed.id
        }
    }

    private static let customIDCache = CustomIDCache()

    /// The model compiled for this Mac (about a second) and loaded for the
    /// GPU, the fastest here: 18 ms a frame against 30 on the Neural Engine.
    /// When `expectedCustomModelID` is set, the custom model is pinned across
    /// compilation (throwing `MediaError.fileChanged` if removed or swapped
    /// rather than loading stock or another custom model). The caller deletes
    /// `compiled` when it's done with the model.
    func loadModel(expectedCustomModelID: String? = nil) async throws -> (model: MLModel, compiled: URL, usedCustom: Bool) {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndGPU
        if let expected = expectedCustomModelID {
            guard let custom = customModelURL(),
                  let beforeStamp = Self.entryStamp(of: custom),
                  Self.customIDCache.id(for: custom, stamp: beforeStamp) == expected else {
                throw MediaError.fileChanged("RVM model")
            }
            let compiled = try await compile(custom)
            guard customModelURL() == custom,
                  Self.entryStamp(of: custom) == beforeStamp,
                  customModelID() == expected else {
                try? FileManager.default.removeItem(at: compiled)
                throw MediaError.fileChanged("RVM model")
            }
            do {
                return (try MLModel(contentsOf: compiled, configuration: configuration), compiled, true)
            } catch {
                try? FileManager.default.removeItem(at: compiled)
                throw error
            }
        }
        let custom = customModelURL()
        let file = try await (custom != nil ? custom! : stockModelFile())
        let compiled = try await compile(file)
        do {
            return (try MLModel(contentsOf: compiled, configuration: configuration), compiled, custom != nil)
        } catch {
            try? FileManager.default.removeItem(at: compiled)
            throw error
        }
    }
}

/// Runs frames through RVM in order, carrying its recurrent state.
final class RVMRunner: @unchecked Sendable {
    private let model: MLModel
    private let session: VTPixelTransferSession
    private let inputPool: CVPixelBufferPool
    private let outputPool: CVPixelBufferPool
    private let content: CGRect
    private let outputWidth: Int
    private let outputHeight: Int
    private var state: [String: MLMultiArray] = [:]
    /// Tightens each frame's matte where the room is light (`CleanPlate`).
    var plate: CleanPlate?
    private var last: [UInt8]?
    private(set) var done = 0
    private(set) var failures = 0

    init(model: MLModel, sourceWidth: Int, sourceHeight: Int, outputWidth: Int, outputHeight: Int) throws {
        self.model = model
        self.outputWidth = outputWidth
        self.outputHeight = outputHeight
        // The official exports have a fixed input size (1280x720 here).
        let input = model.modelDescription.inputDescriptionsByName["src"]?.imageConstraint
        let inputWidth = input?.pixelsWide ?? RVMMatte.inputWidth, inputHeight = input?.pixelsHigh ?? RVMMatte.inputHeight
        var created: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &created)
        guard let created else { throw MediaError.failed("VideoToolbox couldn't start a scaler") }
        session = created
        VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Letterbox)
        inputPool = try makePixelBufferPool(width: inputWidth, height: inputHeight, pixelFormat: kCVPixelFormatType_32BGRA)
        outputPool = try makePixelBufferPool(width: outputWidth, height: outputHeight, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        content = RVMMatte.contentRect(width: sourceWidth, height: sourceHeight, inputWidth: inputWidth, inputHeight: inputHeight)
    }

    deinit {
        VTPixelTransferSessionInvalidate(session)
    }

    /// Mattes up to `count` frames into `writer`. Returns false at the end.
    func step(frames count: Int, from source: FramePrefetcher, into writer: EncodedMovieWriter) throws -> Bool {
        for _ in 0..<count {
            guard let frame = try source.next() else { return false }
            let matte: [UInt8]
            if let made = autoreleasepool(invoking: { self.matte(for: frame.buffer) }) {
                matte = made
            } else {
                // Core ML failed on this frame: hold the one before.
                failures += 1
                matte = last ?? [UInt8](repeating: 0, count: outputWidth * outputHeight)
            }
            last = matte
            var output: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, outputPool, &output)
            guard let output else { throw MediaError.failed("Out of memory for matte frames") }
            MatteBlender.copy(matte, width: outputWidth, height: outputHeight, into: output)
            if done == 0 { try MatteJob.leadIn(before: frame.time, width: outputWidth, height: outputHeight, into: writer) }
            try writer.append(output, at: frame.time)
            done += 1
        }
        return true
    }

    /// One frame: fitted into the model's input, the alpha cropped back out
    /// and scaled to the matte size. Nil if Core ML failed.
    func matte(for frame: CVPixelBuffer) -> [UInt8]? {
        guard let (input, alpha, result) = predict(frame, state: state) else { return nil }
        for index in 1...4 {
            if let next = result.featureValue(for: "r\(index)o")?.multiArrayValue { state["r\(index)i"] = next }
        }
        guard var cut = Self.contentAlpha(alpha, content: content) else { return nil }
        if let plate, let picture = Self.contentPicture(input, content: content) {
            plate.refine(&cut, frame: picture)
        }
        let contentWidth = Int(content.width), contentHeight = Int(content.height)
        var out = [UInt8](repeating: 0, count: outputWidth * outputHeight)
        if contentWidth == outputWidth, contentHeight == outputHeight {
            out = cut
        } else {
            let error = MatteBlender.withImage(&cut, contentWidth, contentHeight) { source in
                MatteBlender.withImage(&out, outputWidth, outputHeight) { destination in
                    vImageScale_Planar8(&source, &destination, nil, vImage_Flags(kvImageHighQualityResampling))
                }
            }
            guard error == kvImageNoError else { return nil }
        }
        RVMMatte.cleanEdge(&out, width: outputWidth, height: outputHeight)
        return out
    }

    /// The frame fitted into the model's input and run through it with
    /// `state` (empty for a frame on its own): the input it saw, its alpha
    /// and the whole result. Nil if Core ML failed or the alpha isn't 8-bit.
    private func predict(_ frame: CVPixelBuffer, state: [String: MLMultiArray]) -> (input: CVPixelBuffer, alpha: CVPixelBuffer, result: MLFeatureProvider)? {
        var input: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, inputPool, &input)
        guard let input else { return nil }
        // The source's colour tags say how to turn its YCbCr into RGB.
        CVBufferPropagateAttachments(frame, input)
        guard VTPixelTransferSessionTransferImage(session, from: frame, to: input) == noErr else { return nil }
        var features: [String: MLFeatureValue] = ["src": MLFeatureValue(pixelBuffer: input)]
        for (name, value) in state { features[name] = MLFeatureValue(multiArray: value) }
        guard let provider = try? MLDictionaryFeatureProvider(dictionary: features),
              let result = try? model.prediction(from: provider),
              let alpha = result.featureValue(for: "pha")?.imageBufferValue,
              CVPixelBufferGetPixelFormatType(alpha) == kCVPixelFormatType_OneComponent8 else { return nil }
        return (input, alpha, result)
    }

    /// The model's alpha inside `content`, packed.
    static func contentAlpha(_ alpha: CVPixelBuffer, content: CGRect) -> [UInt8]? {
        CVPixelBufferLockBaseAddress(alpha, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(alpha, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(alpha) else { return nil }
        let width = CVPixelBufferGetWidth(alpha), height = CVPixelBufferGetHeight(alpha)
        let stride = CVPixelBufferGetBytesPerRow(alpha)
        let x = Int(content.minX), y = Int(content.minY), w = Int(content.width), h = Int(content.height)
        guard x >= 0, y >= 0, w > 0, h > 0, x + w <= width, y + h <= height, stride >= x + w else { return nil }
        var out = [UInt8](repeating: 0, count: w * h)
        out.withUnsafeMutableBytes { raw in
            for row in 0..<h { memcpy(raw.baseAddress! + row * w, base + (y + row) * stride + x, w) }
        }
        return out
    }

    /// The model's input picture inside `content`, packed BGRA.
    static func contentPicture(_ input: CVPixelBuffer, content: CGRect) -> [UInt8]? {
        CVPixelBufferLockBaseAddress(input, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(input, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(input) else { return nil }
        return CleanPlate.packed(base, rowBytes: CVPixelBufferGetBytesPerRow(input), rect: content)
    }

    /// Samples `CleanPlate.sampleCount` frames evenly across `range`, each
    /// matted on its own (no recurrent state, so the running state is left
    /// alone), at half the content size, and makes the plate from them.
    func makePlate(source: URL, timeRange range: CMTimeRange, context: JobContext) async throws -> Result<CleanPlate, CleanPlate.Refusal> {
        let count = CleanPlate.sampleCount
        let contentWidth = Int(content.width), contentHeight = Int(content.height)
        let sampleWidth = max(2, contentWidth / 2), sampleHeight = max(2, contentHeight / 2)
        let duration = range.duration.seconds
        guard duration > 0 else { return .failure(.tooFewSamples) }
        var samples: [[UInt8]] = [], mattes: [[UInt8]] = []
        for index in 0..<count {
            try await context.checkpoint()
            context.progress(0, message: "Clean plate: frame \(index + 1) of \(count)")
            let at = range.start.seconds + (Double(index) + 0.5) * duration / Double(count)
            // Inside the job's range, even for the last sample of a short one.
            let window = CMTimeRange(start: CMTime(seconds: at, preferredTimescale: 600), duration: CMTime(seconds: 0.2, preferredTimescale: 600))
                .intersection(range)
            guard !window.isEmpty, let reader = try? await VideoFrameReader(url: source, timeRange: window, countingFrames: false) else { continue }
            defer { reader.cancel() }
            // Decoding and the model block: off the cooperative pool, as the
            // main pass's steps are.
            let made: (picture: [UInt8], alpha: [UInt8])? = try await Blocking.run(qos: context.qos) { [self] in
                guard let frame = try? reader.next() else { return nil }
                return autoreleasepool {
                    guard let (input, alpha, _) = predict(frame.buffer, state: [:]),
                          let cut = Self.contentAlpha(alpha, content: content),
                          let picture = Self.contentPicture(input, content: content) else { return nil }
                    return (Self.halved(picture, contentWidth, contentHeight, to: sampleWidth, sampleHeight, channels: 4),
                            Self.halved(cut, contentWidth, contentHeight, to: sampleWidth, sampleHeight, channels: 1))
                }
            }
            guard let made else { continue }
            samples.append(made.picture)
            mattes.append(made.alpha)
        }
        // A second or so of medians: off the cooperative pool, and it stops
        // when the job is cancelled.
        let made = try await Blocking.run(qos: context.qos) {
            try CleanPlate.make(samples: samples, mattes: mattes, width: sampleWidth, height: sampleHeight, shouldStop: { context.isCancelled })
        }
        switch made {
        case .success(let made):
            return .success(CleanPlate(plate: made.plate, seen: made.seen, sampleWidth: sampleWidth, sampleHeight: sampleHeight, width: contentWidth, height: contentHeight))
        case .failure(let refusal):
            return .failure(refusal)
        }
    }

    /// `pixels` (width x height, 1 or 4 channels) scaled to the sample size.
    static func halved(_ pixels: [UInt8], _ width: Int, _ height: Int, to outWidth: Int, _ outHeight: Int, channels: Int) -> [UInt8] {
        var source = pixels, out = [UInt8](repeating: 0, count: outWidth * outHeight * channels)
        source.withUnsafeMutableBytes { input in
            out.withUnsafeMutableBytes { output in
                var a = vImage_Buffer(data: input.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width * channels)
                var b = vImage_Buffer(data: output.baseAddress, height: vImagePixelCount(outHeight), width: vImagePixelCount(outWidth), rowBytes: outWidth * channels)
                if channels == 4 {
                    _ = vImageScale_ARGB8888(&a, &b, nil, vImage_Flags(kvImageHighQualityResampling))
                } else {
                    _ = vImageScale_Planar8(&a, &b, nil, vImage_Flags(kvImageHighQualityResampling))
                }
            }
        }
        return out
    }
}

/// Decodes a few frames ahead on its own thread, so decoding the next frame
/// overlaps the model working on this one.
final class FramePrefetcher: @unchecked Sendable {
    private let reader: VideoFrameReader
    private let depth: Int
    private let condition = NSCondition()
    private var queue: [(buffer: CVPixelBuffer, time: CMTime)] = []
    private var finished = false
    private var stopped = false
    private var failure: Error?

    init(reader: VideoFrameReader, depth: Int = 3) {
        self.reader = reader
        self.depth = depth
    }

    func start(qos: DispatchQoS.QoSClass) {
        let thread = Thread { [self] in decodeLoop() }
        thread.name = "tandem.rvm.decode"
        thread.qualityOfService = qos.threadQoS
        thread.start()
    }

    private func decodeLoop() {
        while true {
            let frame: (buffer: CVPixelBuffer, time: CMTime)?
            do {
                frame = try autoreleasepool { try reader.next() }
            } catch {
                condition.lock()
                failure = error
                finished = true
                condition.broadcast()
                condition.unlock()
                return
            }
            condition.lock()
            while queue.count >= depth, !stopped { condition.wait() }
            guard let frame, !stopped else {
                finished = true
                condition.broadcast()
                condition.unlock()
                return
            }
            queue.append(frame)
            condition.broadcast()
            condition.unlock()
        }
    }

    /// The next frame in order, nil at the end.
    func next() throws -> (buffer: CVPixelBuffer, time: CMTime)? {
        condition.lock()
        defer { condition.unlock() }
        while queue.isEmpty, !finished { condition.wait() }
        if !queue.isEmpty {
            condition.broadcast()
            return queue.removeFirst()
        }
        if let failure { throw failure }
        return nil
    }

    func stop() {
        condition.lock()
        stopped = true
        queue.removeAll()
        condition.broadcast()
        condition.unlock()
    }
}
