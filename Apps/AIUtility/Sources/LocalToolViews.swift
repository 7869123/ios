import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import ImageIO
import AIUtilityMedia
import AIUtilityMediaApple

// Local media tools. Inputs are copied in from the photo picker; originals in the library are never
// changed. Results are shared through the system share sheet (save to Photos or Files from there).

/// A picked video copied into the app's temporary folder, as the GIF tool requires a sandbox file.
struct PickedVideo: Transferable, Sendable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { SentTransferredFile($0.url) } importing: { received in
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AIUtilityImports", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let target = directory.appendingPathComponent(UUID().uuidString + "." + ext)
            try FileManager.default.copyItem(at: received.file, to: target)
            return PickedVideo(url: target)
        }
    }
}

private struct ToolStatusRow: View {
    let running: Bool
    let error: String?
    var body: some View {
        if running { ProgressView("处理中…") }
        if let error {
            Label(error, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(UtilityTheme.danger)
        }
    }
}

/// Shown on a result whose parameters no longer match the controls: the result is kept, but marked as made
/// with the earlier settings.
private struct OutdatedResultNotice: View {
    let text: String
    var body: some View {
        Label(text, systemImage: "exclamationmark.arrow.circlepath").font(.footnote).foregroundStyle(UtilityTheme.poc)
    }
}

// MARK: - Stitch

@MainActor struct StitchToolView: View {
    private enum Mode: String, CaseIterable, Identifiable { case vertical = "纵向", horizontal = "横向", grid = "网格"; var id: String { rawValue } }
    /// The parameters a run uses, fixed when it starts; kept with the result to tell when the controls moved on.
    private struct Settings: Equatable { let mode: Mode; let columns: Int; let spacing: Double; let whiteBackground: Bool }
    @State private var picks: [PhotosPickerItem] = []
    @State private var mode = Mode.vertical
    @State private var columns = 2
    @State private var spacing = 0.0
    @State private var whiteBackground = true
    @State private var result: ImageResult?
    @State private var resultSettings: Settings?
    @State private var running = false
    @State private var error: String?
    @State private var shareError: String?
    @State private var shared: SharedFile?
    @State private var task: Task<Void, Never>?
    private var settings: Settings { Settings(mode: mode, columns: columns, spacing: spacing, whiteBackground: whiteBackground) }

    var body: some View {
        WorkspacePage {
            PageHeader(title: "多图拼接", subtitle: "按选择顺序拼成一张 PNG")
            UtilityCard {
                // Titles are computed here: PhotosPicker's label closure is not main-actor isolated.
                let pickTitle = picks.isEmpty ? "选择图片（最多 32 张）" : "已选 \(picks.count) 张，重新选择"
                Text("拼出的图超过 8000 万像素，或 PNG 文件超过 200 MB 时，会自动等比缩小。").font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
                // Locked while stitching: the result must belong to the images shown as selected.
                PhotosPicker(selection: $picks, maxSelectionCount: 32, selectionBehavior: .ordered, matching: .images) {
                    Label(pickTitle, systemImage: "photo.on.rectangle")
                }.disabled(running)
                // Parameters are locked while stitching too; the run uses the values fixed when it started.
                Picker("排列", selection: $mode) { ForEach(Mode.allCases) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented)
                    .disabled(running)
                if mode == .grid { Stepper("每行 \(columns) 张", value: $columns, in: 1...8).disabled(running) }
                HStack { Text("间距 \(Int(spacing)) 像素"); Slider(value: $spacing, in: 0...64, step: 2) }.disabled(running)
                Toggle("白色背景（关闭为透明）", isOn: $whiteBackground).disabled(running)
                Button {
                    let snapshot = settings, items = picks
                    task = Task { await run(items, settings: snapshot) }
                } label: { Label("开始拼接", systemImage: "rectangle.split.1x2") }
                    .buttonStyle(PrimaryActionStyle()).disabled(picks.count < 1 || running)
                ToolStatusRow(running: running, error: error)
            }
            if let result, let image = UIImage(data: result.data) {
                UtilityCard {
                    Text("结果 \(result.width) × \(result.height) 像素 · \(ByteCountFormatter.string(fromByteCount: Int64(result.data.count), countStyle: .file))")
                        .font(.subheadline)
                    if resultSettings != settings {
                        OutdatedResultNotice(text: "参数已修改：这张图按修改前的设置生成，点「开始拼接」才会应用新参数。")
                    }
                    Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 420)
                    Button {
                        do { shared = SharedFile(url: try temporaryExport(result.data, ext: "png")); shareError = nil }
                        catch { shareError = exportFailureMessage(error) }
                    } label: {
                        Label("分享 / 保存", systemImage: "square.and.arrow.up")
                    }
                    ToolStatusRow(running: false, error: shareError)
                }
            }
        }
        // A new selection clears the previous result, as the other tools do.
        .onChange(of: picks) { _, _ in result = nil; resultSettings = nil; error = nil; shareError = nil }
        .sheet(item: $shared) { ShareSheet(items: $0.urls) }
        // Leaving the page (or a layout switch rebuilding it) stops the work at its next checkpoint.
        .onDisappear { task?.cancel() }
    }

    private func run(_ items: [PhotosPickerItem], settings: Settings) async {
        running = true; error = nil; shareError = nil; result = nil; resultSettings = nil
        defer { running = false }
        let limits = MediaProcessingLimits()
        var images: [Data] = []
        var totalBytes: Int64 = 0
        for item in items {
            guard let data = try? await item.loadTransferable(type: Data.self), !Task.isCancelled else {
                error = Task.isCancelled ? MediaError.cancelled.userMessage : "有图片无法读取。"; return
            }
            // Stop at the first image that takes the total past the cap, instead of loading every picked image first.
            totalBytes += Int64(data.count)
            guard totalBytes <= limits.maxInputBytes else { error = "所选图片总大小超过 200 MB，请减少图片数量后再试。"; return }
            images.append(data)
        }
        let layout: StitchLayout = switch settings.mode {
        case .vertical: .vertical
        case .horizontal: .horizontal
        case .grid: .grid(columns: settings.columns)
        }
        let options = StitchOptions(layout: layout, spacing: Int(settings.spacing),
                                    background: settings.whiteBackground ? .white : .clear, limits: limits)
        do { result = try await stitchImages(images, options: options); resultSettings = settings }
        catch { self.error = error == .resourceLimitExceeded ? "有单张图片超过 8000 万像素，或图片总大小超过 200 MB。" : error.userMessage }
    }
}

// MARK: - Video to GIF

@MainActor struct GIFToolView: View {
    private struct Settings: Equatable { let start: Double; let duration: Double; let fps: Int; let width: Int }
    @State private var pick: PhotosPickerItem?
    @State private var video: PickedVideo?
    @State private var start = 0.0
    @State private var duration = 3.0
    @State private var fps = 10
    @State private var width = 480
    @State private var result: GIFResult?
    @State private var resultSettings: Settings?
    @State private var running = false
    @State private var error: String?
    @State private var shared: SharedFile?
    @State private var task: Task<Void, Never>?
    @State private var loadingVideo = false
    private var settings: Settings { Settings(start: start, duration: duration, fps: fps, width: width) }
    @State private var loader: Task<Void, Never>?
    /// GIFs are capped at 600 frames: the longest clip depends on the frame rate.
    private var maxDuration: Double { min(60, (600.0 / Double(fps) * 2).rounded(.down) / 2) }

    var body: some View {
        WorkspacePage {
            PageHeader(title: "视频转 GIF", subtitle: "在设备上转换，不上传")
            UtilityCard {
                let pickTitle = video == nil ? "选择视频" : "已选择视频，重新选择"
                PhotosPicker(selection: $pick, matching: .videos) {
                    Label(pickTitle, systemImage: "film")
                }.disabled(running)
                // Locked while converting; the run uses the values fixed when it started.
                Stepper("开始 \(start, specifier: "%.1f") 秒", value: $start, in: 0...600, step: 0.5).disabled(running)
                Stepper("时长 \(duration, specifier: "%.1f") 秒", value: $duration, in: 0.5...maxDuration, step: 0.5).disabled(running)
                if loadingVideo { ProgressView("正在读取视频…") }
                LabeledContent("帧率") {
                    Picker("帧率", selection: $fps) { ForEach([5, 10, 15, 20, 25], id: \.self) { Text("\($0) fps").tag($0) } }
                        .labelsHidden()
                }.disabled(running)
                LabeledContent("最大宽度") {
                    Picker("最大宽度", selection: $width) { ForEach([240, 320, 480, 640], id: \.self) { Text("\($0) 像素").tag($0) } }
                        .labelsHidden()
                }.disabled(running)
                Text("小于最大宽度的视频不会被放大；GIF 不含声音。最多 600 帧，所以 \(fps) fps 时最长 \(maxDuration, specifier: "%.1f") 秒；帧数多、画面大时会自动缩小尺寸，避免内存不足。")
                    .font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
                HStack {
                    Button {
                        let snapshot = settings
                        task = Task { await run(settings: snapshot) }
                    } label: { Label("开始转换", systemImage: "film.stack") }
                        .buttonStyle(PrimaryActionStyle()).disabled(video == nil || running || loadingVideo)
                    if running { Button("取消", role: .cancel) { task?.cancel() } }
                }
                ToolStatusRow(running: running, error: error)
            }
            if let result {
                UtilityCard {
                    Text("\(result.width) × \(result.height) · \(result.frameCount) 帧 · \(result.totalDuration, specifier: "%.2f") 秒 · \(ByteCountFormatter.string(fromByteCount: result.bytes, countStyle: .file))")
                        .font(.subheadline)
                    if resultSettings != settings {
                        OutdatedResultNotice(text: "参数已修改：这个 GIF 按修改前的设置生成，点「开始转换」才会应用新参数。")
                    }
                    if let image = UIImage(contentsOfFile: result.url.path) {
                        Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 320)
                        Text("预览只显示第一帧。").font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
                    }
                    Button { shared = SharedFile(url: result.url) } label: { Label("分享 / 保存", systemImage: "square.and.arrow.up") }
                }
            }
        }
        .onChange(of: pick) { _, item in
            // The previous copy is no longer needed; a newer pick replaces any load still running.
            loader?.cancel()
            if let old = video?.url { try? FileManager.default.removeItem(at: old) }
            video = nil; result = nil; resultSettings = nil; error = nil; loadingVideo = false
            guard let item else { return }
            loadingVideo = true
            loader = Task {
                defer { if !Task.isCancelled { loadingVideo = false } }
                do {
                    let loaded = try await item.loadTransferable(type: PickedVideo.self)
                    if Task.isCancelled { if let url = loaded?.url { try? FileManager.default.removeItem(at: url) }; return }
                    video = loaded
                } catch { if !Task.isCancelled { self.error = "视频无法读取。" } }
            }
        }
        .onChange(of: fps) { _, _ in duration = min(duration, maxDuration) }
        .sheet(item: $shared) { ShareSheet(items: $0.urls) }
        .onDisappear { task?.cancel() }
    }

    private func run(settings: Settings) async {
        guard let video else { return }
        running = true; error = nil; result = nil; resultSettings = nil
        defer { running = false }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("AIUtilityExports", isDirectory: true)
        do { try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true) }
        catch { self.error = exportFailureMessage(isOutOfSpace(error) ? .storageFull : .storageUnavailable); return }
        let options = GIFOptions(start: settings.start, duration: settings.duration, fps: settings.fps, maxWidth: settings.width)
        do { result = try await makeGIF(fromVideo: video.url, outputDirectory: output, options: options); resultSettings = settings }
        catch {
            self.error = switch error {
            case .invalidInput: "片段超出视频长度。"
            case .resourceLimitExceeded: "超出限制：视频文件超过 8 GB，或帧数 × 画面太大。请缩短时长、降低帧率或最大宽度。"
            case .storageFull, .storageUnavailable: exportFailureMessage(error)
            default: error.userMessage
            }
        }
    }
}

// MARK: - Fingerprint

@MainActor struct FingerprintToolView: View {
    private enum Method: String, CaseIterable, Identifiable {
        case strip = "去除元数据", reencode = "重新编码", noise = "像素扰动"
        var id: String { rawValue }
    }
    @State private var pick: PhotosPickerItem?
    @State private var input: Data?
    @State private var method = Method.strip
    @State private var allowPixels = false
    @State private var result: FingerprintResult?
    /// The method the shown result was made with.
    @State private var resultMethod: Method?
    @State private var running = false
    @State private var error: String?
    @State private var shareError: String?
    @State private var shared: SharedFile?
    @State private var loader: Task<Void, Never>?
    @State private var loading = false
    @State private var work: Task<Void, Never>?

    var body: some View {
        WorkspacePage {
            PageHeader(title: "图片文件指纹", subtitle: "生成新文件，原图不变")
            UtilityCard {
                let pickTitle = input == nil ? "选择图片" : "已选择图片，重新选择"
                PhotosPicker(selection: $pick, matching: .images) {
                    Label(pickTitle, systemImage: "photo")
                }.disabled(running)
                // Locked while generating; the run uses the method fixed when it started.
                Picker("方式", selection: $method) { ForEach(Method.allCases) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented)
                    .disabled(running)
                Text(explanation).font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
                if method == .noise { Toggle("我知道这会轻微改变像素", isOn: $allowPixels).disabled(running) }
                Button {
                    let chosen = method, allowed = allowPixels
                    work = Task { await run(method: chosen, allowPixels: allowed) }
                } label: { Label("生成新文件", systemImage: "touchid") }
                    .buttonStyle(PrimaryActionStyle())
                    .disabled(input == nil || running || loading || (method == .noise && !allowPixels))
                ToolStatusRow(running: running || loading, error: error)
                Text("不保证任何网站的去重判断一定会改变。").font(.caption2).foregroundStyle(UtilityTheme.inkSecondary)
            }
            if let result {
                UtilityCard {
                    if let resultMethod, resultMethod != method {
                        OutdatedResultNotice(text: "方式已修改：这个文件是用「\(resultMethod.rawValue)」生成的，点「生成新文件」才会按新方式处理。")
                    }
                    Label(result.bytesChanged ? "文件字节已改变" : "文件字节没有变化（原图已经是规范格式）",
                          systemImage: result.bytesChanged ? "checkmark.circle" : "equal.circle")
                    metadataLine(result.metadata)
                    // Says exactly what was checked; nothing beyond these fields is claimed.
                    Text("只检查常见的元数据字段（EXIF、GPS、TIFF、IPTC、XMP 等，每一帧都查）以及 PNG 文本块和 JPEG 注释，不能保证文件中没有其他附带信息。")
                        .font(.caption2).foregroundStyle(UtilityTheme.inkSecondary)
                    Text("\(ByteCountFormatter.string(fromByteCount: Int64(result.data.count), countStyle: .file)) · \(result.typeIdentifier)")
                        .font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
                    Button {
                        let ext = result.typeIdentifier == "public.png" ? "png" : result.typeIdentifier == "public.jpeg" ? "jpg"
                            : (UTType(result.typeIdentifier)?.preferredFilenameExtension ?? "img")
                        do { shared = SharedFile(url: try temporaryExport(result.data, ext: ext)); shareError = nil }
                        catch { shareError = exportFailureMessage(error) }
                    } label: { Label("分享 / 保存", systemImage: "square.and.arrow.up") }
                    ToolStatusRow(running: false, error: shareError)
                }
            }
        }
        .onChange(of: pick) { _, item in
            // Loading and generating are tracked apart: a newer pick replaces a load, but the picker stays
            // locked while a file is generated so a result never appears under a different image.
            loader?.cancel()
            input = nil; result = nil; resultMethod = nil; error = nil; shareError = nil; loading = false
            guard let item else { return }
            loading = true
            loader = Task {
                let data = try? await item.loadTransferable(type: Data.self)
                guard !Task.isCancelled else { return }
                loading = false
                input = data; if data == nil { error = "图片无法读取。" }
            }
        }
        .sheet(item: $shared) { ShareSheet(items: $0.urls) }
        .onDisappear { work?.cancel() }
    }

    private var explanation: String {
        switch method {
        case .strip: "不重新压缩像素，只去掉位置、设备、时间等信息；部分格式不支持无损处理会提示失败。"
        case .reencode: "解码后重新编码，会去掉元数据。PNG、JPEG 保持原格式，其他照片（如 HEIC）输出 JPEG；JPEG 可能有极轻微画质变化。动图不支持。"
        case .noise: "约八分之一的像素在一个颜色通道上 ±1，肉眼几乎看不出；结果为 8 位 sRGB 的 PNG（无损保存扰动，文件可能比原图大）。动图不支持。"
        }
    }

    /// The metadata verdict, worded for what was verified on the new file and nothing more.
    @ViewBuilder private func metadataLine(_ check: MetadataCheck) -> some View {
        switch check {
        case .removed:
            Label("已移除检测到的识别信息（位置、设备、时间等），新文件中未再检测到", systemImage: "location.slash")
        case .noneFound:
            Label("新文件中没有检测到常见的识别信息（位置、设备、时间等）", systemImage: "location.slash")
        case .stillPresent:
            Label("新文件中仍检测到识别信息（位置、设备、时间等），分享前请注意", systemImage: "exclamationmark.triangle")
                .foregroundStyle(UtilityTheme.danger)
        case .unverified:
            Label("无法完整检查这个文件的元数据，不能确认识别信息已全部去除", systemImage: "questionmark.circle")
                .foregroundStyle(UtilityTheme.danger)
        }
    }

    private func run(method: Method, allowPixels: Bool) async {
        guard let input else { return }
        running = true; error = nil; shareError = nil; result = nil; resultMethod = nil
        defer { running = false }
        let options: FingerprintOptions = switch method {
        case .strip: FingerprintOptions(method: .stripMetadata)
        case .reencode: FingerprintOptions(method: .reencode)
        case .noise: FingerprintOptions(method: .subtlePixelNoise, allowPixelChanges: allowPixels, noiseSeed: UInt64.random(in: 1...UInt64.max))
        }
        do { result = try await rewriteFingerprint(input, options: options); resultMethod = method }
        catch {
            self.error = switch error {
            case .unsupportedFormat where method != .strip: "这张图无法处理：动图（多帧）只能用「去除元数据」，或格式不支持。"
            case .unsupportedFormat: "无法无损去除这张图的元数据：格式不支持，或处理后仍检测到识别信息、帧数不一致。可改用「重新编码」。"
            default: error.userMessage
            }
        }
    }
}

// MARK: - Reverse search

@MainActor struct SearchToolView: View {
    private enum Source: String, CaseIterable, Identifiable {
        case soutubot = "搜图 Bot 酱", sauceNAO = "SauceNAO"
        var id: String { rawValue }
    }
    @State private var source = Source.soutubot
    @State private var strict = false
    @State private var keyDraft = ""
    @State private var hasKey = SauceNAOKeychain.isConfigured
    @State private var pick: PhotosPickerItem?
    @State private var outcome: ReverseSearchResult?
    @State private var running = false
    @State private var error: String?
    @State private var searchTask: Task<Void, Never>?
    /// Bumped whenever a search starts or is abandoned; a search may only touch the page while its token is current.
    @State private var generation = 0

    var body: some View {
        WorkspacePage {
            PageHeader(title: "反向搜图", subtitle: "只上传你选的这一张图片")
            UtilityCard {
                HStack { Text("搜索来源").font(.headline); Spacer(); StatusChip(status: .untested) }
                Picker("来源", selection: $source) { ForEach(Source.allCases) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented)
                    .disabled(running) // The running search already has its destination fixed.
                switch source {
                case .soutubot:
                    Toggle("严格模式（减少相似但不同的结果）", isOn: $strict).font(.subheadline).disabled(running)
                    Text("不需要 Key。按网页本身的请求方式接入，这个接口没有公开文档，网站改版后可能失效。结果可能包含成人向内容。")
                        .font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
                case .sauceNAO:
                    sauceNAOKey
                }
            }
            UtilityCard {
                PhotosPicker(selection: $pick, matching: .images) { Label("选择图片并搜索", systemImage: "magnifyingglass") }
                    .disabled(running || (source == .sauceNAO && !hasKey))
                ToolStatusRow(running: running, error: error)
                if let outcome {
                    // A partial answer keeps its matches but never reads as a complete search.
                    if !outcome.isComplete {
                        Label("部分搜索来源没有正常返回，结果可能不完整。", systemImage: "exclamationmark.circle")
                            .font(.footnote).foregroundStyle(UtilityTheme.poc)
                    }
                    if outcome.matches.isEmpty {
                        Text(outcome.isComplete ? "没有找到足够相似的结果。" : "已返回的来源中没有找到足够相似的结果，可以稍后重试。")
                            .font(.subheadline)
                    }
                    ForEach(Array(outcome.matches.enumerated()), id: \.offset) { _, match in result(match) }
                }
            }
        }
        .onChange(of: pick) { _, item in
            guard let item else { return }
            startSearch(item)
        }
        .onChange(of: source) { _, _ in abandonSearch(); pick = nil; outcome = nil; error = nil }
        .onDisappear { abandonSearch(); pick = nil }
    }

    /// Fixes where the picked image goes before anything is awaited: the provider is built from the source and
    /// options chosen at this moment, so changing them later cannot redirect this upload.
    private func startSearch(_ item: PhotosPickerItem) {
        abandonSearch()
        let provider: any ReverseImageSearchProvider = switch source {
        case .soutubot: SoutubotProvider(strict: strict)
        case .sauceNAO: SauceNAOProvider(credentials: SauceNAOKeychain())
        }
        let token = generation
        running = true; error = nil; outcome = nil
        searchTask = Task { await search(item, with: provider, token: token) }
    }

    /// Cancels the running search and invalidates its token, so a late result or error from it is dropped.
    private func abandonSearch() {
        searchTask?.cancel(); searchTask = nil
        generation &+= 1
        running = false
    }

    @ViewBuilder private var sauceNAOKey: some View {
        if hasKey {
            HStack {
                Label("SauceNAO Key 已保存在本机钥匙串", systemImage: "key.fill").font(.subheadline)
                Spacer()
                Button("移除", role: .destructive) {
                    // Only report removal when the Keychain confirms it; otherwise the key is still there.
                    if SauceNAOKeychain.remove() { hasKey = false; error = nil } else { error = "Key 移除失败：钥匙串暂时无法访问，Key 仍保存在本机，请稍后再试。" }
                }
                .disabled(running)
            }
        } else {
            SecureField("在 saucenao.com 账号页获取的 API Key", text: $keyDraft).utilityField().disabled(running)
            Button("保存 Key") {
                let key = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                // Same format check the search uses; saving a key it would refuse only looked successful.
                guard SauceNAOProvider.validKey(key) else { error = "Key 格式不对：应为 saucenao.com 账号页上的一串字母和数字。"; return }
                if SauceNAOKeychain.save(key) { hasKey = true; keyDraft = ""; error = nil } else { error = "Key 保存失败。" }
            }
            .disabled(running || keyDraft.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        Text("这个 Key 与 AI 供应商的 Key 分开保存，不会用于翻译。").font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
    }

    private func result(_ match: ReverseSearchMatch) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top) {
                if let thumbnail = match.thumbnail {
                    AsyncImage(url: thumbnail) { image in image.resizable().scaledToFill() } placeholder: {
                        Color.secondary.opacity(0.15)
                    }
                    .frame(width: 56, height: 56).clipShape(RoundedRectangle(cornerRadius: 6))
                    .accessibilityHidden(true)
                }
                Text(match.title ?? match.indexName).font(.subheadline.weight(.semibold)).lineLimit(2)
                Spacer()
                if let similarity = match.similarity {
                    // SauceNAO reports a percentage; Bot 酱 reports its own score.
                    if match.service == .sauceNAO {
                        Text("\(similarity, specifier: "%.1f")%").font(.caption.monospacedDigit())
                    } else {
                        Text("分数 \(similarity, specifier: "%.1f")").font(.caption.monospacedDigit())
                    }
                }
            }
            if let author = match.author { Text(author).font(.caption).foregroundStyle(UtilityTheme.inkSecondary) }
            Text(match.indexName).font(.caption2).foregroundStyle(UtilityTheme.inkSecondary).lineLimit(1)
            ForEach(match.links, id: \.self) { link in
                Link(destination: link) { Text(link.host ?? link.absoluteString).font(.caption) }
            }
            Divider()
        }
    }

    /// Runs one search against the provider fixed in `startSearch`. After every await it checks that it is still
    /// the current search; a cancelled or superseded one never uploads and never writes results or errors.
    private func search(_ item: PhotosPickerItem, with provider: any ReverseImageSearchProvider, token: Int) async {
        func isCurrent() -> Bool { token == generation && !Task.isCancelled }
        defer { if token == generation { running = false; pick = nil } }
        guard let original = try? await item.loadTransferable(type: Data.self) else {
            if isCurrent() { error = "图片无法读取。" }
            return
        }
        guard isCurrent() else { return }
        // Upload a re-encoded JPEG: HEIC photos are accepted, large ones fit the services' size limits, and EXIF
        // (location, device) is not sent along with the picture.
        guard let data = await Task.detached(priority: .userInitiated, operation: { searchUpload(original) }).value else {
            if isCurrent() { error = "这张图片无法转换为可上传的格式。" }
            return
        }
        // Last check before anything leaves the device.
        guard isCurrent() else { return }
        do {
            let found = try await provider.search(image: data)
            guard isCurrent() else { return }
            outcome = found
        } catch {
            guard isCurrent() else { return }
            self.error = error.userMessage
        }
    }
}

/// Oriented JPEG for reverse search, long edge at most 2048 px, no metadata copied.
func searchUpload(_ data: Data) -> Data? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                   kCGImageSourceThumbnailMaxPixelSize: 2048] as CFDictionary
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
    let output = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, "public.jpeg" as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
    guard CGImageDestinationFinalize(destination), output.length > 0 else { return nil }
    return output as Data
}
