// Portable caption-frame helpers (review L06). No Apple frameworks, so they are tested on Linux and macOS; how the text
// actually looks in PiP on a device is unverified (技术诊断 · 未验收).

/// Longest end of `text` that `fits` accepts, so the newest words are what the PiP frame shows. `fits` measures with the
/// real font and box (on iOS: `NSString.boundingRect`), so CJK, Latin and line wrapping are all measured, not guessed
/// from a character count. A cut start gets a leading "…"; when it cuts a Latin word (letters or digits up to the next
/// space) it moves to the next word if that still fits; CJK text is cut at any character. Every returned value was
/// accepted by `fits` (or is empty when not even one character fits). At most the last `limit` characters are
/// considered (far more than three lines of the narrowest glyphs), so a long session costs a bounded measurement.
func captionTail(_ text: String, limit: Int = 1_000, fits: (String) -> Bool) -> String {
    let characters = Array(text.suffix(max(0, limit)))
    let whole = String(characters)
    if characters.count == text.count, fits(whole) { return whole }
    func candidate(_ start: Int) -> String {
        let tail = String(characters[start...]).drop(while: \.isWhitespace)
        return tail.isEmpty ? "" : "…" + String(tail)
    }
    // `low` never fits (or is the cut-off start); `high` fits. Binary search for the earliest start that fits.
    var low = 0, high = characters.count
    if characters.count < text.count, fits(candidate(0)) { high = 0 }
    while high - low > 1 {
        let middle = (low + high) / 2
        if fits(candidate(middle)) { high = middle } else { low = middle }
    }
    let best = candidate(high)
    func latin(_ character: Character) -> Bool { character.isASCII && (character.isLetter || character.isNumber) }
    guard high > 0, !best.isEmpty, latin(characters[high - 1]), latin(characters[high]),
          let space = characters[high...].firstIndex(where: \.isWhitespace),
          characters[high..<space].allSatisfy(latin) else { return best }
    // Starts mid-word: begin at the next word instead, if one follows and it still fits.
    let atWord = candidate(space)
    return !atWord.isEmpty && fits(atWord) ? atWord : best
}

/// Runs `body` only after `lock` succeeded (0, `kCVReturnSuccess`), and unlocks exactly what was locked, also when
/// `body` throws. A failed lock throws `failure` without touching the buffer (review L06).
func withLockedBuffer(lock: () -> Int32, unlock: () -> Void, failure: any Error, _ body: () throws -> Void) throws {
    guard lock() == 0 else { throw failure }
    defer { unlock() }
    try body()
}

#if os(iOS)
import UIKit
import Combine
import AVKit
import AVFoundation

// AVKit can ask synchronous playback questions off the main actor.
private final class PlaybackState: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var paused: Bool {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); defer { lock.unlock() }; value = newValue }
    }
}

/// Renders changing caption pixels into real video sample buffers for AVKit PiP.
/// This probes platform behavior; it does not claim approval for a subtitle-only shipping app.
@available(iOS 27.0, *)
@MainActor public final class SubtitlePiPProbe: NSObject, ObservableObject,
    AVPictureInPictureSampleBufferPlaybackDelegate, AVPictureInPictureControllerDelegate {
    public let displayLayer = AVSampleBufferDisplayLayer()
    @Published public private(set) var state = "未验证"
    /// Reset to the placeholder on every stop and prepare, so a new session never redraws the previous one's text.
    public var caption = "AIUtility 字幕技术验证"
    private static let captionPlaceholder = "AIUtility 字幕技术验证"
    /// How long a stop waits for the system to confirm PiP stopped. Device timing is unverified.
    private static let stopTimeout: Duration = .seconds(3)
    private var controller: AVPictureInPictureController?
    /// The owned controller's activity from our requests and the system's callbacks.
    private var ledger = PictureInPictureLedger()
    /// The stop in progress; concurrent stops wait for it.
    private var stopping: Task<Bool, Never>?
    private var timer: Timer?
    private var timebase: CMTimebase?
    private nonisolated let playback = PlaybackState()
    private var ownsAudioSession = false
    var isStopped: Bool { controller == nil && timer == nil && !ownsAudioSession }
    public override init() { super.init(); displayLayer.videoGravity = .resizeAspect }
    public func prepare() async throws {
        guard await stop(), isStopped else { throw ProbeError.pictureInPictureUnavailable }
        do { try prepareResources() }
        catch { _ = await stop(); throw error }
    }
    private func prepareResources() throws {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { throw ProbeError.pictureInPictureUnavailable }
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
        try audio.setActive(true)
        ownsAudioSession = true
        playback.paused = false
        var timebase: CMTimebase?
        guard CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(), timebaseOut: &timebase) == noErr,
            let timebase else { throw ProbeError.frameCreationFailed }
        CMTimebaseSetTime(timebase, time: .zero); CMTimebaseSetRate(timebase, rate: 1)
        self.timebase = timebase; displayLayer.controlTimebase = timebase
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: displayLayer, playbackDelegate: self)
        self.controller = AVPictureInPictureController(contentSource: source)
        guard let controller = self.controller else { throw ProbeError.pictureInPictureUnavailable }
        controller.delegate = self
        ledger.attach(ObjectIdentifier(controller))
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                do { try self?.renderFrame() } catch { self?.state = "字幕帧生成失败" }
            }
        }
        try renderFrame()
        state = "已准备；请等待 isPictureInPicturePossible"
    }
    public func start() throws {
        guard let controller, controller.isPictureInPicturePossible,
              ledger.requestStart(ObjectIdentifier(controller)) else { throw ProbeError.pictureInPictureUnavailable }
        controller.startPictureInPicture(); state = "已请求 PiP；等待系统回调"
    }
    /// Releases PiP only after the system confirms it stopped (its stop callback, or its report that PiP is no longer
    /// active). Without that confirmation in time it returns false and keeps the controller and its delegate, so a
    /// retry can still finish; the caller keeps restart blocked meanwhile.
    @discardableResult public func stop() async -> Bool {
        if let stopping { return await stopping.value }
        let task = Task { @MainActor [self] in await performStop() }
        stopping = task
        let stopped = await task.value
        if stopping == task { stopping = nil }
        return stopped
    }
    private func performStop() async -> Bool {
        caption = Self.captionPlaceholder
        timer?.invalidate(); timer = nil
        playback.paused = true
        if let controller {
            guard await confirmStopped(controller) else {
                state = "PiP 停止 3 秒内未得到系统确认；禁止重新开始，请再次停止或结束 App，勿认定系统已释放"
                return false
            }
            controller.delegate = nil
            controller.contentSource = nil
            self.controller = nil
            ledger.detach()
        }
        displayLayer.flushAndRemoveImage()
        displayLayer.controlTimebase = nil; timebase = nil
        if ownsAudioSession {
            do {
                try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                ownsAudioSession = false
            } catch {
                state = "音频会话释放返回错误；请再次停止，勿认定系统已释放"
                return false
            }
        }
        state = "已停止；无真机结论"
        return true
    }
    private func confirmStopped(_ controller: AVPictureInPictureController) async -> Bool {
        let id = ObjectIdentifier(controller)
        var progress = ledger.requestStop(id, systemActive: controller.isPictureInPictureActive)
        guard progress != .stopped else { return true }
        controller.stopPictureInPicture(); ledger.stopCalled()
        state = "已请求停止 PiP；等待系统确认"
        let deadline = ContinuousClock.now.advanced(by: Self.stopTimeout)
        while true {
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
            progress = ledger.observe(id, systemActive: controller.isPictureInPictureActive)
            if progress == .stopped { return true }
            if progress == .callStop { controller.stopPictureInPicture(); ledger.stopCalled() }
            if ContinuousClock.now >= deadline { ledger.stopDidTimeOut(); return false }
        }
    }
    private func renderFrame() throws {
        guard !playback.paused else { return }
        if displayLayer.status == .failed { displayLayer.flush() }
        guard displayLayer.isReadyForMoreMediaData else { return }
        let width = 960, height = 240
        var pixelBuffer: CVPixelBuffer?
        // IOSurface backing: AVSampleBufferDisplayLayer / PiP may show nothing for buffers without it.
        let attributes = [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true,
                          kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()] as CFDictionary
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes, &pixelBuffer) == kCVReturnSuccess,
              let pixelBuffer else { throw ProbeError.frameCreationFailed }
        // Draw only into a buffer whose base address really is locked, and unlock it before it is enqueued (review L06).
        try withLockedBuffer(lock: { CVPixelBufferLockBaseAddress(pixelBuffer, []) },
                             unlock: { _ = CVPixelBufferUnlockBaseAddress(pixelBuffer, []) },
                             failure: ProbeError.frameCreationFailed) {
            let bitmap = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer),
                  let context = CGContext(data: base, width: width, height: height,
                    bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmap) else { throw ProbeError.frameCreationFailed }
            context.setFillColor(UIColor.black.cgColor); context.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
            context.translateBy(x: 0, y: CGFloat(height)); context.scaleBy(x: 1, y: -1)
            UIGraphicsPushContext(context)
            defer { UIGraphicsPopContext() }
            let paragraph = NSMutableParagraphStyle(); paragraph.alignment = .center; paragraph.lineBreakMode = .byWordWrapping
            let textAttributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 34),
                                                                 .foregroundColor: UIColor.white, .paragraphStyle: paragraph]
            let box = CGRect(x: 24, y: 24, width: CGFloat(width - 48), height: CGFloat(height - 48))
            let options: NSStringDrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
            // The newest words matter for live captions: draw the longest end of the text that the box really holds,
            // measured with the same font, box and options as the drawing (CJK and Latin differ in width).
            let shown = captionTail(caption) { candidate in
                let needed = (candidate as NSString).boundingRect(with: CGSize(width: box.width, height: .greatestFiniteMagnitude),
                                                                  options: options, attributes: textAttributes, context: nil)
                return needed.width <= box.width + 0.5 && needed.height <= box.height
            }
            (shown as NSString).draw(with: box, options: options, attributes: textAttributes, context: nil)
        }
        var description: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
            formatDescriptionOut: &description) == noErr, let description else { throw ProbeError.frameCreationFailed }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 2),
            presentationTimeStamp: timebase.map { CMTimebaseGetTime($0) } ?? .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
            formatDescription: description, sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
            let sample else { throw ProbeError.frameCreationFailed }
        displayLayer.enqueue(sample)
    }
    nonisolated public func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
        let identity = ObjectIdentifier(controller)
        Task { @MainActor [weak self] in
            guard let self, self.controller.map(ObjectIdentifier.init) == identity else { return }
            self.playback.paused = !playing
            self.controller?.invalidatePlaybackState()
        }
    }
    nonisolated public func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }
    nonisolated public func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool { playback.paused }
    // Fixed-resolution live captions: no seekable history or render-size-dependent source.
    nonisolated public func pictureInPictureController(_ controller: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}
    nonisolated public func pictureInPictureController(_ controller: AVPictureInPictureController, skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void) { completionHandler() }
    nonisolated public func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        let identity = ObjectIdentifier(controller)
        Task { @MainActor [weak self] in
            // Any controller but the owned one (an old, released one) is ignored.
            guard let self, let progress = self.ledger.didStart(identity) else { return }
            if progress == .callStop {
                // PiP started after our stop request: ask again; the waiting stop sees the stop callback.
                self.controller?.stopPictureInPicture(); self.ledger.stopCalled()
            } else if !self.ledger.stopRequested {
                self.state = "收到 PiP 启动回调；需人工确认跨 App 持续刷新"
            }
        }
    }
    nonisolated public func pictureInPictureController(_ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        let identity = ObjectIdentifier(controller)
        Task { @MainActor [weak self] in
            guard let self, self.ledger.failedToStart(identity) != nil, !self.ledger.stopRequested else { return }
            self.state = "PiP 启动失败"
        }
    }
    nonisolated public func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        let identity = ObjectIdentifier(controller)
        Task { @MainActor [weak self] in
            guard let self, self.ledger.didStop(identity) != nil, !self.ledger.stopRequested else { return }
            // Not our stop (that one is reported by stop()): the system or the user closed PiP.
            self.state = "PiP 已由系统或用户关闭；字幕层仍保留，可再次开始 PiP"
        }
    }
}
#endif
