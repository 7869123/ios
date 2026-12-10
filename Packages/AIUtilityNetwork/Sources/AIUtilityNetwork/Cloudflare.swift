import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// `/cdn-cgi/trace` lines ("key=value"): the address Cloudflare sees, its data centre (colo) and country (loc).
public struct CloudflareTrace: Sendable, Equatable {
    public let ip: String
    public let colo: String?
    public let country: String?
    public let httpVersion: String?
    public let warp: String?

    public init?(_ text: String) {
        var values: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let eq = line.firstIndex(of: "=") else { continue }
            values[String(line[..<eq])] = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
        }
        guard let ip = values["ip"], IPAddressText.family(ip) != nil else { return nil }
        func clean(_ value: String?, max: Int = 16) -> String? {
            guard let value, !value.isEmpty, value.count <= max, value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "/" || $0 == ".") })
            else { return nil }
            return value
        }
        self.ip = ip; colo = clean(values["colo"]); country = clean(values["loc"])
        httpVersion = clean(values["http"]); warp = clean(values["warp"])
    }
}

public enum Cloudflare {
    public static let speedHost = "speed.cloudflare.com"
    public static let traceDefault = URL(string: "https://speed.cloudflare.com/cdn-cgi/trace")!
    /// The resolver addresses force the family regardless of the system's preference.
    public static let traceIPv4 = URL(string: "https://1.1.1.1/cdn-cgi/trace")!
    public static let traceIPv6 = URL(string: "https://[2606:4700:4700::1111]/cdn-cgi/trace")!
    public static func downloadURL(bytes: Int) -> URL { URL(string: "https://speed.cloudflare.com/__down?bytes=\(max(0, bytes))")! }
    public static let uploadURL = URL(string: "https://speed.cloudflare.com/__up")!

    /// Server processing time from `Server-Timing: cfRequestDuration;dur=1.23` (milliseconds → seconds).
    public static func serverSeconds(fromServerTiming value: String?) -> TimeInterval? {
        guard let value else { return nil }
        for metric in value.split(separator: ",") {
            let parts = metric.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.first?.lowercased() == "cfrequestduration" else { continue }
            for part in parts.dropFirst() where part.lowercased().hasPrefix("dur=") {
                if let ms = Double(part.dropFirst(4)), ms.isFinite, ms >= 0 { return ms / 1000 }
            }
        }
        return nil
    }
}

/// The shortest unloaded round trip of a speed test (the upload timing subtracts it). Only idle latency probes
/// update it, and it is frozen when the first transfer starts: loaded-latency probes made while data moves never
/// change it (they are slower, and the figure is documented as the shortest unloaded round trip).
final class LatencyBaseline: @unchecked Sendable {
    private let lock = NSLock()
    private var best: TimeInterval?
    private var frozen = false

    /// Takes an idle probe's round trip (ignored once frozen, or when not a finite non-negative value).
    func record(_ seconds: TimeInterval) {
        guard seconds.isFinite, seconds >= 0 else { return }
        lock.lock(); defer { lock.unlock() }
        guard !frozen else { return }
        best = min(best ?? seconds, seconds)
    }

    /// Called when the first transfer starts; nothing changes the baseline afterwards.
    func freeze() {
        lock.lock(); frozen = true; lock.unlock()
    }

    var isFrozen: Bool {
        lock.lock(); defer { lock.unlock() }
        return frozen
    }

    var value: TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        return best
    }
}

#if canImport(Darwin)
/// URLSession transport for speed.cloudflare.com. Bodies are counted and discarded (a 100 MB download is never
/// held in memory); times come from URLSessionTaskMetrics, not from wall-clock around the call.
/// One instance serves one test: latency probes made before the first transfer set the unloaded baseline
/// (`LatencyBaseline`), probes after it are loaded probes.
public final class CloudflareSpeedTransport: NSObject, SpeedTransport, URLSessionDataDelegate, @unchecked Sendable {
    private enum Kind {
        /// A `bytes=0` request before any transfer (sets the unloaded baseline) or while transfers run.
        case idleProbe, loadedProbe
        /// A download of exactly this many body bytes.
        case download(Int64)
        /// An upload whose body is exactly this many bytes.
        case upload(Int64)

        /// Body bytes the answer must carry (nil: not checked, the upload answer is a short report).
        var expectedBody: Int64? {
            switch self {
            case .idleProbe, .loadedProbe: 0
            case .download(let bytes): bytes
            case .upload: nil
            }
        }
    }
    private struct Pending {
        let gate: CallGate<TransferSample>
        let kind: Kind
        var received: Int64 = 0
        /// More body than asked for arrived: the task was cancelled to stop it, and the request fails.
        var overrun = false
        var metrics: URLSessionTaskTransactionMetrics?
    }
    private let lock = NSLock()
    private var pending: [Int: Pending] = [:]
    private let baseline = LatencyBaseline()
    /// Set once in init (a lazy property would not be thread-safe here).
    private var session: URLSession!

    public override init() {
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil; configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil; configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 20; configuration.timeoutIntervalForResource = 120
        configuration.httpMaximumConnectionsPerHost = 4
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    /// URLSession keeps its delegate (this object) alive until invalidated: call once the test is over.
    public func invalidate() { session.invalidateAndCancel() }

    public func latencyProbe() async throws -> TimeInterval {
        let sample = try await run(request(Cloudflare.downloadURL(bytes: 0)), kind: baseline.isFrozen ? .loadedProbe : .idleProbe)
        guard let latency = sample.latencySeconds else { throw NetworkToolError.unexpectedResponse }
        return latency
    }
    public func download(bytes: Int) async throws -> TransferSample {
        baseline.freeze()
        return try await run(request(Cloudflare.downloadURL(bytes: bytes)), kind: .download(Int64(max(0, bytes))))
    }
    public func upload(bytes: Int) async throws -> TransferSample {
        baseline.freeze()
        var request = request(Cloudflare.uploadURL)
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(count: max(0, bytes))
        return try await run(request, kind: .upload(Int64(max(0, bytes))))
    }

    private func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("AIUtility speed test", forHTTPHeaderField: "User-Agent")
        return request
    }

    /// Registration, cancellation and completion go through one `CallGate`: Stop before the task is registered or
    /// started never leaves the caller waiting, and the continuation is resumed exactly once (N11).
    private func run(_ request: URLRequest, kind: Kind) async throws -> TransferSample {
        let task = session.dataTask(with: request)
        let id = task.taskIdentifier
        let gate = CallGate<TransferSample>()
        register(id, Pending(gate: gate, kind: kind))
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if gate.start(continuation) {
                    task.resume()
                } else {
                    // Cancelled before it started: the task never runs and no delegate call will remove it.
                    self.unregister(id)
                }
            }
        } onCancel: {
            gate.cancel()
            task.cancel()
        }
    }

    private func register(_ id: Int, _ state: Pending) {
        lock.withLock { pending[id] = state }
    }

    private func unregister(_ id: Int) {
        lock.withLock { _ = pending.removeValue(forKey: id) }
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let overrun: Bool = lock.withLock {
            guard var state = pending[dataTask.taskIdentifier] else { return false }
            state.received += Int64(data.count)
            let tooLong = !state.overrun && state.kind.expectedBody.map { state.received > $0 } == true
            if tooLong { state.overrun = true }
            pending[dataTask.taskIdentifier] = state
            return tooLong
        }
        // Stop reading at once: neither the time nor the extra bytes would be a valid sample.
        if overrun { dataTask.cancel() }
    }
    public func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        lock.withLock { pending[task.taskIdentifier]?.metrics = metrics.transactionMetrics.last }
    }
    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let state = lock.withLock({ pending.removeValue(forKey: task.taskIdentifier) }) else { return }
        state.gate.finish(Result { try sample(state, task: task, error: error) })
    }

    /// Only a complete answer is a sample (N12): status 200 (any other status, including other 2xx such as 204 or
    /// 206, is refused), a download or probe body of exactly the requested length, and an upload whose body was
    /// sent in full (`countOfBytesSent`, not the planned size). Anything else fails the request.
    private func sample(_ state: Pending, task: URLSessionTask, error: (any Error)?) throws -> TransferSample {
        if state.overrun { throw NetworkToolError.unexpectedResponse }
        if let error { throw NetworkToolError.classify(error) }
        guard let http = task.response as? HTTPURLResponse else { throw NetworkToolError.unexpectedResponse }
        guard http.statusCode == 200 else { throw NetworkToolError.httpStatus(http.statusCode) }
        if let expected = state.kind.expectedBody, state.received != expected { throw NetworkToolError.unexpectedResponse }
        let server = Cloudflare.serverSeconds(fromServerTiming: http.value(forHTTPHeaderField: "Server-Timing")) ?? 0
        let m = state.metrics
        var latency: TimeInterval?
        var responseWait: TimeInterval?
        if let start = m?.requestStartDate, let first = m?.responseStartDate {
            responseWait = max(0, first.timeIntervalSince(start) - server)
            latency = responseWait
        }
        if case .idleProbe = state.kind, let latency { baseline.record(latency) }
        let seconds: TimeInterval
        let bytes: Int64
        switch state.kind {
        case .idleProbe, .loadedProbe, .download:
            bytes = state.received
            seconds = m.flatMap { m in m.responseStartDate.flatMap { s in m.responseEndDate.map { $0.timeIntervalSince(s) } } } ?? 0
        case .upload(let planned):
            let sent = task.countOfBytesSent
            guard sent == planned else { throw NetworkToolError.unexpectedResponse }
            bytes = sent
            // requestEnd only marks the body handed to the socket buffer, so small uploads look far too fast (live
            // check: 100 KB in under 1 ms), and the server's timing for uploads is about 0. The node answers only
            // after reading the whole body: time to the response, less one unloaded round trip, is the transfer.
            let written = m.flatMap { m in m.requestStartDate.flatMap { s in m.requestEndDate.map { $0.timeIntervalSince(s) } } } ?? 0
            seconds = max(written, (responseWait ?? 0) - (baseline.value ?? 0))
        }
        return TransferSample(bytes: bytes, transferSeconds: seconds, latencySeconds: latency)
    }
}
#endif
