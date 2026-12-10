import Foundation

public enum BalanceCurrency: String, Codable, Sendable, CaseIterable { case CNY, USD }
public struct BalanceAmount: Sendable, Equatable {
    public let currency: BalanceCurrency
    public let total: Decimal
    public let granted: Decimal
    public let toppedUp: Decimal
}
public struct DeepSeekBalance: Sendable, Equatable {
    public let isAvailable: Bool
    public let amounts: [BalanceAmount]
}

struct BalanceEnvelope: Decodable {
    struct Amount: Decodable {
        let currency: BalanceCurrency
        let total_balance: String
        let granted_balance: String
        let topped_up_balance: String
        var validated: BalanceAmount? {
            func parse(_ value: String) -> Decimal? {
                guard value.utf8.count <= 48,
                      value.range(of: #"^-?[0-9]+(?:\.[0-9]+)?$"#, options: .regularExpression) != nil else { return nil }
                return Decimal(string: value, locale: Locale(identifier: "en_US_POSIX"))
            }
            guard let total = parse(total_balance), let granted = parse(granted_balance), let topped = parse(topped_up_balance) else { return nil }
            return BalanceAmount(currency: currency, total: total, granted: granted, toppedUp: topped)
        }
    }
    let is_available: Bool
    let balance_infos: [Amount]
    func value() throws -> DeepSeekBalance {
        let amounts = balance_infos.compactMap(\.validated)
        guard !amounts.isEmpty, amounts.count == balance_infos.count,
              Set(amounts.map(\.currency)).count == amounts.count else { throw AIUtilityError.malformedResponse }
        return DeepSeekBalance(isAvailable: is_available, amounts: amounts)
    }
}

public enum BalanceQueryStatus: Sendable, Equatable { case idle, checking, success, failed(AIUtilityError) }
public struct BalanceSnapshot: Sendable {
    /// Retains the last successful value through a network failure; status identifies staleness. Always belongs to the
    /// Key saved now: replacing or deleting the Key discards it.
    public let balance: DeepSeekBalance?
    public let updatedAt: Date?
    public let status: BalanceQueryStatus
    public let alertPersistenceFailed: Bool
}
/// One currency at or below its reminder threshold (equal counts, see `isLow`). The monitor keeps it, bound to the Key
/// it was measured with, until the user dismisses it, the balance recovers above the threshold, the threshold changes
/// or the Key is replaced/deleted.
public struct LowBalanceEvent: Sendable, Equatable {
    public let currency: BalanceCurrency
    public let total: Decimal
    public let threshold: Decimal
    public let checkedAt: Date

    /// The one comparison rule for alerts and their wording (review P3-07): a balance equal to the threshold counts as
    /// low, so the app says 「不高于」/「已降到…或以下」, never 「低于」.
    public static func isLow(_ total: Decimal, threshold: Decimal) -> Bool { total <= threshold }
}
private struct StoredLowBalance: Codable, Equatable {
    var total: Decimal
    var threshold: Decimal
    var checkedAt: Date
}
/// Version 2 binds the alert state to an account. Thresholds are the user's own settings and survive a Key change;
/// `notified` and `pending` describe one account and are discarded with it.
private struct BalancePreferences: Codable, Equatable {
    var version = 2
    var thresholds: [BalanceCurrency: Decimal] = [:]
    /// Random per install and mixed into `account`, so the fingerprint cannot be compared across installs or devices.
    var salt = DeepSeekBalanceMonitor.randomSalt()
    /// Salted, truncated SHA-256 of the Key that `notified` and `pending` belong to. Never the Key itself.
    var account: String?
    var notified: Set<BalanceCurrency> = []
    /// Alerts not yet dismissed, at most one per currency.
    var pending: [BalanceCurrency: StoredLowBalance] = [:]

    private enum CodingKeys: String, CodingKey { case version, thresholds, salt, account, notified, pending }
    init() {}
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let stored = try container.decode(Int.self, forKey: .version)
        guard stored == 1 || stored == 2 else { throw AIUtilityError.storageFailure }
        thresholds = try container.decode([BalanceCurrency: Decimal].self, forKey: .thresholds)
        // Version 1 alert state names no account, so it could belong to a replaced Key: only the thresholds are kept.
        guard stored == 2 else { return }
        salt = try container.decode(String.self, forKey: .salt)
        account = try container.decodeIfPresent(String.self, forKey: .account)
        notified = try container.decode(Set<BalanceCurrency>.self, forKey: .notified)
        pending = try container.decode([BalanceCurrency: StoredLowBalance].self, forKey: .pending)
    }
    var isValid: Bool {
        func valid(_ value: Decimal) -> Bool { !value.isNaN && value >= 0 && value <= 1_000_000_000 }
        return thresholds.values.allSatisfy(valid) && !salt.isEmpty && salt.utf8.count <= 64
            && pending.values.allSatisfy { valid($0.threshold) && !$0.total.isNaN }
    }
}

/// Foreground polling only: the caller invokes checkWhileActive while the app is in use.
/// No background task, server, automatic top-up or notification UI is created.
///
/// Everything except the thresholds belongs to one account: the cached balance, its status and throttle (memory) and
/// the alert state (disk). Before each use the monitor compares the saved DeepSeek Key with the account that state
/// belongs to (by salted fingerprint, never the Key itself) and discards the state when the Key was replaced or deleted.
/// A query started with an older Key never writes its result.
public actor DeepSeekBalanceMonitor {
    private let configurations: ConfigurationCoordinator
    private let adapter: OfficialAPIAdapter
    private let budget: CallBudget
    private let store: any LocalDataStore
    private var preferences: BalancePreferences?
    private var checking = false
    private var lastAttempt: Date?
    private var balance: DeepSeekBalance?
    private var updatedAt: Date?
    private var status = BalanceQueryStatus.idle
    private var alertPersistenceFailed = false
    private var observers: [UUID: AsyncStream<LowBalanceEvent>.Continuation] = [:]
    /// Per-process salt for `cacheAccount`, so the in-memory comparison needs no stored state.
    private let sessionSalt = DeepSeekBalanceMonitor.randomSalt()
    /// Fingerprint of the Key the cached balance, status and throttle belong to; nil when no Key is saved.
    private var cacheAccount: String?
    /// Bumped whenever the cached state is discarded, so a query started before cannot write into the new state.
    private var cacheEpoch: UInt64 = 0
    /// Newest configuration revision whose Key has been compared with the cached and stored state.
    private var reconciledRevision: UInt64?

    public init(configurations: ConfigurationCoordinator, budget: CallBudget, store: any LocalDataStore,
                transport: any HTTPTransport = URLSessionHTTPTransport()) {
        self.configurations = configurations; self.budget = budget; self.store = store
        self.adapter = OfficialAPIAdapter(provider: .deepSeek, transport: transport)
    }
    deinit { observers.values.forEach { $0.finish() } }
    /// The cached balance of the Key saved now; a replaced or deleted Key's balance is discarded first.
    public func snapshot() async -> BalanceSnapshot {
        await reconcileAccount()
        return currentSnapshot()
    }
    private func currentSnapshot() -> BalanceSnapshot {
        BalanceSnapshot(balance: balance, updatedAt: updatedAt, status: status, alertPersistenceFailed: alertPersistenceFailed)
    }
    public func threshold(for currency: BalanceCurrency) throws -> Decimal? { try load().thresholds[currency] }
    public func setThreshold(_ threshold: Decimal?, for currency: BalanceCurrency) throws {
        if let threshold { guard !threshold.isNaN, threshold >= 0, threshold <= 1_000_000_000 else { throw AIUtilityError.invalidRequest } }
        var value = try load()
        guard value.thresholds[currency] != threshold else { return }
        value.thresholds[currency] = threshold
        value.notified.remove(currency)
        value.pending[currency] = nil // Measured against the old threshold; the next check decides again.
        try save(value)
    }
    /// Live signal for alerts raised while subscribed. `pendingLowBalanceAlerts()` is the durable list: read it after
    /// subscribing and after each event, so an alert raised without a subscriber (or before a restart) is not lost.
    public func lowBalanceEvents() throws -> AsyncStream<LowBalanceEvent> {
        guard observers.count < 8 else { throw AIUtilityError.budgetExceeded }
        let id = UUID()
        let pair = AsyncStream<LowBalanceEvent>.makeStream(bufferingPolicy: .bufferingNewest(8))
        observers[id] = pair.continuation
        pair.continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        return pair.stream
    }
    private func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }

    /// Undismissed alerts of the Key saved now, at most one per currency (in `BalanceCurrency.allCases` order).
    public func pendingLowBalanceAlerts() async -> [LowBalanceEvent] {
        await reconcileAccount()
        guard let value = try? load() else { return [] }
        return BalanceCurrency.allCases.compactMap { currency in
            value.pending[currency].map {
                LowBalanceEvent(currency: currency, total: $0.total, threshold: $0.threshold, checkedAt: $0.checkedAt)
            }
        }
    }
    /// The user dismissed `event`; a newer alert of the same currency stays. The low-balance period stays notified:
    /// the next alert comes after the balance recovered above the threshold and fell again.
    public func dismissLowBalanceAlert(_ event: LowBalanceEvent) throws {
        var value = try load()
        guard value.pending[event.currency]?.checkedAt == event.checkedAt else { return }
        value.pending[event.currency] = nil
        guard persist(value) else { throw AIUtilityError.storageFailure }
    }

    /// Failures are also throttled. An explicit refresh bypasses the foreground interval. A replaced Key is not
    /// throttled by the previous account's last attempt.
    @discardableResult
    public func checkWhileActive(now: Date = Date(), interval: TimeInterval = 300) async throws -> BalanceSnapshot {
        guard interval.isFinite, interval >= 60, interval <= 86_400 else { throw AIUtilityError.invalidRequest }
        await reconcileAccount()
        if let lastAttempt, now.timeIntervalSince(lastAttempt) < interval { return currentSnapshot() }
        return try await refresh(now: now)
    }
    @discardableResult
    public func refresh(now: Date = Date(), timeout: TimeInterval = 15) async throws -> BalanceSnapshot {
        guard !checking else { throw AIUtilityError.configurationBusy }
        guard !Task.isCancelled else { throw AIUtilityError.cancelled }
        checking = true
        defer { checking = false }
        let saved: (ProviderConfiguration, UInt64)
        do { saved = try await savedKey() }
        catch {
            let failure = AIUtilityError.sanitized(error)
            lastAttempt = now; status = .failed(failure)
            throw failure
        }
        let (config, revision) = saved
        bind(config.key, revision: revision)
        // A newer configuration was compared while the Key was read: this Key is no longer the saved one, and its
        // attempt must not throttle or mark the newer account's state.
        guard reconciledRevision == revision else { throw AIUtilityError.cancelled }
        let epoch = cacheEpoch, previous = status
        status = .checking; lastAttempt = now
        do {
            try await budget.reserve(outputTokens: 0)
            let current = try await adapter.balance(key: config.key, timeout: timeout)
            // The Key or bindings changed while the query ran: the result may belong to another account.
            let currentRevision = await configurations.bindingRevision(provider: .deepSeek)
            guard !Task.isCancelled, currentRevision == revision, cacheEpoch == epoch else {
                throw AIUtilityError.cancelled
            }
            balance = current; updatedAt = now; status = .success
            do { try evaluateAlerts(current, key: config.key, now: now); alertPersistenceFailed = false }
            catch { alertPersistenceFailed = true } // Real balance remains usable even if alert storage fails.
            return currentSnapshot()
        } catch {
            let failure = AIUtilityError.sanitized(error)
            await reconcileAccount()
            // The Key was replaced or deleted while the query ran: its failure describes the previous account, and the
            // newer account's state is never touched.
            guard cacheEpoch == epoch else { throw AIUtilityError.cancelled }
            // A dropped query says nothing about the balance.
            status = failure == .cancelled ? previous : .failed(failure)
            throw failure
        }
    }

    /// The saved Key with its revision. A missing Key first discards the previous account's state.
    private func savedKey() async throws -> (ProviderConfiguration, UInt64) {
        let before = await configurations.bindingRevision(provider: .deepSeek)
        do { return try await configurations.savedSnapshot(provider: .deepSeek) }
        catch {
            if AIUtilityError.sanitized(error) == .notConfigured { bind(nil, revision: before) }
            throw error
        }
    }
    /// Compares the saved Key with the account of the cached and stored state once per configuration revision.
    private func reconcileAccount() async {
        let revision = await configurations.bindingRevision(provider: .deepSeek)
        guard reconciledRevision != revision else { return }
        // A Keychain that cannot be read right now leaves the state as it is; the next call compares again.
        guard let saved = try? await savedKey() else { return }
        bind(saved.0.key, revision: saved.1)
    }
    /// Discards the cached balance, status, throttle and alert state when they belong to a different Key than the one
    /// saved at `revision` (nil: no Key). Thresholds are kept. A revision older than one already compared is ignored.
    private func bind(_ key: APIKey?, revision: UInt64) {
        if let reconciledRevision, revision < reconciledRevision { return }
        reconciledRevision = revision
        let session = key.map { Self.fingerprint($0, salt: sessionSalt) }
        if session != cacheAccount {
            cacheAccount = session; cacheEpoch &+= 1
            balance = nil; updatedAt = nil; status = .idle; lastAttempt = nil; alertPersistenceFailed = false
        }
        guard var value = try? load() else { return }
        let account = key.map { Self.fingerprint($0, salt: value.salt) }
        guard value.account != account else { return }
        let hadState = !value.notified.isEmpty || !value.pending.isEmpty
        value.account = account; value.notified = []; value.pending = [:]
        if hadState { if !persist(value) { alertPersistenceFailed = true } }
        else { preferences = value } // Nothing to discard on disk; the account is written with the next alert state.
    }
    private func evaluateAlerts(_ balance: DeepSeekBalance, key: APIKey, now: Date) throws {
        let original = try load()
        var value = original
        let account = Self.fingerprint(key, salt: value.salt)
        if value.account != account { value.account = account; value.notified = []; value.pending = [:] }
        var events: [LowBalanceEvent] = []
        for amount in balance.amounts {
            guard let threshold = value.thresholds[amount.currency] else { continue }
            if LowBalanceEvent.isLow(amount.total, threshold: threshold) {
                if value.notified.insert(amount.currency).inserted {
                    value.pending[amount.currency] = StoredLowBalance(total: amount.total, threshold: threshold, checkedAt: now)
                    events.append(LowBalanceEvent(currency: amount.currency, total: amount.total, threshold: threshold, checkedAt: now))
                }
            } else {
                value.notified.remove(amount.currency)
                value.pending[amount.currency] = nil // Recovered: the alert no longer describes the account.
            }
        }
        guard value != original else { return }
        // Pending alert and suppression are written together before anyone is told: a missing subscriber reads the alert
        // later with pendingLowBalanceAlerts(). If the write fails the alert still shows for this session.
        let saved = persist(value)
        for event in events { observers.values.forEach { $0.yield(event) } }
        guard saved else { throw AIUtilityError.storageFailure }
    }
    private func load() throws -> BalancePreferences {
        if let preferences { return preferences }
        do {
            var value = BalancePreferences()
            if let data = try store.read(.deepSeekBalancePreferences) {
                value = try JSONDecoder().decode(BalancePreferences.self, from: data)
                guard value.isValid else { throw AIUtilityError.storageFailure }
            }
            preferences = value; return value
        } catch { throw AIUtilityError.storageFailure }
    }
    /// Thresholds: memory changes only after a successful write, so the caller reports the failure as it is.
    private func save(_ value: BalancePreferences) throws {
        do { try store.write(JSONEncoder().encode(value), to: .deepSeekBalancePreferences) }
        catch { throw AIUtilityError.storageFailure }
        preferences = value
    }
    /// Alert state: kept in memory even when the write fails, so this session neither loses nor repeats an alert.
    private func persist(_ value: BalancePreferences) -> Bool {
        preferences = value
        do { try store.write(JSONEncoder().encode(value), to: .deepSeekBalancePreferences); return true }
        catch { return false }
    }

    /// Salted SHA-256 of the Key truncated to 128 bits: tells accounts apart without storing or revealing the Key.
    static func fingerprint(_ key: APIKey, salt: String) -> String {
        let bytes = key.withValue { Array("aiutility.deepseek-balance.account\n\(salt)\n".utf8) + Array($0.utf8) }
        return hex(SHA256Digest.hash(bytes).prefix(16))
    }
    static func randomSalt() -> String { hex((0..<16).map { _ in UInt8.random(in: .min ... .max) }) }
    static func hex<Bytes: Sequence>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
        bytes.map { (byte: UInt8) -> String in
            let digits = String(byte, radix: 16)
            return digits.count == 1 ? "0" + digits : digits
        }.joined()
    }
}

/// Bounded automatic re-checks of a Key whose last check could not reach the provider (network, timeout, rate limit,
/// provider error). Pure bookkeeping, no clock: the caller passes `now`. After the last delay, automatic re-checks stop
/// until `reset()` (a definite result, a configuration change or a manual re-check).
public struct KeyRecheckBackoff: Sendable, Equatable {
    /// Wait after the 1st, 2nd, … unverifiable check before the next automatic one.
    public static let delays: [TimeInterval] = [60, 300, 900, 1800]
    public private(set) var failures = 0
    private var lastFailure: Date?
    public init() {}
    public mutating func recordFailure(at now: Date) { failures += 1; lastFailure = now }
    public mutating func reset() { failures = 0; lastFailure = nil }
    /// When the next automatic re-check is due; nil when none is scheduled (no failure, or attempts used up).
    public var nextAttempt: Date? {
        guard let lastFailure, failures >= 1, failures <= Self.delays.count else { return nil }
        return lastFailure.addingTimeInterval(Self.delays[failures - 1])
    }
    public var isExhausted: Bool { failures > Self.delays.count }
    public func isDue(at now: Date) -> Bool { nextAttempt.map { now >= $0 } ?? false }
}

/// SHA-256 (FIPS 180-4), used only for the salted account fingerprint above.
enum SHA256Digest {
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]
    static func hash(_ message: [UInt8]) -> [UInt8] {
        var state: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
        var data = message
        let bitLength = UInt64(message.count) &* 8
        data.append(0x80)
        while data.count % 64 != 56 { data.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) { data.append(UInt8(truncatingIfNeeded: bitLength >> UInt64(shift))) }
        var w = [UInt32](repeating: 0, count: 64)
        for chunk in stride(from: 0, to: data.count, by: 64) {
            for i in 0..<16 {
                let base = chunk + i * 4
                let high = UInt32(data[base]) << 24 | UInt32(data[base + 1]) << 16
                w[i] = high | UInt32(data[base + 2]) << 8 | UInt32(data[base + 3])
            }
            for i in 16..<64 {
                let s0 = rotate(w[i - 15], 7) ^ rotate(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotate(w[i - 2], 17) ^ rotate(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var a = state[0], b = state[1], c = state[2], d = state[3]
            var e = state[4], f = state[5], g = state[6], h = state[7]
            for i in 0..<64 {
                let s1 = rotate(e, 6) ^ rotate(e, 11) ^ rotate(e, 25)
                let choice = (e & f) ^ (~e & g)
                let t1 = h &+ s1 &+ choice &+ k[i] &+ w[i]
                let s0 = rotate(a, 2) ^ rotate(a, 13) ^ rotate(a, 22)
                let majority = (a & b) ^ (a & c) ^ (b & c)
                let t2 = s0 &+ majority
                h = g; g = f; f = e; e = d &+ t1
                d = c; c = b; b = a; a = t1 &+ t2
            }
            state[0] &+= a; state[1] &+= b; state[2] &+= c; state[3] &+= d
            state[4] &+= e; state[5] &+= f; state[6] &+= g; state[7] &+= h
        }
        return state.flatMap { word in
            [UInt8(truncatingIfNeeded: word >> 24), UInt8(truncatingIfNeeded: word >> 16),
             UInt8(truncatingIfNeeded: word >> 8), UInt8(truncatingIfNeeded: word)]
        }
    }
    private static func rotate(_ value: UInt32, _ count: UInt32) -> UInt32 { (value >> count) | (value << (32 - count)) }
}
