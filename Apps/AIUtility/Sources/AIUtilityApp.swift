import SwiftUI
import PhotosUI
import UIKit
import AIUtilityCore
import AIUtilityAppleServices

@main @MainActor struct AIUtilityApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = AppModel()
    /// One download manager for the whole app (it owns the on-disk queue).
    @StateObject private var media = MediaModel()
    @State private var wallpaper = WallpaperStore()
    @State private var appearance = AppearanceStore()
    var body: some Scene {
        WindowGroup {
            RootView().environmentObject(model).environmentObject(media).environment(wallpaper).environment(appearance).environment(\.locale, Locale(identifier: "zh_Hans_CN")).tint(UtilityTheme.cyan).preferredColorScheme(appearance.preferredColorScheme)
                .onChange(of: scenePhase, initial: true) { _, phase in model.setForeground(phase == .active) }
            #if DEBUG
                .task {
                    Self.applyReviewOrientation()
                    await Self.captureReviewScreenshot(model: model, media: media, wallpaper: wallpaper, appearance: appearance)
                }
            #endif
        }
    }
}

#if DEBUG
extension AIUtilityApp {
    /// CI review screenshots only: `-AIUtilityPreviewLandscape` rotates the simulator to landscape.
    static func applyReviewOrientation() {
        guard ProcessInfo.processInfo.arguments.contains("-AIUtilityPreviewLandscape"),
              let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight))
    }

    /// CI review screenshots only: `-AIUtilityCapture <name>` renders after the UI settles and writes
    /// Documents/<name>.png plus <name>.txt. Portrait renders the real key window. iPadOS ignores the
    /// orientation request for multitasking apps, so with `-AIUtilityPreviewLandscape` (and the scene
    /// still portrait) the same RootView is rendered in an off-screen window of the swapped size; the
    /// .txt records which mode produced the image. Nothing is rotated after capture.
    static func captureReviewScreenshot(model: AppModel, media: MediaModel, wallpaper: WallpaperStore, appearance: AppearanceStore) async {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "-AIUtilityCapture"), index + 1 < args.count else { return }
        let name = args[index + 1]
        try? await Task.sleep(for: .seconds(6))
        // Wait (up to ~20 s more) for a laid-out window on slow first launches.
        var found: (UIWindowScene, UIWindow)?
        for _ in 0..<20 {
            if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
               let window = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first,
               window.bounds.width > 0 {
                found = (scene, window); break
            }
            try? await Task.sleep(for: .seconds(1))
        }
        guard let found else { return }
        let (scene, window) = found
        let wantsLandscape = args.contains("-AIUtilityPreviewLandscape")
        let image: UIImage
        let info: String
        if wantsLandscape && !scene.interfaceOrientation.isLandscape {
            let size = CGSize(width: max(window.bounds.width, window.bounds.height),
                              height: min(window.bounds.width, window.bounds.height))
            let offscreen = UIWindow(windowScene: scene)
            offscreen.frame = CGRect(origin: .zero, size: size)
            offscreen.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue - 1)
            let host = UIHostingController(rootView: RootView()
                .environmentObject(model).environmentObject(media).environment(wallpaper).environment(appearance)
                .tint(UtilityTheme.cyan).preferredColorScheme(appearance.preferredColorScheme))
            host.traitOverrides.horizontalSizeClass = window.traitCollection.horizontalSizeClass
            offscreen.rootViewController = host
            offscreen.isHidden = false
            try? await Task.sleep(for: .seconds(4))
            image = UIGraphicsImageRenderer(bounds: offscreen.bounds).image { _ in
                _ = offscreen.drawHierarchy(in: offscreen.bounds, afterScreenUpdates: true)
            }
            offscreen.isHidden = true
            info = "mode=offscreen-landscape-layout window=\(Int(size.width))x\(Int(size.height)) (scene stayed portrait; no status bar or safe-area insets)\n"
        } else {
            image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let orientation = scene.interfaceOrientation.isLandscape ? "landscape" : "portrait"
            info = "mode=device window=\(Int(window.bounds.width))x\(Int(window.bounds.height)) orientation=\(orientation)\n"
        }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? image.pngData()?.write(to: documents.appendingPathComponent("\(name).png"))
        try? info.write(to: documents.appendingPathComponent("\(name).txt"), atomically: true, encoding: .utf8)
    }
}
#endif

/// A single composition root keeps the shared key coordinator and session budget alive.
@MainActor final class AppModel: ObservableObject {
    /// Session guard (reset when the app process restarts). Every translation reserves its whole saved output cap
    /// up front, so the token pool is sized for about 16 translations at the suggested 32768 cap instead of 2.
    nonisolated static let sessionAttempts = 100
    nonisolated static let sessionOutputTokens = 524_288
    let services = AIUtilityServices(maxAttempts: AppModel.sessionAttempts,
                                     maxReservedOutputTokens: AppModel.sessionOutputTokens)
    /// Screenshot text with the image it belongs to and any recognition result waiting for the user (see ScreenshotView).
    @Published var screenshotText = ScreenshotTextDraft()
    @Published var subtitleDraft = ""
    /// Page state that must survive a page being rebuilt (sidebar switch, size-class change).
    @Published var screenshot = LoadedScreenshot()
    @Published var translationOutput: [TranslationFeature: String] = [:]
    /// Source text of each shown translation and how the latest attempt ended (see TranslationPanel).
    @Published var translationOutputState: [TranslationFeature: TranslationOutputState] = [:]
    /// The one language pair per feature that every window's pickers show and both OCR and translation use.
    @Published private(set) var languageSelections = TranslationLanguageSelections()
    private var languageReads: [TranslationFeature: Task<Void, Never>] = [:]
    private var languageSaves: [TranslationFeature: Task<Void, Never>] = [:]
    /// OCR and translation runs. Drafts and results are shared by all windows, so a run is too: one at a time per
    /// operation, cancelled only by the page that started it, and its result applied only while it is current.
    @Published private(set) var operations = OwnedOperations<TranslationOperation>()
    private var operationTasks: [TranslationOperation: Task<Void, Never>] = [:]
    /// Per-provider Key status, refreshed on every cold start (see KeyHealth.swift).
    @Published var keyStatus: [ProviderID: KeyStatus] = [:]
    /// Per-provider configuration version for Key checks; stale results are dropped (see KeyHealth.swift).
    var keyChecks = KeyCheckTracker()
    @Published var screenshotProvider: ProviderID {
        didSet { UserDefaults.standard.set(screenshotProvider.rawValue, forKey: "screenshotProvider") }
    }
    /// Undismissed low-balance alerts of the saved DeepSeek Key, at most one per currency, shown on the home page.
    /// The monitor keeps them on disk, bound to the Key, until dismissed; this is the copy the home page shows.
    @Published private(set) var lowBalanceAlerts: [LowBalanceEvent] = []
    private var lowBalanceReads: UInt64 = 0
    /// Automatic re-checks of a DeepSeek Key that could not be verified (see KeyHealth.swift).
    @Published var deepSeekKeyRecheck = KeyRecheckBackoff()
    private var balanceLoop: Task<Void, Never>?
    @Published var subtitleProvider: ProviderID {
        didSet { UserDefaults.standard.set(subtitleProvider.rawValue, forKey: "subtitleProvider") }
    }
    init() {
        screenshotProvider = ProviderID(rawValue: UserDefaults.standard.string(forKey: "screenshotProvider") ?? "") ?? .openAI
        subtitleProvider = ProviderID(rawValue: UserDefaults.standard.string(forKey: "subtitleProvider") ?? "") ?? .openAI
        // Earlier versions kept one banner here without the account it belonged to; the monitor now keeps the alerts.
        UserDefaults.standard.removeObject(forKey: "deepSeekLowBalanceNotice")
        // Cold start: AppModel is created once per process, so this runs once per launch.
        Task { [weak self] in await self?.checkAllKeys() }
        Task { [weak self] in await self?.watchLowBalance() }
    }

    /// Subscribes first, then reads the stored alerts, so one raised before the subscription (or in an earlier launch)
    /// still shows. Each live event re-reads the stored list, which holds every currency.
    private func watchLowBalance() async {
        let events = try? await services.deepSeekBalance.lowBalanceEvents()
        await reloadLowBalanceAlerts()
        guard let events else { return }
        for await _ in events { await reloadLowBalanceAlerts() }
    }

    /// Re-reads the monitor's alerts; a read overtaken by a newer one is dropped.
    func reloadLowBalanceAlerts() async {
        lowBalanceReads &+= 1
        let read = lowBalanceReads
        let alerts = await services.deepSeekBalance.pendingLowBalanceAlerts()
        guard read == lowBalanceReads else { return }
        lowBalanceAlerts = alerts
    }

    /// The user closed one alert on the home page; it stays closed after a restart.
    func dismissLowBalance(_ alert: LowBalanceEvent) {
        lowBalanceReads &+= 1 // A read already under way may still hold the closed alert: drop it.
        lowBalanceAlerts.removeAll { $0 == alert }
        Task { [weak self] in
            guard let self else { return }
            try? await self.services.deepSeekBalance.dismissLowBalanceAlert(alert)
            await self.reloadLowBalanceAlerts()
        }
    }

    private var isForeground = false

    /// Foreground only: checks the DeepSeek balance (the monitor throttles to once per 5 minutes) while the app is
    /// active, the DeepSeek Key is not known to be bad and at least one reminder threshold is set (queries have their
    /// own counter in AIUtilityServices, separate from translation). The loop ticks every minute so an unverifiable
    /// Key is re-checked on its backoff schedule. Stops when the app leaves the foreground.
    func setForeground(_ active: Bool) {
        isForeground = active
        balanceLoop?.cancel(); balanceLoop = nil
        guard active else { return }
        balanceLoop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.recheckDeepSeekKeyIfDue()
                await self.checkBalanceIfWanted()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    /// Also called right after the DeepSeek Key check finishes, so a cold start does not wait 5 minutes.
    func checkBalanceIfWanted() async {
        guard isForeground, status(of: .deepSeek).allowsBalanceCheck else { return }
        var wanted = false
        for currency in BalanceCurrency.allCases {
            // `try?` flattens to Decimal?: nil means no threshold (or unreadable, which also skips polling).
            if (try? await services.deepSeekBalance.threshold(for: currency)) != nil { wanted = true }
        }
        guard wanted else { return }
        _ = try? await services.deepSeekBalance.checkWhileActive()
        // A check can also withdraw an alert (balance recovered above the threshold) without sending an event.
        await reloadLowBalanceAlerts()
    }
}

struct LoadedScreenshot {
    var photo: PhotosPickerItem?
    var data: Data?
    var preview: UIImage?
    /// Latest recognition status, shown in every window; nil shows the introduction.
    var status: String?
    /// The photo load running now (any window). While set, the image shown is about to be replaced: recognition and
    /// translation stay off, and only the load holding this token may apply its image (review P3-02).
    var loading: UUID?
    var isLoading: Bool { loading != nil }
}

/// Translation-page operations that share state across windows.
enum TranslationOperation: Hashable, Sendable {
    case recognition
    case translation(TranslationFeature)
}
typealias TranslationOperationTicket = OwnedOperations<TranslationOperation>.Ticket

extension AppModel {
    // MARK: Operations (see `operations`)

    /// Nil while this operation already runs, in this or another window.
    func beginOperation(_ key: TranslationOperation, owner: UUID) -> TranslationOperationTicket? {
        operations.begin(key, owner: owner)
    }
    /// Registers the task running `ticket`, so its owner can cancel it.
    func attach(_ task: Task<Void, Never>, to ticket: TranslationOperationTicket) {
        guard operations.isCurrent(ticket) else { return }
        operationTasks[ticket.key] = task
    }
    /// Called by the task itself when it ends, whatever the outcome.
    func finishOperation(_ ticket: TranslationOperationTicket) {
        if operations.finish(ticket) { operationTasks[ticket.key] = nil }
    }
    func isRunning(_ key: TranslationOperation) -> Bool { operations.isRunning(key) }
    func isCurrent(_ ticket: TranslationOperationTicket) -> Bool { operations.isCurrent(ticket) }
    func isOwned(_ key: TranslationOperation, by owner: UUID) -> Bool { operations.owner(of: key) == owner }
    /// Cancels the operation only when `owner` started it; another window's run is left alone.
    func cancelOperation(_ key: TranslationOperation, owner: UUID) {
        guard isOwned(key, by: owner) else { return }
        operationTasks[key]?.cancel()
    }
    /// A page disappearing cancels what it started, nothing else.
    func cancelOperations(ownedBy owner: UUID) {
        for ticket in operations.tickets(ownedBy: owner) { operationTasks[ticket.key]?.cancel() }
    }

    // MARK: Languages (see `languageSelections`)

    /// (Re)reads the saved pair for `feature`; waits for a read already running. Skipped while a newer selection is
    /// being saved. A read that returns after the user picked a pair is dropped.
    func refreshLanguages(_ feature: TranslationFeature) async {
        if let running = languageReads[feature] { await running.value; return }
        guard let ticket = languageSelections.beginLoad(feature) else { return }
        let preferences = services.preferences
        let read = Task { [weak self] in
            let value = try? await preferences.languages(for: feature)
            guard let self else { return }
            self.languageSelections.finishLoad(ticket, value: value)
            self.languageReads[feature] = nil
        }
        languageReads[feature] = read
        await read.value
    }
    /// The pair the pickers show, loading it first when no page has loaded it yet.
    func loadedLanguages(for feature: TranslationFeature) async -> TranslationLanguages {
        if let value = languageSelections.languages(for: feature) { return value }
        await refreshLanguages(feature)
        return languageSelections.languages(for: feature) ?? TranslationLanguages()
    }
    /// A user choice: used at once by OCR and translation, then saved. Saves of one feature reach the disk in
    /// selection order, and an older one is skipped when a newer selection exists.
    func selectLanguages(_ value: TranslationLanguages, for feature: TranslationFeature) {
        guard let ticket = languageSelections.select(value, for: feature) else { return }
        let previous = languageSaves[feature]
        let preferences = services.preferences
        languageSaves[feature] = Task { [weak self] in
            await previous?.value
            guard let self, self.languageSelections.isLatestSave(ticket) else { return }
            let saved = (try? await preferences.saveLanguages(value, for: feature)) != nil
            self.languageSelections.finishSave(ticket, succeeded: saved)
        }
    }
}

extension ProviderID {
    var title: String {
        switch self { case .openAI: "OpenAI"; case .anthropic: "Anthropic"; case .deepSeek: "DeepSeek" }
    }
}

enum UserFacingError {
    /// The local store an operation reads or writes. `storageFailure` names it instead of always blaming the Keychain,
    /// so a failed settings file is not mistaken for a bad Key or bad parameters (review P3-15). Pages that only touch
    /// a settings file word their own storage message (prompts, reasoning, thresholds).
    enum Store {
        /// Keys and model bindings (Keychain).
        case keychain
        /// A translation reads both: saved Keys and the translation settings.
        case keychainOrSettingsFile
    }

    static func text(_ error: any Error, store: Store = .keychain) -> String {
        // One switch expression: it is the function's only statement, so each case is the returned text.
        switch AIUtilityError.sanitized(error) {
        case .storageFailure: storageText(store)
        case .notConfigured: "请先在设置中保存此供应商的 Key 并绑定模型。"
        case .invalidCredential, .unauthorized: "Key 无效或已失效，请在设置中检查。原配置未被替换。"
        case .modelUnavailable: "该模型不可用或没有访问权限，请重新选择。"
        case .forbidden: "供应商拒绝访问，请检查账户权限。"
        case .invalidRequest: "输入或模型参数无效，请检查后重试。"
        case .quotaExceeded: "供应商额度不足，请检查账户余额。"
        case .rateLimited, .overloaded: "供应商繁忙或触发限流，请稍后重试。"
        case .timeout: "请求超时；远端可能已执行，未自动重试。"
        case .cancelled: "操作已取消。"
        case .budgetExceeded: "本次应用会话的调用预算已用尽，完全退出并重新打开 App 后恢复。"
        case .configurationBusy: "该供应商已有配置验证正在进行。"
        case .outputTruncated: "响应被截断，未作为成功结果使用。"
        case .contentRejected: "供应商拒绝生成此内容。"
        case .privacyViolation: "敏感信息占位符被改写，已拒绝该结果。"
        default: "操作未完成，请检查网络和配置后重试。"
        }
    }

    static func storageText(_ store: Store) -> String {
        switch store {
        case .keychain: "钥匙串（Keychain）当前不可访问或保存失败，原记录保持不变。"
        case .keychainOrSettingsFile:
            "暂时读不到本机保存的 Key（钥匙串）或翻译设置文件，这次没有发送。请稍后再试，不需要修改 Key 或模型。"
        }
    }
}
