import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import AIUtilityCore

// MARK: - Custom prompts never persist or send credentials (review P1-02)

// Vendor-shaped fakes are assembled at run time so the repository's own secret scan does not flag this file.
private let fakeAWSKeyID = "AKIA" + "IOSFODNN7EXAMPLE"
private let fakeGitHubToken = "ghp" + "_test" + String(repeating: "0", count: 34)

private let suspiciousPrompts = [
    "Translate politely. sk-test-abcdefgh12345678",
    "Authorization: Bearer abcdEFGH1234.ijklMNOP-5678",
    "Send questions to person@example.com",
    "Use " + fakeAWSKeyID,
    fakeGitHubToken,
    "api_key: test12345678",
    "key-test0123456789abcdef",
    "sk_test_0123456789abcdef",
    "0123456789abcdef0123456789abcdef pasted without prefix",
    "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ0ZXN0In0.c2lnbmF0dXJlLXRlc3Q"
]

@Test func allSensitivePatternsCompile() {
    for pattern in SensitiveContent.credentialPatterns + [SensitiveContent.emailPattern] {
        #expect((try? NSRegularExpression(pattern: pattern)) != nil)
    }
}

@Test func suspiciousPromptIsNotPersistedAndOldPromptStays() async throws {
    let store = TestLocalStore()
    let preferences = TranslationPreferences(store: store)
    try await preferences.savePrompt("old prompt {{targetLanguage}}", for: .discordScreenshot)
    let bytes = try store.read(.translationPreferences)
    for prompt in suspiciousPrompts {
        #expect(TranslationPrompts.containsSensitiveContent(prompt))
        await #expect(throws: AIUtilityError.privacyViolation) { try await preferences.savePrompt(prompt, for: .discordScreenshot) }
        await #expect(throws: AIUtilityError.privacyViolation) { try await preferences.savePrompt(prompt, for: .videoSubtitle) }
    }
    #expect(try store.read(.translationPreferences) == bytes)
    #expect(try await preferences.prompt(for: .discordScreenshot) == "old prompt {{targetLanguage}}")
    let reloaded = TranslationPreferences(store: store)
    #expect(try await reloaded.prompt(for: .discordScreenshot) == "old prompt {{targetLanguage}}")
    #expect(try await reloaded.prompt(for: .videoSubtitle) == TranslationPrompts.defaults(for: .videoSubtitle))
    for feature in TranslationFeature.allCases {
        #expect(!TranslationPrompts.containsSensitiveContent(TranslationPrompts.defaults(for: feature)))
    }
}

@Test func engineRefusesPromptsContainingAnySavedProviderKey() async throws {
    let credentials = TestCredentialStore()
    // Neither key has a recognizable shape; only the exact saved-key check can find them.
    try credentials.replace(provider: .openAI, configuration: ProviderConfiguration(key: APIKey("plain-current-test-key"),
        models: [.discordScreenshot: "selected"]))
    try credentials.replace(provider: .deepSeek, configuration: ProviderConfiguration(key: APIKey("plain-other-test-key"),
        models: [.videoSubtitle: "other"]))
    let transport = ScriptedTransport([])
    let service = gateway(.openAI, transport)
    let store = TestLocalStore()
    let preferences = TranslationPreferences(store: store)
    let engine = TranslationEngine(configurations: ConfigurationCoordinator(store: credentials, gateway: service),
                                   gateway: service, preferences: preferences)
    try await engine.savePrompt("kept prompt", for: .videoSubtitle)
    for prompt in ["Remember plain-current-test-key", "Remember plain-other-test-key"] + suspiciousPrompts {
        await #expect(throws: AIUtilityError.privacyViolation) { try await engine.savePrompt(prompt, for: .videoSubtitle) }
    }
    #expect(try await TranslationPreferences(store: store).prompt(for: .videoSubtitle) == "kept prompt")
    let persistedData = try store.read(.translationPreferences)
    let persisted = String(decoding: try #require(persistedData), as: UTF8.self)
    #expect(!persisted.contains("plain-current") && !persisted.contains("plain-other"))
    #expect(await transport.requests.isEmpty)
    let unconfigured = TranslationEngine(configurations: ConfigurationCoordinator(store: credentials, gateway: service), gateway: service)
    await #expect(throws: AIUtilityError.notConfigured) { try await unconfigured.savePrompt("prompt", for: .videoSubtitle) }
}

@Test func promptSaveIsRefusedDuringCredentialValidationAndRechecksAfterCommit() async throws {
    let credentials = TestCredentialStore()
    let adapter = GatedAdapter()
    let service = ProviderGateway(adapters: [adapter], budget: CallBudget(), retry: RetryPolicy(maxRetries: 0))
    let coordinator = ConfigurationCoordinator(store: credentials, gateway: service)
    let store = TestLocalStore()
    let preferences = TranslationPreferences(store: store)
    let engine = TranslationEngine(configurations: coordinator, gateway: service, preferences: preferences)
    try await engine.savePrompt("Keep the original wording", for: .videoSubtitle)
    let before = try store.read(.translationPreferences)
    let validation = Task {
        try await coordinator.saveKey(provider: .openAI, key: APIKey("fixture-prompt-key"),
                                      models: [.videoSubtitle: "fixture-model"])
    }
    await adapter.waitUntilEntered()
    await #expect(throws: AIUtilityError.configurationBusy) {
        try await engine.savePrompt("Updated wording", for: .videoSubtitle)
    }
    await adapter.release()
    try await validation.value
    await #expect(throws: AIUtilityError.privacyViolation) {
        try await engine.savePrompt("Remember fixture-prompt-key", for: .videoSubtitle)
    }
    #expect(try store.read(.translationPreferences) == before)
    try await engine.savePrompt("Updated wording", for: .videoSubtitle)
    #expect(try await preferences.prompt(for: .videoSubtitle) == "Updated wording")
    try await coordinator.removeKey(provider: .openAI)
}

@Test func configuringAnotherProviderCancelsInFlightTranslation() async throws {
    let credentials = TestCredentialStore()
    try credentials.replace(provider: .openAI, configuration: ProviderConfiguration(key: APIKey("fixture-primary-key"),
        models: [.videoSubtitle: "fixture-model"]))
    let validation = ScriptedTransport([success(.deepSeek)])
    let coordinator = ConfigurationCoordinator(store: credentials, gateway: gateway(.deepSeek, validation))
    let transport = ScriptedTransport([.waitForCancellation, .echoInput])
    let engine = TranslationEngine(configurations: coordinator, gateway: gateway(.openAI, transport))
    let request = Task {
        try await engine.translate("Hello", provider: .openAI, feature: .videoSubtitle, timeout: 5)
    }
    await transport.waitForFirstCall()
    try await coordinator.saveKey(provider: .deepSeek, key: APIKey("fixture-secondary-key"),
                                  models: [.videoSubtitle: "fixture-secondary-model"])
    await #expect(throws: AIUtilityError.cancelled) { _ = try await request.value }
    #expect(await coordinator.bindingRevision(provider: .openAI) == 0)
    let text = "Hello fixture-secondary-key"
    #expect(try await engine.translate(text, provider: .openAI, feature: .videoSubtitle) == text)
    let requests = await transport.requests
    #expect(requests.count == 2)
    let body = try #require(requests.last?.httpBody)
    #expect(!String(decoding: body, as: UTF8.self).contains("fixture-secondary-key"))
}

@Test func removingAnotherProviderDiscardsLateTranslationSuccess() async throws {
    let credentials = TestCredentialStore()
    try credentials.replace(provider: .openAI, configuration: ProviderConfiguration(key: APIKey("fixture-primary-key"),
        models: [.videoSubtitle: "fixture-model"]))
    try credentials.replace(provider: .deepSeek, configuration: ProviderConfiguration(key: APIKey("fixture-secondary-key"),
        models: [.videoSubtitle: "fixture-secondary-model"]))
    let adapter = GatedAdapter()
    let service = ProviderGateway(adapters: [adapter], budget: CallBudget(), retry: RetryPolicy(maxRetries: 0))
    let coordinator = ConfigurationCoordinator(store: credentials, gateway: service)
    let engine = TranslationEngine(configurations: coordinator, gateway: service)
    let request = Task { try await engine.translate("Hello", provider: .openAI, feature: .videoSubtitle) }
    await adapter.waitUntilEntered()
    try await coordinator.removeKey(provider: .deepSeek)
    await adapter.release()
    await #expect(throws: AIUtilityError.cancelled) { _ = try await request.value }
    #expect(await coordinator.bindingRevision(provider: .openAI) == 0)
}

@Test func legacySavedPromptIsFullyRedactedBeforeSending() async throws {
    // A prompt written before the save-time check existed (or edited on disk) bypasses savePrompt.
    let legacy = "Style guide by person@example.com. Keys: sk-test-legacyprompt12345 plain-other-test-key plain-current-test-key "
        + "Bearer abcdEFGH1234.ijklMNOP-5678 " + fakeAWSKeyID + ". Translate into {{targetLanguage}}."
    let document: [String: Any] = ["version": 1, "features": ["videoSubtitle": ["prompt": legacy,
        "languages": ["source": "ja", "target": "en"]]]]
    let store = TestLocalStore()
    try store.write(JSONSerialization.data(withJSONObject: document), to: .translationPreferences)
    let credentials = TestCredentialStore()
    try credentials.replace(provider: .openAI, configuration: ProviderConfiguration(key: APIKey("plain-current-test-key"),
        models: [.videoSubtitle: "selected"]))
    try credentials.replace(provider: .anthropic, configuration: ProviderConfiguration(key: APIKey("plain-other-test-key"),
        models: [.videoSubtitle: "other"]))
    let transport = ScriptedTransport([.echoInput])
    let service = gateway(.openAI, transport)
    let engine = TranslationEngine(configurations: ConfigurationCoordinator(store: credentials, gateway: service),
                                   gateway: service, preferences: TranslationPreferences(store: store))
    let text = "Hello plain-other-test-key"
    #expect(try await engine.translate(text, provider: .openAI, feature: .videoSubtitle) == text)
    let requestData = try #require(await transport.requests.first?.httpBody)
    let json = try JSONSerialization.jsonObject(with: requestData)
    let body = try #require(json as? [String: Any])
    let instructions = try #require(body["instructions"] as? String)
    for secret in ["person@example.com", "sk-test-legacy", "plain-other", "plain-current", "abcdEFGH1234", fakeAWSKeyID] {
        #expect(!instructions.contains(secret))
    }
    #expect(instructions.contains("Style guide by <redacted>."))
    #expect(instructions.contains("Translate into English (en)."))
    // Another provider's saved key in the text is now protected as well, then restored locally.
    let input = try #require(body["input"] as? String)
    #expect(!input.contains("plain-other"))
}

@Test func keysTypedRightAfterChineseOrJapaneseTextAreFound() throws {
    // ICU's \b sees no boundary between an ideograph or kana and a Latin letter; the detector must not rely on it.
    let samples = ["我的密钥sk-test-abcdefgh12345678请保密", "キーはsk-test-abcdefgh12345678です",
                   "AWS密钥" + fakeAWSKeyID + "已作废", "令牌" + fakeGitHubToken, "密码password=Test1234abc",
                   "联系person@example.com即可"]
    let key = try APIKey("test-key")
    for sample in samples {
        #expect(TranslationPrompts.containsSensitiveContent(sample))
        let redacted = RedactedText(sample, key: key, policy: PrivacyPolicy())
        #expect(!redacted.text.contains("sk-test") && !redacted.text.contains("person@") && !redacted.text.contains("Test1234"))
        #expect(!redacted.text.contains(fakeAWSKeyID) && !redacted.text.contains(fakeGitHubToken))
        #expect(try redacted.restore(redacted.text) == sample)
    }
}

@Test func promptsThatOnlyMentionCredentialWordsOrOrdinaryIdentifiersAreAccepted() async throws {
    let ordinary = [
        "Translate into {{targetLanguage}}. Keep terms like API key, access token, password, secret key and Bearer token untranslated.",
        "请把下面的内容翻译成{{targetLanguage}}，保留 API key、token、password 等术语不翻译。",
        "APIキーとトークンは翻訳しないでください。Keep the word password: untranslated. Also api_key: keep as is.",
        "Product codes SKU-2024-ABC-001 and XPS-9530-I7-16GB-1TB-OLED, part #A1B2C3, model gpt-4o-mini-2024-07-18.",
        "Keep identifiers such as api_v2_endpoint_reference_12345, token_count_limit_2048, key-management and secret_sauce.",
        "File IMG_20240101_123456789_HDR_final_version.jpg, title Monkey-island-2-lechucks-revenge-special-edition.",
        "Request 550e8400-e29b-41d4-a716-446655440000, see https://www.google.com/search?q=translate+api+key&ie=UTF-8",
        "The bearer of this pass may enter; short commit a6010e3."
    ]
    let store = TestLocalStore()
    let preferences = TranslationPreferences(store: store)
    let key = try APIKey("test-key")
    for prompt in ordinary {
        #expect(!TranslationPrompts.containsSensitiveContent(prompt))
        try await preferences.savePrompt(prompt, for: .discordScreenshot)
        #expect(try await preferences.prompt(for: .discordScreenshot) == prompt)
        // Ordinary text to translate is sent unchanged too.
        #expect(RedactedText(prompt, key: key, policy: PrivacyPolicy()).text == prompt)
    }
}

// MARK: - Placeholders must come back exactly once (review item 12)

@Test func repeatedSecretsGetDistinctPlaceholdersRestoredExactlyOnce() throws {
    let redacted = RedactedText("person@example.com and person@example.com", key: try APIKey("test-key"), policy: PrivacyPolicy())
    let markers = redacted.text.components(separatedBy: " and ")
    try #require(markers.count == 2)
    #expect(markers[0] != markers[1])
    #expect(!redacted.text.contains("person@example.com"))
    #expect(try redacted.restore(markers[1] + " und " + markers[0]) == "person@example.com und person@example.com")
    // A dropped occurrence would silently lose protected content; a copied one would repeat it.
    #expect(throws: AIUtilityError.privacyViolation) { try redacted.restore(markers[0] + " und") }
    #expect(throws: AIUtilityError.privacyViolation) { try redacted.restore(markers[0] + markers[0] + markers[1]) }
    #expect(throws: AIUtilityError.privacyViolation) { try redacted.restore(markers[0] + markers[1] + markers[1]) }
}

@Test func overlappingMatchesBecomeOneRestorablePlaceholder() throws {
    let input = "Authorization: Bearer sk-test-overlap-12345678 then sk-test-overlap-12345678"
    let redacted = RedactedText(input, key: try APIKey("sk-test-overlap-12345678"), policy: PrivacyPolicy())
    #expect(!redacted.text.contains("sk-test-overlap"))
    #expect(!redacted.text.contains("Bearer"))
    #expect(try redacted.restore(redacted.text) == input)
}

@Test func translationWithDuplicatedPlaceholderFailsClosed() async throws {
    let key = try APIKey("sk-test-private-12345678")
    let store = TestCredentialStore()
    try store.replace(provider: .openAI, configuration: ProviderConfiguration(key: key, models: [.videoSubtitle: "selected"]))
    // The model output repeats every placeholder it was given; restoring would duplicate the secret, so it is rejected.
    let transport = DuplicatingTransport()
    let service = ProviderGateway(adapters: [OfficialAPIAdapter(provider: .openAI, transport: transport)], budget: CallBudget(),
                                  retry: RetryPolicy(maxRetries: 0))
    let engine = TranslationEngine(configurations: ConfigurationCoordinator(store: store, gateway: service), gateway: service)
    await #expect(throws: AIUtilityError.privacyViolation) {
        try await engine.translate("Mail person@example.com", targetLanguage: "简体中文", provider: .openAI, feature: .videoSubtitle)
    }
    #expect(await transport.requests == 1)
}

/// Answers with the request input twice, as a model that copies placeholders would.
private actor DuplicatingTransport: HTTPTransport {
    private(set) var requests = 0
    func send(_ request: URLRequest) async throws -> HTTPResponse {
        requests += 1
        let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
        let input = body?["input"] as? String ?? ""
        let response: [String: Any] = ["status": "completed",
            "output": [["type": "message", "content": [["type": "output_text", "text": input + " " + input]]]]]
        return HTTPResponse(status: 200, body: try JSONSerialization.data(withJSONObject: response))
    }
}

// MARK: - Prompt editor state: no late write-back across features (review item 5)

// Mutating editor calls stay outside #expect/#require, whose expansion may pass the receiver as an immutable value.
@Test func promptEditorDropsLateLoadsAndKeepsDraftsPerFeature() throws {
    var editor = TranslationPromptEditor()
    // Screenshot → subtitle → screenshot before the first load returns: only the newest screenshot load applies.
    let started = [editor.beginLoad(.discordScreenshot), editor.beginLoad(.videoSubtitle), editor.beginLoad(.discordScreenshot)]
    let firstScreenshot = try #require(started[0])
    let subtitle = try #require(started[1])
    let secondScreenshot = try #require(started[2])
    var applied = editor.finish(subtitle, value: "subtitle saved")
    #expect(applied)
    applied = editor.finish(firstScreenshot, value: "stale screenshot")
    #expect(!applied)
    #expect(!editor.isLoaded(.discordScreenshot))
    applied = editor.finish(secondScreenshot, value: "screenshot saved")
    #expect(applied)
    #expect(editor.text(for: .discordScreenshot) == "screenshot saved")
    #expect(editor.text(for: .videoSubtitle) == "subtitle saved")
    applied = editor.finish(firstScreenshot, value: "stale screenshot")
    #expect(!applied)
    #expect(editor.text(for: .discordScreenshot) == "screenshot saved")

    // An unsaved draft survives switching away and back; returning does not reload over it.
    editor.edit("screenshot draft", for: .discordScreenshot)
    let reload = editor.beginLoad(.discordScreenshot)
    #expect(reload == nil)
    #expect(editor.text(for: .discordScreenshot) == "screenshot draft")
    #expect(editor.featuresWithUnsavedChanges == [.discordScreenshot])
    #expect(editor.canSave(.discordScreenshot))
    #expect(!editor.canSave(.videoSubtitle))
}

@Test func promptEditorLocksDuringSaveAndRestoreAndAppliesResultsToTheirOwnFeature() throws {
    var editor = TranslationPromptEditor()
    for feature in TranslationFeature.allCases {
        let started = editor.beginLoad(feature)
        let ticket = try #require(started)
        editor.finish(ticket, value: "saved \(feature.rawValue)")
    }
    editor.edit("screenshot draft", for: .discordScreenshot)
    editor.edit("subtitle draft", for: .videoSubtitle)

    // Restore default for subtitles: the picker is locked and the editor ignores input until it finishes.
    let startedRestore = editor.beginRestore(.videoSubtitle)
    let restore = try #require(startedRestore)
    #expect(editor.isWriting)
    let secondRestore = editor.beginRestore(.videoSubtitle)
    #expect(secondRestore == nil)
    let saveDuringRestore = editor.beginSave(.videoSubtitle)
    #expect(saveDuringRestore?.text == nil)
    editor.edit("typed while restoring", for: .videoSubtitle)
    #expect(editor.text(for: .videoSubtitle) == "subtitle draft")
    var applied = editor.finish(restore, value: "default subtitle")
    #expect(applied)
    #expect(!editor.isWriting)
    #expect(editor.text(for: .videoSubtitle) == "default subtitle")
    #expect(!editor.hasUnsavedChanges(.videoSubtitle))
    // The other feature's unsaved draft was not touched by the subtitle restore.
    #expect(editor.text(for: .discordScreenshot) == "screenshot draft")
    #expect(editor.hasUnsavedChanges(.discordScreenshot))

    // Save: the exact draft is what is persisted; a duplicate or late result is ignored.
    let startedSave = editor.beginSave(.discordScreenshot)
    let pending = try #require(startedSave)
    #expect(pending.text == "screenshot draft")
    #expect(pending.ticket.feature == .discordScreenshot)
    let secondSave = editor.beginSave(.discordScreenshot)
    #expect(secondSave?.text == nil)
    applied = editor.finish(pending.ticket, value: pending.text)
    #expect(applied)
    #expect(!editor.hasUnsavedChanges(.discordScreenshot))
    applied = editor.finish(pending.ticket, value: "late duplicate")
    #expect(!applied)
    applied = editor.fail(restore)
    #expect(!applied)
    #expect(editor.text(for: .discordScreenshot) == "screenshot draft")

    // A refused save (e.g. a credential in the prompt) keeps the draft and leaves it unsaved.
    editor.edit("sk-test-abcdefgh12345678", for: .discordScreenshot)
    let startedRefused = editor.beginSave(.discordScreenshot)
    let refused = try #require(startedRefused)
    applied = editor.fail(refused.ticket)
    #expect(applied)
    #expect(editor.text(for: .discordScreenshot) == "sk-test-abcdefgh12345678")
    #expect(editor.hasUnsavedChanges(.discordScreenshot))
    #expect(!editor.isWriting)
}

// Review 2026-12-09 (follow-up on 043294a): a saved key that cannot be read now is not skipped.
@Test func unreadableKeyOfAnotherProviderStopsSavingAndSendingUntilReadable() async throws {
    let credentials = TestCredentialStore()
    try credentials.replace(provider: .openAI, configuration: ProviderConfiguration(key: APIKey("plain-current-test-key"),
        models: [.videoSubtitle: "selected"]))
    try credentials.replace(provider: .deepSeek, configuration: ProviderConfiguration(key: APIKey("plain-other-test-key"),
        models: [.videoSubtitle: "other"]))
    let transport = ScriptedTransport([.echoInput])
    let service = gateway(.openAI, transport)
    let store = TestLocalStore()
    let engine = TranslationEngine(configurations: ConfigurationCoordinator(store: credentials, gateway: service),
                                   gateway: service, preferences: TranslationPreferences(store: store))
    try await engine.savePrompt("kept prompt", for: .videoSubtitle)
    let bytes = try store.read(.translationPreferences)
    credentials.failReads([.deepSeek])
    // The draft could hold the key that cannot be read: it is neither saved nor sent.
    await #expect(throws: AIUtilityError.storageFailure) { try await engine.savePrompt("new prompt", for: .videoSubtitle) }
    #expect(try store.read(.translationPreferences) == bytes)
    await #expect(throws: AIUtilityError.storageFailure) {
        _ = try await engine.translate("Hello", provider: .openAI, feature: .videoSubtitle)
    }
    #expect(await transport.requests.isEmpty)
    // A provider with nothing saved is still skipped as before; once the key can be read again everything works.
    credentials.failReads([])
    try await engine.savePrompt("new prompt", for: .videoSubtitle)
    #expect(try await TranslationPreferences(store: store).prompt(for: .videoSubtitle) == "new prompt")
    #expect(try await engine.translate("Hello", provider: .openAI, feature: .videoSubtitle) == "Hello")
    #expect(await transport.requests.count == 1)
}
