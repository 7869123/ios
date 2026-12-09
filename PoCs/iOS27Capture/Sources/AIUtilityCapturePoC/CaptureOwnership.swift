import Foundation
import AIUtilityCore

// Ownership rules shared by the capture, speech and translation probes. No Apple frameworks: the orderings are
// tested on Linux (core-linux) and macOS; how often each interleaving happens on a device is still unverified.

/// Opens and closes the shared subtitle pipeline for one probe session at a time.
/// An opening in flight always finishes before anything else touches the pipeline, so an old session can neither
/// start the pipeline over a newer session's handle nor stop it later. The old session never stops the pipeline
/// itself: the release that rejected it calls `close()`, which waits for the opening, and a newer session can only
/// begin after that release.
@MainActor
final class TranslationPipelineGate {
    struct Opened: Sendable {
        let events: AsyncStream<SubtitleEvent>
        let handle: UUID
    }
    let pipeline: SubtitleTranslationSession
    private var opening: Task<Opened, any Error>?
    /// Test hooks: suspension points inside an opening, after subscribing and after the handle is issued.
    var afterSubscribe: (@MainActor @Sendable () async -> Void)?
    var afterStart: (@MainActor @Sendable () async -> Void)?

    init(pipeline: SubtitleTranslationSession) { self.pipeline = pipeline }

    /// `stillCurrent` runs on the main actor right before the pipeline is started.
    func open(provider: ProviderID, languages: TranslationLanguages,
              stillCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> Opened {
        await settlePendingOpening()
        try Task.checkCancellation()
        let pipeline = self.pipeline
        let afterSubscribe = self.afterSubscribe
        let afterStart = self.afterStart
        let task = Task { @MainActor () async throws -> Opened in
            let events = try await pipeline.events()
            await afterSubscribe?()
            guard stillCurrent(), !Task.isCancelled else { throw CancellationError() }
            let handle = try await pipeline.start(provider: provider, languages: languages)
            await afterStart?()
            return Opened(events: events, handle: handle)
        }
        opening = task
        defer { if opening == task { opening = nil } }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// Stops the pipeline after any opening in flight has finished, then ends every event subscription.
    func close() async {
        await settlePendingOpening()
        await pipeline.stop()
        await pipeline.closeEventStreams()
    }

    private func settlePendingOpening() async {
        while let pending = opening {
            pending.cancel()
            _ = try? await pending.value
            if opening == pending { opening = nil }
        }
    }
}

/// Who released the current capture stream: our stopCapture, or the system (stream(_:didStopWithError:)).
/// Keyed by session and stream identity, so a notification for an older stream never touches a newer one.
struct CaptureStopLedger: Equatable {
    private(set) var session: UInt64?
    private(set) var stream: ObjectIdentifier?
    private(set) var started = false
    private(set) var systemStopped = false
    /// Our stopCapture returned successfully, possibly after its wait had timed out.
    private(set) var stopReturned = false

    mutating func attach(stream: ObjectIdentifier, session: UInt64) {
        self.stream = stream; self.session = session; started = false; systemStopped = false; stopReturned = false
    }
    /// startCapture returned successfully. A late success never hides an earlier system termination.
    mutating func didStart(stream: ObjectIdentifier, session: UInt64) {
        guard matches(stream, session) else { return }
        started = true
    }
    /// Recorded in every lifecycle phase (starting, running, stopping, release failed).
    @discardableResult
    mutating func systemDidStop(stream: ObjectIdentifier, session: UInt64) -> Bool {
        guard matches(stream, session) else { return false }
        systemStopped = true
        return true
    }
    /// A stopCapture call for this exact stream returned without error. A late return for an older stream (or
    /// session) never marks a newer one.
    @discardableResult
    mutating func stopCallDidSucceed(stream: ObjectIdentifier, session: UInt64) -> Bool {
        guard matches(stream, session) else { return false }
        stopReturned = true
        return true
    }
    /// stopCapture is called only for a stream that started, that the system has not already stopped, and whose
    /// earlier stopCapture has not already returned successfully.
    var needsStopCall: Bool { stream != nil && started && !systemStopped && !stopReturned }
    /// A stopCapture error still counts as released once the system confirmed this stream's termination.
    var releasedDespiteStopError: Bool { stream != nil && systemStopped }
    mutating func detach() { stream = nil; session = nil; started = false; systemStopped = false; stopReturned = false }

    private func matches(_ stream: ObjectIdentifier, _ session: UInt64) -> Bool {
        self.stream == stream && self.session == session
    }
}

/// The capture stream currently allowed to feed the shared speech input. Packets from any other (older) stream
/// are dropped before format or timestamp checks, so they cannot change the current session's queue or failure state.
struct CaptureGenerationGate: Equatable {
    private(set) var current: UUID?
    mutating func attach() -> UUID {
        let id = UUID()
        current = id
        return id
    }
    mutating func detach(_ id: UUID) { if current == id { current = nil } }
    func accepts(_ id: UUID) -> Bool { current == id }
}
