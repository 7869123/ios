import SwiftUI
import Security
import UIKit
import AIUtilityMedia
import AIUtilityMediaApple

/// Owns the single download manager (one task at a time, FIFO) and mirrors its queue for the UI.
/// Site resolvers are switched on here; they have only been checked against offline samples, so the
/// UI labels site downloads as not yet tested on the live sites.
@MainActor final class MediaModel: ObservableObject {
    @Published private(set) var snapshot: DownloadQueueSnapshot?
    @Published private(set) var startupError: MediaError?
    @Published var lastError: MediaError?
    /// Non-error feedback for the last action (already queued or downloaded, re-paste needed, files kept).
    @Published var notice: String?
    /// Downloads whose record is no longer in the history but which still own files (for example cleared by an
    /// older version without keeping file owners); listed so their files can still be exported or deleted.
    @Published private(set) var unlisted: [OwnedDownload] = []
    private var manager: DownloadManager?
    private var listener: Task<Void, Never>?
    private var starting = false

    func start() async {
        guard manager == nil, !starting else { return }
        starting = true; defer { starting = false }
        Self.removeOldTemporaryFiles()
        do {
            // Pixiv Ugoira archives become GIFs on device (frame timeline rounded to 10 ms, total kept).
            let configuration = try DownloadConfiguration(sites: [.bilibili, .x, .pixiv], assembler: UgoiraAssembler())
            let manager = try await DownloadManager(configuration: configuration)
            self.manager = manager
            startupError = nil
            listener = Task { [weak self] in
                for await snapshot in await manager.updates() {
                    self?.snapshot = snapshot
                    self?.holdBackgroundTime(active: snapshot.activeID != nil)
                }
            }
            await refreshUnlisted()
        } catch {
            startupError = error
        }
    }

    /// Rows only leave the history through deletion or clearing, so this is refreshed after those actions.
    private func refreshUnlisted() async {
        guard let manager else { return }
        unlisted = ((try? await manager.ownedDownloads()) ?? []).filter { !$0.listed }
    }

    /// Downloads use foreground sessions. While one runs, ask iOS for the usual extra time after the app moves to
    /// the background (about half a minute), so a quick switch to another app does not cut the transfer.
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private func holdBackgroundTime(active: Bool) {
        if active, backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "AIUtility download") { [weak self] in
                MainActor.assumeIsolated { self?.holdBackgroundTime(active: false) }
            }
        } else if !active, backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask); backgroundTask = .invalid
        }
    }

    /// Picked videos and shared copies live in tmp; nothing is being shared when the media page first starts.
    static func removeOldTemporaryFiles() {
        let tmp = FileManager.default.temporaryDirectory
        for name in ["AIUtilityImports", "AIUtilityExports"] {
            try? FileManager.default.removeItem(at: tmp.appendingPathComponent(name, isDirectory: true))
        }
    }

    /// The first web link in pasted text: share sheets often add a title ("【Title】 https://b23.tv/…"), and links
    /// copied from an address bar may lack "https://".
    static func link(in text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http", url.host != nil {
            return url
        }
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        for match in detector?.matches(in: trimmed, range: range) ?? [] {
            guard var url = match.url else { continue }
            if url.scheme?.lowercased() == "http" && !trimmed.lowercased().contains("http://") {
                // A bare "b23.tv/…" is reported as http://; sites are reached over https.
                url = URL(string: "https://" + url.absoluteString.dropFirst("http://".count)) ?? url
            }
            if let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http", url.host != nil { return url }
        }
        return nil
    }

    /// Returns true when the link was accepted into the queue.
    func enqueue(_ text: String, keepUgoiraArchive: Bool = false) async -> Bool {
        guard let url = Self.link(in: text) else {
            lastError = .invalidURL; return false
        }
        guard let manager else { lastError = startupError ?? .invalidState; return false }
        lastError = nil; notice = nil
        let options = SiteOptions(pixiv: PixivOptions(keepUgoiraArchive: keepUgoiraArchive))
        do {
            let receipt = try await manager.enqueue(link: url, options: options)
            switch receipt.disposition {
            case .created: break
            case .alreadyQueued: notice = "这个链接已经在队列里。"
            case .recheckQueued:
                notice = "这个链接已经下载过，正在核对内容有没有变化：能确认没变的文件直接沿用，其余重新下载，原来的文件仍可在下方导出。"
            case .retryRequired:
                // Same link as a failed, cancelled or interrupted task (e.g. after a restart, when links are
                // no longer in memory): the link is supplied again, so start that task over.
                try await manager.retry(receipt.id)
                notice = "已重新开始之前的同一个任务；能确认内容没变的已保存文件不会重复下载。"
            }
            return true
        } catch { lastError = error; return false }
    }

    func cancel(_ id: DownloadID) async { _ = await manager?.cancel(id) }

    func retry(_ id: DownloadID) async {
        guard let manager else { return }
        lastError = nil; notice = nil
        do { try await manager.retry(id) }
        catch MediaError.notConfigured {
            // Links are kept only in memory, never on disk; after a restart the task needs its link again.
            notice = "App 重新打开后需要再次提供原链接：把这个任务的链接粘贴到上方，点「加入队列」即可重新下载。"
        } catch { lastError = error }
    }

    func delete(_ id: DownloadID) async {
        guard let manager else { return }
        lastError = nil; notice = nil
        do {
            let result = try await manager.deleteFiles(for: id)
            if !result.fullyDeleted { notice = "有 \(result.failed.count) 个文件没能删除，任务已保留在列表里。" }
        } catch { lastError = error }
        await refreshUnlisted()
    }

    /// Clears failed, cancelled, interrupted and duplicate records. Tasks that own downloaded files are either
    /// deleted together with their files, or kept in the list so the files stay exportable and deletable.
    func clearHistory(deletingFiles: Bool) async {
        guard let manager else { return }
        lastError = nil; notice = nil
        var undeleted = 0
        if deletingFiles {
            // Any finished row may own files (also a failed re-download that kept earlier outputs); rows without
            // files answer notFound, which is expected here.
            for task in snapshot?.tasks ?? [] {
                switch task.state {
                // A duplicate row can own files of its own (an earlier download of that row).
                case .completed, .deletionIncomplete, .failed, .cancelled, .interrupted, .duplicate:
                    do { undeleted += try await manager.deleteFiles(for: task.id).failed.count }
                    catch MediaError.notFound { continue }
                    catch { lastError = error; undeleted += 1 }
                default: continue
                }
            }
        }
        do { try await manager.clearHistory(keepingFiles: true) } catch { lastError = error; await refreshUnlisted(); return }
        if undeleted > 0 { notice = "有文件没能删除，对应任务已保留在列表里。" }
        await refreshUnlisted()
    }

    func fileURL(_ file: DownloadedFile) async -> URL? {
        guard let manager else { return nil }
        do { return try await manager.fileURL(for: file) } catch { lastError = error; return nil }
    }

    /// The usable files of a group for one share sheet. Each file is checked on its own: missing files and files
    /// that fail the check are skipped and counted in `notice`, the others are shared; nil only when none is usable.
    /// Stored files are named by UUID; the shared copies carry the task title, so they are recognisable in Files.
    /// Numbers follow the files' position in the group, so a skipped file leaves a gap rather than renumbering.
    func exportURLs(_ files: [DownloadedFile], title: String) async -> [URL]? {
        guard let manager else { return nil }
        lastError = nil; notice = nil
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AIUtilityExports", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let base = Self.fileName(title)
        var urls: [URL] = []
        var skipped = 0
        for (index, file) in files.enumerated() {
            guard let url = try? await manager.fileURL(for: file) else { skipped += 1; continue }
            let ext = url.pathExtension
            let name = (files.count > 1 ? "\(base) \(index + 1)" : base) + (ext.isEmpty ? "" : "." + ext)
            let named = folder.appendingPathComponent(name)
            // A hard link costs no space; fall back to the stored file itself if neither link nor copy works.
            if (try? FileManager.default.linkItem(at: url, to: named)) != nil || (try? FileManager.default.copyItem(at: url, to: named)) != nil {
                urls.append(named)
            } else { urls.append(url) }
        }
        guard !urls.isEmpty else {
            notice = (files.count > 1 ? "这些文件都已不存在或校验失败。" : "文件已不存在或校验失败。")
                + "把原链接重新粘贴到上方点「加入队列」，可以重新下载这个任务。"
            return nil
        }
        if skipped > 0 {
            notice = "已跳过 \(skipped) 个已不存在或校验失败的文件，其余 \(urls.count) 个照常导出。把原链接重新粘贴到上方点「加入队列」，可以重新下载缺少的文件。"
        }
        return urls
    }

    static func fileName(_ title: String) -> String {
        let generic = title == DownloadSnapshot.genericTitle
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        var scalars = String.UnicodeScalarView()
        for scalar in title.unicodeScalars { scalars.append(forbidden.contains(scalar) ? "_" : scalar) }
        let cleaned = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        let name = generic || cleaned.isEmpty ? "AIUtility-\(Date.now.formatted(.iso8601.year().month().day()))" : cleaned
        return String(name.prefix(80))
    }

    func retryCleanup() async {
        guard let manager else { return }
        lastError = nil; notice = nil
        do { try await manager.retryCleanup(snapshot?.activeID ?? DownloadID()) } catch { lastError = error }
    }
}

extension MediaError {
    /// Short Chinese explanation; never includes server text, addresses or keys.
    var userMessage: String {
        switch self {
        case .invalidInput: "输入无效。"
        case .invalidURL: "链接无效，请粘贴完整的 https 链接。"
        case .unsupportedSource: "暂不支持这个链接。"
        case .invalidSelection: "所选内容已失效，请重新解析。"
        case .invalidState: "当前状态无法执行这个操作。"
        case .notFound: "内容不存在或已删除。"
        case .outputMissing: "文件已不存在。"
        case .requiresLogin: "需要登录才能查看，App 不会绕过登录。"
        case .notConfigured: "还没有配置所需的 Key。"
        case .accessRestricted(let reason):
            switch reason {
            case .membership: "需要会员，App 不会绕过。"
            case .payment: "需要付费，App 不会绕过。"
            case .region: "所在地区无法观看。"
            case .drm: "内容受版权保护（DRM）。"
            case .permission: "没有访问权限（私密、受限或 Key 被拒绝）。"
            }
        case .rateLimited: "请求太频繁，请稍后再试。"
        case .network: "网络错误，请稍后重试。"
        case .timeout: "请求超时。"
        case .storageFull: "存储空间不足。"
        case .storageUnavailable: "无法读写本地存储。"
        case .parsingChanged: "站点返回的格式变了，解析失败。"
        case .unsupportedFormat: "这种格式暂不支持。"
        case .unsupportedPlatform: "这一项在当前版本还不能处理。"
        case .resourceLimitExceeded: "超出大小或数量限制。"
        case .integrityMismatch: "文件校验失败。"
        case .cleanupFailed: "临时文件清理失败。"
        case .cancelled: "已取消。"
        }
    }
}

/// SauceNAO key in its own Keychain item, separate from AI provider keys.
struct SauceNAOKeychain: SearchCredentialSource {
    private static let service = "AIUtility.SauceNAO"
    private static func query() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: "api-key"]
    }
    func sauceNAOKey() async throws -> String? { try Self.load() }
    /// nil only when no key is stored. Any other Keychain failure (e.g. locked device) throws
    /// `storageUnavailable` so the search reports it instead of treating it as "not configured".
    static func load() throws(MediaError) -> String? {
        var request = query()
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data, let key = String(data: data, encoding: .utf8) else {
            throw .storageUnavailable
        }
        return key
    }
    /// A key that exists but cannot be read right now still counts as configured, so the page shows it as saved
    /// (with 移除 available) instead of asking for it again; the search then reports the Keychain error.
    static var isConfigured: Bool {
        do { return try load() != nil } catch { return true }
    }
    /// Never deletes first: SecItemUpdate replaces the stored key in place and SecItemAdd runs only when no
    /// item exists, so a failed save leaves the previous key untouched.
    @discardableResult static func save(_ key: String) -> Bool {
        let attributes: [String: Any] = [kSecValueData as String: Data(key.utf8),
                                         kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(query() as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query()
            item.merge(attributes) { _, new in new }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        return status == errSecSuccess
    }
    /// True when no key remains afterwards (an already missing key counts as removed); false when the
    /// Keychain refused, in which case the key is still stored.
    static func remove() -> Bool {
        let status = SecItemDelete(query() as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

/// System share sheet for exported files (save to Files/Photos, AirDrop, ...).
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// File URLs usable with `.sheet(item:)`; a multi-file download is shared in one sheet.
struct SharedFile: Identifiable {
    let urls: [URL]
    init(url: URL) { urls = [url] }
    init(urls: [URL]) { self.urls = urls }
    var id: String { urls.map(\.path).joined(separator: "|") }
}

/// Writes tool output to a fresh temporary file so it can be shared. A failed write throws `.storageFull` when the
/// device is out of space and `.storageUnavailable` otherwise, so the page can say why nothing was shared.
func temporaryExport(_ data: Data, ext: String) throws(MediaError) -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AIUtilityExports", isDirectory: true)
    let url = directory.appendingPathComponent("AIUtility-\(UUID().uuidString.prefix(8)).\(ext)")
    do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return url
    } catch {
        try? FileManager.default.removeItem(at: url)
        throw isOutOfSpace(error) ? .storageFull : .storageUnavailable
    }
}

/// Foundation reports a full disk as a Cocoa write error, or as POSIX ENOSPC / EDQUOT underneath one.
func isOutOfSpace(_ error: any Error) -> Bool {
    let error = error as NSError
    if error.domain == NSCocoaErrorDomain, error.code == NSFileWriteOutOfSpaceError { return true }
    if error.domain == NSPOSIXErrorDomain, error.code == Int(ENOSPC) || error.code == Int(EDQUOT) { return true }
    if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError { return isOutOfSpace(underlying) }
    return false
}

/// Page text for a result or share file that could not be written. Takes `any Error` because a plain `catch`
/// around a typed-throwing call still binds `any Error`; anything that is not a `MediaError` is classified the
/// same way `temporaryExport` classifies it.
func exportFailureMessage(_ error: any Error) -> String {
    let full = (error as? MediaError).map { $0 == .storageFull } ?? isOutOfSpace(error)
    return full ? "无法写入结果文件：存储空间不足，请清理空间后再试。" : "无法写入结果文件：本机临时文件夹暂时无法写入，请稍后再试。"
}
