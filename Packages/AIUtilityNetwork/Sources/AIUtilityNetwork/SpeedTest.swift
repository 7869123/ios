import Foundation

/// One timed transfer. `transferSeconds` covers the body only (first to last byte), so connection set-up does not
/// lower the bandwidth figure; `latencySeconds` is time to first byte minus the server's own processing time.
public struct TransferSample: Sendable, Equatable {
    public let bytes: Int64
    public let transferSeconds: TimeInterval
    public let latencySeconds: TimeInterval?
    public init(bytes: Int64, transferSeconds: TimeInterval, latencySeconds: TimeInterval? = nil) {
        self.bytes = bytes; self.transferSeconds = transferSeconds; self.latencySeconds = latencySeconds
    }
}

/// The wire side of a speed test, so the measuring logic can be tested without a network.
public protocol SpeedTransport: Sendable {
    /// Round-trip estimate of one minimal request, in seconds.
    func latencyProbe() async throws -> TimeInterval
    func download(bytes: Int) async throws -> TransferSample
    func upload(bytes: Int) async throws -> TransferSample
}

public enum SpeedDirection: String, Sendable { case download, upload }

/// Request sizes and counts, smallest first (the sequence Cloudflare's own engine uses), with a data cap.
public struct SpeedTestPlan: Sendable {
    public struct Step: Sendable, Equatable {
        public let bytes: Int
        public let count: Int
        public init(bytes: Int, count: Int) { self.bytes = bytes; self.count = count }
    }
    public var latencyProbes: Int
    public var download: [Step]
    public var upload: [Step]
    /// After a step in which one request took at least this long, larger sizes are skipped (enough data).
    public var finishSeconds: TimeInterval
    /// Requests shorter than this are too short to time reliably and are left out of the bandwidth figure.
    public var minimumSampleSeconds: TimeInterval
    /// Total bytes moved (both directions) before the test stops early.
    public var maxTotalBytes: Int64
    /// Interval between latency probes while data is moving (loaded latency).
    public var loadedProbeInterval: TimeInterval
    /// Bandwidth reported: this percentile of the timed requests.
    public var bandwidthPercentile: Double

    public init(latencyProbes: Int = 20,
                download: [Step] = [.init(bytes: 100_000, count: 10), .init(bytes: 1_000_000, count: 8),
                                    .init(bytes: 10_000_000, count: 6), .init(bytes: 25_000_000, count: 4),
                                    .init(bytes: 100_000_000, count: 3)],
                upload: [Step] = [.init(bytes: 100_000, count: 8), .init(bytes: 1_000_000, count: 6),
                                  .init(bytes: 10_000_000, count: 4), .init(bytes: 25_000_000, count: 4),
                                  .init(bytes: 50_000_000, count: 3)],
                finishSeconds: TimeInterval = 1, minimumSampleSeconds: TimeInterval = 0.01,
                maxTotalBytes: Int64 = 300_000_000, loadedProbeInterval: TimeInterval = 0.4,
                bandwidthPercentile: Double = 0.9) {
        self.latencyProbes = latencyProbes; self.download = download; self.upload = upload
        self.finishSeconds = finishSeconds; self.minimumSampleSeconds = minimumSampleSeconds
        self.maxTotalBytes = maxTotalBytes; self.loadedProbeInterval = loadedProbeInterval
        self.bandwidthPercentile = bandwidthPercentile
    }

    /// Every value finite and in a range the engine can work with (N14): 0...1000 latency probes; at most 20 steps
    /// per direction, each of 1 byte...1 GB and 0...1000 requests; finish and minimum sample times 0...3600 s; a cap
    /// of 0 bytes...1 TB; a loaded-probe interval over 0 and at most 60 s; a percentile of 0...1.
    /// `SpeedTestEngine.run` refuses any other plan before contacting anything.
    public var isValid: Bool {
        func steps(_ list: [Step]) -> Bool {
            list.count <= 20 && list.allSatisfy { (1...1_000_000_000).contains($0.bytes) && (0...1_000).contains($0.count) }
        }
        return (0...1_000).contains(latencyProbes) && steps(download) && steps(upload)
            && finishSeconds.isFinite && (0...3_600).contains(finishSeconds)
            && minimumSampleSeconds.isFinite && (0...3_600).contains(minimumSampleSeconds)
            && (0...1_000_000_000_000).contains(maxTotalBytes)
            && loadedProbeInterval.isFinite && loadedProbeInterval > 0 && loadedProbeInterval <= 60
            && bandwidthPercentile.isFinite && (0...1).contains(bandwidthPercentile)
    }
}

public struct SpeedTestProgress: Sendable, Equatable {
    /// `preparing`: finding a server and opening a session (China Academy of ICT only).
    public enum Phase: String, Sendable { case preparing, latency, download, upload, finished }
    public let phase: Phase
    /// Current estimate for the running direction, Mbps.
    public let currentMbps: Double?
    public let bytesUsed: Int64
    public let completedRequests: Int
}

public struct SpeedTestResult: Sendable, Equatable {
    public let latencyMilliseconds: Double?
    public let jitterMilliseconds: Double?
    public let downloadMbps: Double?
    public let uploadMbps: Double?
    public let loadedLatencyDownloadMilliseconds: Double?
    public let loadedLatencyUploadMilliseconds: Double?
    public let bytesUsed: Int64
    /// True when the data cap stopped a direction before its larger sizes.
    public let stoppedByDataCap: Bool
    public let downloadSamples: Int
    public let uploadSamples: Int
}

/// Latency → download (with loaded latency) → upload (with loaded latency). Cancellable at every request; a Stop
/// that lands during the last request still ends the run as stopped (no `.finished`, no result).
public struct SpeedTestEngine: Sendable {
    public let transport: any SpeedTransport
    public let plan: SpeedTestPlan
    public init(transport: any SpeedTransport, plan: SpeedTestPlan = SpeedTestPlan()) {
        self.transport = transport; self.plan = plan
    }

    /// A plan that is not `isValid` is refused with `.notConfigured` before the transport is used.
    public func run(progress: @escaping @Sendable (SpeedTestProgress) -> Void = { _ in }) async throws(NetworkToolError) -> SpeedTestResult {
        guard plan.isValid else { throw .notConfigured }
        do {
            var latencies: [Double] = []
            for index in 0..<max(0, plan.latencyProbes) {
                try Task.checkCancellation()
                latencies.append(try await transport.latencyProbe() * 1000)
                progress(SpeedTestProgress(phase: .latency, currentMbps: nil, bytesUsed: 0, completedRequests: index + 1))
            }
            let usage = Usage()
            let down = try await direction(.download, steps: plan.download, usage: usage, progress: progress)
            let up = try await direction(.upload, steps: plan.upload, usage: usage, progress: progress)
            let used = await usage.total
            // Stop during the last request (L03): the request may have finished anyway, the run did not.
            try Task.checkCancellation()
            let result = SpeedTestResult(
                latencyMilliseconds: SpeedStatistics.median(latencies), jitterMilliseconds: SpeedStatistics.jitter(latencies),
                downloadMbps: down.mbps, uploadMbps: up.mbps,
                loadedLatencyDownloadMilliseconds: SpeedStatistics.median(down.loaded),
                loadedLatencyUploadMilliseconds: SpeedStatistics.median(up.loaded),
                bytesUsed: used, stoppedByDataCap: down.capped || up.capped,
                downloadSamples: down.samples, uploadSamples: up.samples)
            progress(SpeedTestProgress(phase: .finished, currentMbps: nil, bytesUsed: used, completedRequests: 0))
            return result
        } catch {
            throw Task.isCancelled ? .cancelled : NetworkToolError.classify(error)
        }
    }

    private actor Usage {
        private(set) var total: Int64 = 0
        func add(_ bytes: Int64) { total += bytes }
    }

    private struct DirectionResult: Sendable { let mbps: Double?; let loaded: [Double]; let samples: Int; let capped: Bool }

    private func direction(_ direction: SpeedDirection, steps: [SpeedTestPlan.Step], usage: Usage,
                           progress: @escaping @Sendable (SpeedTestProgress) -> Void) async throws -> DirectionResult {
        let transport = self.transport, plan = self.plan
        let phase: SpeedTestProgress.Phase = direction == .download ? .download : .upload
        return try await withThrowingTaskGroup(of: [Double]?.self, returning: DirectionResult.self) { group in
            // Loaded latency: probe at an interval while the transfers run; stopped when they finish.
            group.addTask {
                var values: [Double] = []
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: UInt64(max(0.05, plan.loadedProbeInterval) * 1_000_000_000))
                    guard !Task.isCancelled else { break }
                    if let value = try? await transport.latencyProbe() { values.append(value * 1000) }
                }
                return values
            }
            var speeds: [Double] = [], samples = 0, capped = false
            stepLoop: for step in steps {
                var slowest: TimeInterval = 0
                for _ in 0..<max(0, step.count) {
                    try Task.checkCancellation()
                    let before = await usage.total
                    guard before + Int64(step.bytes) <= plan.maxTotalBytes else { capped = true; break stepLoop }
                    let sample: TransferSample
                    if direction == .download {
                        sample = try await transport.download(bytes: step.bytes)
                    } else {
                        sample = try await transport.upload(bytes: step.bytes)
                    }
                    await usage.add(max(0, sample.bytes))
                    try Task.checkCancellation()
                    // Only a complete transfer is a sample (N12): exactly the requested bytes and a finite,
                    // non-negative time. Anything else still counts towards the data used, not towards the speed.
                    let complete = sample.bytes == Int64(step.bytes) && sample.transferSeconds.isFinite && sample.transferSeconds >= 0
                    if complete { slowest = max(slowest, sample.transferSeconds) }
                    if complete, sample.transferSeconds >= plan.minimumSampleSeconds,
                       let mbps = SpeedStatistics.megabitsPerSecond(bytes: sample.bytes, seconds: sample.transferSeconds) {
                        speeds.append(mbps); samples += 1
                    }
                    let used = await usage.total
                    progress(SpeedTestProgress(phase: phase, currentMbps: SpeedStatistics.percentile(speeds, plan.bandwidthPercentile),
                                               bytesUsed: used, completedRequests: samples))
                }
                if slowest >= plan.finishSeconds { break }
            }
            group.cancelAll()
            var loaded: [Double] = []
            for try await values in group { if let values { loaded += values } }
            return DirectionResult(mbps: SpeedStatistics.percentile(speeds, plan.bandwidthPercentile),
                                   loaded: loaded, samples: samples, capped: capped)
        }
    }
}
