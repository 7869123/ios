import Foundation
import Testing
@testable import AIUtilityCore

// Word-boundary and cancellation regressions of the subtitle pipeline, driven through the real entry points
// (SubtitleSegmenter.ingest / flush and SubtitleTranslationSession.ingest / flushStable / stop).

private func transcript(_ id: UUID, _ sequence: UInt64, _ text: String, final: Bool = false,
                        at timestamp: TimeInterval) -> SpeechTranscript {
    SpeechTranscript(utteranceID: id, sequence: sequence, text: text, isFinal: final, timestamp: timestamp)
}

private actor EchoTranslator {
    private(set) var calls: [String] = []
    func translate(_ text: String) -> String { calls.append(text); return text }
}

/// Blocks the first translation until released, so later segments stay visible in `metrics().pending`.
private actor BlockingTranslator {
    private var entered = false
    private var entrance: CheckedContinuation<Void, Never>?
    private var response: CheckedContinuation<Void, Never>?
    private(set) var calls: [String] = []
    func translate(_ text: String) async -> String {
        calls.append(text)
        if calls.count == 1 {
            entered = true; entrance?.resume(); entrance = nil
            await withCheckedContinuation { response = $0 }
        }
        return text
    }
    func waitUntilBlocked() async { if !entered { await withCheckedContinuation { entrance = $0 } } }
    func release() { response?.resume(); response = nil }
}

/// Collects translated texts in order until `last` arrives (FIFO: everything queued before it is included).
private func translations(from stream: AsyncStream<SubtitleEvent>, through last: String) async -> [String] {
    var texts: [String] = []
    for await event in stream {
        if case .translated(_, _, let text, _, _) = event {
            texts.append(text)
            if text == last { break }
        }
    }
    return texts
}

// MARK: - Review item 13: a withdrawn word tail is not part of the published content

@Test(arguments: ["Good day now.", "good day, now."])
func segmenterWithdrawnWordTailDoesNotLoseTheNewWords(_ finalText: String) throws {
    var segmenter = SubtitleSegmenter(policy: SubtitlePolicy())
    let id = UUID()
    #expect(try segmenter.ingest(transcript(id, 1, "Good day", at: 1)).isEmpty)
    #expect(segmenter.flush(at: 3) == ["Good day"])
    // The recognizer briefly lengthens the published word; those letters are absorbed, not published.
    #expect(try segmenter.ingest(transcript(id, 2, "Good daydreaming", at: 4)).isEmpty)
    // It then withdraws them (exactly, or with a re-cased / re-punctuated prefix) and adds new words.
    #expect(try segmenter.ingest(transcript(id, 3, finalText, final: true, at: 5)) == ["now."])
    #expect(segmenter.duplicateEvents == 0)
}

@Test func segmenterWordTailCanBeWithdrawnAndLengthenedAgain() throws {
    var segmenter = SubtitleSegmenter(policy: SubtitlePolicy())
    let id = UUID()
    _ = try segmenter.ingest(transcript(id, 1, "Good day", at: 1))
    #expect(segmenter.flush(at: 3) == ["Good day"])
    #expect(try segmenter.ingest(transcript(id, 2, "Good daydreaming about", at: 4)).isEmpty)
    // Back to the published word: nothing new, nothing repeated.
    #expect(try segmenter.ingest(transcript(id, 3, "Good day", at: 5)).isEmpty)
    #expect(segmenter.flush(at: 10).isEmpty)
    // Lengthened again: the extra letter still belongs to the published word.
    #expect(try segmenter.ingest(transcript(id, 4, "Good days ahead.", final: true, at: 11)) == ["ahead."])
    #expect(segmenter.duplicateEvents == 0)
}

@Test func segmenterMappedRewriteKeepsLengthenedWordOutOfThePublishedContent() throws {
    var segmenter = SubtitleSegmenter(policy: SubtitlePolicy())
    let id = UUID()
    _ = try segmenter.ingest(transcript(id, 1, "Hello world", at: 1))
    #expect(segmenter.flush(at: 3) == ["Hello world"])
    // A re-cased rewrite that also lengthens the last word: mapped, "wide" skipped but not published.
    #expect(try segmenter.ingest(transcript(id, 2, "hello worldwide", at: 4)).isEmpty)
    // The lengthening is withdrawn again together with another re-casing.
    #expect(try segmenter.ingest(transcript(id, 3, "Hello World again.", final: true, at: 5)) == ["again."])
    #expect(segmenter.duplicateEvents == 0)
}

@Test func sessionWithdrawnWordTailStillTranslatesTheNewWordsOnce() async throws {
    let translator = EchoTranslator()
    let pipeline = SubtitleTranslationSession { text, _, _ in await translator.translate(text) }
    let stream = try await pipeline.events()
    let session = try await pipeline.start(provider: .openAI, languages: TranslationLanguages())
    let id = UUID()
    try await pipeline.ingest(transcript(id, 1, "Good day", at: 1), session: session)
    try await pipeline.flushStable(at: 3, session: session)
    try await pipeline.ingest(transcript(id, 2, "Good daydreaming", at: 4), session: session)
    try await pipeline.ingest(transcript(id, 3, "Good day now.", final: true, at: 5), session: session)
    try await pipeline.ingest(transcript(UUID(), 1, "Done.", final: true, at: 6), session: session)
    #expect(await translations(from: stream, through: "Done.") == ["Good day", "now.", "Done."])
    #expect(await pipeline.metrics().duplicateEvents == 0)
    await pipeline.stop()
}

@Test func segmenterWithdrawnPublishedWordIsNotSentAgain() throws {
    // The recognizer briefly drops an already published word, then says it again with new words.
    var segmenter = SubtitleSegmenter(policy: SubtitlePolicy())
    let id = UUID()
    _ = try segmenter.ingest(transcript(id, 1, "Good morning all", at: 1))
    #expect(segmenter.flush(at: 3) == ["Good morning all"])
    #expect(try segmenter.ingest(transcript(id, 2, "Good morning ", at: 4)).isEmpty)
    #expect(segmenter.flush(at: 10).isEmpty)
    #expect(try segmenter.ingest(transcript(id, 3, "Good morning all of you.", final: true, at: 11)) == ["of you."])
    // Without spaces (CJK) as well.
    var other = SubtitleSegmenter(policy: SubtitlePolicy())
    let second = UUID()
    _ = try other.ingest(transcript(second, 1, "今天天气很好我们去", at: 1))
    #expect(other.flush(at: 3) == ["今天天气很好我们去"])
    #expect(try other.ingest(transcript(second, 2, "今天天气很好我们", at: 4)).isEmpty)
    #expect(try other.ingest(transcript(second, 3, "今天天气很好我们去公园。", final: true, at: 5)) == ["公园。"])
    #expect(SubtitleSegmenter.confirmedBoundary(committed: "Good morning all", in: "Good morning ") == nil)
}

// MARK: - Review P3-08: a cut that exactly fills the window at the end of the text still protects the word

@Test func segmenterExactFullWindowAtTextEndKeepsWordProtection() throws {
    var segmenter = SubtitleSegmenter(policy: SubtitlePolicy(maxSegmentCharacters: 16, maxTranscriptCharacters: 512))
    let id = UUID()
    let partial = "Thanks for comin"
    #expect(partial.count == 16)
    #expect(try segmenter.ingest(transcript(id, 1, partial, at: 1)).isEmpty)
    #expect(segmenter.flush(at: 3) == [partial])
    // "g" completes the published word and must not start the next subtitle.
    #expect(try segmenter.ingest(transcript(id, 2, "Thanks for coming today.", final: true, at: 4)) == ["today."])
}

@Test func segmenterForcedWindowCutInsideTextIsNotAbsorbed() throws {
    // A full window cut before the end of the hypothesis is a forced split; its rest is sent next, not absorbed.
    var segmenter = SubtitleSegmenter(policy: SubtitlePolicy(maxSegmentCharacters: 16, maxTranscriptCharacters: 512))
    let id = UUID()
    _ = try segmenter.ingest(transcript(id, 1, "Thanks for coming over", at: 1))
    #expect(segmenter.flush(at: 3) == ["Thanks for comin", "g over"])
    #expect(try segmenter.ingest(transcript(id, 2, "Thanks for coming over here.", final: true, at: 4)) == ["here."])
}

@Test func sessionExactFullWindowFlushDoesNotSendAWordFragment() async throws {
    let translator = EchoTranslator()
    let policy = SubtitlePolicy(maxSegmentCharacters: 16, maxTranscriptCharacters: 512)
    let pipeline = SubtitleTranslationSession(policy: policy) { text, _, _ in await translator.translate(text) }
    let stream = try await pipeline.events()
    let session = try await pipeline.start(provider: .openAI, languages: TranslationLanguages())
    let id = UUID()
    try await pipeline.ingest(transcript(id, 1, "Thanks for comin", at: 1), session: session)
    try await pipeline.flushStable(at: 3, session: session)
    try await pipeline.ingest(transcript(id, 2, "Thanks for coming today.", final: true, at: 4), session: session)
    try await pipeline.ingest(transcript(UUID(), 1, "Done.", final: true, at: 5), session: session)
    #expect(await translations(from: stream, through: "Done.") == ["Thanks for comin", "today.", "Done."])
    await pipeline.stop()
}

// MARK: - Review item 14: a cancelled flush or ingest does not consume text that was never queued

@Test func cancelledFlushAndIngestDoNotConsumeUnqueuedText() async throws {
    let translator = BlockingTranslator()
    let pipeline = SubtitleTranslationSession { text, _, _ in await translator.translate(text) }
    let stream = try await pipeline.events()
    let session = try await pipeline.start(provider: .openAI, languages: TranslationLanguages())
    // Keep the worker busy so queued segments stay visible as pending.
    try await pipeline.ingest(transcript(UUID(), 1, "First.", final: true, at: 1), session: session)
    await translator.waitUntilBlocked()
    try await pipeline.ingest(transcript(UUID(), 1, "Hello world again", at: 2), session: session)

    let cancelledFlush = Task { () async -> Bool in
        try? await Task.sleep(for: .seconds(60)) // Ends as soon as this task is cancelled.
        do { try await pipeline.flushStable(at: 5, session: session); return false }
        catch { return (error as? AIUtilityError) == AIUtilityError.cancelled }
    }
    cancelledFlush.cancel()
    #expect(await cancelledFlush.value)
    #expect(await pipeline.metrics().pending == 0)
    // The text was not consumed by the cancelled call: the next flush still queues it.
    try await pipeline.flushStable(at: 6, session: session)
    try #require(await pipeline.metrics().pending == 1)

    let next = UUID()
    let cancelledIngest = Task { () async -> Bool in
        try? await Task.sleep(for: .seconds(60))
        do { try await pipeline.ingest(transcript(next, 1, "Second line.", final: true, at: 7), session: session); return false }
        catch { return (error as? AIUtilityError) == AIUtilityError.cancelled }
    }
    cancelledIngest.cancel()
    #expect(await cancelledIngest.value)
    #expect(await pipeline.metrics().pending == 1)
    // The same result is accepted afterwards: it was not recorded as seen by the cancelled call.
    try await pipeline.ingest(transcript(next, 1, "Second line.", final: true, at: 7), session: session)
    let metrics = await pipeline.metrics()
    try #require(metrics.pending == 2)
    #expect(metrics.dropped == 0)
    #expect(metrics.duplicateEvents == 0)

    await translator.release()
    #expect(await translations(from: stream, through: "Second line.") == ["First.", "Hello world again", "Second line."])
    await pipeline.stop()
}
