import Foundation
import Testing
import AIUtilityCore
@testable import AIUtilityCapturePoC

// Orderings from the 0417536 review: a stale start must not take over a newer translation session, a system
// termination must not be lost to a late start or the stop state, and an older stream must not feed speech.

private actor TranslationLog {
    private(set) var calls: [String] = []
    func translate(_ text: String) -> String { calls.append(text); return "译:" + text }
}

@MainActor private final class Pause {
    private var continuation: CheckedContinuation<Void, Never>?
    var isWaiting: Bool { continuation != nil }
    func wait() async { await withCheckedContinuation { continuation = $0 } }
    func resume() { continuation?.resume(); continuation = nil }
}

/// Which session the owner (PoCSession's lifecycle) currently accepts.
@MainActor private final class Owner { var current = "A" }
@MainActor private final class Flag { var value = false }

@MainActor private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
    for _ in 0..<2_000 {
        if condition() { return }
        try await Task.sleep(nanoseconds: 1_000_000)
    }
    Issue.record("condition not reached")
    throw CancellationError()
}

private func transcript(_ text: String) -> SpeechTranscript {
    SpeechTranscript(utteranceID: UUID(), sequence: 1, text: text, isFinal: true, timestamp: 1)
}

/// The first translation (or failure, as nil) for `handle` on `events`.
private func firstTranslation(_ events: AsyncStream<SubtitleEvent>, handle: UUID) async -> String? {
    for await event in events {
        if case .translated(let session, _, let text, _, _) = event, session == handle { return text }
        if case .failed(let session, _, _) = event, session == handle { return nil }
    }
    return nil
}

@Test(.timeLimit(.minutes(1))) @MainActor
func staleOpeningResumedBeforeStartCannotTakeOverNewerSession() async throws {
    let log = TranslationLog()
    let pipeline = SubtitleTranslationSession { text, _, _ in await log.translate(text) }
    let gate = TranslationPipelineGate(pipeline: pipeline)
    let owner = Owner()
    let pause = Pause()
    gate.afterSubscribe = { await pause.wait() }
    let a = Task { @MainActor in
        try await gate.open(provider: .openAI, languages: TranslationLanguages()) { owner.current == "A" }
    }
    try await waitUntil { pause.isWaiting }
    gate.afterSubscribe = nil
    owner.current = "B" // A was stopped and B began while A was suspended before pipeline.start().
    let b = Task { @MainActor in
        try await gate.open(provider: .openAI, languages: TranslationLanguages()) { owner.current == "B" }
    }
    await Task.yield()
    pause.resume() // A resumes late: it must not start the pipeline over B.
    await #expect(throws: CancellationError.self) { try await a.value }
    let opened = try await b.value
    try await pipeline.ingest(transcript("B-1"), session: opened.handle)
    #expect(await firstTranslation(opened.events, handle: opened.handle) == "译:B-1")
    #expect(await log.calls == ["B-1"])
    await gate.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor
func staleOpeningResumedAfterStartCannotStopNewerSession() async throws {
    let log = TranslationLog()
    let pipeline = SubtitleTranslationSession { text, _, _ in await log.translate(text) }
    let gate = TranslationPipelineGate(pipeline: pipeline)
    let owner = Owner()
    let pause = Pause()
    gate.afterStart = { await pause.wait() }
    let a = Task { @MainActor in
        try await gate.open(provider: .openAI, languages: TranslationLanguages()) { owner.current == "A" }
    }
    try await waitUntil { pause.isWaiting }
    gate.afterStart = nil
    owner.current = "B" // A holds its handle; B begins before A's caller resumes.
    let b = Task { @MainActor in
        try await gate.open(provider: .openAI, languages: TranslationLanguages()) { owner.current == "B" }
    }
    await Task.yield()
    pause.resume() // A resumes late with its old handle; the gate never stops the pipeline on A's behalf.
    let stale = try await a.value
    let opened = try await b.value
    #expect(stale.handle != opened.handle)
    try await pipeline.ingest(transcript("A-late"), session: stale.handle)
    try await pipeline.ingest(transcript("B-1"), session: opened.handle)
    #expect(await firstTranslation(opened.events, handle: opened.handle) == "译:B-1")
    #expect(await log.calls == ["B-1"])
    await gate.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor
func closeWaitsForOpeningInFlightBeforeStopping() async throws {
    let log = TranslationLog()
    let pipeline = SubtitleTranslationSession { text, _, _ in await log.translate(text) }
    let gate = TranslationPipelineGate(pipeline: pipeline)
    let owner = Owner()
    let pause = Pause()
    gate.afterStart = { await pause.wait() }
    let a = Task { @MainActor in
        try await gate.open(provider: .openAI, languages: TranslationLanguages()) { owner.current == "A" }
    }
    try await waitUntil { pause.isWaiting }
    gate.afterStart = nil
    owner.current = "none" // The user stopped A; its release closes the pipeline.
    let closed = Flag()
    let close = Task { @MainActor in await gate.close(); closed.value = true }
    await Task.yield()
    #expect(!closed.value)
    pause.resume()
    let stale = try await a.value
    await close.value
    #expect(closed.value)
    // The handle A received was stopped by the release, after the opening finished.
    try await pipeline.ingest(transcript("A-late"), session: stale.handle)
    #expect(await pipeline.metrics().pending == 0)
    owner.current = "B"
    let opened = try await gate.open(provider: .openAI, languages: TranslationLanguages()) { owner.current == "B" }
    try await pipeline.ingest(transcript("B-1"), session: opened.handle)
    #expect(await firstTranslation(opened.events, handle: opened.handle) == "译:B-1")
    #expect(await log.calls == ["B-1"])
    await gate.close()
}

// MARK: - Capture stop ownership

private final class StreamToken {}

@Test func systemConfirmationBeforeStopCallSkipsIt() {
    let stream = StreamToken()
    var ledger = CaptureStopLedger()
    ledger.attach(stream: ObjectIdentifier(stream), session: 1)
    ledger.didStart(stream: ObjectIdentifier(stream), session: 1)
    let recorded = ledger.systemDidStop(stream: ObjectIdentifier(stream), session: 1)
    #expect(recorded)
    #expect(!ledger.needsStopCall)
    withExtendedLifetime(stream) {}
}

@Test func systemConfirmationDuringStopCallCompletesReleaseWithoutRetry() {
    let stream = StreamToken()
    var ledger = CaptureStopLedger()
    ledger.attach(stream: ObjectIdentifier(stream), session: 1)
    ledger.didStart(stream: ObjectIdentifier(stream), session: 1)
    #expect(ledger.needsStopCall) // stopCapture is issued...
    // ...the confirmation arrives...
    let recorded = ledger.systemDidStop(stream: ObjectIdentifier(stream), session: 1)
    #expect(recorded)
    #expect(ledger.releasedDespiteStopError) // ...so its error still counts as released.
    #expect(!ledger.needsStopCall)
    withExtendedLifetime(stream) {}
}

@Test func stopErrorWithoutConfirmationStaysUnreleased() {
    let stream = StreamToken()
    var ledger = CaptureStopLedger()
    ledger.attach(stream: ObjectIdentifier(stream), session: 1)
    ledger.didStart(stream: ObjectIdentifier(stream), session: 1)
    #expect(!ledger.releasedDespiteStopError)
    #expect(ledger.needsStopCall) // An explicit stop retry calls it again.
    withExtendedLifetime(stream) {}
}

@Test func lateStartAfterUserCancelNeedsExactlyOneStopCall() {
    let stream = StreamToken()
    var ledger = CaptureStopLedger()
    ledger.attach(stream: ObjectIdentifier(stream), session: 1)
    #expect(!ledger.needsStopCall) // The user cancelled while startCapture was pending.
    ledger.didStart(stream: ObjectIdentifier(stream), session: 1) // The start then succeeded; no system confirmation.
    #expect(ledger.needsStopCall)
    ledger.detach() // One successful stopCapture releases it.
    #expect(!ledger.needsStopCall)
    withExtendedLifetime(stream) {}
}

@Test func lateStartResultDoesNotHideEarlierSystemTermination() {
    let stream = StreamToken()
    var ledger = CaptureStopLedger()
    ledger.attach(stream: ObjectIdentifier(stream), session: 1)
    let recorded = ledger.systemDidStop(stream: ObjectIdentifier(stream), session: 1)
    #expect(recorded)
    ledger.didStart(stream: ObjectIdentifier(stream), session: 1)
    #expect(!ledger.needsStopCall)
    withExtendedLifetime(stream) {}
}

@Test func oldStreamNotificationDoesNotReleaseNewStream() {
    let old = StreamToken(), new = StreamToken()
    var ledger = CaptureStopLedger()
    ledger.attach(stream: ObjectIdentifier(old), session: 1)
    ledger.didStart(stream: ObjectIdentifier(old), session: 1)
    ledger.detach()
    ledger.attach(stream: ObjectIdentifier(new), session: 2)
    ledger.didStart(stream: ObjectIdentifier(new), session: 2)
    let oldRecorded = ledger.systemDidStop(stream: ObjectIdentifier(old), session: 1)
    #expect(!oldRecorded)
    // Same object, older session.
    let staleSessionRecorded = ledger.systemDidStop(stream: ObjectIdentifier(new), session: 1)
    #expect(!staleSessionRecorded)
    #expect(ledger.needsStopCall)
    #expect(!ledger.releasedDespiteStopError)
    withExtendedLifetime((old, new)) {}
}

// MARK: - Speech input generation

@Test func olderCaptureGenerationIsRejectedAndCannotDetachTheCurrentOne() {
    var gate = CaptureGenerationGate()
    let old = gate.attach()
    let current = gate.attach()
    #expect(!gate.accepts(old))
    #expect(gate.accepts(current))
    gate.detach(old)
    #expect(gate.accepts(current))
    gate.detach(current)
    #expect(!gate.accepts(current))
    #expect(!gate.accepts(old))
}
