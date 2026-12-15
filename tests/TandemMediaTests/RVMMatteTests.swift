import CoreML
import CoreVideo
import CryptoKit
import Foundation
import TandemCore
import XCTest
@testable import TandemMedia

/// Robust Video Matting as a selectable matte method. These tests never
/// touch the network: the model store's download is swapped for a copy.
final class RVMMatteTests: XCTestCase {
    var temp: URL!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-rvm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.lock(); count += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    func checksum(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// A store for `weights` whose download hands over `served` (by default
    /// the right bytes) and counts how often it was asked.
    func store(for weights: Data, serving served: Data? = nil, downloads: Counter = Counter()) -> RVMModelStore {
        let temp = self.temp!
        return RVMModelStore(
            folder: temp.appendingPathComponent("Models/rvm", isDirectory: true),
            fileName: "model.mlmodel",
            remote: URL(string: "https://example.invalid/model.mlmodel")!,
            sha256: checksum(weights),
            fetch: { _ in
                downloads.increment()
                let file = temp.appendingPathComponent("download-\(UUID().uuidString)")
                try (served ?? weights).write(to: file)
                return file
            }
        )
    }

    func testAModelAlreadyInPlaceIsUsedWithoutDownloading() async throws {
        let weights = Data("weights".utf8)
        let downloads = Counter()
        let store = store(for: weights, downloads: downloads)
        try FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true)
        try weights.write(to: store.folder.appendingPathComponent("model.mlmodel"))
        let file = try await store.modelFile()
        XCTAssertEqual(try Data(contentsOf: file), weights)
        XCTAssertEqual(downloads.value, 0)
    }

    func testAMissingModelIsDownloadedOnceAndChecked() async throws {
        let weights = Data("weights".utf8)
        let downloads = Counter()
        let store = store(for: weights, downloads: downloads)
        let file = try await store.modelFile()
        XCTAssertEqual(file, store.folder.appendingPathComponent("model.mlmodel"))
        XCTAssertEqual(try Data(contentsOf: file), weights)
        _ = try await store.modelFile()
        XCTAssertEqual(downloads.value, 1)
    }

    func testADownloadThatDoesNotMatchItsChecksumIsRefused() async throws {
        let store = store(for: Data("weights".utf8), serving: Data("something else".utf8))
        do {
            _ = try await store.modelFile()
            XCTFail("a download with the wrong checksum must not be used")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("checksum"), error.localizedDescription)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.folder.appendingPathComponent("model.mlmodel").path))
    }

    func testADamagedModelIsDownloadedAgain() async throws {
        let weights = Data("weights".utf8)
        let downloads = Counter()
        let store = store(for: weights, downloads: downloads)
        try FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true)
        try Data("half a file".utf8).write(to: store.folder.appendingPathComponent("model.mlmodel"))
        let file = try await store.modelFile()
        XCTAssertEqual(try Data(contentsOf: file), weights)
        XCTAssertEqual(downloads.value, 1)
    }

    func testTheStandardStoreIsTheOfficialReleaseOutsideTheApp() {
        let store = RVMModelStore.standard
        XCTAssertTrue(store.folder.path.hasSuffix("Library/Application Support/Tandem/Models/rvm"), store.folder.path)
        XCTAssertEqual(store.remote.absoluteString,
                       "https://github.com/PeterL1n/RobustVideoMatting/releases/download/v1.0.0/rvm_mobilenetv3_1280x720_s0.375_fp16.mlmodel")
        XCTAssertEqual(store.sha256.count, 64)
    }

    func testFramesAreLetterboxedIntoTheModelInput() {
        XCTAssertEqual(RVMMatte.contentRect(width: 3840, height: 2160), CGRect(x: 0, y: 0, width: 1280, height: 720))
        XCTAssertEqual(RVMMatte.contentRect(width: 1920, height: 1080, inputWidth: 1920, inputHeight: 1080), CGRect(x: 0, y: 0, width: 1920, height: 1080))
        XCTAssertEqual(RVMMatte.contentRect(width: 1440, height: 1080, inputWidth: 1920, inputHeight: 1080), CGRect(x: 240, y: 0, width: 1440, height: 1080))
        XCTAssertEqual(RVMMatte.contentRect(width: 1080, height: 1920, inputWidth: 1920, inputHeight: 1080), CGRect(x: 656, y: 0, width: 608, height: 1080))
    }

    func testRVMIsTheDefaultWithItsOwnCacheKey() {
        let rvm = AnalysisSettings()
        XCTAssertEqual(rvm.matteModel, .robustVideoMatting, "Mike picked RVM")
        XCTAssertEqual(RVMMatte.version, 3, "version 2 RVM mattes bulged over a light wall without the clean plate; they rebuild")
        var standard = rvm
        standard.matteModel = .vision
        XCTAssertNotEqual(rvm.canonical(for: .matte), standard.canonical(for: .matte), "Vision mattes rebuild as RVM ones")
        XCTAssertTrue(rvm.canonical(for: .matte).contains("\"rvm\":\"\(RVMMatte.version)\""), rvm.canonical(for: .matte))
        // Vision's knobs don't touch an RVM matte, and RVM keeps what the
        // person holds either way, so both cutout modes share one.
        var other = rvm
        other.matteQuality = .fast
        other.matteProps = .personInstances
        other.matteSmoothing = .off
        other.matteMode = .person
        XCTAssertEqual(other.canonical(for: .matte), rvm.canonical(for: .matte))
        var smaller = rvm
        smaller.matteMaxWidth = 1280
        smaller.matteMaxHeight = 720
        XCTAssertNotEqual(smaller.canonical(for: .matte), rvm.canonical(for: .matte))
        XCTAssertEqual(AnalysisKind.allCases.filter { standard.canonical(for: $0) != rvm.canonical(for: $0) }, [.matte])
    }

    func testWithoutTheModelTheJobFallsBackToVisionAndSaysWhy() async throws {
        let movie = temp.appendingPathComponent("take-camera.mov")
        try await SyntheticMedia.writeMovie(to: movie, .init(width: 320, height: 180, duration: 0.5))
        var tuning = MatteJob.Tuning()
        tuning.rvmStore = RVMModelStore(folder: temp.appendingPathComponent("Models/rvm", isDirectory: true), fileName: "model.mlmodel",
                                        remote: URL(string: "https://example.invalid/model.mlmodel")!, sha256: String(repeating: "0", count: 64),
                                        fetch: { _ in throw URLError(.notConnectedToInternet) })
        let folder = temp.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let context = JobContext(id: "rvm", kind: .matte, qos: .utility, scheduler: nil)
        try await MatteJob.run(source: movie, settings: AnalysisSettings(), into: folder, context: context, tuning: tuning)
        let times = try await videoSampleTimes(folder.appendingPathComponent(MatteJob.file))
        let sourceTimes = try await videoSampleTimes(movie)
        XCTAssertEqual(times.count, sourceTimes.count, "a whole matte, made by Vision")
        let note = try XCTUnwrap(context.lastNote)
        XCTAssertTrue(note.contains("RVM") && note.contains("Vision"), note)
        let fallback = try XCTUnwrap(MatteFallback.read(from: folder))
        XCTAssertEqual(fallback.model, tuning.rvmStore.stamp(), "remembers the model file it couldn't use")
    }

    func testTheEdgeFixClearsTheFringeAndPullsTheEdgeInOnePixel() {
        // A soft edge across a row (a shoulder), and a finger 12 px wide.
        let width = 64, height = 8
        var alpha = [UInt8](repeating: 0, count: width * height)
        let ramp: [UInt8] = [10, 30, 60, 90, 130, 170, 210, 240]
        for y in 0..<height {
            for (i, value) in ramp.enumerated() { alpha[y * width + i] = value }
            for x in ramp.count..<24 { alpha[y * width + x] = 255 }
            for x in 40..<52 { alpha[y * width + x] = 255 }
        }
        RVMMatte.cleanEdge(&alpha, width: width, height: height)
        let row = Array(alpha[(3 * width)..<(4 * width)])
        XCTAssertEqual(Array(row[0..<4]), [0, 0, 0, 0], "the faint outer fringe goes")
        XCTAssertGreaterThan(row[6], 0, "the edge stays soft")
        XCTAssertEqual(Array(row[9..<23]), Array(repeating: 255, count: 14), "the solid part stays solid")
        XCTAssertEqual(row[23], 0, "pulled in by a pixel")
        XCTAssertEqual(Array(row[41..<51]), Array(repeating: 255, count: 10), "a finger loses a pixel each side, no more")
        XCTAssertEqual(row[40], 0)
    }

    func makeCustomPackage(in folder: URL, weightBytes: Data = Data("studio-weights-v1".utf8)) throws -> URL {
        let package = folder.appendingPathComponent("custom.mlpackage", isDirectory: true)
        let weightsDir = package.appendingPathComponent("Data/com.apple.CoreML/weights", isDirectory: true)
        try FileManager.default.createDirectory(at: weightsDir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: package.appendingPathComponent("Manifest.json"))
        try weightBytes.write(to: weightsDir.appendingPathComponent("weight.bin"))
        return package
    }

    func testACustomModelPackageInTheStoreFolderIsUsedWithoutDownloading() async throws {
        let stockWeights = Data("stock-weights".utf8)
        let downloads = Counter()
        let store = store(for: stockWeights, downloads: downloads)
        XCTAssertFalse(store.hasCustomModel)
        XCTAssertNil(store.customModelID())

        let package = try makeCustomPackage(in: store.folder)
        XCTAssertTrue(store.hasCustomModel)
        let id1 = try XCTUnwrap(store.customModelID())
        XCTAssertEqual(id1.count, 16)
        let stamp1 = store.stamp()
        XCTAssertTrue(stamp1.hasPrefix("custom-"), stamp1)

        let chosen = try await store.modelFile()
        XCTAssertEqual(chosen.standardizedFileURL, package.standardizedFileURL)
        XCTAssertEqual(downloads.value, 0, "custom model is used directly without downloading stock weights")

        // Replacing the weights inside the package changes both the cache ID and the fallback stamp.
        let weightFile = package.appendingPathComponent("Data/com.apple.CoreML/weights/weight.bin")
        try Data("studio-weights-v2-longer".utf8).write(to: weightFile)
        let id2 = try XCTUnwrap(store.customModelID())
        XCTAssertNotEqual(id2, id1)
        XCTAssertNotEqual(store.stamp(), stamp1)

        // Removing the custom package falls back cleanly to stock RVM.
        try FileManager.default.removeItem(at: package)
        XCTAssertFalse(store.hasCustomModel)
        XCTAssertNil(store.customModelID())
        let stock = try await store.modelFile()
        XCTAssertEqual(stock, store.folder.appendingPathComponent(store.fileName))
        XCTAssertEqual(downloads.value, 1)
    }

    func testACustomSingleFileModelIsUsedAndPackageTakesPrecedence() async throws {
        let downloads = Counter()
        let store = store(for: Data("stock".utf8), downloads: downloads)
        try FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true)
        let single = store.folder.appendingPathComponent("custom.mlmodel")
        try Data("single-custom-weights".utf8).write(to: single)
        XCTAssertTrue(store.hasCustomModel)
        let singleID = try XCTUnwrap(store.customModelID())
        let chosen1 = try await store.modelFile()
        XCTAssertEqual(chosen1.standardizedFileURL, single.standardizedFileURL)
        XCTAssertEqual(downloads.value, 0)

        let package = try makeCustomPackage(in: store.folder)
        let chosen2 = try await store.modelFile()
        XCTAssertEqual(chosen2.standardizedFileURL, package.standardizedFileURL)
        XCTAssertNotEqual(store.customModelID(), singleID)
    }

    func testACustomModelHasItsOwnCacheKeyAndSkipsTheCleanPlate() throws {
        let stock = AnalysisSettings()
        var custom = stock
        custom.rvmCustomModel = "0123456789abcdef"
        XCTAssertNotEqual(custom.canonical(for: .matte), stock.canonical(for: .matte))
        XCTAssertTrue(custom.canonical(for: .matte).contains("\"custom\":\"0123456789abcdef\""), custom.canonical(for: .matte))
        var otherCustom = custom
        otherCustom.rvmCustomModel = "fedcba9876543210"
        XCTAssertNotEqual(otherCustom.canonical(for: .matte), custom.canonical(for: .matte))
        var customNoPlate = custom
        customNoPlate.matteCleanPlate = false
        XCTAssertEqual(customNoPlate.canonical(for: .matte), custom.canonical(for: .matte), "custom models always skip the clean plate")
        XCTAssertEqual(AnalysisKind.allCases.filter { custom.canonical(for: $0) != stock.canonical(for: $0) }, [.matte])

        let store = store(for: Data("stock".utf8))
        XCTAssertTrue(RVMMatte.usesCleanPlate(settings: AnalysisSettings(matteCleanPlate: true), store: store))
        XCTAssertFalse(RVMMatte.usesCleanPlate(settings: AnalysisSettings(matteCleanPlate: false), store: store))
        _ = try makeCustomPackage(in: store.folder)
        XCTAssertFalse(RVMMatte.usesCleanPlate(settings: AnalysisSettings(matteCleanPlate: true), store: store))
    }

    func testAnUnreadableCustomPackageStillProducesAConsistentCustomID() throws {
        let store = store(for: Data("stock".utf8))
        let package = try makeCustomPackage(in: store.folder)
        let weightFile = package.appendingPathComponent("Data/com.apple.CoreML/weights/weight.bin")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: weightFile.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: weightFile.path) }
        XCTAssertTrue(store.hasCustomModel)
        let id = try XCTUnwrap(store.customModelID(), "unreadable custom package must not silently fall back to stock cache key")
        XCTAssertEqual(id.count, 16)
    }

    func testFixingPermissionsOnCustomPackageInvalidatesStampAndID() throws {
        let store = store(for: Data("stock".utf8))
        let package = try makeCustomPackage(in: store.folder, weightBytes: Data("studio-weights-perm".utf8))
        let weightFile = package.appendingPathComponent("Data/com.apple.CoreML/weights/weight.bin")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: weightFile.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: weightFile.path) }

        let unreadableStamp = store.stamp()
        let unreadableID = try XCTUnwrap(store.customModelID())

        // Restoring read permission changes st_mode and ctime without changing size or mtime.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: weightFile.path)
        XCTAssertNotEqual(store.stamp(), unreadableStamp, "chmod must invalidate the fallback stamp")
        XCTAssertNotEqual(store.customModelID(), unreadableID, "chmod must replace the uncached fallback ID with the real content hash")
    }

    func testCustomModelIDDetectsInteriorWeightChanges() throws {
        let store = store(for: Data("stock".utf8))
        var bytes = Data(repeating: 0x2A, count: 3 * 1024 * 1024)
        let package = try makeCustomPackage(in: store.folder, weightBytes: bytes)
        let weightFile = package.appendingPathComponent("Data/com.apple.CoreML/weights/weight.bin")
        let id1 = try XCTUnwrap(store.customModelID())

        // Flip one byte in the middle (outside the first/last 1 MiB) while keeping exact size.
        bytes[1_500_000] ^= 0xFF
        try bytes.write(to: weightFile)
        let id2 = try XCTUnwrap(store.customModelID())
        XCTAssertNotEqual(id2, id1, "full-file hashing must detect interior weight edits")
    }

    func testSymlinkedWeightsInsideCustomPackageAreHashedAndTracked() throws {
        let store = store(for: Data("stock".utf8))
        let package = store.folder.appendingPathComponent("custom.mlpackage", isDirectory: true)
        let weightsDir = package.appendingPathComponent("Data/com.apple.CoreML/weights", isDirectory: true)
        try FileManager.default.createDirectory(at: weightsDir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: package.appendingPathComponent("Manifest.json"))

        let v1 = temp.appendingPathComponent("weights-v1.bin")
        let v2 = temp.appendingPathComponent("weights-v2.bin")
        try Data("weights-version-one".utf8).write(to: v1)
        try Data("weights-version-two".utf8).write(to: v2)
        let link = weightsDir.appendingPathComponent("weight.bin")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: v1)

        let id1 = try XCTUnwrap(store.customModelID())
        let stamp1 = store.stamp()

        // Retarget symlink to a different weights file.
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: v2)
        let id2 = try XCTUnwrap(store.customModelID())
        XCTAssertNotEqual(id2, id1)
        XCTAssertNotEqual(store.stamp(), stamp1)

        // Overwrite target in place.
        try Data("weights-version-two-edited".utf8).write(to: v2)
        XCTAssertNotEqual(store.customModelID(), id2)

        // Symlinked subdirectory inside custom.mlpackage is also traversed.
        let extDir = temp.appendingPathComponent("external-weights-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: extDir, withIntermediateDirectories: true)
        let extWeight = extDir.appendingPathComponent("weight.bin")
        try Data("dir-link-v1".utf8).write(to: extWeight)
        try FileManager.default.removeItem(at: weightsDir)
        try FileManager.default.createSymbolicLink(at: weightsDir, withDestinationURL: extDir)
        let idDir1 = try XCTUnwrap(store.customModelID())
        try Data("dir-link-v2".utf8).write(to: extWeight)
        XCTAssertNotEqual(store.customModelID(), idDir1, "edits inside symlinked subdirectories must change customModelID")
    }

    func testLoadModelPinnedToCustomIDRejectsRemovalOrSwap() async throws {
        let downloads = Counter()
        var store = store(for: Data("stock".utf8), downloads: downloads)
        let package = try makeCustomPackage(in: store.folder, weightBytes: Data("model-a".utf8))
        let weightFile = package.appendingPathComponent("Data/com.apple.CoreML/weights/weight.bin")
        let idA = try XCTUnwrap(store.customModelID())

        // Mutate weight.bin *during* compilation (post-compile ABA guard): compiled dir must be cleaned up and load rejected.
        let compiledMarker = temp.appendingPathComponent("compiled-mid-swap", isDirectory: true)
        store.compile = { _ in
            try FileManager.default.createDirectory(at: compiledMarker, withIntermediateDirectories: true)
            try Data("model-b-swapped-mid-compile".utf8).write(to: weightFile)
            return compiledMarker
        }
        do {
            _ = try await store.loadModel(expectedCustomModelID: idA)
            XCTFail("pinned custom load must fail when model changes during compilation")
        } catch MediaError.fileChanged {
            // Expected.
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: compiledMarker.path), "discarded compiled artifact must be removed")

        // Pre-compile swap also fails without running compile.
        do {
            _ = try await store.loadModel(expectedCustomModelID: idA)
            XCTFail("pinned custom load must fail when model B replaced model A")
        } catch MediaError.fileChanged {
            // Expected.
        }

        // Remove custom package entirely before loading: must NOT fall back to downloading stock RVM.
        try FileManager.default.removeItem(at: package)
        do {
            _ = try await store.loadModel(expectedCustomModelID: idA)
            XCTFail("pinned custom load must fail when custom package was removed")
        } catch MediaError.fileChanged {
            // Expected.
        }
        XCTAssertEqual(downloads.value, 0, "pinned custom load must never silently download stock RVM")
    }

    func testContentAlphaRejectsSmallerBufferInsteadOfReadingPastIt() throws {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 64, 36, kCVPixelFormatType_OneComponent8, nil, &pixelBuffer)
        XCTAssertEqual(status, kCVReturnSuccess)
        let alpha = try XCTUnwrap(pixelBuffer)
        XCTAssertNil(RVMRunner.contentAlpha(alpha, content: CGRect(x: 0, y: 0, width: 128, height: 72)),
                     "smaller alpha buffer must be rejected instead of reading past its bounds")
        XCTAssertNotNil(RVMRunner.contentAlpha(alpha, content: CGRect(x: 0, y: 0, width: 64, height: 36)))
    }

    func testModelContractRejectsHalfResAndNonImageAlpha() {
        // Matching 1280x720 32BGRA src and 8-bit greyscale pha passes.
        XCTAssertNoThrow(try RVMMatte.validateModelContract(
            srcFormat: kCVPixelFormatType_32BGRA,
            srcSize: CGSize(width: 1280, height: 720),
            phaFormat: kCVPixelFormatType_OneComponent8,
            phaSize: CGSize(width: 1280, height: 720)
        ))
        // Non-colour src input (e.g. grayscale) is rejected.
        XCTAssertThrowsError(try RVMMatte.validateModelContract(
            srcFormat: kCVPixelFormatType_OneComponent8,
            srcSize: CGSize(width: 1280, height: 720),
            phaFormat: kCVPixelFormatType_OneComponent8,
            phaSize: CGSize(width: 1280, height: 720)
        )) { error in
            XCTAssertTrue(error is RVMMatte.Unavailable)
        }
        // Half-resolution pha output is rejected.
        XCTAssertThrowsError(try RVMMatte.validateModelContract(
            srcFormat: kCVPixelFormatType_32BGRA,
            srcSize: CGSize(width: 1280, height: 720),
            phaFormat: kCVPixelFormatType_OneComponent8,
            phaSize: CGSize(width: 640, height: 360)
        )) { error in
            XCTAssertTrue(error is RVMMatte.Unavailable)
        }
        // Non-image (e.g. MLMultiArray) pha output has nil imageConstraint and is rejected.
        XCTAssertThrowsError(try RVMMatte.validateModelContract(
            srcFormat: kCVPixelFormatType_32BGRA,
            srcSize: CGSize(width: 1280, height: 720),
            phaFormat: nil,
            phaSize: nil
        )) { error in
            XCTAssertTrue(error is RVMMatte.Unavailable)
        }
    }
}
