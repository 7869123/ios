import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import AIUtilityCore

// Review items: balance and alerts bound to the Key's account (6), durable per-currency alerts (7),
// bounded Key re-checks for automatic balance reminders (8).

private let accountModels: [TranslationFeature: String] = [.videoSubtitle: "subtitle-model", .discordScreenshot: "screenshot-model"]

private func balanceStep(_ amounts: [(String, String)], available: Bool = true) -> ScriptedTransport.Step {
    let infos = amounts.map { currency, total in
        "{\"currency\":\"\(currency)\",\"total_balance\":\"\(total)\",\"granted_balance\":\"0.00\",\"topped_up_balance\":\"\(total)\"}"
    }
    return response("{\"is_available\":\(available),\"balance_infos\":[\(infos.joined(separator: ","))]}")
}

/// Balance queries use `balance`; Key replacement validates through `validation` (one generation per bound model).
private func accountMonitor(balance: any HTTPTransport, validation: ScriptedTransport = ScriptedTransport([]),
                            store: TestLocalStore = TestLocalStore(),
                            key: String = "sk-test-first-account") throws -> (DeepSeekBalanceMonitor, ConfigurationCoordinator) {
    let credentials = TestCredentialStore()
    try credentials.replace(provider: .deepSeek, configuration: ProviderConfiguration(key: APIKey(key), models: accountModels))
    let coordinator = ConfigurationCoordinator(store: credentials, gateway: gateway(.deepSeek, validation))
    let monitor = DeepSeekBalanceMonitor(configurations: coordinator, budget: CallBudget(), store: store, transport: balance)
    return (monitor, coordinator)
}

private func replaceKey(_ coordinator: ConfigurationCoordinator, with key: String = "sk-test-second-account") async throws {
    try await coordinator.saveKey(provider: .deepSeek, key: APIKey(key), models: accountModels)
}

/// Holds each balance response until released, so a Key change can land while the query is in flight.
private actor GatedBalanceTransport: HTTPTransport {
    private let body: String
    private let status: Int
    private var entered = false
    private var entrance: CheckedContinuation<Void, Never>?
    private var gate: CheckedContinuation<Void, Never>?
    init(total: String, status: Int = 200) {
        body = "{\"is_available\":true,\"balance_infos\":[{\"currency\":\"CNY\",\"total_balance\":\"\(total)\",\"granted_balance\":\"0.00\",\"topped_up_balance\":\"\(total)\"}]}"
        self.status = status
    }
    func send(_ request: URLRequest) async throws -> HTTPResponse {
        entered = true
        entrance?.resume(); entrance = nil
        await withCheckedContinuation { gate = $0 }
        return HTTPResponse(status: status, body: Data(body.utf8))
    }
    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { entrance = $0 }
    }
    func release() { gate?.resume(); gate = nil }
}

@Test func balanceAlertsAndThrottleAreDiscardedWhenTheKeyIsReplaced() async throws {
    let store = TestLocalStore()
    let balance = ScriptedTransport([balanceStep([("CNY", "1.00")]), balanceStep([("CNY", "1.50")])])
    let validation = ScriptedTransport([success(.deepSeek), success(.deepSeek)])
    let (monitor, coordinator) = try accountMonitor(balance: balance, validation: validation, store: store)
    try await monitor.setThreshold(2, for: .CNY)
    _ = try await monitor.checkWhileActive(now: Date(timeIntervalSince1970: 100))
    #expect(await monitor.pendingLowBalanceAlerts().map(\.total) == [1])

    try await replaceKey(coordinator)
    let cleared = await monitor.snapshot()
    #expect(cleared.balance == nil)
    #expect(cleared.updatedAt == nil)
    #expect(cleared.status == .idle)
    #expect(await monitor.pendingLowBalanceAlerts().isEmpty)
    #expect(try await monitor.threshold(for: .CNY) == 2) // The user's own setting survives the account change.

    // Not throttled by the old account's attempt 50 s ago, and the old account's "notified" does not suppress this.
    let events = try await monitor.lowBalanceEvents()
    _ = try await monitor.checkWhileActive(now: Date(timeIntervalSince1970: 150))
    var iterator = events.makeAsyncIterator()
    #expect(await iterator.next()?.total == Decimal(string: "1.50"))
    let requests = await balance.requests
    #expect(requests.count == 2)
    #expect(requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test-second-account")
    #expect(await monitor.pendingLowBalanceAlerts().map(\.total) == [Decimal(string: "1.50")!])

    // Only a salted fingerprint identifies the account on disk; the Key itself is never stored.
    let stored = String(decoding: try #require(try store.read(.deepSeekBalancePreferences)), as: UTF8.self)
    #expect(!stored.contains("sk-test"))
}

@Test func deletingTheKeyClearsBalanceAndAlertsAndARestartAfterAReplacementDoesToo() async throws {
    let store = TestLocalStore()
    let (monitor, coordinator) = try accountMonitor(balance: ScriptedTransport([balanceStep([("CNY", "1.00")])]), store: store)
    try await monitor.setThreshold(2, for: .CNY)
    _ = try await monitor.refresh(now: Date(timeIntervalSince1970: 100))
    #expect(await monitor.pendingLowBalanceAlerts().count == 1)
    try await coordinator.removeKey(provider: .deepSeek)
    #expect(await monitor.pendingLowBalanceAlerts().isEmpty)
    #expect(await monitor.snapshot().balance == nil)
    await #expect(throws: AIUtilityError.notConfigured) { try await monitor.refresh(now: Date(timeIntervalSince1970: 200)) }

    // The Key was replaced while this monitor was not running (e.g. the app quit first): the next launch compares
    // the stored account with the saved Key and drops the old account's alert and suppression.
    let (first, _) = try accountMonitor(balance: ScriptedTransport([balanceStep([("CNY", "1.00")])]), store: store)
    _ = try await first.refresh(now: Date(timeIntervalSince1970: 300))
    #expect(await first.pendingLowBalanceAlerts().count == 1)
    let (next, _) = try accountMonitor(balance: ScriptedTransport([balanceStep([("CNY", "1.00")])]), store: store,
                                       key: "sk-test-other-account")
    #expect(await next.pendingLowBalanceAlerts().isEmpty)
    _ = try await next.refresh(now: Date(timeIntervalSince1970: 400))
    #expect(await next.pendingLowBalanceAlerts().map(\.checkedAt) == [Date(timeIntervalSince1970: 400)])
}

@Test func lateBalanceFromAReplacedKeyIsDropped() async throws {
    let gated = GatedBalanceTransport(total: "1.00")
    let validation = ScriptedTransport([success(.deepSeek), success(.deepSeek)])
    let (monitor, coordinator) = try accountMonitor(balance: gated, validation: validation)
    try await monitor.setThreshold(2, for: .CNY)
    let query = Task { try await monitor.refresh(now: Date(timeIntervalSince1970: 100)) }
    await gated.waitUntilEntered()
    try await replaceKey(coordinator)
    await gated.release()
    await #expect(throws: AIUtilityError.cancelled) { try await query.value }
    let state = await monitor.snapshot()
    #expect(state.balance == nil)
    #expect(state.status == .idle)
    #expect(await monitor.pendingLowBalanceAlerts().isEmpty) // The old account's low balance raised no alert.
}

@Test func lateFailureFromAReplacedKeyNeitherMarksNorThrottlesTheNewAccount() async throws {
    let gated = GatedBalanceTransport(total: "1.00", status: 500)
    let validation = ScriptedTransport([success(.deepSeek), success(.deepSeek)])
    let (monitor, coordinator) = try accountMonitor(balance: gated, validation: validation)
    let query = Task { try await monitor.refresh(now: Date(timeIntervalSince1970: 100)) }
    await gated.waitUntilEntered()
    try await replaceKey(coordinator)
    await gated.release()
    // The old Key's server error is not reported as the new account's state.
    await #expect(throws: AIUtilityError.cancelled) { try await query.value }
    let state = await monitor.snapshot()
    #expect(state.status == .idle)
    #expect(state.updatedAt == nil)
}

@Test func lowBalanceAlertsPersistWithoutASubscriberForEachCurrencyUntilDismissed() async throws {
    let store = TestLocalStore()
    let both = balanceStep([("CNY", "1.00"), ("USD", "0.50")])
    let (monitor, _) = try accountMonitor(balance: ScriptedTransport([both]), store: store)
    try await monitor.setThreshold(2, for: .CNY)
    try await monitor.setThreshold(1, for: .USD)
    // Nobody subscribed: the alerts are still recorded, one per currency, neither overwriting the other.
    _ = try await monitor.refresh(now: Date(timeIntervalSince1970: 100))
    let alerts = await monitor.pendingLowBalanceAlerts()
    #expect(alerts.map(\.currency) == [.CNY, .USD])
    #expect(alerts.map(\.total) == [1, Decimal(string: "0.50")!])

    // After a restart the undismissed alerts are still there; dismissing one keeps the other.
    let (restarted, _) = try accountMonitor(balance: ScriptedTransport([both, balanceStep([("CNY", "3.00"), ("USD", "0.40")])]),
                                            store: store)
    let reloaded = await restarted.pendingLowBalanceAlerts()
    #expect(reloaded == alerts)
    try await restarted.dismissLowBalanceAlert(try #require(reloaded.first))
    #expect(await restarted.pendingLowBalanceAlerts().map(\.currency) == [.USD])
    // Still low: no new alert for the dismissed period. CNY recovering clears nothing that is shown; USD stays.
    _ = try await restarted.refresh(now: Date(timeIntervalSince1970: 200))
    #expect(await restarted.pendingLowBalanceAlerts().map(\.currency) == [.USD])
    _ = try await restarted.refresh(now: Date(timeIntervalSince1970: 300))
    #expect(await restarted.pendingLowBalanceAlerts().map(\.currency) == [.USD])

    let (third, _) = try accountMonitor(balance: ScriptedTransport([]), store: store)
    #expect(await third.pendingLowBalanceAlerts().map(\.currency) == [.USD])
}

@Test func balanceAlertRaisedWhileItsWriteFailsStillShowsThisSession() async throws {
    let store = TestLocalStore()
    let (monitor, _) = try accountMonitor(balance: ScriptedTransport([balanceStep([("CNY", "1.00")])]), store: store)
    try await monitor.setThreshold(2, for: .CNY)
    store.failWrites()
    let state = try await monitor.refresh(now: Date(timeIntervalSince1970: 100))
    #expect(state.alertPersistenceFailed)
    #expect(state.balance?.amounts.first?.total == 1)
    #expect(await monitor.pendingLowBalanceAlerts().map(\.total) == [1])
}

@Test func version1BalancePreferencesKeepThresholdsAndAlertAgain() async throws {
    struct LegacyPreferences: Codable {
        var version = 1
        var thresholds: [BalanceCurrency: Decimal]
        var notified: Set<BalanceCurrency>
    }
    let store = TestLocalStore()
    try store.write(JSONEncoder().encode(LegacyPreferences(thresholds: [.CNY: 2], notified: [.CNY])), to: .deepSeekBalancePreferences)
    let low = balanceStep([("CNY", "1.00")])
    let (monitor, _) = try accountMonitor(balance: ScriptedTransport([low, low]), store: store)
    #expect(try await monitor.threshold(for: .CNY) == 2)
    // The legacy "notified" names no account (its banner lived only in the app), so the low balance is alerted again.
    _ = try await monitor.refresh(now: Date(timeIntervalSince1970: 100))
    #expect(await monitor.pendingLowBalanceAlerts().map(\.total) == [1])
    // Only once: the migrated file now records the account, so neither the next check nor a restart alerts again.
    _ = try await monitor.refresh(now: Date(timeIntervalSince1970: 200))
    let (restarted, _) = try accountMonitor(balance: ScriptedTransport([low]), store: store)
    _ = try await restarted.refresh(now: Date(timeIntervalSince1970: 300))
    #expect(await restarted.pendingLowBalanceAlerts().map(\.checkedAt) == [Date(timeIntervalSince1970: 100)])
}

@Test func accountFingerprintIsSaltedSHA256() throws {
    func hex(_ text: String) -> String { DeepSeekBalanceMonitor.hex(SHA256Digest.hash(Array(text.utf8))) }
    #expect(hex("") == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    #expect(hex("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    #expect(hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")
            == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
    #expect(hex(String(repeating: "a", count: 1000)).hasPrefix("41edece42d63e8d9"))
    let key = try APIKey("sk-test-first-account")
    let salt = "00112233445566778899aabbccddeeff"
    #expect(DeepSeekBalanceMonitor.fingerprint(key, salt: salt) == "c68e8b91583988ffed59f80f07cf7dec")
    #expect(DeepSeekBalanceMonitor.fingerprint(key, salt: "ffeeddccbbaa99887766554433221100") != "c68e8b91583988ffed59f80f07cf7dec")
    #expect(DeepSeekBalanceMonitor.fingerprint(try APIKey("sk-test-second-account"), salt: salt) != "c68e8b91583988ffed59f80f07cf7dec")
    #expect(DeepSeekBalanceMonitor.randomSalt().count == 32)
    #expect(DeepSeekBalanceMonitor.randomSalt() != DeepSeekBalanceMonitor.randomSalt())
}

@Test func unverifiableKeyRecheckBacksOffAndStops() {
    var backoff = KeyRecheckBackoff()
    let start = Date(timeIntervalSince1970: 1_000)
    #expect(backoff.nextAttempt == nil)
    #expect(!backoff.isDue(at: start))
    var now = start
    for delay in KeyRecheckBackoff.delays {
        backoff.recordFailure(at: now)
        #expect(backoff.nextAttempt == now.addingTimeInterval(delay))
        #expect(!backoff.isDue(at: now.addingTimeInterval(delay - 1)))
        #expect(backoff.isDue(at: now.addingTimeInterval(delay)))
        now = now.addingTimeInterval(delay)
    }
    backoff.recordFailure(at: now)
    #expect(backoff.isExhausted)
    #expect(backoff.nextAttempt == nil)
    #expect(!backoff.isDue(at: now.addingTimeInterval(86_400)))
    backoff.reset()
    #expect(!backoff.isExhausted)
    #expect(backoff.failures == 0)
    #expect(backoff.nextAttempt == nil)
}

@Test func balanceQueryDoesNotDependOnBoundModelsBeingListed() async throws {
    // The monitor never reads the model catalogue: a bound model that disappeared cannot stop balance reminders.
    let transport = ScriptedTransport([balanceStep([("CNY", "1.00")])])
    let (monitor, _) = try accountMonitor(balance: transport)
    try await monitor.setThreshold(2, for: .CNY)
    _ = try await monitor.checkWhileActive(now: Date(timeIntervalSince1970: 100))
    let requests = await transport.requests
    #expect(requests.map { $0.url?.path } == ["/user/balance"])
    #expect(await monitor.pendingLowBalanceAlerts().count == 1)
}
