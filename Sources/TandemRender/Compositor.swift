import AVFoundation
import CoreImage
import CoreVideo
import Foundation
import TandemCore

/// One stretch of the timeline for the compositor: its layer stack and the
/// composition tracks holding the frames it needs.
final class TandemInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid

    let stack: [StackNode]
    let scene: RenderScene
    /// Composition track ID for each video pool index.
    let trackIDs: [CMPersistentTrackID]

    init(range: TimeRange, stack: [StackNode], scene: RenderScene, trackIDs: [CMPersistentTrackID]) {
        self.timeRange = range.cmTimeRange
        self.stack = stack
        self.scene = scene
        self.trackIDs = trackIDs
        // Not the tracks of layers the compositor decodes itself here (a
        // freeze frame): those tracks are empty, and a reader waiting on
        // them could stall before the compositor is asked for a frame.
        let range = range
        func decodedDirectly(_ recovery: TimeRange?) -> Bool {
            guard let recovery else { return false }
            return recovery.start <= range.start && range.end <= recovery.end
        }
        var needed = Set<CMPersistentTrackID>()
        for node in stack {
            for layer in node.layers {
                let clip = scene.clips[layer.clipID]
                let used = [
                    decodedDirectly(clip?.pictureRecovery) ? nil : layer.pictureTrack,
                    decodedDirectly(clip?.matteRecovery) ? nil : layer.matteTrack
                ]
                for pool in used.compactMap({ $0 }) where trackIDs.indices.contains(pool) {
                    needed.insert(trackIDs[pool])
                }
            }
        }
        self.requiredSourceTrackIDs = needed.sorted().map { NSNumber(value: $0) }
    }
}

/// Tandem's `AVVideoCompositing`: renders each frame with `FrameComposer`
/// on the shared Metal-backed Core Image context. Used by the viewer, frame
/// grabs and export alike.
class TandemCompositor: NSObject, AVVideoCompositing {
    /// 8-bit 4:2:0 video range, which the VideoToolbox encoders take as is.
    class var outputPixelFormat: OSType { kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange }
    /// True for frame grabs, where every frame is a seek.
    class var rendersStills: Bool { false }
    /// How urgently frames are rendered: someone's watching the viewer or
    /// waiting on an export, but not on a check's scan.
    class var renderQoS: DispatchQoS { .userInitiated }

    /// Built from `renderQoS` in `init`; internal so a test can check it.
    let queue: DispatchQueue
    private let lock = NSLock()
    private var generation = 0

    override init() {
        queue = DispatchQueue(label: "com.mikerosoft.tandem.compositor", qos: Self.renderQoS, attributes: .concurrent)
        super.init()
    }

    /// HDR frames come as they are, and `HDRFrames` converts them, the
    /// same way for the player, frame grabs and exports.
    var supportsHDRSourceFrames: Bool { true }

    /// Source frames come as they were decoded, with their own tags: the
    /// compositor reads each one by its tags, and `HDRFrames` converts HDR.
    /// (AVFoundation still converts a frame whose format isn't in
    /// `sourcePixelBufferAttributes`, but decoders hand over one of those:
    /// uncompressed 2vuy and v210 came as BGRA and 420v, tagged 709.)
    /// Without this, a composition with any HLG clip in it works in HLG,
    /// and AVFoundation converted every SDR frame to HLG before the
    /// compositor saw it. `HDRFrames` brought them back down, which is no
    /// round trip: in the Sammy Cam video, with iPhone HDR clips on the
    /// timeline, Mike's camera came out with a pink face, an orange desk
    /// and a darker wall (a skin patch 189/152/161 as 185/111/129,
    /// 25 Nov 2026).
    var canConformColorOfSourceFrames: Bool { true }

    var sourcePixelBufferAttributes: [String: any Sendable]? {
        [
            // Decoders' native formats, so frames arrive without conversion.
            kCVPixelBufferPixelFormatTypeKey as String: [
                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                // 8 bits for HDR too: taking 10-bit HLG as it's decoded moved
                // exports' highlights by 4 to 6 levels from what they've
                // always been (`HDRFrames`).
                kCVPixelFormatType_32BGRA
            ],
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Int]()
        ]
    }

    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] {
        [
            kCVPixelBufferPixelFormatTypeKey as String: type(of: self).outputPixelFormat,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Int]()
        ]
    }

    /// Core Media's colour space for BT.709 tags, the one a decoder
    /// attaches to a 709 file's frames.
    static let outputColorSpace: CGColorSpace? = {
        let tags: [CFString: CFString] = [
            kCVImageBufferYCbCrMatrixKey: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            kCVImageBufferColorPrimariesKey: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_ITU_R_709_2
        ]
        return CVImageBufferCreateColorSpaceFromAttachments(tags as CFDictionary)?.takeRetainedValue()
    }()

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        lock.lock()
        let started = generation
        lock.unlock()
        queue.async { [weak self] in
            guard let self else {
                request.finishCancelledRequest()
                return
            }
            self.lock.lock()
            let cancelled = started != self.generation
            self.lock.unlock()
            if cancelled {
                request.finishCancelledRequest()
                return
            }
            autoreleasepool { self.render(request) }
        }
    }

    func cancelAllPendingVideoCompositionRequests() {
        lock.lock()
        generation += 1
        lock.unlock()
    }

    private func render(_ request: AVAsynchronousVideoCompositionRequest) {
        guard let instruction = request.videoCompositionInstruction as? TandemInstruction else {
            request.finish(with: RenderError.compositor("unexpected instruction"))
            return
        }
        guard let output = request.renderContext.newPixelBuffer() else {
            request.finish(with: RenderError.compositor("no output buffer"))
            return
        }
        let time = Time(cmTime: request.compositionTime)
        FramePrivacyEvidence.clear(output)
        let evidence = instruction.scene.collectPrivacyEvidence ? FramePrivacyEvidence() : nil
        let sources = RequestSources(request: request, trackIDs: instruction.trackIDs)
        var image = FrameComposer(scene: instruction.scene, stills: type(of: self).rendersStills, privacyEvidence: evidence).compose(instruction.stack, at: time, sources: sources)

        // A player or frame grab may ask for a smaller frame than the canvas.
        let canvas = instruction.scene.canvas
        let outSize = CGSize(width: CVPixelBufferGetWidth(output), height: CVPixelBufferGetHeight(output))
        if outSize != canvas {
            image = image.transformed(by: CGAffineTransform(scaleX: outSize.width / canvas.width, y: outSize.height / canvas.height), highQualityDownsample: true)
        }

        // Tag the frame BT.709 so Core Image converts to YCbCr with that
        // matrix, and the tags travel on to the encoder.
        CVBufferSetAttachment(output, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(output, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(output, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        let destination = CIRenderDestination(pixelBuffer: output)
        destination.colorSpace = nil
        do {
            let task = try RenderEngine.context.startTask(toRender: image.cropped(to: CGRect(origin: .zero, size: outSize)), to: destination)
            _ = try task.waitUntilCompleted()
            // The colour space those tags stand for, as decoders attach it.
            // Without it AVPlayerLayer reads the tags as the exact BT.709
            // curve, which lifts the shadows (16 shows as 32), while stills
            // and 709 files everywhere else on macOS use Core Media's 709.
            // Set after rendering, so Core Image doesn't colour match.
            if let space = Self.outputColorSpace {
                CVBufferSetAttachment(output, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
            }
            evidence?.attach(to: output)
            request.finish(withComposedVideoFrame: output)
        } catch {
            request.finish(with: error)
        }
    }
}

/// The same compositor with RGBA output, for frame grabs: no chroma
/// subsampling or video-range round trip in PNGs and golden tests.
final class TandemRGBCompositor: TandemCompositor {
    override class var outputPixelFormat: OSType { kCVPixelFormatType_32BGRA }
    override class var rendersStills: Bool { true }
}

/// The compositor at utility priority, for `tandem check`'s scans and for
/// exports from the CLI and API (`Exporter.qos`). An agent
/// runs checks over and over while it edits, and at the viewer's priority
/// the scans took two or three cores of Mike's Mac for minutes at a time
/// (4 Nov 2026). At utility they give way to whatever he's doing and run at
/// full speed when nothing is. Background priority made the scan tests
/// (FrameScannerTests and CheckScanTests) about 2.7x slower even on an idle
/// Mac, 45 s against 16 s on tinker-desk that day, which agents waiting on a
/// check would feel.
final class TandemUtilityCompositor: TandemCompositor {
    override class var renderQoS: DispatchQoS { .utility }
}

extension AVVideoComposition {
    /// This composition drawn by `compositor` instead.
    func drawn(by compositor: TandemCompositor.Type) -> AVVideoComposition {
        let composition = mutableCopy() as! AVMutableVideoComposition
        composition.customVideoCompositorClass = compositor
        return composition
    }
}

/// Source frames from an AVFoundation request.
struct RequestSources: FrameSources {
    let request: AVAsynchronousVideoCompositionRequest
    let trackIDs: [CMPersistentTrackID]

    func frame(track: Int) -> CIImage? {
        guard trackIDs.indices.contains(track), let buffer = request.sourceFrame(byTrackID: trackIDs[track]) else { return nil }
        return CIImage(cvPixelBuffer: HDRFrames.shared.sdr(buffer))
    }
}

public enum RenderError: LocalizedError, CustomStringConvertible, Equatable {
    case emptyTimeline
    case compositor(String)
    case media(String)
    case export(String)
    case cancelled

    public var description: String {
        switch self {
        case .emptyTimeline: return "The timeline is empty."
        case .compositor(let message): return "Compositor: \(message)"
        case .media(let message): return message
        case .export(let message): return "Export failed: \(message)"
        case .cancelled: return "Export cancelled."
        }
    }

    // The CLI and HTTP API print `localizedDescription`, which for a plain
    // Error is just "TandemRender.RenderError error 1", so say what happened.
    public var errorDescription: String? { description }
}
