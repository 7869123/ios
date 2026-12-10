import Foundation
import Testing
@testable import AIUtilityNetwork

// Rejected examples are documentation, private and other special-use addresses. Accepted examples are well-known
// public DNS resolver addresses and a few range boundaries: they are only parsed, never contacted (every
// transport here is a fake), and none of them is a China Academy of ICT node.

/// Bytes the fake data connections actually moved (a send or read that was cancelled moved nothing).
final class ByteTally: @unchecked Sendable {
    private let lock = NSLock()
    private var downloadBytes: Int64 = 0
    private var uploadBytes: Int64 = 0
    func add(_ bytes: Int, upload: Bool) {
        lock.lock()
        if upload { uploadBytes += Int64(bytes) } else { downloadBytes += Int64(bytes) }
        lock.unlock()
    }
    var download: Int64 { lock.lock(); defer { lock.unlock() }; return downloadBytes }
    var upload: Int64 { lock.lock(); defer { lock.unlock() }; return uploadBytes }
    var total: Int64 { lock.lock(); defer { lock.unlock() }; return downloadBytes + uploadBytes }
}

/// An endless node connection: a download is answered with "200 OK" and then reads of up to `chunk` bytes, an
/// upload accepts every byte and answers nothing (a node answers an upload only after the whole declared body, so
/// reads on an upload connection find nothing new). Each send and read waits `delayNanoseconds` first and records
/// what moved in `tally`.
final class FakeDataChannel: CAICTDataChannel, @unchecked Sendable {
    private let lock = NSLock()
    private var pending: Data
    let upload: Bool
    let chunk: Int
    let delayNanoseconds: UInt64
    let tally: ByteTally

    init(upload: Bool, chunk: Int, delayNanoseconds: UInt64, tally: ByteTally) {
        pending = upload ? Data() : Data("HTTP/1.1 200 OK\r\nContent-Length: 1073741824\r\n\r\n".utf8)
        self.upload = upload; self.chunk = chunk; self.delayNanoseconds = delayNanoseconds; self.tally = tally
    }

    // NSLock may not be taken directly in async functions (Swift 6); this synchronous helper does it.
    private func takeHead(_ maximum: Int) -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard !pending.isEmpty else { return nil }
        let part = Data(pending.prefix(maximum))
        pending = Data(pending.dropFirst(part.count))
        return part
    }

    func send(_ data: Data) async throws {
        try await Task.sleep(nanoseconds: delayNanoseconds)
        tally.add(data.count, upload: upload)
    }

    func receive(maximum: Int) async throws -> Data? {
        try await Task.sleep(nanoseconds: delayNanoseconds)
        let data = upload ? Data() : (takeHead(maximum) ?? Data(count: min(maximum, chunk)))
        tally.add(data.count, upload: upload)
        return data
    }
}

@Suite("CAICT node address policy")
struct CAICTAddressPolicyTests {
    @Test func strictLiterals() {
        #expect(IPLiteral("1.1.1.1")?.bytes == [1, 1, 1, 1])
        #expect(IPLiteral("1.1.1.1")?.family == .v4)
        #expect(IPLiteral("2606:4700:4700::1111")?.family == .v6)
        // Canonical text (RFC 5952): what the node list stores and what the connection uses.
        #expect(IPLiteral("2606:4700:4700:0:0:0:0:1111")?.text == "2606:4700:4700::1111")
        #expect(IPLiteral("2606:4700:4700:0000:0000:0000:0000:1111")?.text == "2606:4700:4700::1111")
        #expect(IPLiteral("2606:4700:4700::1111".uppercased())?.text == "2606:4700:4700::1111")
        #expect(IPLiteral("2001:4860:4860::8888")?.text == "2001:4860:4860::8888")
        #expect(IPLiteral("1:0:2:3:4:5:6:7")?.text == "1:0:2:3:4:5:6:7")
        #expect(IPLiteral("1:0:0:2:3:0:0:4")?.text == "1::2:3:0:0:4")
        #expect(IPLiteral("::")?.text == "::")
        #expect(IPLiteral("::1")?.text == "::1")
        #expect(IPLiteral("1::")?.text == "1::")
        #expect(IPLiteral("::ffff:1.1.1.1")?.text == "::ffff:1.1.1.1")
        #expect(IPLiteral("0:0:0:0:0:ffff:101:101")?.text == "::ffff:1.1.1.1")
        // Host names, ports, brackets, zone IDs, spaces and legacy IPv4 spellings are not literals here.
        for text in ["", "1.1.1", "1.1.1.1.1", "01.1.1.1", "1.1.1.256", "1.1.1.1:80", " 1.1.1.1", "1.1.1.1 ",
                     "one.one.one.one", "node.example", "0x01.1.1.1", "16843009", "１.1.1.1",
                     "[2606:4700:4700::1111]", "[2606:4700:4700::1111]:443", "fe80::1%en0", "2606:4700:4700::1111::1",
                     "1:2:3:4:5:6:7:8:9", "1:2:3:4:5:6:7", "12345::1", ":1::2", "1:::2", "1.1.1.1::", "::1.1.1",
                     "2606:4700:4700::g"] {
            #expect(IPLiteral(text) == nil, "\(text)")
        }
    }

    @Test func publicUnicastOnly() {
        let rejected = [
            // IPv4: this network, private, CGNAT, loopback, link-local, IETF / documentation / benchmarking,
            // 6to4 relay, multicast, reserved and broadcast.
            "0.0.0.0", "0.1.2.3", "10.0.0.1", "100.64.0.1", "100.127.255.254", "127.0.0.1", "169.254.1.1",
            "172.16.0.1", "172.31.255.255", "192.0.0.8", "192.0.2.1", "192.88.99.1", "192.168.1.1", "198.18.0.1",
            "198.19.255.255", "198.51.100.10", "203.0.113.5", "224.0.0.1", "239.255.255.250", "240.0.0.1",
            "255.255.255.255",
            // IPv6: unspecified, loopback, IPv4-compatible, mapped non-public IPv4, ULA, link-local, site-local,
            // multicast, documentation, Teredo / benchmarking / ORCHID, 6to4 of non-public IPv4, NAT64, discard, SRv6.
            "::", "::1", "::192.0.2.1", "::1.1.1.1", "::ffff:192.0.2.1", "::ffff:10.0.0.1", "::ffff:127.0.0.1",
            "fc00::1", "fd12:3456::1", "fe80::1", "febf::1", "fec0::1", "ff02::1", "ff0e::1",
            "2001:db8::1", "2001:db8:ffff::1", "3fff::1", "2001::1", "2001:2::1", "2001:10::1",
            "2002:c000:201::1", "2002:a00:1::1", "64:ff9b::c000:201", "100::1", "5f00::1",
        ]
        for text in rejected {
            let literal = IPLiteral(text)
            #expect(literal != nil, "\(text) should parse")
            #expect(literal?.isPublicUnicast == false, "\(text)")
        }
        let accepted = [
            "1.1.1.1", "1.0.0.1", "8.8.8.8", "8.8.4.4", "9.9.9.9",
            "2606:4700:4700::1111", "2606:4700:4700::1001", "2001:4860:4860::8888", "2620:fe::fe",
            "::ffff:1.1.1.1", "2002:101:101::1",
            // Boundaries next to refused ranges.
            "100.63.255.255", "100.128.0.1", "172.15.255.255", "172.32.0.1", "198.17.255.255", "198.20.0.1",
            "223.255.255.254",
        ]
        for text in accepted {
            #expect(IPLiteral(text)?.isPublicUnicast == true, "\(text)")
        }
    }

    @Test func nodeListKeepsOnlyPublicAddresses() {
        let json = #"""
        [{"hostid":"1","pname":"示例省","city":"甲市","port":"65499","hostname":"甲","hostip":"198.51.100.10"},
         {"hostid":"2","pname":"示例省","city":"乙市","port":"65499","hostname":"乙","hostip":"10.0.0.2"},
         {"hostid":"3","pname":"示例省","city":"丙市","port":"65499","hostname":"丙","hostip":"2001:db8::3"},
         {"hostid":"4","pname":"示例省","city":"丁市","port":"65499","hostname":"丁","hostip":"node.example"},
         {"hostid":"5","pname":"示例省","city":"戊市","port":"65499","hostname":"戊","hostip":"1.1.1.1:65499"},
         {"hostid":"6","pname":"示例省","city":"己市","port":"65499","hostname":"己","hostip":" 1.1.1.1 "},
         {"hostid":"7","pname":"示例省","city":"庚市","port":65500,"hostname":"庚","hostip":"2606:4700:4700:0:0:0:0:1111"},
         {"hostid":"8","pname":"示例省","city":"辛市","port":"65499","hostname":"辛","hostip":"fe80::1%en0"},
         {"hostid":"9","pname":"示例省","city":"壬市","port":"65499","hostname":"壬"}]
        """#
        let directory = CAICT.nodeDirectory(Data(json.utf8))
        #expect(directory.nodes.map(\.host) == ["1.1.1.1", "2606:4700:4700::1111"])
        #expect(directory.nodes.map(\.port) == [65499, 65500])
        // Six entries are refused; the one without any `hostip` is malformed and only skipped.
        #expect(directory.rejected == 6)
        #expect(directory.nodes.allSatisfy(CAICT.allowsConnection(to:)))
        #expect(CAICT.nodes(Data(json.utf8)) == directory.nodes)

        let documentationOnly = #"[{"hostid":"1","port":"65499","hostip":"192.0.2.1"},{"hostid":"2","port":"65499","hostip":"2001:db8::2"}]"#
        let refused = CAICT.nodeDirectory(Data(documentationOnly.utf8))
        #expect(refused.nodes.isEmpty)
        #expect(refused.rejected == 2)
        #expect(CAICT.nodeDirectory(Data("[]".utf8)).rejected == 0)
        // A list whose entries carry no address at all is "no node" (`.noServer`), not an untrusted directory.
        #expect(CAICT.nodeDirectory(Data(#"[{"hostid":"1","port":"65499"}]"#.utf8)).rejected == 0)
    }

    @Test func connectionGate() {
        func node(_ host: String, _ port: UInt16) -> CAICTNode {
            CAICTNode(id: "1", name: "", province: "", city: "", host: host, port: port)
        }
        #expect(CAICT.allowsConnection(to: node("1.1.1.1", 65499)))
        #expect(CAICT.allowsConnection(to: node("2606:4700:4700::1111", 65499)))
        #expect(!CAICT.allowsConnection(to: node("1.1.1.1", 0)))
        #expect(!CAICT.allowsConnection(to: node("198.51.100.10", 65499)))
        #expect(!CAICT.allowsConnection(to: node("192.168.1.1", 65499)))
        #expect(!CAICT.allowsConnection(to: node("node.example", 65499)))
    }
}

@Suite("CAICT data budget")
struct CAICTBudgetTests {
    private static let node = CAICTNode(id: "1", name: "", province: "", city: "", host: "1.1.1.1", port: 65499)

    @Test func reservations() {
        let budget = ByteBudget(limit: 100)
        #expect(budget.reserve(60) == 60)
        // A read that brought less than it reserved gives the rest back while the budget is open.
        budget.refund(10)
        #expect(budget.used == 50)
        #expect(!budget.isExhausted)
        #expect(budget.reserve(60) == 50)
        #expect(budget.isExhausted)
        #expect(budget.reserve(1) == 0)
        // Once a reservation found nothing left the budget stays closed: bytes given back afterwards only correct
        // `used`, they are not handed out again (every connection stops instead of reading on for crumbs).
        budget.refund(30)
        #expect(budget.used == 70)
        #expect(budget.isExhausted)
        #expect(budget.reserve(1) == 0)
        #expect(!budget.reserveAll(1))
        #expect(budget.used == 70)

        let requests = ByteBudget(limit: 100)
        #expect(requests.reserveAll(90))
        #expect(!requests.isExhausted)
        // A request that no longer fits closes the budget for every connection.
        #expect(!requests.reserveAll(11))
        #expect(requests.isExhausted)
        #expect(requests.reserve(1) == 0)
        #expect(requests.used == 90)
        #expect(ByteBudget(limit: -5).isExhausted)
        #expect(ByteBudget(limit: 0).reserve(1) == 0)
    }

    @Test func takingTheLastByteClosesTheBudget() {
        // An upload's answer watcher holds 1 byte while the sender takes the rest, then gives its byte back: that
        // byte must not reopen the budget for another round of crumbs.
        let budget = ByteBudget(limit: 10)
        #expect(budget.reserve(4) == 4)
        #expect(budget.reserve(1) == 1)
        #expect(budget.reserve(64) == 5)
        #expect(budget.isExhausted)
        budget.refund(1)
        #expect(budget.isExhausted)
        #expect(budget.reserve(64) == 0)
        #expect(!budget.reserveAll(1))
        #expect(budget.used == 9)

        let exact = ByteBudget(limit: 10)
        #expect(exact.reserveAll(10))
        exact.refund(3)
        #expect(exact.isExhausted)
        #expect(exact.reserve(1) == 0)
        #expect(exact.used == 7)
    }

    @Test func budgetSmallerThanTheRequestSendsNothing() async throws {
        let budget = ByteBudget(limit: 10), tally = ByteTally(), counter = ByteCounter()
        let channel = FakeDataChannel(upload: false, chunk: 10_000, delayNanoseconds: 0, tally: tally)
        let request = CAICT.downloadRequest(node: Self.node, key: "k-1", time: 1_700_000_000)
        try await CAICTDataStream.run(channel, request: request, upload: nil, counter: counter, budget: budget)
        #expect(tally.total == 0)
        #expect(counter.total == 0)
        #expect(budget.isExhausted)
    }

    @Test(.timeLimit(.minutes(1))) func concurrentDownloadsReadNoMoreThanTheBudget() async throws {
        let limit: Int64 = 20_000_000
        let budget = ByteBudget(limit: limit), tally = ByteTally(), counter = ByteCounter()
        let request = CAICT.downloadRequest(node: Self.node, key: "k-1", time: 1_700_000_000)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<8 {
                // Different read sizes: reservations are partly used and partly given back.
                let chunk = [262_144, 65_536, 10_000, 1_500][index % 4]
                let channel = FakeDataChannel(upload: false, chunk: chunk, delayNanoseconds: 200_000, tally: tally)
                group.addTask { try await CAICTDataStream.run(channel, request: request, upload: nil, counter: counter, budget: budget) }
            }
            try await group.waitForAll()
        }
        // The connections never close on their own: only the budget ended them. Every byte read was reserved, and
        // at most what other connections still held when the budget closed went unused.
        #expect(tally.total <= limit)
        #expect(tally.total == budget.used)
        #expect(budget.used >= limit - Int64(8 * CAICTDataStream.readChunk + request.count))
        #expect(budget.isExhausted)
        // Speed counts body bytes only; requests and response headers are in the budget too.
        #expect(counter.total < tally.total)
    }

    @Test(.timeLimit(.minutes(1))) func concurrentUploadsSendNoMoreThanTheBudget() async throws {
        let limit: Int64 = 1_000_003
        let budget = ByteBudget(limit: limit), tally = ByteTally(), counter = ByteCounter()
        let request = CAICT.uploadRequest(node: Self.node, key: "k-1", time: 1_700_000_000)
        let filler = CAICTSpeedTest.filler
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                let channel = FakeDataChannel(upload: true, chunk: 0, delayNanoseconds: 200_000, tally: tally)
                group.addTask { try await CAICTDataStream.run(channel, request: request, upload: filler, counter: counter, budget: budget) }
            }
            try await group.waitForAll()
        }
        // Sent bytes are never given back, so the budget ends less than one request short of the limit at most.
        #expect(tally.upload <= limit)
        #expect(tally.upload == budget.used)
        #expect(budget.used > limit - Int64(request.count))
        #expect(budget.isExhausted)
        #expect(counter.total + Int64(request.count) <= tally.upload)
    }
}
