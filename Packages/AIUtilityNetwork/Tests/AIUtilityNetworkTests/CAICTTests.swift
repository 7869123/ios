import Foundation
import Testing
@testable import AIUtilityNetwork

// Only made-up data: placeholder place and node names; documentation addresses (RFC 5737 / 3849) where an address
// is only formatted or must be refused. Nodes the fake engine accepts need public addresses (the node list refuses
// documentation ranges), so they use well-known public DNS resolver addresses. Every transport here is a fake:
// nothing is contacted, and none of these is a China Academy of ICT node.

@Suite("MD5")
struct MD5Tests {
    @Test func rfc1321Vectors() {
        #expect(MD5.hex("") == "d41d8cd98f00b204e9800998ecf8427e")
        #expect(MD5.hex("abc") == "900150983cd24fb0d6963f7d28e17f72")
        #expect(MD5.hex("message digest") == "f96b697d7cb7938d525a2f31aaf161d0")
        #expect(MD5.hex("The quick brown fox jumps over the lazy dog") == "9e107d9d372bb6826bd81d3542a419d6")
        #expect(MD5.hex(String(repeating: "1234567890", count: 8)) == "57edf4a22be3c955ac49da2e2107b67a")
    }

    @Test func paddingBoundaries() {
        // 55, 56 and 64 bytes: the length field fits, does not fit, and a full extra block.
        #expect(MD5.hex(String(repeating: "a", count: 55)) == "ef1772b6dff9a122358552954ad0df65")
        #expect(MD5.hex(String(repeating: "a", count: 56)) == "3b0c8ac703f828b04c6c197006d17218")
        #expect(MD5.hex(String(repeating: "a", count: 64)) == "014842d480b571495a4a0363793f7367")
    }
}

@Suite("CAICT protocol")
struct CAICTProtocolTests {
    private let node = CAICTNode(id: "80", name: "示例电信", province: "示例省", city: "示例市", host: "198.51.100.10", port: 65499)

    @Test func signature() {
        // Cross-checked with Python hashlib: md5(md5("model=Android&imei=…") + md5("stime=…&band=200&rand=12345555")).
        #expect(CAICT.token(imei: "351234567890124", time: 1_700_000_000) == "031392fbddb92a0e538f69ed57bbcc73")
    }

    @Test func deviceNumber() {
        #expect(CAICT.luhnDigit([4, 9, 0, 1, 5, 4, 2, 0, 3, 2, 3, 7, 5, 1]) == 8)
        for _ in 0..<20 {
            let imei = CAICT.randomIMEI()
            #expect(imei.count == 15 && imei.hasPrefix("35") && imei.allSatisfy(\.isNumber))
            let digits = imei.compactMap { $0.wholeNumberValue }
            #expect(CAICT.luhnDigit(Array(digits.prefix(14))) == digits[14])
        }
    }

    @Test func location() throws {
        let parsed = try #require(CAICT.location(#"203.0.113.5|["中国","示例省","示例市","","电信"]|3|电信|12345"# + "\n"))
        #expect(parsed == CAICTLocation(ip: "203.0.113.5", province: "示例省", city: "示例市", isp: "电信"))
        let fallback = try #require(CAICT.location(#"203.0.113.5|["中国","示例省","示例市"]|3|联通|1"#))
        #expect(fallback.isp == "联通")
        #expect(CAICT.location("<html>error</html>") == nil)
        #expect(CAICT.location(#"not-an-ip|["中国"]|3|电信|1"#) == nil)
    }

    @Test func nodeList() {
        // Public addresses (documentation ranges are refused since N03; see CAICTAddressPolicyTests).
        let json = #"""
        [{"hostid":"80","pname":"示例省","city":"示例市","port":"65499","hostname":"示例电信","hostip":"1.1.1.1"},
         {"hostid":"81","pname":"示例省","city":"另一市","port":65500,"hostname":"另一电信","hostip":"1.0.0.1"},
         {"hostid":"82","pname":"x","city":"y","port":"65499","hostname":"坏地址","hostip":"node.example"},
         {"hostid":"83","pname":"x","city":"y","port":"abc","hostname":"坏端口","hostip":"8.8.8.8"}]
        """#
        let nodes = CAICT.nodes(Data(json.utf8))
        #expect(nodes.map(\.host) == ["1.1.1.1", "1.0.0.1"])
        #expect(nodes.first == CAICTNode(id: "80", name: "示例电信", province: "示例省", city: "示例市", host: "1.1.1.1", port: 65499))
        #expect(nodes.last?.port == 65500)
        #expect(CAICT.nodes(Data("[]".utf8)).isEmpty)
        #expect(CAICT.nodes(Data("<html>".utf8)).isEmpty)
    }

    @Test func nodeListQuery() throws {
        let location = CAICTLocation(ip: "203.0.113.5", province: "示例省", city: "示例市", isp: "移动")
        let url = try #require(CAICT.nodeListURL(server: CAICT.controlServers[0], location: location))
        #expect(url.absoluteString.hasPrefix("https://dlcv2.cnspeedtest.cn:8443/dataServer/mobilematch_many.php?ip=203.0.113.5&network=4&province="))
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let query = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        #expect(query["province"] == "示例省")
        #expect(query["wifioper"] == "移动")
        #expect(query["mobileoperid"] == "46000")
        #expect(query["ipv6"] == "0")
        #expect(query["pkg"] == "com.cnspeedtest.globalspeed")
        #expect(CAICT.operatorID("中国电信") == "46003")
        #expect(CAICT.operatorID("联通") == "46001")
        #expect(CAICT.operatorID("广电") == "46015")
        #expect(CAICT.locationURL(server: CAICT.controlServers[0]).absoluteString == "https://dlcv2.cnspeedtest.cn:8443/dataServer/getIpLocSP.php")
    }

    @Test func grantReplies() {
        #expect(CAICT.grant("1-0f8e2a6c-1b2c-4d5e-8f90-a1b2c3d4e5f6\r\n") == .granted(key: "0f8e2a6c-1b2c-4d5e-8f90-a1b2c3d4e5f6"))
        #expect(CAICT.grant("-1-") == .rejected)
        #expect(CAICT.grant("0-busy") == .busy)
        #expect(CAICT.grant("2-") == .busy)
        #expect(CAICT.grant("1-") == .unknown)
        #expect(CAICT.grant("1-bad key&x=1") == .unknown)
        #expect(CAICT.grant("<html>403 caict</html>") == .unknown)
    }

    @Test func requests() {
        let download = String(decoding: CAICT.downloadRequest(node: node, key: "k-1", time: 1_700_000_000), as: UTF8.self)
        #expect(download.hasPrefix("GET /speed/File(1G).dl?r=1700000000&key=k-1 HTTP/1.1\r\nAccept: */*\r\nConnection: close\r\n"))
        #expect(download.hasSuffix("Host: 198.51.100.10:65499\r\n\r\n"))

        let upload = String(decoding: CAICT.uploadRequest(node: node, key: "k-1", time: 1_700_000_000), as: UTF8.self)
        #expect(upload.hasPrefix("POST /speed/doAnalsLoad.do HTTP/1.1\r\n"))
        #expect(upload.contains("\r\nKey: k-1\r\n"))
        #expect(upload.contains("\r\nContent-Type: multipart/form-data;boundary=00content0boundary00\r\n"))
        #expect(upload.contains("\r\nContent-Length: 900000000\r\n"))
        #expect(upload.hasSuffix("\r\n\r\n--00content0boundary00\r\nContent-Disposition: form-data; name=\"upload\";filename=\"SPEED_1700000000\"\r\n\r\n"))

        let session = String(decoding: CAICT.dovalidRequest(node: node, imei: "351234567890124", time: 1_700_000_000), as: UTF8.self)
        #expect(session.hasPrefix("GET /speed/dovalid?key=&flag=true&bandwidth=200&model=Android&imei=351234567890124&time=1700000000"
                                  + "&app=globalspeed&token=031392fbddb92a0e538f69ed57bbcc73&pkg=com.cnspeedtest.globalspeed HTTP/1.1\r\n"))

        let release = String(decoding: CAICT.releaseRequest(node: node, key: "k-1"), as: UTF8.self)
        #expect(release.hasPrefix("POST /speed/dovalid?key=k-1 HTTP/1.1\r\n"))
        #expect(release.contains("\r\nContent-Length: 0\r\n"))

        let v6 = CAICTNode(id: "1", name: "", province: "", city: "", host: "2001:db8::10", port: 65499)
        #expect(CAICT.hostHeader(v6) == "[2001:db8::10]:65499")
    }
}

@Suite("HTTP wire")
struct HTTPWireTests {
    @Test func contentLength() throws {
        let raw = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 5\r\n\r\nhello-extra"
        let response = try #require(HTTPWire.parse(Data(raw.utf8)))
        #expect(response.status == 200)
        #expect(response.headers["content-type"] == "text/html")
        #expect(response.body == Data("hello".utf8))
    }

    @Test func chunked() throws {
        let raw = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n1-\r\na;ext=1\r\nabcdef0123\r\n0\r\n\r\n"
        let response = try #require(HTTPWire.parse(Data(raw.utf8)))
        #expect(String(decoding: response.body, as: UTF8.self) == "1-abcdef0123")
        #expect(HTTPWire.parse(Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nff\r\nshort".utf8)) == nil)
    }

    @Test func untilClose() throws {
        let response = try #require(HTTPWire.parse(Data("HTTP/1.0 403 Forbidden\r\n\r\ncaict".utf8)))
        #expect(response.status == 403)
        #expect(response.body == Data("caict".utf8))
    }

    @Test func malformed() {
        #expect(HTTPWire.parse(Data("HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nshort".utf8)) == nil)
        #expect(HTTPWire.parse(Data("hello".utf8)) == nil)
        #expect(HTTPWire.parse(Data("SSH-2.0\r\n\r\n".utf8)) == nil)
        #expect(HTTPWire.status(ofHead: Array("HTTP/1.1 999 X\r\n".utf8)) == nil)
        #expect(HTTPWire.headerEnd(Array("ab".utf8)) == nil)
    }
}

/// In-memory nodes: `refusing` refuses sessions (answers "-1-") but has the fastest handshake, `granting` grants,
/// `slow` is slow, `unreachable` never answers a handshake.
private final class FakeCAICT: CAICTTransport, @unchecked Sendable {
    static let refusing = "1.1.1.1", granting = "1.0.0.1", slow = "8.8.8.8", unreachable = "8.8.4.4"
    static let publicNodes = [refusing, granting, slow, unreachable]
    private static let names = ["甲", "乙", "丙", "丁", "戊", "己", "庚", "辛", "壬", "癸"]

    /// Where the fake cancels the task that runs the test (simulating Stop at that moment).
    enum CancelPoint: Sendable {
        /// While fetching the server time, before any session is asked for.
        case serverTime
        /// At the first handshake probe after the key was granted (start of measuring).
        case firstProbeAfterGrant
    }

    private let lock = NSLock()
    private var releasedKeys: [String] = []
    private var releaseInCancelledTask: [Bool] = []
    private var sessionRequests: [String] = []
    private var granted = false
    private var cancelled = false
    private var grantExchangeCancelled: [Bool] = []
    private var gate: CheckedContinuation<Void, Never>?
    private var gateOpen = false
    private var connectedHosts: [String] = []
    let grantingHost: String?
    /// `hostip` values the node list returns, in order.
    let listedHosts: [String]
    /// Bytes per read on a download connection; each read and each upload send takes `tickNanoseconds`.
    let bytesPerTick: Int
    let tickNanoseconds: UInt64
    /// What the data connections actually moved.
    let tally = ByteTally()
    let cancelAt: CancelPoint?
    /// Data connections are refused (the stream fails at once), so the download moves nothing.
    let refuseStreams: Bool
    /// The granting node holds its reply until `openGate()`; `grantReached` yields its host once it is holding.
    let holdGrant: Bool
    let grantReached: AsyncStream<String>
    private let grantReachedContinuation: AsyncStream<String>.Continuation

    init(grantingHost: String? = FakeCAICT.granting, listedHosts: [String] = FakeCAICT.publicNodes, bytesPerTick: Int = 10_000,
         tickNanoseconds: UInt64 = 5_000_000, cancelAt: CancelPoint? = nil, refuseStreams: Bool = false, holdGrant: Bool = false) {
        self.grantingHost = grantingHost; self.listedHosts = listedHosts
        self.bytesPerTick = bytesPerTick; self.tickNanoseconds = tickNanoseconds
        self.cancelAt = cancelAt; self.refuseStreams = refuseStreams; self.holdGrant = holdGrant
        let pair = AsyncStream.makeStream(of: String.self)
        grantReached = pair.stream; grantReachedContinuation = pair.continuation
    }

    var released: [String] { lock.lock(); defer { lock.unlock() }; return releasedKeys }
    /// One entry per release: whether the task sending it was cancelled (it must not be).
    var releaseCancelled: [Bool] { lock.lock(); defer { lock.unlock() }; return releaseInCancelledTask }
    var asked: [String] { lock.lock(); defer { lock.unlock() }; return sessionRequests }
    /// Every host a handshake was attempted to (ranking, latency and loaded-latency probes).
    var connected: [String] { lock.lock(); defer { lock.unlock() }; return connectedHosts }
    /// One entry per granting dovalid exchange: whether its task was cancelled when the reply went back.
    var grantCancelled: [Bool] { lock.lock(); defer { lock.unlock() }; return grantExchangeCancelled }
    /// UUID-like session key (letters, digits and dashes, as the grant parser requires).
    static func key(for host: String) -> String { "0f8e2a6c-" + host.replacingOccurrences(of: ".", with: "-") }
    // NSLock may not be taken directly in async functions (Swift 6); these synchronous helpers do it.
    private func noteSession(_ host: String) { lock.lock(); sessionRequests.append(host); lock.unlock() }
    private func noteConnect(_ host: String) { lock.lock(); connectedHosts.append(host); lock.unlock() }
    private func noteRelease(_ key: String, inCancelledTask: Bool) {
        lock.lock(); releasedKeys.append(key); releaseInCancelledTask.append(inCancelledTask); lock.unlock()
    }
    private func noteGranted() { lock.lock(); granted = true; lock.unlock() }
    private var wasGranted: Bool { lock.lock(); defer { lock.unlock() }; return granted }
    private func noteGrantCancelled(_ value: Bool) { lock.lock(); grantExchangeCancelled.append(value); lock.unlock() }
    private func install(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        let open = gateOpen
        if !open { gate = continuation }
        lock.unlock()
        if open { continuation.resume() }
    }
    /// Lets a held grant reply go back.
    func openGate() {
        lock.lock()
        gateOpen = true
        let waiting = gate
        gate = nil
        lock.unlock()
        waiting?.resume()
    }
    /// Cancels the current task the first time `point` is reached.
    private func cancel(at point: CancelPoint) {
        guard cancelAt == point else { return }
        lock.lock()
        let first = !cancelled
        cancelled = true
        lock.unlock()
        if first { withUnsafeCurrentTask { (task: UnsafeCurrentTask?) -> Void in task?.cancel() } }
    }

    func fetch(_ url: URL, userAgent: String) async throws -> Data {
        #expect(userAgent.contains("CnSpeedtest"))
        if url.path.hasSuffix("getIpLocSP.php") { return Data(#"203.0.113.5|["中国","示例省","示例市","","电信"]|3|电信|1"#.utf8) }
        if url.path.hasSuffix("mobilematch_many.php") {
            let entries = listedHosts.enumerated().map { item -> String in
                let name = Self.names[item.offset % Self.names.count]
                return #"{"hostid":"\#(item.offset + 1)","pname":"示例省","city":"\#(name)市","port":"65499","hostname":"\#(name)电信","hostip":"\#(item.element)"}"#
            }
            return Data(("[" + entries.joined(separator: ",") + "]").utf8)
        }
        if url.path.hasSuffix("time.php") {
            cancel(at: .serverTime)
            return Data("1700000000\n".utf8)
        }
        throw NetworkToolError.network
    }

    func connectTime(host: String, port: UInt16) async throws -> TimeInterval {
        noteConnect(host)
        if wasGranted { cancel(at: .firstProbeAfterGrant) }
        switch host {
        case Self.refusing: return 0.005
        case Self.granting: return 0.010
        case Self.slow: return 0.050
        default: throw NetworkToolError.timeout
        }
    }

    func exchange(host: String, port: UInt16, request: Data) async throws -> HTTPWire.Response {
        let text = String(decoding: request, as: UTF8.self)
        if text.hasPrefix("GET /speed/dovalid?") {
            noteSession(host)
            #expect(text.contains("&time=1700000000&"))
            guard host == grantingHost else { return HTTPWire.Response(status: 200, body: Data("-1-".utf8)) }
            if holdGrant {
                grantReachedContinuation.yield(host)
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in self.install(continuation) }
            }
            noteGranted()
            noteGrantCancelled(Task.isCancelled)
            return HTTPWire.Response(status: 200, body: Data(("1-" + Self.key(for: host)).utf8))
        }
        if text.hasPrefix("POST /speed/dovalid?key=") {
            let key = String(text.dropFirst("POST /speed/dovalid?key=".count).prefix { $0 != " " })
            noteRelease(key, inCancelledTask: Task.isCancelled)
            return HTTPWire.Response(status: 200, body: Data(("1-" + key).utf8))
        }
        return HTTPWire.Response(status: 404, body: Data())
    }

    /// An endless stream through the production loop (`CAICTDataStream`), so the budget is enforced as on a device.
    func stream(host: String, port: UInt16, request: Data, upload filler: Data?, counter: ByteCounter,
                budget: ByteBudget) async throws {
        #expect(host == grantingHost)
        if refuseStreams { throw NetworkToolError.httpStatus(403) }
        let channel = FakeDataChannel(upload: filler != nil, chunk: bytesPerTick, delayNanoseconds: tickNanoseconds, tally: tally)
        try await CAICTDataStream.run(channel, request: request, upload: filler, counter: counter, budget: budget)
    }
}

@Suite("CAICT engine", .serialized)
struct CAICTEngineTests {
    private let quick = CAICTPlan(latencyProbes: 3, downloadConnections: 4, uploadConnections: 2, downloadSeconds: 0.5,
                                  uploadSeconds: 0.4, warmupSeconds: 0.1, sampleInterval: 0.05, loadedProbeInterval: 0.1,
                                  maxTotalBytes: 10_000_000_000)

    @Test(.timeLimit(.minutes(1))) func choosesFirstGrantingNodeAndReleasesTheKey() async throws {
        let fake = FakeCAICT()
        let stream = AsyncStream<SpeedTestProgress>.makeStream()
        let outcome = try await CAICTSpeedTest(transport: fake, plan: quick).run { update in _ = stream.continuation.yield(update) }
        stream.continuation.finish()
        var phases: [SpeedTestProgress.Phase] = []
        for await update in stream.stream where phases.last != update.phase { phases.append(update.phase) }

        #expect(fake.asked == [FakeCAICT.refusing, FakeCAICT.granting])
        #expect(fake.released == [FakeCAICT.key(for: FakeCAICT.granting)])
        #expect(outcome.node.name == "乙电信")
        #expect(outcome.location.city == "示例市")
        #expect((outcome.result.downloadMbps ?? 0) > 1)
        #expect((outcome.result.uploadMbps ?? 0) > 1)
        #expect((outcome.downloadPeakMbps ?? 0) >= (outcome.result.downloadMbps ?? 0))
        #expect(outcome.result.latencyMilliseconds == 10)
        #expect(outcome.result.stoppedByDataCap == false)
        #expect(outcome.result.bytesUsed > 0)
        #expect(phases == [.preparing, .latency, .download, .upload, .finished])
    }

    @Test(.timeLimit(.minutes(1))) func dataCapEndsEarly() async throws {
        var plan = quick
        plan.maxTotalBytes = 200_000
        plan.downloadSeconds = 5
        plan.uploadSeconds = 5
        let fake = FakeCAICT()
        let clock = ContinuousClock()
        let start = clock.now
        let outcome = try await CAICTSpeedTest(transport: fake, plan: plan).run()
        #expect(outcome.result.stoppedByDataCap)
        #expect((clock.now - start).timeInterval < 4)
        #expect(fake.released.count == 1)
        // The bytes the connections moved stay within the budget: download within its 75 % share, both together
        // within the cap, and the reported figure covers everything that moved.
        #expect(fake.tally.download <= 150_000)
        #expect(fake.tally.total <= plan.maxTotalBytes)
        #expect(outcome.result.bytesUsed <= plan.maxTotalBytes)
        #expect(outcome.result.bytesUsed >= fake.tally.total)
    }

    @Test(.timeLimit(.minutes(1))) func fastLinkWithManyConnectionsStaysWithinTheCap() async throws {
        // 8 download and 4 upload connections at 256 KB per read every 0.2 ms: gigabytes per second, so the 0.5 s
        // sampler on its own would overshoot the cap many times over.
        var plan = quick
        plan.downloadConnections = 8
        plan.uploadConnections = 4
        plan.sampleInterval = 0.5
        plan.downloadSeconds = 5
        plan.uploadSeconds = 5
        plan.maxTotalBytes = 20_000_000
        let fake = FakeCAICT(bytesPerTick: 262_144, tickNanoseconds: 200_000)
        let outcome = try await CAICTSpeedTest(transport: fake, plan: plan).run()
        #expect(outcome.result.stoppedByDataCap)
        #expect(fake.tally.download <= 15_000_000)
        #expect(fake.tally.total <= plan.maxTotalBytes)
        #expect(outcome.result.bytesUsed <= plan.maxTotalBytes)
        #expect(outcome.result.bytesUsed >= fake.tally.total)
        // Download kept to its share, so upload still had budget and produced a result.
        #expect(fake.tally.upload > 0)
        #expect(outcome.result.uploadMbps != nil)
        #expect(fake.released.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func stopReleasesTheKey() async throws {
        var plan = quick
        plan.downloadSeconds = 30
        let fake = FakeCAICT()
        let task = Task { try await CAICTSpeedTest(transport: fake, plan: plan).run() }
        try await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        await #expect(throws: NetworkToolError.cancelled) { try await task.value }
        #expect(fake.released == [FakeCAICT.key(for: FakeCAICT.granting)])
        #expect(fake.releaseCancelled == [false])
    }

    // Session clean-up: once a key is granted it is released exactly once, whatever ends the run.

    @Test(.timeLimit(.minutes(1))) func normalEndReleasesOnceOutsideTheTask() async throws {
        let fake = FakeCAICT()
        _ = try await CAICTSpeedTest(transport: fake, plan: quick).run()
        #expect(fake.released == [FakeCAICT.key(for: FakeCAICT.granting)])
        #expect(fake.releaseCancelled == [false])
    }

    @Test(.timeLimit(.minutes(1))) func stopWhileGrantIsOnTheWayReleasesOnlyTheGrantedKeyOnce() async {
        // `refusing` gives no key (nothing to release); `granting` grants, and Stop lands before its reply has been handled.
        let fake = FakeCAICT(holdGrant: true)
        let plan = quick
        let task = Task { try await CAICTSpeedTest(transport: fake, plan: plan).run() }
        for await _ in fake.grantReached { break }
        task.cancel()
        fake.openGate()
        await #expect(throws: NetworkToolError.cancelled) { try await task.value }
        #expect(fake.asked == [FakeCAICT.refusing, FakeCAICT.granting])
        // Stop did not cut the session request short, so the granted key was read and released.
        #expect(fake.grantCancelled == [false])
        #expect(fake.released == [FakeCAICT.key(for: FakeCAICT.granting)])
        #expect(fake.releaseCancelled == [false])
    }

    @Test(.timeLimit(.minutes(1))) func stopAtFirstProbeAfterGrantReleasesOnce() async {
        let fake = FakeCAICT(cancelAt: .firstProbeAfterGrant)
        let plan = quick
        let task = Task { try await CAICTSpeedTest(transport: fake, plan: plan).run() }
        await #expect(throws: NetworkToolError.cancelled) { try await task.value }
        #expect(fake.released == [FakeCAICT.key(for: FakeCAICT.granting)])
        #expect(fake.releaseCancelled == [false])
    }

    @Test(.timeLimit(.minutes(1))) func stopBeforeAnySessionAsksNoNodeAndReleasesNothing() async {
        let fake = FakeCAICT(cancelAt: .serverTime)
        let plan = quick
        let task = Task { try await CAICTSpeedTest(transport: fake, plan: plan).run() }
        await #expect(throws: NetworkToolError.cancelled) { try await task.value }
        #expect(fake.asked.isEmpty)
        #expect(fake.released.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func failedMeasurementReleasesOnce() async {
        let fake = FakeCAICT(refuseStreams: true)
        await #expect(throws: NetworkToolError.unexpectedResponse) { try await CAICTSpeedTest(transport: fake, plan: quick).run() }
        #expect(fake.released == [FakeCAICT.key(for: FakeCAICT.granting)])
        #expect(fake.releaseCancelled == [false])
    }

    // Node address policy (N03): the list may come over plain HTTP, so only public unicast addresses are used.

    @Test(.timeLimit(.minutes(1))) func nonPublicNodeListStopsBeforeAnyConnection() async {
        let fake = FakeCAICT(listedHosts: ["198.51.100.10", "203.0.113.7", "192.0.2.1", "10.0.0.1", "100.64.0.1", "127.0.0.1",
                                           "169.254.0.1", "224.0.0.1", "2001:db8::1", "fd00::1", "fe80::1", "::1",
                                           "::ffff:192.0.2.1", "node.example"])
        await #expect(throws: NetworkToolError.untrustedNode) { try await CAICTSpeedTest(transport: fake, plan: quick).run() }
        #expect(fake.connected.isEmpty)
        #expect(fake.asked.isEmpty)
        #expect(fake.released.isEmpty)
        #expect(fake.tally.total == 0)
    }

    @Test(.timeLimit(.minutes(1))) func emptyNodeListIsNoServer() async {
        let fake = FakeCAICT(listedHosts: [])
        await #expect(throws: NetworkToolError.noServer) { try await CAICTSpeedTest(transport: fake, plan: quick).run() }
        #expect(fake.connected.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func mixedNodeListConnectsOnlyToPublicNodes() async throws {
        let fake = FakeCAICT(listedHosts: ["198.51.100.10", "10.0.0.1", FakeCAICT.granting, "2001:db8::1", "fe80::1"])
        let outcome = try await CAICTSpeedTest(transport: fake, plan: quick).run()
        #expect(outcome.node.host == FakeCAICT.granting)
        #expect(Set(fake.connected) == [FakeCAICT.granting])
        #expect(fake.asked == [FakeCAICT.granting])
        #expect(fake.released == [FakeCAICT.key(for: FakeCAICT.granting)])
    }

    @Test(.timeLimit(.minutes(1))) func noGrantingNode() async {
        let fake = FakeCAICT(grantingHost: nil)
        await #expect(throws: NetworkToolError.noServer) { try await CAICTSpeedTest(transport: fake, plan: quick).run() }
        // Only the reachable nodes, fastest first, up to `candidates`.
        #expect(fake.asked == [FakeCAICT.refusing, FakeCAICT.granting, FakeCAICT.slow])
        #expect(fake.released.isEmpty)
    }
}
