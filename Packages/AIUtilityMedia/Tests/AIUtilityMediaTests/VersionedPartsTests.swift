import Foundation
import Testing
@testable import AIUtilityMedia

/// Pixiv-like work: one item per page, one file each. Pages can be reordered, replaced, added or removed between
/// resolutions while item IDs ("work-p0", ...) and the variant stay the same. A page is "path" or "path#version": the
/// part after `#` is the trusted content version (default: the path itself); `trusted: false` states none.
final class PagedResolver: MediaResolver, @unchecked Sendable {
    let source: MediaSource = .x
    private let lock = NSLock()
    private var pages: [String]
    private let trusted: Bool
    init(_ pages: [String], trusted: Bool = true) { self.pages = pages; self.trusted = trusted }
    func setPages(_ value: [String]) { lock.withLock { pages = value } }
    func canResolve(_ url: URL) -> Bool { URLSafety.source(url) == source }
    func resolve(_ url: URL) async throws(MediaError) -> [MediaItem] {
        let count = lock.withLock { pages.count }
        let variant = try MediaVariant(id: "original", kind: .image, qualityLabel: "Fixture", fileExtension: "png")
        var items: [MediaItem] = []
        for index in 0..<count {
            items.append(try MediaItem(id: MediaItemID(source: source, value: "work-p\(index)"), title: "Fixture", variants: [variant]))
        }
        return items
    }
    func prepare(item: MediaItem, variantID: String, options: SiteOptions) async throws(MediaError) -> MediaTransferPlan {
        guard let variant = item.variants.first(where: { $0.id == variantID }),
              let index = Int(item.id.value.dropFirst("work-p".count)) else { throw .invalidSelection }
        let path: String? = lock.withLock { index < pages.count ? pages[index] : nil }
        guard let path else { throw .invalidSelection }
        let fields = path.split(separator: "#", maxSplits: 1).map(String.init)
        let component = try MediaComponent(id: "file", url: URL(string: "https://media.example.org" + fields[0])!,
                                           contentVersion: trusted ? (fields.count > 1 ? fields[1] : fields[0]) : nil)
        return try MediaTransferPlan(itemID: item.id, variant: variant, effectiveOptions: options.effective(source: source),
                                     components: [component])
    }
}

/// Review 2026-12-09 P1-01: a retry reuses a saved part only while it is the same resource version, so a changed
/// work is never completed from parts of two versions; parts it no longer uses stay owned and reachable (P2-01).
struct VersionedPartsTests {
    private let post = URL(string: "https://x.com/example/status/123")!

    @Test func reorderedWorkIsDownloadedAgainInsteadOfMixingVersions() async throws {
        let resolver = PagedResolver(["/a.png", "/b.png", "/c.png"])
        let h = try Harness(steps: [.success, .fail(.notFound)], resolvers: [resolver]); defer { try? h.cleanup() }
        let manager = try h.manager(), job = try await manager.enqueue(link: post)
        #expect(try await waitFor(manager, id: job.id) == .failed(.notFound))
        let old = try #require(await queueSnapshot(manager).tasks.first?.parts?.files.first)
        #expect(try h.store.load().tasks.first?.parts?.allSatisfy { $0.version != nil } == true)
        // Same item IDs and variant, but page 1 is now the old page 3: the saved first page no longer matches.
        resolver.setPages(["/c.png", "/a.png", "/b.png"])
        try await manager.retry(job.id)
        guard case .completed(let files) = try await waitFor(manager, id: job.id) else { Issue.record("Retry did not complete"); return }
        #expect(files.count == 3 && !files.contains(old))
        #expect(await h.transport.paths() == ["/a.png", "/b.png", "/c.png", "/a.png", "/b.png"])
        let task = try #require(await queueSnapshot(manager).tasks.first)
        #expect(task.parts?.completed == 3 && task.parts?.files == files)
        // The earlier page is kept apart from the result, still owned and exportable.
        #expect(task.retainedFiles == [old])
        #expect(try await manager.history().first?.retainedFiles == [old])
        #expect(FileManager.default.fileExists(atPath: try await manager.fileURL(for: old).path))
        let owned = try #require(try h.store.load().ownership[job.id.rawValue.uuidString]?.files)
        #expect(Set(owned) == Set(files + [old]))
        // Deleting removes exactly what the row shows: the result and the retained file (P2-05).
        let deleted = try await manager.deleteFiles(for: job.id)
        #expect(deleted.fullyDeleted && Set(deleted.deleted) == Set(files + [old]))
        try await manager.shutdown()
    }

    @Test func replacedPageIsDownloadedAgainAndUnchangedPagesAreKept() async throws {
        let resolver = PagedResolver(["/a.png", "/b.png", "/c.png"])
        let h = try Harness(steps: [.success, .success, .fail(.notFound)], resolvers: [resolver]); defer { try? h.cleanup() }
        let manager = try h.manager(), job = try await manager.enqueue(link: post)
        #expect(try await waitFor(manager, id: job.id) == .failed(.notFound))
        let saved = try #require(await queueSnapshot(manager).tasks.first?.parts?.files)
        #expect(saved.count == 2)
        resolver.setPages(["/a.png", "/b2.png", "/c.png"])
        try await manager.retry(job.id)
        guard case .completed(let files) = try await waitFor(manager, id: job.id) else { Issue.record("Retry did not complete"); return }
        #expect(files.count == 3 && files[0] == saved[0] && files[1] != saved[1])
        #expect(await h.transport.paths() == ["/a.png", "/b.png", "/c.png", "/b2.png", "/c.png"])
        #expect(await queueSnapshot(manager).tasks.first?.retainedFiles == [saved[1]])
        try await manager.shutdown()
    }

    @Test func removedMiddlePageShiftsLaterPagesAndThoseAreDownloadedAgain() async throws {
        let resolver = PagedResolver(["/a.png", "/b.png", "/c.png"])
        let h = try Harness(steps: [.success, .success, .fail(.notFound)], resolvers: [resolver]); defer { try? h.cleanup() }
        let manager = try h.manager(), job = try await manager.enqueue(link: post)
        _ = try await waitFor(manager, id: job.id)
        let saved = try #require(await queueSnapshot(manager).tasks.first?.parts?.files)
        resolver.setPages(["/a.png", "/c.png"])
        try await manager.retry(job.id)
        guard case .completed(let files) = try await waitFor(manager, id: job.id) else { Issue.record("Retry did not complete"); return }
        #expect(files.count == 2 && files[0] == saved[0] && !files.contains(saved[1]))
        #expect(await h.transport.paths() == ["/a.png", "/b.png", "/c.png", "/c.png"])
        let task = try #require(await queueSnapshot(manager).tasks.first)
        #expect(task.parts?.total == 2 && task.retainedFiles == [saved[1]])
        try await manager.shutdown()
    }

    @Test func addedPagesAreDownloadedAndUnchangedPagesKept() async throws {
        let resolver = PagedResolver(["/a.png", "/b.png"])
        let h = try Harness(steps: [.success, .fail(.notFound)], resolvers: [resolver]); defer { try? h.cleanup() }
        let manager = try h.manager(), job = try await manager.enqueue(link: post)
        _ = try await waitFor(manager, id: job.id)
        let first = try #require(await queueSnapshot(manager).tasks.first?.parts?.files.first)
        resolver.setPages(["/a.png", "/b.png", "/c.png"])
        try await manager.retry(job.id)
        guard case .completed(let files) = try await waitFor(manager, id: job.id) else { Issue.record("Retry did not complete"); return }
        #expect(files.count == 3 && files[0] == first)
        #expect(await h.transport.paths() == ["/a.png", "/b.png", "/b.png", "/c.png"])
        #expect(await queueSnapshot(manager).tasks.first?.retainedFiles == nil)
        try await manager.shutdown()
    }

    @Test func partsSavedBeforeVersionsAreDownloadedAgainAndKeptReachable() async throws {
        let h = try Harness(steps: [.success, .fail(.notFound)], resolvers: [FixtureResolver(.x, count: 3)])
        defer { try? h.cleanup() }
        let manager = try h.manager(), job = try await manager.enqueue(link: post)
        _ = try await waitFor(manager, id: job.id)
        let before = try #require(try await manager.history().first?.parts)
        let old = try #require(before.files.first)
        try await manager.shutdown()
        // As saved by the 2026-12-05 format: part records without a version.
        var legacy = try h.store.load()
        legacy.tasks[0].parts = legacy.tasks[0].parts?.map { StoredPart(key: $0.key, files: $0.files) }
        let data = try JSONEncoder().encode(legacy), text = String(decoding: data, as: UTF8.self)
        #expect(text.contains("\"parts\"") && !text.contains("\"version\""))
        let root = h.root.appendingPathComponent("legacy-store")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try data.write(to: root.appendingPathComponent("manifest.json"))
        let decoded = try DiskManifestStore(root: root).load()
        #expect(decoded.tasks.first?.parts?.count == 1 && decoded.tasks.first?.parts?.first?.version == nil)
        try h.store.save(decoded)
        let restored = try h.manager()
        #expect(try await restored.history().first?.parts == before)
        #expect(FileManager.default.fileExists(atPath: try await restored.fileURL(for: old).path))
        // Its version cannot be verified, so the retry downloads that part again rather than trusting it.
        #expect(try await restored.enqueue(link: post).disposition == .retryRequired)
        try await restored.retry(job.id)
        guard case .completed(let files) = try await waitFor(restored, id: job.id) else { Issue.record("Retry did not complete"); return }
        #expect(files.count == 3 && !files.contains(old))
        #expect(await h.transport.paths() == ["/0.png", "/1.png", "/0.png", "/1.png", "/2.png"])
        #expect(await queueSnapshot(restored).tasks.first?.retainedFiles == [old])
        #expect(FileManager.default.fileExists(atPath: try await restored.fileURL(for: old).path))
        #expect(try h.store.load().ownershipConflicts().isEmpty)
        try await restored.shutdown()
    }
}
