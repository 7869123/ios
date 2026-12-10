import Foundation
import Testing
@testable import AIUtilityMedia

// Regression tests for the Media items of the 2026-12-10 review (P2-08 … P2-13, P3-01 … P3-09, P3-16, P3-17).
// Offline fixtures only: example.org hosts, invented IDs.

private let bilibiliView = """
{"code":0,"message":"0","data":{"bvid":"BV1xx411c7mD","aid":1,"title":"Sample video",
 "pages":[{"cid":1001,"page":1,"part":"Opening","duration":30}]}}
"""
private let bilibiliPlayURL = "https://api.bilibili.com/x/player/playurl?bvid=BV1xx411c7mD&cid=1001&qn=64&fnval=1&fnver=0&platform=html5"
private let bilibiliPrimary = "https://upos-sz-primary.bilivideo.com/upgcxcode/sample.mp4"
private let bilibiliBackup = "https://upos-sz-backup.bilivideo.com/upgcxcode/sample.mp4"

private func structure(_ format: MediaFormat, _ bytes: [UInt8], in h: Harness) throws -> Bool {
    let url = h.root.appendingPathComponent("structure-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: h.root, withIntermediateDirectories: true)
    try Data(bytes).write(to: url)
    return try format.isStructurallyComplete(url, size: Int64(bytes.count))
}

struct ReviewFollowUpTests {
    // MARK: P2-08 short links keep every option until the real site is known

    @Test func shortLinkKeepsArchiveOptionUntilResolved() async throws {
        let h = try Harness(resolvers: [FixtureResolver(.pixiv, ugoira: true)], assembler: FakeAssembler())
        defer { try? h.cleanup() }
        await h.transport.setPayload(fixtureZip)
        await h.transport.setHeader(path: "/0.png", status: 200,
                                    headers: ["content-type": "application/zip", "content-length": String(fixtureZip.count)])
        await h.transport.setHeader(path: "/short", status: 302, headers: ["location": "https://www.pixiv.net/artworks/123"])
        let manager = try h.manager(), link = URL(string: "https://t.co/short")!
        let first = try await manager.enqueue(link: link)
        guard case .completed(let gif) = try await waitFor(manager, id: first.id) else { Issue.record("GIF task failed"); return }
        #expect(gif.map { ($0.fileName as NSString).pathExtension } == ["gif"])
        // The same short link with "keep archive" is another delivery, not the GIF-only result.
        let second = try await manager.enqueue(link: link, options: SiteOptions(pixiv: .init(keepUgoiraArchive: true)))
        #expect(second.disposition == .created && second.id != first.id)
        guard case .completed(let both) = try await waitFor(manager, id: second.id) else { Issue.record("Archive task failed"); return }
        #expect(both.map { ($0.fileName as NSString).pathExtension }.sorted() == ["gif", "zip"])
        try await manager.shutdown()
    }

    // MARK: P2-09 an unusable ?p= is an input error

    @Test func invalidBilibiliPartFailsBeforeAnyRequest() async throws {
        let h = try Harness(sites: [.bilibili]); defer { try? h.cleanup() }
        await h.env.client.begin()
        await expectError(.invalidInput) {
            _ = try await h.env.router.resolve(URL(string: "https://www.bilibili.com/video/BV1xx411c7mD?p=0")!)
        }
        #expect(await h.transport.counts().downloads == 0)
    }

    // MARK: P2-10 site media hosts hold for every redirect hop

    @Test func redirectsStayOnTheSiteMediaHostsAndDropForeignContext() async throws {
        let h = try Harness(); defer { try? h.cleanup() }
        await h.env.client.begin()
        let destination = h.files.base.cache.appendingPathComponent("probe.part")
        await h.transport.setHeader(path: "/away.zip", status: 302, headers: ["location": "https://cdn.example.org/away.zip"])
        await expectError(.parsingChanged) {
            _ = try await h.env.client.download(URL(string: "https://i.pximg.net/away.zip")!, hosts: .pixivImage, site: .pixiv,
                                                to: destination, limit: 1_000_000, progress: { _, _ in })
        }
        #expect(await h.transport.downloadedURLs() == ["https://i.pximg.net/away.zip"])
        await h.transport.setHeader(path: "/moved.png", status: 302, headers: ["location": "https://i.pximg.net/final.png"])
        let response = try await h.env.client.download(URL(string: "https://i.pximg.net/moved.png")!,
                                                       context: RequestContext(referer: "https://www.pixiv.net/"),
                                                       hosts: .pixivImage, site: .pixiv, to: destination, limit: 1_000_000,
                                                       progress: { _, _ in })
        #expect(response.status == 200 && response.finalURL.path == "/final.png")
        // Without a site media rule, the site's Referer is not carried to another host.
        await h.transport.setHeader(path: "/start", status: 302, headers: ["location": "https://other.example.org/end"])
        _ = try await h.env.client.headers(URL(string: "https://api.example.org/start")!,
                                           context: RequestContext(referer: "https://www.example.org/"))
        #expect(await h.transport.sentReferers().suffix(2) == ["https://www.example.org/", nil])
    }

    // MARK: P2-11 truncated or inconsistent media is not completed

    @Test func truncatedFileWithValidSignatureIsRejected() async throws {
        let h = try Harness(); defer { try? h.cleanup() }
        await h.transport.setPayload(png.dropLast(12)) // No IEND chunk; Content-Length matches the short body.
        let manager = try h.manager(), job = try await manager.enqueue(link: mediaURL)
        #expect(try await waitFor(manager, id: job.id) == .failed(.integrityMismatch))
        #expect(try h.store.load().ownership.isEmpty)
        try await manager.shutdown()
    }

    @Test func containerChecksAcceptWholeFilesAndRefuseCutOnes() throws {
        let h = try Harness(); defer { try? h.cleanup() }
        let pngBytes = [UInt8](png)
        #expect(try structure(.png, pngBytes, in: h))
        #expect(try !structure(.png, Array(pngBytes.dropLast(12)), in: h))
        let mp4 = [UInt8](fixtureMP4)
        #expect(try structure(.mp4, mp4, in: h))
        #expect(try !structure(.mp4, Array(mp4.dropLast(4)), in: h))
        #expect(try !structure(.mp4, Array(mp4.prefix(16)), in: h)) // ftyp only, no movie box
        let zip = [UInt8](fixtureZip)
        #expect(try structure(.zip, zip, in: h))
        #expect(try !structure(.zip, Array(zip.dropLast(1)), in: h))
        #expect(try !structure(.zip, [0x50, 0x4b, 0x03, 0x04] + [UInt8](repeating: 0, count: 60), in: h))
        var jpeg: [UInt8] = [0xFF, 0xD8, 0xFF, 0xDB, 0x00, 0x04, 0x00, 0x00, 0xFF, 0xDA, 0x00, 0x02]
        jpeg += [0x12, 0xFF, 0x00, 0x34, 0xFF, 0xD0, 0x56]
        #expect(try !structure(.jpeg, jpeg, in: h))
        #expect(try structure(.jpeg, jpeg + [0xFF, 0xD9], in: h))
        var gif: [UInt8] = Array("GIF89a".utf8) + [1, 0, 1, 0, 0, 0, 0]
        gif += [0x2C, 0, 0, 0, 0, 1, 0, 1, 0, 0, 2, 1, 0x44, 0]
        #expect(try !structure(.gif, gif, in: h))
        #expect(try structure(.gif, gif + [0x3B], in: h))
        var webp: [UInt8] = Array("RIFF".utf8) + [12, 0, 0, 0] + Array("WEBP".utf8)
        webp += Array("VP8L".utf8) + [0, 0, 0, 0]
        #expect(try structure(.webp, webp, in: h))
        #expect(try !structure(.webp, Array(webp.dropLast(2)), in: h))
    }

    // MARK: P2-11 exact site size and P3-08 backup address

    /// `declared`: the Content-Length the backup CDN answers with (nil: none, as before).
    private func bilibiliHarness(size: Int, declared: Int? = nil) async throws -> Harness {
        let h = try Harness(policy: .init(minimumRequestInterval: 0, maxRetries: 0, minimumFreeBytes: 0), sites: [.bilibili])
        await h.transport.setBody("https://api.bilibili.com/x/web-interface/view?bvid=BV1xx411c7mD", data: siteJSON(bilibiliView))
        await h.transport.setBody(bilibiliPlayURL, data: siteJSON("""
        {"code":0,"data":{"durl":[{"order":1,"size":\(size),"url":"\(bilibiliPrimary)",
         "backup_url":["https://elsewhere.example.org/sample.mp4","\(bilibiliBackup)"]}]}}
        """))
        await h.transport.setBody(bilibiliPrimary, status: 404, data: Data(), contentType: "text/html")
        await h.transport.setBody(bilibiliBackup, data: fixtureMP4, contentType: "video/mp4",
                                  headers: declared.map { ["content-length": String($0)] } ?? [:])
        return h
    }

    @Test func failedPrimaryAddressFallsBackToBackupWithinOneAttempt() async throws {
        let h = try await bilibiliHarness(size: fixtureMP4.count); defer { try? h.cleanup() }
        let manager = try h.manager()
        let job = try await manager.enqueue(link: URL(string: "https://www.bilibili.com/video/BV1xx411c7mD")!)
        guard case .completed(let files) = try await waitFor(manager, id: job.id) else { Issue.record("Backup was not used"); return }
        #expect(files.count == 1 && files.first?.bytes == Int64(fixtureMP4.count))
        // The backup outside the site's video hosts is skipped; no retry attempt was needed (maxRetries 0).
        #expect(await h.transport.downloadedURLs().suffix(2) == [bilibiliPrimary, bilibiliBackup])
        try await manager.shutdown()
    }

    // durl.size is not verified against the live site: on its own (no Content-Length, or one that says otherwise) it
    // must never fail a download; it counts only when the CDN declares the same total.
    @Test func siteStatedSizeAloneNeverFailsADownload() async throws {
        for declared in [nil, fixtureMP4.count] {
            let h = try await bilibiliHarness(size: fixtureMP4.count + 1, declared: declared); defer { try? h.cleanup() }
            let manager = try h.manager()
            let job = try await manager.enqueue(link: URL(string: "https://www.bilibili.com/video/BV1xx411c7mD")!)
            guard case .completed(let files) = try await waitFor(manager, id: job.id) else {
                Issue.record("Unconfirmed stated size failed the download (declared: \(String(describing: declared)))"); continue
            }
            #expect(files.first?.bytes == Int64(fixtureMP4.count))
            try await manager.shutdown()
        }
    }

    @Test func siteStatedSizeConfirmedByTheResponseMustMatch() async throws {
        let h = try await bilibiliHarness(size: fixtureMP4.count + 1, declared: fixtureMP4.count + 1); defer { try? h.cleanup() }
        let manager = try h.manager()
        let job = try await manager.enqueue(link: URL(string: "https://www.bilibili.com/video/BV1xx411c7mD")!)
        #expect(try await waitFor(manager, id: job.id) == .failed(.integrityMismatch))
        #expect(try h.store.load().ownership.isEmpty)
        try await manager.shutdown()
        func response(_ headers: [String: String]) -> WireResponse { WireResponse(status: 200, headers: headers, finalURL: mediaURL) }
        #expect(DownloadManager.statedSizeMismatch(100, size: 99, response: response(["content-length": "100"])))
        #expect(DownloadManager.statedSizeMismatch(100, size: 99, response: response(["content-range": "bytes 0-98/100"])))
        #expect(!DownloadManager.statedSizeMismatch(100, size: 100, response: response(["content-length": "100"])))
        #expect(!DownloadManager.statedSizeMismatch(100, size: 99, response: response(["content-length": "99"])))
        #expect(!DownloadManager.statedSizeMismatch(100, size: 99, response: response(["content-range": "bytes 0-98/*"])))
        #expect(!DownloadManager.statedSizeMismatch(100, size: 99, response: response([:])))
        #expect(!DownloadManager.statedSizeMismatch(nil, size: 99, response: response(["content-length": "100"])))
    }

    // MARK: P2-12 throttling reaches later tasks and the whole site

    @Test func status412WaitIsKeptForLaterTasks() async throws {
        let h = try Harness(policy: .init(minimumRequestInterval: 0, maxRetries: 0, minimumFreeBytes: 0)); defer { try? h.cleanup() }
        await h.transport.setHeader(path: "/blocked.png", status: 412, headers: ["retry-after": "60"])
        let manager = try h.manager()
        let blocked = try await manager.enqueue(link: URL(string: "https://media.example.org/blocked.png")!)
        #expect(try await waitFor(manager, id: blocked.id) == .failed(.rateLimited(retryAfter: 60)))
        let next = try await manager.enqueue(link: URL(string: "https://media.example.org/next.png")!)
        guard case .completed = try await waitFor(manager, id: next.id) else { Issue.record("Next task failed"); return }
        #expect(h.clock.delays().contains { $0 > 59 && $0 <= 60 })
        try await manager.shutdown()
    }

    @Test func throttlingIsSharedBySiteHostsButNotOtherOrigins() async throws {
        let h = try Harness(policy: .init(minimumRequestInterval: 0, minimumFreeBytes: 0)); defer { try? h.cleanup() }
        await h.env.client.begin()
        await h.transport.setHeader(path: "/api", status: 412, headers: ["retry-after": "30"])
        await expectError(.rateLimited(retryAfter: 30)) {
            _ = try await h.env.client.headers(URL(string: "https://api.example.org/api")!, site: .pixiv)
        }
        _ = try await h.env.client.headers(URL(string: "https://cdn.example.org/file")!, site: .pixiv)
        _ = try await h.env.client.headers(URL(string: "https://elsewhere.example.org/file")!)
        #expect(h.clock.delays() == [0, 30, 0])
        #expect(NetworkClient.throttleDelay(WireResponse(status: 412, headers: [:], finalURL: mediaURL)) == NetworkClient.fallbackThrottle)
        #expect(NetworkClient.throttleDelay(WireResponse(status: 503, headers: [:], finalURL: mediaURL)) == nil)
        #expect(NetworkClient.throttleDelay(WireResponse(status: 503, headers: ["retry-after": "7"], finalURL: mediaURL)) == 7)
    }

    // MARK: P2-13 a stalled DNS lookup does not hold the queue

    @Test func stalledLookupReturnsOnCancellationAtTheTaskDeadline() async throws {
        let validator = PublicDNSValidator(timeout: 30) { _ in Thread.sleep(forTimeInterval: 3); return ["203.0.113.7"] }
        let client = NetworkClient(policy: DownloadPolicy(minimumRequestInterval: 0, minimumFreeBytes: 0), transport: FixtureTransport(),
                                   validator: validator, clock: TestClock())
        await client.begin()
        let start = ContinuousClock.now
        await expectError(.timeout) { _ = try await mediaDeadline(0.2) { try await client.headers(mediaURL) } }
        #expect(ContinuousClock.now - start < .seconds(2))
    }

    @Test func lookupHasItsOwnDeadline() async throws {
        let validator = PublicDNSValidator(timeout: 0.2) { _ in Thread.sleep(forTimeInterval: 3); return [] }
        let start = ContinuousClock.now
        await expectError(.timeout) { try await validator.validate(mediaURL) }
        #expect(ContinuousClock.now - start < .seconds(2))
        let quick = PublicDNSValidator(timeout: 5) { _ in ["203.0.113.7"] }
        try await quick.validate(mediaURL)
        let local = PublicDNSValidator(timeout: 5) { _ in ["192.168.1.1"] }
        await expectError(.invalidURL) { try await local.validate(mediaURL) }
    }

    // MARK: P3-01 capabilities follow the configuration

    @Test func capabilitiesReportAssemblyOnlyWithAssembler() async throws {
        let plain = try Harness(); defer { try? plain.cleanup() }
        let without = try plain.manager()
        #expect(await without.capabilities().assemblies == ["passthrough"])
        let assembled = try Harness(assembler: FakeAssembler()); defer { try? assembled.cleanup() }
        let withAssembler = try assembled.manager()
        #expect(await withAssembler.capabilities().assemblies == ["passthrough", "ugoiraToGIF"])
    }

    // MARK: P3-02 completion moves updatedAt

    @Test func completionUpdatesTimestamp() async throws {
        let gate = TransferGate(), h = try Harness(steps: [.gate(gate)]); defer { try? h.cleanup() }
        let manager = try h.manager(), job = try await manager.enqueue(link: mediaURL)
        await gate.waitUntilEntered()
        let mark = Date()
        await gate.release()
        guard case .completed = try await waitFor(manager, id: job.id) else { Issue.record("Task failed"); return }
        let record = try #require(try await manager.history().first)
        #expect(record.updatedAt >= mark && record.updatedAt >= record.createdAt)
        try await manager.shutdown()
    }

    // MARK: P3-03 memory-only data of finished rows is released

    @Test func duplicateAndDeletedRowsReleaseLinksAndTitles() async throws {
        let h = try Harness(resolvers: [FixtureResolver(.pixiv)]); defer { try? h.cleanup() }
        let manager = try h.manager(), url = URL(string: "https://www.pixiv.net/artworks/123")!
        let first = try await manager.enqueue(link: url)
        _ = try await waitFor(manager, id: first.id)
        let second = try await manager.enqueue(link: url, options: SiteOptions(pixiv: .init(keepUgoiraArchive: true)))
        #expect(try await waitFor(manager, id: second.id) == .duplicate(existing: first.id))
        let held = await manager.runtimeCounts()
        #expect(held.inputs == 0 && held.titles == 2)
        #expect(try await manager.deleteFiles(for: first.id).fullyDeleted)
        #expect(try await manager.history().isEmpty)
        let released = await manager.runtimeCounts()
        #expect(released.inputs == 0 && released.titles == 0)
        try await manager.shutdown()
    }

    // MARK: P3-04 / P3-07 caches left behind are cleaned

    @Test func failedSuccessCleanupIsRetriedLater() async throws {
        let h = try Harness(); defer { try? h.cleanup() }
        let manager = try h.manager()
        h.files.failCleanup(2) // The cleanup after success and the immediate retry both fail.
        let first = try await manager.enqueue(link: mediaURL)
        guard case .completed = try await waitFor(manager, id: first.id) else { Issue.record("Task failed"); return }
        let attempt = try #require(await queueSnapshot(manager).tasks.first?.attemptID)
        let folder = h.files.base.cache.appendingPathComponent(first.id.rawValue.uuidString + "-" + attempt.uuidString)
        #expect(FileManager.default.fileExists(atPath: folder.path))
        let second = try await manager.enqueue(link: URL(string: "https://media.example.org/second.png")!)
        _ = try await waitFor(manager, id: second.id)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        try await manager.shutdown()
    }

    @Test func startupRemovesLeftoverAttemptFoldersAndMetadataFiles() throws {
        let h = try Harness(); defer { try? h.cleanup() }
        let cache = h.files.base.cache
        let leftover = cache.appendingPathComponent(UUID().uuidString + "-" + UUID().uuidString, isDirectory: true)
        let other = cache.appendingPathComponent("not-an-attempt", isDirectory: true)
        let metadata = cache.appendingPathComponent("metadata", isDirectory: true)
        for folder in [leftover, other, metadata] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try png.write(to: leftover.appendingPathComponent("stale.part"))
        try Data("{}".utf8).write(to: metadata.appendingPathComponent("meta-leftover"))
        _ = try h.manager()
        #expect(!FileManager.default.fileExists(atPath: leftover.path))
        #expect(FileManager.default.fileExists(atPath: other.path))
        #expect(!FileManager.default.fileExists(atPath: metadata.appendingPathComponent("meta-leftover").path))
    }

    @Test func metadataRequestLeavesNoFile() async throws {
        let h = try Harness(); defer { try? h.cleanup() }
        await h.env.client.begin()
        await h.transport.setBody("https://api.example.org/meta", data: siteJSON("{}"))
        _ = try await h.env.client.fetchJSON(URL(string: "https://api.example.org/meta")!)
        let metadata = h.files.base.cache.appendingPathComponent("metadata", isDirectory: true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: metadata.path).isEmpty)
    }

    // MARK: P3-05 free-space margin is bounded

    @Test func extremeFreeSpaceMarginIsRejected() {
        #expect(throws: MediaError.invalidInput) { try DownloadPolicy(minimumFreeBytes: .max).validate() }
        #expect(throws: MediaError.invalidInput) {
            try DownloadPolicy(minimumFreeBytes: DownloadPolicy.maxMinimumFreeBytes + 1).validate()
        }
        #expect(throws: MediaError.invalidInput) { _ = try DownloadConfiguration(policy: DownloadPolicy(minimumFreeBytes: .max)) }
        #expect(throws: Never.self) { try DownloadPolicy(minimumFreeBytes: DownloadPolicy.maxMinimumFreeBytes).validate() }
    }

    // MARK: P3-06 emptied folders go with the files

    @Test func deletingFilesRemovesEmptiedTaskFolders() async throws {
        let h = try Harness(resolvers: [FixtureResolver(.x, count: 2)]); defer { try? h.cleanup() }
        let manager = try h.manager(), job = try await manager.enqueue(link: URL(string: "https://x.com/example/status/123")!)
        #expect(try await waitFor(manager, id: job.id).files.count == 2)
        let outputs = h.files.base.root.appendingPathComponent("outputs", isDirectory: true)
        let taskFolder = outputs.appendingPathComponent(job.id.rawValue.uuidString, isDirectory: true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: taskFolder.path).count == 2)
        #expect(try await manager.deleteFiles(for: job.id).fullyDeleted)
        #expect(!FileManager.default.fileExists(atPath: taskFolder.path))
        #expect(FileManager.default.fileExists(atPath: outputs.path))
        try await manager.shutdown()
    }

    // MARK: P3-09 titles are bounded in bytes

    @Test func manyScalarTitlesStayWithinItemLimit() throws {
        let heavy = String(repeating: "a\u{0301}\u{0302}\u{0303}\u{0304}\u{0305}", count: 200) // 11 bytes per character
        let title = SiteJSON.displayTitle(heavy)
        #expect(!title.isEmpty && title.utf8.count <= 400)
        #expect(SiteJSON.truncated(heavy, maxBytes: 480).utf8.count <= 480)
        _ = try MediaItem(id: MediaItemID(source: .pixiv, value: "1"), title: title,
                          variants: [MediaVariant(id: "original", kind: .image, qualityLabel: "Original", fileExtension: "png")])
        #expect(SiteJSON.displayTitle("Short title") == "Short title")
    }

    // MARK: P3-16 a plain ZIP link is not offered as media

    @Test func directZipLinkIsUnsupportedFormat() async throws {
        let h = try Harness(); defer { try? h.cleanup() }
        await h.transport.setHeader(path: "/archive.zip", status: 200, headers: ["content-type": "application/zip"])
        let manager = try h.manager(), job = try await manager.enqueue(link: URL(string: "https://media.example.org/archive.zip")!)
        #expect(try await waitFor(manager, id: job.id) == .failed(.unsupportedFormat))
        #expect(await h.transport.counts().downloads == 0)
        try await manager.shutdown()
    }

    // MARK: P3-17 queue positions start at 1 for waiting tasks

    @Test func waitingTasksAreNumberedFromOne() async throws {
        let gate = TransferGate(), h = try Harness(steps: [.gate(gate)]); defer { try? h.cleanup() }
        let manager = try h.manager(), first = try await manager.enqueue(link: mediaURL)
        await gate.waitUntilEntered()
        let second = try await manager.enqueue(link: URL(string: "https://media.example.org/second.png")!)
        let third = try await manager.enqueue(link: URL(string: "https://media.example.org/third.png")!)
        let snapshot = await queueSnapshot(manager)
        #expect(snapshot.tasks.first(where: { $0.id == second.id })?.state == .queued(position: 1))
        #expect(snapshot.tasks.first(where: { $0.id == third.id })?.state == .queued(position: 2))
        await gate.release()
        _ = try await waitFor(manager, id: first.id); _ = try await waitFor(manager, id: third.id)
        try await manager.shutdown()
    }

    @Test func pickedTaskThatHasNotStartedShowsZero() {
        let date = Date()
        let tasks = (1...3).map { ordinal in
            StoredTask(id: DownloadID(), ordinal: UInt64(ordinal), alias: "digest-\(ordinal)", selection: .automatic, options: .init(),
                       identity: nil, source: .direct, effectiveOptions: nil, state: .queued(position: 1), attemptID: UUID(),
                       createdAt: date, updatedAt: date, journal: nil)
        }
        let picked = DownloadManager.numbered(Array(tasks.reversed()), active: tasks[0].id).map(\.state)
        #expect(picked == [.queued(position: 0), .queued(position: 1), .queued(position: 2)])
        let idle = DownloadManager.numbered(tasks, active: nil).map(\.state)
        #expect(idle == [.queued(position: 1), .queued(position: 2), .queued(position: 3)])
    }
}
