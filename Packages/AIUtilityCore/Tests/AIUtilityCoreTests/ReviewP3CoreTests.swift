import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import AIUtilityCore

// Review table 「三、P3　其他确定缺陷」 (App / Core part): P3-01 origin of a shown translation, P3-06 missing usage counted
// apart from unrecorded responses, P3-07 equal-to-threshold rule, P3-12 diagnostics after the final checks, P3-13 text
// blocks without text.

// MARK: P3-01

@Test func translationOriginReportsChangedLanguagesProviderAndConfigurationForTheSameText() {
    let pair = TranslationLanguages(source: .english, target: .simplifiedChinese)
    let japanese = TranslationLanguages(source: .english, target: .japanese)
    let origin = TranslationOutputOrigin(text: "Hello", languages: pair, provider: .openAI, model: "test-model",
                                         configurationVersion: 3, requestedAPI: true)
    let unchanged: (ProviderID) -> UInt64 = { _ in 3 }
    let changed: (ProviderID) -> UInt64 = { _ in 4 }

    let same = origin.differences(text: "Hello", languages: pair, provider: .openAI, configurationVersion: unchanged)
    #expect(same.isEmpty)
    // Same text, another target language: the shown translation is not the current result.
    let target = origin.differences(text: "Hello", languages: japanese, provider: .openAI, configurationVersion: unchanged)
    #expect(target == [.languages])
    let provider = origin.differences(text: "Hello", languages: pair, provider: .deepSeek, configurationVersion: changed)
    #expect(provider == [.provider])
    let configuration = origin.differences(text: "Hello", languages: pair, provider: .openAI, configurationVersion: changed)
    #expect(configuration == [.configuration])
    let loading = origin.differences(text: "Hello", languages: nil, provider: .openAI, configurationVersion: unchanged)
    #expect(loading.isEmpty)
    let all = origin.differences(text: "Hello!", languages: japanese, provider: .anthropic, configurationVersion: unchanged)
    #expect(all == [.text, .languages, .provider])

    // Text already in the target language was shown without a request: provider and configuration do not matter.
    let local = TranslationOutputOrigin(text: "你好", languages: pair, provider: .openAI, model: nil,
                                        configurationVersion: 3, requestedAPI: false)
    let localChanges = local.differences(text: "你好", languages: pair, provider: .deepSeek, configurationVersion: changed)
    #expect(localChanges.isEmpty)
    #expect(!"\(origin)".contains("Hello"))
}

// MARK: P3-06

@Test func missingUsageIsCountedApartFromUnrecordedResponses() async throws {
    let ledger = OpenAIUsageLedger(store: TestLocalStore())
    let usage = try TokenUsage(inputTokens: 1, outputTokens: 2, totalTokens: 3)
    await ledger.record(attempt: UUID(), model: "test-model", usage: nil)
    await ledger.record(attempt: UUID(), model: "test-model", usage: usage)
    await ledger.record(attempt: UUID(), model: "not a model id", usage: nil)
    let snapshot = await ledger.snapshot()
    #expect(snapshot.sessionResponsesWithoutUsage == 1)
    #expect(snapshot.lifetimeResponsesWithoutUsage == 1)
    #expect(snapshot.untrackedResponses == 1)
    #expect(snapshot.session["test-model"]?.totalTokens == 3)
    #expect(snapshot.session["test-model"]?.responsesWithActualUsage == 1)

    // History that cannot be loaded is unknown, not zero responses without usage.
    let store = TestLocalStore()
    try store.write(Data("broken json".utf8), to: .openAIUsage)
    let unreadable = OpenAIUsageLedger(store: store)
    await unreadable.record(attempt: UUID(), model: "test-model", usage: nil)
    let partial = await unreadable.snapshot()
    #expect(partial.sessionResponsesWithoutUsage == 1)
    #expect(partial.lifetimeResponsesWithoutUsage == nil)
}

// MARK: P3-07

@Test func balanceEqualToTheThresholdRaisesTheAlertAndOneCentAboveDoesNot() async throws {
    #expect(LowBalanceEvent.isLow(2, threshold: 2))
    #expect(!LowBalanceEvent.isLow(Decimal(string: "2.01")!, threshold: 2))
    let credentials = TestCredentialStore()
    try credentials.replace(provider: .deepSeek, configuration: ProviderConfiguration(key: APIKey("sk-test-threshold-account"),
        models: [.videoSubtitle: "subtitle-model", .discordScreenshot: "screenshot-model"]))
    let coordinator = ConfigurationCoordinator(store: credentials, gateway: gateway(.deepSeek, ScriptedTransport([])))
    let infos = #"[{"currency":"CNY","total_balance":"2.00","granted_balance":"0.00","topped_up_balance":"2.00"},"#
        + #"{"currency":"USD","total_balance":"1.01","granted_balance":"0.00","topped_up_balance":"1.01"}]"#
    let balance = ScriptedTransport([response(#"{"is_available":true,"balance_infos":"# + infos + "}")])
    let monitor = DeepSeekBalanceMonitor(configurations: coordinator, budget: CallBudget(), store: TestLocalStore(), transport: balance)
    try await monitor.setThreshold(2, for: .CNY)
    try await monitor.setThreshold(1, for: .USD)
    _ = try await monitor.refresh(now: Date(timeIntervalSince1970: 100))
    let alerts = await monitor.pendingLowBalanceAlerts()
    #expect(alerts.map(\.currency) == [.CNY])
    #expect(alerts.first?.total == 2)
    #expect(alerts.first?.threshold == 2)
}

// MARK: P3-12

/// Answers every request with text that lost its placeholders, so restoring fails closed.
private struct PlaceholderDroppingAdapter: AIProviderAdapter {
    let provider = ProviderID.openAI
    func listModels(key: APIKey, timeout: TimeInterval,
                    beforeRequest: @escaping @Sendable () async throws -> Void) async throws -> [AIModel] { [] }
    func generate(_ request: GenerationRequest, key: APIKey, timeout: TimeInterval) async throws -> GenerationResult {
        GenerationResult(text: request.text.contains("AIU_SECRET_") ? "the protected part is gone" : request.text)
    }
}

@Test func failedPlaceholderRestoreIsRecordedAsAFailureNotASuccess() async throws {
    let store = TestCredentialStore()
    try store.replace(provider: .openAI, configuration: ProviderConfiguration(key: APIKey("sk-test-diagnostics-12345678"),
                                                                              models: [.videoSubtitle: "selected"]))
    let service = ProviderGateway(adapters: [PlaceholderDroppingAdapter()], retry: RetryPolicy(maxRetries: 0))
    let engine = TranslationEngine(configurations: ConfigurationCoordinator(store: store, gateway: service), gateway: service)
    let pair = TranslationLanguages(source: .english, target: .simplifiedChinese)
    await #expect(throws: AIUtilityError.privacyViolation) {
        try await engine.translate("Mail person@example.com", provider: .openAI, feature: .videoSubtitle, languages: pair)
    }
    let failed = await engine.diagnostics.snapshot().map(\.outcome)
    #expect(failed == [.failure(.privacyViolation)])

    // Text without anything to protect comes back whole: one success, recorded after the checks.
    let text = try await engine.translate("Hello", provider: .openAI, feature: .videoSubtitle, languages: pair)
    #expect(text == "Hello")
    let outcomes = await engine.diagnostics.snapshot().map(\.outcome)
    #expect(outcomes == [.failure(.privacyViolation), .success])
}

// MARK: P3-13

@Test func aSelectedTextBlockWithoutTextFailsTheWholeResponse() async throws {
    let openAIMixed = #"{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"part one"},{"type":"output_text"}]}]}"#
    let anthropicMixed = #"{"content":[{"type":"text","text":"part one"},{"type":"text"}],"stop_reason":"end_turn"}"#
    for (provider, json) in [(ProviderID.openAI, openAIMixed), (ProviderID.anthropic, anthropicMixed)] {
        let adapter = OfficialAPIAdapter(provider: provider, transport: ScriptedTransport([response(json)]))
        await #expect(throws: AIUtilityError.malformedResponse) {
            try await adapter.generate(sampleRequest(), key: APIKey("sk-test-blocks-12345678"))
        }
    }
    // Blocks that all carry text are still joined, and other block types are still ignored.
    let openAIWhole = #"{"status":"completed","output":[{"type":"reasoning"},{"type":"message","content":[{"type":"output_text","text":"a"},{"type":"output_text","text":"b"}]}]}"#
    let anthropicWhole = #"{"content":[{"type":"thinking","thinking":"hidden"},{"type":"text","text":"a"},{"type":"text","text":"b"}],"stop_reason":"end_turn"}"#
    for (provider, json) in [(ProviderID.openAI, openAIWhole), (ProviderID.anthropic, anthropicWhole)] {
        let adapter = OfficialAPIAdapter(provider: provider, transport: ScriptedTransport([response(json)]))
        let result = try await adapter.generate(sampleRequest(), key: APIKey("sk-test-blocks-12345678"))
        #expect(result.text == "a\nb")
    }
}
