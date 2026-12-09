import SwiftUI
import AIUtilityCore

extension SupportedLanguage {
    var title: String {
        switch self { case .simplifiedChinese: "简体中文"; case .english: "English"; case .japanese: "日本語"; case .korean: "한국어" }
    }
}

extension SourceLanguage {
    var title: String { language?.title ?? "自动检测" }
}

extension TranslationFeature {
    var settingsTitle: String { self == .videoSubtitle ? "字幕翻译" : "截图翻译" }
}

/// Source and target pickers bound to the saved per-feature language preference. Changes are saved
/// immediately; if saving fails the selection still applies to this session and the error is shown.
@MainActor struct TranslationLanguagePickers: View {
    @EnvironmentObject private var app: AppModel
    let feature: TranslationFeature
    @Binding var languages: TranslationLanguages
    var disabled = false
    @State private var loaded = false
    @State private var error: String?

    private var sources: [SourceLanguage] {
        // Automatic detection is offered only when the engine really has a local detector.
        SourceLanguage.allCases.filter { $0 != .automatic || app.services.translation.supportsAutomaticTextDetection }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("源语言", selection: $languages.source) {
                ForEach(sources, id: \.self) { Text($0.title).tag($0) }
            }
            Picker("目标语言", selection: $languages.target) {
                ForEach(SupportedLanguage.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            if languages.source.language == languages.target {
                Text("源语言与目标语言相同时直接返回原文，不调用模型。")
                    .font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(UtilityTheme.danger)
            }
        }
        .disabled(disabled || !loaded)
        .task(id: feature) {
            loaded = false
            do { languages = try await app.services.preferences.languages(for: feature); error = nil }
            catch { self.error = "语言设置读取失败，暂用默认值。" }
            loaded = true
        }
        .onChange(of: languages) { _, value in
            guard loaded else { return }
            let feature = feature
            Task {
                do { try await app.services.preferences.saveLanguages(value, for: feature); error = nil }
                catch { self.error = "语言设置保存失败，本次仍按所选语言翻译。" }
            }
        }
    }
}

/// Settings → 翻译提示词与语言: one editable prompt and one language pair per feature.
/// Prompt drafts are kept per feature (switching does not drop an unsaved edit); load/save/restore results land only in
/// the feature that started them, and the feature picker is locked while a save or restore runs.
@MainActor struct TranslationSettingsView: View {
    @EnvironmentObject private var app: AppModel
    @State private var feature = TranslationFeature.discordScreenshot
    @State private var languages = TranslationLanguages()
    @State private var editor = TranslationPromptEditor()
    @State private var status: PromptStatus?

    /// A status line belongs to the feature whose operation produced it and is never shown on the other feature.
    private struct PromptStatus: Equatable {
        let feature: TranslationFeature
        let text: String
        let failed: Bool
    }

    var body: some View {
        WorkspacePage {
            PageHeader(title: "翻译提示词与语言", subtitle: "截图翻译与字幕翻译分别设置")
            Picker("功能", selection: $feature) {
                Text(TranslationFeature.discordScreenshot.settingsTitle).tag(TranslationFeature.discordScreenshot)
                Text(TranslationFeature.videoSubtitle.settingsTitle).tag(TranslationFeature.videoSubtitle)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 360)
            .disabled(editor.isWriting)
            if let others = otherUnsavedTitles {
                Label("\(others)的提示词有未保存的修改，切换回去即可继续编辑或保存。", systemImage: "pencil.circle")
                    .font(.caption).foregroundStyle(UtilityTheme.poc)
            }
            UtilityCard {
                Text("语言").font(.headline)
                TranslationLanguagePickers(feature: feature, languages: $languages)
                Text("支持简体中文、English、日本語、한국어互译。这里的选择与翻译页面里的是同一份设置。")
                    .font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
            }
            UtilityCard {
                Text("提示词").font(.headline)
                TextEditor(text: promptBinding).frame(minHeight: 180, maxHeight: 320)
                    .scrollContentBackground(.hidden).utilityField()
                    .accessibilityLabel("\(feature.settingsTitle)提示词")
                    .disabled(!editor.isLoaded(feature) || editor.isRunning(feature))
                Text("可用 {{sourceLanguage}} 和 {{targetLanguage}} 代表所选语言。提示词随每次翻译请求发送，保存本身不会调用模型。待翻译的文字始终作为数据单独发送，不会被当作指令。")
                    .font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
                Text("提示词里不要放 Key、令牌或邮箱：保存前会检查已保存的 Key、常见凭据格式和邮箱，发现即拒绝保存；发送前还会再替换一次。待翻译文字的脱敏是另一套流程，检测规则相同，但会在译文里恢复原文。")
                    .font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
                if editor.hasUnsavedChanges(feature) {
                    Text("有未保存的修改。").font(.caption).foregroundStyle(UtilityTheme.poc)
                }
                HStack {
                    Button("保存提示词") { save() }
                        .buttonStyle(PrimaryActionStyle())
                        .disabled(!editor.canSave(feature))
                    Button("恢复默认") { restore() }.buttonStyle(.bordered)
                        .disabled(!editor.isLoaded(feature) || editor.isRunning(feature))
                }
                if let status, status.feature == feature {
                    Text(status.text).font(.subheadline).foregroundStyle(status.failed ? UtilityTheme.danger : UtilityTheme.inkSecondary)
                }
            }
        }
        .task(id: feature) { await load(feature) }
    }

    /// Bound to the draft of the feature shown when the view was built; edits are ignored while that feature is locked.
    private var promptBinding: Binding<String> {
        let feature = feature
        return Binding(get: { editor.text(for: feature) }, set: { editor.edit($0, for: feature) })
    }

    private var otherUnsavedTitles: String? {
        let others = editor.featuresWithUnsavedChanges.filter { $0 != feature }
        return others.isEmpty ? nil : others.map(\.settingsTitle).joined(separator: "、")
    }

    private func load(_ feature: TranslationFeature) async {
        guard let ticket = editor.beginLoad(feature) else { return }
        do {
            let value = try await app.services.preferences.prompt(for: feature)
            if editor.finish(ticket, value: value) {
                if let warning = Self.savedPromptWarning(value) { status = PromptStatus(feature: feature, text: warning, failed: true) }
                else if status?.feature == feature { status = nil }
            }
        } catch {
            if editor.fail(ticket) {
                status = PromptStatus(feature: feature, text: "提示词读取失败，请切换功能后重试。", failed: true)
            }
        }
    }

    private func save() {
        let feature = feature
        guard let pending = editor.beginSave(feature) else { return }
        let ticket = pending.ticket, text = pending.text
        status = nil
        Task {
            do {
                // Through the engine, so every saved provider key is part of the check, not only key-shaped text.
                try await app.services.translation.savePrompt(text, for: feature)
                if editor.finish(ticket, value: text) { status = PromptStatus(feature: feature, text: "已保存。", failed: false) }
            } catch {
                if editor.fail(ticket) { status = PromptStatus(feature: feature, text: Self.saveFailure(error), failed: true) }
            }
        }
    }

    private func restore() {
        let feature = feature
        guard let ticket = editor.beginRestore(feature) else { return }
        status = nil
        Task {
            do {
                try await app.services.preferences.restoreDefaultPrompt(for: feature)
                let value = try await app.services.preferences.prompt(for: feature)
                if editor.finish(ticket, value: value) {
                    status = PromptStatus(feature: feature, text: "已恢复默认提示词。", failed: false)
                }
            } catch {
                if editor.fail(ticket) {
                    let text = (error as? AIUtilityError) == .storageFailure ? "恢复默认失败：无法写入本机设置文件。" : "恢复默认失败。"
                    status = PromptStatus(feature: feature, text: text, failed: true)
                }
            }
        }
    }

    private static func saveFailure(_ error: any Error) -> String {
        switch error as? AIUtilityError {
        case .privacyViolation?:
            "未保存：提示词里疑似包含 API Key、令牌、密码或邮箱等敏感信息，请删除后再保存。原来的提示词没有改变。"
        case .storageFailure?:
            "保存失败：无法写入本机设置文件，原来的提示词没有改变。"
        default:
            "保存失败：提示词不能为空，且不能超过 4096 字节。"
        }
    }

    /// A prompt saved before the check existed may still hold a credential; it is cleaned before sending, but say so.
    private static func savedPromptWarning(_ prompt: String) -> String? {
        TranslationPrompts.containsSensitiveContent(prompt)
            ? "已保存的提示词疑似包含 Key、令牌或邮箱。发送前会被替换为 <redacted>，建议删除后重新保存。" : nil
    }
}
