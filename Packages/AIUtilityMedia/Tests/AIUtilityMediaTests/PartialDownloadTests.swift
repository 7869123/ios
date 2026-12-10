import Foundation
import Testing
@testable import AIUtilityMedia

/// Multi-file tasks (X images, Pixiv pages) save each part on its own: earlier parts survive a later
/// failure, cancellation or restart, stay exportable, and a retry downloads only what is missing.
struct PartialDownloadTests {
    private let post = URL(string: "https://x.com/example/status/123")!

    @Test func laterFailureKeepsEarlierFilesExportable() async throws {
        let h = try Harness(steps: [.success, .fail(.notFound)], resolvers: [FixtureResolver(.x, count: 3)])
        defer { try? h.cleanup() }
        let manager = try h.manager(), job = try await manager.enqueue(link: post)
        #expect(try await waitFor(manager, id: job.id) == .failed(.notFound))
        let parts = try #require(await queueSnapshot(manager).tasks.first?.parts)
        #expect(parts.completed == 1 && parts.total == 3 && parts.files.count == 1)
        let file = try #require(parts.files.first)
        #expect(FileManager.default.fileExists(atPath: try await manager.fileURL(for: file).path))
        #expect(try await manager.history().first?.parts == parts)
        #expect(try h.store.load().ownership[job.id.rawValue.uuidString]?.files == [file])
        #expect(try h.store.load().tasks.first?.journal == nil)
        #expect(await h.transport.paths() == ["/0.png", "/1.png"])
        try await manager.shutdown()
    }

    @Test func retryDownloadsOnlyUnfinishedParts() async throws {
        let h = try Harness(steps: [.success, .fail(.notFound)], resolvers: [FixtureResolver(.x, count: 3)])
        defer { try? h.cleanup() }
        let manager = try h.manager(), job = try await manager.enqueue(link: post)
        _ = try await waitFor(manager, id: job.id)
        let first = try #require(await queueSnapshot(manager).tasks.first?.parts?.files.first)
        try await manager.retry(job.id)
        guard case .completed(let files) = try await waitFor(manager, id: job.id) else { Issue.record("Retry did not complete"); return }
        #expect(files.count == 3 && files.first == first)
        #expect(await h.transport.paths() == ["/0.png", "/1.png", "/1.png", "/2.png"])
        let parts = try #require(await queueSnapshot(manager).tasks.first?.parts)
        #expect(parts.completed == 3 && parts.total == 3 && parts.files == files)
        #expect(try h.store.load().ownership[job.id.rawValue.uuidString]?.files == files)
        for file in files { #expect(FileManager.default.fileExists(atPath: try await manager.fileURL(for: file).path)) }
        try await manager.shutdown()
    }

    @Test func automaticRetryKeepsSavedParts() async throws {
        let h = try Harness(steps: [.success, .fail(.network)], resolvers: [FixtureResolver(.x, count: 3)])
        defer { try? h.cleanup() }
        let manager = try h.manager(), job = try await manager.enqueue(link: post)
        guard case .completed(let files) = try await waitFor(manager, id: job.id) else { Issue.record("Auto retry did not complete"); return }
        #expect(files.count == 3)
        #expect(h.clock.delays().contains(1))
        #expect(await h.transport.paths() == ["/0.png", "/1.png", "/1.png", "/2.png"])
        try await manager.shutdown()
    }

    @Test func cancelKeepsSavedPartsAndRetryFinishesTheRest() async throws {
        let gate = TransferGate()
        let h = try Harness(steps: [.success, .gate(gate)], resolvers: [FixtureResolver(.x, count: 3)])
        defer { try? h.cleanup() }
        let manager = try h.manager(), job = try await manager.enqueue(link: post)
        await gate.waitUntilEntered()
        #expect(await manager.cancel(job.id) == .accepted)
        await gate.release() // The late success of the cancelled transfer must be discarded.
        #expect(try await waitFor(manager, id: job.id) == .cancelled)
        let parts = try #require(await queueSnapshot(manager).tasks.first?.parts)
        #expect(parts.completed == 1 && parts.total == 3)
        let saved = try #require(parts.files.first)
        #expect(FileManager.default.fileExists(atPath: try await manager.fileURL(for: saved).path))
        try await manager.retry(job.id)
        guard case .completed(let files) = try await waitFor(manager, id: job.id) else { Issue.record("Retry did not complete"); return }
        #expect(files.count == 3 && files.first == saved)
        #expect(await h.transport.paths() == ["/0.png", "/1.png", "/1.png", "/2.png"])
        try await manager.shutdown()
    }

    @Test func reloadedManifestKeepsPartsAndRetryStillSkipsThem() async throws {
        let h = try Harness(steps: [.success, .fail(.notFound)], resolvers: [FixtureResolver(.x, count: 3)])
        defer { try? h.cleanup() }
        let manager = try h.manager(), job = try await manager.enqueue(link: post)
        _ = try await waitFor(manager, id: job.id)
        let before = try #require(try await manager.history().first?.parts)
        try await manager.shutdown()
        // Simulate an OS termination while the retry was running: the row is restored as interrupted.
        var disk = try h.store.load(); disk.tasks[0].state = .resolving; try h.store.save(disk)
        let restored = try h.manager()
        let record = try #require(try await restored.history().first)
        #expect(record.state == .interrupted && record.parts == before)
        #expect(await queueSnapshot(restored).tasks.first?.parts == before)
        let file = try #require(before.files.first)
        #expect(FileManager.default.fileExists(atPath: try await restored.fileURL(for: file).path))
        // The link is supplied again (as the app does), then only the two missing images are downloaded.
        #expect(try await restored.enqueue(link: post).disposition == .retryRequired)
        try await restored.retry(job.id)
        guard case .completed(let files) = try await waitFor(restored, id: job.id) else { Issue.record("Retry did not complete"); return }
        #expect(files.count == 3 && files.first == file)
        #expect(await h.transport.paths() == ["/0.png", "/1.png", "/1.png", "/2.png"])
        try await restored.shutdown()
    }

    @Test func manifestWithoutPartFieldsStillLoads() async throws {
        let h = try Harness(resolvers: [FixtureResolver(.x, count: 2)]); defer { try? h.cleanup() }
        let manager = try h.manager(), job = try await manager.enqueue(link: post)
        let files = try await waitFor(manager, id: job.id).files
        try await manager.shutdown()
        // Strip the fields added on 2026-12-05: optional fields are omitted when nil, as in older manifests.
        var legacy = try h.store.load()
        for index in legacy.tasks.indices { legacy.tasks[index].parts = nil; legacy.tasks[index].partTotal = nil }
        let data = try JSONEncoder().encode(legacy), text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("\"parts\"") && !text.contains("\"partTotal\""))
        let root = h.root.appendingPathComponent("legacy-store")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try data.write(to: root.appendingPathComponent("manifest.json"))
        let decoded = try DiskManifestStore(root: root).load()
        #expect(decoded.tasks.first?.parts == nil && decoded.tasks.first?.partTotal == nil)
        try h.store.save(decoded)
        let restored = try h.manager()
        let record = try #require(try await restored.history().first)
        #expect(record.state == .completed(files: files) && record.parts == nil)
        for file in files { #expect(FileManager.default.fileExists(atPath: try await restored.fileURL(for: file).path)) }
        // An old completed task with a lost file has no part records: its retry downloads everything, as before.
        try FileManager.default.removeItem(at: try await restored.fileURL(for: files[1]))
        #expect(try await restored.enqueue(link: post).disposition == .retryRequired)
        try await restored.retry(job.id)
        guard case .completed(let again) = try await waitFor(restored, id: job.id) else { Issue.record("Retry did not complete"); return }
        #expect(again.count == 2)
        #expect(await h.transport.paths() == ["/0.png", "/1.png", "/0.png", "/1.png"])
        // Both generations of outputs stay owned, so deleting the task reaches every file.
        let deleted = try await restored.deleteFiles(for: job.id)
        #expect(deleted.fullyDeleted && deleted.deleted.count == 3 && deleted.alreadyMissing == [files[1]])
        try await restored.shutdown()
    }

    @Test func legacyCompletedTaskKeepsSurvivingFilesExportableWhenRetryFails() async throws {
        // Three files the first time, then the retry saves /0.png again and fails on /1.png.
        let h = try Harness(steps: [.success, .success, .success, .success, .fail(.notFound)],
                            resolvers: [FixtureResolver(.x, count: 3)])
        defer { try? h.cleanup() }
        let manager = try h.manager(), job = try await manager.enqueue(link: post)
        let files = try await waitFor(manager, id: job.id).files
        #expect(files.count == 3)
        try await manager.shutdown()
        // Completed before per-file saving: no part records.
        var legacy = try h.store.load()
        for index in legacy.tasks.indices { legacy.tasks[index].parts = nil; legacy.tasks[index].partTotal = nil }
        try h.store.save(legacy)
        let restored = try h.manager()
        try FileManager.default.removeItem(at: try await restored.fileURL(for: files[2]))
        #expect(try await restored.enqueue(link: post).disposition == .retryRequired)
        try await restored.retry(job.id)
        #expect(try await waitFor(restored, id: job.id) == .failed(.notFound))
        let parts = try #require(await queueSnapshot(restored).tasks.first?.parts)
        // The surviving old copies of files 0 and 1 stay exportable next to the part saved by the failed retry.
        #expect(parts.files.contains(files[0]) && parts.files.contains(files[1]) && !parts.files.contains(files[2]))
        #expect(parts.completed == 1 && parts.files.count == 3)
        for file in parts.files { #expect(FileManager.default.fileExists(atPath: try await restored.fileURL(for: file).path)) }
        try await restored.shutdown()
    }

    @Test func legacyTaskThatAlreadyFailedOffersItsSurvivingFiles() async throws {
        let h = try Harness(resolvers: [FixtureResolver(.x, count: 3)]); defer { try? h.cleanup() }
        let manager = try h.manager(), job = try await manager.enqueue(link: post)
        let files = try await waitFor(manager, id: job.id).files
        let lost = try await manager.fileURL(for: files[2])
        try await manager.shutdown()
        // As a version before per-file saving left it: the task failed later (for example its retry), it has no
        // part records, and it still owns the files of its earlier completion, one of which is gone.
        var legacy = try h.store.load()
        for index in legacy.tasks.indices {
            legacy.tasks[index].parts = nil; legacy.tasks[index].partTotal = nil; legacy.tasks[index].state = .failed(.network)
        }
        try h.store.save(legacy)
        try FileManager.default.removeItem(at: lost)
        let restored = try h.manager()
        let parts = try #require(await queueSnapshot(restored).tasks.first?.parts)
        #expect(parts.files == [files[0], files[1]] && parts.completed == 0 && parts.total == nil)
        for file in parts.files { #expect(FileManager.default.fileExists(atPath: try await restored.fileURL(for: file).path)) }
        try await restored.shutdown()
    }

    @Test func completedTaskWithLostFileRetriesOnlyThatPart() async throws {
        let h = try Harness(resolvers: [FixtureResolver(.x, count: 2)]); defer { try? h.cleanup() }
        let manager = try h.manager(), job = try await manager.enqueue(link: post)
        let files = try await waitFor(manager, id: job.id).files
        try FileManager.default.removeItem(at: try await manager.fileURL(for: files[1]))
        #expect(try await manager.enqueue(link: post).disposition == .retryRequired)
        try await manager.retry(job.id)
        guard case .completed(let again) = try await waitFor(manager, id: job.id) else { Issue.record("Retry did not complete"); return }
        #expect(again.count == 2 && again[0] == files[0] && again[1] != files[1])
        #expect(await h.transport.paths() == ["/0.png", "/1.png", "/1.png"])
        try await manager.shutdown()
    }

    @Test func ugoiraIsAssembledOnlyFromAllFramesOfOneAttempt() async throws {
        let assembler = FakeAssembler()
        let h = try Harness(steps: [.success, .fail(.notFound)], resolvers: [FixtureResolver(.pixiv, count: 2, ugoira: true)],
                            assembler: assembler)
        defer { try? h.cleanup() }
        let zip = fixtureZip // Structurally complete: downloads are checked as whole ZIP files (2026-12-10).
        await h.transport.setPayload(zip)
        for path in ["/0.png", "/1.png"] {
            await h.transport.setHeader(path: path, status: 200, headers: ["content-type": "application/zip", "content-length": String(zip.count)])
        }
        let manager = try h.manager(), job = try await manager.enqueue(link: URL(string: "https://www.pixiv.net/artworks/123")!)
        #expect(try await waitFor(manager, id: job.id) == .failed(.notFound))
        #expect(await assembler.lastJob()?.inputs == nil)
        let parts = try #require(await queueSnapshot(manager).tasks.first?.parts)
        #expect(parts.completed == 0 && parts.total == 1 && parts.files.isEmpty)
        #expect(try h.store.load().ownership.isEmpty)
        try await manager.retry(job.id)
        guard case .completed(let files) = try await waitFor(manager, id: job.id) else { Issue.record("Retry did not complete"); return }
        #expect(files.count == 1 && files.first?.fileName.hasSuffix(".gif") == true)
        #expect(await assembler.lastJob()?.inputs == 2)
        // The frame archive downloaded before the failure is not reused: the GIF needs every frame from one attempt.
        #expect(await h.transport.paths() == ["/0.png", "/1.png", "/0.png", "/1.png"])
        try await manager.shutdown()
    }
}
