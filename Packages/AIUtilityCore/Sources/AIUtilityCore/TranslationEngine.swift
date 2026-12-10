import Foundation

public struct PrivacyPolicy: Sendable {
    public let redactEmails: Bool
    public init(redactEmails: Bool = true) { self.redactEmails = redactEmails }
}

/// One detector for both protection paths: user text is replaced by restorable placeholders (`RedactedText`), and the
/// editable prompt is refused when saved and has matches replaced before every request (`TranslationPrompts`).
/// Matches saved provider keys exactly and common credential shapes by pattern; it cannot find every secret.
enum SensitiveContent {
    /// Credential shapes. Token patterns require a digit so ordinary words ("bearer bonds", "key-management") stay readable.
    /// Matches start at an ASCII boundary (`(?<![A-Za-z0-9])`) rather than `\b`: ICU counts CJK ideographs and kana as
    /// word characters, so `\b` would miss a key typed straight after Chinese or Japanese text ("密钥sk-…").
    static let credentialPatterns: [String] = [
        // Authorization header value: at least 16 token characters including a digit.
        #"(?i)(?<![A-Za-z0-9])Bearer\s+(?=[A-Za-z0-9._~+/=-]{16,})(?=[A-Za-z._~+/=-]*[0-9])[A-Za-z0-9._~+/=-]+"#,
        // OpenAI / DeepSeek / Anthropic ("sk-", "sk-proj-", "sk-ant-") and similar sk- keys.
        #"(?<![A-Za-z0-9])sk-[A-Za-z0-9_-]{8,}"#,
        // Underscore-style live/test keys ("sk_live_…", "pk_test_…", "rk_live_…").
        #"(?<![A-Za-z0-9])(?:sk|pk|rk)_(?:live|test)_[A-Za-z0-9]{8,}"#,
        // Generic key-like prefixes ("key-…", "api_…", "token-…", "secret_…") followed by an unbroken run of 16+ letters
        // and digits including a digit; snake_case identifiers such as "api_v2_endpoint_reference" are not keys.
        #"(?i)(?<![A-Za-z0-9])(?:key|api|token|secret)[-_](?=[A-Za-z]*[0-9])[A-Za-z0-9]{16,}"#,
        // Well-known vendor formats: AWS access key IDs, GitHub, Google API, Slack, Hugging Face tokens.
        #"(?<![A-Za-z0-9])(?:AKIA|ASIA)[0-9A-Z]{16}(?![A-Za-z0-9])"#,
        #"(?<![A-Za-z0-9])(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{30,}"#,
        #"(?<![A-Za-z0-9])github_pat_[A-Za-z0-9_]{20,}"#,
        #"(?<![A-Za-z0-9])AIza[0-9A-Za-z_-]{35}"#,
        #"(?<![A-Za-z0-9])xox[abposr]-[A-Za-z0-9-]{10,}"#,
        #"(?<![A-Za-z0-9])hf_[A-Za-z0-9]{30,}"#,
        // JSON Web Tokens.
        #"(?<![A-Za-z0-9])eyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#,
        // "api_key: …", "password=…" style assignments whose value has at least 8 characters including a digit.
        #"(?i)(?<![A-Za-z0-9])(?:api[_ -]?key|access[_ -]?token|auth[_ -]?token|secret[_ -]?key|client[_ -]?secret|password|passwd)\s*[:=]\s*["']?(?=[^\s"']{8,})(?=[^\s"'0-9]*[0-9])[^\s"']+"#,
        // Any other long opaque token: an unbroken run of 32+ letters and digits mixing both, e.g. a key pasted without
        // its prefix. Hyphen/underscore-joined words ("IMG_20240101_…", "part-2-…-edition") and dashed UUIDs are not.
        // A hex digest (git SHA, SHA-256) looks the same as a hex key and is matched too.
        #"(?<![A-Za-z0-9])(?=[A-Za-z0-9]{32,}(?![A-Za-z0-9]))(?=[A-Za-z]*[0-9])(?=[0-9]*[A-Za-z])[A-Za-z0-9]+"#
    ]
    /// The lookbehind starts a match only at the beginning of a local-part run (same matches, no quadratic rescans of a
    /// long run without "@").
    static let emailPattern = #"(?<![A-Za-z0-9.!#$%&'*+/=?^_`{|}~-])[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+"#

    /// Sorted, non-overlapping ranges of `text` holding a saved key, a credential-shaped string or (optionally) an email.
    static func ranges(in text: String, keys: [APIKey], redactEmails: Bool) -> [Range<String.Index>] {
        var found: [Range<String.Index>] = []
        for key in keys {
            key.withValue { secret in
                guard !secret.isEmpty else { return }
                var start = text.startIndex
                while start < text.endIndex,
                      let match = text.range(of: secret, options: .literal, range: start..<text.endIndex) {
                    found.append(match); start = match.upperBound
                }
            }
        }
        var patterns = credentialPatterns
        if redactEmails { patterns.append(emailPattern) }
        let whole = NSRange(text.startIndex..., in: text)
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for match in regex.matches(in: text, range: whole) {
                if let range = Range(match.range, in: text), !range.isEmpty { found.append(range) }
            }
        }
        // Overlapping matches (a saved key that is also sk- shaped, "Bearer sk-…") become one protected span.
        found.sort { $0.lowerBound < $1.lowerBound }
        var merged: [Range<String.Index>] = []
        for range in found {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    /// Replaces every match with `replacement` (for text that is sent but never restored, such as the prompt).
    static func redacted(_ text: String, keys: [APIKey], redactEmails: Bool, replacement: String) -> String {
        var output = ""
        var cursor = text.startIndex
        for range in ranges(in: text, keys: keys, redactEmails: redactEmails) {
            output.append(contentsOf: text[cursor..<range.lowerBound])
            output.append(replacement)
            cursor = range.upperBound
        }
        output.append(contentsOf: text[cursor...])
        return output
    }
}

extension TranslationPrompts {
    /// Pattern check for an editable prompt (credential shapes, bearer tokens and emails). The settings page uses it to
    /// warn about an already saved prompt; saving runs the full check, which also includes every saved provider key.
    public static func containsSensitiveContent(_ prompt: String) -> Bool {
        !SensitiveContent.ranges(in: prompt, keys: [], redactEmails: true).isEmpty
    }

    /// The prompt as it is sent: everything the detector finds is replaced, even in a prompt saved before the check existed.
    static func redactedForRequest(_ prompt: String, keys: [APIKey], policy: PrivacyPolicy) -> String {
        SensitiveContent.redacted(prompt, keys: keys, redactEmails: policy.redactEmails, replacement: "<redacted>")
    }
}

struct RedactedText: Sendable {
    let text: String
    private let replacements: [String: String]
    private let prefix: String

    init(_ input: String, key: APIKey, policy: PrivacyPolicy) {
        self.init(input, keys: [key], policy: policy)
    }

    /// Every occurrence gets its own placeholder, even when the same secret appears several times, so restoring can
    /// require each placeholder exactly once.
    init(_ input: String, keys: [APIKey], policy: PrivacyPolicy) {
        let prefix = "AIU_SECRET_" + UUID().uuidString.replacingOccurrences(of: "-", with: "") + "_"
        var text = ""
        var replacements: [String: String] = [:]
        var cursor = input.startIndex
        for range in SensitiveContent.ranges(in: input, keys: keys, redactEmails: policy.redactEmails) {
            let marker = "[" + prefix + String(replacements.count) + "]"
            text.append(contentsOf: input[cursor..<range.lowerBound])
            text.append(marker)
            replacements[marker] = String(input[range])
            cursor = range.upperBound
        }
        text.append(contentsOf: input[cursor...])
        self.text = text; self.replacements = replacements; self.prefix = prefix
    }

    func restore(_ output: String) throws -> String {
        // Fail closed unless every placeholder survives exactly once: a dropped one would lose protected source data,
        // a copied one would put the secret into the translation more often than in the source.
        for marker in replacements.keys {
            guard output.components(separatedBy: marker).count == 2 else { throw AIUtilityError.privacyViolation }
        }
        var result = output
        for (marker, secret) in replacements {
            result = result.replacingOccurrences(of: marker, with: secret)
        }
        guard !result.contains(prefix) else { throw AIUtilityError.privacyViolation }
        return result
    }
}

public struct TranslationEngine: Sendable {
    private let configurations: ConfigurationCoordinator
    private let gateway: ProviderGateway
    private let privacy: PrivacyPolicy
    private let preferences: TranslationPreferences?
    private let detector: (any TextLanguageDetector)?
    public let diagnostics: TranslationDiagnostics
    public init(configurations: ConfigurationCoordinator, gateway: ProviderGateway,
                privacy: PrivacyPolicy = PrivacyPolicy(), preferences: TranslationPreferences? = nil,
                detector: (any TextLanguageDetector)? = nil, diagnostics: TranslationDiagnostics = TranslationDiagnostics()) {
        self.configurations = configurations; self.gateway = gateway; self.privacy = privacy
        self.preferences = preferences; self.detector = detector
        self.diagnostics = diagnostics
    }

    public var supportsAutomaticTextDetection: Bool { detector != nil }

    /// Uses independently persisted feature settings. Supplying languages overrides only this call.
    public func translate(_ text: String, provider: ProviderID, feature: TranslationFeature,
                          languages: TranslationLanguages? = nil, maxOutputTokens: Int? = nil,
                          timeout: TimeInterval = 30) async throws -> String {
        try await translateMeasured(text, provider: provider, feature: feature, languages: languages,
                                    maxOutputTokens: maxOutputTokens, timeout: timeout).text
    }

    public func translateMeasured(_ text: String, provider: ProviderID, feature: TranslationFeature,
                                  languages: TranslationLanguages? = nil, maxOutputTokens: Int? = nil,
                                  timeout: TimeInterval = 30) async throws -> TranslationOutput {
        let clock = ContinuousClock()
        let started = clock.now
        try validateText(text)
        let selected: TranslationLanguages
        if let languages { selected = languages }
        else { selected = try await preferences?.languages(for: feature) ?? TranslationLanguages() }
        guard !Task.isCancelled else { throw AIUtilityError.cancelled }
        let source: SupportedLanguage
        if let language = selected.source.language { source = language }
        else {
            guard let detector else { throw AIUtilityError.unsupportedPlatform }
            source = try await detector.detect(text)
            guard !Task.isCancelled else { throw AIUtilityError.cancelled }
        }
        if source == selected.target {
            return TranslationOutput(text: text, duration: started.duration(to: clock.now), requestedAPI: false)
        }
        let output = try await execute(text, source: source.instructionName, target: selected.target.instructionName,
                                       provider: provider, feature: feature, maxOutputTokens: maxOutputTokens, timeout: timeout)
        return TranslationOutput(text: output, duration: started.duration(to: clock.now), requestedAPI: true)
    }

    /// Send OCR text or finalized speech segments here, never screenshots/audio by default.
    public func translate(_ text: String, targetLanguage: String, provider: ProviderID,
                          feature: TranslationFeature, maxOutputTokens: Int? = nil,
                          timeout: TimeInterval = 30) async throws -> String {
        try validateText(text)
        guard !targetLanguage.isEmpty, targetLanguage.utf8.count <= 80,
              targetLanguage.unicodeScalars.allSatisfy({ CharacterSet.letters.contains($0) || " -()".unicodeScalars.contains($0) })
        else { throw AIUtilityError.invalidRequest }
        // Existing UI also benefits from stored source preferences, prompts and reasoning budgets.
        let selected = try await preferences?.languages(for: feature) ?? TranslationLanguages()
        let knownTarget: SupportedLanguage?
        switch targetLanguage.lowercased() {
        case "zh-cn", "简体中文", "chinese", "simplified chinese": knownTarget = .simplifiedChinese
        case "en", "en-us", "english": knownTarget = .english
        case "ja", "ja-jp", "日本語", "japanese": knownTarget = .japanese
        case "ko", "ko-kr", "한국어", "korean": knownTarget = .korean
        default: knownTarget = nil
        }
        if let knownTarget {
            return try await translate(text, provider: provider, feature: feature,
                languages: TranslationLanguages(source: selected.source, target: knownTarget),
                maxOutputTokens: maxOutputTokens, timeout: timeout)
        }
        // Preserve older callers' other target languages; the typed API offers zh-CN / en / ja / ko.
        return try await execute(text, source: "the original language of the source text", target: targetLanguage,
                                 provider: provider, feature: feature, maxOutputTokens: maxOutputTokens, timeout: timeout)
    }

    /// Settings entry point for a custom prompt. Refuses (`privacyViolation`) a prompt containing any saved provider
    /// key, a credential-shaped string or an email, so it never reaches the ordinary preferences file; the previously
    /// saved prompt stays. Throws `notConfigured` when the engine has no preferences store, `storageFailure` when a
    /// saved key cannot be read right now and `configurationBusy` when keys keep changing while they are read; in both
    /// cases nothing is saved (2026-12-09).
    public func savePrompt(_ prompt: String, for feature: TranslationFeature) async throws {
        guard let preferences else { throw AIUtilityError.notConfigured }
        let saved = try await stableSavedKeys()
        try await preferences.savePrompt(prompt, for: feature, rejecting: saved.keys)
    }

    /// Keys saved for every provider and the binding revision each was read at. Only a provider with nothing saved
    /// (`notConfigured`) is skipped; a saved key that cannot be read now fails the call with `storageFailure`, since
    /// a prompt or text cannot be checked against a key that is not known (review 2026-12-09).
    private func savedKeys() async throws -> (keys: [APIKey], revisions: [ProviderID: UInt64]) {
        var keys: [APIKey] = [], revisions: [ProviderID: UInt64] = [:]
        for provider in ProviderID.allCases {
            do {
                let (configuration, revision) = try await configurations.savedSnapshot(provider: provider)
                keys.append(configuration.key); revisions[provider] = revision
            } catch AIUtilityError.notConfigured {
                revisions[provider] = await configurations.bindingRevision(provider: provider)
            } catch {
                throw AIUtilityError.storageFailure
            }
        }
        return (keys, revisions)
    }

    /// `savedKeys()` read so that no provider's key changed while they were read (each read is an await). Tries a few
    /// times; keys that keep changing give `configurationBusy`.
    private func stableSavedKeys() async throws -> (keys: [APIKey], revisions: [ProviderID: UInt64]) {
        for _ in 0..<3 {
            guard !Task.isCancelled else { throw AIUtilityError.cancelled }
            let saved = try await savedKeys()
            if await keysUnchanged(since: saved.revisions) { return saved }
        }
        throw AIUtilityError.configurationBusy
    }

    private func keysUnchanged(since revisions: [ProviderID: UInt64]) async -> Bool {
        for (provider, revision) in revisions {
            if await configurations.bindingRevision(provider: provider) != revision { return false }
        }
        return true
    }

    private func validateText(_ text: String) throws {
        guard !Task.isCancelled else { throw AIUtilityError.cancelled }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= 24_576 else { throw AIUtilityError.invalidRequest }
    }

    private func execute(_ text: String, source: String, target: String, provider: ProviderID,
                         feature: TranslationFeature, maxOutputTokens: Int?, timeout: TimeInterval) async throws -> String {
        let (config, revision) = try await configurations.snapshot(provider: provider, feature: feature)
        guard let model = config.models[feature] else { throw AIUtilityError.notConfigured }
        // The current key and every other saved provider key are protected, in the text and in the prompt. A saved
        // key that cannot be read now stops the request (`storageFailure`) instead of sending unchecked text.
        let saved = try await stableSavedKeys()
        guard saved.revisions[provider] == revision else { throw AIUtilityError.cancelled }
        var keys = saved.keys
        keys.insert(config.key, at: 0)
        let redacted = RedactedText(text, keys: keys, policy: privacy)
        let prompt = try await preferences?.prompt(for: feature) ?? TranslationPrompts.defaults(for: feature)
        // Same detector as the text; a prompt saved before the save-time check existed is still cleaned here.
        let safePrompt = TranslationPrompts.redactedForRequest(prompt, keys: keys, policy: privacy)
        let reasoning = try await preferences?.reasoningSettings(provider: provider, model: model)
        let request = try GenerationRequest(model: model,
            instructions: TranslationPrompts.instructions(prompt: safePrompt, source: source, target: target),
            text: redacted.text, maxOutputTokens: maxOutputTokens ?? reasoning?.totalOutputTokens ?? 1024, reasoning: reasoning?.effort ?? .auto)
        let (observer, changes) = try await configurations.revisionEvents()
        let started = ContinuousClock().now
        let result: GenerationResult
        let apiMilliseconds: Double
        do {
            guard await configurations.bindingRevision(provider: provider) == revision else { throw AIUtilityError.cancelled }
            // Another provider's key changed after the check: the prompt and text were checked against older keys.
            guard await keysUnchanged(since: saved.revisions) else { throw AIUtilityError.configurationBusy }
            result = try await withThrowingTaskGroup(of: GenerationResult.self) { group in
                group.addTask { try await gateway.generate(provider: provider, key: config.key, request: request, timeout: timeout) }
                group.addTask {
                    for await changed in changes {
                        if changed[provider, default: 0] != revision { throw AIUtilityError.cancelled }
                    }
                    throw AIUtilityError.cancelled
                }
                defer { group.cancelAll() }
                guard let value = try await group.next() else { throw AIUtilityError.cancelled }
                return value
            }
            apiMilliseconds = started.duration(to: ContinuousClock().now).milliseconds
            await configurations.removeRevisionObserver(observer)
        } catch {
            await configurations.removeRevisionObserver(observer)
            let failure = AIUtilityError.sanitized(error)
            await diagnostics.record(stage: .translationAPI, milliseconds: started.duration(to: ContinuousClock().now).milliseconds, outcome: .failure(failure))
            throw failure
        }
        // The outcome is recorded only after the last configuration check and the placeholder restore (review P3-12):
        // a response that is then dropped or fails closed is a failed translation, not a success. The time stays the
        // provider call's own.
        do {
            let currentRevision = await configurations.bindingRevision(provider: provider)
            guard !Task.isCancelled, currentRevision == revision else { throw AIUtilityError.cancelled }
            let restored = try redacted.restore(result.text)
            await diagnostics.record(stage: .translationAPI, milliseconds: apiMilliseconds, outcome: .success)
            return restored
        } catch {
            let failure = AIUtilityError.sanitized(error)
            await diagnostics.record(stage: .translationAPI, milliseconds: apiMilliseconds, outcome: .failure(failure))
            throw failure
        }
    }
}

public struct TranslationOutput: Sendable, CustomStringConvertible, CustomReflectable {
    public let text: String
    public let duration: Duration
    public let requestedAPI: Bool
    public var description: String { "<TranslationOutput: redacted>" }
    public var customMirror: Mirror { Mirror(self, children: ["output": "<redacted>"]) }
}

/// What a shown translation was made from (review P3-01): the source text, the language pair, the provider, the model
/// bound when it was requested and the provider's configuration version at that time (the app's `KeyCheckTracker`
/// version, bumped by every committed Key save, replacement, model switch or deletion). Pure value, no I/O: the app
/// compares it with what its page shows now and labels a translation that no longer matches instead of presenting it
/// as the current result.
public struct TranslationOutputOrigin: Sendable, Equatable, CustomStringConvertible, CustomReflectable {
    /// Why a shown translation no longer matches the page, in display order.
    public enum Difference: Sendable, Equatable { case text, languages, provider, configuration }
    public let text: String
    public let languages: TranslationLanguages
    public let provider: ProviderID
    /// Bound model when the request started; nil when it could not be read.
    public let model: String?
    public let configurationVersion: UInt64
    /// False when the text was already in the target language and was shown without a request; the provider and its
    /// configuration then played no part in the result.
    public let requestedAPI: Bool

    public init(text: String, languages: TranslationLanguages, provider: ProviderID, model: String?,
                configurationVersion: UInt64, requestedAPI: Bool) {
        self.text = text; self.languages = languages; self.provider = provider; self.model = model
        self.configurationVersion = configurationVersion; self.requestedAPI = requestedAPI
    }

    /// Compares with the page now. `languages` nil (still loading) is not reported as a change. `configurationVersion`
    /// gives the current version of a provider; it is asked only for this origin's provider when that is still selected.
    public func differences(text: String, languages: TranslationLanguages?, provider: ProviderID,
                            configurationVersion: (ProviderID) -> UInt64) -> [Difference] {
        var found: [Difference] = []
        if text != self.text { found.append(.text) }
        if let languages, languages != self.languages { found.append(.languages) }
        guard requestedAPI else { return found }
        if provider != self.provider { found.append(.provider) }
        else if configurationVersion(provider) != self.configurationVersion { found.append(.configuration) }
        return found
    }

    public var description: String { "<TranslationOutputOrigin: redacted>" }
    public var customMirror: Mirror { Mirror(self, children: ["origin": "<redacted>"]) }
}
