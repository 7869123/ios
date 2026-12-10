import Foundation

#if canImport(Darwin)
/// Resumes a continuation exactly once from whichever callback comes first (also before `install`).
final class Once<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    /// Holds the value when it arrives before the continuation (an array avoids Optional-of-Optional when T is optional).
    private var early: [T] = []
    private var done = false

    func install(_ continuation: CheckedContinuation<T, Never>) {
        let ready: T? = lock.withLock {
            if let first = early.first { return first }
            self.continuation = continuation
            return nil
        }
        if let ready { continuation.resume(returning: ready) }
    }

    func finish(_ value: T) {
        let target: CheckedContinuation<T, Never>? = lock.withLock {
            guard !done else { return nil }
            done = true
            guard let waiting = continuation else { early = [value]; return nil }
            continuation = nil
            return waiting
        }
        target?.resume(returning: value)
    }
}
#endif

/// One callback-driven request with a throwing continuation (N11). Registration (`start`), cancellation and
/// completion may arrive in any order and on any thread; the continuation is resumed exactly once. A cancellation
/// that lands before `start` is remembered: `start` then resumes with `.cancelled` and tells the caller not to start
/// the request, so nobody waits for a completion that will never be delivered. A completion before `start` is kept
/// and handed over at `start`.
final class CallGate<T: Sendable>: @unchecked Sendable {
    private enum State {
        case created
        case running(CheckedContinuation<T, any Error>)
        case cancelledEarly
        case completedEarly(Result<T, any Error>)
        case finished
    }
    private let lock = NSLock()
    private var state = State.created

    /// Installs the continuation. Returns true when the request should now be started; false when the call already
    /// ended (cancelled or completed before this point) and the continuation has been resumed with that outcome.
    func start(_ continuation: CheckedContinuation<T, any Error>) -> Bool {
        lock.lock()
        let earlier: Result<T, any Error>
        switch state {
        case .created:
            state = .running(continuation)
            lock.unlock()
            return true
        case .running:
            // A second `start` for the same call: the first caller keeps waiting, this one gets nothing to wait for.
            lock.unlock()
            continuation.resume(throwing: NetworkToolError.cancelled)
            return false
        case .completedEarly(let result):
            earlier = result
        case .cancelledEarly, .finished:
            earlier = .failure(NetworkToolError.cancelled)
        }
        state = .finished
        lock.unlock()
        continuation.resume(with: earlier)
        return false
    }

    /// Ends the call with `.cancelled` unless it already ended. Returns true when a waiting caller was resumed.
    @discardableResult
    func cancel() -> Bool {
        lock.lock()
        switch state {
        case .created:
            state = .cancelledEarly
            lock.unlock()
            return false
        case .running(let continuation):
            state = .finished
            lock.unlock()
            continuation.resume(throwing: NetworkToolError.cancelled)
            return true
        case .cancelledEarly, .completedEarly, .finished:
            lock.unlock()
            return false
        }
    }

    /// Ends the call with `result` unless it already ended (a cancellation that came first wins).
    func finish(_ result: Result<T, any Error>) {
        lock.lock()
        switch state {
        case .created:
            state = .completedEarly(result)
            lock.unlock()
        case .running(let continuation):
            state = .finished
            lock.unlock()
            continuation.resume(with: result)
        case .cancelledEarly, .completedEarly, .finished:
            lock.unlock()
        }
    }
}
