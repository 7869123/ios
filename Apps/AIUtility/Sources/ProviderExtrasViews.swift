import SwiftUI
import AIUtilityCore

extension ReasoningEffort {
    var title: String {
        switch self {
        case .auto: "自动（Auto）"; case .none: "不推理（None）"; case .minimal: "极低（Minimal）"; case .low: "低（Low）"
        case .medium: "中（Medium）"; case .high: "高（High）"; case .xhigh: "很高（XHigh）"; case .max: "最高（Max）"
        }
    }
}

/// Per-model reasoning effort and total output budget (Codex's TranslationPreferences). Only the efforts
/// verified for this exact model are offered; Auto sends no reasoning parameter.
@MainActor struct ReasoningSettingsCard: View {
    @EnvironmentObject private var app: AppModel
    let provider: ProviderID
    let model: String
    let featureTitle: String
    @State private var effort = ReasoningEffort.auto
    @State private var budget = 1024
    /// Last saved effort and output budget, to enable the save button only for real changes.
    @State private var saved: (effort: ReasoningEffort, budget: Int)?
    @State private var message: String?
    @State private var failed = false
    /// The provider/model this card is showing now, updated synchronously when the parent passes another one. A read or
    /// save checks it after every await, so its result lands only on its own provider/model.
    @State private var activeKey: String?
    /// The provider/model whose saved values the controls hold; nil while (re)loading, which keeps the controls off.
    @State private var loadedKey: String?
    /// The provider/model being saved; its controls stay off until the save ends.
    @State private var savingKey: String?

    private var capabilities: ReasoningCapabilities { ReasoningCapabilities.forModel(model, provider: provider) }
    private var key: String { "\(provider.rawValue)/\(model)" }
    private var controlsDisabled: Bool { loadedKey != key || savingKey == key }

    var body: some View {
        UtilityCard {
            HStack {
                Text("推理强度 · \(featureTitle)").font(.headline)
                Spacer()
                Text(model).font(.caption.monospaced()).foregroundStyle(UtilityTheme.inkSecondary).lineLimit(1)
            }
            let effortChoices = capabilities.efforts.count > 1
            if effortChoices {
                Picker("推理强度", selection: $effort) {
                    ForEach(capabilities.efforts, id: \.self) { Text($0.title).tag($0) }
                }
                .disabled(controlsDisabled)
            } else {
                Text("这个模型只确认支持「自动」，不会发送推理参数；仍可调整总输出上限。")
                    .font(.subheadline).foregroundStyle(UtilityTheme.inkSecondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                    // Separate steps up and down so 4096 is not a cliff: 256 below it, 4096 above it.
                    Stepper("总输出上限 \(budget) tokens", onIncrement: { budget = Self.step(budget, up: true) },
                            onDecrement: { budget = Self.step(budget, up: false) })
                        .disabled(controlsDisabled)
                    Text("思考过程和译文共用这个上限；切换强度不会自动加大，避免悄悄多花钱。建议值约 \(capabilities.suggestedTotalOutputTokens)，仅供参考。")
                        .font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
                    Text("每次翻译都会按这个上限预留会话额度：本次会话共 \(AppModel.sessionOutputTokens) tokens，按当前上限最多约可翻译 \(min(AppModel.sessionAttempts, AppModel.sessionOutputTokens / max(budget, 1))) 次（Key 检测、模型目录和自动重试也会占用），完全退出并重新打开 App 后重置。")
                        .font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
                    if budget < capabilities.suggestedTotalOutputTokens, effort != .auto, effort != .none {
                        Text("上限低于建议值，高强度时译文可能被截断。")
                            .font(.caption).foregroundStyle(UtilityTheme.poc)
                    }
            }
            if effortChoices {
                Text(ReasoningCapabilities.explanation).font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
                Text(ReasoningCapabilities.lowExplanation).font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
                Text(ReasoningCapabilities.highExplanation).font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
            }
            Button(effortChoices ? "保存推理设置" : "保存输出上限") { save() }
                .buttonStyle(PrimaryActionStyle())
                .disabled(controlsDisabled || (saved.map { $0.effort == effort && $0.budget == budget } ?? false))
            if savingKey == key {
                ProgressView()
            }
            if let message {
                Text(message).font(.caption).foregroundStyle(failed ? UtilityTheme.danger : UtilityTheme.inkSecondary)
            }
        }
        .onChange(of: key, initial: true) { _, value in activeKey = value }
        .task(id: key) { await load() }
    }

    /// Names what failed: a parameter the model does not take, or the settings file (review P3-15).
    static func saveFailure(_ error: any Error) -> String {
        switch AIUtilityError.sanitized(error) {
        case .invalidRequest: "保存失败：这个模型不支持所选强度，或上限不在 16–65536 之间。"
        case .storageFailure: "保存失败：无法写入本机设置文件（可能存储空间不足）。设置本身有效，原设置保持不变，请稍后再试。"
        case .cancelled: "保存已取消，原设置保持不变。"
        default: "保存失败，原设置保持不变。"
        }
    }

    /// 16…4096 moves in 256s (first step up from below 256 lands on 256), 4096…65536 in 4096s.
    static func step(_ value: Int, up: Bool) -> Int {
        if up { return value < 256 ? 256 : value < 4096 ? min(4096, value + 256) : min(65_536, value + 4096) }
        return value > 4096 ? max(4096, value - 4096) : value > 256 ? max(256, value - 256) : 16
    }

    /// Reads the settings of the provider/model this load started for. A result is dropped when the task was cancelled
    /// (the card moved to another model) or the card shows another provider/model by the time it returns.
    private func load() async {
        let provider = provider, model = model, key = key
        activeKey = key; loadedKey = nil; saved = nil; message = nil; failed = false
        do {
            let value = try await app.services.preferences.reasoningSettings(provider: provider, model: model)
            guard !Task.isCancelled, activeKey == key else { return }
            saved = (value.effort, value.totalOutputTokens); effort = value.effort; budget = value.totalOutputTokens
            loadedKey = key
        } catch {
            guard !Task.isCancelled, activeKey == key else { return }
            message = AIUtilityError.sanitized(error) == .storageFailure
                ? "推理设置读取失败：本机设置文件无法读取，请稍后再试。" : "推理设置读取失败。"
            failed = true
            loadedKey = key
        }
    }

    /// Saves the values shown for this provider/model. The outcome is shown only while the card still shows it.
    private func save() {
        let effort = effort, budget = budget, provider = provider, model = model, key = key
        guard loadedKey == key, savingKey != key else { return }
        savingKey = key; message = nil; failed = false
        Task {
            let outcome: (message: String, failed: Bool)
            do {
                try await app.services.preferences.saveReasoning(effort, provider: provider, model: model, totalOutputTokens: budget)
                outcome = ("已保存。下次翻译开始生效。", false)
                if activeKey == key, loadedKey == key {
                    saved = (effort, budget); self.effort = effort; self.budget = budget
                }
            } catch {
                outcome = (Self.saveFailure(error), true)
            }
            if savingKey == key { savingKey = nil }
            if activeKey == key { message = outcome.message; failed = outcome.failed }
        }
    }
}

/// DeepSeek official balance, low-balance thresholds per currency, manual refresh.
@MainActor struct DeepSeekBalanceCard: View {
    @EnvironmentObject private var app: AppModel
    @State private var snapshot: BalanceSnapshot?
    @State private var thresholds: [BalanceCurrency: String] = [:]
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        UtilityCard {
            HStack {
                Text("DeepSeek 余额").font(.headline)
                Spacer()
                Button { refresh() } label: { Label("刷新", systemImage: "arrow.clockwise") }.disabled(busy)
            }
            if let balance = snapshot?.balance {
                ForEach(balance.amounts, id: \.currency) { amount in
                    HStack {
                        Text(amount.currency.rawValue).font(.subheadline.monospaced())
                        Spacer()
                        Text(Self.money(amount.total)).font(.title3.monospacedDigit().bold())
                    }
                    Text("赠送 \(Self.money(amount.granted)) · 充值 \(Self.money(amount.toppedUp))")
                        .font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
                }
                if !balance.isAvailable {
                    Label("DeepSeek 表示当前余额不足以调用 API。", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(UtilityTheme.danger)
                }
            } else {
                Text("还没有查询过余额。").font(.subheadline).foregroundStyle(UtilityTheme.inkSecondary)
            }
            if let updated = snapshot?.updatedAt {
                Text("更新于 \(updated.formatted(date: .abbreviated, time: .shortened))\(isStale ? "（最近一次刷新失败，显示的是之前的结果）" : "")")
                    .font(.caption).foregroundStyle(isStale ? UtilityTheme.poc : UtilityTheme.inkSecondary)
            }
            Divider()
            Text("低余额提醒").font(.subheadline.bold())
            ForEach(BalanceCurrency.allCases, id: \.self) { currency in
                HStack {
                    Text(currency.rawValue).font(.subheadline.monospaced()).frame(width: 44, alignment: .leading)
                    TextField("不提醒", text: Binding(get: { thresholds[currency] ?? "" }, set: { thresholds[currency] = $0 }))
                        .keyboardType(.decimalPad).utilityField()
                    Button("保存") { saveThreshold(currency) }.buttonStyle(.bordered)
                }
            }
            Text("设置了阈值时，App 在前台最多每 5 分钟查询一次（不设阈值就不查询，也不占用翻译的会话请求次数）；余额等于或低于阈值时在首页提醒，关闭前一直保留，回到阈值以上后再次降到阈值或以下才会再提醒。两种币种分别设置，不做汇率换算。查询使用已保存的 DeepSeek Key，不调用模型、不产生费用。更换或删除 Key 后，旧账户的余额和提醒会被清除，阈值保留。")
                .font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
            if let note = app.balanceMonitoringNote {
                Label(note, systemImage: "pause.circle").font(.caption).foregroundStyle(UtilityTheme.poc)
            }
            if let message { Text(message).font(.caption).foregroundStyle(UtilityTheme.inkSecondary) }
            if snapshot?.alertPersistenceFailed == true {
                Text("提醒状态没能保存，可能会重复提醒。").font(.caption).foregroundStyle(UtilityTheme.poc)
            }
        }
        .task { await loadThresholds() }
        // Also after a Key save, replacement or deletion: the monitor then discards the previous account's balance.
        .task(id: app.status(of: .deepSeek)) { snapshot = await app.services.deepSeekBalance.snapshot() }
    }

    private var isStale: Bool { if case .failed = snapshot?.status { true } else { false } }

    static func money(_ value: Decimal) -> String {
        value.formatted(.number.precision(.fractionLength(2)))
    }

    private func loadThresholds() async {
        for currency in BalanceCurrency.allCases {
            if let value = try? await app.services.deepSeekBalance.threshold(for: currency) {
                thresholds[currency] = "\(value)"
            }
        }
    }

    private func refresh() {
        busy = true; message = nil
        Task {
            defer { busy = false }
            do { snapshot = try await app.services.deepSeekBalance.refresh() }
            catch {
                snapshot = await app.services.deepSeekBalance.snapshot()
                // Cancelled here means the Key or model changed while the query ran; its result was discarded.
                message = AIUtilityError.sanitized(error) == .cancelled
                    ? "查询期间 Key 或模型已变更，这次结果已丢弃，请重新刷新。" : UserFacingError.text(error)
            }
            await app.reloadLowBalanceAlerts() // A recovered balance withdraws its home-page alert without an event.
        }
    }

    private func saveThreshold(_ currency: BalanceCurrency) {
        // Whole input must be a plain number ("5", "5.5"; a decimal comma is accepted). Decimal(string:) alone
        // reads only a valid prefix, so "5,5" would silently become 5 and "12abc" 12.
        let text = (thresholds[currency] ?? "").trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let value: Decimal?
        if text.isEmpty { value = nil }
        else if text.range(of: #"^[0-9]{1,9}(\.[0-9]{1,4})?$"#, options: .regularExpression) != nil,
                let parsed = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) {
            value = parsed; thresholds[currency] = "\(parsed)"
        } else { message = "请输入不小于 0 的数字（最多 4 位小数），留空表示不提醒。"; return }
        Task {
            do {
                try await app.services.deepSeekBalance.setThreshold(value, for: currency)
                message = value == nil ? "已关闭 \(currency.rawValue) 低余额提醒。" : "已保存 \(currency.rawValue) 提醒阈值。"
                await app.reloadLowBalanceAlerts() // The alert measured against the old threshold is withdrawn.
            } catch {
                message = AIUtilityError.sanitized(error) == .storageFailure
                    ? "阈值保存失败：无法写入本机设置文件，原阈值保持不变，请稍后再试。" : "阈值保存失败，原阈值保持不变。"
            }
        }
    }
}

/// Actual OpenAI response usage recorded by this app, per response model.
@MainActor struct OpenAIUsageCard: View {
    @EnvironmentObject private var app: AppModel
    @State private var snapshot: OpenAIUsageSnapshot?

    var body: some View {
        UtilityCard {
            HStack {
                Text("OpenAI 用量").font(.headline)
                Spacer()
                Button { Task { snapshot = await app.services.openAIUsage.snapshot() } } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
            }
            if let snapshot {
                section("本次打开 App 以来", snapshot.session, withoutUsage: snapshot.sessionResponsesWithoutUsage)
                if let lifetime = snapshot.lifetime {
                    section("本机累计", lifetime, withoutUsage: snapshot.lifetimeResponsesWithoutUsage ?? 0)
                } else {
                    Text("本机累计记录读取失败（不是零用量）。").font(.caption).foregroundStyle(UtilityTheme.poc)
                }
                if snapshot.persistence == .writeFailed {
                    Text("最近的用量没能写入本机记录。").font(.caption).foregroundStyle(UtilityTheme.poc)
                }
                // Not the same as responses without usage above: these could not be recorded under any model (review P3-06).
                if snapshot.untrackedResponses > 0 {
                    Text("另有 \(snapshot.untrackedResponses) 次响应因模型名无法识别或记录的模型过多，没有计入任何模型（本次打开 App 以来）。")
                        .font(.caption).foregroundStyle(UtilityTheme.poc)
                }
            }
            Text(OpenAIUsageSnapshot.scope).font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
        }
        .task { snapshot = await app.services.openAIUsage.snapshot() }
    }

    /// `withoutUsage`: responses counted under a model whose usage was missing; their tokens are unknown, not zero.
    @ViewBuilder private func section(_ title: String, _ models: [String: ModelTokenTotals], withoutUsage: Int) -> some View {
        Text(title).font(.subheadline.bold())
        if withoutUsage > 0 {
            Text("其中 \(withoutUsage) 次响应没有返回用量，未计入下方 tokens（不是零用量）。")
                .font(.caption).foregroundStyle(UtilityTheme.poc)
        }
        if models.isEmpty {
            Text("暂无记录。").font(.caption).foregroundStyle(UtilityTheme.inkSecondary)
        } else {
            ForEach(models.keys.sorted(), id: \.self) { model in
                if let totals = models[model] {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(model).font(.caption.monospaced()).lineLimit(1)
                            Spacer()
                            Text(totals.responsesWithActualUsage > 0 ? "\(totals.totalTokens) tokens" : "用量未知")
                                .font(.caption.monospacedDigit().bold())
                        }
                        Text("输入 \(totals.inputTokens) · 输出 \(totals.outputTokens)\(totals.responsesWithReasoningDetail > 0 ? "（含推理 \(totals.reasoningTokens)）" : "") · \(totals.responsesWithActualUsage) 次响应有用量\(totals.responsesWithoutUsage > 0 ? " · \(totals.responsesWithoutUsage) 次没有用量" : "")")
                            .font(.caption2).foregroundStyle(UtilityTheme.inkSecondary)
                    }
                }
            }
        }
    }
}
