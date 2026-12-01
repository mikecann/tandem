import Foundation
import TandemCore
import TandemMedia

/// Renames a project: Rename on the project list.
///
/// The file and the name Tandem shows both change. So do the files beside
/// it in `.tandem/` that go by the file's name (the agent edits waiting for
/// review, the undo history, the journal, the backups and the list's icon),
/// and its claims list (`<name>.claims.json`) beside it, so the project
/// keeps everything it had. Its media, cache and exports
/// don't change.
public enum ProjectRenamer {
    /// Renames the project at `url` to `name` and returns its new file.
    @discardableResult
    public static func rename(_ url: URL, to name: String) throws -> URL {
        let url = url.standardizedFileURL
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = problem(with: name) { throw ServiceError(.badRequest, problem) }
        let old = url.deletingPathExtension().lastPathComponent
        let target = url.deletingLastPathComponent().appendingPathComponent("\(name).\(ProjectFile.fileExtension)")
        let fileManager = FileManager.default
        let onlyCase = target.path.lowercased() == url.path.lowercased()
        if !onlyCase && fileManager.fileExists(atPath: target.path) {
            throw ServiceError(.badRequest, "There's already a project called \(name) in that folder.")
        }
        // A project that isn't there fails as loading it would, before any
        // lock file is made for it.
        if !fileManager.fileExists(atPath: url.path) { _ = try ProjectFile.load(from: url) }
        // Its lock and the new name's, held while it moves so nothing opens
        // either meanwhile, then given up with their files.
        let own = try lock(url, named: old)
        defer { own.release() }
        let theirs = try onlyCase ? nil : lock(target, named: name)
        defer { theirs?.release() }
        var (project, revision) = try ProjectFile.load(from: url)

        if target.path != url.path {
            try move(url, to: target)
            let companions: [(URL) -> URL] = [ProjectFile.journalURL(for:), ProjectFile.undoHistoryURL(for:), ProjectFile.reviewURL(for:), ProjectFile.historyURL(for:), iconURL(for:), ProjectFile.claimsURL(for:)]
            for companion in companions {
                let from = companion(url)
                let to = companion(target)
                // Whatever an older file of the new name left behind isn't
                // this project's.
                if !onlyCase { try? fileManager.removeItem(at: to) }
                if fileManager.fileExists(atPath: from.path) { try? move(from, to: to) }
            }
            for backup in ProjectFile.backups(of: url) {
                let stamp = backup.deletingPathExtension().lastPathComponent.dropFirst(old.count)
                try? move(backup, to: backup.deletingLastPathComponent().appendingPathComponent("\(name)\(stamp).\(ProjectFile.fileExtension)"))
            }
        }
        if project.name != name {
            project.name = name
            try ProjectFile.save(project, revision: revision, to: target)
        }
        return target
    }

    /// Takes the lock on the project at `url` for the rename. That fails
    /// when any process has it open, this one included: `liveLock` leaves
    /// out our own, but the app's project list can offer Rename for a
    /// project the app has open (its windows minimised), and renaming that
    /// moved the file out from under the open session and deleted its lock.
    private static func lock(_ url: URL, named old: String) throws -> LockHandle {
        let lockURL = ProjectSession.lockURL(for: url)
        try FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        // A lock file swapped out between open and flock (its owner just
        // closed) is tried again, as opening does.
        for _ in 0..<5 {
            switch try LockHandle.acquire(lockURL, lock: ProjectSession.Lock(pid: getpid(), owner: .cli, started: Date())) {
            case .acquired(let handle):
                return handle
            case .replaced:
                continue
            case .held:
                let owner = ProjectSession.readLock(for: url)?.owner == .cli ? "another tandem command" : "the Tandem app"
                throw ServiceError(.locked, "\(old) is open in \(owner), so it can't be renamed now. Close it there first.")
            }
        }
        throw ServiceError(.locked, "\(old) is being opened or closed somewhere, so it can't be renamed now. Try again.")
    }

    /// Why `name` can't be a project's name, or nil when it can.
    public static func problem(with name: String) -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return "Give it a name." }
        if name.contains("/") || name.contains(":") { return "A name can't have / or : in it." }
        if name.hasPrefix(".") { return "A name can't start with a full stop: the file would be hidden." }
        if name.count > 120 { return "That name's too long for a file." }
        return nil
    }

    /// The project list's icon for a project file (the app keeps it there).
    static func iconURL(for projectURL: URL) -> URL {
        ProjectFile.supportFolder(for: projectURL).appendingPathComponent("\(projectURL.deletingPathExtension().lastPathComponent).icon.png")
    }

    /// A move that also changes only a name's case, which the disk sees as
    /// the same name.
    private static func move(_ from: URL, to: URL) throws {
        let fileManager = FileManager.default
        guard from.path.lowercased() == to.path.lowercased() else {
            try fileManager.moveItem(at: from, to: to)
            return
        }
        let step = from.deletingLastPathComponent().appendingPathComponent(".renaming-\(UUID().uuidString)")
        try fileManager.moveItem(at: from, to: step)
        try fileManager.moveItem(at: step, to: to)
    }
}
