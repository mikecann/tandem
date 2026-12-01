import CryptoKit
import Foundation

/// Analysis results on disk, one folder per result:
///
///     .tandem/cache/<kind>/<key>/
///       entry.json      what the result is (CacheManifest)
///       ...             the result files (a proxy, a transcript, thumbnails)
///
/// `key = sha256(fingerprint|kind|algorithmVersion|settings)`, so a renamed
/// file finds its results, and a new algorithm version or different
/// settings build new ones.
///
/// Writes are atomic: a job writes into a private `.tmp-` folder beside the
/// entries, then renames it into place with `entry.json` already inside. A
/// crash leaves only a temporary folder, which lookups never see and a later
/// cleanup removes. Entries are evicted least recently used first once the
/// cache passes its size limit.
public final class AnalysisCache: @unchecked Sendable {
    /// 50 GB: a 24 minute 4K take needs about 2 GB of proxy, matte and voice.
    public static let defaultSizeLimit: Int64 = 50 * 1024 * 1024 * 1024
    static let manifestName = "entry.json"
    static let temporaryPrefix = ".tmp-"
    static let lockFileName = ".lock"
    static let writerFileName = ".writer"
    private static let internalFileNames: Set<String> = [lockFileName, writerFileName]

    public let root: URL
    private let lock = NSLock()
    private var limit: Int64
    /// Bytes per committed entry ("<kind>/<key>"), loaded on first use.
    private var sizes: [String: Int64]?
    private var touched: [String: Date] = [:]
    private var writing: Set<URL> = []
    /// Open `flock` descriptors for active `.tmp-*` folders so other processes
    /// see live writes and dead processes' folders can be reclaimed right away.
    private var lockDescriptors: [URL: Int32] = [:]

    public init(root: URL, sizeLimit: Int64 = AnalysisCache.defaultSizeLimit) {
        self.root = root.standardizedFileURL
        self.limit = sizeLimit
    }

    public convenience init(folder: ProjectFolder, sizeLimit: Int64 = AnalysisCache.defaultSizeLimit) {
        self.init(root: folder.cacheFolder, sizeLimit: sizeLimit)
    }

    deinit {
        let fds = lock.withLock { () -> [Int32] in
            let open = Array(lockDescriptors.values)
            lockDescriptors.removeAll()
            return open
        }
        fds.forEach { close($0) }
    }

    /// Entries are evicted, least recently used first, once the total size
    /// passes this.
    public var sizeLimit: Int64 {
        get { lock.withLock { limit } }
        set { lock.withLock { limit = newValue } }
    }

    /// The cache key for one analysis of one file.
    public static func key(fingerprint: String, kind: AnalysisKind, algorithmVersion: Int, settings: String) -> String {
        let text = "\(fingerprint)|\(kind.rawValue)|\(algorithmVersion)|\(settings)"
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public func entryURL(kind: AnalysisKind, key: String) -> URL {
        root.appendingPathComponent(kind.rawValue, isDirectory: true).appendingPathComponent(key, isDirectory: true)
    }

    /// The entry's folder when a complete result exists. Counts as a use for
    /// eviction.
    public func lookup(kind: AnalysisKind, key: String) -> URL? {
        let url = entryURL(kind: kind, key: key)
        guard FileManager.default.fileExists(atPath: url.appendingPathComponent(Self.manifestName).path) else { return nil }
        markUsed(url, id: "\(kind.rawValue)/\(key)")
        return url
    }

    public func contains(kind: AnalysisKind, key: String) -> Bool {
        FileManager.default.fileExists(atPath: entryURL(kind: kind, key: key).appendingPathComponent(Self.manifestName).path)
    }

    public func manifest(kind: AnalysisKind, key: String) -> CacheManifest? {
        let url = entryURL(kind: kind, key: key).appendingPathComponent(Self.manifestName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? CacheManifest.decoder.decode(CacheManifest.self, from: data)
    }

    /// The committed entries of one kind and what each holds.
    public func manifests(kind: AnalysisKind) -> [CacheManifest] {
        let parent = root.appendingPathComponent(kind.rawValue, isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: parent.path) else { return [] }
        return names.filter { !$0.hasPrefix(".") && !$0.hasPrefix(Self.temporaryPrefix) }.compactMap { manifest(kind: kind, key: $0) }
    }

    // MARK: - Writing

    /// A private folder to write one result into, committed or discarded
    /// when the job ends.
    public struct Pending: Sendable {
        public let kind: AnalysisKind
        public let key: String
        /// Write result files here.
        public let folder: URL
    }

    public func begin(kind: AnalysisKind, key: String) throws -> Pending {
        let parent = root.appendingPathComponent(kind.rawValue, isDirectory: true)
        let folder = parent.appendingPathComponent("\(Self.temporaryPrefix)\(key.prefix(16))-\(UUID().uuidString)", isDirectory: true)
        lock.withLock { _ = writing.insert(folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if let fd = Self.acquireLock(in: folder) {
                lock.withLock { lockDescriptors[folder] = fd }
            }
        } catch {
            releaseTracking(for: folder)
            throw error
        }
        return Pending(kind: kind, key: key, folder: folder)
    }

    /// Moves a finished result into place and returns its folder. If another
    /// job committed the same key first, that result is kept and this one
    /// thrown away.
    @discardableResult
    public func commit(_ pending: Pending, fingerprint: String, algorithmVersion: Int, settings: String, source: String) throws -> URL {
        defer { releaseTracking(for: pending.folder) }
        let files = try Self.files(in: pending.folder)
        let bytes = files.reduce(Int64(0)) { $0 + $1.size }
        let manifest = CacheManifest(
            kind: pending.kind, key: pending.key, fingerprint: fingerprint, algorithmVersion: algorithmVersion,
            settings: settings, source: source, created: Date(), bytes: bytes, files: files.map(\.name).sorted()
        )
        try CacheManifest.encoder.encode(manifest).write(to: pending.folder.appendingPathComponent(Self.manifestName))

        // Keep `.lock` on disk through `rename` so a concurrent sweeper still
        // sees the held flock while the folder has a `.tmp-` name.
        let destination = entryURL(kind: pending.kind, key: pending.key)
        if Foundation.rename(pending.folder.path, destination.path) != 0 {
            let error = errno
            if contains(kind: pending.kind, key: pending.key) {
                try? FileManager.default.removeItem(at: pending.folder)
                return destination
            }
            if error == ENOTEMPTY || error == EEXIST {
                // A broken entry without a manifest: replace it.
                Self.delete(destination)
                if Foundation.rename(pending.folder.path, destination.path) != 0 {
                    throw MediaError.failed("Couldn't store the \(pending.kind.rawValue) result (\(String(cString: strerror(errno))))")
                }
            } else {
                throw MediaError.failed("Couldn't store the \(pending.kind.rawValue) result (\(String(cString: strerror(error))))")
            }
        }
        // Now that the directory is committed (no longer `.tmp-`), remove the
        // internal lock and writer tracking files before closing the lock fd.
        for internalName in Self.internalFileNames {
            try? FileManager.default.removeItem(at: destination.appendingPathComponent(internalName))
        }
        lock.withLock {
            sizes?["\(pending.kind.rawValue)/\(pending.key)"] = bytes + Int64(manifestSize(destination))
        }
        evictIfNeeded(keeping: ["\(pending.kind.rawValue)/\(pending.key)"])
        return destination
    }

    public func discard(_ pending: Pending) {
        try? FileManager.default.removeItem(at: pending.folder)
        releaseTracking(for: pending.folder)
    }

    private func releaseTracking(for folder: URL) {
        let fd = lock.withLock { () -> Int32? in
            _ = writing.remove(folder)
            return lockDescriptors.removeValue(forKey: folder)
        }
        if let fd { close(fd) }
    }

    public func remove(kind: AnalysisKind, key: String) {
        Self.delete(entryURL(kind: kind, key: key))
        lock.withLock { _ = sizes?.removeValue(forKey: "\(kind.rawValue)/\(key)") }
    }

    /// Renames an entry out of the way before deleting it, so a lookup never
    /// sees a manifest whose files are half gone.
    static func delete(_ entry: URL) {
        let doomed = entry.deletingLastPathComponent().appendingPathComponent("\(temporaryPrefix)evicted-\(UUID().uuidString)", isDirectory: true)
        if Foundation.rename(entry.path, doomed.path) == 0 {
            try? FileManager.default.removeItem(at: doomed)
        } else {
            try? FileManager.default.removeItem(at: entry)
        }
    }

    // MARK: - Size and eviction

    /// Total bytes of committed entries.
    public var totalSize: Int64 {
        lock.withLock { loadSizes().values.reduce(0, +) }
    }

    /// Removes least recently used entries until the cache fits its limit.
    /// Returns the removed entries as "<kind>/<key>".
    @discardableResult
    public func evictIfNeeded(keeping: Set<String> = []) -> [String] {
        let (limit, total) = lock.withLock { (self.limit, loadSizes().values.reduce(0, +)) }
        guard total > limit else { return [] }
        var removed: [String] = []
        var remaining = total
        for entry in entriesByLastUse() where remaining > limit {
            guard !keeping.contains(entry.id) else { continue }
            Self.delete(entry.url)
            remaining -= entry.bytes
            removed.append(entry.id)
            lock.withLock { _ = sizes?.removeValue(forKey: entry.id) }
        }
        return removed
    }

    /// Deletes temporary folders left by crashed jobs, without touching any
    /// folder actively locked by a live job in this or another process, and
    /// without unlinking files while an orphaned subprocess is still writing.
    public func removeStaleTemporaryFolders(olderThan age: TimeInterval = 3600) {
        let active = lock.withLock { writing }
        let cutoff = Date().addingTimeInterval(-age)
        let currentPID = getpid()
        for kind in AnalysisKind.allCases {
            let parent = root.appendingPathComponent(kind.rawValue, isDirectory: true)
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: parent.path) else { continue }
            for name in names where name.hasPrefix(Self.temporaryPrefix) {
                let url = parent.appendingPathComponent(name, isDirectory: true)
                guard !active.contains(url) else { continue }
                let lockURL = url.appendingPathComponent(Self.lockFileName)
                if FileManager.default.fileExists(atPath: lockURL.path) {
                    let fd = open(lockURL.path, O_RDONLY | O_CLOEXEC)
                    if fd >= 0 {
                        defer { close(fd) }
                        // Another live writer holds the advisory lock: leave it alone.
                        if flock(fd, LOCK_EX | LOCK_NB) != 0 { continue }
                        if let owner = Self.readLockOwner(from: lockURL),
                           owner.pid != currentPID,
                           !Self.isProcessAlive(pid: owner.pid, startTime: owner.startTime) {
                            // The owning process is dead and no live writer holds the lock.
                            // Terminate any orphaned subprocess still writing into this folder
                            // before unlinking so it can't keep growing a hidden file.
                            if Self.stopOrphanedWriter(in: url, ownerIsDead: true) {
                                try? FileManager.default.removeItem(at: url)
                            }
                            continue
                        }
                        if Self.lastModified(url) < cutoff, Self.stopOrphanedWriter(in: url, ownerIsDead: false) {
                            try? FileManager.default.removeItem(at: url)
                        }
                        continue
                    }
                }
                // Legacy folder without a lock file: a long build in another process
                // keeps writing its file, so the newest date inside says whether
                // anyone is still at it.
                if Self.lastModified(url) < cutoff, Self.stopOrphanedWriter(in: url, ownerIsDead: false) {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    /// Records a child subprocess (such as ffmpeg) writing into a `.tmp-*`
    /// staging folder so a crash sweep can stop an orphan before unlinking
    /// files it still has open.
    public static func recordWriterProcess(_ pid: pid_t, in folder: URL) {
        guard pid > 0, folder.lastPathComponent.hasPrefix(temporaryPrefix) else { return }
        let start = processStartTime(pid: pid)
        let line = "\(pid) \(start?.sec ?? 0) \(start?.usec ?? 0)\n"
        try? line.write(to: folder.appendingPathComponent(writerFileName), atomically: true, encoding: .utf8)
    }

    /// Removes the recorded child subprocess entry once the subprocess exits.
    public static func clearWriterProcess(in folder: URL) {
        guard folder.lastPathComponent.hasPrefix(temporaryPrefix) else { return }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(writerFileName))
    }

    /// Returns true if no recorded writer subprocess is still running in
    /// `folder`. When `ownerIsDead` is true and the writer has a verified
    /// start time, terminates the orphaned subprocess and waits briefly for it
    /// to exit so unlinking the folder won't leave a growing unlinked inode.
    private static func stopOrphanedWriter(in folder: URL, ownerIsDead: Bool) -> Bool {
        let writerURL = folder.appendingPathComponent(writerFileName)
        guard let writer = readLockOwner(from: writerURL) else { return true }
        guard isProcessAlive(pid: writer.pid, startTime: writer.startTime) else { return true }
        guard ownerIsDead, writer.startTime != nil else { return false }
        _ = kill(writer.pid, SIGTERM)
        let termDeadline = Date().addingTimeInterval(0.5)
        while Date() < termDeadline {
            if !isProcessAlive(pid: writer.pid, startTime: writer.startTime) { return true }
            usleep(20_000)
        }
        _ = kill(writer.pid, SIGKILL)
        let killDeadline = Date().addingTimeInterval(0.5)
        while Date() < killDeadline {
            if !isProcessAlive(pid: writer.pid, startTime: writer.startTime) { return true }
            usleep(20_000)
        }
        return !isProcessAlive(pid: writer.pid, startTime: writer.startTime)
    }

    /// Creates and locks `.lock` inside `folder`, recording this process's PID
    /// and start time so a later sweep can distinguish a crashed process from
    /// an active one even if the PID is later reused.
    private static func acquireLock(in folder: URL) -> Int32? {
        let lockURL = folder.appendingPathComponent(lockFileName)
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return nil
        }
        let pid = getpid()
        let start = processStartTime(pid: pid)
        let line = "\(pid) \(start?.sec ?? 0) \(start?.usec ?? 0)\n"
        _ = ftruncate(fd, 0)
        _ = lseek(fd, 0, SEEK_SET)
        let bytes = Array(line.utf8)
        _ = bytes.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return 0 }
            return write(fd, base, ptr.count)
        }
        return fd
    }

    private struct LockOwner {
        var pid: pid_t
        var startTime: (sec: Int, usec: Int32)?
    }

    private static func readLockOwner(from url: URL) -> LockOwner? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let parts = text.split(whereSeparator: \.isWhitespace)
        guard let first = parts.first, let pid = pid_t(first), pid > 0 else { return nil }
        if parts.count >= 3, let sec = Int(parts[1]), let usec = Int32(parts[2]), sec > 0 {
            return LockOwner(pid: pid, startTime: (sec, usec))
        }
        return LockOwner(pid: pid, startTime: nil)
    }

    private static func processStartTime(pid: pid_t) -> (sec: Int, usec: Int32)? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_starttime
        return (start.tv_sec, start.tv_usec)
    }

    private static func isProcessAlive(pid: pid_t, startTime: (sec: Int, usec: Int32)?) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) != 0 && errno == ESRCH { return false }
        if let startTime, let current = processStartTime(pid: pid),
           current.sec != startTime.sec || current.usec != startTime.usec {
            return false
        }
        return true
    }

    struct EntryInfo {
        var id: String
        var url: URL
        var bytes: Int64
        var lastUse: Date
    }

    /// Committed entries, least recently used first.
    func entriesByLastUse() -> [EntryInfo] {
        var entries: [EntryInfo] = []
        for kind in AnalysisKind.allCases {
            let parent = root.appendingPathComponent(kind.rawValue, isDirectory: true)
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: parent.path) else { continue }
            for name in names where !name.hasPrefix(".") {
                let url = parent.appendingPathComponent(name, isDirectory: true)
                let id = "\(kind.rawValue)/\(name)"
                let bytes = lock.withLock { sizes?[id] } ?? Self.folderSize(url)
                let lastUse = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                entries.append(EntryInfo(id: id, url: url, bytes: bytes, lastUse: lastUse))
            }
        }
        return entries.sorted { $0.lastUse == $1.lastUse ? $0.id < $1.id : $0.lastUse < $1.lastUse }
    }

    /// Call with the lock held.
    private func loadSizes() -> [String: Int64] {
        if let sizes { return sizes }
        var loaded: [String: Int64] = [:]
        for kind in AnalysisKind.allCases {
            let parent = root.appendingPathComponent(kind.rawValue, isDirectory: true)
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: parent.path) else { continue }
            for name in names where !name.hasPrefix(".") {
                loaded["\(kind.rawValue)/\(name)"] = Self.folderSize(parent.appendingPathComponent(name, isDirectory: true))
            }
        }
        sizes = loaded
        return loaded
    }

    /// Bumps the entry's folder date, which eviction reads as its last use.
    /// At most once a minute per entry, to keep lookups cheap.
    private func markUsed(_ url: URL, id: String) {
        let now = Date()
        let due = lock.withLock { () -> Bool in
            if let last = touched[id], now.timeIntervalSince(last) < 60 { return false }
            touched[id] = now
            return true
        }
        if due { try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: url.path) }
    }

    private func manifestSize(_ folder: URL) -> Int {
        (try? folder.appendingPathComponent(Self.manifestName).resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
    }

    static func files(in folder: URL) throws -> [(name: String, size: Int64)] {
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return [] }
        var files: [(String, Int64)] = []
        let base = folder.standardizedFileURL.path + "/"
        for case let url as URL in enumerator {
            guard !internalFileNames.contains(url.lastPathComponent) else { continue }
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true else { continue }
            let path = url.standardizedFileURL.path
            files.append((path.hasPrefix(base) ? String(path.dropFirst(base.count)) : url.lastPathComponent, Int64(values.fileSize ?? 0)))
        }
        return files
    }

    /// The newest modification date of a folder or any result file in it.
    static func lastModified(_ folder: URL) -> Date {
        let key = URLResourceKey.contentModificationDateKey
        var newest = (try? folder.resourceValues(forKeys: [key]))?.contentModificationDate ?? .distantPast
        if let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [key]) {
            for case let url as URL in enumerator {
                guard !internalFileNames.contains(url.lastPathComponent) else { continue }
                if let date = (try? url.resourceValues(forKeys: [key]))?.contentModificationDate, date > newest { newest = date }
            }
        }
        return newest
    }

    static func folderSize(_ folder: URL) -> Int64 {
        ((try? files(in: folder)) ?? []).reduce(0) { $0 + $1.size }
    }
}

/// What a cache entry holds, written as `entry.json` in its folder.
public struct CacheManifest: Codable, Equatable, Sendable {
    public var kind: AnalysisKind
    public var key: String
    public var fingerprint: String
    public var algorithmVersion: Int
    /// The settings the result was made with, as canonical JSON.
    public var settings: String
    /// The file's path when the result was made, for people reading the cache.
    public var source: String
    public var created: Date
    /// Bytes of the result files.
    public var bytes: Int64
    public var files: [String]

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
