import Foundation
#if canImport(dnssd)
import dnssd
#endif

/// Which DNS resolver answers this device's lookups. Akamai's diagnostic names answer a TXT query with the
/// address of the resolver that asked them (and the client subnet it forwarded, if any). Through the system
/// resolver this shows where DNS really goes, e.g. to the ISP while browsing goes through a VPN (a DNS leak).
public enum DNSWhoami {
    public static let names = ["whoami.ds.akahelp.net", "whoami.ipv4.akahelp.net", "whoami.ipv6.akahelp.net"]

    public struct Answer: Sendable, Equatable {
        /// Every resolver address that contacted the authoritative server (several "ns" records can come back),
        /// without duplicates, in a fixed order; never empty.
        public let resolvers: [String]
        /// Every EDNS client subnet forwarded (for example "198.51.100.0/24"), in a fixed order.
        public let clientSubnets: [String]

        /// The first resolver; `resolvers` has them all.
        public var resolver: String { resolvers[0] }
        /// The first client subnet, if any; `clientSubnets` has them all.
        public var clientSubnet: String? { clientSubnets.first }

        public init(resolver: String, clientSubnet: String?) {
            resolvers = [resolver]; clientSubnets = clientSubnet.map { [$0] } ?? []
        }

        /// nil without any resolver. Duplicates are dropped and the order fixed, so the arrival order of the
        /// records does not change the answer.
        public init?(resolvers: [String], clientSubnets: [String] = []) {
            guard !resolvers.isEmpty else { return nil }
            self.resolvers = Set(resolvers).sorted(); self.clientSubnets = Set(clientSubnets).sorted()
        }
    }

    /// TXT RDATA is a sequence of <length><bytes> character-strings.
    public static func characterStrings(_ rdata: [UInt8]) -> [String]? {
        var strings: [String] = [], offset = 0
        while offset < rdata.count {
            let length = Int(rdata[offset]); offset += 1
            guard offset + length <= rdata.count else { return nil }
            strings.append(String(decoding: rdata[offset..<offset + length], as: UTF8.self))
            offset += length
        }
        return strings
    }

    /// Records arrive as key/value pairs ("ns" <address>, "ecs" <subnet>, ...); several TXT records may come back,
    /// and every valid "ns" address is kept (in canonical form), not just the last one.
    public static func answer(fromRecords records: [[String]]) -> Answer? {
        var resolvers: [String] = [], subnets: [String] = []
        for strings in records {
            var i = 0
            while i + 1 < strings.count {
                let key = strings[i].lowercased(), value = strings[i + 1].trimmingCharacters(in: .whitespaces)
                if key == "ns", let address = IPAddressText.canonical(value) { resolvers.append(address) }
                if key == "ecs", value.count <= 64, value.allSatisfy({ $0.isHexDigit || ".:/".contains($0) }) { subnets.append(value) }
                i += 2
            }
        }
        return Answer(resolvers: resolvers, clientSubnets: subnets)
    }

    #if canImport(dnssd)
    /// TXT lookup through the system resolver (the same path apps use), every answer present when `timeout` ends.
    /// Cancelling stops the system query at once (also before it started) instead of leaving it running.
    public static func query(_ name: String, timeout: TimeInterval = 5) async throws(NetworkToolError) -> Answer? {
        if Task.isCancelled { throw .cancelled }
        let records = await DNSQueryRun.run(timeout: timeout) { run in DNSServiceTXTQuery.start(name, run: run) }
        if Task.isCancelled { throw .cancelled }
        return answer(fromRecords: records)
    }
    #endif
}

/// The TXT answers currently present. DNS-SD reports each answer as added, and can later withdraw it (a
/// callback without the "add" flag); a withdrawn answer is no longer counted.
struct DNSRecordSet: Sendable, Equatable {
    private var counts: [[UInt8]: Int] = [:]

    /// `added` false withdraws one earlier report of the same RDATA (a withdrawal of something never added is ignored).
    mutating func apply(_ rdata: [UInt8], added: Bool) {
        if added {
            counts[rdata, default: 0] += 1
        } else if let count = counts[rdata] {
            counts[rdata] = count > 1 ? count - 1 : nil
        }
    }

    /// The character strings of every answer present, in a fixed order; unreadable RDATA is left out.
    var records: [[String]] {
        counts.keys.sorted { $0.lexicographicallyPrecedes($1) }.compactMap { DNSWhoami.characterStrings($0) }
    }
}

/// One DNS query from start to stop, on its own serial queue. Starting and stopping both run on that queue, so a
/// stop (time limit or cancellation) always comes after the start finished, or prevents it: a task cancelled
/// before the query started never starts it, and one cancelled while it runs stops the system query right away.
/// `run` returns only after the query has been stopped, with the answers present at that moment.
final class DNSQueryRun: @unchecked Sendable {
    typealias Stop = @Sendable () -> Void

    let queue = DispatchQueue(label: "aiutility.dns")
    private let lock = NSLock()
    private var collected = DNSRecordSet()
    private var stopAction: Stop?
    private var stopped = false
    private var continuation: CheckedContinuation<[[String]], Never>?
    private var finished: [[String]]?

    /// `start` runs on `queue` and returns how to stop what it started, or nil when it could not start.
    static func run(timeout: TimeInterval, start: @escaping @Sendable (DNSQueryRun) -> Stop?) async -> [[String]] {
        let run = DNSQueryRun()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                run.install(continuation)
                run.queue.async { run.begin(start) }
                run.queue.asyncAfter(deadline: .now() + timeout) { run.stop() }
            }
        } onCancel: {
            run.queue.async { run.stop() }
        }
    }

    private func install(_ continuation: CheckedContinuation<[[String]], Never>) {
        lock.lock()
        if let finished {
            lock.unlock()
            continuation.resume(returning: finished)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    /// On `queue`.
    private func begin(_ start: (DNSQueryRun) -> Stop?) {
        lock.lock(); let skip = stopped; lock.unlock()
        guard !skip else { return }
        guard let action = start(self) else { stop(); return }
        lock.lock(); stopAction = action; lock.unlock()
    }

    /// On `queue`: stops the query once (later calls do nothing) and hands back the answers present.
    func stop() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        stopped = true
        let action = stopAction
        stopAction = nil
        lock.unlock()
        action?()
        lock.lock()
        let records = collected.records
        finished = records
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(returning: records)
    }

    /// From the query's callback (on `queue`): an answer added, or withdrawn (`added` false). Ignored once stopped.
    func record(_ rdata: [UInt8], added: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard !stopped else { return }
        collected.apply(rdata, added: added)
    }
}

#if canImport(dnssd)
/// Holds the system query reference for the stop action (an opaque pointer is not Sendable by itself); only
/// touched on the run's queue.
private final class DNSServiceRefBox: @unchecked Sendable {
    let ref: DNSServiceRef
    init(_ ref: DNSServiceRef) { self.ref = ref }
}

private enum DNSServiceTXTQuery {
    /// Called on the run's queue; the returned stop action deallocates the query there too, so no callback runs
    /// concurrently with (or after) the deallocation. The run outlives the query: `DNSQueryRun.run` returns only
    /// after the stop action ran.
    static func start(_ name: String, run: DNSQueryRun) -> DNSQueryRun.Stop? {
        var newRef: DNSServiceRef?
        let context = Unmanaged.passUnretained(run).toOpaque()
        let status = DNSServiceQueryRecord(&newRef, 0, 0, name, UInt16(kDNSServiceType_TXT), UInt16(kDNSServiceClass_IN),
            { _, flags, _, error, _, _, _, length, rdata, _, context in
                guard let context, error == DNSServiceErrorType(kDNSServiceErr_NoError), let rdata else { return }
                let bytes = [UInt8](UnsafeRawBufferPointer(start: rdata, count: Int(length)))
                let added = flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0
                Unmanaged<DNSQueryRun>.fromOpaque(context).takeUnretainedValue().record(bytes, added: added)
            }, context)
        guard status == DNSServiceErrorType(kDNSServiceErr_NoError), let newRef else { return nil }
        let box = DNSServiceRefBox(newRef)
        guard DNSServiceSetDispatchQueue(newRef, run.queue) == DNSServiceErrorType(kDNSServiceErr_NoError) else {
            DNSServiceRefDeallocate(newRef)
            return nil
        }
        return { DNSServiceRefDeallocate(box.ref) }
    }
}
#endif
