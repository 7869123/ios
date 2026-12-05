import SwiftUI
import PhotosUI
import UIKit
import ImageIO
import AIUtilityCore
import AIUtilityAppleServices

@MainActor struct ScreenshotView: View {
    @EnvironmentObject private var app: AppModel
    @State private var photo: PhotosPickerItem?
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
    /// Selection in the displayed image, normalised 0…1 with a top-left origin.
    @State private var region = CGRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9)
    @State private var useRegion = false
    @State private var recognizing = false
    @State private var translating = false
    @State private var operation: Task<Void, Never>?
    @State private var ocrStatus = "选择截图后在设备本地识别，可框选只识别一部分，识别结果可编辑。识别语言跟随下方的源语言。"
    @State private var source: SourceLanguage?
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
                            .buttonStyle(PrimaryActionStyle()).disabled(recognizing || translating)
                        if recognizing {
                            ProgressView()
                            Button("取消", role: .cancel) { cancel() }
                        }
                    }
                }
                Text(ocrStatus).font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
            }
            TranslationPanel(feature: .discordScreenshot, input: $app.screenshotDraft, translating: $translating, inputLocked: recognizing)
        }
        .task(id: photo) {
            guard let photo, photo != loadedPhoto else { return }
            do {
                guard let data = try await photo.loadTransferable(type: Data.self), let image = UIImage(data: data) else {
                    throw AIUtilityError.invalidRequest
                }
                try Task.checkCancellation()
                imageData = data; preview = image; loadedPhoto = photo
                region = CGRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9)
                ocrStatus = "已载入截图，正在本机识别文字…"
                recognize()
            } catch { if !Task.isCancelled { ocrStatus = "截图无法读取。" } }
        }
        .onDisappear { cancel() }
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
        let box = useRegion ? region : nil
        recognizing = true
        operation = Task {
            defer { recognizing = false; operation = nil }
            do {
                let languages = (try? await app.services.preferences.languages(for: .discordScreenshot)) ?? TranslationLanguages()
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
                        if !Task.isCancelled { ocrStatus = "这张图超过 32 MB，缩小后仍无法在本机识别。" }; return
                    }
                    try Task.checkCancellation()
                    input = copy
                }
                let draft = try await app.services.screenshots.recognize(imageData: input, source: languages.source, region: ocrRegion)
                try Task.checkCancellation()
                app.screenshotDraft = draft.text
                let seconds = Double(draft.recognitionDuration.components.attoseconds) / 1e18 + Double(draft.recognitionDuration.components.seconds)
                let note = shrunk ? "（图片超过 32 MB，已缩小后识别）" : ""
                ocrStatus = draft.lines.isEmpty ? "未识别到文字\(note)，可调整框选范围、换源语言或手动输入。"
                    : "按「\(languages.source.title)」识别 \(draft.lines.count) 行，用时 \(String(format: "%.1f", seconds)) 秒\(note)。只有点击翻译才会发送文字。"
            } catch {
                if !Task.isCancelled { ocrStatus = Self.ocrMessage(error, source: source) }
            }
        }
    }

    private func cancel() {
        operation?.cancel()
        Task { await app.services.screenshots.cancel() }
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
    @State private var translating = false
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
                TranslationPanel(feature: .videoSubtitle, input: $app.subtitleDraft, translating: $translating)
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

/// What the shown translation was made from, and how the latest attempt after it ended. A translation is replaced
/// only by a successful one: after a failed or cancelled attempt the previous translation stays, labelled.
struct TranslationOutputState: Equatable {
    enum Interruption: Equatable { case failed, cancelled }
    var source: String
    var interruption: Interruption?
}

@MainActor struct TranslationPanel: View {
    @EnvironmentObject private var app: AppModel
    let feature: TranslationFeature
    @Binding var input: String
    @Binding var translating: Bool
    var inputLocked = false
    @State private var languages = TranslationLanguages()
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
        if let source = outputState?.source, source != input {
            notes.append("原文已改动，以下译文对应改动前的原文。")
        }
        return notes
    }
    @State private var status = "在设置中验证 Key 和模型后即可使用。"
    @State private var operation: Task<Void, Never>?
    private var provider: Binding<ProviderID> {
        feature == .discordScreenshot ? $app.screenshotProvider : $app.subtitleProvider
    }
    var body: some View {
        UtilityCard {
            Picker("供应商", selection: provider) {
                ForEach(ProviderID.allCases, id: \.self) { Text($0.title).tag($0) }
            }.disabled(translating)
            TranslationLanguagePickers(feature: feature, languages: $languages, disabled: translating)
            Text("原文").font(.headline)
            TextEditor(text: $input).frame(minHeight: 150, maxHeight: 250)
                .scrollContentBackground(.hidden).utilityField()
                .accessibilityLabel("待翻译文字").disabled(translating || inputLocked)
            HStack {
                Button("翻译") { translate() }.buttonStyle(PrimaryActionStyle())
                    .disabled(translating || inputLocked || input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if translating {
                    ProgressView()
                    Button("取消", role: .cancel) { operation?.cancel() }
                }
            }
            Text(status).font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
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
        .onDisappear { operation?.cancel() }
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
        case .configurationBusy: "上一次翻译还没结束，请稍候再试。"
        case .outputTruncated: "译文超过了「总输出上限」被截断，未作为结果使用。可以在 设置 → AI 供应商与模型 调大上限，或分段翻译。"
        default: UserFacingError.text(error)
        }
    }

    private func translate() {
        let text = input, selected = languages, selectedProvider = provider.wrappedValue, feature = feature
        translating = true
        // The previous translation stays until this one succeeds (see TranslationOutputState).
        status = "正在请求所选模型…"
        operation = Task {
            defer { translating = false; operation = nil }
            do {
                // A larger saved output cap (and reasoning) takes longer: the fixed 30 s default would time out
                // non-streaming requests that are still running and billed. Allow up to 180 s for large caps.
                let timeout = await Self.timeout(for: selectedProvider, feature: feature, services: app.services)
                status = "正在请求所选模型…（最长等待 \(Int(timeout)) 秒）"
                // Typed overload: the pair shown above, which is also the saved per-feature preference.
                let result = try await app.services.translation.translateMeasured(text, provider: selectedProvider,
                    feature: feature, languages: selected, timeout: timeout)
                try Task.checkCancellation()
                output = result.text
                outputState = TranslationOutputState(source: text, interruption: nil)
                status = result.requestedAPI ? "已收到译文。" : "检测到原文已经是目标语言，没有调用模型，原样显示。"
            } catch {
                status = Self.message(error)
                // Keep the previous translation and mark it as not this attempt's result.
                if !output.isEmpty, var state = outputState {
                    state.interruption = AIUtilityError.sanitized(error) == .cancelled ? .cancelled : .failed
                    outputState = state
                }
            }
        }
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
