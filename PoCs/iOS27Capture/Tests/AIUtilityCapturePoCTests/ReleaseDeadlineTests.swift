import Foundation
import Testing
@testable import AIUtilityCapturePoC

// P05/P06 of the 4b04a11 review: releases waiting on system calls end in a visible, retryable failed state at a
// deadline instead of hanging, keep ownership of what they wait on, and apply a late result. Device timing unverified.

@MainActor private final class Hold {
    private var continuation: CheckedContinuation<Void, Never>?
    var isWaiting: Bool { continuation != nil }
    func wait() async { await withCheckedContinuation { continuation = $0 } }
    func resume() { continuation?.resume(); continuation = nil }
}

@MainActor private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
    for _ in 0..<2_000 {
        if condition() { return }
        try await Task.sleep(nanoseconds: 1_000_000)
    }
    Issue.record("condition not reached")
    throw CancellationError()
}

private let shortDeadline: Duration = .milliseconds(30)

@Test(.timeLimit(.minutes(1))) @MainActor
func waitForValueReturnsInTimeOrNilWhileTheTaskKeepsRunning() async throws {
    let quick = Task { @MainActor in 7 }
    #expect(await waitForValue(of: quick, timeout: .seconds(5)) == 7)
    let hold = Hold()
    let slow = Task { @MainActor () -> Int in await hold.wait(); return 9 }
    try await waitUntil { hold.isWaiting }
    #expect(await waitForValue(of: slow, timeout: shortDeadline) == nil)
    hold.resume() // The same call returns late; a later wait sees its value.
    #expect(await waitForValue(of: slow, timeout: .seconds(5)) == 9)
}

@Test(.timeLimit(.minutes(1))) @MainActor
func unresponsiveReleaseEndsInVisibleRetryableFailure() async throws {
    let lifecycle = ProbeLifecycle()
    lifecycle.releaseTimeout = shortDeadline
    let session = try #require(lifecycle.begin())
    lifecycle.didStart(session)
    let hold = Hold()
    var releases = 0
    var late: [(UInt64, Bool)] = []
    lifecycle.onLateRelease = { late.append(($0, $1)) }
    let stopped = await lifecycle.stop { releases += 1; await hold.wait(); return true }
    #expect(!stopped)
    #expect(lifecycle.phase == .releaseFailed)
    #expect(lifecycle.isReleaseOverdue)
    #expect(lifecycle.begin() == nil) // Never restarted without confirmation.
    let status = CaptureSessionStatus(lifecycle: lifecycle, unreleased: [.capture])
    #expect(!status.canStart)
    #expect(status.releaseOverdue)
    #expect(status.releaseNotice?.contains("屏幕音频采集") == true)
    #expect(status.releaseNotice?.contains("超时") == true)
    // A repeated stop waits on the same release with a new deadline; no second release starts.
    let again = await lifecycle.stop { releases += 1; return true }
    #expect(!again)
    #expect(releases == 1)
    // The release succeeds late: idle, reported once, restart allowed.
    try await waitUntil { hold.isWaiting }
    hold.resume()
    try await waitUntil { lifecycle.phase == .idle }
    #expect(late.count == 1 && late.first?.0 == session && late.first?.1 == true)
    #expect(!lifecycle.isReleaseOverdue)
    #expect(CaptureSessionStatus(lifecycle: lifecycle, unreleased: []).releaseNotice == nil)
    #expect(lifecycle.begin() != nil)
}

@Test(.timeLimit(.minutes(1))) @MainActor
func lateReleaseFailureStaysFailedUntilExplicitRetry() async throws {
    let lifecycle = ProbeLifecycle()
    lifecycle.releaseTimeout = shortDeadline
    _ = try #require(lifecycle.begin())
    let hold = Hold()
    var late: [Bool] = []
    lifecycle.onLateRelease = { late.append($1) }
    let stopped = await lifecycle.stop { await hold.wait(); return false }
    #expect(!stopped)
    try await waitUntil { hold.isWaiting }
    hold.resume()
    try await waitUntil { !lifecycle.isReleaseOverdue }
    #expect(late == [false])
    #expect(lifecycle.phase == .releaseFailed)
    #expect(lifecycle.begin() == nil)
    let retried = await lifecycle.stop { true }
    #expect(retried)
    #expect(lifecycle.phase == .idle)
}

@Test(.timeLimit(.minutes(1))) @MainActor
func releaseFinishingBeforeTheDeadlineIsUnchanged() async throws {
    let lifecycle = ProbeLifecycle()
    lifecycle.releaseTimeout = .seconds(5)
    _ = try #require(lifecycle.begin())
    var lateCalls = 0
    lifecycle.onLateRelease = { _, _ in lateCalls += 1 }
    let stopped = await lifecycle.stop { await Task.yield(); return true }
    #expect(stopped)
    #expect(lifecycle.phase == .idle)
    #expect(lateCalls == 0)
}

@Test(.timeLimit(.minutes(1))) @MainActor
func retryFailedReleaseOnlyFromFailedPhaseOfCurrentRevision() async throws {
    let lifecycle = ProbeLifecycle()
    let session = try #require(lifecycle.begin())
    var releases = 0
    let whileStarting = await lifecycle.retryFailedRelease(session) { releases += 1; return true }
    #expect(!whileStarting)
    _ = await lifecycle.stop { releases += 1; return false }
    let otherRevision = await lifecycle.retryFailedRelease(session &+ 1) { releases += 1; return true }
    #expect(!otherRevision)
    let retried = await lifecycle.retryFailedRelease(session) { releases += 1; return true }
    #expect(retried)
    let repeated = await lifecycle.retryFailedRelease(session) { releases += 1; return true }
    #expect(!repeated)
    #expect(releases == 2)
    #expect(lifecycle.phase == .idle)
}

// MARK: - Capture stop call past its deadline (mirrors ScreenAudioProbe.release)

private final class StreamIdentity {}

@MainActor private final class TimedCapture {
    let lifecycle = ProbeLifecycle()
    private(set) var ledger = CaptureStopLedger()
    private let token = StreamIdentity()
    private(set) var session: UInt64 = 0
    private var stopCall: Task<Bool, Never>?
    let systemReturn = Hold()
    private(set) var stopCalls = 0
    private(set) var releases = 0
    var stream: ObjectIdentifier { ObjectIdentifier(token) }

    func start() throws {
        session = try #require(lifecycle.begin())
        ledger.attach(stream: stream, session: session)
        ledger.didStart(stream: stream, session: session)
        lifecycle.didStart(session)
    }
    func release() async -> Bool {
        releases += 1
        if ledger.needsStopCall {
            let call = stopCall ?? makeStopCall()
            stopCall = call
            guard let returned = await waitForValue(of: call, timeout: shortDeadline) else {
                watch(call)
                return false
            }
            if stopCall == call { stopCall = nil }
            guard returned || ledger.releasedDespiteStopError else { return false }
        }
        stopCall = nil
        ledger.detach()
        return true
    }
    private func makeStopCall() -> Task<Bool, Never> {
        stopCalls += 1
        let stream = self.stream, session = self.session
        return Task { @MainActor [weak self] in
            await self?.systemReturn.wait()
            self?.ledger.stopCallDidSucceed(stream: stream, session: session)
            return true
        }
    }
    private func watch(_ call: Task<Bool, Never>) {
        let session = self.session
        Task { @MainActor [weak self] in
            _ = await call.value
            guard let self else { return }
            await self.lifecycle.retryFailedRelease(session) { [self] in await self.release() }
        }
    }
    func userStop() async -> Bool { await lifecycle.stop { [self] in await release() } }
}

@Test(.timeLimit(.minutes(1))) @MainActor
func stopCaptureWithoutResponseTimesOutAndLateSuccessFinishesOnce() async throws {
    let capture = TimedCapture()
    try capture.start()
    let first = await capture.userStop()
    #expect(!first)
    #expect(capture.lifecycle.phase == .releaseFailed)
    #expect(capture.lifecycle.begin() == nil)
    #expect(capture.ledger.needsStopCall) // Still owned: not treated as released.
    // A repeated stop waits on the same in-flight call instead of issuing another one.
    let second = await capture.userStop()
    #expect(!second)
    #expect(capture.stopCalls == 1)
    // The system call returns late: the release finishes by itself, without another stopCapture.
    try await waitUntil { capture.systemReturn.isWaiting }
    capture.systemReturn.resume()
    try await waitUntil { capture.lifecycle.phase == .idle }
    #expect(capture.stopCalls == 1)
    #expect(!capture.ledger.needsStopCall)
    #expect(capture.lifecycle.begin() != nil)
}

@Test func lateStopSuccessForOlderStreamDoesNotReleaseNewerStream() {
    let old = StreamIdentity(), new = StreamIdentity()
    var ledger = CaptureStopLedger()
    ledger.attach(stream: ObjectIdentifier(new), session: 2)
    ledger.didStart(stream: ObjectIdentifier(new), session: 2)
    let stopCallDidSucceedResult1 = ledger.stopCallDidSucceed(stream: ObjectIdentifier(old), session: 1)
    #expect(!stopCallDidSucceedResult1)
    let stopCallDidSucceedResult2 = ledger.stopCallDidSucceed(stream: ObjectIdentifier(new), session: 1)
    #expect(!stopCallDidSucceedResult2)
    #expect(ledger.needsStopCall)
    let stopCallDidSucceedResult3 = ledger.stopCallDidSucceed(stream: ObjectIdentifier(new), session: 2)
    #expect(stopCallDidSucceedResult3)
    #expect(!ledger.needsStopCall)
    ledger.detach()
    ledger.attach(stream: ObjectIdentifier(new), session: 3)
    ledger.didStart(stream: ObjectIdentifier(new), session: 3)
    #expect(ledger.needsStopCall) // A new attach never inherits an earlier return.
    withExtendedLifetime((old, new)) {}
}
