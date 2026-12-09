#if os(iOS)
import Foundation
import Combine
import CoreMedia
import AudioToolbox
import AIUtilityCore
@preconcurrency import Speech

/// The queued sample owns a deep copy of PCM bytes, not a pointer into the capture pool.
/// No code mutates it after construction; the sink serializes all Speech access.
private struct OwnedAudioSample: @unchecked Sendable {
    let sample: CMSampleBuffer
    static func copy(_ source: CMSampleBuffer, block: CMBlockBuffer, format: CMFormatDescription,
                     bytes: Int) throws -> OwnedAudioSample {
        var copiedBlock: CMBlockBuffer?
        guard CMBlockBufferCreateContiguous(allocator: kCFAllocatorDefault, sourceBuffer: block,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: bytes,
            flags: kCMBlockBufferAlwaysCopyDataFlag, blockBufferOut: &copiedBlock) == noErr,
              let copiedBlock else { throw AudioBufferFailure.copyFailed }
        var copiedSample: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault,
            dataBuffer: copiedBlock, formatDescription: format, sampleCount: CMSampleBufferGetNumSamples(source),
            presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(source), packetDescriptions: nil,
            sampleBufferOut: &copiedSample) == noErr, let copiedSample else { throw AudioBufferFailure.copyFailed }
        return OwnedAudioSample(sample: copiedSample)
    }
}

/// Speech input for the current recognition request. The ordering rules (bounded queue, rollover, request end mark,
/// capture generation) live in the portable SealableAudioDelivery; this type only validates CoreMedia packets.
final class SpeechAudioSink: @unchecked Sendable {
    private let core = SealableAudioDelivery<SFSpeechAudioBufferRecognitionRequest, OwnedAudioSample, CMFormatDescription>(
        label: "com.aiutility.poc.speech-delivery",
        formatsMatch: { CMFormatDescriptionEqual($0, otherFormatDescription: $1) },
        deliver: { request, owned in request.appendAudioSampleBuffer(owned.sample) })

    /// The capture probe attaches each new stream; packets from an older stream are dropped from then on.
    func attachCapture() -> UUID { core.attachCapture() }
    func detachCapture(_ id: UUID) { core.detachCapture(id) }
    func install(_ value: SFSpeechAudioBufferRecognitionRequest) -> UUID? { core.install(value) }
    @discardableResult func beginRollover(requestToken expected: UUID? = nil) -> Bool {
        core.beginRollover(requestToken: expected)
    }
    /// Speech may invoke a result handler during append; this never waits on the delivery lock, and the end mark
    /// stops delivery to that request before the next packet.
    func sealFromCallback(requestToken: UUID) { core.sealFromCallback(requestToken: requestToken) }
    func stop() { core.stop() }
    func snapshot() -> AudioRolloverSnapshot { core.snapshot() }
    func append(_ buffer: CMSampleBuffer, capture: UUID) {
        core.append(capture: capture) { () -> InspectedAudioPacket<CMFormatDescription, OwnedAudioSample>? in
            guard CMSampleBufferIsValid(buffer), CMSampleBufferDataIsReady(buffer),
                  let description = CMSampleBufferGetFormatDescription(buffer),
                  let audio = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
                  audio.mFormatID == kAudioFormatLinearPCM, audio.mSampleRate.isFinite,
                  (8000...192000).contains(audio.mSampleRate), (1...2).contains(audio.mChannelsPerFrame),
                  CMSampleBufferGetNumSamples(buffer) > 0,
                  let block = CMSampleBufferGetDataBuffer(buffer) else { return nil }
            let bytes = CMBlockBufferGetDataLength(block)
            return InspectedAudioPacket(format: description, byteCount: bytes,
                presentationTime: CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(buffer)),
                duration: Double(CMSampleBufferGetNumSamples(buffer)) / audio.mSampleRate,
                makePayload: { try OwnedAudioSample.copy(buffer, block: block, format: description, bytes: bytes) })
        }
    }
}

@available(iOS 27.0, *)
@MainActor public final class LocalSpeechProbe: ObservableObject {
    /// Nonisolated so the system's callback closure is not main-actor isolated: Speech calls it on a background
    /// queue, which in Swift 6 mode could trip a runtime isolation check if the closure were formed on the main actor.
    nonisolated private static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { @Sendable status in continuation.resume(returning: status) }
        }
    }
    @Published public private(set) var caption = "等待系统音频"
    @Published public private(set) var state = "未验证"
    private static let stoppedState = "已停止；无真机结论"
    private static let stoppingState = "正在停止；等待识别任务确认结束"
    private static let unconfirmedStopState = "识别任务 2 秒内未确认结束；禁止重新开始，请再次停止或结束 App，勿认定系统已释放"
    let sink = SpeechAudioSink()
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var revision = 0
    private var requestRevision = 0
    /// Ended tasks not yet confirmed completed (stopped ones, and one replaced by a rollover after its final result).
    private var draining: [SFSpeechRecognitionTask] = []
    private var rotationTask: Task<Void, Never>?
    private var rolloverTask: Task<Void, Never>?
    private var epoch = UUID()
    private var sequence: UInt64 = 0
    /// Final result, failure and our end of the current request, recorded apart from any other request.
    private var requestLedger = SpeechRequestLedger()
    /// The caption belongs to one start; stop and the next start return it to the placeholder.
    private var captionText = SessionScopedText<Int>(placeholder: "等待系统音频")
    /// Requests in this start that a rollover ended without a final result while partial text was pending.
    private var interruptedSegments = 0
    private var finalSent = false
    private var rolling = false
    private var sessionBegan = ContinuousClock().now
    public var onTranscript: ((SpeechTranscript) -> Void)?
    public var onStableTick: ((TimeInterval) -> Void)?
    public var onFailure: (() -> Void)?
    public var onFinalText: ((String) -> Void)?
    /// Queue counts/durations only; dequeued audio is not proof of successful recognition.
    public var audioBufferSnapshot: AudioRolloverSnapshot { sink.snapshot() }
    public init() {}
    public func start(language: SupportedLanguage) async throws {
        try await start(locale: Locale(identifier: language.speechLocaleIdentifier))
    }
    public func start(locale: Locale = Locale(identifier: "en-US")) async throws {
        stop()
        let revision = self.revision
        interruptedSegments = 0
        captionText.begin(revision); caption = captionText.text
        guard SupportedLanguage.allCases.contains(where: {
            $0.speechLocaleIdentifier.caseInsensitiveCompare(locale.identifier.replacingOccurrences(of: "_", with: "-")) == .orderedSame
        }) else { throw ProbeError.speechUnavailable }
        let stopped = await waitUntilStopped()
        try Task.checkCancellation()
        guard self.revision == revision else { throw CancellationError() }
        guard stopped else { throw ProbeError.speechUnavailable }
        let authorization = await Self.requestSpeechAuthorization()
        try Task.checkCancellation()
        guard self.revision == revision else { throw CancellationError() }
        guard authorization == .authorized,
              let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable,
              recognizer.supportsOnDeviceRecognition else {
            state = "本地语音识别不可用（权限、语言包或设备能力）"
            throw ProbeError.speechUnavailable
        }
        self.recognizer = recognizer
        sessionBegan = ContinuousClock().now
        try beginRequest(revision: revision)
        state = "等待音频；尚未验证"
    }
    private func beginRequest(revision: Int) throws {
        guard self.revision == revision, let recognizer, recognizer.isAvailable,
              recognizer.supportsOnDeviceRecognition else { throw ProbeError.speechUnavailable }
        requestRevision &+= 1
        let requestRevision = self.requestRevision
        epoch = UUID(); sequence = 0; requestLedger = SpeechRequestLedger(); finalSent = false; rolling = false
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        self.request = request
        guard let audioRequest = sink.install(request) else { throw ProbeError.speechUnavailable }
        let sink = self.sink
        task = recognizer.recognitionTask(with: request) { [weak self, sink] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal == true
            let failed = error != nil
            // Marks this request ended before main-actor scheduling, without blocking a Speech callback: no later
            // packet is delivered to it. A late result from an older request cannot end a newer recognizer's input.
            if isFinal || failed { sink.sealFromCallback(requestToken: audioRequest) }
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.revision == revision, self.requestRevision == requestRevision else { return }
                if let text, !text.isEmpty {
                    guard text.count <= 4096, text.utf8.count <= 24_576 else { self.fail(); return }
                }
                // Nothing after a final result (for example a reordered partial) changes this request.
                guard self.requestLedger.record(text: text, isFinal: isFinal, failed: failed) else { return }
                if let text, !text.isEmpty {
                    if self.captionText.show(text, for: revision) { self.caption = self.captionText.text }
                    self.state = self.receivingState
                    self.publish(text, final: isFinal)
                }
                if isFinal { self.rollover(revision: revision, requestRevision: requestRevision) }
                else if failed && !self.rolling { self.fail() }
                // A failure during a rollover is handled by the rollover task through the ledger.
            }
        }
        let began = ContinuousClock().now
        rotationTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self, self.revision == revision, self.requestRevision == requestRevision, !self.rolling else { return }
                if self.sink.snapshot().failure != nil { self.fail(); return }
                self.onStableTick?(self.elapsed())
                if began.duration(to: ContinuousClock().now) >= .seconds(50) {
                    self.rollover(revision: revision, requestRevision: requestRevision); return
                }
            }
        }
    }
    private var receivingState: String {
        interruptedSegments == 0 ? "已收到本地识别文本；需人工比对"
            : "已收到本地识别文本；需人工比对（自动轮转中断 \(interruptedSegments) 段，未收到最终结果）"
    }
    private func elapsed() -> TimeInterval {
        let duration = sessionBegan.duration(to: ContinuousClock().now).components
        return Double(duration.seconds) + Double(duration.attoseconds) / 1e18
    }
    private func publish(_ text: String, final: Bool) {
        guard !finalSent else { return }
        sequence &+= 1
        onTranscript?(SpeechTranscript(utteranceID: epoch, sequence: sequence, text: text, isFinal: final, timestamp: elapsed()))
        if final { finalSent = true; onFinalText?(text) }
    }
    private func rollover(revision: Int, requestRevision: Int) {
        guard self.revision == revision, self.requestRevision == requestRevision, !rolling else { return }
        rolling = true; rotationTask?.cancel(); rotationTask = nil
        guard sink.beginRollover() else { fail(); return }
        requestLedger.requestEnd()
        request?.endAudio()
        let began = ContinuousClock().now
        // Capture continues into bounded memory. New Speech consumes only unsubmitted packets.
        rolloverTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var ending: SpeechRequestLedger.Ending?
            while ending == nil {
                guard !Task.isCancelled, self.revision == revision, self.requestRevision == requestRevision else { return }
                if self.sink.snapshot().failure != nil { self.fail(); return }
                // The request's own outcome decides, not the task state alone: a completed task's final result can
                // still be on its way to the main actor.
                ending = self.requestLedger.ending(taskCompleted: self.task?.state == .completed,
                                                   deadlinePassed: began.duration(to: ContinuousClock().now) >= .seconds(2))
                if ending == nil {
                    do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
                }
            }
            guard let outcome = ending, self.revision == revision, self.requestRevision == requestRevision,
                  !Task.isCancelled else { return }
            self.finishRollover(outcome, revision: revision)
        }
    }
    private func finishRollover(_ ending: SpeechRequestLedger.Ending, revision: Int) {
        switch ending {
        case .final:
            break
        case .interrupted(let unconfirmed):
            // Partial text stays partial: it was published as non-final and is never re-published as final.
            if let unconfirmed, !unconfirmed.isEmpty {
                interruptedSegments += 1
                state = "自动轮转时识别中断，最后一段未收到最终结果（共 \(interruptedSegments) 段）；该段仅为临时文本，需人工比对"
            } else {
                state = "自动轮转时识别任务未给出最终结果；无待确认文本，继续识别；需人工比对"
            }
        case .unconfirmed:
            fail(); return
        }
        if let task, task.state != .completed { draining.append(task) }
        request = nil; task = nil; rolloverTask = nil
        do { try beginRequest(revision: revision) } catch { fail() }
    }
    private func fail() {
        let bufferFailure = sink.snapshot().failure
        stop()
        if let bufferFailure { state = "音频缓存已停止：" + bufferFailure.rawValue + "；请检查后手动重启" }
        else { state = "本地识别已停止：权限、语言包、格式或识别任务错误；请检查后手动重启" }
        onFailure?()
    }
    public func stop() {
        revision &+= 1; requestRevision &+= 1
        rotationTask?.cancel(); rotationTask = nil
        rolloverTask?.cancel(); rolloverTask = nil
        let wasActive = recognizer != nil || task != nil || request != nil
        sink.stop(); request?.endAudio(); task?.cancel()
        if let task { draining.append(task) }
        request = nil; task = nil; recognizer = nil
        requestLedger = SpeechRequestLedger(); finalSent = false; rolling = false
        captionText.end(); caption = captionText.text
        // Stopping an inactive probe keeps its message (for example a failure reason).
        if wasActive { state = draining.isEmpty ? Self.stoppedState : Self.stoppingState }
    }
    /// A missing acknowledgement prevents replacement and is shown; no unbounded polling or automatic retry.
    public func waitUntilStopped() async -> Bool {
        guard task == nil else { return false }
        let revision = self.revision
        for _ in 0..<100 {
            guard self.revision == revision, !Task.isCancelled else { return false }
            draining.removeAll { $0.state == .completed }
            if draining.isEmpty {
                if state == Self.stoppingState || state == Self.unconfirmedStopState { state = Self.stoppedState }
                return true
            }
            do { try await Task.sleep(for: .milliseconds(20)) } catch { return false }
        }
        state = Self.unconfirmedStopState
        return false
    }
}

public enum ProbeError: Error { case speechUnavailable, captureUnavailable, pictureInPictureUnavailable, frameCreationFailed, operationInProgress }
#endif
