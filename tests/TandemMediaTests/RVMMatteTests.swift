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
}
