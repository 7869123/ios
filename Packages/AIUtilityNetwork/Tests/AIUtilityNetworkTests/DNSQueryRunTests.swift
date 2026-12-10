import Foundation
import Testing
@testable import AIUtilityNetwork

/// Stands in for the system DNS query: counts starts and stops, and reports one answer when started.
private final class FakeDNSQuery: @unchecked Sendable {
    private let lock = NSLock()
    private var starts = 0
    private var stops = 0
    let startSucceeds: Bool

    init(startSucceeds: Bool = true) { self.startSucceeds = startSucceeds }

    func start(_ run: DNSQueryRun) -> DNSQueryRun.Stop? {
        lock.lock(); starts += 1; lock.unlock()
        guard startSucceeds else { return nil }
        run.record([2] + Array("ns".utf8) + [10] + Array("192.0.2.53".utf8), added: true)
        return { [self] in
            self.lock.lock(); self.stops += 1; self.lock.unlock()
        }
    }

    var counts: (starts: Int, stops: Int) {
        lock.lock(); defer { lock.unlock() }
        return (starts, stops)
    }
}

/// Review L01: cancelling a DNS query stops the underlying query instead of leaving it running to its time limit.
@Suite("DNS query lifecycle")
struct DNSQueryRunTests {
    @Test func cancelledBeforeStartNeverStarts() async {
        let fake = FakeDNSQuery()
        let began = ContinuousClock.now
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await DNSQueryRun.run(timeout: 30) { fake.start($0) }
        }
        let records = await task.value
        #expect(records.isEmpty)
        #expect(fake.counts.starts == 0)
        #expect(ContinuousClock.now - began < .seconds(10))
    }

    @Test func cancelledWhileRunningStopsTheQueryAtOnce() async throws {
        let fake = FakeDNSQuery()
        let began = ContinuousClock.now
        let task = Task { await DNSQueryRun.run(timeout: 30) { fake.start($0) } }
        for _ in 0..<2_000 where fake.counts.starts == 0 { try await Task.sleep(nanoseconds: 1_000_000) }
        #expect(fake.counts.starts == 1)
        task.cancel()
        let records = await task.value
        // The stop ran before `run` returned, long before the 30 s limit.
        #expect(fake.counts.stops == 1)
        #expect(records == [["ns", "192.0.2.53"]])
        #expect(ContinuousClock.now - began < .seconds(10))
    }

    @Test func timeLimitStopsOnceWithTheAnswers() async {
        let fake = FakeDNSQuery()
        let records = await DNSQueryRun.run(timeout: 0.05) { fake.start($0) }
        #expect(records == [["ns", "192.0.2.53"]])
        #expect(fake.counts.starts == 1)
        #expect(fake.counts.stops == 1)
    }

    @Test func failedStartEndsWithoutWaitingForTheLimit() async {
        let fake = FakeDNSQuery(startSucceeds: false)
        let began = ContinuousClock.now
        let records = await DNSQueryRun.run(timeout: 30) { fake.start($0) }
        #expect(records.isEmpty)
        #expect(fake.counts.starts == 1)
        #expect(fake.counts.stops == 0)
        #expect(ContinuousClock.now - began < .seconds(10))
    }

    @Test func answersAfterTheStopAreIgnored() async {
        let holder = RunHolder()
        let records = await DNSQueryRun.run(timeout: 0.05) { run in
            holder.set(run)
            return {}
        }
        #expect(records.isEmpty)
        holder.run?.record([2] + Array("ns".utf8) + [10] + Array("192.0.2.53".utf8), added: true)
        holder.run?.stop() // a second stop does nothing
    }
}

private final class RunHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: DNSQueryRun?
    func set(_ run: DNSQueryRun) { lock.lock(); stored = run; lock.unlock() }
    var run: DNSQueryRun? {
        lock.lock(); defer { lock.unlock() }
        return stored
    }
}
