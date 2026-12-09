import Foundation
import Testing
@testable import AIUtilityCapturePoC

// P01–P04 and P06 of the 4b04a11 review, on the portable rules the iOS probes use. How often each ordering happens
// with the real Speech and AVKit frameworks on a device is unverified.

// MARK: - P02: final callback during an append

/// Stands in for SFSpeechAudioBufferRecognitionRequest: records every packet appended to it.
private final class RecordingRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var received: [Int] = []
    /// Runs on the delivery queue inside the append, like a Speech result handler called during append.
    var onAppend: (@Sendable (Int) -> Void)?
    func append(_ packet: Int) {
        lock.lock(); received.append(packet); lock.unlock()
        onAppend?(packet)
    }
    var packets: [Int] { lock.lock(); defer { lock.unlock() }; return received }
}

private typealias Delivery = SealableAudioDelivery<RecordingRequest, Int, Int>

private func makeDelivery() -> Delivery {
    Delivery(label: "test.speech-delivery", formatsMatch: ==) { request, packet in request.append(packet) }
}

private func packet(_ index: Int) -> InspectedAudioPacket<Int, Int> {
    InspectedAudioPacket(format: 1, byteCount: 4, presentationTime: Double(index) * 0.02, duration: 0.02,
                         makePayload: { index })
}

private func eventually(_ condition: () -> Bool) async throws {
    for _ in 0..<2_000 {
        if condition() { return }
        try await Task.sleep(nanoseconds: 1_000_000)
    }
    Issue.record("condition not reached")
    throw CancellationError()
}

@Test(.timeLimit(.minutes(1)))
func finalCallbackDuringAppendKeepsLaterPacketsForTheNextRequestOnly() async throws {
    let delivery = makeDelivery()
    let capture = delivery.attachCapture()
    _ = try #require(delivery.install(RecordingRequest()))
    // Queue five packets while nothing is delivered, so the old request could take all of them.
    #expect(delivery.beginRollover())
    for index in 1...5 { delivery.append(capture: capture) { packet(index) } }
    #expect(delivery.snapshot().queuedPackets == 5)
    let old = RecordingRequest()
    let oldToken = UUID()
    // Speech delivers the final result while packet 2 is being appended, with the delivery lock held.
    old.onAppend = { index in if index == 2 { delivery.sealFromCallback(requestToken: oldToken) } }
    #expect(delivery.install(old, token: oldToken) == oldToken)
    try await eventually { delivery.snapshot().phase == .buffering }
    #expect(old.packets == [1, 2])
    #expect(delivery.snapshot().queuedPackets == 3)
    // The next request receives every later packet exactly once.
    let next = RecordingRequest()
    _ = try #require(delivery.install(next))
    try await eventually { next.packets.count >= 3 }
    delivery.append(capture: capture) { packet(6) }
    try await eventually { next.packets.count >= 4 }
    #expect(next.packets == [3, 4, 5, 6])
    #expect(old.packets == [1, 2])
    delivery.stop()
}

@Test(.timeLimit(.minutes(1)))
func staleEndMarkDoesNotEndTheNewerRequest() async throws {
    let delivery = makeDelivery()
    let capture = delivery.attachCapture()
    let oldToken = try #require(delivery.install(RecordingRequest()))
    #expect(delivery.beginRollover())
    for index in 1...3 { delivery.append(capture: capture) { packet(index) } }
    let next = RecordingRequest()
    _ = try #require(delivery.install(next))
    // A late final result of the old request arrives after the new one is installed.
    delivery.sealFromCallback(requestToken: oldToken)
    delivery.append(capture: capture) { packet(4) }
    try await eventually { next.packets.count >= 4 }
    #expect(next.packets == [1, 2, 3, 4])
    #expect(delivery.snapshot().phase == .live)
    delivery.stop()
}

@Test(.timeLimit(.minutes(1)))
func lateOlderCallbackDoesNotCancelTheCurrentRequestsEndMark() async throws {
    let delivery = makeDelivery()
    let capture = delivery.attachCapture()
    let olderToken = try #require(delivery.install(RecordingRequest()))
    #expect(delivery.beginRollover())
    for index in 1...4 { delivery.append(capture: capture) { packet(index) } }
    let current = RecordingRequest()
    let currentToken = UUID()
    // The current request's final result arrives during packet 2, immediately followed by a late callback of the
    // older request: the older mark must not replace the current one.
    current.onAppend = { index in
        guard index == 2 else { return }
        delivery.sealFromCallback(requestToken: currentToken)
        delivery.sealFromCallback(requestToken: olderToken)
    }
    #expect(delivery.install(current, token: currentToken) == currentToken)
    try await eventually { delivery.snapshot().phase == .buffering }
    #expect(current.packets == [1, 2])
    #expect(delivery.snapshot().queuedPackets == 2)
    delivery.stop()
}

// MARK: - P01: rollover outcome per request

@Test func failureDuringRolloverIsAnInterruptionNotAFinalResult() {
    var ledger = SpeechRequestLedger()
    ledger.record(text: "hello wor", isFinal: false, failed: false)
    ledger.requestEnd()
    ledger.record(text: nil, isFinal: false, failed: true)
    #expect(ledger.ending(taskCompleted: true, deadlinePassed: false) == .interrupted(unconfirmed: "hello wor"))
    #expect(ledger.finalText == nil)
}

@Test func partialOnlyEndingWaitsForTheDeadlineAndStaysPartial() {
    var ledger = SpeechRequestLedger()
    ledger.record(text: "partial text", isFinal: false, failed: false)
    ledger.requestEnd()
    // The task completed, but its final result may still be on its way: no decision yet.
    #expect(ledger.ending(taskCompleted: true, deadlinePassed: false) == nil)
    #expect(ledger.ending(taskCompleted: true, deadlinePassed: true) == .interrupted(unconfirmed: "partial text"))
    // No completion and no callback at all by the deadline: the old request is not confirmed ended.
    #expect(ledger.ending(taskCompleted: false, deadlinePassed: true) == .unconfirmed)
}

@Test func finalResultArrivingAfterTaskCompletionIsStillFinal() {
    var ledger = SpeechRequestLedger()
    ledger.record(text: "good morn", isFinal: false, failed: false)
    ledger.requestEnd()
    #expect(ledger.ending(taskCompleted: true, deadlinePassed: false) == nil)
    ledger.record(text: "good morning", isFinal: true, failed: false)
    #expect(ledger.ending(taskCompleted: true, deadlinePassed: false) == .final)
    #expect(ledger.finalText == "good morning")
    // A reordered partial or a later error cannot replace the final result.
    let recordResult1 = ledger.record(text: "good", isFinal: false, failed: true)
    #expect(!recordResult1)
    #expect(ledger.ending(taskCompleted: true, deadlinePassed: true) == .final)
}

@Test func silentRolloverFailureHasNoUnconfirmedText() {
    var ledger = SpeechRequestLedger()
    ledger.requestEnd()
    ledger.record(text: nil, isFinal: false, failed: true)
    #expect(ledger.ending(taskCompleted: true, deadlinePassed: false) == .interrupted(unconfirmed: nil))
}

@Test func noDecisionWithoutAnEndRequestUnlessTheRequestEndedItself() {
    var ledger = SpeechRequestLedger()
    ledger.record(text: "live", isFinal: false, failed: false)
    #expect(ledger.ending(taskCompleted: true, deadlinePassed: true) == nil)
}

// MARK: - P03: captions are scoped to one session

@Test func newSessionWithoutAudioNeverShowsThePreviousSessionsText() {
    var caption = SessionScopedText<Int>(placeholder: "等待系统音频")
    caption.begin(1)
    let showResult2 = caption.show("session A text", for: 1)
    #expect(showResult2)
    #expect(caption.text == "session A text")
    caption.end()
    #expect(caption.text == "等待系统音频")
    caption.begin(2) // B starts and receives no audio.
    #expect(caption.text == "等待系统音频")
    // A late update from A is ignored.
    let showResult3 = caption.show("late A text", for: 1)
    #expect(!showResult3)
    #expect(caption.text == "等待系统音频")
    let showResult4 = caption.show("session B text", for: 2)
    #expect(showResult4)
    #expect(caption.text == "session B text")
}

// MARK: - P04: PiP stop waits for the system

private final class ControllerToken {}

@Test func delayedStopIsConfirmedOnlyByTheSystem() {
    let controller = ControllerToken()
    let id = ObjectIdentifier(controller)
    var ledger = PictureInPictureLedger()
    ledger.attach(id)
    let requestStartResult5 = ledger.requestStart(id)
    #expect(requestStartResult5)
    #expect(ledger.didStart(id) == .waiting)
    #expect(ledger.requestStop(id, systemActive: true) == .callStop)
    ledger.stopCalled()
    #expect(ledger.observe(id, systemActive: true) == .waiting) // Still active: not released.
    let requestStartResult6 = ledger.requestStart(id)
    #expect(!requestStartResult6) // A start cannot interrupt the stop.
    #expect(ledger.didStop(id) == .stopped)
    withExtendedLifetime(controller) {}
}

@Test func stopWhileStartIsPendingWaitsAndStopsAgainWhenItStarts() {
    let controller = ControllerToken()
    let id = ObjectIdentifier(controller)
    var ledger = PictureInPictureLedger()
    ledger.attach(id)
    let requestStartResult7 = ledger.requestStart(id)
    #expect(requestStartResult7)
    #expect(ledger.requestStop(id, systemActive: false) == .waiting)
    ledger.stopCalled()
    // Inactive while the start is pending is not a confirmation.
    #expect(ledger.observe(id, systemActive: false) == .waiting)
    // The start completes after the stop request: stop must be called once more.
    #expect(ledger.didStart(id) == .callStop)
    ledger.stopCalled()
    #expect(ledger.observe(id, systemActive: true) == .waiting)
    #expect(ledger.observe(id, systemActive: false) == .stopped)
    withExtendedLifetime(controller) {}
}

@Test func pendingStartWithoutAnyCallbackIsAcceptedAsInactiveOnlyOnARetry() {
    let controller = ControllerToken()
    let id = ObjectIdentifier(controller)
    var ledger = PictureInPictureLedger()
    ledger.attach(id)
    let requestStartResult8 = ledger.requestStart(id)
    #expect(requestStartResult8)
    #expect(ledger.requestStop(id, systemActive: false) == .waiting)
    #expect(ledger.observe(id, systemActive: false) == .waiting)
    ledger.stopDidTimeOut() // First stop: visible failure, controller kept.
    #expect(ledger.requestStop(id, systemActive: false) == .waiting)
    #expect(ledger.observe(id, systemActive: false) == .stopped)
    withExtendedLifetime(controller) {}
}

@Test func userClosingPictureInPictureIsRecordedWithoutAStopRequest() {
    let controller = ControllerToken()
    let id = ObjectIdentifier(controller)
    var ledger = PictureInPictureLedger()
    ledger.attach(id)
    let requestStartResult9 = ledger.requestStart(id)
    #expect(requestStartResult9)
    _ = ledger.didStart(id)
    #expect(!ledger.isStopped)
    #expect(ledger.didStop(id) == .stopped)
    #expect(!ledger.stopRequested)
    #expect(ledger.isStopped)
    #expect(ledger.requestStop(id, systemActive: false) == .stopped) // Nothing left to wait for.
    withExtendedLifetime(controller) {}
}

@Test func oldControllerLateCallbacksDoNotChangeTheNewOne() {
    let old = ControllerToken(), new = ControllerToken()
    var ledger = PictureInPictureLedger()
    ledger.attach(ObjectIdentifier(old))
    ledger.detach()
    ledger.attach(ObjectIdentifier(new))
    let requestStartResult10 = ledger.requestStart(ObjectIdentifier(new))
    #expect(requestStartResult10)
    _ = ledger.didStart(ObjectIdentifier(new))
    #expect(ledger.didStop(ObjectIdentifier(old)) == nil)
    #expect(ledger.didStart(ObjectIdentifier(old)) == nil)
    #expect(ledger.failedToStart(ObjectIdentifier(old)) == nil)
    #expect(ledger.active)
    #expect(ledger.requestStop(ObjectIdentifier(new), systemActive: true) == .callStop)
    withExtendedLifetime((old, new)) {}
}

// MARK: - P06: release failure stays visible

@Test(.timeLimit(.minutes(1))) @MainActor
func failedReleaseNoticeNamesResourcesUntilARetrySucceeds() async throws {
    let lifecycle = ProbeLifecycle()
    let session = try #require(lifecycle.begin())
    #expect(!CaptureSessionStatus(lifecycle: lifecycle, unreleased: []).canStart)
    lifecycle.didStart(session)
    let failed = await lifecycle.stop { false }
    #expect(!failed)
    let status = CaptureSessionStatus(lifecycle: lifecycle, unreleased: [.speech, .capture])
    #expect(status.phase == .releaseFailed)
    #expect(!status.canStart)
    #expect(status.unreleased == [.capture, .speech]) // Fixed order.
    let notice = try #require(status.releaseNotice)
    #expect(notice.contains("屏幕音频采集") && notice.contains("本地语音识别"))
    #expect(notice.contains("再次点击停止"))
    #expect(!notice.contains("超时"))
    let retried = await lifecycle.stop { true }
    #expect(retried)
    let cleared = CaptureSessionStatus(lifecycle: lifecycle, unreleased: [])
    #expect(cleared.releaseNotice == nil)
    #expect(cleared.canStart)
    // Outside a failed release, leftover resource names are never shown.
    #expect(CaptureSessionStatus(phase: .running, unreleased: [.capture], releaseOverdue: true).unreleased.isEmpty)
    #expect(CaptureSessionStatus().releaseNotice == nil)
}
