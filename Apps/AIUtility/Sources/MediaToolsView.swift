import SwiftUI
import AIUtilityMedia

/// Toolbox hub (media and network tools). Statuses are honest: local tools run on device; site downloads,
/// reverse search and the network tools are implemented but not yet checked on a device, so they are marked 未实测.
struct MediaTool: Identifiable {
    enum Page: String, Hashable, CaseIterable { case downloads, stitch, gif, fingerprint, search, speed, leak }
    let id: String
    let title: String
    let icon: String
    let detail: String
    let status: FeatureStatus
    let page: Page
    static let downloads: [MediaTool] = [
        .init(id: "downloads", title: "链接下载", icon: "arrow.down.circle",
              detail: "粘贴 B站 / X / Pixiv 链接，排队逐个下载；Pixiv 动图转 GIF", status: .untested, page: .downloads),
    ]
    static let local: [MediaTool] = [
        .init(id: "stitch", title: "多图拼接", icon: "rectangle.split.1x2", detail: "纵向、横向或网格，按选择顺序", status: .available, page: .stitch),
        .init(id: "gif", title: "视频转 GIF", icon: "film.stack", detail: "选片段、帧率与宽度，在设备上转换", status: .available, page: .gif),
        .init(id: "fingerprint", title: "图片文件指纹", icon: "touchid", detail: "去除元数据、重新编码或轻微像素扰动", status: .available, page: .fingerprint),
    ]
    static let search: [MediaTool] = [
        .init(id: "search", title: "反向搜图", icon: "magnifyingglass", detail: "搜图 Bot 酱（无需 Key）或 SauceNAO（需自备 Key）",
              status: .untested, page: .search),
    ]
    static let network: [MediaTool] = [
        .init(id: "speed", title: "网络测速", icon: "speedometer", detail: "Cloudflare 或信通院：延迟、抖动、下载、上传",
              status: .untested, page: .speed),
        .init(id: "leak", title: "泄漏检测", icon: "shield.lefthalf.filled", detail: "出口 IP、DNS、WebRTC 是否绕过 VPN / 代理",
              status: .untested, page: .leak),
    ]
    static var all: [MediaTool] { downloads + local + search + network }
}

@MainActor struct MediaToolsView: View {
    @EnvironmentObject private var media: MediaModel
    /// Set only by the DEBUG review-screenshot launch argument, to open one tool page directly.
    @State private var autoOpen: MediaTool.Page?
    @State private var autoOpened = false

    var body: some View {
        WorkspacePage {
            PageHeader(title: "工具箱", subtitle: "下载、图片处理、搜图与网络检测")
            section("下载", MediaTool.downloads)
            section("本地工具", MediaTool.local)
            section("搜图", MediaTool.search)
            section("网络", MediaTool.network)
            Text("“未实测”表示功能已实现，但只用离线样例测试过，还没有连接真实站点或在真机上验证。只处理公开内容，不绕过登录、付费或地区限制。网络工具只在点「开始」后联系第三方服务。")
                .font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
                .legibleOnWallpaper()
        }
        .task { await media.start() }
        .navigationDestination(item: $autoOpen) { page in
            if let tool = MediaTool.all.first(where: { $0.page == page }) {
                destination(tool)
            }
        }
        .onAppear {
            #if DEBUG
            if !autoOpened, let page = ReviewLaunch.mediaPage { autoOpened = true; autoOpen = page }
            #endif
        }
    }

    private func section(_ title: String, _ tools: [MediaTool]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                SlantBar().fill(UtilityTheme.brand).frame(width: 16, height: 14)
                Text(title).font(.title3.bold()).foregroundStyle(UtilityTheme.ink)
            }
            .legibleOnWallpaper()
            .accessibilityAddTraits(.isHeader)
            ForEach(tools) { tool in
                NavigationLink { destination(tool) } label: {
                    FeatureTile(title: tool.title, detail: tool.detail, icon: tool.icon, status: tool.status)
                }
                .buttonStyle(PressableCardStyle())
            }
        }
    }

    @ViewBuilder private func destination(_ tool: MediaTool) -> some View {
        Group {
            switch tool.page {
            case .downloads: DownloadsView(media: media)
            case .stitch: StitchToolView()
            case .gif: GIFToolView()
            case .fingerprint: FingerprintToolView()
            case .search: SearchToolView()
            case .speed: SpeedTestView()
            case .leak: LeakTestView()
            }
        }
        .navigationTitle(tool.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Downloads

@MainActor struct DownloadsView: View {
    @ObservedObject var media: MediaModel
    @State private var link = ""
    @State private var busy = false
    /// Kept across launches: the option is part of a task's identity, so re-pasting a link after a restart
    /// must use the same setting to continue that task.
    @AppStorage("pixivKeepUgoiraArchive") private var keepArchive = false
    @State private var shared: SharedFile?
    @State private var confirmClear = false
    /// Asked before deleting a task's files, naming every file it really owns (also earlier ones not in its result).
    @State private var pendingDelete: DeleteRequest?

    private struct DeleteRequest: Identifiable {
        let id: DownloadID
        let count: Int
        let message: String
    }

    var body: some View {
        WorkspacePage {
            PageHeader(title: "链接下载", subtitle: "一次只下载一个任务，其余排队")
            UtilityCard {
                HStack { Text("添加链接").font(.headline); Spacer(); StatusChip(status: .untested) }
                TextField("https://www.bilibili.com/video/… / x.com/…/status/… / pixiv.net/artworks/…", text: $link)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    .utilityField()
                HStack {
                    Button {
                        Task {
                            busy = true
                            // The field stays editable while the link is added: clear it only if it still holds
                            // what was submitted, so a second link typed or pasted meanwhile is kept.
                            let submitted = link
                            if await media.enqueue(submitted, keepUgoiraArchive: keepArchive), link == submitted { link = "" }
                            busy = false
                        }
                    } label: { Label("加入队列", systemImage: "plus.circle.fill") }
                    .buttonStyle(PrimaryActionStyle())
                    .disabled(busy || link.trimmingCharacters(in: .whitespaces).isEmpty)
                    if busy { ProgressView() }
                }
                Toggle("Pixiv 动图同时保留原始帧压缩包", isOn: $keepArchive).font(.subheadline)
                Text("B站：公开 MP4（通常 ≤720P），多 P 用 ?p= 指定一集。X：图片原图与视频。Pixiv：原图；动图在本机转成 GIF，每帧时长按 GIF 精度（10 毫秒）对齐，短于 20 毫秒的帧按 20 毫秒播放。可以直接粘贴 App 分享出来的整段文字。多图或多页的链接逐个文件保存：中途失败、取消或中断时，已完成的文件仍可导出，重试只下载未完成的。下载时请留在 AIUtility 里：切到其他 App 约半分钟后传输会中断，需要重试。")
                    .font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
                if let error = media.lastError ?? media.startupError {
                    Label(error.userMessage, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(UtilityTheme.danger)
                }
                if let notice = media.notice {
                    Label(notice, systemImage: "info.circle").font(.footnote).foregroundStyle(UtilityTheme.inkSecondary)
                }
                if let conflicts = media.snapshot?.ownershipConflicts, !conflicts.isEmpty {
                    // Found at startup: the module refuses to delete or retry these, so nothing is removed by mistake.
                    Label("有 \(conflicts.count) 个任务的文件记录互相矛盾。为避免误删，这些任务不能删除或重试；文件仍可导出。",
                          systemImage: "exclamationmark.shield").font(.footnote).foregroundStyle(UtilityTheme.danger)
                }
                if let blocking = media.snapshot?.blockingError {
                    // The queue stops after a failed cleanup until it is retried (or the app restarts).
                    VStack(alignment: .leading, spacing: 6) {
                        Label("队列已暂停：\(blocking.userMessage)", systemImage: "pause.circle").font(.footnote)
                            .foregroundStyle(UtilityTheme.danger)
                        Button("重试清理并继续") { Task { await media.retryCleanup() } }.buttonStyle(.bordered)
                    }
                }
            }
            UtilityCard {
                HStack {
                    Text("任务与历史").font(.headline)
                    Spacer()
                    Button("清空历史") { confirmClear = true }
                        .font(.footnote).disabled(media.snapshot?.tasks.isEmpty ?? true)
                        .confirmationDialog("清空历史", isPresented: $confirmClear, titleVisibility: .visible) {
                            Button("删除已下载的文件并清空", role: .destructive) { Task { await media.clearHistory(deletingFiles: true) } }
                            Button("只清空记录，保留已下载的文件") { Task { await media.clearHistory(deletingFiles: false) } }
                            Button("取消", role: .cancel) {}
                        } message: {
                            Text("失败、已取消和已中断的记录会被移除，正在进行和排队的任务不受影响。保留的已下载任务（包括只完成了部分文件的任务）仍可导出或单独删除。")
                        }
                }
                let tasks = (media.snapshot?.tasks ?? []).sorted { $0.createdAt > $1.createdAt }
                if tasks.isEmpty {
                    Text("还没有任务。").font(.subheadline).foregroundStyle(UtilityTheme.inkSecondary)
                } else {
                    ForEach(tasks) { task in row(task) }
                }
                ForEach(media.unlisted) { owned in
                    // Files whose task record is gone from the history; they stay reachable here.
                    HStack(spacing: 8) {
                        Text("历史记录以外的文件 · \(owned.files.count) 个").font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
                        Spacer()
                        Button("导出") { Task { await export(owned.files, title: DownloadSnapshot.genericTitle) } }
                        Button("删除文件", role: .destructive) { requestDelete(owned) }
                    }
                    .font(.caption)
                    Divider()
                }
            }
        }
        .sheet(item: $shared) { file in ShareSheet(items: file.urls) }
        .confirmationDialog("删除文件", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible, presenting: pendingDelete) { request in
            Button("删除全部 \(request.count) 个文件", role: .destructive) { Task { await media.delete(request.id) } }
            Button("取消", role: .cancel) {}
        } message: { request in
            Text(request.message)
        }
    }

    /// The confirmation names what `deleteFiles` really removes: the task's result and any earlier files it owns.
    private func requestDelete(_ task: DownloadSnapshot) {
        let result = Self.resultFiles(task)
        let earlier = (task.retainedFiles ?? []).filter { !result.contains($0) }
        let total = result.count + earlier.count
        var message = "将删除这个任务拥有的全部 \(total) 个文件"
        if !earlier.isEmpty {
            message += "，其中 \(earlier.count) 个是早先保存、不在当前结果里的文件；需要的话请先用「导出早先文件」保存"
        }
        pendingDelete = DeleteRequest(id: task.id, count: total, message: message + "。删除后无法恢复。")
    }

    private func requestDelete(_ owned: OwnedDownload) {
        pendingDelete = DeleteRequest(id: owned.id, count: owned.files.count,
                                      message: "将删除这组不在历史记录里的 \(owned.files.count) 个文件。删除后无法恢复。")
    }

    private func row(_ task: DownloadSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(Self.title(task)).font(.subheadline.weight(.semibold)).lineLimit(2)
                Spacer()
                Text(task.source.map(Self.sourceName) ?? "").font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
            }
            HStack(spacing: 8) {
                Text(Self.stateText(task.state)).font(.caption).foregroundStyle(Self.stateColor(task.state))
                if let fraction = Self.fraction(task.state) { ProgressView(value: fraction).frame(maxWidth: 160) }
                Spacer()
                actions(task)
            }
            .font(.caption)
            if let note = Self.partText(task) {
                // Multi-file task: saved parts stay exportable when the task failed, was cancelled or interrupted.
                HStack(spacing: 8) {
                    Text(note).font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
                    Spacer()
                    partialActions(task)
                }
                .font(.caption)
            }
            if let earlier = task.retainedFiles, !earlier.isEmpty, Self.finished(task.state) {
                // Files the task still owns besides its result (an earlier version or download); deleting the task
                // removes them too, so they are shown and exportable here.
                HStack(spacing: 8) {
                    Text("另有 \(earlier.count) 个早先保存的文件，不在当前结果里").font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
                    Spacer()
                    Button("导出早先文件") { Task { await export(earlier, title: task.title) } }
                    if !Self.offersDelete(task) { Button("删除文件", role: .destructive) { requestDelete(task) } }
                }
                .font(.caption)
            }
            if task.pendingRollback > 0 {
                // An interrupted save left files that could not be removed yet; the record keeps them until cleaned.
                Text("有 \(task.pendingRollback) 个中断保存留下的文件暂时没能清理，下次启动或点「重试」时会再清理一次")
                    .font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
            }
            Divider()
        }
    }

    @ViewBuilder private func partialActions(_ task: DownloadSnapshot) -> some View {
        switch task.state {
        case .failed, .cancelled, .interrupted:
            if let saved = task.parts?.files, !saved.isEmpty {
                exportButtons(saved, title: task.title, partial: true)
                Button("删除文件", role: .destructive) { requestDelete(task) }
            }
        default:
            EmptyView()
        }
    }

    /// Pictures and videos share in one sheet (all pages / images). A kept Ugoira zip gets its own button: mixed
    /// with a GIF, the share sheet may drop "Save Image", since a zip cannot go to Photos.
    @ViewBuilder private func exportButtons(_ files: [DownloadedFile], title: String, partial: Bool) -> some View {
        let pictures = files.filter { !$0.fileName.lowercased().hasSuffix(".zip") }
        let archives = files.filter { $0.fileName.lowercased().hasSuffix(".zip") }
        if !pictures.isEmpty {
            Button(partial ? "导出已完成" : archives.isEmpty ? (pictures.count > 1 ? "全部导出" : "导出") : "导出 GIF") {
                Task { await export(pictures, title: title) }
            }
        }
        if !archives.isEmpty {
            Button(partial ? "导出已完成压缩包" : "导出压缩包") { Task { await export(archives, title: title) } }
        }
        if files.count > 1 {
            // One file at a time, e.g. when a single page is all that is needed.
            Menu("单个导出") {
                ForEach(Array(files.enumerated()), id: \.offset) { index, file in
                    Button("第 \(index + 1) 个文件") { Task { await export([file], title: Self.singleTitle(title, index)) } }
                }
            }
        }
    }

    @ViewBuilder private func actions(_ task: DownloadSnapshot) -> some View {
        switch task.state {
        case .queued, .resolving, .running, .waitingToRetry, .processing:
            Button("取消") { Task { await media.cancel(task.id) } }
        case .failed, .cancelled, .interrupted:
            Button("重试") { Task { await media.retry(task.id) } }
        case .completed(let files):
            exportButtons(files, title: task.title, partial: false)
            Button("删除文件", role: .destructive) { requestDelete(task) }
        case .deletionIncomplete(let files):
            if !files.isEmpty { Button("导出剩余") { Task { await export(files, title: task.title) } } }
            Button("重新删除", role: .destructive) { Task { await media.delete(task.id) } }
        default:
            EmptyView()
        }
    }

    private func export(_ files: [DownloadedFile], title: String) async {
        if let urls = await media.exportURLs(files, title: title) { shared = SharedFile(urls: urls) }
    }

    /// Files shown as the task's result: the state's files and the saved parts of an unfinished task.
    static func resultFiles(_ task: DownloadSnapshot) -> [DownloadedFile] {
        var files: [DownloadedFile]
        switch task.state {
        case .completed(let list), .deletionIncomplete(let list): files = list
        default: files = []
        }
        for file in task.parts?.files ?? [] where !files.contains(file) { files.append(file) }
        return files
    }

    static func finished(_ state: DownloadState) -> Bool {
        switch state {
        case .completed, .duplicate, .deletionIncomplete, .failed, .cancelled, .interrupted: true
        default: false
        }
    }

    /// Whether the row already has a delete button next to its result.
    static func offersDelete(_ task: DownloadSnapshot) -> Bool {
        switch task.state {
        case .completed, .deletionIncomplete: true
        case .failed, .cancelled, .interrupted: !(task.parts?.files.isEmpty ?? true)
        default: false
        }
    }

    /// Name for one file exported on its own: the task title with the file's number (the date-based default name
    /// stays as it is for untitled tasks).
    static func singleTitle(_ title: String, _ index: Int) -> String {
        title == DownloadSnapshot.genericTitle ? title : "\(title) \(index + 1)"
    }

    /// Real titles are known only after a link is resolved in this run (never stored on disk); until then the row
    /// shows the source and when it was added.
    static func title(_ task: DownloadSnapshot) -> String {
        guard task.title == DownloadSnapshot.genericTitle else { return task.title }
        let added = task.createdAt.formatted(date: .abbreviated, time: .shortened)
        return "\(task.source.map(sourceName) ?? "链接") · \(added) 添加"
    }

    /// "已完成 N / M 个文件" for a task with several parts while it is unfinished; nil for single-file tasks and for
    /// finished rows (completed rows list their files in the state text).
    static func partText(_ task: DownloadSnapshot) -> String? {
        guard let parts = task.parts else { return nil }
        let total = parts.total ?? 0
        // Files kept from a task completed before per-file saving count too, even when no part is recorded.
        guard total > 1 || !parts.files.isEmpty else { return nil }
        // "0 / M" would hide the earlier files that are still exportable, so those are counted on their own.
        let count = total > 1 && (parts.completed > 0 || parts.files.isEmpty)
            ? "已完成 \(parts.completed) / \(total) 个文件" : "已保存 \(parts.files.count) 个文件"
        switch task.state {
        case .completed, .duplicate, .deletionIncomplete: return nil
        case .failed, .cancelled, .interrupted:
            return parts.files.isEmpty ? count : count + "，可先导出；重试只下载未完成的"
        default: return count
        }
    }

    static func sourceName(_ source: MediaSource) -> String {
        switch source { case .bilibili: "B站"; case .x: "X"; case .pixiv: "Pixiv"; case .direct: "直链" }
    }
    static func fraction(_ state: DownloadState) -> Double? {
        switch state { case .running(let p), .processing(let p): p.fraction; default: nil }
    }
    static func stateText(_ state: DownloadState) -> String {
        switch state {
        // The module counts waiting tasks from 1; 0 is the task the queue has picked and is about to start.
        case .queued(let position): position > 0 ? "排队中（第 \(position) 位）" : "即将开始"
        case .resolving: "解析中"
        case .running: "下载中"
        case .waitingToRetry(let attempt, _): "等待重试（第 \(attempt) 次）"
        case .processing: "处理中"
        case .committing: "保存中"
        case .cancelling: "取消中"
        case .interrupted: "已中断"
        case .completed(let files): "已完成 · \(files.count) 个文件"
        case .duplicate: "与已完成的任务重复"
        case .deletionIncomplete: "文件未完全删除"
        case .failed(let error): "失败：" + error.userMessage
        case .cancelled: "已取消"
        }
    }
    static func stateColor(_ state: DownloadState) -> Color {
        switch state {
        case .failed, .deletionIncomplete: UtilityTheme.danger
        case .completed: UtilityTheme.brandStrong
        default: UtilityTheme.inkSecondary
        }
    }
}

#if DEBUG
/// CI review screenshots only: `-AIUtilityPage <downloads|stitch|gif|fingerprint|search|speed|leak>`; the network
/// pages also take `speed-sample`, `speed-caict` and `leak-sample` to show made-up results.
enum ReviewLaunch {
    /// Raw value of `-AIUtilityPage`: a media tool page, or settings-translation / settings-provider / settings-cards /
    /// screenshot-region for the translation pages.
    static var page: String? {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "-AIUtilityPage"), index + 1 < args.count else { return nil }
        return args[index + 1]
    }
    static var mediaPage: MediaTool.Page? {
        page.flatMap { $0.split(separator: "-").first.map(String.init) }.flatMap(MediaTool.Page.init(rawValue:))
    }
    /// The part after the tool page name, e.g. "sample" in `speed-sample`.
    static var sample: String? {
        guard mediaPage != nil, let page, let dash = page.firstIndex(of: "-") else { return nil }
        return String(page[page.index(after: dash)...])
    }
    static var settingsPage: String? { page.flatMap { $0.hasPrefix("settings-") ? $0 : nil } }
    static var screenshotRegion: Bool { page == "screenshot-region" }
}
#endif
