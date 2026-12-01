import Foundation
import ImageIO
import TandemCore
import TandemMedia

/// Files a render draws from beside the clips' movies and sounds: LUTs (on
/// a file's look or a clip) and still images. A movie or sound that can't
/// be opened warns ("Couldn't open"), but these were drawn frame by frame
/// and quietly left out when missing: the picture came out ungraded or
/// without the still, in the viewer and every export, with nothing said.
public enum UnreadableInputs {
    /// One line per LUT or still the project draws that can't be read, in
    /// the shape `RenderWarnings.relevant` scopes: a still or a clip's LUT
    /// names its clip, a look's LUT names its file.
    public static func warnings(in project: Project, folder: ProjectFolder, format: String? = nil) -> [String] {
        var lines: [String] = []
        let clips = project.videoTracks.filter { !$0.hidden }.flatMap { track in
            track.clips.filter { $0.enabled && !$0.isHidden(inFormat: format) && !track.isSwitchedOffRedaction($0) }
        }
        let media = Dictionary(project.media.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var looked = Set<String>()
        for clip in clips {
            for path in unreadableLUTs(clip.video?.effects ?? [], folder: folder) {
                lines.append("Couldn't read the LUT \(path) on clip \(clip.id), so it plays ungraded.")
            }
            guard let id = clip.mediaID, let item = media[id] else { continue }
            if looked.insert(id).inserted {
                for path in unreadableLUTs(item.look, folder: folder) {
                    lines.append("Couldn't read the LUT \(path) in the look of \(item.path), so its clips play ungraded.")
                }
            }
            if item.kind == .image, !canRead(image: folder.url(for: item)) {
                lines.append("Couldn't open \(item.path) for clip \(clip.id), so it's left out.")
            }
        }
        return lines
    }

    /// The paths of the enabled LUT effects in `effects` that can't be
    /// read, as the effect names them.
    public static func unreadableLUTs(_ effects: [Effect], folder: ProjectFolder) -> [String] {
        effects.compactMap { effect in
            guard effect.enabled, effect.type == "lut", case .string(let path)? = effect.params["path"], !path.isEmpty else { return nil }
            return LUTCache.shared.lut(at: folder.url(forPath: path)) == nil ? path : nil
        }
    }

    static func canRead(image url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
        return CGImageSourceGetCount(source) > 0
    }
}
