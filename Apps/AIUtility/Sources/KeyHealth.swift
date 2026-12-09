import SwiftUI
import AIUtilityCore
import AIUtilityAppleServices

/// Result of checking one provider's saved Key. Checked once per cold start (and again after the
/// user saves, replaces or switches in Settings; a deletion shows 「未配置」 directly) by listing the
/// provider's model catalogue with the saved Key: a free, non-generating request that proves the Key
/// is accepted. Each check reserves one call in the session budget (no output tokens). An unverifiable
/// DeepSeek Key is also re-checked in the foreground at most four times (see `recheckDeepSeekKeyIfDue`).
enum KeyStatus: Equatable, Sendable {
    case unknown
    case checking
    case notConfigured
    /// Key accepted; `modelsListed` is false when a bound model no longer appears in the catalogue.
    case available(modelsListed: Bool)
    /// The provider rejected the Key (invalid, revoked or without permission).
    case rejected
    /// Network, timeout, rate limit or provider error: the Key could not be checked right now.
    case unverified

    var title: String {
        switch self {
        case .unknown, .checking: "检测中"
        case .notConfigured: "未配置"
        case .available(let listed): listed ? "可用" : "模型不可用"
        case .rejected: "Key 失效"
        case .unverified: "无法验证"
        }
    }

    var color: Color {
        switch self {
        case .unknown, .checking: UtilityTheme.planned
        case .notConfigured: UtilityTheme.planned
        case .available(let listed): listed ? UtilityTheme.brandStrong : UtilityTheme.poc
        case .rejected: UtilityTheme.danger
        case .unverified: UtilityTheme.poc
        }
    }

    /// Automatic balance checks need only a Key that is not known to be bad: the balance endpoint does not use the
    /// bound models, so a model missing from the catalogue does not pause them, and a Key that could not be checked
    /// (offline start) is still queried; the balance request itself reports a rejected Key.
    var allowsBalanceCheck: Bool {
        switch self {
        case .available, .unverified: true
        case .unknown, .checking, .notConfigured, .rejected: false
        }
    }
}

enum KeyHealthChecker {
    /// Checks one provider without touching the stored configuration. Returns nil when the saved Key or bindings
    /// changed while the check ran: the result would describe neither the old nor the new configuration.
    static func check(_ provider: ProviderID, services: AIUtilityServices) async -> KeyStatus? {
        let configurations = services.configurations
        let revision = await configurations.bindingRevision(provider: provider)
        let status = await checkSaved(provider, configurations: configurations)
        guard await configurations.bindingRevision(provider: provider) == revision else { return nil }
        return status
    }

    private static func checkSaved(_ provider: ProviderID, configurations: ConfigurationCoordinator) async -> KeyStatus {
        let bindings: [TranslationFeature: String]
        do { bindings = try await configurations.models(provider: provider) }
        catch { return .unverified }
        guard !bindings.isEmpty else { return .notConfigured }
        do {
            let catalogue = try await configurations.listModels(provider: provider, timeout: 15)
            let ids = Set(catalogue.map(\.id))
            return .available(modelsListed: bindings.values.allSatisfy { ids.contains($0) })
        } catch {
            switch AIUtilityError.sanitized(error) {
            case .notConfigured: return .notConfigured
            case .invalidCredential, .unauthorized, .forbidden: return .rejected
            default: return .unverified
            }
        }
    }
}

/// Every check carries the provider's configuration version from when it started (`keyChecks`). Settings reports
/// each committed save, Key replacement, model switch and deletion; a result that comes back after such a change,
/// or after a newer check of the same provider started, is dropped instead of overwriting the new status.
extension AppModel {
    /// Cold-start check (and 「重新检测」) of every provider, run concurrently; results land on the main actor.
    func checkAllKeys() async {
        deepSeekKeyRecheck.reset() // A manual re-check also restarts the automatic retries after an unverifiable result.
        let tickets = ProviderID.allCases.map { beginKeyCheck($0) }
        let services = self.services
        await withTaskGroup(of: (KeyCheckTracker.Ticket, KeyStatus?).self) { group in
            for ticket in tickets {
                group.addTask { (ticket, await KeyHealthChecker.check(ticket.provider, services: services)) }
            }
            for await (ticket, status) in group { finishKeyCheck(ticket, status: status) }
        }
        await checkBalanceIfWanted()
    }

    /// Settings calls this right after a save, Key replacement or model switch was committed: older results are
    /// dropped and the provider shows 「检测中」 until the new configuration has been checked.
    func keyConfigurationChanged(_ provider: ProviderID) {
        keyChecks.configurationChanged(provider)
        if provider == .deepSeek { deepSeekKeyRecheck.reset(); reloadLowBalanceAlertsSoon() }
        startKeyCheck(provider)
    }

    /// Settings calls this right after the Key was deleted: 「未配置」 at once, no network call, older results dropped.
    func keyRemoved(_ provider: ProviderID) {
        keyChecks.configurationChanged(provider)
        keyStatus[provider] = .notConfigured
        if provider == .deepSeek { deepSeekKeyRecheck.reset(); reloadLowBalanceAlertsSoon() }
    }

    /// The balance monitor drops the previous account's alerts when the Key changes; refresh the home page's copy.
    private func reloadLowBalanceAlertsSoon() {
        Task { [weak self] in await self?.reloadLowBalanceAlerts() }
    }

    /// Foreground loop: a DeepSeek Key that could not be checked (offline start, timeout, rate limit) is checked again
    /// after 1, 5, 15 and 30 minutes, then automatic re-checks stop until 「重新检测」 or a configuration change.
    func recheckDeepSeekKeyIfDue(now: Date = Date()) {
        guard status(of: .deepSeek) == .unverified, deepSeekKeyRecheck.isDue(at: now) else { return }
        startKeyCheck(.deepSeek)
    }

    /// Why automatic low-balance reminders are paused or limited right now; nil while they run normally. Whether a
    /// threshold is set is explained by the balance card itself.
    var balanceMonitoringNote: String? {
        switch status(of: .deepSeek) {
        case .unknown, .checking: return nil
        case .notConfigured: return "未保存 DeepSeek Key，自动余额提醒未运行。"
        case .rejected: return "DeepSeek Key 失效，自动余额提醒已暂停；更换 Key 后恢复。"
        case .available(let listed):
            return listed ? nil : "有绑定的模型已不在模型目录中；余额查询和提醒不受影响。"
        case .unverified:
            if let next = deepSeekKeyRecheck.nextAttempt {
                return "暂时无法验证 DeepSeek Key（网络或服务异常）。余额仍按计划查询，\(next.formatted(date: .omitted, time: .shortened)) 后自动重新检测 Key。"
            }
            return "多次无法验证 DeepSeek Key，已停止自动重新检测；余额仍按计划查询。可在「Key 状态」中点「重新检测」。"
        }
    }

    func status(of provider: ProviderID) -> KeyStatus { keyStatus[provider] ?? .unknown }

    /// True once every provider has a definite result and none is configured.
    var nothingConfigured: Bool {
        ProviderID.allCases.allSatisfy { status(of: $0) == .notConfigured }
    }

    private func beginKeyCheck(_ provider: ProviderID) -> KeyCheckTracker.Ticket {
        keyStatus[provider] = .checking
        return keyChecks.begin(provider)
    }

    private func startKeyCheck(_ provider: ProviderID) {
        let ticket = beginKeyCheck(provider)
        let services = self.services
        Task { @MainActor [weak self] in
            let status = await KeyHealthChecker.check(provider, services: services)
            guard let self, self.finishKeyCheck(ticket, status: status), provider == .deepSeek else { return }
            await self.checkBalanceIfWanted()
        }
    }

    /// Shows the result only if it still belongs to the current configuration and is the newest check.
    @discardableResult
    private func finishKeyCheck(_ ticket: KeyCheckTracker.Ticket, status: KeyStatus?) -> Bool {
        guard let status else {
            // The saved configuration changed during the check without Settings reporting it: check it again.
            if keyChecks.accepts(ticket) { startKeyCheck(ticket.provider) }
            return false
        }
        guard keyChecks.finish(ticket) else { return false }
        keyStatus[ticket.provider] = status
        if ticket.provider == .deepSeek {
            if status == .unverified { deepSeekKeyRecheck.recordFailure(at: Date()) } else { deepSeekKeyRecheck.reset() }
        }
        return true
    }
}
