import AVFoundation
import Foundation

/// Video AVFoundation can't decode, turned into HEVC it can, with any
/// alpha kept: WebM stickers, the QuickTime Animation and PNG-in-MOV files
/// stock sticker packs ship, and opaque VP9/VP8/AV1 downloads.
///
/// Opaque video transcodes directly through ffmpeg's `hevc_videotoolbox` into
/// `output` without writing a giant intermediate file. Only video with alpha
/// uses the two-step ProRes 4444 intermediate + AVFoundation
/// `AVAssetExportPresetHEVCHighestQualityWithAlpha` path, because ffmpeg's
/// `hevc_videotoolbox` writes alpha streams that AVFoundation can't decode.
/// For VP9/VP8 with alpha, `libvpx-vp9`/`libvpx` is required because ffmpeg's
/// built-in VP9 decoder drops the alpha channel; opaque VP9/VP8 uses ffmpeg's
/// faster built-in decoder. RGB sources (Animation, PNG) are converted with
/// the BT.709 matrix and tagged so, like every other sticker Tandem writes.
/// WebM keeps its YUV and is tagged with what that YUV is (`webColour`).
public enum HEVCTranscoder {
    /// Conservative upper bound for ProRes 4444 with 16-bit alpha, in bytes
    /// per pixel (about 62 MB/s at 1080p30, 249 MB/s at 4K30).
    static let proRes4444BytesPerPixel: Double = 1.0
    /// Minimum free disk space to leave untouched when writing a ProRes
    /// intermediate.
    static let minimumFreeMarginBytes: Int64 = 2 * 1024 * 1024 * 1024

    struct Plan: Equatable {
        enum Mode: Equatable {
            /// Single-pass ffmpeg encode straight to HEVC `.mov`.
            case directHEVC
            /// ProRes 4444 intermediate, then AVFoundation HEVC-with-alpha.
            case proResIntermediate
        }

        var hasAlpha: Bool
        var mode: Mode
        /// ffmpeg arguments excluding the final output path.
        var ffmpegArguments: [String]
        /// Estimated ProRes 4444 intermediate size in bytes, or nil for
        /// `.directHEVC` or when dimensions/duration are unavailable.
        var estimatedIntermediateBytes: Int64?
    }

    /// Transcodes `input` into `output`, a QuickTime movie, and returns
    /// whether the copy has alpha.
    ///
    /// - Parameters:
    ///   - includeAudio: keep the first audio track (as the asset library
    ///     does); project copies are video only, the sound plays from the
    ///     original.
    ///   - alphaHint: whether the caller's own probe saw alpha, used when
    ///     ffprobe isn't there to ask. Without either, alpha is assumed: a
    ///     needless alpha channel costs a little space, a lost one ruins
    ///     the sticker.
    @discardableResult
    public static func transcode(_ input: URL, to output: URL, ffmpeg: FFmpeg, includeAudio: Bool = true, alphaHint: Bool? = nil,
                                 qos: DispatchQoS.QoSClass = .utility) async throws -> Bool {
        try Task.checkCancellation()
        let (streams, format): ([[String: Any]], [String: Any])
        do {
            (streams, format) = try await ffmpeg.probeMedia(input, qos: qos)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            (streams, format) = ([], [:])
        }
        try Task.checkCancellation()
        let video = streams.first { ($0["codec_type"] as? String) == "video" }
        let plan = Self.plan(input: input, videoStream: video, format: format, includeAudio: includeAudio, alphaHint: alphaHint)
        let stagingFolder = output.deletingLastPathComponent()

        try? FileManager.default.removeItem(at: output)
        switch plan.mode {
        case .directHEVC:
            do {
                defer { AnalysisCache.clearWriterProcess(in: stagingFolder) }
                try await ffmpeg.run(plan.ffmpegArguments + [output.path], qos: qos) { pid in
                    AnalysisCache.recordWriterProcess(pid, in: stagingFolder)
                }
            } catch {
                try? FileManager.default.removeItem(at: output)
                throw error
            }
            return false

        case .proResIntermediate:
            if let available = Self.availableDiskSpace(at: output) {
                try Self.checkDiskSpace(
                    estimatedBytes: plan.estimatedIntermediateBytes ?? 0,
                    availableBytes: available,
                    fileName: input.lastPathComponent
                )
            }
            let intermediate = stagingFolder.appendingPathComponent("intermediate-\(UUID().uuidString).mov")
            defer { try? FileManager.default.removeItem(at: intermediate) }
            try await Self.runWithDiskSpaceGuard(monitoring: intermediate, fileName: input.lastPathComponent) {
                defer { AnalysisCache.clearWriterProcess(in: stagingFolder) }
                try await ffmpeg.run(plan.ffmpegArguments + [intermediate.path], qos: qos) { pid in
                    AnalysisCache.recordWriterProcess(pid, in: stagingFolder)
                }
            }
            try Task.checkCancellation()

            let asset = AVURLAsset(url: intermediate)
            guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHEVCHighestQualityWithAlpha) else {
                throw MediaError.failed("No HEVC export session for \(input.lastPathComponent)")
            }
            try? FileManager.default.removeItem(at: output)
            do {
                try await withTaskCancellationHandler {
                    try await session.export(to: output, as: .mov)
                } onCancel: {
                    session.cancelExport()
                }
            } catch {
                try? FileManager.default.removeItem(at: output)
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                throw MediaError.failed("Exporting \(input.lastPathComponent) to HEVC: \(error.localizedDescription)")
            }
            return true
        }
    }

    /// Builds the transcode plan from ffprobe metadata. Separated from
    /// execution so routing, flags and intermediate size estimates can be
    /// verified without driving VideoToolbox.
    static func plan(input: URL, videoStream video: [String: Any]?, format: [String: Any] = [:],
                     includeAudio: Bool = true, alphaHint: Bool? = nil) -> Plan {
        // Without ffprobe a WebM is taken to be VP9: stickers are why WebM
        // turns up here.
        let codec = video?["codec_name"] as? String ?? (input.pathExtension.lowercased() == "webm" ? "vp9" : nil)
        let pixelFormat = video?["pix_fmt"] as? String
        let hasAlpha: Bool
        switch codec {
        case "vp9", "vp8":
            if let video {
                let tags = video["tags"] as? [String: Any] ?? [:]
                let alphaMode = (tags["alpha_mode"] ?? tags["ALPHA_MODE"]) as? String == "1"
                hasAlpha = alphaMode || (pixelFormat.map(hasAlphaChannel) ?? false)
            } else {
                hasAlpha = alphaHint ?? true
            }
        default:
            hasAlpha = pixelFormat.map(hasAlphaChannel) ?? alphaHint ?? true
        }

        var arguments = ["-y", "-v", "error"]
        if !includeAudio {
            // Project copies drop audio because Tandem plays sound from the
            // original file. Preserve the source timestamps instead of rebasing
            // to zero so picture and sound stay aligned on late-starting tracks.
            arguments += ["-copyts"]
        }
        if hasAlpha, codec == "vp9" || codec == "vp8" {
            // ffmpeg's built-in VP9/VP8 decoders drop the alpha channel.
            arguments += ["-c:v", codec == "vp9" ? "libvpx-vp9" : "libvpx"]
        }
        arguments += ["-i", input.path, "-map", "0:v:0"]

        if hasAlpha {
            arguments += includeAudio ? ["-map", "0:a:0?", "-c:a", "pcm_s16le"] : ["-an"]
            let intermediateFormat = "yuva444p10le"
            // Animation and PNG frames are RGB, and ffmpeg's default RGB to YUV
            // matrix is BT.601. Convert with BT.709 and tag the frames so:
            // ffmpeg ignores -colorspace and friends here, and untagged the
            // export guesses SMPTE-C for a small picture and turns red orange.
            if pixelFormat.map(isRGB) ?? (codec != "vp9" && codec != "vp8") {
                arguments += ["-vf", "scale=out_color_matrix=bt709:out_range=tv,format=\(intermediateFormat),"
                    + "setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=tv"]
            } else if codec == "vp9" || codec == "vp8" {
                // WebM is YUV already and usually untagged, so the export
                // guesses its colours wrong too: tag the frames with what the
                // YUV is. A MOV can't mark ProRes full range, so full range is
                // scaled to limited.
                let colour = webColour(video)
                arguments += ["-vf", "scale=in_range=\(colour.range):out_range=tv,format=\(intermediateFormat),"
                    + "setparams=color_primaries=\(colour.primaries):color_trc=\(colour.transfer):colorspace=\(colour.matrix):range=tv"]
            }
            arguments += ["-c:v", "prores_ks", "-profile:v", "4444", "-pix_fmt", intermediateFormat, "-alpha_bits", "16", "-fps_mode", "passthrough"]
            if !includeAudio {
                arguments += ["-avoid_negative_ts", "make_non_negative"]
            }
            let estimated = estimatedProRes4444Bytes(stream: video, format: format, includeAudio: includeAudio)
            return Plan(hasAlpha: true, mode: .proResIntermediate, ffmpegArguments: arguments, estimatedIntermediateBytes: estimated)
        }

        // Opaque video: stream directly through hevc_videotoolbox into a
        // QuickTime movie without writing a ProRes intermediate.
        arguments += includeAudio ? ["-map", "0:a:0?", "-c:a", "aac", "-b:a", "192k"] : ["-an"]
        let highBitDepth = isHighBitDepth(stream: video)
        let outputFormat = highBitDepth ? "p010le" : "yuv420p"
        let profile = highBitDepth ? "main10" : "main"

        if pixelFormat.map(isRGB) ?? false {
            arguments += ["-vf", "scale=out_color_matrix=bt709:out_range=tv,format=\(outputFormat),"
                + "setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=tv"]
            arguments += ["-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709", "-color_range", "tv"]
        } else if codec == "vp9" || codec == "vp8" {
            let colour = webColour(video)
            var filters: [String] = []
            if colour.range == "pc" { filters.append("scale=in_range=pc:out_range=tv") }
            filters.append("format=\(outputFormat)")
            filters.append("setparams=color_primaries=\(colour.primaries):color_trc=\(colour.transfer):colorspace=\(colour.matrix):range=tv")
            arguments += ["-vf", filters.joined(separator: ",")]
            arguments += ["-color_primaries", colour.primaries, "-color_trc", colour.transfer, "-colorspace", colour.matrix, "-color_range", "tv"]
        } else {
            let colour = readableColour(video)
            var filters: [String] = []
            if colour.range == "pc" { filters.append("scale=in_range=pc:out_range=tv") }
            filters.append("format=\(outputFormat)")
            var params: [String] = []
            if let primaries = colour.primaries {
                params.append("color_primaries=\(primaries)")
                arguments += ["-color_primaries", primaries]
            }
            if let transfer = colour.transfer {
                params.append("color_trc=\(transfer)")
                arguments += ["-color_trc", transfer]
            }
            if let matrix = colour.matrix {
                params.append("colorspace=\(matrix)")
                arguments += ["-colorspace", matrix]
            }
            params.append("range=tv")
            arguments += ["-color_range", "tv"]
            filters.append("setparams=\(params.joined(separator: ":"))")
            arguments += ["-vf", filters.joined(separator: ",")]
        }

        arguments += [
            "-c:v", "hevc_videotoolbox", "-allow_sw", "1", "-profile:v", profile, "-pix_fmt", outputFormat,
            "-q:v", "75", "-tag:v", "hvc1", "-fps_mode", "passthrough"
        ]
        if !includeAudio {
            arguments += ["-avoid_negative_ts", "make_non_negative"]
        }
        arguments += ["-f", "mov"]
        return Plan(hasAlpha: false, mode: .directHEVC, ffmpegArguments: arguments, estimatedIntermediateBytes: nil)
    }

    /// Runs `operation` while watching free space on the volume holding `path`.
    /// Aborts `operation` if free space drops below `minimumFreeBytes`, so a
    /// ProRes intermediate whose duration was unknown or underestimated can't
    /// exhaust the drive.
    static func runWithDiskSpaceGuard(
        monitoring path: URL,
        fileName: String,
        minimumFreeBytes: Int64 = minimumFreeMarginBytes,
        pollIntervalNanoseconds: UInt64 = 250_000_000,
        availableSpace: @escaping @Sendable (URL) -> Int64? = { Self.availableDiskSpace(at: $0) },
        operation: @escaping @Sendable () async throws -> Void
    ) async throws {
        enum Outcome: Sendable {
            case finished
            case lowDisk(Int64)
        }
        try await withThrowingTaskGroup(of: Outcome.self) { group in
            group.addTask {
                try await operation()
                return .finished
            }
            group.addTask {
                while !Task.isCancelled {
                    if let free = availableSpace(path), free < minimumFreeBytes {
                        return .lowDisk(free)
                    }
                    try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
                }
                throw CancellationError()
            }
            defer { group.cancelAll() }
            while let outcome = try await group.next() {
                switch outcome {
                case .finished:
                    group.cancelAll()
                    return
                case .lowDisk(let free):
                    group.cancelAll()
                    let freeText = ByteCountFormatter.string(fromByteCount: max(Int64(0), free), countStyle: .file)
                    let marginText = ByteCountFormatter.string(fromByteCount: minimumFreeBytes, countStyle: .file)
                    throw MediaError.failed(
                        "Stopped converting \(fileName) with alpha: free disk space dropped to \(freeText) (keeping at least \(marginText) free)"
                    )
                }
            }
            throw CancellationError()
        }
    }

    /// Fails fast when a ProRes intermediate plus safety margin wouldn't fit
    /// in `availableBytes`.
    static func checkDiskSpace(estimatedBytes: Int64, availableBytes: Int64, fileName: String) throws {
        let clampedEstimate = max(Int64(0), estimatedBytes)
        let margin = max(minimumFreeMarginBytes, clampedEstimate / 5)
        let (required, overflow) = clampedEstimate.addingReportingOverflow(margin)
        if overflow || availableBytes < required {
            let neededText = ByteCountFormatter.string(fromByteCount: clampedEstimate, countStyle: .file)
            let freeText = ByteCountFormatter.string(fromByteCount: max(Int64(0), availableBytes), countStyle: .file)
            if clampedEstimate > 0 {
                throw MediaError.failed(
                    "Not enough free disk space to convert \(fileName) with alpha (needs about \(neededText) of temporary space, only \(freeText) free)"
                )
            }
            throw MediaError.failed(
                "Not enough free disk space to convert \(fileName) with alpha (only \(freeText) free)"
            )
        }
    }

    /// Immediately free bytes on the volume holding `url`.
    static func availableDiskSpace(at url: URL) -> Int64? {
        var probe = url.standardizedFileURL
        while !FileManager.default.fileExists(atPath: probe.path) {
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path { break }
            probe = parent
        }
        guard let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey]) else {
            return nil
        }
        if let free = values.volumeAvailableCapacity { return Int64(free) }
        return values.volumeAvailableCapacityForImportantUsage
    }

    /// Conservative ProRes 4444 intermediate byte estimate from ffprobe metadata.
    static func estimatedProRes4444Bytes(stream: [String: Any]?, format: [String: Any], includeAudio: Bool) -> Int64? {
        guard let stream,
              let width = stream["width"] as? Int, width > 0,
              let height = stream["height"] as? Int, height > 0 else { return nil }
        let fps = parseFrameRate(stream["avg_frame_rate"] as? String)
            ?? parseFrameRate(stream["r_frame_rate"] as? String)
            ?? 30.0
        guard let duration = parseDuration(stream: stream, format: format, fps: fps), duration > 0 else { return nil }
        let videoBytes = Double(width) * Double(height) * fps * duration * proRes4444BytesPerPixel
        let audioBytes = includeAudio ? duration * 200_000 : 0
        let total = videoBytes + audioBytes
        guard total.isFinite, total > 0 else { return nil }
        return total >= Double(Int64.max) ? Int64.max : Int64(total.rounded(.up))
    }

    static func parseFrameRate(_ text: String?) -> Double? {
        guard let text, !text.isEmpty else { return nil }
        let parts = text.split(separator: "/")
        if parts.count == 2, let num = Double(parts[0]), let den = Double(parts[1]), num > 0, den > 0 {
            return num / den
        }
        if let value = Double(text), value > 0 { return value }
        return nil
    }

    static func parseDuration(stream: [String: Any], format: [String: Any], fps: Double) -> Double? {
        func numeric(_ value: Any?) -> Double? {
            if let number = value as? Double, number.isFinite, number > 0 { return number }
            if let text = value as? String, let number = Double(text), number.isFinite, number > 0 { return number }
            return nil
        }
        if let duration = numeric(stream["duration"]) ?? numeric(format["duration"]) { return duration }
        if let tags = stream["tags"] as? [String: Any],
           let text = (tags["DURATION"] ?? tags["duration"]) as? String,
           let parsed = parseTimestampDuration(text) {
            return parsed
        }
        if let frames = numeric(stream["nb_frames"]), fps > 0 { return frames / fps }
        return nil
    }

    /// Parses Matroska/WebM tag durations like `00:44:10.900000000`.
    private static func parseTimestampDuration(_ text: String) -> Double? {
        let parts = text.split(separator: ":")
        guard parts.count == 3,
              let hours = Double(parts[0]),
              let minutes = Double(parts[1]),
              let seconds = Double(parts[2]) else { return nil }
        let total = hours * 3600 + minutes * 60 + seconds
        return total.isFinite && total > 0 ? total : nil
    }

    /// True when the source stream has more than 8 bits per channel.
    static func isHighBitDepth(stream: [String: Any]?) -> Bool {
        if let raw = stream?["bits_per_raw_sample"] as? String, let bits = Int(raw), bits > 8 { return true }
        if let bits = stream?["bits_per_raw_sample"] as? Int, bits > 8 { return true }
        guard let pixelFormat = stream?["pix_fmt"] as? String else { return false }
        let markers = ["10le", "10be", "12le", "12be", "14le", "14be", "16le", "16be", "p010", "p210", "p410", "rgb48", "bgr48", "rgba64", "bgra64"]
        return markers.contains { pixelFormat.contains($0) }
    }

    private static let readablePrimaries: Set<String> = ["bt709", "bt470bg", "smpte170m", "bt2020", "smpte431", "smpte432"]
    private static let readableTransfers: Set<String> = [
        "bt709", "smpte170m", "smpte240m", "linear", "iec61966-2-1", "bt2020-10", "bt2020-12",
        "smpte2084", "smpte428", "arib-std-b67"
    ]
    private static let readableMatrices: Set<String> = ["bt709", "smpte170m", "smpte240m", "bt2020nc"]

    /// AVFoundation-readable colour tags from an arbitrary YUV stream,
    /// without assuming WebM's BT.601 fallback for untagged files.
    static func readableColour(_ stream: [String: Any]?) -> (primaries: String?, transfer: String?, matrix: String?, range: String) {
        let primaries = (stream?["color_primaries"] as? String).flatMap { readablePrimaries.contains($0) ? $0 : nil }
        let transfer = (stream?["color_transfer"] as? String).flatMap { readableTransfers.contains($0) ? $0 : nil }
        let rawMatrix = stream?["color_space"] as? String
        let matrix: String?
        if rawMatrix == "bt470bg" {
            matrix = "smpte170m"
        } else {
            matrix = rawMatrix.flatMap { readableMatrices.contains($0) ? $0 : nil }
        }
        let range = (stream?["color_range"] as? String) == "pc" ? "pc" : "tv"
        return (primaries, transfer, matrix, range)
    }

    /// What a WebM's YUV holds, in ffmpeg's names. The tags ffprobe reports
    /// are kept where AVFoundation reads them (the codes CoreVideo's
    /// `CVYCbCrMatrixGetStringForIntegerCodePoint` and friends know).
    /// Anything else is taken to be a web sticker: sRGB colours (BT.709
    /// primaries and transfer) made into limited range YUV with the BT.601
    /// matrix, the way ffmpeg and browsers convert untagged RGB. VP9's own
    /// BT.601 flag, `bt470bg` to ffprobe, is that matrix too, and
    /// AVFoundation only reads it as `smpte170m`.
    static func webColour(_ stream: [String: Any]?) -> (primaries: String, transfer: String, matrix: String, range: String) {
        let colour = readableColour(stream)
        return (
            colour.primaries ?? "bt709",
            colour.transfer ?? "bt709",
            colour.matrix ?? "smpte170m",
            colour.range
        )
    }

    /// ffmpeg pixel formats with an alpha channel. Palettes (`pal8`) count:
    /// a PNG's palette can hold transparency.
    static func hasAlphaChannel(_ pixelFormat: String) -> Bool {
        ["yuva", "gbrap", "ya", "argb", "rgba", "abgr", "bgra", "pal8"].contains { pixelFormat.hasPrefix($0) }
    }

    /// ffmpeg pixel formats that hold RGB (or grey) rather than YUV.
    static func isRGB(_ pixelFormat: String) -> Bool {
        ["rgb", "bgr", "argb", "abgr", "0rgb", "0bgr", "gbr", "pal", "gray", "ya", "mono", "x2rgb", "x2bgr"].contains { pixelFormat.hasPrefix($0) }
    }
}
