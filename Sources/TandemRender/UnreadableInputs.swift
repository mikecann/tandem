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
    public struct Problem: Equatable, Sendable {
        public enum Kind: Sendable { case lut, still }
        public var kind: Kind
        /// In the shape `RenderWarnings.relevant` scopes: a still or a
        /// clip's LUT names its clip, a look's LUT names its file.
        public var message: String
        /// The clip or media it's about.
        public var objectID: String
        /// The LUT or still, as the project names it.
        public var path: String
    }

    /// One line per LUT or still the timeline draws that can't be read.
    public static func warnings(in project: Project, folder: ProjectFolder, format: String? = nil) -> [String] {
        problems(in: project, folder: folder, format: format).map(\.message)
    }

    /// The LUTs and stills the timeline draws that can't be read: on
    /// enabled clips of visible video tracks, each file looked at once.
    public static func problems(in project: Project, folder: ProjectFolder, format: String? = nil) -> [Problem] {
        var found: [Problem] = []
        let clips = project.videoTracks.filter { !$0.hidden }.flatMap { track in
            track.clips.filter { $0.enabled && !$0.isHidden(inFormat: format) && !track.isSwitchedOffRedaction($0) }
        }
        let media = Dictionary(project.media.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var looked = Set<String>()
        var stills: [String: Bool] = [:]
        for clip in clips {
            for path in unreadableLUTs(clip.video?.effects ?? [], folder: folder) {
                found.append(Problem(kind: .lut, message: "Couldn't read the LUT \(path) on clip \(clip.id), so it plays ungraded.", objectID: clip.id, path: path))
            }
            guard let id = clip.mediaID, let item = media[id] else { continue }
            if looked.insert(id).inserted {
                for path in unreadableLUTs(item.look, folder: folder) {
                    found.append(Problem(kind: .lut, message: "Couldn't read the LUT \(path) in the look of \(item.path), so its clips play ungraded.", objectID: item.id, path: path))
                }
            }
            guard item.kind == .image else { continue }
            let readable = stills[id] ?? canRead(image: folder.url(for: item))
            stills[id] = readable
            if !readable {
                found.append(Problem(kind: .still, message: "Couldn't open \(item.path) for clip \(clip.id), so it's left out.", objectID: clip.id, path: item.path))
            }
        }
        return found
    }

    /// The paths of the LUT effects in `effects` that would grade the
    /// picture but can't be read, as the effects name them.
    public static func unreadableLUTs(_ effects: [Effect], folder: ProjectFolder) -> [String] {
        effects.compactMap { effect in
            guard effect.enabled, effect.type == "lut", case .string(let path)? = effect.params["path"], !path.isEmpty else { return nil }
            // At no strength the effect leaves the picture alone anyway.
            if case .number(let intensity)? = effect.params["intensity"], intensity <= 0 { return nil }
            return LUTCache.shared.lut(at: folder.url(forPath: path)) == nil ? path : nil
        }
    }

    /// Whether the compositor can make a picture of it (`ImageCache`).
    static func canRead(image url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 else { return false }
        return CGImageSourceCreateImageAtIndex(source, 0, nil) != nil
    }
}
