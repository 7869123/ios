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

// MARK: - Late system confirmation after a failed stop

/// Composes ProbeLifecycle and CaptureStopLedger the way ScreenAudioProbe does: `release()` mirrors its release
/// (stopCapture only when the ledger still owes it) and `systemStopped` mirrors its terminate for
/// stream(_:didStopWithError:). `stopCaptureFails` stands in for stopCapture() throwing.
@MainActor private final class CaptureModel {
    let lifecycle = ProbeLifecycle()
    private(set) var ledger = CaptureStopLedger()
    private var streams: [StreamToken] = [] // Keeps every stream identity alive and distinct.
    var stopCaptureFails = false
    /// Suspends the next stopCapture call while it is in flight.
    var pauseDuringStopCall: Pause?
    private(set) var releases = 0
    private(set) var stopCalls = 0

    /// A new session whose stream started.
    func start() -> (session: UInt64, stream: ObjectIdentifier)? {
        guard let session = lifecycle.begin() else { return nil }
        let token = StreamToken()
        streams.append(token)
        let stream = ObjectIdentifier(token)
        ledger.attach(stream: stream, session: session)
        ledger.didStart(stream: stream, session: session)
        lifecycle.didStart(session)
        return (session, stream)
    }
    func release() async -> Bool {
        releases += 1
        if ledger.needsStopCall {
            stopCalls += 1
            if let pause = pauseDuringStopCall {
                pauseDuringStopCall = nil
                await pause.wait()
            }
            if stopCaptureFails, !ledger.releasedDespiteStopError { return false }
        }
        ledger.detach()
        return true
    }
    func userStop() async -> Bool {
        await lifecycle.stop { [self] in await release() }
    }
    /// True when this confirmation finished a failed release.
    func systemStopped(_ stream: ObjectIdentifier, session: UInt64) async -> Bool {
        let confirmed = ledger.systemDidStop(stream: stream, session: session)
        return await lifecycle.finishFailedRelease(session, systemConfirmed: confirmed) { [self] in await release() }
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor
func lateConfirmationAfterFailedStopFinishesCaptureAndSessionOnce() async throws {
    let capture = CaptureModel()
    let owner = ProbeLifecycle() // PoCSession's lifecycle: its release succeeds only once capture is stopped.
    let ownerSession = try #require(owner.begin())
    owner.didStart(ownerSession)
    let current = try #require(capture.start())
    capture.stopCaptureFails = true
    var ownerReleases = 0
    // The user stops; stopCapture throws before the system confirms, so both stay releaseFailed.
    let stopped = await owner.stop {
        ownerReleases += 1
        _ = await capture.userStop()
        return capture.lifecycle.phase == .idle
    }
    #expect(!stopped)
    #expect(capture.lifecycle.phase == .releaseFailed)
    #expect(owner.phase == .releaseFailed)
    #expect(capture.releases == 1)
    #expect(capture.stopCalls == 1)
    // The confirmation for this session's stream arrives late: capture finishes once, without stopCapture.
    let finished = await capture.systemStopped(current.stream, session: current.session)
    #expect(finished)
    #expect(capture.lifecycle.phase == .idle)
    #expect(capture.releases == 2)
    #expect(capture.stopCalls == 1)
    // The termination callback then finishes the owner's release without releasing capture again.
    let ownerFinished = await owner.stop(expected: ownerSession) {
        ownerReleases += 1
        return capture.lifecycle.phase == .idle
    }
    #expect(ownerFinished)
    #expect(owner.phase == .idle)
    #expect(ownerReleases == 2)
    // A repeated confirmation changes nothing, and both can start again.
    let repeated = await capture.systemStopped(current.stream, session: current.session)
    #expect(!repeated)
    #expect(capture.releases == 2)
    #expect(capture.lifecycle.begin() != nil)
    #expect(owner.begin() != nil)
}

@Test(.timeLimit(.minutes(1))) @MainActor
func olderSessionConfirmationDoesNotFinishCurrentFailedRelease() async throws {
    let capture = CaptureModel()
    let old = try #require(capture.start())
    let oldStopped = await capture.userStop()
    #expect(oldStopped)
    let current = try #require(capture.start())
    // An older stream's confirmation while the newer stream runs does not touch it.
    let whileRunning = await capture.systemStopped(old.stream, session: old.session)
    #expect(!whileRunning)
    #expect(capture.lifecycle.phase == .running)
    #expect(capture.ledger.needsStopCall)
    capture.stopCaptureFails = true
    let failed = await capture.userStop()
    #expect(!failed)
    #expect(capture.releases == 2)
    // Older stream, older session, or the two mixed: the failed release stays failed and nothing is released.
    for (stream, session) in [(old.stream, old.session), (current.stream, old.session), (old.stream, current.session)] {
        let finished = await capture.systemStopped(stream, session: session)
        #expect(!finished)
    }
    #expect(capture.lifecycle.phase == .releaseFailed)
    #expect(capture.releases == 2)
    #expect(capture.ledger.needsStopCall)
    #expect(capture.lifecycle.begin() == nil)
    // The current stream's own confirmation still finishes it.
    let finished = await capture.systemStopped(current.stream, session: current.session)
    #expect(finished)
    #expect(capture.lifecycle.phase == .idle)
    #expect(capture.releases == 3)
}

@Test(.timeLimit(.minutes(1))) @MainActor
func confirmationOutsideFailedReleaseDoesNotRepeatRelease() async throws {
    let capture = CaptureModel()
    // Running: only recorded here; the existing termination path stops it, and stopCapture is skipped.
    let first = try #require(capture.start())
    let whileRunning = await capture.systemStopped(first.stream, session: first.session)
    #expect(!whileRunning)
    #expect(capture.releases == 0)
    #expect(capture.lifecycle.phase == .running)
    let firstStopped = await capture.userStop()
    #expect(firstStopped)
    #expect(capture.releases == 1)
    #expect(capture.stopCalls == 0)
    // Stopping: the confirmation arrives while stopCapture is in flight and that call then throws.
    let second = try #require(capture.start())
    capture.stopCaptureFails = true
    let pause = Pause()
    capture.pauseDuringStopCall = pause
    let stopping = Task { @MainActor in await capture.userStop() }
    try await waitUntil { pause.isWaiting }
    #expect(capture.lifecycle.phase == .stopping)
    let whileStopping = await capture.systemStopped(second.stream, session: second.session)
    #expect(!whileStopping)
    #expect(capture.releases == 2)
    pause.resume()
    let secondStopped = await stopping.value
    #expect(secondStopped) // The in-flight release counts the confirmation; no second release.
    #expect(capture.releases == 2)
    #expect(capture.stopCalls == 1)
    #expect(capture.lifecycle.phase == .idle)
    // Idle: the ledger was detached, so a repeated confirmation is ignored.
    let afterIdle = await capture.systemStopped(second.stream, session: second.session)
    #expect(!afterIdle)
    #expect(capture.releases == 2)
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
