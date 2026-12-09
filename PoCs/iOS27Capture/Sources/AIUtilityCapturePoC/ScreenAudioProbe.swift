#if os(iOS) && canImport(ScreenCaptureKit)
import Foundation
import Combine
import AudioToolbox
import AVFoundation
@preconcurrency import ScreenCaptureKit

public struct CaptureMetrics: Sendable {
    public let audioBuffers: Int
    public let audioSamples: Int
    public let sampleRate: Double
    public let channels: UInt32
    public let rms: Double?
}

@available(iOS 27.0, *)
private final class CaptureOutput: NSObject, SCStreamOutput, @unchecked Sendable {
    let speech: SpeechAudioSink
    /// This stream's capture generation; the sink drops packets from any other generation.
    let generation: UUID
    let publish: @Sendable (CaptureMetrics) -> Void
    // Confined to the serial sampleHandlerQueue.
    private var buffers = 0
    private var samples = 0
    init(speech: SpeechAudioSink, generation: UUID, publish: @escaping @Sendable (CaptureMetrics) -> Void) {
        self.speech = speech; self.generation = generation; self.publish = publish
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, CMSampleBufferIsValid(buffer), CMSampleBufferDataIsReady(buffer) else { return }
        buffers += 1; samples += CMSampleBufferGetNumSamples(buffer)
        speech.append(buffer, capture: generation)
        if buffers == 1 || buffers % 30 == 0 {
            let description = CMSampleBufferGetFormatDescription(buffer).flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0) }?.pointee
            publish(CaptureMetrics(audioBuffers: buffers, audioSamples: samples,
                sampleRate: description?.mSampleRate ?? 0, channels: description?.mChannelsPerFrame ?? 0,
                rms: Self.rms(buffer, format: description)))
        }
    }
    private static func rms(_ sample: CMSampleBuffer, format: AudioStreamBasicDescription?) -> Double? {
        guard let format, format.mFormatID == kAudioFormatLinearPCM,
              format.mBitsPerChannel == 32, format.mFormatFlags & kAudioFormatFlagIsFloat != 0 else { return nil }
        var needed = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, bufferListSizeNeededOut: &needed,
            bufferListOut: nil, bufferListSize: 0, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: 0, blockBufferOut: nil)
        guard needed >= MemoryLayout<AudioBufferList>.size else { return nil }
        let memory = UnsafeMutableRawPointer.allocate(byteCount: needed, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { memory.deallocate() }
        let list = memory.bindMemory(to: AudioBufferList.self, capacity: 1)
        var retained: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, bufferListSizeNeededOut: nil,
            bufferListOut: list, bufferListSize: needed, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: 0, blockBufferOut: &retained) == noErr else { return nil }
        var sum = 0.0; var count = 0
        for audio in UnsafeMutableAudioBufferListPointer(list) {
            guard let data = audio.mData else { continue }
            let values = data.assumingMemoryBound(to: Float.self)
            for index in 0..<(Int(audio.mDataByteSize) / 4) {
                let value = Double(values[index]); sum += value * value; count += 1
            }
        }
        return count > 0 ? sqrt(sum / Double(count)) : nil
    }
}

@available(iOS 27.0, *)
@MainActor public final class ScreenAudioProbe: NSObject, ObservableObject {
    @Published public private(set) var state = "未验证：等待系统选择器"
    @Published public private(set) var metrics: CaptureMetrics?
    private var stream: SCStream?
    private var output: CaptureOutput?
    private let speech: LocalSpeechProbe
    private let queue = DispatchQueue(label: "com.aiutility.poc.audio")
    private let lifecycle = ProbeLifecycle()
    private var callbacks: CaptureCallbacks?
    private var pickerRegistered = false
    private var starting = false
    private var startTask: Task<Void, Never>?
    /// Whether stopCapture is still owed for the current stream: only after a successful startCapture and before the
    /// system confirmed termination. stopCapture on a stream that never started or that the system already stopped
    /// returns an error, which used to leave the probe stuck in releaseFailed with no way to restart.
    private var stopLedger = CaptureStopLedger()
    /// Generation of the stream allowed to feed speech; detached when the stream is released.
    private var captureGeneration: UUID?
    /// Release waits this long for a pending startCapture and for stopCapture. Neither system call has its own
    /// deadline, and cancelling a Swift task does not make the framework return. Device timing is unverified.
    private static let startWaitTimeout: Duration = .seconds(5)
    private static let stopCallTimeout: Duration = .seconds(5)
    /// A stopCapture call still in flight (its wait may have timed out). A retry waits on it instead of calling again.
    private var stopCall: Task<Bool, Never>?
    /// System calls whose late return already finishes the release; one watcher per call.
    private var watchedStart: Task<Void, Never>?
    private var watchedStop: Task<Bool, Never>?
    var isStopped: Bool { lifecycle.phase == .idle }
    var onTermination: (() async -> Void)?
    public init(speech: LocalSpeechProbe) { self.speech = speech; super.init() }
    public func presentPicker() {
        guard let session = lifecycle.begin() else { return }
        metrics = nil
        let callbacks = CaptureCallbacks(owner: self, session: session)
        self.callbacks = callbacks
        let picker = SCContentSharingPicker.shared
        var configuration = SCContentSharingPickerConfiguration()
        configuration.showsMicrophoneControl = false
        configuration.showsCameraControl = false
        picker.defaultConfiguration = configuration
        picker.add(callbacks); pickerRegistered = true; picker.isActive = true
        state = "请选择整个屏幕；本操作需要系统授权"
        picker.present()
    }
    fileprivate func update(filter: SCContentFilter, stream source: ObjectIdentifier?, session: UInt64) {
        guard lifecycle.accepts(session), source == nil || source == stream.map(ObjectIdentifier.init), !starting else { return }
        if stream != nil {
            // SCStream.updateContentFilter is unavailable on iOS (iOS 27.1 SDK); ignore range changes while capturing.
            state = "采集中忽略范围更新；如需更换范围请先停止"
            return
        }
        starting = true
        startTask = Task { @MainActor [weak self] in await self?.start(filter: filter, session: session) }
    }
    private func start(filter: SCContentFilter, session: UInt64) async {
        guard lifecycle.accepts(session) else { return }
        defer { if lifecycle.revision == session { starting = false } }
        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = 48_000
        configuration.channelCount = 1
        configuration.width = 16; configuration.height = 16
        // minimumFrameInterval is unavailable on iOS (iOS 27.1 SDK); screen frames are discarded anyway.
        let generation = speech.sink.attachCapture()
        captureGeneration = generation
        let output = CaptureOutput(speech: speech.sink, generation: generation) { [weak self] metrics in
            Task { @MainActor [weak self] in
                guard let self, self.lifecycle.accepts(session) else { return }
                self.metrics = metrics
            }
        }
        let stream = SCStream(filter: filter, configuration: configuration, delegate: callbacks)
        self.output = output; self.stream = stream
        stopLedger.attach(stream: ObjectIdentifier(stream), session: session)
        do {
            // iOS sample uses a screen output on every stream. Screen frames are discarded.
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
            try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: queue)
            try await stream.startCapture()
            // A system termination that arrived while startCapture was pending stays recorded.
            stopLedger.didStart(stream: ObjectIdentifier(stream), session: session)
            // stop() owns this stream and waits for this task before stopping it exactly once.
            guard lifecycle.accepts(session), !Task.isCancelled else { return }
            lifecycle.didStart(session)
            state = "startCapture 已返回；跨 App 音频仍需核验"
        } catch {
            // Do not await our own startTask from inside it. A separate termination task owns cleanup.
            Task { @MainActor [weak self] in
                await self?.terminate(session: session, source: nil, message: "采集启动失败；检查权限、SDK 和签名")
            }
        }
    }
    public func stop() async {
        await lifecycle.stop { [self] in await release() }
    }
    private func release() async -> Bool {
        let picker = SCContentSharingPicker.shared
        if pickerRegistered, let callbacks { picker.remove(callbacks) }
        pickerRegistered = false
        picker.isActive = false
        let session = lifecycle.revision
        let stoppingOutput = output
        let stoppingCallbacks = callbacks
        if let pendingStart = startTask {
            pendingStart.cancel()
            guard await waitForValue(of: pendingStart, timeout: Self.startWaitTimeout) != nil else {
                // startCapture may still return and start the stream: keep owning it and finish the stop then.
                state = "startCapture 5 秒内未返回；保留采集所有权并禁止重新开始；返回后会自动继续停止，也可再次停止"
                if watchedStart != pendingStart {
                    watchedStart = pendingStart
                    finishReleaseWhenReturned(pendingStart, session: session)
                }
                return false
            }
            if startTask == pendingStart { startTask = nil }
        }
        // Skipped when the system already confirmed this stream's termination; called once after a late start.
        if let stoppingStream = stream, stopLedger.needsStopCall {
            let call = stopCall ?? makeStopCall(stoppingStream, session: session)
            stopCall = call
            guard let returnedNormally = await waitForValue(of: call, timeout: Self.stopCallTimeout) else {
                // The call keeps running and keeps the stream; a retry waits on this same call.
                state = "stopCapture 5 秒内未返回；保留采集所有权并禁止重新开始；系统返回后会自动完成释放，也可再次停止"
                if watchedStop != call {
                    watchedStop = call
                    finishReleaseWhenReturned(call, session: session)
                }
                return false
            }
            if stopCall == call { stopCall = nil }
            // Confirmation that arrived while the call was in flight completes the release without a retry.
            guard returnedNormally || stopLedger.releasedDespiteStopError else {
                // Keep ownership and block a replacement stream until an explicit stop retry succeeds.
                state = "stopCapture 返回错误；禁止重新开始，请再次停止或结束 App，勿认定系统已释放"
                return false
            }
        }
        stopCall = nil
        stopLedger.detach()
        if let captureGeneration { speech.sink.detachCapture(captureGeneration) }
        captureGeneration = nil
        withExtendedLifetime((stoppingOutput, stoppingCallbacks)) {}
        stream = nil; output = nil; callbacks = nil
        starting = false
        state = "已停止；无真机结论"
        return true
    }
    private func makeStopCall(_ stream: SCStream, session: UInt64) -> Task<Bool, Never> {
        let identity = ObjectIdentifier(stream)
        return Task { @MainActor [weak self] in
            do {
                try await stream.stopCapture()
                // Recorded even after the wait timed out; an older stream or session never matches a newer one.
                self?.stopLedger.stopCallDidSucceed(stream: identity, session: session)
                return true
            } catch {
                return false
            }
        }
    }
    /// A system call that outlived its deadline still owns the stream. When it returns, finish the release the user
    /// already asked for (once, and only while this session's release is still failed), then let PoCSession finish
    /// its own failed release. A restart stays blocked until then.
    private func finishReleaseWhenReturned<Value: Sendable>(_ call: Task<Value, Never>, session: UInt64) {
        Task { @MainActor [weak self] in
            _ = await call.value
            guard let self else { return }
            let notify = self.onTermination
            guard await self.lifecycle.retryFailedRelease(session, release: { [self] in await self.release() }),
                  self.lifecycle.revision == session else { return }
            await notify?()
        }
    }
    fileprivate func terminate(session: UInt64, source: ObjectIdentifier?, message: String,
                               streamAlreadyStopped: Bool = false) async {
        // Record the system's termination of this exact stream in every phase (also while starting or stopping), so
        // neither a late startCapture result nor the stop state can hide it. An older stream no longer matches.
        var confirmed = false
        if streamAlreadyStopped, let source { confirmed = stopLedger.systemDidStop(stream: source, session: session) }
        // stopCapture failed earlier (releaseFailed) and the system now confirms this exact stream stopped: finish the
        // release without another user stop. The ledger skips stopCapture for a confirmed stream, so the retry
        // succeeds and shows the ordinary stopped state. Other phases fall through to the existing handling.
        let lateNotify = onTermination
        if await lifecycle.finishFailedRelease(session, systemConfirmed: confirmed, release: { [self] in await release() }) {
            guard lifecycle.revision == session else { return }
            // PoCSession finishes its own failed release now that capture is stopped.
            await lateNotify?()
            return
        }
        guard lifecycle.accepts(session), source == nil || source == stream.map(ObjectIdentifier.init) else { return }
        let notify = onTermination
        await stop()
        // stop() keeps restart blocked until release finishes. No stale callback may stop a newer session.
        guard lifecycle.revision == session else { return }
        await notify?()
        if lifecycle.revision == session, lifecycle.phase == .idle { state = message }
    }
}

/// A distinct observer/delegate per session carries the identity even for picker callbacks with nil streams.
@available(iOS 27.0, *)
@MainActor private final class CaptureCallbacks: NSObject, SCContentSharingPickerObserver, SCStreamDelegate {
    private weak var owner: ScreenAudioProbe?
    private let session: UInt64
    @MainActor init(owner: ScreenAudioProbe, session: UInt64) {
        self.owner = owner; self.session = session
    }
    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        let identity = stream.map(ObjectIdentifier.init)
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.owner?.update(filter: filter, stream: identity, session: self.session)
        }
    }
    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        terminate(stream: stream, message: "系统选择器已取消")
    }
    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        terminate(stream: nil, message: "系统选择器启动失败")
    }
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        terminate(stream: stream, message: "系统终止采集；需人工检查中断原因", streamAlreadyStopped: true)
    }
    nonisolated private func terminate(stream: SCStream?, message: String, streamAlreadyStopped: Bool = false) {
        let identity = stream.map(ObjectIdentifier.init)
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.owner?.terminate(session: self.session, source: identity, message: message,
                                        streamAlreadyStopped: streamAlreadyStopped)
        }
    }
}
#endif
