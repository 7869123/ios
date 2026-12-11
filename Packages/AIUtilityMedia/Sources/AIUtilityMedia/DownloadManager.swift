import Foundation

struct MediaEnvironment: Sendable {
    let repository: any ManifestStore
    let files: any MediaFiles
    let client: NetworkClient
    let router: LinkRouter
    let policy: DownloadPolicy
    let clock: any MediaClock
    let sources: Set<MediaSource>
    var assembler: (any MediaAssembler)? = nil
    static func production(_ configuration: DownloadConfiguration) throws -> MediaEnvironment {
        let clock = SystemMediaClock()
        // DNS preflight has its own deadline and returns on cancellation (review P2-13); metadata responses pass
        // through a folder in Caches that is emptied at startup (review P3-07).
        let client = NetworkClient(policy: configuration.policy, transport: URLSessionMediaTransport(),
                                   validator: PublicDNSValidator(timeout: configuration.policy.requestTimeout), clock: clock,
                                   scratch: configuration.cache.appendingPathComponent("metadata", isDirectory: true))
        let custom = configuration.resolvers.filter { $0.source != .direct }
        let builtIn = siteResolvers(configuration.sites, client: client)
            .filter { site in !custom.contains(where: { $0.source == site.source }) }
        let resolvers: [any MediaResolver] = [DirectMediaResolver(client: client)] + custom + builtIn
        return MediaEnvironment(repository: try DiskManifestStore(root: configuration.root),
                                files: try SandboxFiles(root: configuration.root, cache: configuration.cache),
                                client: client, router: LinkRouter(resolvers: resolvers, client: client), policy: configuration.policy,
                                clock: clock, sources: Set(resolvers.map(\.source)), assembler: configuration.assembler)
    }
}

public actor DownloadManager {
    private enum RuntimeInput: Sendable {
        case link(URL, MediaSelection)
        case selected(MediaItem, MediaVariant)
    }
    private let env: MediaEnvironment
    private var manifest: MediaManifest
    private var inputs: [DownloadID: RuntimeInput] = [:]
    /// Display titles from resolution, memory-only like the links themselves (the manifest never stores titles).
    private var titles: [DownloadID: String] = [:]
    private var observers: [UUID: AsyncStream<DownloadQueueSnapshot>.Continuation] = [:]
    private var worker: Task<Void, Never>?
    private var active: (id: DownloadID, attempt: UUID)?
    private var blockingError: MediaError?
    private var pendingFinish: DownloadState?
    private var closing = false
    /// Ownership keys whose manifest records contradict each other (found at startup, see
    /// `MediaManifest.ownershipConflicts`): never retried, deleted or rolled back by the module, only exported.
    private var conflicts: Set<String> = []
    /// Attempt folders whose cleanup failed after a successful download (review P3-04). Each is tried again whenever
    /// the queue picks its next task and at shutdown; whatever is still left goes at the next start (`sweepStaging`).
    private var staleStaging: [(id: DownloadID, attempt: UUID)] = []

    public init(configuration: DownloadConfiguration) async throws(MediaError) {
        do {
            try Task.checkCancellation()
            let env = try MediaEnvironment.production(configuration)
            let restored = try Self.restore(env)
            self.env = env; self.manifest = restored.manifest; self.conflicts = restored.conflicts
            try Task.checkCancellation()
        } catch { throw Self.storageError(error) }
    }
    init(environment: MediaEnvironment) throws {
        let restored = try Self.restore(environment)
        env = environment; manifest = restored.manifest; conflicts = restored.conflicts
    }
    /// Removes published-but-uncommitted files and returns the ones still waiting (nil when none). Only a file that was
    /// removed, is gone, or is no longer the published one (replaced: nothing of this task is left to remove) leaves the
    /// journal; any other failure (unreadable attributes, permission, I/O) keeps it, so it is never lost from recovery.
    private static func rollBack(_ journal: [DownloadedFile], env: MediaEnvironment) -> [DownloadedFile]? {
        let pending = journal.filter { file in
            do { _ = try env.files.remove(file); return false }
            catch let error as MediaError where error == .integrityMismatch || error == .outputMissing { return false }
            catch { return true }
        }
        return pending.isEmpty ? nil : pending
    }
    private static func storageError(_ error: any Error) -> MediaError {
        if error is CancellationError { return .cancelled }
        return error as? MediaError ?? .storageUnavailable
    }
    /// Only a manifest that cannot be read or saved stops startup. Recovery of single files and tasks is isolated: a
    /// file that cannot be confirmed is kept (never removed) and reported on its task, and the other tasks load.
    private static func restore(_ env: MediaEnvironment) throws -> (manifest: MediaManifest, conflicts: Set<String>) {
        var value = try env.repository.load()
        guard value.schemaVersion == 1 else { throw MediaError.storageUnavailable }
        // Cross-record ownership is checked before any recovery step that removes files.
        let conflicts = value.ownershipConflicts()
        for i in value.tasks.indices {
            let key = value.tasks[i].id.rawValue.uuidString
            if let journal = value.tasks[i].journal, !conflicts.contains(key) {
                // A published-but-uncommitted directory is rolled back, never promoted without final metadata. A file
                // that is not the one published (replaced) is left on disk untouched. Files that could not be removed
                // for now stay in the journal: the next launch and `retry` try again (2026-12-09).
                value.tasks[i].journal = rollBack(journal, env: env)
            }
            if !value.tasks[i].state.terminal {
                // Runtime links are never persisted, so no restored row (running or still pending) can run
                // until the user re-enters its link and retries. Ordinals are kept for display order.
                value.tasks[i].state = .interrupted; value.tasks[i].updatedAt = Date()
                // Caches only (each attempt uses a new folder): a leftover folder must not stop startup.
                try? env.files.cleanup(value.tasks[i].id, attempt: value.tasks[i].attemptID)
            }
        }
        reconcileDeletions(&value, env: env)
        // Startup may have finished the last rollback of an otherwise deleted task.
        let owners = value.ownership
        value.tasks.removeAll { task in
            guard case .deletionIncomplete(let remaining) = task.state else { return false }
            return remaining.isEmpty && task.journal == nil && owners[task.id.rawValue.uuidString] == nil
        }
        // Nothing runs yet: attempt folders and metadata files left by an earlier run have no owner any more.
        env.files.sweepStaging(); env.client.sweepScratch()
        for i in value.tasks.indices {
            let owner = value.ownership[value.tasks[i].id.rawValue.uuidString]
            if let listed = value.tasks[i].legacyFiles {
                // Listed on an earlier launch: files lost or replaced since then are dropped again, so the row only
                // offers files that can still be exported.
                let present = listed.filter { file in
                    guard let owner, !owner.deleting, owner.files.contains(file) else { return false }
                    return (try? env.files.locate(file)) != nil
                }
                value.tasks[i].legacyFiles = present.isEmpty ? nil : present
                continue
            }
            // Tasks left failed, cancelled or interrupted by a version before per-file saving have no part records,
            // yet may still own downloaded files (for example the outputs of an earlier completion): list the ones
            // still present so the row offers them for export.
            guard (value.tasks[i].parts ?? []).isEmpty else { continue }
            switch value.tasks[i].state {
            case .failed, .cancelled, .interrupted: break
            default: continue
            }
            guard let owner, !owner.deleting else { continue }
            let present = owner.files.filter { (try? env.files.locate($0)) != nil }
            if !present.isEmpty { value.tasks[i].legacyFiles = present }
        }
        value.revision += 1
        try env.repository.save(value)
        return (value, conflicts)
    }
    /// Finishes deletions interrupted after their intent was saved. Files confirmed missing are dropped; every other
    /// file (present, replaced, unreadable) stays owned and the task becomes deletionIncomplete, so one abnormal
    /// file never stops the manager from starting and nothing is removed here.
    private static func reconcileDeletions(_ value: inout MediaManifest, env: MediaEnvironment) {
        for key in Array(value.ownership.keys) {
            guard let owner = value.ownership[key], owner.deleting else { continue }
            var remaining: [DownloadedFile] = []
            for file in owner.files {
                do { _ = try env.files.locate(file); remaining.append(file) }
                catch MediaError.outputMissing { continue }
                catch { remaining.append(file) }
            }
            if remaining.isEmpty { value.ownership.removeValue(forKey: key) }
            else { value.ownership[key] = Ownership(files: remaining, deleting: false) }
            if let index = value.tasks.firstIndex(where: { $0.id.rawValue.uuidString == key }) {
                value.tasks[index].identity = nil; value.tasks[index].parts = nil; value.tasks[index].partTotal = nil
                value.tasks[index].legacyFiles = nil
                if remaining.isEmpty && value.tasks[index].journal == nil { value.tasks.remove(at: index) }
                else { value.tasks[index].state = .deletionIncomplete(remainingFiles: remaining) }
            }
        }
    }

    public func capabilities() -> DownloadCapabilities {
        // Reports what this manager can really deliver: Ugoira → GIF only with a platform assembler (review P3-01).
        DownloadCapabilities(sources: env.sources, supportsDownloadResume: false, supportsAllBilibiliParts: false,
                             assemblies: env.assembler == nil ? ["passthrough"] : ["passthrough", "ugoiraToGIF"], localTools: [])
    }
    public func enqueue(link: URL, selection: MediaSelection = .automatic,
                        options: SiteOptions = .init()) async throws(MediaError) -> EnqueueReceipt {
        do {
            try Task.checkCancellation(); try URLSafety.validate(link)
            guard !closing else { throw MediaError.invalidState }
            let source = URLSafety.source(link) ?? .direct
            // Content-specific Pixiv normalization waits until resolve distinguishes originals/Ugoira. A short link
            // (b23.tv, t.co) may lead to any site, so it keeps every option until resolution (review P2-08): the same
            // short link with another "keep archive" setting is a different task, never the earlier result.
            let effective = URLSafety.isShortLink(link) ? options : options.effective(source: source, ugoira: source == .pixiv)
            let alias = StableDigest.hex(try URLSafety.canonical(link) + Self.selectionKey(selection) + Self.optionKey(effective))
            if let receipt = receipt(alias: alias) { return try admit(receipt, input: .link(link, selection)) }
            return try append(alias: alias, source: source, selection: selection, options: options, input: .link(link, selection))
        } catch { throw MediaError.safe(error) }
    }
    public func enqueue(_ item: MediaItem, variant: MediaVariant, options: SiteOptions = .init()) async throws(MediaError) -> EnqueueReceipt {
        guard !Task.isCancelled else { throw .cancelled }
        guard !closing else { throw .invalidState }
        try variant.validate()
        guard item.variants.contains(variant) else { throw .invalidSelection }
        let selection = MediaSelection.variant(itemID: item.id, variantID: variant.id)
        let effective = options.effective(source: item.id.source, ugoira: variant.kind == .ugoira)
        let alias = StableDigest.hex(Self.selectionKey(selection) + Self.optionKey(effective))
        if let receipt = receipt(alias: alias) { return try admit(receipt, input: .selected(item, variant)) }
        return try append(alias: alias, source: item.id.source, selection: selection, options: options, input: .selected(item, variant))
    }
    private func append(alias: String, source: MediaSource, selection: MediaSelection,
                        options: SiteOptions, input: RuntimeInput) throws(MediaError) -> EnqueueReceipt {
        guard !closing, blockingError == nil else { throw .invalidState }
        guard manifest.tasks.count < 10_000 else { throw .resourceLimitExceeded }
        var next = manifest; next.nextOrdinal += 1
        let id = DownloadID(), date = Date()
        let storedSelection: MediaSelection
        switch selection {
        case .automatic: storedSelection = .automatic
        case .variant(let item, let variant):
            storedSelection = .variant(itemID: try MediaItemID(source: item.source, value: StableDigest.hex(item.value)),
                                       variantID: StableDigest.hex(variant))
        }
        next.tasks.append(StoredTask(id: id, ordinal: next.nextOrdinal, alias: alias, selection: storedSelection,
                                    options: options, identity: nil, source: source, effectiveOptions: nil,
                                    state: .queued(position: 1), attemptID: UUID(), createdAt: date, updatedAt: date, journal: nil))
        try commit(next)
        inputs[id] = input
        broadcast(); schedule()
        return EnqueueReceipt(id: id, disposition: .created)
    }
    /// A completed result is never handed back unchecked: its task is resolved again (`recheckQueued`), and only parts
    /// with an unchanged trusted content version are reused (2026-12-09).
    private func admit(_ receipt: EnqueueReceipt, input: RuntimeInput) throws(MediaError) -> EnqueueReceipt {
        inputs[receipt.id] = input
        if receipt.disposition == .recheckQueued {
            guard blockingError == nil, let index = manifest.tasks.firstIndex(where: { $0.id == receipt.id }) else { throw .invalidState }
            try requeue(index)
        } else {
            schedule()
        }
        return receipt
    }
    private func receipt(alias: String) -> EnqueueReceipt? {
        // Rows that cannot be continued are skipped: partly deleted ones, rows with conflicting ownership records, and
        // duplicate rows whose original is gone (kept only because they still own files of their own).
        for row in manifest.tasks where row.alias == alias && !conflicts.contains(row.id.rawValue.uuidString) {
            let disposition: EnqueueReceipt.Disposition
            switch row.state {
            case .deletionIncomplete: continue
            case .completed(let files): disposition = files.allSatisfy { (try? env.files.locate($0)) != nil } ? .recheckQueued : .retryRequired
            case .duplicate(let existing):
                if let original = manifest.tasks.first(where: { $0.id == existing }), !conflicts.contains(existing.rawValue.uuidString),
                   case .completed(let files) = original.state {
                    return EnqueueReceipt(id: existing, disposition: files.allSatisfy { (try? env.files.locate($0)) != nil } ? .recheckQueued : .retryRequired)
                }
                continue // The referenced history/output was removed; an orphan dedup alias is not reused.
            case .failed, .cancelled, .interrupted: disposition = .retryRequired
            default: disposition = .alreadyQueued
            }
            return EnqueueReceipt(id: row.id, disposition: disposition)
        }
        return nil
    }
    public func cancel(_ id: DownloadID) -> CancelResult {
        guard let index = manifest.tasks.firstIndex(where: { $0.id == id }) else { return .notFound }
        if case .committing = manifest.tasks[index].state { return .tooLate }
        if manifest.tasks[index].state.terminal { return .alreadyTerminal }
        if case .cancelling = manifest.tasks[index].state { return .accepted }
        var next = manifest
        next.tasks[index].state = active?.id == id ? .cancelling : .cancelled
        next.tasks[index].updatedAt = Date()
        do { try commit(next) }
        catch { manifest = next; blockingError = .storageUnavailable }
        if active?.id == id { worker?.cancel() }
        broadcast(); return .accepted
    }
    public func retry(_ id: DownloadID) async throws(MediaError) {
        guard !Task.isCancelled else { throw .cancelled }
        guard !closing, blockingError == nil,
              let index = manifest.tasks.firstIndex(where: { $0.id == id }) else { throw .invalidState }
        // Its records may name files of another task (or a journal of committed files): a failed attempt's rollback
        // could then remove them.
        guard !conflicts.contains(id.rawValue.uuidString) else { throw .integrityMismatch }
        switch manifest.tasks[index].state {
        case .failed, .cancelled, .interrupted: break
        case .deletionIncomplete(let remaining) where remaining.isEmpty && manifest.tasks[index].journal != nil:
            // Only the rollback remains. Retrying finishes deletion without restarting a download.
            let result = try await deleteFiles(for: id)
            guard result.fullyDeleted else { throw .cleanupFailed }
            return
        case .completed(let files):
            guard files.contains(where: { (try? env.files.locate($0)) == nil }) else { throw .invalidState }
        default: throw .invalidState
        }
        try requeue(index)
    }
    /// Queues a terminal task again (retry, or a re-entered link of a completed task). Its earlier files stay owned.
    private func requeue(_ index: Int) throws(MediaError) {
        let id = manifest.tasks[index].id
        if let journal = manifest.tasks[index].journal {
            // Files of an interrupted save that a launch could not remove: clean them first (the next attempt writes
            // its own journal). While any is left the record stays and the retry is refused.
            var cleaned = manifest; cleaned.tasks[index].journal = Self.rollBack(journal, env: env)
            if cleaned.tasks[index].journal != journal { try commit(cleaned); broadcast() }
            guard manifest.tasks[index].journal == nil else { throw .cleanupFailed }
        }
        guard inputs[id] != nil else { throw .notConfigured } // Re-enter sensitive links after restart.
        var next = manifest; next.nextOrdinal += 1
        if (manifest.tasks[index].parts ?? []).isEmpty, let owner = manifest.ownership[id.rawValue.uuidString], !owner.deleting {
            // Saved before per-file saving (no part records), whether the task completed or already failed: keep
            // its surviving files exportable if this retry fails. The retry itself still downloads every file.
            let present = owner.files.filter { (try? env.files.locate($0)) != nil }
            next.tasks[index].legacyFiles = present.isEmpty ? nil : present
        }
        next.tasks[index].ordinal = next.nextOrdinal; next.tasks[index].attemptID = UUID()
        next.tasks[index].state = .queued(position: 1); next.tasks[index].updatedAt = Date()
        try commit(next); broadcast(); schedule()
    }
    public func retryCleanup(_ id: DownloadID) async throws(MediaError) {
        guard blockingError != nil, worker == nil else { throw .invalidState }
        if let active {
            guard active.id == id, let index = manifest.tasks.firstIndex(where: { $0.id == id }) else { throw .invalidState }
            do {
                try env.files.cleanup(id, attempt: active.attempt)
                if let journal = manifest.tasks[index].journal { for file in journal { _ = try env.files.remove(file) } }
                var next = manifest; next.tasks[index].state = pendingFinish ?? .cancelled
                next.tasks[index].journal = nil
                try commit(next)
            } catch { throw Self.storageError(error) }
            self.active = nil; pendingFinish = nil
        } else {
            do { var next = manifest; Self.reconcileDeletions(&next, env: env); try commit(next) }
            catch { throw Self.storageError(error) }
        }
        pruneRuntime()
        blockingError = nil; broadcast(); schedule()
    }
    public func updates() -> AsyncStream<DownloadQueueSnapshot> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: DownloadQueueSnapshot.self, bufferingPolicy: .bufferingNewest(1))
        observers[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        continuation.yield(snapshot())
        if closing { continuation.finish(); observers.removeValue(forKey: id) }
        return stream
    }
    private func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }
    public func history() async throws(MediaError) -> [DownloadRecord] {
        guard !Task.isCancelled else { throw .cancelled }
        let owners = manifest.ownership
        return manifest.tasks.filter { $0.state.terminal }.sorted { $0.ordinal < $1.ordinal }
            .map { $0.record(owner: owners[$0.id.rawValue.uuidString]) }
    }
    /// Every task that owns files, also those whose record was cleared from the history (`listed == false`), in a
    /// stable order. Their files are exported with `fileURL(for:)` and removed with `deleteFiles(for:)`.
    public func ownedDownloads() async throws(MediaError) -> [OwnedDownload] {
        guard !Task.isCancelled else { throw .cancelled }
        let listed = Set(manifest.tasks.map { $0.id.rawValue.uuidString })
        var owned: [OwnedDownload] = []
        for (key, owner) in manifest.ownership where !owner.deleting && !owner.files.isEmpty {
            guard let raw = UUID(uuidString: key) else { continue }
            owned.append(OwnedDownload(id: DownloadID(rawValue: raw), files: owner.files, listed: listed.contains(key)))
        }
        return owned.sorted { $0.id.rawValue.uuidString < $1.id.rawValue.uuidString }
    }
    /// Drops terminal records and their dedup aliases; never deletes files. With `keepingFiles`, rows that still own
    /// files (completed, deletion incomplete, or a failed re-download that kept earlier outputs) stay listed, so the
    /// UI can still reach those files through the row's ID. Without it, files of dropped rows stay owned and are
    /// found again through `ownedDownloads()` (also after a restart).
    public func clearHistory(keepingFiles: Bool = false) async throws(MediaError) {
        guard !Task.isCancelled else { throw .cancelled }
        var next = manifest
        let owners = next.ownership // Not read through `next` inside the closure: overlapping access.
        next.tasks.removeAll { task in
            // A row whose interrupted save still has files to remove (journal) stays: it is their only record.
            task.state.terminal && task.journal == nil && !(keepingFiles && owners[task.id.rawValue.uuidString] != nil)
        }
        try commit(next)
        pruneRuntime()
        broadcast()
    }
    public func deleteFiles(for id: DownloadID) async throws(MediaError) -> DeleteResult {
        guard !closing else { throw .invalidState }
        let index = manifest.tasks.firstIndex(where: { $0.id == id })
        if let index, !manifest.tasks[index].state.terminal { throw .invalidState }
        let key = id.rawValue.uuidString
        let hasJournal = index.map { manifest.tasks[$0].journal != nil } ?? false
        guard manifest.ownership[key] != nil || hasJournal else { throw .notFound }
        // A previous deletion may have removed every committed file while rollback was still pending.
        var owner = manifest.ownership[key] ?? Ownership(files: [], deleting: false)
        guard !owner.deleting else { throw .notFound }
        // Records of this task contradict others (a file may belong to another task): nothing is removed.
        guard !conflicts.contains(key) else { throw .integrityMismatch }
        if Task.isCancelled { throw .cancelled }
        owner.deleting = true; var next = manifest; next.ownership[key] = owner
        try commit(next) // Durable intent before irreversible file operations.
        var deleted: [DownloadedFile] = [], missing: [DownloadedFile] = [], failed: [FileDeletionFailure] = []
        var remaining: [DownloadedFile] = []
        for file in owner.files {
            if Task.isCancelled {
                failed.append(FileDeletionFailure(fileID: file.id, error: .cancelled)); remaining.append(file); continue
            }
            do { if try env.files.remove(file) { deleted.append(file) } else { missing.append(file) } }
            catch { failed.append(FileDeletionFailure(fileID: file.id, error: Self.storageError(error))); remaining.append(file) }
        }
        next = manifest
        if remaining.isEmpty { next.ownership.removeValue(forKey: key) }
        else { next.ownership[key] = Ownership(files: remaining, deleting: false) }
        if let index = next.tasks.firstIndex(where: { $0.id == id }) {
            // Pending rollback files stay in the journal and never become committed, exportable files.
            if let journal = next.tasks[index].journal {
                let pending = Self.rollBack(journal, env: env)
                next.tasks[index].journal = pending
                for file in pending ?? [] {
                    failed.append(FileDeletionFailure(fileID: file.id, error: .cleanupFailed))
                }
            }
            if remaining.isEmpty && next.tasks[index].journal == nil { next.tasks.remove(at: index) }
            else {
                next.tasks[index].identity = nil; next.tasks[index].parts = nil; next.tasks[index].partTotal = nil
                next.tasks[index].legacyFiles = nil
                next.tasks[index].state = .deletionIncomplete(remainingFiles: remaining)
            }
        }
        let owners = next.ownership // Not read through `next` inside the closure: overlapping access.
        next.tasks.removeAll { task in
            guard case .duplicate(let existing) = task.state, existing == id else { return false }
            // A duplicate may still be the only record of its own files or pending rollback.
            return owners[task.id.rawValue.uuidString] == nil && task.journal == nil
        }
        do { try commit(next) }
        catch { blockingError = .storageUnavailable; broadcast(); throw .storageUnavailable }
        inputs.removeValue(forKey: id); pruneRuntime(); broadcast()
        return DeleteResult(id: id, deleted: deleted, alreadyMissing: missing, failed: failed)
    }
    public func fileURL(for file: DownloadedFile) async throws(MediaError) -> URL {
        guard !Task.isCancelled else { throw .cancelled }
        guard manifest.ownership.values.contains(where: { !$0.deleting && $0.files.contains(file) }) else { throw .outputMissing }
        do { return try env.files.locate(file) } catch { throw Self.storageError(error) }
    }
    public func shutdown() async throws(MediaError) {
        closing = true
        if let active { _ = cancel(active.id) }
        let task = worker; await task?.value
        retryStaleStaging()
        guard blockingError == nil else { throw blockingError ?? .cleanupFailed }
        try commit(manifest)
        observers.values.forEach { $0.finish() }; observers.removeAll(); inputs.removeAll()
    }

    /// Every state or part change of an existing task also moves its `updatedAt` (2026-12-10, review P3-02), so
    /// completion, part commits and failures all carry the time they happened.
    private func commit(_ value: MediaManifest) throws(MediaError) {
        var value = value; value.revision = manifest.revision + 1
        let previous = Dictionary(manifest.tasks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let now = Date()
        for i in value.tasks.indices {
            guard let old = previous[value.tasks[i].id] else { continue } // New rows carry their creation time.
            if old.state != value.tasks[i].state || old.parts != value.tasks[i].parts { value.tasks[i].updatedAt = now }
        }
        do { try env.repository.save(value); manifest = value }
        catch { throw Self.storageError(error) }
    }
    /// Memory-only data of tasks that no longer need it (review P3-03): links and titles of removed rows, and links
    /// of duplicate or partly deleted rows (never continued: a re-entered link goes to the original or a new task).
    /// Links of completed rows are dropped when they complete; failed, cancelled and interrupted rows keep theirs
    /// for `retry`.
    private func pruneRuntime() {
        var states: [DownloadID: DownloadState] = [:]
        for task in manifest.tasks { states[task.id] = task.state }
        inputs = inputs.filter { entry in
            guard let state = states[entry.key] else { return false }
            if case .duplicate = state { return false }
            if case .deletionIncomplete = state { return false }
            return true
        }
        titles = titles.filter { states[$0.key] != nil }
    }
    /// Test seam: how many links and titles are held in memory.
    func runtimeCounts() -> (inputs: Int, titles: Int) { (inputs.count, titles.count) }
    /// Queue positions as shown (review P3-17), see `DownloadState`: waiting tasks from 1 in queue order; the task
    /// already picked (`active`) but still queued shows 0.
    static func numbered(_ tasks: [StoredTask], active: DownloadID?) -> [StoredTask] {
        var position = 0
        return tasks.sorted { $0.ordinal < $1.ordinal }.map { task in
            var task = task
            if case .queued = task.state {
                if task.id == active { task.state = .queued(position: 0) }
                else { position += 1; task.state = .queued(position: position) }
            }
            return task
        }
    }
    private func snapshot() -> DownloadQueueSnapshot {
        let tasks = Self.numbered(manifest.tasks, active: active?.id).map { task -> DownloadSnapshot in
            task.snapshot(revision: manifest.revision, title: titles[task.id], owner: manifest.ownership[task.id.rawValue.uuidString])
        }
        let conflicted = conflicts.sorted().compactMap { key in UUID(uuidString: key).map { raw in DownloadID(rawValue: raw) } }
        return DownloadQueueSnapshot(revision: manifest.revision, tasks: tasks, activeID: active?.id, blockingError: blockingError,
                                     ownershipConflicts: conflicted)
    }
    private func broadcast() { let value = snapshot(); observers.values.forEach { $0.yield(value) } }
    private func schedule() {
        if worker == nil { retryStaleStaging() }
        guard !closing, worker == nil, blockingError == nil,
              let row = manifest.tasks.filter({ if case .queued = $0.state { true } else { false } }).min(by: { $0.ordinal < $1.ordinal }) else { return }
        active = (row.id, row.attemptID)
        worker = Task { await self.execute(row.id, attempt: row.attemptID) }
    }
    private func retryStaleStaging() {
        staleStaging = staleStaging.filter { (try? env.files.cleanup($0.id, attempt: $0.attempt)) == nil }
    }
    private func isCurrent(_ id: DownloadID, _ attempt: UUID) -> Bool { active?.id == id && active?.attempt == attempt }
    private func setState(_ id: DownloadID, _ attempt: UUID, _ state: DownloadState) throws {
        guard isCurrent(id, attempt), let index = manifest.tasks.firstIndex(where: { $0.id == id }) else { throw MediaError.cancelled }
        try Task.checkCancellation()
        var next = manifest; next.tasks[index].state = state; next.tasks[index].updatedAt = Date()
        try commit(next); broadcast()
    }
    private func execute(_ id: DownloadID, attempt: UUID) async {
        var outcome: DownloadState = .failed(.network)
        await env.client.begin()
        do {
            let deadline = env.clock.now() + env.policy.taskTimeout
            try await mediaDeadline(env.policy.taskTimeout) {
                try await self.runAttempts(id, initialAttempt: attempt, deadline: deadline)
            }
            return // runAttempts commits success/duplicate and releases the slot itself.
        } catch {
            let error = MediaError.safe(error)
            outcome = Task.isCancelled || error == .cancelled ? .cancelled : error == .notConfigured ? .interrupted : .failed(error)
        }
        // runAttempts may have advanced generation for a full retry.
        guard let current = active, current.id == id else { return }
        finish(id, attempt: current.attempt, state: outcome)
    }
    private func runAttempts(_ id: DownloadID, initialAttempt: UUID, deadline: TimeInterval) async throws {
        var attempt = initialAttempt
        for retry in 0...env.policy.maxRetries {
            do {
                try Task.checkCancellation()
                try setState(id, attempt, .resolving)
                try await perform(id, attempt: attempt)
                return
            } catch {
                let failure = MediaError.safe(error)
                try env.files.cleanup(id, attempt: attempt)
                guard !Task.isCancelled, retry < env.policy.maxRetries,
                      let delay = Self.retryDelay(failure, retry: retry) else { throw failure }
                guard env.clock.now() + delay < deadline else {
                    // A Retry-After longer than the time left is reported as throttling, not as a timeout.
                    if case .rateLimited = failure { throw failure }
                    throw MediaError.timeout
                }
                try setState(id, attempt, .waitingToRetry(attempt: retry + 1, delay: delay))
                try await env.clock.sleep(delay); try Task.checkCancellation()
                guard let index = manifest.tasks.firstIndex(where: { $0.id == id }), isCurrent(id, attempt) else { throw MediaError.cancelled }
                attempt = UUID(); active = (id, attempt)
                var next = manifest; next.tasks[index].attemptID = attempt; next.tasks[index].state = .resolving
                try commit(next); broadcast()
            }
        }
    }
    static func retryDelay(_ error: MediaError, retry: Int) -> TimeInterval? {
        switch error {
        case .network, .timeout: min(30, pow(2, Double(retry)))
        case .rateLimited(let after): max(min(30, pow(2, Double(retry))), after ?? 0)
        default: nil
        }
    }
    private func perform(_ id: DownloadID, attempt: UUID) async throws {
        guard let input = inputs[id], let row = manifest.tasks.first(where: { $0.id == id }) else { throw MediaError.notConfigured }
        let chosen: [(MediaItem, MediaVariant)]
        switch input {
        case .link(let url, let selection):
            let items = try await env.router.resolve(url)
            switch selection {
            case .automatic: chosen = items.compactMap { item in item.variants.first.map { (item, $0) } }
            case .variant(let itemID, let variantID):
                guard let item = items.first(where: { $0.id == itemID }), let variant = item.variants.first(where: { $0.id == variantID }) else { throw MediaError.invalidSelection }
                chosen = [(item, variant)]
            }
        case .selected(let item, let variant): chosen = [(item, variant)]
        }
        try Task.checkCancellation()
        guard !chosen.isEmpty, chosen.count <= env.policy.maxOutputs else { throw MediaError.resourceLimitExceeded }
        var plans: [MediaTransferPlan] = []
        for (item, variant) in chosen {
            let plan = try await env.router.prepare(item: item, variantID: variant.id, options: row.options)
            switch plan.assembly {
            case .passthrough:
                guard !variant.requiresAssembly, variant.kind != .ugoira else { throw MediaError.unsupportedPlatform }
            case .ugoiraToGIF:
                // Without a platform assembler the archive is never delivered as if it were the default result.
                guard env.assembler != nil, variant.kind == .ugoira, !plan.ugoiraFrames.isEmpty else { throw MediaError.unsupportedPlatform }
            case .muxAudioVideo:
                throw MediaError.unsupportedPlatform
            }
            plans.append(plan)
        }
        if let first = chosen.first?.0.title {
            titles[id] = chosen.count > 1 ? "\(first)（\(chosen.count) 项）" : first
            broadcast()
        }
        let identity = StableDigest.hex(plans.map { Self.selectionKey(.variant(itemID: $0.itemID, variantID: $0.variant.id)) + Self.optionKey($0.effectiveOptions) }.joined(separator: "|"))
        let units = Self.units(plans)
        guard let index = manifest.tasks.firstIndex(where: { $0.id == id }), isCurrent(id, attempt) else { throw MediaError.cancelled }
        // Parts saved by an earlier attempt are kept while this resolution still contains them with the same resource
        // version (so a reordered, replaced or changed work is never stitched from two versions) and their files are
        // intact; everything else is downloaded (again). A part saved before versions were recorded cannot be matched
        // and is downloaded again. Files of dropped parts stay owned and are listed as the task's retained files.
        var versions: [String: String] = [:]
        for unit in units { if let version = unit.version { versions[unit.key] = version } }
        let kept = (manifest.tasks[index].parts ?? []).filter { part in
            guard let version = part.version, versions[part.key] == version else { return false }
            return part.files.allSatisfy { (try? env.files.locate($0)) != nil }
        }
        // A task that owns files of its own (earlier parts or generation) is never reduced to a duplicate reference,
        // which would leave those files without an export or delete entry.
        let ownsFiles = !(manifest.ownership[id.rawValue.uuidString]?.files.isEmpty ?? true)
        var next = manifest
        next.tasks[index].identity = identity; next.tasks[index].source = plans.first?.itemID.source
        next.tasks[index].effectiveOptions = plans.first?.effectiveOptions
        next.tasks[index].parts = kept; next.tasks[index].partTotal = units.count
        try commit(next)
        if kept.isEmpty, !ownsFiles, let other = manifest.tasks.first(where: { task in
            // A task with conflicting ownership records is not offered as the original (its files cannot be managed).
            guard task.id != id, task.identity == identity, !conflicts.contains(task.id.rawValue.uuidString) else { return false }
            guard case .completed(let files) = task.state, files.allSatisfy({ (try? env.files.locate($0)) != nil }) else { return false }
            // Same selection is not the same content: the original must hold every part of this resolution with the
            // same trusted content version (2026-12-09); otherwise this task downloads its own copy.
            let parts = task.parts ?? []
            return units.allSatisfy { unit in
                guard let version = unit.version else { return false }
                return parts.contains { $0.key == unit.key && $0.version == version }
            }
        }) {
            try setState(id, attempt, .duplicate(existing: other.id))
            pruneRuntime(); release(id); return
        }
        let staging = try env.files.staging(id, attempt: attempt)
        var saved: [String: [DownloadedFile]] = [:]
        for part in kept { saved[part.key] = part.files }
        var written: Int64 = kept.reduce(Int64(0)) { sum, part in sum + part.files.reduce(Int64(0)) { $0 + $1.bytes } }
        let components = plans.reduce(0) { $0 + $1.components.count }
        guard components <= env.policy.maxOutputs, written <= env.policy.maxTaskBytes else { throw MediaError.resourceLimitExceeded }
        // Each part is staged in its own folder, published to outputs/<task>/<folder>/ and committed on its own.
        func stage(_ source: URL, in folder: URL, folderID: UUID, ext: String, size: Int64, kind: MediaVariant.Kind) throws -> DownloadedFile {
            let fileID = UUID(), name = fileID.uuidString + "." + ext
            let stagedFile = folder.appendingPathComponent(name)
            try FileManager.default.moveItem(at: source, to: stagedFile)
            guard let inode = (try FileManager.default.attributesOfItem(atPath: stagedFile.path)[.systemFileNumber] as? NSNumber)?.uint64Value else {
                throw MediaError.storageUnavailable
            }
            return DownloadedFile(id: fileID, fileName: name,
                relativePath: "outputs/" + id.rawValue.uuidString + "/" + folderID.uuidString + "/" + name,
                bytes: size, kind: kind, fileIdentity: inode)
        }
        let pending = units.filter { saved[$0.key] == nil }
        for (position, unit) in pending.enumerated() {
            let plan = unit.plan
            let folderID = UUID()
            let folder = staging.appendingPathComponent(folderID.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            var files: [DownloadedFile] = []
            var archives: [(url: URL, size: Int64)] = []
            for component in unit.components {
                try Task.checkCancellation()
                let (required, overflow) = env.policy.minimumFreeBytes
                    .addingReportingOverflow(Self.expectedBytes(plan.variant, policy: env.policy))
                guard !overflow else { throw MediaError.resourceLimitExceeded } // Review P3-05; validate() bounds it too.
                try env.files.checkSpace(required)
                try setState(id, attempt, .running(DownloadProgress(attemptID: attempt, phase: .transfer, bytesWritten: written, totalBytes: nil)))
                let part = staging.appendingPathComponent(UUID().uuidString + ".part")
                let base = written
                let response = try await transfer(component, site: plan.itemID.source, to: part,
                    limit: min(env.policy.maxFileBytes, env.policy.maxTaskBytes - written)) { [weak self] bytes, total in
                        Task { await self?.progress(id, attempt: attempt, bytes: base + bytes, total: components == 1 ? total : nil) }
                    }
                try Task.checkCancellation()
                let expected = plan.assembly == .passthrough ? plan.variant : Self.archiveVariant
                let size = try env.files.inspect(part, response: response, variant: expected, policy: env.policy)
                // A size the site's API stated is enforced only when the transfer itself declares the same total
                // (review P2-11); otherwise the response's own Content-Length check above is what counts.
                if Self.statedSizeMismatch(component.statedBytes, size: size, response: response) { throw MediaError.integrityMismatch }
                written += size
                guard written <= env.policy.maxTaskBytes else { throw MediaError.resourceLimitExceeded }
                if plan.assembly == .passthrough {
                    files.append(try stage(part, in: folder, folderID: folderID, ext: plan.variant.fileExtension, size: size, kind: plan.variant.kind))
                } else {
                    archives.append((part, size))
                }
            }
            if plan.assembly != .passthrough {
                // Assembly (Ugoira → GIF) needs every frame archive of the work, so it is one part and runs only
                // after all of its components were downloaded in this attempt.
                guard let assembler = env.assembler else { throw MediaError.unsupportedPlatform }
                try setState(id, attempt, .processing(DownloadProgress(attemptID: attempt, phase: .processing, bytesWritten: written, totalBytes: nil)))
                let workspace = staging.appendingPathComponent("assembly-" + UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
                let job = AssemblyJob(assembly: plan.assembly, inputs: archives.map { $0.url }, ugoiraFrames: plan.ugoiraFrames,
                                      outputDirectory: workspace, maxOutputBytes: min(env.policy.maxFileBytes, env.policy.maxTaskBytes - written))
                let output = try await assembler.assemble(job)
                try Task.checkCancellation()
                guard output.file.deletingLastPathComponent().standardizedFileURL.path == workspace.standardizedFileURL.path,
                      MediaVariant.extensions.contains(output.fileExtension) else { throw MediaError.integrityMismatch }
                try SandboxFiles.noLinks(output.file)
                let size = (try FileManager.default.attributesOfItem(atPath: output.file.path)[.size] as? NSNumber)?.int64Value ?? 0
                guard size > 0, size <= env.policy.maxFileBytes else { throw MediaError.resourceLimitExceeded }
                written += size
                guard written <= env.policy.maxTaskBytes else { throw MediaError.resourceLimitExceeded }
                files.append(try stage(output.file, in: folder, folderID: folderID, ext: output.fileExtension, size: size, kind: plan.variant.kind))
                if case .ugoiraToGIF(keepOriginalArchive: true) = plan.assembly {
                    for archive in archives {
                        files.append(try stage(archive.url, in: folder, folderID: folderID, ext: "zip", size: archive.size, kind: .ugoira))
                    }
                } else {
                    for archive in archives { try? FileManager.default.removeItem(at: archive.url) }
                }
                try? FileManager.default.removeItem(at: workspace)
            }
            try Task.checkCancellation()
            guard isCurrent(id, attempt), let index = manifest.tasks.firstIndex(where: { $0.id == id }) else { throw MediaError.cancelled }
            // No await between the final cancellation check, journal, folder publication and metadata commit. The last
            // part commits together with completion (committing → completed), exactly like a single-file task.
            let last = position == pending.count - 1
            next = manifest; next.tasks[index].journal = files
            if last { next.tasks[index].state = .committing }
            try commit(next); if last { broadcast() }
            try env.files.publish(folder, files: files)
            saved[unit.key] = files
            next = manifest; next.tasks[index].journal = nil
            next.tasks[index].parts = units.compactMap { other in
                saved[other.key].map { StoredPart(key: other.key, files: $0, version: other.version) }
            }
            let owner = id.rawValue.uuidString
            next.ownership[owner] = Ownership(files: (next.ownership[owner]?.files ?? []) + files, deleting: false)
            if last {
                next.tasks[index].state = .completed(files: units.flatMap { saved[$0.key] ?? [] }); next.tasks[index].legacyFiles = nil
            }
            try commit(next); broadcast()
        }
        if pending.isEmpty {
            // Every part was already saved (only reachable through a retry): completion needs no new files.
            guard isCurrent(id, attempt), let index = manifest.tasks.firstIndex(where: { $0.id == id }) else { throw MediaError.cancelled }
            next = manifest; next.tasks[index].state = .completed(files: units.flatMap { saved[$0.key] ?? [] })
            next.tasks[index].legacyFiles = nil
            try commit(next); broadcast()
        }
        // Part folders were moved out; only the emptied attempt folder is left in Caches. A failed cleanup does not
        // undo the completed download; it is retried later (review P3-04).
        do { try env.files.cleanup(id, attempt: attempt) } catch { staleStaging.append((id, attempt)) }
        inputs.removeValue(forKey: id); release(id)
    }
    /// Downloads one component, trying the site's alternate addresses (Bilibili backup CDNs) in order when a transfer
    /// fails in a way specific to that address (review P3-08). Every address keeps the site's host rule and throttling.
    private func transfer(_ component: MediaComponent, site: MediaSource, to part: URL, limit: Int64,
                          progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> WireResponse {
        let addresses = [component.requestURL()] + component.alternateURLs()
        var index = 0
        while true {
            do {
                return try await env.client.download(addresses[index], context: component.requestContext(),
                                                     hosts: component.allowedHosts(), site: site, to: part, limit: limit, progress: progress)
            } catch {
                let failure = MediaError.safe(error)
                index += 1
                guard index < addresses.count, !Task.isCancelled, Self.triesNextAddress(failure) else { throw failure }
            }
        }
    }
    /// True only when the site's stated size is confirmed by the HTTP response (same Content-Length, or the same
    /// Content-Range total) and the file differs from it. A stated size the response contradicts or does not declare
    /// never fails the download: the API's number is unverified against the live site (review P2-11).
    static func statedSizeMismatch(_ stated: Int64?, size: Int64, response: WireResponse) -> Bool {
        guard let stated, let declared = declaredTotal(response), declared == stated else { return false }
        return size != stated
    }
    /// The full length the response declares: Content-Length, else the total of a Content-Range ("bytes 0-99/100").
    static func declaredTotal(_ response: WireResponse) -> Int64? {
        if let length = response.header("content-length").flatMap({ Int64($0.trimmingCharacters(in: .whitespaces)) }),
           length > 0 { return length }
        guard let range = response.header("content-range"), let slash = range.lastIndex(of: "/") else { return nil }
        return Int64(range[range.index(after: slash)...].trimmingCharacters(in: .whitespaces)).flatMap { $0 > 0 ? $0 : nil }
    }
    /// Failures of one CDN address; throttling, cancellation, limits and storage errors end the attempt as before.
    static func triesNextAddress(_ error: MediaError) -> Bool {
        switch error {
        case .network, .timeout, .notFound, .accessRestricted(.permission), .parsingChanged, .unsupportedFormat: true
        default: false
        }
    }
    /// Saved/retried unit of a task. Passthrough plans give one part per component (one file each); an assembled plan
    /// (Ugoira) is a single part, because the GIF needs all of its frame archives.
    private struct TransferUnit {
        let key: String
        /// See `StoredPart.version`; nil when a component has no trusted content version (never reused).
        let version: String?
        let plan: MediaTransferPlan
        let components: [MediaComponent]
    }
    private static func units(_ plans: [MediaTransferPlan]) -> [TransferUnit] {
        var units: [TransferUnit] = [], seen: [String: Int] = [:]
        for plan in plans {
            let base = selectionKey(.variant(itemID: plan.itemID, variantID: plan.variant.id)) + optionKey(plan.effectiveOptions)
            var groups: [(suffix: String, components: [MediaComponent])] = []
            if plan.assembly == .passthrough {
                for component in plan.components { groups.append((suffix: "component:" + component.id, components: [component])) }
            } else {
                groups.append((suffix: "assembled", components: plan.components))
            }
            for group in groups {
                let raw = base + ":" + group.suffix
                let occurrence = seen[raw, default: 0]; seen[raw] = occurrence + 1
                units.append(TransferUnit(key: StableDigest.hex(raw + ":" + String(occurrence)),
                                          version: resourceVersion(plan, components: group.components),
                                          plan: plan, components: group.components))
            }
        }
        return units
    }
    /// Digest of the resource a part is downloaded from: each component's trusted content version plus its request
    /// address (canonical, without fragment), the variant's format and the dimensions/size the site stated, and for
    /// Ugoira the frame list. nil when any component has no trusted content version: the same address, dimensions and
    /// stated size do not prove the bytes are unchanged (review 2026-12-09), so such a part is always downloaded
    /// again. Stored as a digest only; no address or version is written to the manifest in clear.
    private static func resourceVersion(_ plan: MediaTransferPlan, components: [MediaComponent]) -> String? {
        guard !components.isEmpty, components.allSatisfy({ $0.contentVersion != nil }) else { return nil }
        let variant = plan.variant
        let width: String = variant.width.map { String($0) } ?? "-"
        let height: String = variant.height.map { String($0) } ?? "-"
        let size: String = variant.estimatedBytes.map { String($0) } ?? "-"
        var fields: [String] = ["v2", variant.id, variant.kind.rawValue, variant.fileExtension, width + "x" + height, size]
        for component in components {
            let url = component.requestURL()
            let address: String = (try? URLSafety.canonical(url)) ?? url.absoluteString
            fields.append(component.id + "=" + address + "#" + (component.contentVersion ?? ""))
        }
        if case .ugoiraToGIF(let keepArchive) = plan.assembly {
            fields.append(keepArchive ? "gif+archive" : "gif")
            fields.append(plan.ugoiraFrames.map { frame in frame.file + ":" + String(frame.delayMilliseconds) }.joined(separator: ","))
        }
        return StableDigest.hex(fields.joined(separator: "|"))
    }
    /// Space to require before a transfer. Sites rarely state image sizes; assuming the 1 GiB file cap for every
    /// picture made X/Pixiv images fail with "storage full" on devices with about 1.1 GB free. Unknown images and
    /// Ugoira archives assume 64 MiB; the transfer limit still stops anything larger, and a full disk still fails.
    static func expectedBytes(_ variant: MediaVariant, policy: DownloadPolicy) -> Int64 {
        if let estimate = variant.estimatedBytes { return min(max(0, estimate), policy.maxFileBytes) }
        switch variant.kind {
        case .image, .ugoira: return min(67_108_864, policy.maxFileBytes)
        case .video, .audio: return policy.maxFileBytes
        }
    }
    /// Downloaded archives (Ugoira frames) are checked as ZIP files before assembly.
    static let archiveVariant = try! MediaVariant(id: "archive", kind: .ugoira, qualityLabel: "Archive", fileExtension: "zip")
    // Internal callback seam also permits deterministic out-of-order/generation regression tests.
    func progress(_ id: DownloadID, attempt: UUID, bytes: Int64, total: Int64?) {
        guard isCurrent(id, attempt), let index = manifest.tasks.firstIndex(where: { $0.id == id }),
              case .running(let previous) = manifest.tasks[index].state, bytes >= previous.bytesWritten,
              bytes >= 0, bytes <= env.policy.maxTaskBytes else { return }
        let stableTotal = previous.totalBytes ?? total
        manifest.tasks[index].state = .running(DownloadProgress(attemptID: attempt, phase: .transfer, bytesWritten: bytes, totalBytes: stableTotal))
        manifest.revision += 1; broadcast()
    }
    private func finish(_ id: DownloadID, attempt: UUID, state: DownloadState) {
        guard isCurrent(id, attempt), let index = manifest.tasks.firstIndex(where: { $0.id == id }) else { return }
        worker = nil
        do {
            try env.files.cleanup(id, attempt: attempt)
            // A failed final metadata write may leave a published directory: remove only journal-owned outputs.
            if let journal = manifest.tasks[index].journal { for file in journal { _ = try env.files.remove(file) } }
            var next = manifest; next.tasks[index].state = state; next.tasks[index].journal = nil
            next.tasks[index].updatedAt = Date()
            try commit(next); release(id)
        } catch {
            pendingFinish = state; blockingError = .cleanupFailed
            manifest.tasks[index].state = .cancelling; broadcast()
        }
    }
    private func release(_ id: DownloadID) {
        guard active?.id == id else { return }
        active = nil; worker = nil; pendingFinish = nil; broadcast(); schedule()
    }
    private static func selectionKey(_ selection: MediaSelection) -> String {
        switch selection {
        case .automatic: return "automatic"
        case .variant(let item, let variant): return item.source.rawValue + ":" + StableDigest.hex(item.value) + ":" + StableDigest.hex(variant)
        }
    }
    private static func optionKey(_ options: SiteOptions) -> String {
        ":" + (options.bilibili.allParts ? "all" : "one") + ":" + (options.pixiv.keepUgoiraArchive ? "archive" : "gif")
    }
}

/// Built-in site resolvers sharing the task's network client (budget, rate limit, DNS checks).
func siteResolvers(_ sites: Set<MediaSource>, client: NetworkClient) -> [any MediaResolver] {
    var resolvers: [any MediaResolver] = []
    if sites.contains(.bilibili) { resolvers.append(BilibiliResolver(client: client)) }
    if sites.contains(.x) { resolvers.append(XResolver(client: client)) }
    if sites.contains(.pixiv) { resolvers.append(PixivResolver(client: client)) }
    return resolvers
}
