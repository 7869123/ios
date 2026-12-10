import Foundation
import Testing
@testable import AIUtilityCapturePoC

// L06 of the 4b04a11 review: the PiP caption frame draws the end of the text that the box really holds (measured, not a
// fixed 90 characters) and draws only into a successfully locked pixel buffer. The measurement here is a stand-in for
// `NSString.boundingRect`: CJK characters take two units, everything else one, wrapped into lines of `width` units.
// How the frame looks in PiP on a device is unverified (技术诊断 · 未验收).

private func layout(width: Int, lines: Int) -> (String) -> Bool {
    { text in
        let units = text.reduce(0) { $0 + ($1.unicodeScalars.first.map { $0.value >= 0x2E80 } == true ? 2 : 1) }
        return (units + width - 1) / width <= lines
    }
}

/// The shown text without its leading "…" is the end of the caption.
private func isTail(_ shown: String, of text: String) -> Bool {
    text.hasSuffix(shown.hasPrefix("…") ? String(shown.dropFirst()) : shown)
}

@Test func captionThatFitsIsShownWhole() {
    let fits = layout(width: 20, lines: 3)
    #expect(captionTail("短字幕 short", fits: fits) == "短字幕 short")
    #expect(captionTail("", fits: fits) == "")
}

@Test func chineseCaptionKeepsAsManyNewestCharactersAsTheBoxHolds() {
    let text = String(repeating: "这是一段很长的实时中文字幕", count: 4)
    let fits = layout(width: 10, lines: 2) // 20 units: "…" plus 9 CJK characters.
    let shown = captionTail(text, fits: fits)
    #expect(shown == "…" + String(text.suffix(9)))
    #expect(fits(shown))
    #expect(!fits("…" + String(text.suffix(10)))) // One more character would not fit: the longest tail was chosen.
}

@Test func latinCaptionStartsAtAWholeWordAcrossLines() {
    let text = "alpha beta gamma delta epsilon"
    let fits = layout(width: 9, lines: 2) // "…" plus 17 characters would start inside "gamma".
    let shown = captionTail(text, fits: fits)
    #expect(shown == "…delta epsilon")
    #expect(fits(shown))
}

@Test func mixedMultilineCaptionsAlwaysFitAndEndWithTheNewestText() {
    let text = "第一行字幕\nsecond line of captions\n第三行 mixed 文本 with words 和标点。"
    for width in 2...24 {
        for lines in 1...4 {
            let fits = layout(width: width, lines: lines)
            let shown = captionTail(text, fits: fits)
            #expect(shown.isEmpty || fits(shown), "width \(width), lines \(lines)")
            #expect(isTail(shown, of: text), "width \(width), lines \(lines)")
            if fits(text) { #expect(shown == text) }
        }
    }
}

@Test func nothingFitsGivesAnEmptyFrameAndLongSessionsAreMeasuredABoundedNumberOfTimes() {
    #expect(captionTail("任何文字", fits: { $0.isEmpty }) == "")
    let long = String(repeating: "很长的会话字幕 ", count: 2_000)
    var calls = 0
    let shown = captionTail(long) { candidate in
        calls += 1
        return candidate.count <= 30
    }
    #expect(shown.count <= 30)
    #expect(isTail(shown, of: long))
    #expect(calls <= 16) // Binary search over at most the last 1 000 characters, not the whole session.
}

private struct LockFailure: Error, Equatable {}
private struct DrawFailure: Error, Equatable {}

/// Runs one locked draw and returns the error it threw, if any (kept outside #expect, whose closures should not mutate).
private func lockedDraw(lockResult: Int32, unlocks: inout Int, drew: inout Bool, failing: Bool = false) -> (any Error)? {
    do {
        try withLockedBuffer(lock: { lockResult }, unlock: { unlocks += 1 }, failure: LockFailure()) {
            drew = true
            if failing { throw DrawFailure() }
        }
        return nil
    } catch { return error }
}

@Test func failedPixelBufferLockDrawsNothingAndUnlocksNothing() {
    var drew = false, unlocks = 0
    let refused = lockedDraw(lockResult: -6661, unlocks: &unlocks, drew: &drew) // kCVReturnInvalidArgument
    #expect(refused as? LockFailure == LockFailure())
    #expect(!drew)
    #expect(unlocks == 0)

    let locked = lockedDraw(lockResult: 0, unlocks: &unlocks, drew: &drew)
    #expect(locked == nil)
    #expect(drew)
    #expect(unlocks == 1)

    // A drawing failure after a successful lock still unlocks exactly once.
    let failedDraw = lockedDraw(lockResult: 0, unlocks: &unlocks, drew: &drew, failing: true)
    #expect(failedDraw as? DrawFailure == DrawFailure())
    #expect(unlocks == 2)
}
