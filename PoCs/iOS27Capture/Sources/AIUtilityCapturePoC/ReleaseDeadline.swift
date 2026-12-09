import Foundation

// Deadlines and visible state for resource releases that wait on system calls. No Apple frameworks: tested on Linux
// (core-linux) and macOS. How long the real ScreenCaptureKit, Speech and AVKit calls take on a device is unverified.

/// Resumes one waiter with whichever comes first: a value, or nil when the deadline passes.
@MainActor final class DeadlineRace<Value: Sendable> {
    private var continuation: CheckedContinuation<Value?, Never>?
    private var timer: Task<Void, Never>?

    /// `arm` starts whatever eventually calls `finish`; it runs after the deadline is armed.
    func wait(timeout: Duration, arm: () -> Void) async -> Value? {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            timer = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: timeout) } catch { return }
                self?.resolve(nil)
            }
            arm()
        }
    }
    func finish(_ value: Value) { resolve(value) }
    private func resolve(_ value: Value?) {
        guard let continuation else { return }
        self.continuation = nil
        timer?.cancel(); timer = nil
        continuation.resume(returning: value)
    }
}

/// Waits for `task` at most `timeout`. nil means the deadline passed: the task keeps running and keeps whatever it
/// owns, so a later wait (or a late-result handler) observes the same call instead of issuing another one.
@MainActor func waitForValue<T: Sendable>(of task: Task<T, Never>, timeout: Duration) async -> T? {
    let race = DeadlineRace<T>()
    return await race.wait(timeout: timeout) {
        Task { @MainActor in
            let value = await task.value
            race.finish(value)
        }
    }
}

/// A resource a probe session must release before another session may start.
public enum CaptureResource: String, CaseIterable, Sendable {
    case capture, pictureInPicture, speech, translation
    public var displayName: String {
        switch self {
        case .capture: return "屏幕音频采集"
        case .pictureInPicture: return "画中画"
        case .speech: return "本地语音识别"
        case .translation: return "翻译管线"
        }
    }
}

/// What the host shows about the session lifecycle. It is kept apart from the ordinary status lines, so a later
/// general error can never replace the notice that resources were not released.
public struct CaptureSessionStatus: Equatable, Sendable {
    public enum Phase: String, Sendable { case idle, starting, running, stopping, releaseFailed }
    public let phase: Phase
    /// Resources whose release is not confirmed, in a fixed order. Empty unless the release failed.
    public let unreleased: [CaptureResource]
    /// A release is still waiting on a system call past its deadline; its late result is still applied.
    public let releaseOverdue: Bool

    public init() { phase = .idle; unreleased = []; releaseOverdue = false }
    init(phase: Phase, unreleased: Set<CaptureResource>, releaseOverdue: Bool) {
        self.phase = phase
        self.unreleased = phase == .releaseFailed ? CaptureResource.allCases.filter { unreleased.contains($0) } : []
        self.releaseOverdue = phase == .releaseFailed && releaseOverdue
    }
    @MainActor init(lifecycle: ProbeLifecycle, unreleased: Set<CaptureResource>) {
        let phase: Phase
        switch lifecycle.phase {
        case .idle: phase = .idle
        case .starting: phase = .starting
        case .running: phase = .running
        case .stopping: phase = .stopping
        case .releaseFailed: phase = .releaseFailed
        }
        self.init(phase: phase, unreleased: unreleased, releaseOverdue: lifecycle.isReleaseOverdue)
    }

    /// A new session can begin only after the previous one was fully released.
    public var canStart: Bool { phase == .idle }
    /// nil unless the release failed; names each resource not confirmed released and the way to retry.
    public var releaseNotice: String? {
        guard phase == .releaseFailed else { return nil }
        let names = unreleased.isEmpty ? "部分系统资源" : unreleased.map(\.displayName).joined(separator: "、")
        var text = "释放失败：" + names + "未确认释放；禁止重新开始，请再次点击停止或结束 App，勿认定系统已释放"
        if releaseOverdue { text += "。系统调用已超时，仍在等待其返回，返回后会自动更新" }
        return text
    }
}

/// Text shown for one session only. Starting or ending a session returns it to the placeholder, and an update tagged
/// with any other session is ignored, so one session's captions never reappear in the next one.
struct SessionScopedText<Session: Equatable>: Equatable {
    let placeholder: String
    private(set) var session: Session?
    private(set) var text: String

    init(placeholder: String) { self.placeholder = placeholder; text = placeholder }
    mutating func begin(_ session: Session) { self.session = session; text = placeholder }
    mutating func end() { session = nil; text = placeholder }
    @discardableResult mutating func show(_ text: String, for session: Session) -> Bool {
        guard self.session == session else { return false }
        self.text = text
        return true
    }
}

/// Activity of the one PiP controller a probe owns, from its own requests and the system's delegate callbacks.
/// Keyed by controller identity: a late callback from a released controller never changes a newer one.
/// A stop counts as confirmed only by the system: its stop or failed-start callback, or its report that PiP is not
/// active. A start still pending is not taken as inactive until a stop has already timed out once (a retry).
struct PictureInPictureLedger: Equatable {
    enum StopProgress: Equatable {
        case stopped
        case waiting
        /// PiP became active after our stop request: stopPictureInPicture must be called (again).
        case callStop
    }
    private(set) var controller: ObjectIdentifier?
    private(set) var startPending = false
    private(set) var active = false
    private(set) var stopRequested = false
    private(set) var stopTimedOut = false
    private var stopSentWhileActive = false

    var isStopped: Bool { !startPending && !active }

    mutating func attach(_ id: ObjectIdentifier) { self = PictureInPictureLedger(); controller = id }
    mutating func detach() { self = PictureInPictureLedger() }

    /// False once a stop was requested: a release in progress cannot be undone by a new start.
    mutating func requestStart(_ id: ObjectIdentifier) -> Bool {
        guard controller == id, !stopRequested else { return false }
        startPending = true
        return true
    }
    /// nil for any controller but the owned one.
    mutating func didStart(_ id: ObjectIdentifier) -> StopProgress? {
        guard controller == id else { return nil }
        startPending = false; active = true
        return progress
    }
    mutating func failedToStart(_ id: ObjectIdentifier) -> StopProgress? {
        guard controller == id else { return nil }
        startPending = false
        return progress
    }
    /// Our own stop, or the system or the user closing PiP.
    mutating func didStop(_ id: ObjectIdentifier) -> StopProgress? {
        guard controller == id else { return nil }
        startPending = false; active = false
        return progress
    }
    /// `systemActive` is the controller's isPictureInPictureActive now.
    mutating func requestStop(_ id: ObjectIdentifier, systemActive: Bool) -> StopProgress {
        guard controller == id else { return .waiting }
        if systemActive { startPending = false; active = true }
        stopRequested = true
        return progress
    }
    /// stopPictureInPicture was called; once PiP is active one call is enough until a retry.
    mutating func stopCalled() { if active { stopSentWhileActive = true } }
    /// Polled while a stop waits for confirmation.
    mutating func observe(_ id: ObjectIdentifier, systemActive: Bool) -> StopProgress {
        guard controller == id, stopRequested else { return progress }
        if systemActive {
            startPending = false; active = true
        } else if active || stopTimedOut {
            // PiP had started (its stop callback may be late or missing), or this is a retry after a stop deadline:
            // the system's own report that PiP is inactive confirms the stop.
            startPending = false; active = false
        }
        // Otherwise a start without any report yet may still arrive: keep waiting.
        return progress
    }
    mutating func stopDidTimeOut() { stopTimedOut = true }

    private var progress: StopProgress {
        if isStopped { return .stopped }
        guard stopRequested else { return .waiting }
        return active && !stopSentWhileActive ? .callStop : .waiting
    }
}
