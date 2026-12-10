import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct StoredTask: Codable, Sendable {
    let id: DownloadID
    var ordinal: UInt64
    let alias: String
    let selection: MediaSelection // Digested identities only; original selection stays in RuntimeInput.
    let options: SiteOptions
    var identity: String?
    var source: MediaSource?
    var effectiveOptions: SiteOptions?
    var state: DownloadState
    var attemptID: UUID
    let createdAt: Date
    var updatedAt: Date
    var journal: [DownloadedFile]?
    /// Parts saved so far, each committed on its own (2026-12-05). Absent in older manifests, which read as none.
    var parts: [StoredPart]? = nil
    /// Number of parts in the latest resolution; absent until resolved and in older manifests.
    var partTotal: Int? = nil
    /// Surviving files of a task that completed before per-file saving (no part records) and is being retried:
    /// they stay exportable if the retry fails. Cleared on completion and when the files are deleted.
    var legacyFiles: [DownloadedFile]? = nil
    var partSummary: DownloadParts? {
        let saved = parts ?? []
        let partFiles = saved.flatMap(\.files)
        let extra = (legacyFiles ?? []).filter { file in !partFiles.contains(file) }
        guard !saved.isEmpty || partTotal != nil || !extra.isEmpty else { return nil }
        return DownloadParts(completed: saved.count, total: partTotal, files: partFiles + extra)
    }
    /// Files the task owns besides its current result (the state's files and `partSummary`): parts of an earlier
    /// version that a retry no longer reuses, or outputs of an earlier generation. They stay exportable and are
    /// removed by `deleteFiles` together with the rest, so the UI must show them (2026-12-09).
    func retainedFiles(_ owner: Ownership?) -> [DownloadedFile]? {
        guard let owner, !owner.deleting else { return nil }
        let shown = Set(state.files + (partSummary?.files ?? []))
        let extra = owner.files.filter { !shown.contains($0) }
        return extra.isEmpty ? nil : extra
    }
    func snapshot(revision: UInt64, title: String?, owner: Ownership?) -> DownloadSnapshot {
        DownloadSnapshot(id: id, source: source, title: title ?? DownloadSnapshot.genericTitle, state: state, attemptID: attemptID,
                         revision: revision, createdAt: createdAt, updatedAt: updatedAt, effectiveOptions: effectiveOptions,
                         parts: partSummary, retainedFiles: retainedFiles(owner),
                         pendingRollback: state.terminal ? (journal?.count ?? 0) : 0)
    }
    func record(owner: Ownership?) -> DownloadRecord {
        DownloadRecord(id: id, source: source, state: state, attemptID: attemptID, effectiveOptions: effectiveOptions,
                       createdAt: createdAt, updatedAt: updatedAt, parts: partSummary, retainedFiles: retainedFiles(owner))
    }
}
/// One saved part of a task: its files are published under `outputs/<task>/<part folder>/` and listed in the task's
/// ownership. `key` is a digest of item, variant, effective options and component (no link, title or site ID in clear).
/// `version` (2026-12-09) is a digest of the resource the part was downloaded from (request address without fragment,
/// variant format and the size the site stated, Ugoira frame list): a retry reuses the part only while the new resolution
/// gives the same version. Parts saved before it have no version and are downloaded again.
struct StoredPart: Codable, Sendable, Equatable {
    let key: String
    let files: [DownloadedFile]
    var version: String? = nil
}
struct Ownership: Codable, Sendable {
    var files: [DownloadedFile]
    var deleting: Bool
}
struct MediaManifest: Codable, Sendable {
    var schemaVersion = 1
    var revision: UInt64 = 0
    var nextOrdinal: UInt64 = 0
    var tasks: [StoredTask] = []
    var ownership: [String: Ownership] = [:]

    /// Ownership keys (task IDs) whose records contradict each other: an ownership key that is not a task ID or lists
    /// a file stored under another task, a file claimed by several tasks, a pending journal that names files of
    /// another task or already committed files, or a task whose state, parts or kept files are not in its own
    /// ownership. JSON decoding cannot see this; recovery skips destructive steps for these tasks and deleteFiles
    /// refuses them, so a damaged manifest never makes the module remove a file it cannot prove the task owns.
    func ownershipConflicts() -> Set<String> {
        var conflicts: Set<String> = []
        var claimsByPath: [String: Set<String>] = [:], claimsByID: [UUID: Set<String>] = [:]
        for (key, owner) in ownership {
            if UUID(uuidString: key) == nil { conflicts.insert(key) }
            for file in owner.files {
                if Self.taskFolder(file) != key { conflicts.insert(key) }
                claimsByPath[file.relativePath, default: []].insert(key)
                claimsByID[file.id, default: []].insert(key)
            }
        }
        for owners in Array(claimsByPath.values) + Array(claimsByID.values) where owners.count > 1 { conflicts.formUnion(owners) }
        let committed = Set(ownership.values.flatMap { $0.files.map(\.relativePath) })
        for task in tasks {
            let key = task.id.rawValue.uuidString
            for file in task.journal ?? [] where Self.taskFolder(file) != key || committed.contains(file.relativePath) {
                conflicts.insert(key)
            }
            let owned = Set(ownership[key]?.files ?? [])
            let referenced = task.state.files + (task.parts ?? []).flatMap(\.files) + (task.legacyFiles ?? [])
            if referenced.contains(where: { !owned.contains($0) }) { conflicts.insert(key) }
        }
        return conflicts
    }
    /// The `<task>` component of `outputs/<task>/<part folder>/<file>`; nil for any other layout.
    static func taskFolder(_ file: DownloadedFile) -> String? {
        let parts = file.relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "outputs" else { return nil }
        return String(parts[1])
    }
}

protocol ManifestStore: Sendable {
    func load() throws -> MediaManifest
    func save(_ manifest: MediaManifest) throws
}
protocol MediaFiles: Sendable {
    func staging(_ id: DownloadID, attempt: UUID) throws -> URL
    func cleanup(_ id: DownloadID, attempt: UUID) throws
    func inspect(_ url: URL, response: WireResponse, variant: MediaVariant, policy: DownloadPolicy) throws -> Int64
    func checkSpace(_ required: Int64) throws
    func publish(_ staging: URL, files: [DownloadedFile]) throws
    func locate(_ file: DownloadedFile) throws -> URL
    func remove(_ file: DownloadedFile) throws -> Bool
    /// Startup only, while nothing runs: removes attempt folders left in Caches by an earlier run.
    func sweepStaging()
}

/// Serial calls from DownloadManager; an atomic complete manifest is the transaction boundary.
final class DiskManifestStore: ManifestStore, @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL
    init(root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        url = root.appendingPathComponent("manifest.json")
    }
    func load() throws -> MediaManifest {
        try lock.withLock {
            guard FileManager.default.fileExists(atPath: url.path) else { return MediaManifest() }
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .fileSizeKey])
            guard values.isSymbolicLink != true, (values.fileSize ?? 0) <= 16_777_216 else { throw MediaError.storageUnavailable }
            let manifest = try JSONDecoder().decode(MediaManifest.self, from: Data(contentsOf: url))
            guard manifest.schemaVersion == 1, manifest.tasks.count <= 10_000,
                  Set(manifest.tasks.map(\.id)).count == manifest.tasks.count else { throw MediaError.storageUnavailable }
            return manifest
        }
    }
    func save(_ manifest: MediaManifest) throws {
        try lock.withLock {
            let data = try JSONEncoder().encode(manifest)
            guard data.count <= 16_777_216 else { throw MediaError.resourceLimitExceeded }
            try data.write(to: url, options: .atomic)
        }
    }
}

struct SandboxFiles: MediaFiles {
    let root: URL
    let cache: URL
    init(root: URL, cache: URL) throws {
        self.root = root.resolvingSymlinksInPath().standardizedFileURL
        self.cache = cache.resolvingSymlinksInPath().standardizedFileURL
        for url in [self.root, self.cache, self.root.appendingPathComponent("outputs")] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Self.noLinks(url)
        }
        let a = try FileManager.default.attributesOfFileSystem(forPath: self.root.path)[.systemNumber] as? NSNumber
        let b = try FileManager.default.attributesOfFileSystem(forPath: self.cache.path)[.systemNumber] as? NSNumber
        guard let a, let b, a == b else { throw MediaError.storageUnavailable }
    }
    static func noLinks(_ url: URL) throws {
        // Inspect the lexical path: standardization must not hide a link before we examine it.
        var cursor = url
        while cursor.path != "/", !cursor.path.isEmpty {
            if let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: cursor.path),
               !isSystemAlias(path: cursor.path, destination: destination) { throw MediaError.storageUnavailable }
            let parent = cursor.deletingLastPathComponent()
            if parent == cursor { break }; cursor = parent
        }
    }
    static func isSystemAlias(path: String, destination: String) -> Bool {
        #if canImport(Darwin)
        // Foundation may remove /private during path standardization, exposing these OS-owned aliases.
        // Trust only the exact system path AND exact destination, never a matching name inside our sandbox.
        switch path {
        case "/var": return destination == "private/var" || destination == "/private/var"
        case "/tmp": return destination == "private/tmp" || destination == "/private/tmp"
        default: return false
        }
        #else
        return false
        #endif
    }
    func staging(_ id: DownloadID, attempt: UUID) throws -> URL {
        let path = cache.appendingPathComponent(id.rawValue.uuidString + "-" + attempt.uuidString, isDirectory: true)
        try Self.noLinks(path)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        return path
    }
    func cleanup(_ id: DownloadID, attempt: UUID) throws {
        let path = cache.appendingPathComponent(id.rawValue.uuidString + "-" + attempt.uuidString, isDirectory: true)
        try Self.noLinks(path)
        if FileManager.default.fileExists(atPath: path.path) { try FileManager.default.removeItem(at: path) }
    }
    func checkSpace(_ required: Int64) throws {
        #if os(iOS)
        // What the system can free for a user-requested download (purgeable space included); the raw free size
        // undercounts on iOS.
        if let important = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage, important > 0 {
            guard important >= required else { throw MediaError.storageFull }
            return
        }
        #endif
        let attributes = try FileManager.default.attributesOfFileSystem(forPath: root.path)
        guard let free = attributes[.systemFreeSize] as? NSNumber, free.int64Value >= required else { throw MediaError.storageFull }
    }
    func inspect(_ url: URL, response: WireResponse, variant: MediaVariant, policy: DownloadPolicy) throws -> Int64 {
        try Self.noLinks(url)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0, size <= policy.maxFileBytes else { throw MediaError.resourceLimitExceeded }
        if let length = response.header("content-length").flatMap(Int64.init), length != size { throw MediaError.integrityMismatch }
        guard let format = MediaFormat.from(response.header("content-type")), format.ext == variant.fileExtension else {
            throw MediaError.unsupportedFormat
        }
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        guard format.matches(try handle.read(upToCount: 64) ?? Data()) else { throw MediaError.integrityMismatch }
        // A matching signature does not prove the file is whole: truncated containers are refused (review P2-11).
        guard try format.isStructurallyComplete(url, size: size) else { throw MediaError.integrityMismatch }
        return size
    }
    /// Attempt folders are named `<task>-<attempt>` (two UUIDs). One left behind (a cleanup that failed, a crash)
    /// has no other record; at startup nothing runs, so every such folder is removed. Other entries are left alone.
    func sweepStaging() {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: cache.path) else { return }
        for name in names where Self.isAttemptFolder(name) {
            let path = cache.appendingPathComponent(name, isDirectory: true)
            guard (try? Self.noLinks(path)) != nil else { continue }
            try? FileManager.default.removeItem(at: path)
        }
    }
    static func isAttemptFolder(_ name: String) -> Bool {
        guard name.utf8.count == 73 else { return false }
        let task = name.prefix(36), separator = name.dropFirst(36).prefix(1), attempt = name.suffix(36)
        return separator == "-" && UUID(uuidString: String(task)) != nil && UUID(uuidString: String(attempt)) != nil
    }
    func publish(_ staging: URL, files: [DownloadedFile]) throws {
        guard let first = files.first else { throw MediaError.invalidInput }
        let target = try checked(first).deletingLastPathComponent()
        try Self.noLinks(staging); try Self.noLinks(target)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        Self.excludeFromBackup(root.appendingPathComponent("outputs", isDirectory: true))
        try FileManager.default.moveItem(at: staging, to: target)
    }
    /// Downloads can be fetched again. A restored backup or a new device would recreate the files with new inode
    /// numbers, which file identity checks treat as replaced (no export, no delete); left out of backups, they are
    /// simply missing after a restore, which the queue reports and a re-pasted link downloads again.
    static func excludeFromBackup(_ directory: URL) {
        #if canImport(Darwin)
        var url = directory, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        #endif
    }
    private func checked(_ file: DownloadedFile) throws -> URL {
        let parts = file.relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "outputs", UUID(uuidString: String(parts[1])) != nil,
              UUID(uuidString: String(parts[2])) != nil, parts[3] == Substring(file.fileName),
              !file.fileName.contains("\\"), !file.fileName.contains(":"),
              file.fileName.split(separator: ".").count == 2,
              UUID(uuidString: String(file.fileName.split(separator: ".")[0])) == file.id,
              MediaVariant.extensions.contains(String(file.fileName.split(separator: ".")[1])) else { throw MediaError.storageUnavailable }
        // UUID-only components above already exclude traversal; preserve links for noLinks to reject.
        let url = root.appendingPathComponent(file.relativePath)
        guard url.path.hasPrefix(root.path + "/") else { throw MediaError.storageUnavailable }
        try Self.noLinks(url)
        return url
    }
    func locate(_ file: DownloadedFile) throws -> URL {
        let url = try checked(file)
        guard FileManager.default.fileExists(atPath: url.path) else { throw MediaError.outputMissing }
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.size] as? NSNumber)?.int64Value == file.bytes else { throw MediaError.integrityMismatch }
        if let identity = file.fileIdentity, (attrs[.systemFileNumber] as? NSNumber)?.uint64Value != identity { throw MediaError.integrityMismatch }
        return url
    }
    func remove(_ file: DownloadedFile) throws -> Bool {
        let url = try checked(file)
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        _ = try locate(file) // Refuse to delete a replaced/non-owned file.
        try FileManager.default.removeItem(at: url)
        Self.pruneEmptyFolders(above: url)
        return true
    }
    /// After a file is removed, its part folder and then its task folder (`outputs/<task>/<part>/`, both checked UUID
    /// names) go too once empty (2026-12-10, review P3-06). rmdir never removes a folder that still holds anything.
    private static func pruneEmptyFolders(above file: URL) {
        let part = file.deletingLastPathComponent()
        guard rmdir(part.path) == 0 else { return }
        _ = rmdir(part.deletingLastPathComponent().path)
    }
}

public struct DownloadConfiguration: Sendable {
    let root: URL
    let cache: URL
    let policy: DownloadPolicy
    let resolvers: [any MediaResolver]
    let sites: Set<MediaSource>
    let assembler: (any MediaAssembler)?
    /// Roots must be dedicated descendants of this process's Documents/Caches directories.
    /// `sites` opts in to the built-in site resolvers (bilibili, x, pixiv); none are enabled by default
    /// because they have only been checked against offline samples, not the live sites.
    public init(storageRoot: URL? = nil, temporaryRoot: URL? = nil, policy: DownloadPolicy = .init(),
                resolvers: [any MediaResolver] = [], sites: Set<MediaSource> = [],
                assembler: (any MediaAssembler)? = nil) throws(MediaError) {
        do {
            try policy.validate()
            let manager = FileManager.default
            let documents = try manager.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true).resolvingSymlinksInPath()
            let caches = try manager.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true).resolvingSymlinksInPath()
            let root = (storageRoot ?? documents.appendingPathComponent("AIUtilityMedia", isDirectory: true)).resolvingSymlinksInPath()
            let cache = (temporaryRoot ?? caches.appendingPathComponent("AIUtilityMedia", isDirectory: true)).resolvingSymlinksInPath()
            guard root.isFileURL, cache.isFileURL,
                  root.standardizedFileURL.path.hasPrefix(documents.standardizedFileURL.path + "/"),
                  cache.standardizedFileURL.path.hasPrefix(caches.standardizedFileURL.path + "/") else { throw MediaError.invalidInput }
            try SandboxFiles.noLinks(root); try SandboxFiles.noLinks(cache)
            self.root = root; self.cache = cache; self.policy = policy; self.resolvers = resolvers
            self.sites = sites.subtracting([.direct]); self.assembler = assembler
        } catch { throw MediaError.safe(error) }
    }
    init(testRoot: URL, policy: DownloadPolicy = .init()) throws {
        try policy.validate(); root = testRoot.appendingPathComponent("documents")
        cache = testRoot.appendingPathComponent("cache"); self.policy = policy; resolvers = []; sites = []; assembler = nil
    }
}
