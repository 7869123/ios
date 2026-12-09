/// Main-actor ownership for one start/stop transaction. No Apple frameworks are needed to test it.
/// A new session cannot begin until the previous asynchronous resource release finishes.
@MainActor
final class ProbeLifecycle {
    enum Phase: Equatable { case idle, starting, running, stopping, releaseFailed }
    private(set) var phase: Phase = .idle
    private(set) var revision: UInt64 = 0
    private var releaseTask: Task<Bool, Never>?
    /// Longest a stop caller waits for the release. When it passes, the phase becomes releaseFailed (restart stays
    /// blocked) while the release keeps running and keeps ownership; its late result is still applied. nil waits
    /// without a deadline, for releases whose own system calls are already bounded.
    var releaseTimeout: Duration?
    /// A release that outlived its deadline finished later: (revision, released).
    var onLateRelease: (@MainActor (UInt64, Bool) -> Void)?
    /// A release is still running after its deadline passed.
    var isReleaseOverdue: Bool { releaseTask != nil && phase == .releaseFailed }

    func begin() -> UInt64? {
        guard phase == .idle else { return nil }
        revision &+= 1
        phase = .starting
        return revision
    }
    func accepts(_ revision: UInt64) -> Bool {
        self.revision == revision && (phase == .starting || phase == .running)
    }
    @discardableResult func didStart(_ revision: UInt64) -> Bool {
        guard accepts(revision), phase == .starting else { return false }
        phase = .running
        return true
    }
    func beginStop(expected: UInt64? = nil) -> UInt64? {
        guard expected == nil || expected == revision,
              phase == .starting || phase == .running || phase == .releaseFailed else { return nil }
        phase = .stopping
        return revision
    }
    func didStop(_ revision: UInt64) {
        guard self.revision == revision, phase == .stopping else { return }
        phase = .idle
    }
    /// Every caller awaits the same release; nobody can observe idle before release finishes. A caller that arrives
    /// while a release is still running (also one past its deadline) waits for that release instead of starting
    /// another one.
    @discardableResult
    func stop(expected: UInt64? = nil, release: @escaping @MainActor () async -> Bool) async -> Bool {
        guard expected == nil || expected == revision else { return false }
        if let releaseTask { return await awaitRelease(releaseTask) }
        guard let session = beginStop(expected: expected) else { return phase == .idle }
        let task = Task { @MainActor [self] in
            let succeeded = await release()
            releaseTask = nil
            // The deadline already reported this release as failed; its result is applied now.
            let late = phase == .releaseFailed
            if succeeded {
                if revision == session, phase == .stopping || phase == .releaseFailed { phase = .idle }
            } else {
                phase = .releaseFailed
            }
            if late { onLateRelease?(session, succeeded) }
            return succeeded
        }
        releaseTask = task
        return await awaitRelease(task)
    }
    private func awaitRelease(_ task: Task<Bool, Never>) async -> Bool {
        guard let releaseTimeout else { return await task.value }
        if let released = await waitForValue(of: task, timeout: releaseTimeout) { return released }
        // Finished right at the deadline: report its real result.
        guard releaseTask == task else { return await task.value }
        if phase == .stopping { phase = .releaseFailed }
        return false
    }
    /// The blocker of a failed release of `revision` went away (a timed-out system call returned, or the system
    /// confirmed the stop). Retries the release once without another user stop; true only if this call finished it.
    /// Nothing happens in any other phase or while a release is still running: that release sees the change itself.
    @discardableResult
    func retryFailedRelease(_ revision: UInt64, release: @escaping @MainActor () async -> Bool) async -> Bool {
        guard self.revision == revision, phase == .releaseFailed, releaseTask == nil else { return false }
        return await stop(expected: revision, release: release)
    }
    /// The system confirmed, after the release of `revision` had failed, that this session's resource stopped
    /// (`systemConfirmed` comes from CaptureStopLedger.systemDidStop, which matches both session and stream).
    /// Retries the release once without another user stop; true only if this call finished it. Any other phase
    /// keeps the existing handling: a release in flight already sees the confirmation, and an older session never
    /// matches the current revision.
    @discardableResult
    func finishFailedRelease(_ revision: UInt64, systemConfirmed: Bool,
                             release: @escaping @MainActor () async -> Bool) async -> Bool {
        guard systemConfirmed else { return false }
        return await retryFailedRelease(revision, release: release)
    }
}
