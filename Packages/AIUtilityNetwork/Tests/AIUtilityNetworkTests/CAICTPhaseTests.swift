import Foundation
import Testing
@testable import AIUtilityNetwork

// Upload refusals (N09), time-weighted sampling and phase end (N10), release outcome (L02), Stop during the
// release (L03) and plan validation (N14). Every transport here is a fake; the node address is a well-known
// public DNS resolver address that is only parsed, never contacted, and is not a China Academy of ICT node.

/// An upload connection: the node answers with `answer` once `answerAfterSends` sends (the request counts) have
/// arrived; the send numbered `failingSend` fails. Each send waits `sendDelayNanoseconds`, each read 1 ms.
private final class ScriptedUploadChannel: CAICTDataChannel, @unchecked Sendable {
    enum Answer: Sendable {
        case nothing
        case respond(String)
        case close
    }
    private enum Read { case nothing, data(Data), closed }

    private let lock = NSLock()
    private var sends = 0
    private var sentBytes = 0
    private var reply: [UInt8]
    let answer: Answer
    let answerAfterSends: Int
    let failingSend: Int?
    let sendDelayNanoseconds: UInt64

    init(answer: Answer, after answerAfterSends: Int, failingSend: Int? = nil, sendDelayNanoseconds: UInt64 = 1_000_000) {
        self.answer = answer; self.answerAfterSends = answerAfterSends
        self.failingSend = failingSend; self.sendDelayNanoseconds = sendDelayNanoseconds
        if case .respond(let text) = answer { reply = Array(text.utf8) } else { reply = [] }
    }

    var sendCount: Int { lock.lock(); defer { lock.unlock() }; return sends }
    /// Bytes of the sends that succeeded.
    var bytesSent: Int { lock.lock(); defer { lock.unlock() }; return sentBytes }

    private func noteSend(_ count: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        sends += 1
        guard sends != failingSend else { return false }
        sentBytes += count
        return true
    }

    private func read(_ maximum: Int) -> Read {
        lock.lock(); defer { lock.unlock() }
        guard sends >= answerAfterSends else { return .nothing }
        switch answer {
        case .nothing:
            return .nothing
        case .close:
            return .closed
        case .respond:
            guard !reply.isEmpty else { return .closed }
            let part = Array(reply.prefix(maximum))
            reply.removeFirst(part.count)
            return .data(Data(part))
        }
    }

    func send(_ data: Data) async throws {
        try await Task.sleep(nanoseconds: sendDelayNanoseconds)
        guard noteSend(data.count) else { throw NetworkToolError.network }
    }

    func receive(maximum: Int) async throws -> Data? {
        try await Task.sleep(nanoseconds: 1_000_000)
        switch read(maximum) {
        case .nothing: return Data()
        case .data(let data): return data
        case .closed: return nil
        }
    }
}

@Suite("CAICT upload answers")
struct CAICTUploadAnswerTests {
    private static let node = CAICTNode(id: "1", name: "", province: "", city: "", host: "1.0.0.1", port: 65499)
    private let request = CAICT.uploadRequest(node: CAICTUploadAnswerTests.node, key: "k-1", time: 1_700_000_000)

    @Test(.timeLimit(.minutes(1))) func refusedUploadStopsAndCountsNothing() async {
        let channel = ScriptedUploadChannel(answer: .respond("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n"), after: 2)
        let budget = ByteBudget(limit: 10_000_000), counter = ByteCounter()
        let request = self.request
        await #expect(throws: NetworkToolError.httpStatus(403)) {
            try await CAICTDataStream.run(channel, request: request, upload: CAICTSpeedTest.filler, counter: counter, budget: budget)
        }
        // The node said no: the bytes this connection sent are not an upload speed.
        #expect(counter.total == 0)
        // It stopped soon after the answer, far before the 10 MB budget (about 150 sends) was spent.
        #expect(channel.sendCount < 40)
        #expect(budget.used <= 10_000_000)
    }

    @Test(.timeLimit(.minutes(1))) func nodeClosingEarlyEndsTheConnection() async throws {
        let channel = ScriptedUploadChannel(answer: .close, after: 3)
        let budget = ByteBudget(limit: 10_000_000), counter = ByteCounter()
        try await CAICTDataStream.run(channel, request: request, upload: CAICTSpeedTest.filler, counter: counter, budget: budget)
        #expect(channel.sendCount < 40)
        // What was sent before the close stays counted (sent, not confirmed: the protocol has no receipt).
        #expect(counter.total > 0)
        #expect(counter.total == Int64(channel.bytesSent - request.count))
    }

    @Test(.timeLimit(.minutes(1))) func nodeClosingBeforeAnyBodyIsAFailure() async {
        // The first body send takes 50 ms; the node has already closed after the request.
        let channel = ScriptedUploadChannel(answer: .close, after: 1, sendDelayNanoseconds: 50_000_000)
        let budget = ByteBudget(limit: 10_000_000), counter = ByteCounter()
        let request = self.request
        await #expect(throws: NetworkToolError.network) {
            try await CAICTDataStream.run(channel, request: request, upload: CAICTSpeedTest.filler, counter: counter, budget: budget)
        }
        #expect(counter.total == 0)
    }

    @Test(.timeLimit(.minutes(1))) func failedSendCountsOnlyWhatWasSent() async {
        // Send 1 is the request, 2 the first 64 KB, 3 fails.
        let channel = ScriptedUploadChannel(answer: .nothing, after: 0, failingSend: 3)
        let budget = ByteBudget(limit: 10_000_000), counter = ByteCounter()
        let request = self.request
        let filler = CAICTSpeedTest.filler
        await #expect(throws: NetworkToolError.network) {
            try await CAICTDataStream.run(channel, request: request, upload: filler, counter: counter, budget: budget)
        }
        #expect(counter.total == Int64(filler.count))
        // The failed send's reservation stays used: those bytes may have left.
        #expect(budget.used == Int64(request.count + 2 * filler.count))
    }

    @Test(.timeLimit(.minutes(1))) func interimAnswerIsNotARefusal() async {
        // "100 Continue" first, then the refusal: only the final status counts.
        let channel = ScriptedUploadChannel(answer: .respond("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 403 Forbidden\r\n\r\n"), after: 2)
        let budget = ByteBudget(limit: 10_000_000), counter = ByteCounter()
        let request = self.request
        await #expect(throws: NetworkToolError.httpStatus(403)) {
            try await CAICTDataStream.run(channel, request: request, upload: CAICTSpeedTest.filler, counter: counter, budget: budget)
        }
        #expect(counter.total == 0)
    }

    @Test(.timeLimit(.minutes(1))) func earlySuccessAnswerKeepsTheBytes() async throws {
        let channel = ScriptedUploadChannel(answer: .respond("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"), after: 3)
        let budget = ByteBudget(limit: 10_000_000), counter = ByteCounter()
        try await CAICTDataStream.run(channel, request: request, upload: CAICTSpeedTest.filler, counter: counter, budget: budget)
        #expect(counter.total > 0)
        #expect(channel.sendCount < 40)
    }
}

@Suite("CAICT sampling")
struct CAICTSamplingTests {
    @Test func averageIsWeightedByTime() throws {
        // A sampler that woke late: 0.5 MB in 0.5 s (8 Mbps), then 0.5 MB in 2 s (2 Mbps). Equal weights would say
        // 5 Mbps; what moved is 1 MB in 2.5 s.
        let intervals = [CAICTInterval(start: 0, end: 0.5, bytes: 500_000), CAICTInterval(start: 0.5, end: 2.5, bytes: 500_000)]
        let summary = CAICTSpeedTest.summarize(intervals, warmup: 0)
        #expect(abs(try #require(summary.mean) - 3.2) < 1e-9)
        #expect(abs(try #require(summary.peak) - 8) < 1e-9)
        #expect(summary.samples == 2)
        // Warm-up leaves out intervals that end before it.
        let steady = CAICTSpeedTest.summarize(intervals, warmup: 1)
        #expect(abs(try #require(steady.mean) - 2) < 1e-9)
        #expect(steady.samples == 1)
        // A phase shorter than the warm-up uses everything.
        #expect(CAICTSpeedTest.summarize(intervals, warmup: 10).samples == 2)
        #expect(CAICTSpeedTest.summarize([], warmup: 0).mean == nil)
    }

    @Test func takenBackBytesLowerTheAverageAndAreNoPeak() throws {
        // An upload connection refused after 1 MB: its bytes are taken back in the next interval.
        let intervals = [CAICTInterval(start: 0, end: 1, bytes: 1_000_000), CAICTInterval(start: 1, end: 2, bytes: -1_000_000)]
        let summary = CAICTSpeedTest.summarize(intervals, warmup: 0)
        #expect(try #require(summary.mean) == 0)
        #expect(abs(try #require(summary.peak) - 8) < 1e-9)
    }
}

/// Collects values from @Sendable callbacks.
private final class Log<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Value] = []
    func append(_ value: Value) { lock.lock(); values.append(value); lock.unlock() }
    var all: [Value] { lock.lock(); defer { lock.unlock() }; return values }
}

/// One public node that always grants a session. Data connections and the release behave as configured.
private final class PhaseFake: CAICTTransport, @unchecked Sendable {
    static let host = "1.0.0.1"
    static let key = "0f8e2a6c-1-0-0-1"

    enum Download: Sendable {
        case endless
        /// Data flows for this long after the first download connection opened, then every read and every new
        /// connection fails.
        case failAfter(seconds: Double)
        /// Data flows for this long, then every read waits (until the phase is cancelled).
        case stallAfter(seconds: Double)
        case refuse
    }
    enum Upload: Sendable { case endless, refuse }
    enum Release: Sendable { case ok, status(Int), hang, fail }

    let download: Download
    let upload: Upload
    let release: Release
    let holdRelease: Bool
    let tally = ByteTally()
    let releaseReached: AsyncStream<Void>
    private let releaseReachedContinuation: AsyncStream<Void>.Continuation

    private let lock = NSLock()
    private var calls = 0
    private var releases = 0
    private var stalled = false
    private var downloadEnd: ContinuousClock.Instant?
    private var gate: CheckedContinuation<Void, Never>?
    private var gateOpen = false

    init(download: Download = .endless, upload: Upload = .endless, release: Release = .ok, holdRelease: Bool = false) {
        self.download = download; self.upload = upload; self.release = release; self.holdRelease = holdRelease
        let pair = AsyncStream.makeStream(of: Void.self)
        releaseReached = pair.stream; releaseReachedContinuation = pair.continuation
    }

    /// Every call to any transport method.
    var transportCalls: Int { lock.lock(); defer { lock.unlock() }; return calls }
    var releaseCount: Int { lock.lock(); defer { lock.unlock() }; return releases }
    private func noteCall() { lock.lock(); calls += 1; lock.unlock() }
    private func noteRelease() { lock.lock(); releases += 1; lock.unlock() }
    private var isStalled: Bool { lock.lock(); defer { lock.unlock() }; return stalled }
    fileprivate func noteStall() { lock.lock(); stalled = true; lock.unlock() }
    /// When the download data stops (set when the first download connection opens).
    private func downloadDeadline(after seconds: Double) -> ContinuousClock.Instant {
        lock.lock(); defer { lock.unlock() }
        if let downloadEnd { return downloadEnd }
        let end = ContinuousClock().now.advanced(by: .milliseconds(Int(seconds * 1000)))
        downloadEnd = end
        return end
    }
    private func install(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        let open = gateOpen
        if !open { gate = continuation }
        lock.unlock()
        if open { continuation.resume() }
    }
    func openGate() {
        lock.lock()
        gateOpen = true
        let waiting = gate
        gate = nil
        lock.unlock()
        waiting?.resume()
    }

    func fetch(_ url: URL, userAgent: String) async throws -> Data {
        noteCall()
        if url.path.hasSuffix("getIpLocSP.php") { return Data(#"203.0.113.5|["中国","示例省","示例市","","电信"]|3|电信|1"#.utf8) }
        if url.path.hasSuffix("mobilematch_many.php") {
            return Data(#"[{"hostid":"1","pname":"示例省","city":"甲市","port":"65499","hostname":"甲电信","hostip":"\#(Self.host)"}]"#.utf8)
        }
        if url.path.hasSuffix("time.php") { return Data("1700000000\n".utf8) }
        throw NetworkToolError.network
    }

    func connectTime(host: String, port: UInt16) async throws -> TimeInterval {
        noteCall()
        // Handshakes take 10 ms while data moves and 500 ms once the download has stalled.
        return isStalled ? 0.5 : 0.01
    }

    func exchange(host: String, port: UInt16, request: Data) async throws -> HTTPWire.Response {
        noteCall()
        let text = String(decoding: request, as: UTF8.self)
        if text.hasPrefix("GET /speed/dovalid?") { return HTTPWire.Response(status: 200, body: Data(("1-" + Self.key).utf8)) }
        guard text.hasPrefix("POST /speed/dovalid?key=") else { return HTTPWire.Response(status: 404, body: Data()) }
        noteRelease()
        if holdRelease {
            releaseReachedContinuation.yield()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in self.install(continuation) }
        }
        switch release {
        case .ok: return HTTPWire.Response(status: 200, body: Data())
        case .status(let code): return HTTPWire.Response(status: code, body: Data())
        case .hang:
            try await Task.sleep(nanoseconds: 60_000_000_000)
            return HTTPWire.Response(status: 200, body: Data())
        case .fail: throw NetworkToolError.network
        }
    }

    func stream(host: String, port: UInt16, request: Data, upload filler: Data?, counter: ByteCounter,
                budget: ByteBudget) async throws {
        noteCall()
        if filler != nil {
            if case .refuse = upload { throw NetworkToolError.httpStatus(403) }
            let channel = FakeDataChannel(upload: true, chunk: 0, delayNanoseconds: 5_000_000, tally: tally)
            try await CAICTDataStream.run(channel, request: request, upload: filler, counter: counter, budget: budget)
            return
        }
        let inner = FakeDataChannel(upload: false, chunk: 10_000, delayNanoseconds: 5_000_000, tally: tally)
        switch download {
        case .endless:
            try await CAICTDataStream.run(inner, request: request, upload: nil, counter: counter, budget: budget)
        case .refuse:
            throw NetworkToolError.httpStatus(403)
        case .failAfter(let seconds):
            let end = downloadDeadline(after: seconds)
            guard ContinuousClock().now < end else { throw NetworkToolError.network }
            let channel = TimedChannel(inner: inner, end: end, stall: false, fake: self)
            try await CAICTDataStream.run(channel, request: request, upload: nil, counter: counter, budget: budget)
        case .stallAfter(let seconds):
            let channel = TimedChannel(inner: inner, end: downloadDeadline(after: seconds), stall: true, fake: self)
            try await CAICTDataStream.run(channel, request: request, upload: nil, counter: counter, budget: budget)
        }
    }
}

/// A download channel that works until `end`, then fails every read or (stall) waits in every read.
private final class TimedChannel: CAICTDataChannel, @unchecked Sendable {
    let inner: FakeDataChannel
    let end: ContinuousClock.Instant
    let stall: Bool
    let fake: PhaseFake
    init(inner: FakeDataChannel, end: ContinuousClock.Instant, stall: Bool, fake: PhaseFake) {
        self.inner = inner; self.end = end; self.stall = stall; self.fake = fake
    }
    func send(_ data: Data) async throws { try await inner.send(data) }
    func receive(maximum: Int) async throws -> Data? {
        guard ContinuousClock().now >= end else { return try await inner.receive(maximum: maximum) }
        guard stall else { throw NetworkToolError.network }
        fake.noteStall()
        try await Task.sleep(nanoseconds: 60_000_000_000)
        return Data()
    }
}

@Suite("CAICT phases and release", .serialized)
struct CAICTPhaseTests {
    private let quick = CAICTPlan(latencyProbes: 2, downloadConnections: 2, uploadConnections: 2, downloadSeconds: 0.4,
                                  uploadSeconds: 0.3, warmupSeconds: 0, sampleInterval: 0.05, loadedProbeInterval: 0.05,
                                  maxTotalBytes: 10_000_000_000)

    @Test(.timeLimit(.minutes(1))) func phaseEndsWhenEveryConnectionHasGivenUp() async throws {
        // Data for 0.2 s, then every connection fails three times and gives up (about 1.2 s); uploads are refused.
        var plan = quick
        plan.downloadSeconds = 10
        plan.uploadSeconds = 10
        let fake = PhaseFake(download: .failAfter(seconds: 0.2), upload: .refuse)
        let clock = ContinuousClock()
        let start = clock.now
        let outcome = try await CAICTSpeedTest(transport: fake, plan: plan).run()
        // Neither phase waited out its 10 s once nothing was left trying.
        #expect((clock.now - start).timeInterval < 6)
        // The idle time after the failures is not averaged in: the average stays close to the rate while data moved.
        // Averaging the ~1.2 s of failures in would put it near 0.2 / 1.4 ≈ 0.14 of the peak; 0.25 keeps that case
        // failing while leaving room for scheduler jitter in the 0.2 s window (a CI run measured 0.394 once).
        let mean = try #require(outcome.result.downloadMbps)
        let peak = try #require(outcome.downloadPeakMbps)
        #expect(mean >= peak * 0.25)
        #expect(outcome.result.uploadMbps == nil)
        #expect(fake.releaseCount == 1)
    }

    @Test(.timeLimit(.minutes(1))) func probesDuringAStallAreNotLoadedLatency() async throws {
        // Data for 0.4 s, then every read waits. Handshakes take 10 ms before the stall and 500 ms after it.
        var plan = quick
        plan.downloadSeconds = 1.2
        let fake = PhaseFake(download: .stallAfter(seconds: 0.4))
        let outcome = try await CAICTSpeedTest(transport: fake, plan: plan).run()
        // Only probes made while data moved count; without that, most probes would be the 500 ms ones.
        #expect(outcome.result.loadedLatencyDownloadMilliseconds == 10)
        #expect(outcome.result.latencyMilliseconds == 10)
    }

    @Test(.timeLimit(.minutes(1))) func releaseOutcomeIsReported() async throws {
        let log = Log<CAICTRelease>()
        let ok = try await CAICTSpeedTest(transport: PhaseFake(), plan: quick).run(onRelease: { log.append($0) })
        #expect(ok.release == .released)

        let refusing = PhaseFake(release: .status(500))
        let refused = try await CAICTSpeedTest(transport: refusing, plan: quick).run(onRelease: { log.append($0) })
        #expect(refused.release == .refused(status: 500))
        #expect(refusing.releaseCount == 1)
        #expect(log.all == [.released, .refused(status: 500)])
    }

    @Test(.timeLimit(.minutes(1))) func releaseThatNeverAnswersTimesOut() async throws {
        var plan = quick
        plan.releaseTimeout = 0.3
        let fake = PhaseFake(release: .hang)
        let clock = ContinuousClock()
        let start = clock.now
        let outcome = try await CAICTSpeedTest(transport: fake, plan: plan).run()
        #expect(outcome.release == .failed(.timeout))
        #expect(fake.releaseCount == 1)
        #expect((clock.now - start).timeInterval < 10)
    }

    @Test(.timeLimit(.minutes(1))) func failedRunStillReportsTheRelease() async {
        let log = Log<CAICTRelease>()
        let fake = PhaseFake(download: .refuse, release: .fail)
        let plan = quick
        await #expect(throws: NetworkToolError.unexpectedResponse) {
            try await CAICTSpeedTest(transport: fake, plan: plan).run(onRelease: { log.append($0) })
        }
        #expect(log.all == [.failed(.network)])
        #expect(fake.releaseCount == 1)
    }

    @Test(.timeLimit(.minutes(1))) func stopDuringTheReleaseEndsAsStopped() async {
        let fake = PhaseFake(holdRelease: true)
        let phases = Log<SpeedTestProgress.Phase>()
        let releases = Log<CAICTRelease>()
        let plan = quick
        let task = Task {
            try await CAICTSpeedTest(transport: fake, plan: plan).run(progress: { phases.append($0.phase) },
                                                                      onRelease: { releases.append($0) })
        }
        for await _ in fake.releaseReached { break }
        task.cancel()
        fake.openGate()
        // The measurement had finished, but Stop came before the run returned: no result, no "finished".
        await #expect(throws: NetworkToolError.cancelled) { try await task.value }
        #expect(!phases.all.contains(.finished))
        #expect(fake.releaseCount == 1)
        #expect(releases.all == [.released])
    }

    @Test func invalidPlansAreRefusedBeforeAnyRequest() async {
        var plans: [CAICTPlan] = []
        func variant(_ change: (inout CAICTPlan) -> Void) {
            var plan = CAICTPlan()
            change(&plan)
            plans.append(plan)
        }
        variant { $0.latencyProbes = -1 }
        variant { $0.latencyProbes = 1_000 }
        variant { $0.downloadConnections = 0 }
        variant { $0.uploadConnections = 10_000 }
        variant { $0.downloadSeconds = .infinity }
        variant { $0.uploadSeconds = .nan }
        variant { $0.downloadSeconds = 0 }
        variant { $0.warmupSeconds = -1 }
        variant { $0.sampleInterval = 0 }
        variant { $0.sampleInterval = .infinity }
        variant { $0.loadedProbeInterval = .nan }
        variant { $0.maxTotalBytes = -1 }
        variant { $0.maxTotalBytes = .max }
        variant { $0.downloadShare = .nan }
        variant { $0.downloadShare = 1.5 }
        variant { $0.candidates = 0 }
        variant { $0.releaseTimeout = .infinity }
        #expect(CAICTPlan().isValid)
        #expect(quick.isValid)
        for plan in plans {
            #expect(!plan.isValid)
            let fake = PhaseFake()
            await #expect(throws: NetworkToolError.notConfigured) { try await CAICTSpeedTest(transport: fake, plan: plan).run() }
            #expect(fake.transportCalls == 0)
        }
    }
}
