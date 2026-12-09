import Foundation

/// A recognizer epoch gets a fresh utteranceID. Sequence numbers increase within that epoch.
/// timestamp is monotonic elapsed seconds supplied by the producer, not video wall-clock time.
public struct SpeechTranscript: Sendable, CustomStringConvertible, CustomReflectable {
    public let utteranceID: UUID
    public let sequence: UInt64
    public let text: String
    public let isFinal: Bool
    public let timestamp: TimeInterval
    public init(utteranceID: UUID, sequence: UInt64, text: String, isFinal: Bool, timestamp: TimeInterval) {
        self.utteranceID = utteranceID; self.sequence = sequence; self.text = text
        self.isFinal = isFinal; self.timestamp = timestamp
    }
    public var description: String { "<SpeechTranscript: redacted>" }
    public var customMirror: Mirror { Mirror(self, children: ["transcript": "<redacted>"]) }
}

public struct SubtitlePolicy: Sendable {
    public let maxSegmentCharacters: Int
    public let maxTranscriptCharacters: Int
    public let maxPendingSegments: Int
    public let stabilityInterval: TimeInterval
    public init(maxSegmentCharacters: Int = 240, maxTranscriptCharacters: Int = 4096,
                maxPendingSegments: Int = 8, stabilityInterval: TimeInterval = 1.2) {
        self.maxSegmentCharacters = min(512, max(16, maxSegmentCharacters))
        self.maxTranscriptCharacters = min(8192, max(512, maxTranscriptCharacters))
        self.maxPendingSegments = min(32, max(1, maxPendingSegments))
        self.stabilityInterval = stabilityInterval.isFinite ? min(10, max(0.5, stabilityInterval)) : 1.2
    }
}

/// Bounded cumulative-hypothesis reducer. No context is sent beyond the emitted segment.
/// Already committed prefixes cannot be revised by a late recognizer hypothesis. When the recognizer only
/// re-punctuates, re-cases or corrects a few words inside the committed prefix, the confirmed boundary is mapped
/// onto the new hypothesis: nothing before it is sent again and new sentences after it are still emitted.
struct SubtitleSegmenter: Sendable {
    let policy: SubtitlePolicy
    private var utterance: UUID?
    private var sequence: UInt64 = 0
    private var hypothesis = ""
    /// Character offset in `hypothesis` up to which text is handled: published, or skipped as part of it.
    private var consumed = 0
    /// Character offset in `hypothesis` where the actually published content ends (`published <= consumed`).
    /// Letters absorbed into the last published word ("day" heard as "daydreaming") and the whitespace or closing
    /// punctuation skipped after a mapped boundary lie between the two. They were never sent, so a later hypothesis
    /// that withdraws them ("Good day now.") is aligned against the published content, not against that tail.
    private var published = 0
    /// The last emitted segment ended where the hypothesis ended, inside a word ("Hello world" flushed while
    /// still being spoken). If the recognizer then extends that word ("worlds"), its new letters belong to the
    /// confirmed word and must not start the next segment.
    private var openWordAtBoundary = false
    private var lastChanged: TimeInterval = 0
    private var lastTimestamp: TimeInterval = 0
    private var retired: [UUID] = []
    private(set) var duplicateEvents = 0

    init(policy: SubtitlePolicy) { self.policy = policy }

    mutating func ingest(_ value: SpeechTranscript) throws -> [String] {
        guard value.timestamp.isFinite, value.timestamp >= 0,
              value.text.count <= policy.maxTranscriptCharacters,
              value.text.utf8.count <= 24_576 else { throw AIUtilityError.invalidRequest }
        guard !retired.contains(value.utteranceID) else { duplicateEvents += 1; return [] }
        guard value.timestamp >= lastTimestamp else { duplicateEvents += 1; return [] }
        var output: [String] = []
        if utterance != value.utteranceID {
            if let old = utterance {
                output += drain(stableCount: hypothesis.count, final: true)
                retire(old)
            }
            utterance = value.utteranceID; sequence = 0; hypothesis = ""; consumed = 0; published = 0
            openWordAtBoundary = false
            lastChanged = value.timestamp; lastTimestamp = value.timestamp
        } else if value.sequence <= sequence || value.timestamp < lastTimestamp {
            duplicateEvents += 1; return []
        }
        var committed = String(hypothesis.prefix(consumed))
        let publishedText = String(hypothesis.prefix(published))
        if published < consumed, !value.text.hasPrefix(committed), value.text.hasPrefix(publishedText) {
            // The recognizer withdrew only the unpublished tail (letters absorbed into the last published word,
            // or skipped punctuation). Go back to the published end; what follows it now is new content, and
            // letters that again lengthen the published word are absorbed once more.
            consumed = published; committed = publishedText
            openWordAtBoundary = Self.endsInsideWord(Array(value.text), at: published)
        }
        guard value.text.hasPrefix(committed) else {
            if let mapped = Self.alignedBoundary(committed: publishedText, in: value.text) {
                // Only punctuation, case or a few words inside the confirmed region changed. That region stays
                // published as is and is never sent again; whatever follows the mapped boundary is new content.
                hypothesis = value.text; consumed = mapped.consumed; published = mapped.published
                openWordAtBoundary = consumed == value.text.count && Self.endsInsideWord(Array(value.text), at: consumed)
                sequence = value.sequence; lastTimestamp = value.timestamp; lastChanged = value.timestamp
                // A rewritten partial is not stable yet: the next agreeing partial, a flush or the final emits it.
                guard value.isFinal else { return output }
                output += drain(stableCount: hypothesis.count, final: true)
                retire(value.utteranceID); utterance = nil; hypothesis = ""; consumed = 0; published = 0
                return output
            }
            // The recognizer invalidated this hypothesis, including its uncommitted tail.
            // Keep the published prefix immutable, but never flush the obsolete tail later.
            hypothesis = committed
            sequence = value.sequence; lastTimestamp = value.timestamp; lastChanged = value.timestamp
            duplicateEvents += 1
            if value.isFinal {
                retire(value.utteranceID); utterance = nil; hypothesis = ""; consumed = 0; published = 0
            }
            return []
        }
        let common = zip(hypothesis, value.text).prefix(while: { $0.0 == $0.1 }).count
        if hypothesis != value.text { lastChanged = value.timestamp }
        hypothesis = value.text; sequence = value.sequence; lastTimestamp = value.timestamp
        if openWordAtBoundary {
            // Letters appended to the confirmed last word stay with it (already published as that word).
            let characters = Array(value.text)
            while consumed < characters.count, Self.isSpacedWordCharacter(characters[consumed]) { consumed += 1 }
            openWordAtBoundary = consumed == characters.count && Self.endsInsideWord(characters, at: consumed)
        }
        output += drain(stableCount: value.isFinal ? hypothesis.count : common, final: value.isFinal)
        if value.isFinal {
            retire(value.utteranceID); utterance = nil; hypothesis = ""; consumed = 0; published = 0
        }
        return output
    }

    mutating func flush(at time: TimeInterval) -> [String] {
        guard time.isFinite, time >= lastTimestamp,
              time - lastChanged >= policy.stabilityInterval,
              hypothesis.count - consumed >= 8 else { return [] }
        return drain(stableCount: hypothesis.count, final: true)
    }

    private mutating func retire(_ id: UUID) {
        retired.append(id)
        if retired.count > 32 { retired.removeFirst(retired.count - 32) }
    }
    private mutating func drain(stableCount: Int, final: Bool) -> [String] {
        var output: [String] = []
        let characters = Array(hypothesis)
        while consumed < stableCount {
            let end = min(stableCount, consumed + policy.maxSegmentCharacters)
            let candidate = characters[consumed..<end]
            let boundary: Int
            let windowFull = end - consumed == policy.maxSegmentCharacters
            if let punctuation = candidate.lastIndex(where: { ".!?。！？\n".contains($0) }),
               final || punctuation + 1 - consumed >= 12 {
                boundary = punctuation + 1
            } else if final || windowFull {
                // A full window whose only sentence end is too early to stand alone: cut at the window instead of
                // waiting forever (previously this stalled until silence or a final result).
                boundary = end
            } else { break }
            // Closing punctuation at the start belongs to the previous, already confirmed sentence.
            let piece = characters[consumed..<boundary].drop(while: { $0.isWhitespace || Self.closingPunctuation.contains($0) })
            let text = String(piece).trimmingCharacters(in: .whitespacesAndNewlines)
            consumed = boundary; published = boundary
            // Only a cut at the very end of the hypothesis can be a word still being spoken, also when that end
            // exactly fills the window. A forced cut at a full window inside longer text (boundary before the end)
            // is a split whose rest is already in the hypothesis and is sent next.
            openWordAtBoundary = boundary == characters.count && Self.endsInsideWord(characters, at: boundary)
            // A punctuation-only remainder (for example a final that only adds "!") is not a new subtitle.
            if text.contains(where: { Self.isComparable($0) }) { output.append(text) }
        }
        return output
    }

    private static let closingPunctuation: Set<Character> = [
        ".", "!", "?", "。", "！", "？", ",", "，", "、", ";", "；", ":", "：", ")", "）", "」", "』", "”", "’",
    ]
    /// Characters that carry content. Whitespace and punctuation are ignored when matching a rewritten prefix.
    private static func isComparable(_ character: Character) -> Bool {
        !character.isWhitespace && !character.isPunctuation
    }

    /// True when the character before `index` belongs to a word of a script that uses spaces.
    private static func endsInsideWord(_ characters: [Character], at index: Int) -> Bool {
        index > 0 && index <= characters.count && isSpacedWordCharacter(characters[index - 1])
    }

    /// Letters, digits and apostrophes of scripts that separate words with spaces (below the CJK blocks).
    private static func isSpacedWordCharacter(_ character: Character) -> Bool {
        (character.isLetter || character.isNumber || character == "'" || character == "\u{2019}")
            && character.unicodeScalars.allSatisfy { $0.value < 0x2E80 }
    }

    /// Maps the confirmed (already emitted) prefix onto a rewritten hypothesis. Returns the Character offset in
    /// `text` where new content starts, or nil when the rewrite changed too much of the confirmed prefix to align
    /// it safely (then the old invalidation rule applies). Comparison is case-insensitive and ignores whitespace
    /// and punctuation; at most a quarter of the confirmed content characters (and never more than 48) may differ.
    static func confirmedBoundary(committed: String, in text: String) -> Int? {
        alignedBoundary(committed: committed, in: text)?.consumed
    }

    /// Same alignment as `confirmedBoundary`. `published` is where the matched confirmed content ends in `text`;
    /// `consumed` also covers letters that lengthen or respell the last confirmed word and the whitespace or closing
    /// punctuation after it. Those were never published and may still be withdrawn by a later hypothesis.
    private static func alignedBoundary(committed: String, in text: String) -> (published: Int, consumed: Int)? {
        let confirmed = Array(committed).filter { isComparable($0) }.map { $0.lowercased() }
        let characters = Array(text)
        var keys: [String] = []
        var offsets: [Int] = []
        for (offset, character) in characters.enumerated() where isComparable(character) {
            keys.append(character.lowercased()); offsets.append(offset)
        }
        var shared = 0
        while shared < confirmed.count, shared < keys.count, confirmed[shared] == keys[shared] { shared += 1 }
        // The text only repeats the start of the confirmed content: the recognizer withdrew a confirmed tail
        // ("Good morning all" → "Good morning "). That tail stays published; aligning it away would send it again
        // once the recognizer says it again, so the invalidation rule applies instead.
        guard shared < keys.count || shared == confirmed.count else { return nil }
        var matched = shared
        if shared < confirmed.count {
            let allowed = min(48, confirmed.count / 4)
            guard let extra = alignedPrefixLength(Array(confirmed[shared...]), Array(keys[shared...]), allowed: allowed)
            else { return nil }
            matched += extra
        }
        let published = matched == 0 ? 0 : offsets[matched - 1] + 1
        var boundary = published
        // The rewrite may have lengthened or respelled the last confirmed word ("world" → "worlds", "We" → "We'll"):
        // a boundary inside a word moves to the word's end, so no piece of a confirmed word starts the next segment.
        // Scripts written without spaces (CJK) are not extended: each character can be a word of its own.
        if boundary > 0 {
            while boundary < characters.count, isSpacedWordCharacter(characters[boundary - 1]),
                  isSpacedWordCharacter(characters[boundary]) { boundary += 1 }
        }
        while boundary < characters.count,
              characters[boundary].isWhitespace || closingPunctuation.contains(characters[boundary]) { boundary += 1 }
        return (published, boundary)
    }

    /// Banded edit distance between all of `confirmed` and a prefix of `candidate`. Returns the candidate prefix
    /// length with the fewest edits, or nil when every alignment needs more than `allowed` edits. Ties keep the
    /// shorter prefix so new words are not swallowed into the confirmed region. Work is bounded by the band.
    private static func alignedPrefixLength(_ confirmed: [String], _ candidate: [String], allowed: Int) -> Int? {
        guard allowed > 0, !confirmed.isEmpty else { return nil }
        let rows = confirmed.count
        let width = min(candidate.count, rows + allowed)
        let unreachable = Int.max / 4
        var previous = [Int](repeating: unreachable, count: width + 1)
        var current = [Int](repeating: unreachable, count: width + 1)
        for column in 0...min(width, allowed) { previous[column] = column }
        for row in 1...rows {
            let low = max(0, row - allowed)
            let high = min(width, row + allowed)
            guard low <= high else { return nil }
            if low > 0 { current[low - 1] = unreachable }
            var rowBest = unreachable
            for column in low...high {
                var cost = previous[column] + 1
                if column > 0 {
                    let substitution = previous[column - 1] + (confirmed[row - 1] == candidate[column - 1] ? 0 : 1)
                    cost = min(cost, substitution, current[column - 1] + 1)
                }
                current[column] = cost
                rowBest = min(rowBest, cost)
            }
            guard rowBest <= allowed else { return nil }
            swap(&previous, &current)
        }
        let low = max(0, rows - allowed)
        let high = min(width, rows + allowed)
        guard low <= high else { return nil }
        var best = -1
        var bestCost = allowed + 1
        for column in low...high where previous[column] < bestCost {
            best = column; bestCost = previous[column]
        }
        return best >= 0 ? best : nil
    }
}

public struct SubtitleMetrics: Sendable, Equatable {
    public let completed: Int
    public let failed: Int
    public let dropped: Int
    public let duplicateEvents: Int
    public let pending: Int
}
public enum SubtitleEvent: Sendable, CustomStringConvertible, CustomReflectable {
    case translated(session: UUID, ordinal: UInt64, text: String, apiMilliseconds: Double, queueMilliseconds: Double)
    case failed(session: UUID, ordinal: UInt64, error: AIUtilityError)
    case dropped(session: UUID, count: Int)
    case stopped(session: UUID)
    public var description: String { "<SubtitleEvent: text redacted>" }
    public var customMirror: Mirror { Mirror(self, children: ["event": "<redacted>"]) }
}

/// A single FIFO translator, isolated from audio capture, ASR and display. Never records content.
/// Stop/pause/seek/model changes invalidate the old handle, cancel and await the active operation.
public actor SubtitleTranslationSession {
    public typealias Translate = @Sendable (String, ProviderID, TranslationLanguages) async throws -> String
    private struct Segment: Sendable {
        let ordinal: UInt64
        let text: String
        let enqueued: ContinuousClock.Instant
    }
    private let translate: Translate
    private let policy: SubtitlePolicy
    private let diagnostics: TranslationDiagnostics?
    private var segmenter: SubtitleSegmenter
    private var handle: UUID?
    private var revision: UInt64 = 0
    private var provider: ProviderID = .openAI
    private var languages = TranslationLanguages()
    private var queue: [Segment] = []
    private var worker: Task<Void, Never>?
    private var ordinal: UInt64 = 0
    private var completed = 0
    private var failed = 0
    private var dropped = 0
    private var observers: [UUID: AsyncStream<SubtitleEvent>.Continuation] = [:]

    public init(engine: TranslationEngine, policy: SubtitlePolicy = SubtitlePolicy()) {
        self.init(policy: policy, diagnostics: engine.diagnostics) { text, provider, languages in
            try await engine.translate(text, provider: provider, feature: .videoSubtitle, languages: languages)
        }
    }
    public init(policy: SubtitlePolicy = SubtitlePolicy(), diagnostics: TranslationDiagnostics? = nil, translate: @escaping Translate) {
        self.translate = translate; self.policy = policy; self.segmenter = SubtitleSegmenter(policy: policy)
        self.diagnostics = diagnostics
    }
    deinit { worker?.cancel(); observers.values.forEach { $0.finish() } }

    /// Subscribe before starting. Stream buffering is bounded; UI should display newest events.
    public func events() throws -> AsyncStream<SubtitleEvent> {
        guard observers.count < 8 else { throw AIUtilityError.budgetExceeded }
        let id = UUID()
        let pair = AsyncStream<SubtitleEvent>.makeStream(bufferingPolicy: .bufferingNewest(32))
        observers[id] = pair.continuation
        pair.continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        return pair.stream
    }
    private func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }
    /// The owning controller calls this after stop when disposing its subscriptions.
    public func closeEventStreams() {
        observers.values.forEach { $0.finish() }; observers.removeAll()
    }

    /// Resume/seek/reconfigure by starting a fresh epoch. No replay of pre-pause audio or text.
    @discardableResult
    public func start(provider: ProviderID, languages: TranslationLanguages) async throws -> UUID {
        revision &+= 1
        let expected = revision
        await invalidate(expected: expected)
        guard revision == expected, !Task.isCancelled else { throw AIUtilityError.cancelled }
        self.provider = provider; self.languages = languages
        segmenter = SubtitleSegmenter(policy: policy)
        completed = 0; failed = 0; dropped = 0; ordinal = 0
        let id = UUID(); handle = id
        return id
    }
    public func stop() async {
        revision &+= 1
        await invalidate(expected: revision)
    }
    public func pause() async { await stop() }
    private func invalidate(expected: UInt64) async {
        let old = handle; handle = nil; queue.removeAll(keepingCapacity: false)
        segmenter = SubtitleSegmenter(policy: policy)
        let pending = worker; pending?.cancel()
        if let old { emit(.stopped(session: old)) }
        await pending?.value
        if revision == expected { worker = nil }
    }
    /// Cancellation is checked before the segmenter moves. After that, advancing the segmenter and queueing its
    /// segments happen in one step that cannot throw or suspend, so text is never consumed without being queued
    /// (or counted as dropped).
    public func ingest(_ transcript: SpeechTranscript, session: UUID) throws {
        guard handle == session else { return }
        guard !Task.isCancelled else { throw AIUtilityError.cancelled }
        var next = segmenter
        let texts = try next.ingest(transcript)
        segmenter = next
        enqueue(texts, session: session)
    }
    /// Producer calls this on a ~0.5 s timer for silence-driven segmentation.
    public func flushStable(at time: TimeInterval, session: UUID) throws {
        guard handle == session else { return }
        guard !Task.isCancelled else { throw AIUtilityError.cancelled }
        enqueue(segmenter.flush(at: time), session: session)
    }
    public func metrics() -> SubtitleMetrics {
        SubtitleMetrics(completed: completed, failed: failed, dropped: dropped, duplicateEvents: segmenter.duplicateEvents, pending: queue.count)
    }
    /// Must not throw or suspend: callers have already advanced the segmenter for these texts.
    private func enqueue(_ texts: [String], session: UUID) {
        var discarded = 0
        for text in texts {
            guard queue.count < policy.maxPendingSegments else { discarded += 1; continue }
            ordinal &+= 1
            queue.append(Segment(ordinal: ordinal, text: text, enqueued: ContinuousClock().now))
        }
        if discarded > 0 { dropped += discarded; emit(.dropped(session: session, count: discarded)) }
        if worker == nil, !queue.isEmpty {
            worker = Task { [weak self] in
                guard let self else { return }
                await self.drain(session: session)
            }
        }
    }
    private func drain(session: UUID) async {
        let clock = ContinuousClock()
        while handle == session, !Task.isCancelled, !queue.isEmpty {
            let segment = queue.removeFirst()
            let began = clock.now
            let wait = segment.enqueued.duration(to: began).milliseconds
            do {
                let text = try await translate(segment.text, provider, languages)
                guard handle == session, !Task.isCancelled else { break }
                await diagnostics?.record(stage: .subtitleQueueToOutput, milliseconds: segment.enqueued.duration(to: clock.now).milliseconds, outcome: .success)
                guard handle == session, !Task.isCancelled else { break }
                completed += 1
                emit(.translated(session: session, ordinal: segment.ordinal, text: text,
                                 apiMilliseconds: began.duration(to: clock.now).milliseconds, queueMilliseconds: wait))
            } catch {
                guard handle == session, !Task.isCancelled else { break }
                failed += 1
                let error = AIUtilityError.sanitized(error)
                emit(.failed(session: session, ordinal: segment.ordinal, error: error))
                if error == .cancelled {
                    queue.removeAll(); handle = nil
                    emit(.stopped(session: session)); break
                }
            }
        }
        // A concurrent stop/start owns worker clearing while waiting for cancellation acknowledgement.
        if handle == session { worker = nil }
    }
    private func emit(_ event: SubtitleEvent) { observers.values.forEach { $0.yield(event) } }
}

extension Duration {
    var milliseconds: Double { Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15 }
}
