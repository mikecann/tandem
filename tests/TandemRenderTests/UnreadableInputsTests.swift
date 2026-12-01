import CoreGraphics
import Foundation
import ImageIO
import XCTest
import TandemCore
import TandemMedia
@testable import TandemRender

/// A LUT or still the render can't read used to be left out frame by frame
/// with nothing said: the export came out ungraded, or without the still,
/// and every check passed.
final class UnreadableInputsTests: XCTestCase {
    var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-unreadable-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func project() -> Project {
        let still = MediaItem(id: "med_png", path: "shots/gone.png", kind: .image, role: .image, width: 8, height: 8)
        let camera = MediaItem(id: "med_cam", path: "source/take-camera.mov", kind: .video, role: .camera, duration: t(10), hasVideo: true,
                               look: [Effect(type: "lut", params: ["path": .string("assets/lut/camera.cube")])])
        let graded = Clip(id: "clip_solid", content: .solid(color: .black), start: .zero, duration: t(2),
                          video: VideoProperties(effects: [Effect(type: "lut", params: ["path": .string("assets/lut/gone.cube")])]))
        let shot = Clip(id: "clip_png", content: .media(mediaID: "med_png"), start: .zero, duration: t(2))
        let take = Clip(id: "clip_cam", content: .media(mediaID: "med_cam"), start: .zero, duration: t(2))
        return Project(name: "Unreadable", settings: ProjectSettings(width: 320, height: 180), media: [still, camera], videoTracks: [
            Track(kind: .video, name: "V1", clips: [graded]),
            Track(kind: .video, name: "V2", clips: [shot]),
            Track(kind: .video, name: "V3", clips: [take])
        ])
    }

    private func writeCube(_ path: String) throws {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var text = "LUT_3D_SIZE 2\n"
        for b in 0...1 { for g in 0...1 { for r in 0...1 { text += "\(r) \(g) \(b)\n" } } }
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func writePNG(_ path: String) throws {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    func testAMissingLUTOrStillIsSaidWhenTheTimelineBuilds() async throws {
        let built = try await CompositionAssembler.build(RenderContext(project: project(), folder: ProjectFolder(root: folder)))
        XCTAssertTrue(built.warnings.contains { $0.contains("assets/lut/gone.cube") && $0.contains("clip_solid") }, "the clip's LUT: \(built.warnings)")
        XCTAssertTrue(built.warnings.contains { $0.contains("assets/lut/camera.cube") && $0.contains("source/take-camera.mov") }, "the take's look: \(built.warnings)")
        XCTAssertTrue(built.warnings.contains { $0.contains("shots/gone.png") && $0.contains("clip_png") }, "the still: \(built.warnings)")
    }

    func testNothingIsSaidOnceTheyCanBeRead() throws {
        try writeCube("assets/lut/gone.cube")
        try writeCube("assets/lut/camera.cube")
        try writePNG("shots/gone.png")
        XCTAssertEqual(UnreadableInputs.warnings(in: project(), folder: ProjectFolder(root: folder)), [])

        // A turned-off LUT, or one at no strength, isn't drawn, so it isn't
        // missed either; nor is one on a clip that's off.
        var off = project()
        off.videoTracks[0].clips[0].video?.effects[0].enabled = false
        off.videoTracks[0].clips[0].video?.effects[0].params["path"] = .string("assets/lut/nope.cube")
        XCTAssertEqual(UnreadableInputs.warnings(in: off, folder: ProjectFolder(root: folder)), [])
        off.videoTracks[0].clips[0].video?.effects[0].enabled = true
        off.videoTracks[0].clips[0].video?.effects[0].params["intensity"] = .number(0)
        XCTAssertEqual(UnreadableInputs.warnings(in: off, folder: ProjectFolder(root: folder)), [])
        off.videoTracks[0].clips[0].video?.effects[0].params["intensity"] = .number(1)
        off.videoTracks[0].clips[0].enabled = false
        XCTAssertEqual(UnreadableInputs.warnings(in: off, folder: ProjectFolder(root: folder)), [])
    }

    /// A download that failed can leave an error page saved as the image.
    func testAStillThatIsntAPictureIsSaid() throws {
        let url = folder.appendingPathComponent("shots/gone.png")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("<html><body>404 Not Found</body></html>".utf8).write(to: url)
        XCTAssertFalse(UnreadableInputs.canRead(image: url))
        XCTAssertTrue(UnreadableInputs.warnings(in: project(), folder: ProjectFolder(root: folder)).contains { $0.contains("shots/gone.png") })
    }
}
