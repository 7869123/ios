import Foundation

/// Where the China Academy of ICT control server places this connection.
public struct CAICTLocation: Sendable, Equatable {
    public let ip: String
    public let province: String
    public let city: String
    /// Carrier name as the server reports it (电信 / 联通 / 移动 / 广电 ...).
    public let isp: String
}

/// One test node from the node list.
public struct CAICTNode: Sendable, Equatable, Identifiable {
    public let id: String
    /// Display name such as "城市+运营商".
    public let name: String
    public let province: String
    public let city: String
    public let host: String
    public let port: UInt16
}

/// China Academy of ICT「全球网测」speed test. Unofficial interface: no documentation and no compatibility
/// promise. Request formats follow open-source reimplementations and were checked against the live servers by
/// the owner (2026-11-21); the app's real concurrency and latency method are not confirmed. See NETWORK_TOOLS.md.
public enum CAICT {
    /// HTTPS first; the two plain-HTTP fallbacks go over the raw TCP client.
    public static let controlServers: [URL] = [
        URL(string: "https://dlcv2.cnspeedtest.cn:8443")!,
        URL(string: "http://dlc.duoweisoft.com:8096")!,
        URL(string: "http://dlcv2.duoweisoft.com:8088")!,
    ]
    public static let timeURL = URL(string: "http://dlc.duoweisoft.com:8096/dataServer/time.php")!
    /// The interface only answers its own client: these identify requests as the official Android app.
    static let controlUserAgent = "Dalvik/2.1.0 (Linux; U; Android 13; CnSpeedtest Build/Android)"
    static let downloadUserAgent = "Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/100.0.4896.60 Safari/537.36"
    static let uploadUserAgent = "Dalvik/1.6.0 (Linux; U; Android 4.2.2; GT-I9505 Build/JDQ39)"
    static let package = "com.cnspeedtest.globalspeed"
    static let bandwidth = 200
    static let uploadBoundary = "00content0boundary00"
    /// Upload body length declared to the node; a connection never sends more than this.
    public static let uploadDeclaredLength: Int64 = 900_000_000

    public static func locationURL(server: URL) -> URL { server.appendingPathComponent("dataServer/getIpLocSP.php") }

    /// `{ip}|["中国","{省}","{市}","","{运营商}"]|3|{运营商}|{数字}`.
    public static func location(_ text: String) -> CAICTLocation? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2 else { return nil }
        let ip = parts[0].trimmingCharacters(in: .whitespaces)
        guard IPAddressText.family(ip) != nil,
              let fields = (try? JSONSerialization.jsonObject(with: Data(parts[1].utf8))) as? [Any] else { return nil }
        func field(_ index: Int) -> String {
            guard index < fields.count, let value = fields[index] as? String else { return "" }
            return clean(value)
        }
        var isp = field(4)
        if isp.isEmpty, parts.count >= 4 { isp = clean(parts[3]) }
        return CAICTLocation(ip: ip, province: field(1), city: field(2), isp: isp)
    }

    /// JSON array of {hostid, pname, city, port, hostname, hostip}. Only entries whose `hostip` is a public unicast
    /// IP literal (`IPLiteral.isPublicUnicast`) with a non-zero port are kept; the host is stored in canonical form.
    public static func nodes(_ data: Data) -> [CAICTNode] { nodeDirectory(data).nodes }

    /// The accepted nodes, and how many entries named an address the policy refuses (host names, private,
    /// loopback, link-local, CGNAT, multicast, reserved or documentation ranges ...). The list may come over plain
    /// HTTP, so it decides nothing about where this app connects beyond these checked literals.
    static func nodeDirectory(_ data: Data) -> (nodes: [CAICTNode], rejected: Int) {
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return ([], 0) }
        var out: [CAICTNode] = []
        var rejected = 0
        for entry in list.prefix(30) {
            func text(_ key: String) -> String? {
                if let value = entry[key] as? String { return value }
                if let value = entry[key] as? Int { return String(value) }
                return nil
            }
            // An entry without any address is malformed, not a refused address: it is only skipped.
            guard let hostText = text("hostip") else { continue }
            guard let address = IPLiteral(hostText.trimmingCharacters(in: .whitespaces)), address.isPublicUnicast else {
                rejected += 1
                continue
            }
            guard let portText = text("port"), let port = UInt16(portText.trimmingCharacters(in: .whitespaces)), port > 0 else { continue }
            let host = address.text
            out.append(CAICTNode(id: clean(text("hostid") ?? host), name: clean(text("hostname") ?? ""), province: clean(text("pname") ?? ""),
                                 city: clean(text("city") ?? ""), host: host, port: port))
        }
        return (out, rejected)
    }

    /// The single target check before any connection to a node: a public unicast IP literal and a non-zero port.
    static func allowsConnection(to node: CAICTNode) -> Bool {
        node.port > 0 && (IPLiteral(node.host)?.isPublicUnicast ?? false)
    }

    public static func nodeListURL(server: URL, location: CAICTLocation) -> URL? {
        guard var components = URLComponents(url: server.appendingPathComponent("dataServer/mobilematch_many.php"),
                                             resolvingAgainstBaseURL: false) else { return nil }
        components.queryItems = [
            URLQueryItem(name: "ip", value: location.ip),
            URLQueryItem(name: "network", value: "4"),
            URLQueryItem(name: "province", value: location.province),
            URLQueryItem(name: "city", value: location.city),
            URLQueryItem(name: "wifioper", value: location.isp),
            URLQueryItem(name: "mobileoperid", value: operatorID(location.isp)),
            URLQueryItem(name: "ipv6", value: IPAddressText.family(location.ip) == .v6 ? "1" : "0"),
            URLQueryItem(name: "model", value: "Android"),
            URLQueryItem(name: "pkg", value: package),
        ]
        return components.url
    }

    static func operatorID(_ isp: String) -> String {
        if isp.contains("联通") { return "46001" }
        if isp.contains("移动") { return "46000" }
        if isp.contains("广电") { return "46015" }
        return "46003"
    }

    /// md5(md5("model=Android&imei=…") + md5("stime=…&band=…&rand=12345555")), lower-case hex.
    public static func token(imei: String, time: Int) -> String {
        let first = MD5.hex("model=Android&imei=" + imei)
        let second = MD5.hex("stime=\(time)&band=\(bandwidth)&rand=12345555")
        return MD5.hex(first + second)
    }

    /// A made-up device number in the format the server checks (15 digits, "35" prefix, Luhn check digit).
    /// Generated per test; nothing about this device is sent.
    public static func randomIMEI() -> String {
        var digits = [3, 5] + (0..<12).map { _ in Int.random(in: 0...9) }
        digits.append(luhnDigit(digits))
        return digits.map(String.init).joined()
    }

    static func luhnDigit(_ digits: [Int]) -> Int {
        var sum = 0
        for (index, digit) in digits.enumerated() {
            if index % 2 == 1 {
                let doubled = digit * 2
                sum += doubled > 9 ? doubled - 9 : doubled
            } else {
                sum += digit
            }
        }
        return (10 - sum % 10) % 10
    }

    public enum Grant: Sendable, Equatable {
        case granted(key: String)
        /// Node busy ("0-") or asks to retry ("2-").
        case busy
        /// Parameters or signature refused ("-1-"); bad nodes answer this too.
        case rejected
        case unknown
    }

    public static func grant(_ body: String) -> Grant {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("-1") { return .rejected }
        if text.hasPrefix("1-") {
            let key = String(text.dropFirst(2))
            let allowed = !key.isEmpty && key.count <= 64 && key.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
            return allowed ? .granted(key: key) : .unknown
        }
        if text.hasPrefix("0-") || text.hasPrefix("2-") { return .busy }
        return .unknown
    }

    static func dovalidRequest(node: CAICTNode, imei: String, time: Int) -> Data {
        let query = "key=&flag=true&bandwidth=\(bandwidth)&model=Android&imei=\(imei)&time=\(time)&app=globalspeed"
            + "&token=\(token(imei: imei, time: time))&pkg=\(package)"
        return HTTPWire.request("GET", "/speed/dovalid?" + query, headers: [
            ("Host", hostHeader(node)), ("User-Agent", controlUserAgent), ("Accept", "*/*"), ("Connection", "close"),
        ])
    }

    static func releaseRequest(node: CAICTNode, key: String) -> Data {
        HTTPWire.request("POST", "/speed/dovalid?key=" + key, headers: [
            ("Host", hostHeader(node)), ("User-Agent", controlUserAgent), ("Content-Length", "0"), ("Connection", "close"),
        ])
    }

    static func downloadRequest(node: CAICTNode, key: String, time: Int) -> Data {
        HTTPWire.request("GET", "/speed/File(1G).dl?r=\(time)&key=" + key, headers: [
            ("Accept", "*/*"), ("Connection", "close"), ("User-Agent", downloadUserAgent), ("Host", hostHeader(node)),
        ])
    }

    /// Headers and the multipart preamble; the body bytes that follow are streamed by the transport.
    static func uploadRequest(node: CAICTNode, key: String, time: Int) -> Data {
        let preamble = "--\(uploadBoundary)\r\nContent-Disposition: form-data; name=\"upload\";filename=\"SPEED_\(time)\"\r\n\r\n"
        return HTTPWire.request("POST", "/speed/doAnalsLoad.do", headers: [
            ("Connection", "close"), ("Cache-Control", "no-cache"), ("Charset", "UTF-8"), ("Key", key),
            ("Content-Type", "multipart/form-data;boundary=\(uploadBoundary)"), ("User-Agent", uploadUserAgent),
            ("Host", hostHeader(node)), ("Accept-Encoding", "gzip"), ("Content-Length", String(uploadDeclaredLength)),
        ], body: Data(preamble.utf8))
    }

    static func hostHeader(_ node: CAICTNode) -> String {
        (IPAddressText.family(node.host) == .v6 ? "[" + node.host + "]" : node.host) + ":\(node.port)"
    }

    /// Server text shown in the app: printable, short.
    static func clean(_ value: String) -> String {
        String(value.trimmingCharacters(in: .whitespacesAndNewlines).filter { !$0.isNewline && $0 != "\u{0}" }.prefix(40))
    }
}

/// Application-layer bytes one transfer phase may move on its data connections, shared by all of them: HTTP
/// request bytes sent (headers, multipart preamble, upload body) and response bytes read (status line, headers,
/// body). Every connection reserves before it sends or reads a chunk and reads at most what it reserved, so the
/// total never exceeds the limit however many connections run or how fast the link is. This is application data,
/// not billed traffic: TCP/IP headers, retransmissions, control-server requests, handshake probes and whatever a
/// node had already sent into the system's receive buffer when a connection is closed are not counted, so the
/// traffic a carrier bills is somewhat higher than this figure.
/// Once nothing is left (a `reserve` finds the budget empty, or a request no longer fits in `reserveAll`) the budget
/// closes: no connection gets anything more (bytes given back afterwards only correct `used`), so every connection
/// stops instead of reading on or reconnecting for crumbs that other connections give back.
public final class ByteBudget: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int64
    private var available: Int64
    private var closed = false
    public init(limit: Int64) {
        self.limit = max(0, limit); available = max(0, limit)
    }

    /// Takes up to `wanted` bytes and returns how many were granted (0 once nothing is left). Granted bytes count
    /// as used unless given back with `refund`.
    public func reserve(_ wanted: Int) -> Int {
        guard wanted > 0 else { return 0 }
        lock.lock(); defer { lock.unlock() }
        guard !closed, available > 0 else {
            closed = true
            return 0
        }
        let granted = min(Int64(wanted), available)
        available -= granted
        return Int(granted)
    }

    /// Takes exactly `bytes`, or nothing (false) when less is left.
    public func reserveAll(_ bytes: Int) -> Bool {
        guard bytes >= 0 else { return false }
        lock.lock(); defer { lock.unlock() }
        guard !closed, Int64(bytes) <= available else {
            closed = true
            return false
        }
        available -= Int64(bytes)
        return true
    }

    /// Gives back the part of a reservation that was not sent or did not arrive.
    public func refund(_ bytes: Int) {
        guard bytes > 0 else { return }
        lock.lock(); available = min(limit, available + Int64(bytes)); lock.unlock()
    }

    /// Bytes reserved and not given back. Once every connection has stopped, the bytes the phase moved.
    public var used: Int64 {
        lock.lock(); defer { lock.unlock() }
        return limit - available
    }

    /// Nothing more will be handed out: connections stop instead of reading or sending more.
    public var isExhausted: Bool {
        lock.lock(); defer { lock.unlock() }
        return closed || available <= 0
    }
}

/// Running total shared by the transfer connections and the sampler.
public final class ByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64 = 0
    public init() {}
    public func add(_ bytes: Int) {
        lock.lock(); value += Int64(bytes); lock.unlock()
    }
    public var total: Int64 {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}

private final class LatencyLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []
    func append(_ value: Double) { lock.lock(); values.append(value); lock.unlock() }
    var all: [Double] {
        lock.lock(); defer { lock.unlock() }
        return values
    }
}

/// The wire side of the CAICT test (raw TCP on Apple platforms; a fake in tests).
public protocol CAICTTransport: Sendable {
    /// Control-plane GET (HTTPS through URLSession, plain HTTP through the raw client); body of a 200 answer.
    func fetch(_ url: URL, userAgent: String) async throws -> Data
    /// TCP handshake time to a node.
    func connectTime(host: String, port: UInt16) async throws -> TimeInterval
    /// One small request on a new connection, read until the node closes it.
    func exchange(host: String, port: UInt16, request: Data) async throws -> HTTPWire.Response
    /// Sends `request`, then counts response body bytes (download, `filler` nil) or keeps sending `filler`
    /// (upload) into `counter`, until cancelled, the node closes, the declared upload length is reached, or
    /// `budget` is spent. Every byte sent or read is reserved from `budget` first (`CAICTDataStream.run`).
    func stream(host: String, port: UInt16, request: Data, upload filler: Data?, counter: ByteCounter,
                budget: ByteBudget) async throws
}

/// The byte-moving side of one open data connection (raw TCP on Apple platforms, a fake in tests).
protocol CAICTDataChannel: Sendable {
    func send(_ data: Data) async throws
    /// Next bytes (at most `maximum`), an empty chunk when nothing new arrived yet, nil once the peer closed.
    func receive(maximum: Int) async throws -> Data?
}

/// One data connection's transfer under a shared `ByteBudget`: nothing is sent or read without a reservation,
/// and the connection ends as soon as the budget has nothing left.
enum CAICTDataStream {
    static let headLimit = 16_384
    static let readChunk = 262_144

    static func run(_ channel: some CAICTDataChannel, request: Data, upload filler: Data?, counter: ByteCounter,
                    budget: ByteBudget) async throws {
        // The request itself (headers, and the multipart preamble for upload) is application data too.
        guard budget.reserveAll(request.count) else { return }
        try await channel.send(request)
        if let filler, !filler.isEmpty {
            let preamble = Int64(request.count - (HTTPWire.headerEnd([UInt8](request)) ?? request.count))
            var sent = preamble
            while !Task.isCancelled && sent + Int64(filler.count) <= CAICT.uploadDeclaredLength {
                let granted = budget.reserve(filler.count)
                guard granted > 0 else { return }
                // Reserved bytes stay counted even if the send fails: they may have left already.
                try await channel.send(granted == filler.count ? filler : filler.prefix(granted))
                sent += Int64(granted)
                counter.add(granted)
                if granted < filler.count { return }
            }
            return
        }
        // Download: check the status line first (a refused key answers 403 with a short page), then count body bytes.
        var head: [UInt8] = []
        while true {
            let granted = budget.reserve(headLimit)
            guard granted > 0 else { return }
            guard let chunk = try await receive(channel, granted: granted, budget: budget) else { throw NetworkToolError.unexpectedResponse }
            head += chunk
            if let end = HTTPWire.headerEnd(head) {
                let code = HTTPWire.status(ofHead: head) ?? 0
                guard code == 200 else { throw NetworkToolError.httpStatus(code) }
                counter.add(head.count - end)
                break
            }
            guard head.count <= headLimit else { throw NetworkToolError.unexpectedResponse }
        }
        while !Task.isCancelled {
            let granted = budget.reserve(readChunk)
            guard granted > 0 else { return }
            guard let chunk = try await receive(channel, granted: granted, budget: budget) else { return }
            counter.add(chunk.count)
        }
    }

    /// Reads at most the `granted` (reserved) bytes and gives back the part that did not arrive.
    private static func receive(_ channel: some CAICTDataChannel, granted: Int, budget: ByteBudget) async throws -> Data? {
        let chunk: Data?
        do {
            chunk = try await channel.receive(maximum: granted)
        } catch {
            budget.refund(granted)
            throw error
        }
        guard let chunk else {
            budget.refund(granted)
            return nil
        }
        // A channel never returns more than asked; if one did, the excess is not taken into account or counted.
        let accepted = chunk.count > granted ? chunk.prefix(granted) : chunk
        budget.refund(granted - accepted.count)
        return accepted
    }
}

public struct CAICTPlan: Sendable {
    public var latencyProbes: Int
    public var downloadConnections: Int
    public var uploadConnections: Int
    public var downloadSeconds: TimeInterval
    public var uploadSeconds: TimeInterval
    /// Slow start: intervals before this are left out of the average (unless the test ended earlier).
    public var warmupSeconds: TimeInterval
    public var sampleInterval: TimeInterval
    public var loadedProbeInterval: TimeInterval
    /// Both directions together; download may use this share, upload gets what is left. Application-layer bytes
    /// on the data connections, reserved before every chunk (`ByteBudget`), so it is never exceeded.
    public var maxTotalBytes: Int64
    public var downloadShare: Double
    /// Nodes tried for a session, fastest handshake first.
    public var candidates: Int

    public init(latencyProbes: Int = 8, downloadConnections: Int = 8, uploadConnections: Int = 4,
                downloadSeconds: TimeInterval = 10, uploadSeconds: TimeInterval = 8, warmupSeconds: TimeInterval = 2,
                sampleInterval: TimeInterval = 0.5, loadedProbeInterval: TimeInterval = 0.5,
                maxTotalBytes: Int64 = 300_000_000, downloadShare: Double = 0.75, candidates: Int = 4) {
        self.latencyProbes = latencyProbes; self.downloadConnections = downloadConnections
        self.uploadConnections = uploadConnections; self.downloadSeconds = downloadSeconds
        self.uploadSeconds = uploadSeconds; self.warmupSeconds = warmupSeconds; self.sampleInterval = sampleInterval
        self.loadedProbeInterval = loadedProbeInterval; self.maxTotalBytes = maxTotalBytes
        self.downloadShare = downloadShare; self.candidates = candidates
    }
}

public struct CAICTOutcome: Sendable, Equatable {
    public let result: SpeedTestResult
    public let node: CAICTNode
    public let location: CAICTLocation
    public let downloadPeakMbps: Double?
    public let uploadPeakMbps: Double?
}

/// Locate → node list → handshake ranking → session key → latency, download, upload → release the key.
/// Once a node has granted a key, the run has exactly one exit: the key is released once on every path (result,
/// error, cancellation in preparation or during measurement), and the release itself is not cancelled.
public struct CAICTSpeedTest: Sendable {
    public let transport: any CAICTTransport
    public let plan: CAICTPlan
    public init(transport: any CAICTTransport, plan: CAICTPlan = CAICTPlan()) {
        self.transport = transport; self.plan = plan
    }

    /// A key a node granted; it must be released (`release`) exactly once.
    private struct Session: Sendable {
        let node: CAICTNode
        let key: String
    }

    public func run(progress: @escaping @Sendable (SpeedTestProgress) -> Void = { _ in }) async throws(NetworkToolError) -> CAICTOutcome {
        do {
            progress(SpeedTestProgress(phase: .preparing, currentMbps: nil, bytesUsed: 0, completedRequests: 0))
            let location = try await locate()
            let nodes = try await nodeList(location)
            let ranked = await rank(nodes)
            try Task.checkCancellation()
            let time = await serverTime()
            try Task.checkCancellation()
            guard let session = await openSession(ranked, time: time) else {
                try Task.checkCancellation()
                throw NetworkToolError.noServer
            }
            // The node now holds a session for this test. Nothing between here and `release` may leave early:
            // `measured` catches everything (including cancellation), so the key is released exactly once.
            let outcome = await measured(session, location: location, progress: progress)
            await release(session)
            return try outcome.get()
        } catch {
            throw Task.isCancelled ? .cancelled : NetworkToolError.classify(error)
        }
    }

    /// Asks the ranked nodes in turn for a session. Never throws: a key the node granted always reaches the caller,
    /// so the caller can release it. Each request runs outside the test task: Stop while it is on the way does not
    /// cut the connection (the node may already have granted), it lets the reply arrive and asks no further node.
    private func openSession(_ ranked: [CAICTNode], time: Int) async -> Session? {
        let transport = self.transport
        let imei = CAICT.randomIMEI()
        for node in ranked.prefix(max(1, plan.candidates)) {
            if Task.isCancelled { return nil }
            let request = CAICT.dovalidRequest(node: node, imei: imei, time: time)
            let answer: HTTPWire.Response? = await Task.detached {
                try? await transport.exchange(host: node.host, port: node.port, request: request)
            }.value
            guard let reply = answer, reply.status == 200 else { continue }
            if case .granted(let key) = CAICT.grant(String(decoding: reply.body.prefix(512), as: UTF8.self)) {
                return Session(node: node, key: key)
            }
        }
        return nil
    }

    /// The measurement as a value: success, error or cancellation all come back here, never as a throw.
    private func measured(_ session: Session, location: CAICTLocation,
                          progress: @escaping @Sendable (SpeedTestProgress) -> Void) async -> Result<CAICTOutcome, any Error> {
        do {
            try Task.checkCancellation()
            let outcome = try await measure(session.node, key: session.key, location: location, progress: progress)
            return .success(outcome)
        } catch {
            return .failure(error)
        }
    }

    private func locate() async throws -> CAICTLocation {
        var lastError: any Error = NetworkToolError.unexpectedResponse
        for server in CAICT.controlServers {
            try Task.checkCancellation()
            do {
                let data = try await transport.fetch(CAICT.locationURL(server: server), userAgent: CAICT.controlUserAgent)
                if let location = CAICT.location(String(decoding: data.prefix(4096), as: UTF8.self)) { return location }
                lastError = NetworkToolError.unexpectedResponse
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    /// Nodes with a public unicast address from the first server that lists any. When servers listed nodes but
    /// every address was refused by the policy, the test stops with `.untrustedNode` instead of `.noServer`.
    private func nodeList(_ location: CAICTLocation) async throws -> [CAICTNode] {
        var refused = false
        for server in CAICT.controlServers {
            try Task.checkCancellation()
            guard let url = CAICT.nodeListURL(server: server, location: location),
                  let data = try? await transport.fetch(url, userAgent: CAICT.controlUserAgent) else { continue }
            let directory = CAICT.nodeDirectory(data)
            if !directory.nodes.isEmpty { return directory.nodes }
            if directory.rejected > 0 { refused = true }
        }
        throw refused ? NetworkToolError.untrustedNode : NetworkToolError.noServer
    }

    /// Fastest TCP handshake first; nodes that do not answer are dropped. This is the first connection to any node,
    /// and every node used later (session, probes, transfers, release) comes from here: the address policy is
    /// applied once more at this point.
    private func rank(_ nodes: [CAICTNode]) async -> [CAICTNode] {
        let transport = self.transport
        let allowed = nodes.filter(CAICT.allowsConnection(to:))
        let timed = await withTaskGroup(of: (CAICTNode, TimeInterval?).self, returning: [(CAICTNode, TimeInterval)].self) { group in
            for node in allowed {
                group.addTask { (node, try? await transport.connectTime(host: node.host, port: node.port)) }
            }
            var out: [(CAICTNode, TimeInterval)] = []
            for await (node, time) in group { if let time { out.append((node, time)) } }
            return out
        }
        return timed.sorted { $0.1 < $1.1 }.map { $0.0 }
    }

    /// The control server's clock (the signature carries a timestamp); this device's clock if it does not answer.
    private func serverTime() async -> Int {
        if let data = try? await transport.fetch(CAICT.timeURL, userAgent: CAICT.controlUserAgent),
           let value = Int(String(decoding: data.prefix(32), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)),
           value > 1_600_000_000 {
            return value
        }
        return Int(Date().timeIntervalSince1970)
    }

    /// Runs outside the (possibly cancelled) test task, so the node's quota is freed even after Stop.
    private func release(_ session: Session) async {
        let transport = self.transport, node = session.node
        let request = CAICT.releaseRequest(node: node, key: session.key)
        await Task.detached {
            _ = try? await transport.exchange(host: node.host, port: node.port, request: request)
        }.value
    }

    private func measure(_ node: CAICTNode, key: String, location: CAICTLocation,
                         progress: @escaping @Sendable (SpeedTestProgress) -> Void) async throws -> CAICTOutcome {
        var handshakes: [Double] = []
        for index in 0..<max(0, plan.latencyProbes) {
            try Task.checkCancellation()
            if let seconds = try? await transport.connectTime(host: node.host, port: node.port) { handshakes.append(seconds * 1000) }
            progress(SpeedTestProgress(phase: .latency, currentMbps: nil, bytesUsed: 0, completedRequests: index + 1))
        }
        // Each phase has its own budget: download cannot take more than its share, upload gets exactly what is left.
        let downLimit = min(plan.maxTotalBytes, Int64(Double(plan.maxTotalBytes) * min(1, max(0, plan.downloadShare))))
        let down = try await transfer(.download, node: node, key: key, limit: downLimit, before: 0, progress: progress)
        let up = try await transfer(.upload, node: node, key: key, limit: plan.maxTotalBytes - down.used, before: down.used,
                                    progress: progress)
        let used = down.used + up.used
        let result = SpeedTestResult(
            latencyMilliseconds: SpeedStatistics.median(handshakes), jitterMilliseconds: SpeedStatistics.jitter(handshakes),
            downloadMbps: down.mbps, uploadMbps: up.mbps,
            loadedLatencyDownloadMilliseconds: SpeedStatistics.median(down.loaded),
            loadedLatencyUploadMilliseconds: SpeedStatistics.median(up.loaded),
            bytesUsed: used, stoppedByDataCap: down.capped || up.capped,
            downloadSamples: down.samples, uploadSamples: up.samples)
        progress(SpeedTestProgress(phase: .finished, currentMbps: nil, bytesUsed: used, completedRequests: 0))
        return CAICTOutcome(result: result, node: node, location: location, downloadPeakMbps: down.peak, uploadPeakMbps: up.peak)
    }

    private struct Transfer: Sendable {
        let mbps: Double?
        let peak: Double?
        let loaded: [Double]
        let samples: Int
        let capped: Bool
        /// Application-layer bytes this phase moved (its `ByteBudget`).
        let used: Int64
    }

    private struct Sampled: Sendable {
        var rates: [(elapsed: Double, mbps: Double)] = []
        var capped = false
    }

    /// Several connections for a fixed time, sampled at an interval: the average after warm-up and the peak.
    /// All connections draw on one `ByteBudget` of `limit` bytes; the phase ends once it is spent.
    private func transfer(_ direction: SpeedDirection, node: CAICTNode, key: String, limit: Int64, before: Int64,
                          progress: @escaping @Sendable (SpeedTestProgress) -> Void) async throws -> Transfer {
        guard limit > 0 else { return Transfer(mbps: nil, peak: nil, loaded: [], samples: 0, capped: true, used: 0) }
        let transport = self.transport, plan = self.plan
        let connections = max(1, direction == .download ? plan.downloadConnections : plan.uploadConnections)
        let seconds = direction == .download ? plan.downloadSeconds : plan.uploadSeconds
        let filler: Data? = direction == .upload ? Self.filler : nil
        let phase: SpeedTestProgress.Phase = direction == .download ? .download : .upload
        let counter = ByteCounter(), loaded = LatencyLog(), budget = ByteBudget(limit: limit)
        let clock = ContinuousClock()
        let start = clock.now

        let sampled = await withTaskGroup(of: Void.self, returning: Sampled.self) { group in
            for _ in 0..<connections {
                group.addTask {
                    // A node closes the 1 GB stream when it is done: reconnect. Give up after repeated failures,
                    // so a refusing node is not hammered.
                    var failures = 0
                    while !Task.isCancelled && failures < 3 && !budget.isExhausted {
                        let now = Int(Date().timeIntervalSince1970)
                        let request = direction == .download ? CAICT.downloadRequest(node: node, key: key, time: now)
                                                             : CAICT.uploadRequest(node: node, key: key, time: now)
                        do {
                            try await transport.stream(host: node.host, port: node.port, request: request, upload: filler,
                                                       counter: counter, budget: budget)
                            failures = 0
                        } catch {
                            if Task.isCancelled || budget.isExhausted { break }
                            failures += 1
                            try? await Task.sleep(nanoseconds: 500_000_000)
                        }
                    }
                }
            }
            group.addTask {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: UInt64(max(0.05, plan.loadedProbeInterval) * 1_000_000_000))
                    guard !Task.isCancelled else { break }
                    if let value = try? await transport.connectTime(host: node.host, port: node.port) { loaded.append(value * 1000) }
                }
            }
            var state = Sampled()
            var lastBytes: Int64 = 0
            var lastTime = start
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(max(0.02, plan.sampleInterval) * 1_000_000_000))
                let now = clock.now
                let total = counter.total
                let elapsed = (now - start).timeInterval
                let mbps = SpeedStatistics.megabitsPerSecond(bytes: total - lastBytes, seconds: (now - lastTime).timeInterval)
                if let mbps { state.rates.append((elapsed, mbps)) }
                lastBytes = total
                lastTime = now
                progress(SpeedTestProgress(phase: phase, currentMbps: mbps, bytesUsed: before + budget.used,
                                           completedRequests: state.rates.count))
                // The budget already stopped every connection; this only ends the phase.
                if budget.isExhausted { state.capped = true; break }
                if elapsed >= seconds { break }
                // Nothing at all after a few seconds: every connection was refused.
                if total == 0 && elapsed >= min(seconds, 4) { break }
            }
            group.cancelAll()
            return state
        }
        let moved = counter.total
        try Task.checkCancellation()
        if moved == 0 && direction == .download { throw NetworkToolError.unexpectedResponse }
        let steady = sampled.rates.filter { $0.elapsed > plan.warmupSeconds }
        let used = (steady.isEmpty ? sampled.rates : steady).map(\.mbps)
        let mean = used.isEmpty || moved == 0 ? nil : used.reduce(0, +) / Double(used.count)
        return Transfer(mbps: mean, peak: moved == 0 ? nil : sampled.rates.map(\.mbps).max(), loaded: loaded.all,
                        samples: used.count, capped: sampled.capped || budget.isExhausted, used: budget.used)
    }

    /// 64 KB of random bytes, sent repeatedly (random so nothing on the path can compress it).
    static let filler = Data((0..<65_536).map { _ in UInt8.random(in: 0...255) })
}

extension Duration {
    var timeInterval: TimeInterval {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
