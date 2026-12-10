import SwiftUI
import PhotosUI
import UIKit
import ImageIO
import AIUtilityCore
import AIUtilityAppleServices

@MainActor struct ScreenshotView: View {
    @EnvironmentObject private var app: AppModel
    @State private var photo: PhotosPickerItem?
    /// This page instance. Recognition state is shared by all windows; only the page that started a run cancels it.
    @State private var pageID = UUID()
    /// The loaded screenshot lives in AppModel, so it survives the page being rebuilt (iPad sidebar switches,
    /// Split View width changes). `loadedPhoto` keeps a restarted `.task(id:)` from re-running OCR over edited text.
    private var loadedPhoto: PhotosPickerItem? {
        get { app.screenshot.photo } nonmutating set { app.screenshot.photo = newValue }
    }
    private var imageData: Data? {
        get { app.screenshot.data } nonmutating set { app.screenshot.data = newValue }
    }
    private var preview: UIImage? {
        get { app.screenshot.preview } nonmutating set { app.screenshot.preview = newValue }
    }
    private var ocrStatus: String {
        get { app.screenshot.status ?? "选择截图后在设备本地识别，可框选只识别一部分，识别结果可编辑。识别语言跟随下方的源语言。" }
        nonmutating set { app.screenshot.status = newValue }
    }
    /// Selection in the displayed image, normalised 0…1 with a top-left origin.
    @State private var region = CGRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9)
    @State private var useRegion = false
    private var recognizing: Bool { app.isRunning(.recognition) }
    private var translating: Bool { app.isRunning(.translation(.discordScreenshot)) }
    /// A newly picked photo is still loading (in any window): the image and text on screen are about to be replaced.
    private var loadingPhoto: Bool { app.screenshot.isLoading }
    /// Edits go through the draft, which tracks manual changes and which image the text belongs to.
    private var draftText: Binding<String> {
        Binding(get: { app.screenshotText.text }, set: { app.screenshotText.edit($0) })
    }
    var body: some View {
        WorkspacePage {
            PageHeader(title: "读懂每一张截图", subtitle: "Discord 对话与图片文字 · 本地 OCR")
            UtilityCard {
                let pickTitle = preview == nil ? "选择截图" : "换一张截图"
                PhotosPicker(selection: $photo, matching: .images) {
                    Label(pickTitle, systemImage: "photo.badge.plus").frame(maxWidth: .infinity)
                }.buttonStyle(PrimaryActionStyle()).disabled(recognizing || translating)
                if let preview {
                    Toggle("只识别框选区域", isOn: $useRegion).font(.subheadline).disabled(recognizing)
                    if useRegion {
                        RegionSelector(image: preview, region: $region)
                        Text("拖动方框移动，拖右下角圆点调整大小。").font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
                    } else {
                        Image(uiImage: preview).resizable().scaledToFit().frame(maxHeight: 280)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    HStack {
                        Button(useRegion ? "识别框选区域" : "识别整张图") { recognize() }
                            .buttonStyle(PrimaryActionStyle()).disabled(recognizing || translating || loadingPhoto)
                        if loadingPhoto && !recognizing { ProgressView() }
                        if recognizing {
                            ProgressView()
                            if app.isOwned(.recognition, by: pageID) {
                                Button("取消", role: .cancel) { app.cancelOperation(.recognition, owner: pageID) }
                            } else {
                                Text("另一个窗口正在识别").font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
                            }
                        }
                    }
                }
                Text(ocrStatus).font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
                draftNotices
            }
            TranslationPanel(feature: .discordScreenshot, input: draftText,
                             inputLocked: recognizing || loadingPhoto || app.screenshotText.pendingRecognition != nil,
                             translationBlocked: app.screenshotText.isFromAnotherImage)
        }
        .task(id: photo) {
            guard let photo, photo != loadedPhoto else { return }
            // Photos may take a while (iCloud download). Until this load ends, recognition and translation of the image
            // still shown stay off in every window; a newer pick (here or in another window) takes the token over and
            // this load's image is then dropped (review P3-02).
            let token = UUID()
            app.screenshot.loading = token
            ocrStatus = "正在载入截图…"
            defer { if app.screenshot.loading == token { app.screenshot.loading = nil } }
            do {
                guard let data = try await photo.loadTransferable(type: Data.self), let image = UIImage(data: data) else {
                    throw AIUtilityError.invalidRequest
                }
                try Task.checkCancellation()
                guard app.screenshot.loading == token else { return } // A newer pick replaced this one.
                app.screenshot.loading = nil
                imageData = data; preview = image; loadedPhoto = photo
                // The text on screen now belongs to the previous image until it is re-recognised or confirmed.
                app.screenshotText.imageChanged()
                region = CGRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9)
                ocrStatus = "已载入截图，正在本机识别文字…"
                recognize()
            } catch {
                guard app.screenshot.loading == token else { return }
                ocrStatus = Task.isCancelled ? "截图载入已取消，当前仍是原来的截图。" : "截图无法读取，当前仍是原来的截图。"
            }
        }
        .onDisappear { app.cancelOperations(ownedBy: pageID) }
        #if DEBUG
        .onAppear {
            // Review screenshots only: show the selection box on a bundled image (no recognition run).
            if ReviewLaunch.screenshotRegion, preview == nil, let sample = UIImage(named: "LaunchArt") {
                preview = sample; imageData = sample.jpegData(compressionQuality: 0.8)
                useRegion = true; region = CGRect(x: 0.1, y: 0.08, width: 0.8, height: 0.22)
                ocrStatus = "预览：框选区域示例。"
            }
        }
        #endif
    }

    /// A recognition result waiting for the user's choice, text that belongs to another image, and the way back to the
    /// text a recognition replaced. Nothing here sends anything.
    @ViewBuilder private var draftNotices: some View {
        let draft = app.screenshotText
        if let pending = draft.pendingRecognition {
            VStack(alignment: .leading, spacing: 6) {
                Label("新的识别结果与你修改过的文字不同，没有自动替换。", systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(UtilityTheme.ink)
                Text(pending).font(.caption).lineLimit(4).foregroundStyle(UtilityTheme.inkSecondary)
                HStack {
                    Button("替换为识别结果") { app.screenshotText.acceptPendingRecognition() }.buttonStyle(.bordered)
                    Button("保留我的修改") { app.screenshotText.keepEditedText() }.buttonStyle(.bordered)
                }
                Text("替换后仍可点「恢复上一版文字」找回修改过的文字。").font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
            }
        } else if draft.isFromAnotherImage {
            VStack(alignment: .leading, spacing: 6) {
                Label("下方文字不是从当前这张截图识别的（可能来自上一张截图，或这张图的识别失败、已取消）。重新识别，或确认后才能翻译。",
                      systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(UtilityTheme.ink)
                HStack {
                    Button("重新识别") { recognize() }.buttonStyle(.bordered)
                        .disabled(recognizing || translating || loadingPhoto || imageData == nil)
                    Button("仍使用这段文字") { app.screenshotText.confirmForCurrentImage() }.buttonStyle(.bordered)
                        .disabled(recognizing || translating || loadingPhoto)
                }
            }
        }
        if draft.canRestorePrevious {
            Button("恢复上一版文字", systemImage: "arrow.uturn.backward") { app.screenshotText.restorePrevious() }
                .font(.caption).disabled(recognizing || translating)
        }
    }

    /// Local OCR failures in words that fit an on-device step (the shared texts describe provider requests).
    static func ocrMessage(_ error: any Error, source: SourceLanguage?) -> String {
        switch AIUtilityError.sanitized(error) {
        case .invalidRequest where source?.language == nil:
            "这张图没能在本机识别（源语言为「自动检测」）。可以在下方语言里选一个具体的源语言，或框选文字区域后再试。"
        case .invalidRequest:
            "这张图无法在本机识别：格式不支持，或图片无法解码。"
        case .unsupportedPlatform: "这台设备的本机识别不支持所选语言。"
        case .timeout: "本机识别超时，可以缩小框选范围后再试。"
        case .configurationBusy: "上一次识别或翻译还没结束，请稍候再试。"
        default: UserFacingError.text(error)
        }
    }

    private func recognize() {
        guard let data = imageData else { return }
        guard !loadingPhoto else { ocrStatus = "正在载入新截图，载入后会自动识别。"; return }
        guard !translating else { ocrStatus = "正在翻译，结束后再点「识别」。"; return }
        guard let ticket = app.beginOperation(.recognition, owner: pageID) else {
            ocrStatus = "另一个窗口正在识别，结束后再点「识别」。"; return
        }
        let box = useRegion ? region : nil
        // The result applies only to this image: a newer image makes it stale (see ScreenshotTextDraft).
        let image = app.screenshotText.image
        let task = Task {
            defer { app.finishOperation(ticket) }
            var source: SourceLanguage?
            do {
                // The same loaded pair the pickers show and the translation uses, not a separate read from disk.
                let languages = await app.loadedLanguages(for: .discordScreenshot)
                try Task.checkCancellation()
                // Vision uses a bottom-left origin on the orientation-corrected image.
                let ocrRegion = try box.map {
                    try OCRRegion(x: max(0, $0.minX), y: max(0, 1 - $0.maxY), width: min($0.width, 1 - max(0, $0.minX)),
                                  height: min($0.height, 1 - max(0, 1 - $0.maxY)))
                }
                source = languages.source
                // On-device recognition takes at most 32 MB (large stitched PNGs exceed it): recognise a smaller
                // oriented JPEG copy instead. Regions are normalised, so the selection still applies.
                let shrunk = data.count > recognitionByteLimit
                var input = data
                if shrunk {
                    ocrStatus = "图片超过 32 MB，正在缩小后识别…"
                    guard let copy = await Task.detached(priority: .userInitiated, operation: { recognitionCopy(data) }).value else {
                        if !Task.isCancelled, image == app.screenshotText.image { ocrStatus = "这张图超过 32 MB，缩小后仍无法在本机识别。" }
                        return
                    }
                    try Task.checkCancellation()
                    input = copy
                }
                let draft = try await app.services.screenshots.recognize(imageData: input, source: languages.source, region: ocrRegion)
                try Task.checkCancellation()
                guard app.isCurrent(ticket) else { return }
                let seconds = Double(draft.recognitionDuration.components.attoseconds) / 1e18 + Double(draft.recognitionDuration.components.seconds)
                let note = shrunk ? "（图片超过 32 MB，已缩小后识别）" : ""
                let summary = "按「\(languages.source.title)」识别 \(draft.lines.count) 行，用时 \(String(format: "%.1f", seconds)) 秒\(note)。"
                switch app.screenshotText.recognized(draft.text, image: image) {
                case .applied:
                    ocrStatus = draft.lines.isEmpty ? "未识别到文字\(note)，可调整框选范围、换源语言或手动输入。"
                        : summary + "只有点击翻译才会发送文字。"
                case .keptExisting:
                    ocrStatus = "未识别到文字\(note)，原有文字保持不变。可调整框选范围、换源语言或手动输入。"
                case .needsConfirmation:
                    ocrStatus = summary + "你修改过的文字没有被替换，请在下方选择。"
                case .staleImage:
                    break // A newer image is shown; its own recognition reports the status.
                }
            } catch {
                guard image == app.screenshotText.image else { return }
                ocrStatus = Task.isCancelled ? "识别已取消。" : Self.ocrMessage(error, source: source)
            }
        }
        app.attach(task, to: ticket)
    }
}

/// Draggable, resizable selection box over an image. `region` is normalised with a top-left origin.
@MainActor struct RegionSelector: View {
    let image: UIImage
    @Binding var region: CGRect
    @State private var moveStart: CGRect?
    @State private var resizeStart: CGRect?
    private let minimum: CGFloat = 0.05

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let frame = CGRect(x: region.minX * size.width, y: region.minY * size.height,
                               width: region.width * size.width, height: region.height * size.height)
            ZStack(alignment: .topLeading) {
                Image(uiImage: image).resizable().frame(width: size.width, height: size.height)
                Color.black.opacity(0.35)
                    .mask {
                        Rectangle().overlay(alignment: .topLeading) {
                            Rectangle().frame(width: frame.width, height: frame.height)
                                .offset(x: frame.minX, y: frame.minY).blendMode(.destinationOut)
                        }
                        .compositingGroup()
                    }
                    .allowsHitTesting(false)
                Rectangle().strokeBorder(UtilityTheme.brand, lineWidth: 2)
                    .background(Color.white.opacity(0.001))
                    .frame(width: frame.width, height: frame.height)
                    .offset(x: frame.minX, y: frame.minY)
                    .gesture(DragGesture().onChanged { value in
                        let start = moveStart ?? region
                        if moveStart == nil { moveStart = start }
                        let x = min(max(0, start.minX + value.translation.width / size.width), 1 - start.width)
                        let y = min(max(0, start.minY + value.translation.height / size.height), 1 - start.height)
                        region = CGRect(x: x, y: y, width: start.width, height: start.height)
                    }.onEnded { _ in moveStart = nil })
                Circle().fill(UtilityTheme.brand).frame(width: 26, height: 26)
                    .overlay(Circle().strokeBorder(.white, lineWidth: 2))
                    .offset(x: frame.maxX - 13, y: frame.maxY - 13)
                    .gesture(DragGesture().onChanged { value in
                        let start = resizeStart ?? region
                        if resizeStart == nil { resizeStart = start }
                        let width = min(max(minimum, start.width + value.translation.width / size.width), 1 - start.minX)
                        let height = min(max(minimum, start.height + value.translation.height / size.height), 1 - start.minY)
                        region = CGRect(x: start.minX, y: start.minY, width: width, height: height)
                    }.onEnded { _ in resizeStart = nil })
                    .accessibilityLabel("调整框选大小")
            }
        }
        .aspectRatio(image.size.width / max(image.size.height, 1), contentMode: .fit)
        .frame(maxHeight: 360)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("截图框选区域")
    }
}

/// One subtitle entry with two sources: pasted text (available) and live cross-app captions (PoC).
@MainActor struct SubtitleView: View {
    private enum Mode: String, CaseIterable, Identifiable {
        case paste, live
        var id: String { rawValue }
        var title: String { self == .paste ? "粘贴文本" : "实时字幕" }
    }
    @EnvironmentObject private var app: AppModel
    @State private var mode = Mode.paste
    @State private var showLiveInfo = false
    var body: some View {
        WorkspacePage {
            PageHeader(title: "字幕工作台", subtitle: "粘贴文本翻译可用 · 实时字幕规划中 · 共用字幕模型")
            Picker("字幕来源", selection: $mode) {
                ForEach(Mode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 360)
            switch mode {
            case .paste:
                TranslationPanel(feature: .videoSubtitle, input: $app.subtitleDraft)
            case .live:
                UtilityCard {
                    HStack {
                        Label("跨 App 实时字幕 · PiP", systemImage: "pip").font(.headline)
                        Spacer()
                        StatusChip(status: .poc)
                    }
                    Text("采集其他 App 正在播放的声音，本地识别后在画中画小窗中显示字幕，并用字幕模型翻译。目前是独立的诊断 PoC，尚未接入本 App，也未经真机验证，暂不可用。")
                        .font(.subheadline).foregroundStyle(UtilityTheme.inkSecondary)
                    Button("了解进度") { showLiveInfo = true }.buttonStyle(.bordered)
                }
            }
        }
        .sheet(isPresented: $showLiveInfo) { LiveCaptionInfoSheet() }
    }
}

/// What the shown translation was made from (text, languages, provider, model and configuration version; see
/// `TranslationOutputOrigin`), and how the latest attempt after it ended. A translation is replaced only by a successful
/// one: after a failed or cancelled attempt the previous translation stays, labelled.
struct TranslationOutputState: Equatable {
    enum Interruption: Equatable { case failed, cancelled }
    var origin: TranslationOutputOrigin
    var interruption: Interruption?
}

@MainActor struct TranslationPanel: View {
    @EnvironmentObject private var app: AppModel
    let feature: TranslationFeature
    @Binding var input: String
    var inputLocked = false
    /// The text may not be sent as it is (the screenshot page explains why and how to resolve it).
    var translationBlocked = false
    /// This page instance. The run is shared by all windows; only the page that started it cancels it.
    @State private var pageID = UUID()
    private var operation: TranslationOperation { .translation(feature) }
    private var translating: Bool { app.isRunning(operation) }
    private var translatingElsewhere: Bool { translating && !app.isOwned(operation, by: pageID) }
    /// The pair the pickers show; nil until loaded, and translation waits for it.
    private var languages: TranslationLanguages? { app.languageSelections.languages(for: feature) }
    /// Kept in AppModel per feature so a rebuilt page still shows the last result.
    private var output: String {
        get { app.translationOutput[feature] ?? "" } nonmutating set { app.translationOutput[feature] = newValue }
    }
    private var outputState: TranslationOutputState? {
        get { app.translationOutputState[feature] } nonmutating set { app.translationOutputState[feature] = newValue }
    }
    /// Labels for a shown translation that is not the result of the latest attempt or of the current text.
    private var staleNotes: [String] {
        guard !output.isEmpty else { return [] }
        var notes: [String] = []
        if translating {
            notes.append("正在翻译；以下仍是上一次的译文，新译文成功后才会替换。")
        } else if let interruption = outputState?.interruption {
            switch interruption {
            case .failed: notes.append("以下是上一次的译文；本次翻译失败。")
            case .cancelled: notes.append("以下是上一次的译文；本次翻译已取消。")
            }
        }
        guard let origin = outputState?.origin else { return notes }
        // The same text with another language pair, provider, model or Key is a different request (review P3-01).
        let model = origin.model.map { " · \($0)" } ?? ""
        let differences = origin.differences(text: input, languages: languages, provider: provider.wrappedValue,
                                             configurationVersion: { app.keyChecks.configurationVersion(of: $0) })
        for difference in differences {
            switch difference {
            case .text:
                notes.append("原文已改动，以下译文对应改动前的原文。")
            case .languages:
                notes.append("语言已改动，以下译文按「\(origin.languages.source.title) → \(origin.languages.target.title)」翻译。")
            case .provider:
                notes.append("供应商已切换，以下译文由 \(origin.provider.title)\(model) 生成，不是当前所选供应商的结果。")
            case .configuration:
                notes.append("\(origin.provider.title) 的 Key 或模型已变更，以下译文由变更前的配置\(model)生成。")
            }
        }
        return notes
    }
    @State private var status = "在设置中验证 Key 和模型后即可使用。"
    private var provider: Binding<ProviderID> {
        feature == .discordScreenshot ? $app.screenshotProvider : $app.subtitleProvider
    }
    var body: some View {
        UtilityCard {
            Picker("供应商", selection: provider) {
                ForEach(ProviderID.allCases, id: \.self) { Text($0.title).tag($0) }
            }.disabled(translating)
            SharedLanguagePickers(feature: feature, disabled: translating)
            Text("原文").font(.headline)
            TextEditor(text: $input).frame(minHeight: 150, maxHeight: 250)
                .scrollContentBackground(.hidden).utilityField()
                .accessibilityLabel("待翻译文字").disabled(translating || inputLocked)
            HStack {
                Button("翻译") { translate() }.buttonStyle(PrimaryActionStyle())
                    .disabled(translating || inputLocked || translationBlocked || languages == nil
                              || input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if translating {
                    ProgressView()
                    if !translatingElsewhere {
                        Button("取消", role: .cancel) { app.cancelOperation(operation, owner: pageID) }
                    }
                }
            }
            Text(translatingElsewhere ? "另一个窗口正在翻译这一项，完成后译文会同步显示在这里。" : status)
                .font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
            if !output.isEmpty {
                Divider()
                HStack {
                    Text("译文").font(.headline)
                    Spacer()
                    Button("复制", systemImage: "doc.on.doc") { UIPasteboard.general.string = output }
                }
                let notes = staleNotes
                ForEach(notes, id: \.self) { note in
                    Label(note, systemImage: "clock.arrow.circlepath")
                        .font(.footnote).foregroundStyle(UtilityTheme.ink)
                }
                Text(output).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    .opacity(notes.isEmpty ? 1 : 0.8)
            }
        }
        .onDisappear { app.cancelOperations(ownedBy: pageID) }
    }
    static func timeout(for provider: ProviderID, feature: TranslationFeature, services: AIUtilityServices) async -> TimeInterval {
        guard let model = try? await services.configurations.models(provider: provider)[feature],
              let settings = try? await services.preferences.reasoningSettings(provider: provider, model: model) else { return 30 }
        return min(180, max(30, 30 + Double(settings.totalOutputTokens) / 200))
    }

    /// Errors raised locally before any request, worded for this panel; everything else uses the shared texts.
    static func message(_ error: any Error) -> String {
        switch AIUtilityError.sanitized(error) {
        case .invalidRequest: "原文太长（上限约 24 KB，约 8000 个汉字），或自动检测无法确定语言（例如繁体中文、太短的文字）。可以分段翻译，或手动选择源语言。"
        case .configurationBusy: "翻译期间 Key 有变动，或上一次翻译还没结束。这次没有发送，请稍候再试。"
        case .outputTruncated: "译文超过了「总输出上限」被截断，未作为结果使用。可以在 设置 → AI 供应商与模型 调大上限，或分段翻译。"
        // A translation reads the saved Keys and the translation settings file; either may be unreadable (review P3-15).
        default: UserFacingError.text(error, store: .keychainOrSettingsFile)
        }
    }

    private func translate() {
        guard !translationBlocked, !inputLocked, let selected = languages else { return }
        let text = input, selectedProvider = provider.wrappedValue, feature = feature
        // One run per feature across all windows; a second window waits for this one.
        guard let ticket = app.beginOperation(operation, owner: pageID) else { return }
        // What this request is made with, recorded with its result (review P3-01).
        let version = app.keyChecks.configurationVersion(of: selectedProvider)
        // The previous translation stays until this one succeeds (see TranslationOutputState).
        status = "正在请求所选模型…"
        let task = Task {
            defer { app.finishOperation(ticket) }
            do {
                // A larger saved output cap (and reasoning) takes longer: the fixed 30 s default would time out
                // non-streaming requests that are still running and billed. Allow up to 180 s for large caps.
                let timeout = await Self.timeout(for: selectedProvider, feature: feature, services: app.services)
                let model = try? await app.services.configurations.models(provider: selectedProvider)[feature]
                status = "正在请求所选模型…（最长等待 \(Int(timeout)) 秒）"
                // Typed overload: the pair shown above, which is also the saved per-feature preference.
                let result = try await app.services.translation.translateMeasured(text, provider: selectedProvider,
                    feature: feature, languages: selected, timeout: timeout)
                try Task.checkCancellation()
                guard app.isCurrent(ticket) else { return }
                output = result.text
                // A Key or model change committed while this ran keeps the old version here, so the result is labelled.
                let origin = TranslationOutputOrigin(text: text, languages: selected, provider: selectedProvider,
                                                     model: result.requestedAPI ? model : nil,
                                                     configurationVersion: version, requestedAPI: result.requestedAPI)
                outputState = TranslationOutputState(origin: origin, interruption: nil)
                status = result.requestedAPI ? "已收到译文。" : "检测到原文已经是目标语言，没有调用模型，原样显示。"
            } catch {
                status = Self.message(error)
                // Keep the previous translation and mark it as not this attempt's result.
                if app.isCurrent(ticket), !output.isEmpty, var state = outputState {
                    state.interruption = AIUtilityError.sanitized(error) == .cancelled ? .cancelled : .failed
                    outputState = state
                }
            }
        }
        app.attach(task, to: ticket)
    }
}

/// Source and target pickers for the one language pair per feature kept in AppModel: every window and the settings
/// page show the same pair, and OCR and translation both use it. A choice applies at once and is then saved; a read
/// finishing late or for the other feature never replaces it. Disabled until the pair has loaded.
@MainActor struct SharedLanguagePickers: View {
    @EnvironmentObject private var app: AppModel
    let feature: TranslationFeature
    var disabled = false

    private var languages: TranslationLanguages? { app.languageSelections.languages(for: feature) }
    private var sources: [SourceLanguage] {
        // Automatic detection is offered only when the engine really has a local detector.
        SourceLanguage.allCases.filter { $0 != .automatic || app.services.translation.supportsAutomaticTextDetection }
    }
    private var sourceBinding: Binding<SourceLanguage> {
        let feature = feature
        return Binding(get: { app.languageSelections.languages(for: feature)?.source ?? TranslationLanguages().source },
                       set: { value in
                           guard var pair = app.languageSelections.languages(for: feature) else { return }
                           pair.source = value
                           app.selectLanguages(pair, for: feature)
                       })
    }
    private var targetBinding: Binding<SupportedLanguage> {
        let feature = feature
        return Binding(get: { app.languageSelections.languages(for: feature)?.target ?? TranslationLanguages().target },
                       set: { value in
                           guard var pair = app.languageSelections.languages(for: feature) else { return }
                           pair.target = value
                           app.selectLanguages(pair, for: feature)
                       })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("源语言", selection: sourceBinding) {
                ForEach(sources, id: \.self) { Text($0.title).tag($0) }
            }
            Picker("目标语言", selection: targetBinding) {
                ForEach(SupportedLanguage.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            if let languages, languages.source.language == languages.target {
                Text("源语言与目标语言相同时直接返回原文，不调用模型。")
                    .font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
            }
            switch app.languageSelections.problem(for: feature) {
            case .loadFailed?:
                Label("语言设置读取失败，暂用默认值。", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(UtilityTheme.danger)
            case .saveFailed?:
                Label("语言设置保存失败，本次运行中识别和翻译仍按所选语言进行。", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(UtilityTheme.danger)
            case nil:
                EmptyView()
            }
        }
        .disabled(disabled || languages == nil)
        .task(id: feature) { await app.refreshLanguages(feature) }
    }
}

/// Byte cap of on-device recognition (`VisionOCRService`).
let recognitionByteLimit = 32_000_000

/// Oriented JPEG copy within 16 384 px per side and 40 MP (what recognition scales to anyway), for files over
/// the recognition byte cap. Nil when the image cannot be decoded or the copy is still too large.
func recognitionCopy(_ data: Data) -> Data? {
    guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
          let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
          width > 0, height > 0 else { return nil }
    let scale = min(1, 16_384 / max(width, height), (40_000_000 / (width * height)).squareRoot())
    let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                   kCGImageSourceThumbnailMaxPixelSize: max(1, Int(max(width, height) * scale))] as CFDictionary
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
    let output = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, "public.jpeg" as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
    guard CGImageDestinationFinalize(destination), output.length > 0, output.length <= recognitionByteLimit else { return nil }
    return output as Data
}
