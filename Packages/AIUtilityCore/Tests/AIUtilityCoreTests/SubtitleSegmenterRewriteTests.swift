import Foundation
import Testing
@testable import AIUtilityCore

// The recognizer may rewrite an already confirmed prefix (punctuation, case, a few words) while appending new
// sentences. The confirmed boundary is mapped onto the new hypothesis: nothing before it is sent again and the
// new tail is not lost. Heavier rewrites keep the older invalidation rule (TranslationReliabilityTests).

private func transcript(_ id: UUID, _ sequence: UInt64, _ text: String, final: Bool = false,
                        at timestamp: TimeInterval) -> SpeechTranscript {
    SpeechTranscript(utteranceID: id, sequence: sequence, text: text, isFinal: final, timestamp: timestamp)
}

@Test func segmenterRewrittenPrefixStillEmitsNewTailOnce() throws {
    var segmenter = SubtitleSegmenter(policy: SubtitlePolicy())
    let id = UUID()
    #expect(try segmenter.ingest(transcript(id, 1, "hello world. how are you", at: 1)).isEmpty)
    let confirmed = try segmenter.ingest(transcript(id, 2, "hello world. how are you", at: 2))
    #expect(confirmed == ["hello world."])
    // Prefix re-punctuated and re-cased, plus new sentences. A rewritten partial is not stable yet.
    let rewritten = "Hello, world! How are you today? Fine, thanks."
    #expect(try segmenter.ingest(transcript(id, 3, rewritten, at: 3)).isEmpty)
    let tail = try segmenter.ingest(transcript(id, 4, rewritten, at: 4))
    #expect(tail == ["How are you today? Fine, thanks."])
    #expect(try segmenter.ingest(transcript(id, 5, rewritten, final: true, at: 5)).isEmpty)
    #expect(segmenter.duplicateEvents == 0)
}

@Test func segmenterWordCorrectionInPrefixKeepsBoundaryForFlush() throws {
    var segmenter = SubtitleSegmenter(policy: SubtitlePolicy())
    let id = UUID()
    _ = try segmenter.ingest(transcript(id, 1, "We will meet at the park. Bring", at: 1))
    let confirmed = try segmenter.ingest(transcript(id, 2, "We will meet at the park. Bring", at: 2))
    #expect(confirmed == ["We will meet at the park."])
    // "We will" becomes "We'll": two characters differ inside the confirmed sentence.
    #expect(try segmenter.ingest(transcript(id, 3, "We'll meet at the park! Bring snacks and water", at: 3)).isEmpty)
    #expect(segmenter.flush(at: 5) == ["Bring snacks and water"])
    // The final only adds a period: no punctuation-only subtitle and no repeat.
    #expect(try segmenter.ingest(transcript(id, 4, "We'll meet at the park! Bring snacks and water.", final: true, at: 6)).isEmpty)
}

@Test func segmenterPunctuationOnlyRewriteIsNotSentAgain() throws {
    var segmenter = SubtitleSegmenter(policy: SubtitlePolicy())
    let id = UUID()
    _ = try segmenter.ingest(transcript(id, 1, "Hello world. This is fine.", at: 1))
    let confirmed = try segmenter.ingest(transcript(id, 2, "Hello world. This is fine.", at: 2))
    #expect(confirmed == ["Hello world. This is fine."])
    #expect(try segmenter.ingest(transcript(id, 3, "hello, world! this is fine", at: 3)).isEmpty)
    #expect(segmenter.flush(at: 10).isEmpty)
    #expect(try segmenter.ingest(transcript(id, 4, "Hello, world! This is fine!", final: true, at: 11)).isEmpty)
    #expect(segmenter.duplicateEvents == 0)
}

@Test func segmenterFinalWithRewrittenPrefixEmitsNewTail() throws {
    var segmenter = SubtitleSegmenter(policy: SubtitlePolicy())
    let id = UUID()
    _ = try segmenter.ingest(transcript(id, 1, "Good morning. See you", at: 1))
    let confirmed = try segmenter.ingest(transcript(id, 2, "Good morning. See you", at: 2))
    #expect(confirmed == ["Good morning."])
    let finished = try segmenter.ingest(transcript(id, 3, "good morning, see you later. Take care.", final: true, at: 3))
    #expect(finished == ["see you later. Take care."])
    // The utterance is finished; a late rewrite of it is ignored.
    #expect(try segmenter.ingest(transcript(id, 4, "Good morning. See you later. Take care. More", at: 4)).isEmpty)
    #expect(segmenter.duplicateEvents == 1)
}

@Test func segmenterCrossUtteranceDeduplicationStillHolds() throws {
    var segmenter = SubtitleSegmenter(policy: SubtitlePolicy())
    let first = UUID(), second = UUID(), third = UUID()
    _ = try segmenter.ingest(transcript(first, 1, "First sentence here. More", at: 1))
    #expect(try segmenter.ingest(transcript(first, 2, "First sentence here. More", at: 2)) == ["First sentence here."])
    #expect(try segmenter.ingest(transcript(first, 3, "First sentence here. More words.", final: true, at: 3)) == ["More words."])
    // A late, rewritten result of a finished utterance is not sent again.
    #expect(try segmenter.ingest(transcript(first, 4, "first sentence here! More words. Extra tail", final: true, at: 4)).isEmpty)

    _ = try segmenter.ingest(transcript(second, 1, "Second sentence here. pending tail", at: 5))
    #expect(try segmenter.ingest(transcript(second, 2, "Second sentence here. pending tail", at: 6)) == ["Second sentence here."])
    // A new utterance drains the previous one exactly once.
    #expect(try segmenter.ingest(transcript(third, 1, "Third.", at: 7)) == ["pending tail"])
    #expect(try segmenter.ingest(transcript(second, 3, "second sentence here, pending tail. Extra", at: 8)).isEmpty)
    #expect(try segmenter.ingest(transcript(third, 2, "Third.", final: true, at: 9)) == ["Third."])
    #expect(segmenter.duplicateEvents == 2)
}

@Test func segmenterHeavyRewriteStillDoesNotAlignToConfirmedBoundary() {
    #expect(SubtitleSegmenter.confirmedBoundary(committed: "Committed sentence.", in: "Rewritten sentence. corrected tail") == nil)
    #expect(SubtitleSegmenter.confirmedBoundary(committed: "Hello world.", in: "Hello, world! Next") == 14)
    #expect(SubtitleSegmenter.confirmedBoundary(committed: "Hello world.", in: "Hello") == nil)
}

@Test func segmenterBoundaryDoesNotSplitTheLastConfirmedWord() {
    // A lengthened or respelled last word stays on the confirmed side; the next segment starts at a word.
    #expect(SubtitleSegmenter.confirmedBoundary(committed: "Hello world", in: "Hello worlds and more") == 13)
    #expect(SubtitleSegmenter.confirmedBoundary(committed: "We", in: "We'll go") == 6)
    #expect(SubtitleSegmenter.confirmedBoundary(committed: "We go", in: "we goo now") == 7)
    // Without spaces (CJK) each character may be a word: the boundary is not extended.
    #expect(SubtitleSegmenter.confirmedBoundary(committed: "你好", in: "你好世界") == 2)
}

@Test func segmenterLengthenedFlushedWordDoesNotStartTheNextSegment() throws {
    // Through the real entry points: a partial flushed at a pause, then the recognizer extends its last word.
    var segmenter = SubtitleSegmenter(policy: SubtitlePolicy())
    let id = UUID()
    #expect(try segmenter.ingest(transcript(id, 1, "Hello world", at: 1)).isEmpty)
    #expect(segmenter.flush(at: 3) == ["Hello world"])
    #expect(try segmenter.ingest(transcript(id, 2, "Hello worlds and more", at: 4)).isEmpty)
    #expect(try segmenter.ingest(transcript(id, 3, "Hello worlds and more.", final: true, at: 5)) == ["and more."])
    // A word that had already ended is not affected: the next segment starts at the next word.
    var other = SubtitleSegmenter(policy: SubtitlePolicy())
    let second = UUID()
    #expect(try other.ingest(transcript(second, 1, "Good morning", at: 1)).isEmpty)
    #expect(other.flush(at: 3) == ["Good morning"])
    #expect(try other.ingest(transcript(second, 2, "Good morning everyone.", final: true, at: 4)) == ["everyone."])
}
