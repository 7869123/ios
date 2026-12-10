import Foundation
import Testing
@testable import AIUtilityNetwork

// Bounded response reading (N08), strict chunked decoding (N13), the request gate of the Cloudflare transport
// (N11) and its frozen latency baseline. Everything here is in memory; nothing is contacted.

/// Hands out the given chunks one by one (nil after the last), optionally waiting before each, and counts the calls.
private final class ChunkSource: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [Data]
    private var calls = 0
    let delayNanoseconds: UInt64

    init(_ chunks: [Data], delayNanoseconds: UInt64 = 0) {
        self.chunks = chunks; self.delayNanoseconds = delayNanoseconds
    }

    private func take() -> Data? {
        lock.lock(); defer { lock.unlock() }
        calls += 1
        return chunks.isEmpty ? nil : chunks.removeFirst()
    }

    var asked: Int { lock.lock(); defer { lock.unlock() }; return calls }

    func next() async throws -> Data? {
        if delayNanoseconds > 0 { try await Task.sleep(nanoseconds: delayNanoseconds) }
        return take()
    }
}

@Suite("Bounded response reading")
struct BoundedBodyTests {
    @Test func bodyWithoutDeclaredLength() async throws {
        let source = ChunkSource([Data(count: 10), Data(count: 10), Data(count: 10)])
        let body = try await BoundedBody.collect(limit: 100) { try await source.next() }
        #expect(body.count == 30)
        #expect(source.asked == 4)
        // Exactly the limit is fine.
        let exact = ChunkSource([Data(count: 50), Data(count: 50)])
        #expect(try await BoundedBody.collect(limit: 100) { try await exact.next() }.count == 100)
    }

    @Test func pieceThatPassesTheLimitStopsReading() async {
        let source = ChunkSource(Array(repeating: Data(count: 40), count: 10))
        await #expect(throws: NetworkToolError.unexpectedResponse) {
            try await BoundedBody.collect(limit: 100) { try await source.next() }
        }
        // 40 + 40 fit, the third piece would pass 100: nothing after it is read.
        #expect(source.asked == 3)
    }

    @Test func declaredLengthOverTheLimitIsRefusedBeforeReading() async throws {
        let source = ChunkSource([Data(count: 1)])
        await #expect(throws: NetworkToolError.unexpectedResponse) {
            try await BoundedBody.collect(limit: 100, declaredLength: 101) { try await source.next() }
        }
        #expect(source.asked == 0)
        let fits = ChunkSource([Data(count: 100)])
        let collected = try await BoundedBody.collect(limit: 100, declaredLength: 100) { try await fits.next() }
        #expect(collected.count == 100)
    }

    @Test(.timeLimit(.minutes(1))) func slowBodyEndsAtTheDeadline() async {
        // Every piece arrives in time for a per-packet timeout, but the whole body would take far too long.
        let source = ChunkSource(Array(repeating: Data(count: 1), count: 1_000), delayNanoseconds: 50_000_000)
        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: NetworkToolError.timeout) {
            try await BoundedBody.withDeadline(seconds: 0.3) {
                try await BoundedBody.collect(limit: 10_000) { try await source.next() }
            }
        }
        #expect((clock.now - start).timeInterval < 3)
        #expect(source.asked < 100)
    }

    @Test func deadlinePassesResultsAndErrorsThrough() async throws {
        #expect(try await BoundedBody.withDeadline(seconds: 5) { 42 } == 42)
        await #expect(throws: NetworkToolError.httpStatus(404)) {
            try await BoundedBody.withDeadline(seconds: 5) { () async throws -> Int in throw NetworkToolError.httpStatus(404) }
        }
    }
}

@Suite("Chunked decoding")
struct ChunkedDecodingTests {
    private func body(_ chunked: String) -> String? {
        let raw = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" + chunked
        return HTTPWire.parse(Data(raw.utf8)).map { String(decoding: $0.body, as: UTF8.self) }
    }

    @Test func wellFormed() {
        #expect(body("3\r\nabc\r\n0\r\n\r\n") == "abc")
        #expect(body("3 ;name=value\r\nabc\r\n2\r\nde\r\n0\r\n\r\n") == "abcde")
        // Trailer fields after the last chunk are skipped.
        #expect(body("3\r\nabc\r\n0\r\nX-Example: 1\r\n\r\n") == "abc")
        #expect(body("0\r\n\r\n") == "")
    }

    @Test func boundaryLengths() {
        // Data that ends exactly before its CRLF, one byte short, and one byte too long for the declared size.
        #expect(body("3\r\nabc\r\n0\r\n\r\n") == "abc")
        #expect(body("4\r\nabc\r\n0\r\n\r\n") == nil)
        #expect(body("2\r\nabc\r\n0\r\n\r\n") == nil)
        #expect(body("3\r\nabc") == nil)
        #expect(body("3\r\nab") == nil)
    }

    @Test func hugeSizesDoNotOverflow() {
        #expect(body("fffffffffffffff\r\nabc\r\n0\r\n\r\n") == nil)
        #expect(body("7fffffffffffffff\r\nabc\r\n0\r\n\r\n") == nil)
        #expect(body("ffffffffffffffffffff\r\nabc\r\n0\r\n\r\n") == nil)
    }

    @Test func missingOrWrongSeparators() {
        #expect(body("3\r\nabc\r\n") == nil)          // no last chunk
        #expect(body("3\r\nabc\r\n0\r\n") == nil)     // last chunk without the empty line
        #expect(body("3\r\nabc\r\n0\r\nX-Example: 1\r\n") == nil)
        #expect(body("3\r\nabcX\r\n0\r\n\r\n") == nil) // data not followed by CRLF
        #expect(body("3\r\nabc\n0\r\n\r\n") == nil)
        #expect(body("\r\nabc\r\n0\r\n\r\n") == nil)   // empty size
        #expect(body("+3\r\nabc\r\n0\r\n\r\n") == nil)
        #expect(body("-1\r\nabc\r\n0\r\n\r\n") == nil)
        #expect(body("0x3\r\nabc\r\n0\r\n\r\n") == nil)
    }
}

/// Waits on the gate as the Cloudflare transport does; `onStart` gets whether the request should be started.
private func awaitGate(_ gate: CallGate<Int>, onStart: (Bool) -> Void = { _ in }) async -> Result<Int, NetworkToolError> {
    do {
        let value = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, any Error>) in
            onStart(gate.start(continuation))
        }
        return .success(value)
    } catch {
        return .failure((error as? NetworkToolError) ?? .network)
    }
}

@Suite("Request gate")
struct CallGateTests {
    @Test func cancelledBeforeRegistrationNeverStarts() async {
        let gate = CallGate<Int>()
        gate.cancel()
        var started = true
        let result = await awaitGate(gate) { started = $0 }
        #expect(!started)
        #expect(result == .failure(.cancelled))
        // A completion that arrives afterwards (the task was cancelled) is ignored.
        gate.finish(.success(1))
    }

    @Test func cancelWhileRunningResumesOnce() async {
        let gate = CallGate<Int>()
        let waiter = Task { await awaitGate(gate) }
        try? await Task.sleep(nanoseconds: 20_000_000)
        gate.cancel()
        gate.finish(.success(5))
        #expect(await waiter.value == .failure(.cancelled))
    }

    @Test func completionBeforeCancellationWins() async {
        let gate = CallGate<Int>()
        let waiter = Task { await awaitGate(gate) }
        try? await Task.sleep(nanoseconds: 20_000_000)
        gate.finish(.success(7))
        #expect(gate.cancel() == false)
        #expect(await waiter.value == .success(7))
    }

    @Test func completionBeforeRegistrationIsHandedOver() async {
        let gate = CallGate<Int>()
        gate.finish(.failure(NetworkToolError.httpStatus(503)))
        var started = true
        let result = await awaitGate(gate) { started = $0 }
        #expect(result == .failure(.httpStatus(503)))
        #expect(!started)
    }

    @Test(.timeLimit(.minutes(1))) func racingCancellationAndCompletion() async {
        // Every order of start, cancel and finish ends each waiter exactly once (a checked continuation would trap
        // on a second resume, and a missing one would hang this test).
        for round in 0..<200 {
            let gate = CallGate<Int>()
            async let outcome = awaitGate(gate)
            await withTaskGroup(of: Void.self) { group in
                group.addTask { gate.cancel() }
                group.addTask { gate.finish(.success(round)) }
            }
            let result = await outcome
            #expect(result == .failure(.cancelled) || result == .success(round))
        }
    }
}

@Suite("Cloudflare latency baseline")
struct LatencyBaselineTests {
    @Test func onlyIdleProbesBeforeTheFirstTransferCount() {
        let baseline = LatencyBaseline()
        #expect(baseline.value == nil)
        baseline.record(0.030)
        baseline.record(0.020)
        baseline.record(.nan)
        baseline.record(-1)
        #expect(baseline.value == 0.020)
        #expect(!baseline.isFrozen)
        baseline.freeze()
        // Loaded-phase probes (after the first transfer) neither lower nor raise it.
        baseline.record(0.001)
        baseline.record(0.500)
        #expect(baseline.isFrozen)
        #expect(baseline.value == 0.020)
    }
}
