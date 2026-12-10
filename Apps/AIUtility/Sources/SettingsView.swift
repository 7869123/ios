import SwiftUI
import AIUtilityCore

/// AI providers, Keys and model bindings (Settings → AI 供应商与模型).
@MainActor struct ProviderSettingsView: View {
    @EnvironmentObject private var app: AppModel
    @State private var provider = ProviderID.openAI
    @State private var candidateKey = ""
    @State private var screenshotModel = ""
    @State private var subtitleModel = ""
    /// Models actually bound (after verification). Reasoning cards follow these, not the text being typed.
    @State private var savedModels: [TranslationFeature: String] = [:]
    @State private var catalogue: [AIModel] = []
    @State private var hasSavedKey = false
    @State private var busy = false
    @State private var message = "每家供应商保存一个 Key，两种翻译独立选择模型。"
    @State private var budget = ""
    @State private var operation: Task<Void, Never>?
    @State private var confirmRemove = false
    var body: some View {
        WorkspacePage {
            PageHeader(title: "AI 供应商与模型", subtitle: "Keychain 存储 · 模型验证后提交")
            KeyStatusCard()
            UtilityCard {
                Picker("配置供应商", selection: $provider) {
                    ForEach(ProviderID.allCases, id: \.self) { Text($0.title).tag($0) }
                }.disabled(busy)
                Label(hasSavedKey ? "已保存共享 Key" : "尚未配置 Key", systemImage: hasSavedKey ? "key.fill" : "key")
                    .font(.subheadline)
                SecureField(hasSavedKey ? "替换 Key（留空则使用已保存 Key）" : "输入 API Key", text: $candidateKey)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive().disabled(busy)
                    .utilityField()
                Button("获取官方模型目录") { discoverModels() }.disabled(busy)
                Text("读取目录不会保存候选 Key，也不代表该模型已通过生成验证。")
                    .font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
                modelField("截图翻译模型", value: $screenshotModel)
                modelField("字幕翻译模型", value: $subtitleModel)
                Button("验证并保存 Key 与两个模型") { saveKey() }
                    .buttonStyle(PrimaryActionStyle())
                    .disabled(busy || candidateKey.isEmpty || screenshotModel.isEmpty || subtitleModel.isEmpty)
                if hasSavedKey {
                    HStack {
                        Button("验证并切换截图模型") { switchModel(.discordScreenshot, model: screenshotModel) }.disabled(busy || screenshotModel.isEmpty)
                        Button("验证并切换字幕模型") { switchModel(.videoSubtitle, model: subtitleModel) }.disabled(busy || subtitleModel.isEmpty)
                    }
                }
                Text("保存或切换将进行真实模型调用，可能收费。验证失败时保留原 Key 和绑定。切换模型无需重新输入 Key。")
                    .font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
                if hasSavedKey {
                    Button("删除此供应商的 Key", role: .destructive) { confirmRemove = true }
                        .disabled(busy)
                        .confirmationDialog("删除 \(provider.title) 的 Key？", isPresented: $confirmRemove, titleVisibility: .visible) {
                            Button("删除 Key 和两个模型绑定", role: .destructive) { removeKey() }
                            Button("取消", role: .cancel) {}
                        } message: {
                            Text("只删除本机钥匙串里的记录，不会调用供应商，也不会让这个 Key 在供应商那里失效。")
                        }
                }
                if busy { HStack { ProgressView(); Button("取消验证", role: .cancel) { operation?.cancel() } } }
                Text(message).font(.subheadline).textSelection(.enabled)
            }
            // Saved bindings only: reasoning settings belong to a provider + exact model ID.
            if hasSavedKey {
                let savedScreenshot = savedModels[.discordScreenshot] ?? ""
                let savedSubtitle = savedModels[.videoSubtitle] ?? ""
                if !savedScreenshot.isEmpty {
                    ReasoningSettingsCard(provider: provider, model: savedScreenshot,
                                          featureTitle: savedScreenshot == savedSubtitle ? "截图与字幕翻译" : "截图翻译")
                }
                if !savedSubtitle.isEmpty && savedSubtitle != savedScreenshot {
                    ReasoningSettingsCard(provider: provider, model: savedSubtitle, featureTitle: "字幕翻译")
                }
                if provider == .deepSeek { DeepSeekBalanceCard() }
            }
            if provider == .openAI { OpenAIUsageCard() }
            UtilityCard {
                Text("调用与隐私").font(.headline)
                Text(budget).font(.subheadline)
                Text("Key 不写入普通偏好或日志。截图本地识别，仅主动提交的文字发送到供应商；所有已保存的 Key、常见凭据及邮箱会先按规则脱敏，提示词里有这类内容时不会保存；规则不保证发现所有隐私。")
                    .font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
                Button("刷新会话预算") { Task { await refreshBudget() } }
            }
        }
        .task(id: provider) { await loadBindings() }
        .onDisappear { operation?.cancel(); candidateKey = "" }
    }
    private func modelField(_ title: String, value: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.bold())
            TextField("填写官方模型 ID", text: value).textInputAutocapitalization(.never).autocorrectionDisabled().disabled(busy)
                .utilityField()
            if !catalogue.isEmpty {
                Menu("从目录选择") {
                    ForEach(catalogue, id: \.id) { item in Button(item.displayName ?? item.id) { value.wrappedValue = item.id } }
                }.disabled(busy)
            }
        }
    }
    private func loadBindings() async {
        let selected = provider
        candidateKey = ""; catalogue = []
        hasSavedKey = false; screenshotModel = ""; subtitleModel = ""; savedModels = [:]
        message = "正在读取此供应商的已保存配置…"
        do {
            let models = try await app.services.configurations.models(provider: selected)
            guard !Task.isCancelled, provider == selected else { return }
            hasSavedKey = !models.isEmpty
            savedModels = models
            screenshotModel = models[.discordScreenshot] ?? ""
            subtitleModel = models[.videoSubtitle] ?? ""
            message = hasSavedKey ? "已读取模型绑定；切换模型会先验证。" : "尚未配置此供应商，请输入 Key 和模型。"
        } catch {
            if !Task.isCancelled, provider == selected { message = UserFacingError.text(error) }
        }
        await refreshBudget()
    }
    private func refreshBudget() async {
        let snapshot = await app.services.budget.snapshot()
        budget = "本次会话已预留 \(snapshot.attempts) / \(AppModel.sessionAttempts) 次请求、"
            + "\(snapshot.reservedOutputTokens) / \(AppModel.sessionOutputTokens) 输出 tokens；完全退出并重新打开 App 后重置。"
    }
    private func perform(_ body: @escaping @MainActor () async throws -> String) {
        guard !busy else { return }
        busy = true
        message = "正在验证，请稍候…"
        operation = Task {
            defer { busy = false; operation = nil }
            do { message = try await body() }
            catch { message = UserFacingError.text(error) }
            await refreshBudget()
        }
    }
    private func discoverModels() {
        let selected = provider, suppliedKey = Self.clean(candidateKey)
        perform {
            let result: [AIModel]
            if suppliedKey.isEmpty {
                result = try await app.services.configurations.listModels(provider: selected)
            } else {
                result = try await app.services.configurations.discoverModels(provider: selected, candidateKey: APIKey(suppliedKey))
            }
            try Task.checkCancellation()
            catalogue = result
            return "已取得 \(result.count) 个模型。保存时仍会验证所选模型的生成能力。"
        }
    }
    /// Pasted Keys and model IDs often carry a trailing space or newline; those are never part of the value.
    static func clean(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func saveKey() {
        let selected = provider, suppliedKey = Self.clean(candidateKey)
        let bindings: [TranslationFeature: String] = [.discordScreenshot: Self.clean(screenshotModel), .videoSubtitle: Self.clean(subtitleModel)]
        screenshotModel = bindings[.discordScreenshot] ?? ""; subtitleModel = bindings[.videoSubtitle] ?? ""
        perform {
            try await app.services.configurations.saveKey(provider: selected, key: APIKey(suppliedKey), models: bindings)
            candidateKey = ""; hasSavedKey = true; savedModels = bindings
            app.keyConfigurationChanged(selected)
            return "已验证并保存共享 Key 和两个模型绑定。"
        }
    }
    private func removeKey() {
        let selected = provider
        perform {
            try await app.services.configurations.removeKey(provider: selected)
            // A Key typed before the deletion is dropped too, so it cannot be saved or used for the catalogue by
            // mistake afterwards (review P3-14).
            candidateKey = ""
            hasSavedKey = false; savedModels = [:]; screenshotModel = ""; subtitleModel = ""; catalogue = []
            app.keyRemoved(selected)
            return "已删除 \(selected.title) 的 Key 和模型绑定。"
        }
    }
    private func switchModel(_ feature: TranslationFeature, model: String) {
        let selected = provider, model = Self.clean(model)
        perform {
            try await app.services.configurations.switchModel(provider: selected, feature: feature, model: model)
            savedModels[feature] = model
            app.keyConfigurationChanged(selected)
            return "已验证并切换模型，继续使用已有共享 Key。"
        }
    }
}

/// Settings hub: two sub-pages so Keys and appearance no longer share one long scroll.
@MainActor struct SettingsView: View {
    @EnvironmentObject private var app: AppModel
    /// DEBUG review screenshots only: opens one settings sub-page directly.
    @State private var autoOpen: String?
    @Environment(AppearanceStore.self) private var appearance
    @Environment(WallpaperStore.self) private var wallpaper
    var body: some View {
        WorkspacePage {
            PageHeader(title: "设置", subtitle: "AI 供应商与模型 · 翻译 · 外观与壁纸")
            NavigationLink {
                ProviderSettingsView().navigationTitle("AI 供应商与模型").navigationBarTitleDisplayMode(.inline)
            } label: {
                SettingsEntry(icon: "key.horizontal", title: "AI 供应商与模型",
                              detail: ProviderID.allCases.map { "\($0.title) \(app.status(of: $0).title)" }.joined(separator: " · "))
            }
            .buttonStyle(PressableCardStyle())
            NavigationLink {
                TranslationSettingsView().navigationTitle("翻译提示词与语言").navigationBarTitleDisplayMode(.inline)
            } label: {
                SettingsEntry(icon: "character.bubble", title: "翻译提示词与语言",
                              detail: "截图与字幕各一套提示词和语言 · 简体中文 / English / 日本語 / 한국어")
            }
            .buttonStyle(PressableCardStyle())
            NavigationLink {
                AppearanceSettingsView().navigationTitle("外观与壁纸").navigationBarTitleDisplayMode(.inline)
            } label: {
                SettingsEntry(icon: "paintpalette", title: "外观与壁纸",
                              detail: "界面透明度 \(Int((appearance.panelTransparency * 100).rounded()))% · \(wallpaperTitle)")
            }
            .buttonStyle(PressableCardStyle())
            // For test reports (DEVICE_TEST_CHECKLIST asks for the app version).
            Text("serina的工具箱 版本 \(Self.version)").font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
                .textSelection(.enabled).legibleOnWallpaper()
        }
        .navigationDestination(item: $autoOpen) { page in
            if page == "settings-provider" {
                ProviderSettingsView().navigationTitle("AI 供应商与模型").navigationBarTitleDisplayMode(.inline)
            } else if page == "settings-cards" {
                #if DEBUG
                ProviderCardsPreview().navigationTitle("AI 供应商与模型").navigationBarTitleDisplayMode(.inline)
                #endif
            } else {
                TranslationSettingsView().navigationTitle("翻译提示词与语言").navigationBarTitleDisplayMode(.inline)
            }
        }
        .onAppear {
            #if DEBUG
            if autoOpen == nil, let page = ReviewLaunch.settingsPage { autoOpen = page }
            #endif
        }
    }
    static var version: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "?")（\(info?["CFBundleVersion"] as? String ?? "?")）"
    }
    private var wallpaperTitle: String {
        switch wallpaper.mode { case .custom: "自定义壁纸"; case .bundled: "默认壁纸"; case .plain: "纯色背景" }
    }
}

@MainActor private struct SettingsEntry: View {
    let icon: String
    let title: String
    let detail: String
    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.body.weight(.semibold)).foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(UtilityTheme.deepGradient, in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline).foregroundStyle(UtilityTheme.ink)
                Text(detail).font(.caption).foregroundStyle(UtilityTheme.inkSecondary).lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(UtilityTheme.inkSecondary)
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .glassSurface(RoundedRectangle(cornerRadius: 14))
        .contentShape(RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .combine)
    }
}

/// Cold-start Key status of all providers, shown at the top of the provider page.
@MainActor private struct KeyStatusCard: View {
    @EnvironmentObject private var app: AppModel
    var body: some View {
        UtilityCard {
            HStack {
                Text("Key 状态").font(.headline)
                Spacer()
                Button("重新检测") { Task { await app.checkAllKeys() } }.buttonStyle(.bordered).controlSize(.small)
            }
            ForEach(ProviderID.allCases, id: \.self) { provider in
                let status = app.status(of: provider)
                HStack(spacing: 8) {
                    Text(provider.title).font(.subheadline.weight(.semibold)).foregroundStyle(UtilityTheme.ink)
                    Spacer()
                    if status == .checking || status == .unknown { ProgressView().controlSize(.mini) }
                    else { Circle().fill(status.color).frame(width: 7, height: 7) }
                    Text(status.title).font(.subheadline.weight(.semibold)).foregroundStyle(status.color)
                }
                .accessibilityElement(children: .combine)
            }
            Text("每次冷启动用已保存的 Key 读取模型目录来检测（不生成内容，每家占用一次会话调用额度）。“可用”不保证生成一定成功，例如余额不足时仍可能失败。")
                .font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
        }
    }
}

/// Appearance and wallpaper (Settings → 外观与壁纸).
@MainActor struct AppearanceSettingsView: View {
    var body: some View {
        WorkspacePage {
            PageHeader(title: "外观与壁纸", subtitle: "界面透明度 · 壁纸遮罩 · 自定义壁纸")
            AppearanceSettingsCard()
            WallpaperSettingsCard()
        }
    }
}

#if DEBUG
/// CI review screenshots only (`-AIUtilityPage settings-cards`): the provider page's newer cards at the top
/// of the screen. Layout preview with a sample model ID; no Key, no balance or usage data.
@MainActor struct ProviderCardsPreview: View {
    var body: some View {
        WorkspacePage {
            PageHeader(title: "供应商附加功能", subtitle: "布局预览 · 示例模型，无 Key、无数据")
            ReasoningSettingsCard(provider: .openAI, model: "gpt-5.4", featureTitle: "截图翻译（预览）")
            DeepSeekBalanceCard()
            OpenAIUsageCard()
        }
    }
}
#endif
