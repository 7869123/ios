import Foundation
import Testing
@testable import AIUtilityMedia

/// Review 2026-12-09 (follow-up on 043294a): recovery keeps files it could not remove on record, and a saved part or a
/// completed task is reused only with an unchanged trusted content version.
struct TrustedVersionTests {
    private let post = URL(string: "https://x.com/example/status/123")!
    private let alias = URL(string: "https://twitter.com/example/status/123")!

    // MARK: Rollback that cannot remove a file

    /// A task interrupted after publishing a part but before committing it, as left on disk by a crash.
    private func interruptedSave(_ h: Harness) throws -> (DownloadID, DownloadedFile) {
        let id = DownloadID(), attempt = UUID(), fileID = UUID(), date = Date()
        let name = fileID.uuidString + ".png", stage = try h.files.staging(id, attempt: attempt)
        try png.write(to: stage.appendingPathComponent(name))
        let file = DownloadedFile(id: fileID, fileName: name,
            relativePath: "outputs/\(id.rawValue.uuidString)/\(attempt.uuidString)/\(name)", bytes: Int64(png.count), kind: .image)
        try h.files.publish(stage, files: [file])
        var value = MediaManifest()
        value.tasks = [StoredTask(id: id, ordinal: 1, alias: "digest", selection: .automatic, options: .init(), identity: nil,
            source: .direct, effectiveOptions: nil, state: .committing, attemptID: attempt, createdAt: date, updatedAt: date, journal: [file])]
        try h.store.save(value)
        return (id, file)
    }

    private func interruptedSaveWithOwner(_ h: Harness) throws -> (DownloadID, DownloadedFile, DownloadedFile) {
        let (id, pending) = try interruptedSave(h)
        let folder = UUID(), fileID = UUID(), name = fileID.uuidString + ".png"
        let stage = try h.files.staging(id, attempt: folder)
        try png.write(to: stage.appendingPathComponent(name))
        let committed = DownloadedFile(id: fileID, fileName: name,
            relativePath: "outputs/\(id.rawValue.uuidString)/\(folder.uuidString)/\(name)", bytes: Int64(png.count), kind: .image)
        try h.files.publish(stage, files: [committed])
        var value = try h.store.load()
        value.ownership[id.rawValue.uuidString] = Ownership(files: [committed], deleting: false)
        value.tasks[0].parts = [StoredPart(key: "fixture-part", files: [committed])]
        value.tasks[0].partTotal = 2
        try h.store.save(value)
        h.files.failRemove([pending.id])
        return (id, committed, pending)
    }

    @Test func deletionReportsPendingRollbackAndCanRetryWithoutOwnership() async throws {
        let h = try Harness(); defer { try? h.cleanup() }
        let (id, committed, pending) = try interruptedSaveWithOwner(h)
        let manager = try h.manager()
        let result = try await manager.deleteFiles(for: id)
        #expect(result.deleted == [committed])
        #expect(!result.fullyDeleted)
        #expect(result.failed == [FileDeletionFailure(fileID: pending.id, error: .cleanupFailed)])
        let saved = try h.store.load()
        #expect(saved.ownership.isEmpty)
        #expect(saved.tasks.first?.state == .deletionIncomplete(remainingFiles: []))
        #expect(saved.tasks.first?.journal == [pending])
        #expect(saved.tasks.first?.parts == nil)
        #expect(saved.ownershipConflicts().isEmpty)
        #expect(await queueSnapshot(manager).tasks.first?.pendingRollback == 1)
        try await manager.clearHistory()
        #expect(try h.store.load().tasks.first?.id == id)
        let blocked = try await manager.deleteFiles(for: id)
        #expect(!blocked.fullyDeleted)
        #expect(try h.store.load().tasks.first?.journal == [pending])
        await expectError(.cleanupFailed) { try await manager.retry(id) }
        h.files.failRemove([])
        let finished = try await manager.deleteFiles(for: id)
        #expect(finished.fullyDeleted)
        #expect(try h.store.load().tasks.isEmpty)
        #expect(try h.store.load().ownership.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: h.files.base.root.appendingPathComponent(pending.relativePath).path))
        try await manager.shutdown()
    }

    @Test(arguments: [false, true])
    func interruptedDeletionPreservesRollbackUntilCleanup(_ restart: Bool) async throws {
        let h = try Harness(); defer { try? h.cleanup() }
        let (id, committed, pending) = try interruptedSaveWithOwner(h)
        let manager = try h.manager()
        h.store.failNextWrite(offset: 2)
        await expectError(.storageUnavailable) { _ = try await manager.deleteFiles(for: id) }
        #expect(try h.store.load().ownership[id.rawValue.uuidString]?.deleting == true)
        #expect(!FileManager.default.fileExists(atPath: h.files.base.root.appendingPathComponent(committed.relativePath).path))
        let recovered: DownloadManager
        if restart {
            recovered = try h.manager()
        } else {
            try await manager.retryCleanup(id)
            recovered = manager
        }
        let saved = try h.store.load()
        #expect(saved.ownership.isEmpty)
        #expect(saved.tasks.first?.journal == [pending])
        #expect(saved.tasks.first?.state == .deletionIncomplete(remainingFiles: []))
        #expect(saved.ownershipConflicts().isEmpty)
        #expect(await queueSnapshot(recovered).tasks.first?.pendingRollback == 1)
        h.files.failRemove([])
        if restart {
            try await recovered.shutdown()
            let clean = try h.manager()
            #expect(try await clean.history().isEmpty)
            try await clean.shutdown()
        } else {
            try await recovered.retry(id)
            #expect(try await recovered.history().isEmpty)
            try await recovered.shutdown()
        }
        #expect(try h.store.load().tasks.isEmpty)
        #expect(try h.store.load().ownership.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: h.files.base.root.appendingPathComponent(pending.relativePath).path))
        #expect(await h.transport.counts().downloads == 0)
    }

    @Test func fileThatCannotBeRemovedStaysOnRecordUntilCleaned() async throws {
        let h = try Harness(); defer { try? h.cleanup() }
        let (id, file) = try interruptedSave(h)
        let path = h.files.base.root.appendingPathComponent(file.relativePath)
        h.files.failRemove([file.id])
        let first = try h.manager() // Startup is not blocked by the failed removal.
        #expect(try h.store.load().tasks.first?.state == .interrupted)
        #expect(try h.store.load().tasks.first?.journal == [file])
        #expect(FileManager.default.fileExists(atPath: path.path))
        #expect(await queueSnapshot(first).tasks.first?.pendingRollback == 1)
        // Clearing the history keeps the row: it is the only record of that file.
        try await first.clearHistory()
        #expect(try h.store.load().tasks.map(\.id) == [id])
        // A retry tries the cleanup first and is refused while the file is still there.
        await #expect(throws: MediaError.cleanupFailed) { try await first.retry(id) }
        #expect(try h.store.load().tasks.first?.journal == [file])
        try await first.shutdown()
        // Still failing on the next launch: still on record.
        let second = try h.manager()
        #expect(try h.store.load().tasks.first?.journal == [file])
        try await second.shutdown()
        // Once removal works again, the next launch cleans it and only then drops the entry.
        h.files.failRemove([])
        let third = try h.manager()
        #expect(try h.store.load().tasks.first?.journal == nil)
        #expect(!FileManager.default.fileExists(atPath: path.path))
        #expect(await queueSnapshot(third).tasks.first?.pendingRollback == 0)
        try await third.shutdown()
    }

    @Test func retryCleansPendingFileOnceRemovalWorksAgain() async throws {
        let h = try Harness(); defer { try? h.cleanup() }
        let (id, file) = try interruptedSave(h)
        h.files.failRemove([file.id])
        let manager = try h.manager()
        h.files.failRemove([])
        // The link is not in memory after a restart, so the retry stops there, but only after the cleanup.
        await #expect(throws: MediaError.notConfigured) { try await manager.retry(id) }
        #expect(try h.store.load().tasks.first?.journal == nil)
        #expect(!FileManager.default.fileExists(atPath: h.files.base.root.appendingPathComponent(file.relativePath).path))
        try await manager.shutdown()
    }

    // MARK: Parts without a trusted version

    @Test func sameAddressAndSizeWithoutTrustedVersionIsDownloadedAgain() async throws {
        // Same addresses, dimensions and stated size before and after; the site states no content version.
        let resolver = PagedResolver(["/a.png", "/b.png", "/c.png"], trusted: false)
        let h = try Harness(steps: [.success, .success, .fail(.notFound)], resolvers: [resolver]); defer { try? h.cleanup() }
        let manager = try h.manager(), job = try await manager.enqueue(link: post)
        #expect(try await waitFor(manager, id: job.id) == .failed(.notFound))
        let saved = try #require(await queueSnapshot(manager).tasks.first?.parts?.files)
        #expect(saved.count == 2)
        #expect(try h.store.load().tasks.first?.parts?.allSatisfy { $0.version == nil } == true)
        try await manager.retry(job.id)
        guard case .completed(let files) = try await waitFor(manager, id: job.id) else { Issue.record("Retry did not complete"); return }
        // Nothing of the first attempt is stitched into the result; those files stay owned and exportable.
        #expect(files.count == 3 && Set(files).isDisjoint(with: saved))
        #expect(await h.transport.paths() == ["/a.png", "/b.png", "/c.png", "/a.png", "/b.png", "/c.png"])
        #expect(Set(await queueSnapshot(manager).tasks.first?.retainedFiles ?? []) == Set(saved))
        try await manager.shutdown()
    }

    @Test func changedContentVersionAtSameAddressIsDownloadedAgain() async throws {
        let resolver = PagedResolver(["/a.png#1", "/b.png#1", "/c.png#1"])
        let h = try Harness(steps: [.success, .success, .fail(.notFound)], resolvers: [resolver]); defer { try? h.cleanup() }
        let manager = try h.manager(), job = try await manager.enqueue(link: post)
        #expect(try await waitFor(manager, id: job.id) == .failed(.notFound))
        let saved = try #require(await queueSnapshot(manager).tasks.first?.parts?.files)
        resolver.setPages(["/a.png#1", "/b.png#2", "/c.png#1"]) // Page 2 replaced at the same address.
        try await manager.retry(job.id)
        guard case .completed(let files) = try await waitFor(manager, id: job.id) else { Issue.record("Retry did not complete"); return }
        // The unchanged first page is reused; the replaced one is downloaded again.
        #expect(files.count == 3 && files[0] == saved[0] && !files.contains(saved[1]))
        #expect(await h.transport.paths() == ["/a.png", "/b.png", "/c.png", "/b.png", "/c.png"])
        #expect(await queueSnapshot(manager).tasks.first?.retainedFiles == [saved[1]])
        try await manager.shutdown()
    }

    // MARK: Task-level deduplication

    @Test func completedTaskWithChangedContentIsNotOfferedAsDuplicate() async throws {
        let resolver = PagedResolver(["/a.png#1", "/b.png#1"])
        let h = try Harness(resolvers: [resolver]); defer { try? h.cleanup() }
        let manager = try h.manager(), original = try await manager.enqueue(link: post)
        guard case .completed(let old) = try await waitFor(manager, id: original.id) else { Issue.record("Original failed"); return }
        resolver.setPages(["/a.png#1", "/b.png#2"])
        let other = try await manager.enqueue(link: alias) // Same selection, other link: resolved, then compared.
        guard case .completed(let files) = try await waitFor(manager, id: other.id) else {
            Issue.record("A changed work must not become a duplicate of the old result"); return
        }
        #expect(files.count == 2 && Set(files).isDisjoint(with: old))
        try await manager.shutdown()
    }

    @Test func completedTaskWithoutTrustedVersionIsNotOfferedAsDuplicate() async throws {
        let resolver = PagedResolver(["/a.png", "/b.png"], trusted: false)
        let h = try Harness(resolvers: [resolver]); defer { try? h.cleanup() }
        let manager = try h.manager(), original = try await manager.enqueue(link: post)
        _ = try await waitFor(manager, id: original.id)
        let other = try await manager.enqueue(link: alias)
        guard case .completed = try await waitFor(manager, id: other.id) else { Issue.record("Expected its own download"); return }
        #expect(await h.transport.counts().downloads == 4)
        try await manager.shutdown()
    }

    @Test func unchangedTrustedVersionStillDeduplicates() async throws {
        let resolver = PagedResolver(["/a.png#1", "/b.png#1"])
        let h = try Harness(resolvers: [resolver]); defer { try? h.cleanup() }
        let manager = try h.manager(), original = try await manager.enqueue(link: post)
        _ = try await waitFor(manager, id: original.id)
        let other = try await manager.enqueue(link: alias)
        #expect(try await waitFor(manager, id: other.id) == .duplicate(existing: original.id))
        #expect(await h.transport.counts().downloads == 2)
        try await manager.shutdown()
    }

    @Test func reenteredLinkIsRecheckedAndChangedPagesDownloaded() async throws {
        let resolver = PagedResolver(["/a.png#1", "/b.png#1"])
        let h = try Harness(resolvers: [resolver]); defer { try? h.cleanup() }
        let manager = try h.manager(), job = try await manager.enqueue(link: post)
        guard case .completed(let old) = try await waitFor(manager, id: job.id) else { Issue.record("First run failed"); return }
        resolver.setPages(["/a.png#1", "/b.png#2"])
        let again = try await manager.enqueue(link: post)
        #expect(again.id == job.id && again.disposition == .recheckQueued)
        guard case .completed(let files) = try await waitFor(manager, id: job.id) else { Issue.record("Re-check failed"); return }
        #expect(files.count == 2 && files[0] == old[0] && files[1] != old[1])
        #expect(await h.transport.paths() == ["/a.png", "/b.png", "/b.png"])
        #expect(await queueSnapshot(manager).tasks.first?.retainedFiles == [old[1]])
        try await manager.shutdown()
    }

    // MARK: Resolver versions

    @Test func siteVersionsComeOnlyFromKnownAddressShapes() throws {
        let pixiv = URL(string: "https://i.pximg.net/img-original/img/2024/01/02/03/04/05/100000001_p0.png")!
        #expect(PixivResolver.contentVersion(pixiv) == "pixiv:img/2024/01/02/03/04/05/100000001_p0.png")
        #expect(PixivResolver.contentVersion(URL(string: "https://i.pximg.net/img-original/img/2024/01/02/100000001_p0.png")!) == nil)
        #expect(PixivResolver.contentVersion(URL(string: "https://example.org/img-original/img/2024/01/02/03/04/05/1_p0.png")!) == nil)
        #expect(XResolver.photoVersion(URL(string: "https://pbs.twimg.com/media/ABCdef123?format=jpg&name=orig")!) == "x-media:ABCdef123")
        #expect(XResolver.photoVersion(URL(string: "https://video.twimg.com/ext_tw_video/1/pu/vid/a.mp4")!) == nil)
    }
}
