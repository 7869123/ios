import Foundation
import Testing
@testable import AIUtilityMedia

/// Review 2026-12-09 P2-02 … P2-07: files a task owns stay reachable, recovery never stops startup or removes a file
/// it cannot confirm, and a manifest whose records contradict each other never leads to a deletion.
struct OwnershipTests {
    private let post = URL(string: "https://x.com/example/status/123")!
    private let alias = URL(string: "https://twitter.com/example/status/123")!
    private let second = URL(string: "https://media.example.org/second.png")!

    /// Replaces a stored file by another one with the same content (new inode), as a restore or another app might.
    private func replace(_ path: URL) throws {
        let replacement = path.deletingLastPathComponent().appendingPathComponent("replacement.png")
        try png.write(to: replacement) // Allocate while the original exists so the inode cannot be reused.
        try FileManager.default.removeItem(at: path)
        try FileManager.default.moveItem(at: replacement, to: path)
    }

    // MARK: P2-02

    @Test func taskOwningEarlierFilesIsNotReducedToDuplicate() async throws {
        let resolver = PagedResolver(["/a.png", "/b.png"])
        let h = try Harness(steps: [.success, .fail(.notFound)], resolvers: [resolver]); defer { try? h.cleanup() }
        let manager = try h.manager()
        let owner = try await manager.enqueue(link: alias)
        #expect(try await waitFor(manager, id: owner.id) == .failed(.notFound))
        let earlier = try #require(await queueSnapshot(manager).tasks.first?.parts?.files.first)
        let original = try await manager.enqueue(link: post)
        guard case .completed = try await waitFor(manager, id: original.id) else { Issue.record("Original did not complete"); return }
        // The work changed: nothing saved by the first task can be reused, yet it owns a file of its own.
        resolver.setPages(["/a2.png", "/b2.png"])
        try await manager.retry(owner.id)
        guard case .completed(let files) = try await waitFor(manager, id: owner.id) else {
            Issue.record("A task that owns files must not become a duplicate"); return
        }
        #expect(files.count == 2 && !files.contains(earlier))
        #expect(await queueSnapshot(manager).tasks.first(where: { $0.id == owner.id })?.retainedFiles == [earlier])
        try await manager.shutdown()
    }

    @Test func deletingOriginalKeepsDuplicateRowThatOwnsFiles() async throws {
        let h = try Harness(resolvers: [FixtureResolver(.x, count: 2)]); defer { try? h.cleanup() }
        let manager = try h.manager()
        let original = try await manager.enqueue(link: post)
        _ = try await waitFor(manager, id: original.id)
        let duplicate = try await manager.enqueue(link: alias)
        #expect(try await waitFor(manager, id: duplicate.id) == .duplicate(existing: original.id))
        try await manager.shutdown()
        // As left by a version that let a task owning files become a duplicate: give the row a file of its own.
        let attempt = UUID(), fileID = UUID(), name = fileID.uuidString + ".png"
        let stage = try h.files.staging(duplicate.id, attempt: attempt)
        try png.write(to: stage.appendingPathComponent(name))
        let owned = DownloadedFile(id: fileID, fileName: name,
            relativePath: "outputs/\(duplicate.id.rawValue.uuidString)/\(attempt.uuidString)/\(name)", bytes: Int64(png.count), kind: .image)
        try h.files.publish(stage, files: [owned])
        var disk = try h.store.load()
        disk.ownership[duplicate.id.rawValue.uuidString] = Ownership(files: [owned], deleting: false)
        try h.store.save(disk)
        let restored = try h.manager()
        #expect(await queueSnapshot(restored).ownershipConflicts.isEmpty)
        #expect(await queueSnapshot(restored).tasks.first(where: { $0.id == duplicate.id })?.retainedFiles == [owned])
        #expect(try await restored.deleteFiles(for: original.id).fullyDeleted)
        // The duplicate row stays with its file; its dedup alias is no longer used.
        #expect(try await restored.history().map(\.id) == [duplicate.id])
        #expect(FileManager.default.fileExists(atPath: try await restored.fileURL(for: owned).path))
        let fresh = try await restored.enqueue(link: alias)
        #expect(fresh.disposition == .created && fresh.id != duplicate.id)
        guard case .completed(let freshFiles) = try await waitFor(restored, id: fresh.id) else { Issue.record("Fresh download failed"); return }
        let downloads = await h.transport.counts().downloads
        let again = try await restored.enqueue(link: alias)
        #expect(again.id == fresh.id && again.disposition == .recheckQueued)
        // Every part still has the same trusted content version: the re-check reuses them without downloading.
        #expect(try await waitFor(restored, id: fresh.id) == .completed(files: freshFiles))
        #expect(await h.transport.counts().downloads == downloads)
        let deleted = try await restored.deleteFiles(for: duplicate.id)
        #expect(deleted.fullyDeleted && deleted.deleted == [owned])
        #expect(try await restored.history().map(\.id) == [fresh.id])
        try await restored.shutdown()
    }

    // MARK: P2-03

    @Test func legacyFileListIsCheckedAgainOnEveryLaunch() async throws {
        let h = try Harness(resolvers: [FixtureResolver(.x, count: 3)]); defer { try? h.cleanup() }
        let manager = try h.manager(), job = try await manager.enqueue(link: post)
        let files = try await waitFor(manager, id: job.id).files
        let lost = try await manager.fileURL(for: files[1])
        try await manager.shutdown()
        var legacy = try h.store.load()
        legacy.tasks[0].parts = nil; legacy.tasks[0].partTotal = nil; legacy.tasks[0].state = .failed(.network)
        try h.store.save(legacy)
        let first = try h.manager()
        #expect(await queueSnapshot(first).tasks.first?.parts?.files == files)
        try await first.shutdown()
        // Lost after the list was recorded: the next launch drops it again, the others stay exportable one by one.
        try FileManager.default.removeItem(at: lost)
        let second = try h.manager()
        #expect(await queueSnapshot(second).tasks.first?.parts?.files == [files[0], files[2]])
        #expect(try h.store.load().tasks.first?.legacyFiles == [files[0], files[2]])
        await expectError(.outputMissing) { _ = try await second.fileURL(for: files[1]) }
        for file in [files[0], files[2]] { #expect(FileManager.default.fileExists(atPath: try await second.fileURL(for: file).path)) }
        try await second.shutdown()
    }

    // MARK: P2-04

    @Test func interruptedDeletionWithReplacedFileDoesNotStopStartup() async throws {
        let h = try Harness(); defer { try? h.cleanup() }
        let manager = try h.manager()
        let first = try await manager.enqueue(link: mediaURL)
        let kept = try #require(try await waitFor(manager, id: first.id).files.first)
        let other = try await manager.enqueue(link: second)
        let otherFiles = try await waitFor(manager, id: other.id).files
        let path = try await manager.fileURL(for: kept)
        try await manager.shutdown()
        try replace(path)
        var disk = try h.store.load()
        disk.ownership[first.id.rawValue.uuidString]?.deleting = true // Interrupted after the intent was saved.
        try h.store.save(disk)
        let restored = try h.manager()
        let history = try await restored.history()
        #expect(history.first(where: { $0.id == first.id })?.state == .deletionIncomplete(remainingFiles: [kept]))
        #expect(history.first(where: { $0.id == other.id })?.state == .completed(files: otherFiles))
        // The file that could not be confirmed is never removed, and the other task works normally.
        #expect(FileManager.default.fileExists(atPath: path.path))
        #expect(FileManager.default.fileExists(atPath: try await restored.fileURL(for: otherFiles[0]).path))
        let retried = try await restored.deleteFiles(for: first.id)
        #expect(!retried.fullyDeleted && retried.failed.map(\.fileID) == [kept.id])
        #expect(FileManager.default.fileExists(atPath: path.path))
        try await restored.shutdown()
    }

    @Test func uncommittedFileThatCannotBeConfirmedIsLeftAndStartupContinues() throws {
        let h = try Harness(); defer { try? h.cleanup() }
        let id = DownloadID(), attempt = UUID(), fileID = UUID(), date = Date()
        let name = fileID.uuidString + ".png", stage = try h.files.staging(id, attempt: attempt)
        try png.write(to: stage.appendingPathComponent(name))
        let file = DownloadedFile(id: fileID, fileName: name, relativePath: "outputs/\(id.rawValue.uuidString)/\(attempt.uuidString)/\(name)",
                                  bytes: Int64(png.count), kind: .image, fileIdentity: .max) // Not the published file's inode.
        try h.files.publish(stage, files: [file])
        var value = MediaManifest()
        value.tasks = [StoredTask(id: id, ordinal: 1, alias: "digest", selection: .automatic, options: .init(), identity: nil,
            source: .direct, effectiveOptions: nil, state: .committing, attemptID: attempt, createdAt: date, updatedAt: date, journal: [file])]
        try h.store.save(value); _ = try h.manager()
        #expect(try h.store.load().tasks.first?.state == .interrupted)
        #expect(try h.store.load().tasks.first?.journal == nil)
        #expect(FileManager.default.fileExists(atPath: h.files.base.root.appendingPathComponent(file.relativePath).path))
    }

    // MARK: P2-06

    @Test func filesOfClearedHistoryAreFoundAgainAfterRestart() async throws {
        let h = try Harness(); defer { try? h.cleanup() }
        let manager = try h.manager(), job = try await manager.enqueue(link: mediaURL)
        let files = try await waitFor(manager, id: job.id).files
        #expect(try await manager.ownedDownloads() == [OwnedDownload(id: job.id, files: files, listed: true)])
        try await manager.clearHistory() // Public default: records go, files and their owner stay.
        #expect(try await manager.history().isEmpty)
        try await manager.shutdown()
        let restored = try h.manager()
        #expect(try await restored.history().isEmpty)
        let owned = try await restored.ownedDownloads()
        #expect(owned == [OwnedDownload(id: job.id, files: files, listed: false)])
        for file in owned.flatMap(\.files) { #expect(FileManager.default.fileExists(atPath: try await restored.fileURL(for: file).path)) }
        #expect(try await restored.deleteFiles(for: job.id).deleted == files)
        #expect(try await restored.ownedDownloads().isEmpty)
        try await restored.shutdown()
    }

    // MARK: P2-07

    @Test func fileClaimedByTwoTasksIsNeverDeleted() async throws {
        let h = try Harness(); defer { try? h.cleanup() }
        let manager = try h.manager()
        let first = try await manager.enqueue(link: mediaURL)
        let file = try #require(try await waitFor(manager, id: first.id).files.first)
        let other = try await manager.enqueue(link: second)
        _ = try await waitFor(manager, id: other.id)
        try await manager.shutdown()
        #expect(try h.store.load().ownershipConflicts().isEmpty)
        var disk = try h.store.load()
        disk.ownership[other.id.rawValue.uuidString]?.files.append(file)
        try h.store.save(disk)
        let restored = try h.manager()
        #expect(Set(await queueSnapshot(restored).ownershipConflicts) == [first.id, other.id])
        await expectError(.integrityMismatch) { _ = try await restored.deleteFiles(for: other.id) }
        await expectError(.integrityMismatch) { _ = try await restored.deleteFiles(for: first.id) }
        await expectError(.integrityMismatch) { try await restored.retry(first.id) }
        #expect(FileManager.default.fileExists(atPath: try await restored.fileURL(for: file).path))
        #expect(try h.store.load().ownership[first.id.rawValue.uuidString]?.deleting == false)
        // The link can still be downloaded again as a new task.
        let fresh = try await restored.enqueue(link: mediaURL)
        #expect(fresh.disposition == .created && fresh.id != first.id)
        // Not reduced to a duplicate of the conflicted task: it gets files of its own that can be managed.
        guard case .completed(let own) = try await waitFor(restored, id: fresh.id) else { Issue.record("Fresh download failed"); return }
        #expect(own.count == 1 && own != [file])
        try await restored.shutdown()
    }

    @Test func journalNamingCommittedFilesIsNotRolledBack() async throws {
        let h = try Harness(); defer { try? h.cleanup() }
        let manager = try h.manager(), job = try await manager.enqueue(link: mediaURL)
        let files = try await waitFor(manager, id: job.id).files
        let path = try await manager.fileURL(for: try #require(files.first))
        try await manager.shutdown()
        var disk = try h.store.load(); disk.tasks[0].journal = files // Contradicts the committed ownership.
        try h.store.save(disk)
        let restored = try h.manager()
        #expect(await queueSnapshot(restored).ownershipConflicts == [job.id])
        #expect(FileManager.default.fileExists(atPath: path.path))
        #expect(try await restored.history().first?.state == .completed(files: files))
        try await restored.shutdown()
    }

    @Test func ownershipUnderTheWrongTaskIsReportedAndKept() async throws {
        let h = try Harness(); defer { try? h.cleanup() }
        let manager = try h.manager(), job = try await manager.enqueue(link: mediaURL)
        let files = try await waitFor(manager, id: job.id).files
        try await manager.shutdown()
        var disk = try h.store.load()
        let stranger = DownloadID()
        let moved = disk.ownership.removeValue(forKey: job.id.rawValue.uuidString)
        disk.ownership[stranger.rawValue.uuidString] = moved
        try h.store.save(disk)
        let restored = try h.manager()
        #expect(Set(await queueSnapshot(restored).ownershipConflicts) == [job.id, stranger])
        await expectError(.integrityMismatch) { _ = try await restored.deleteFiles(for: stranger) }
        for file in files { #expect(FileManager.default.fileExists(atPath: try await restored.fileURL(for: file).path)) }
        try await restored.shutdown()
    }
}
