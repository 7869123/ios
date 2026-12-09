import Foundation
import AIUtilityCore

// Portable parts of the local speech probe. No Apple frameworks: tested on Linux (core-linux) and macOS. How often
// Speech calls back during an append, or ends a request without a final result, on a device is unverified.

/// Metadata of one capture packet, checked before its payload is copied.
struct InspectedAudioPacket<Format, Payload> {
    let format: Format
    let byteCount: Int
    let presentationTime: TimeInterval
    let duration: TimeInterval
    let makePayload: () throws -> Payload
}

/// Core of SpeechAudioSink: one bounded queue for normal delivery and rollover, and a single worker that submits FIFO
/// audio to the current recognition request. The delivery lock covers one append, not the entire backlog, so stop can
/// detach between packets.
///
/// Speech may call a request's result handler from inside an append, while the delivery lock is held, so that handler
/// cannot wait for the lock. It sets the request's end mark under a separate small lock instead, and the worker
/// re-checks the mark and the request token under the delivery lock before it takes each packet. Once a request's
/// final or failure callback has run, no later packet is removed from the queue for it: those packets stay queued
/// for the next request.
final class SealableAudioDelivery<Request: AnyObject, Payload: Sendable, Format>: @unchecked Sendable {
    private let lock = NSLock()
    /// Guards only `endedRequests`; never held while appending to a request.
    private let endLock = NSLock()
    /// Requests whose final or failure callback ran. A set, so a late callback of an older request can never
    /// overwrite (and so cancel) the end mark of the current one. Cleared when the next request is installed.
    private var endedRequests: Set<UUID> = []
    private let delivery: DispatchQueue
    private let formatsMatch: (Format, Format) -> Bool
    private let deliver: (Request, Payload) -> Void
    private var request: Request?
    private var requestToken: UUID?
    private var buffer = AudioRolloverBuffer<Payload>()
    private var format: Format?
    private var worker: UUID?
    private var captureGate = CaptureGenerationGate()

    init(label: String, formatsMatch: @escaping (Format, Format) -> Bool, deliver: @escaping (Request, Payload) -> Void) {
        delivery = DispatchQueue(label: label)
        self.formatsMatch = formatsMatch
        self.deliver = deliver
    }

    /// The capture probe attaches each new stream; packets from an older stream are dropped from then on.
    func attachCapture() -> UUID {
        lock.lock(); defer { lock.unlock() }
        return captureGate.attach()
    }
    func detachCapture(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        captureGate.detach(id)
    }

    /// `token` identifies the request in its callbacks; tests pass their own.
    func install(_ value: Request, token: UUID = UUID()) -> UUID? {
        lock.lock(); defer { lock.unlock() }
        if buffer.phase == .stopped { buffer.start(); format = nil }
        else {
            guard let session = buffer.session, buffer.resume(session: session) else { return nil }
        }
        requestToken = token
        // Older requests' marks no longer matter: only the installed token is ever checked.
        endLock.lock(); endedRequests.removeAll(); endLock.unlock()
        request = value; scheduleLocked(); return token
    }
    @discardableResult func beginRollover(requestToken expected: UUID? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return beginRolloverLocked(requestToken: expected)
    }
    /// Called from a final or failure result handler, possibly during an append on the delivery queue. Never waits
    /// for the delivery lock: the end mark alone stops further delivery to this request at the next packet.
    func sealFromCallback(requestToken token: UUID) {
        endLock.lock(); endedRequests.insert(token); endLock.unlock()
        guard lock.try() else { return }
        defer { lock.unlock() }
        _ = beginRolloverLocked(requestToken: token)
    }
    private func endedLocked(_ token: UUID) -> Bool {
        endLock.lock(); defer { endLock.unlock() }
        return endedRequests.contains(token)
    }
    private func beginRolloverLocked(requestToken expected: UUID?) -> Bool {
        guard let requestToken, expected == nil || requestToken == expected else { return false }
        if buffer.phase == .buffering { return true }
        guard let session = buffer.session, buffer.beginRollover(session: session) else { return false }
        request = nil; return true
    }
    func stop() {
        lock.lock(); defer { lock.unlock() }
        request = nil; requestToken = nil; format = nil
        if let session = buffer.session { buffer.stop(session: session) }
    }
    func snapshot() -> AudioRolloverSnapshot {
        lock.lock(); defer { lock.unlock() }; return buffer.snapshot()
    }
    /// `inspect` runs under the lock, only for the current capture generation while a session is live or buffering;
    /// nil marks an invalid packet.
    func append(capture: UUID, inspect: () -> InspectedAudioPacket<Format, Payload>?) {
        lock.lock(); defer { lock.unlock() }
        // First check: an older stream's packets, format-compatible or not, never reach format or timestamp
        // validation, so they cannot change this session's queue, delivery or failure state.
        guard captureGate.accepts(capture) else { return }
        guard let session = buffer.session, buffer.phase == .live || buffer.phase == .buffering else { return }
        guard let packet = inspect() else {
            buffer.reject(.invalidPacket, session: session); request = nil; return
        }
        if let format, !formatsMatch(packet.format, format) {
            buffer.reject(.formatChanged, session: session); request = nil; return
        }
        do {
            try buffer.enqueue(session: session, byteCount: packet.byteCount, presentationTime: packet.presentationTime,
                               duration: packet.duration, formatID: 1, makePayload: packet.makePayload)
            format = packet.format
            scheduleLocked()
        } catch { request = nil } // The bounded queue retains a safe failure code, never raw audio/errors.
    }
    private func scheduleLocked() {
        guard worker == nil, request != nil, let session = buffer.session, buffer.phase == .live,
              buffer.snapshot().queuedPackets > 0 else { return }
        let id = UUID(); worker = id
        delivery.async { [weak self] in
            guard let self else { return }
            self.drain(worker: id, session: session)
        }
    }
    private func drain(worker id: UUID, session: UUID) {
        while true {
            let again = withDrainPool { () -> Bool in
                lock.lock(); defer { lock.unlock() }
                guard worker == id else { return false }
                guard buffer.session == session, buffer.phase == .live, let request, let requestToken else {
                    worker = nil
                    scheduleLocked() // A queued old worker may wake after a newer session starts.
                    return false
                }
                // The request's final or failure callback already ran, perhaps during the previous append:
                // end it here, before another packet leaves the queue.
                if endedLocked(requestToken) {
                    _ = beginRolloverLocked(requestToken: requestToken)
                    worker = nil; return false
                }
                guard let packet = buffer.takeNext(session: session) else {
                    worker = nil; return false
                }
                deliver(request, packet.payload)
                return true
            }
            if !again { return }
        }
    }
    private func withDrainPool<T>(_ body: () -> T) -> T {
        #if canImport(ObjectiveC)
        return autoreleasepool(invoking: body)
        #else
        return body()
        #endif
    }
}

/// How one Speech recognition request ended, recorded per request. An automatic rollover uses it to tell a confirmed
/// final result from a failure or a missing final result, and never promotes partial text to final text.
struct SpeechRequestLedger: Equatable {
    enum Ending: Equatable {
        /// Speech delivered a final result; its callback already published the transcript as final.
        case final
        /// The request failed, or ended without a final result. `unconfirmed` is the last partial text: it was
        /// published as partial and stays partial.
        case interrupted(unconfirmed: String?)
        /// Neither a final result nor a failure arrived in time, and the task never reported completion.
        case unconfirmed
    }
    private(set) var partial: String?
    private(set) var finalText: String?
    private(set) var failed = false
    private(set) var endRequested = false

    /// False (and nothing changes) once a final result was recorded: a late partial cannot replace it.
    @discardableResult
    mutating func record(text: String?, isFinal: Bool, failed: Bool) -> Bool {
        guard finalText == nil else { return false }
        if isFinal { finalText = text ?? ""; return true }
        if let text, !text.isEmpty { partial = text }
        if failed { self.failed = true }
        return true
    }
    /// We ended this request's audio (automatic rollover).
    mutating func requestEnd() { endRequested = true }

    /// nil: keep waiting. A completed task is not enough before the deadline, because its final result can still be
    /// on its way to the main actor.
    func ending(taskCompleted: Bool, deadlinePassed: Bool) -> Ending? {
        if finalText != nil { return .final }
        if failed { return .interrupted(unconfirmed: partial) }
        guard endRequested, deadlinePassed else { return nil }
        return taskCompleted ? .interrupted(unconfirmed: partial) : .unconfirmed
    }
}
