import Testing
@testable import AIUtilityCore

// Mutating calls stay outside assertion macro expansion (Swift 6 / Swift Testing compatibility).

@Test func keyCheckResultIsAcceptedWhenConfigurationIsUnchanged() {
    var tracker = KeyCheckTracker()
    let ticket = tracker.begin(.openAI)
    #expect(ticket.configurationVersion == 0)
    let applied = tracker.finish(ticket)
    #expect(applied)
}

@Test func keyCheckResultIsDiscardedAfterSaveReplaceSwitchOrDelete() {
    var tracker = KeyCheckTracker()
    // Save, Key replacement, model switch and deletion each bump the version once.
    for expectedVersion in UInt64(1)...4 {
        let stale = tracker.begin(.deepSeek)
        tracker.configurationChanged(.deepSeek)
        #expect(tracker.configurationVersion(of: .deepSeek) == expectedVersion)
        let applied = tracker.finish(stale)
        #expect(!applied)
    }
    // A check started under the new configuration is still accepted.
    let fresh = tracker.begin(.deepSeek)
    #expect(fresh.configurationVersion == 4)
    let applied = tracker.finish(fresh)
    #expect(applied)
}

@Test func keyCheckStartedBeforeChangeIsDiscardedEvenIfItFinishesLast() {
    var tracker = KeyCheckTracker()
    let old = tracker.begin(.anthropic)
    tracker.configurationChanged(.anthropic)
    let new = tracker.begin(.anthropic)
    let newApplied = tracker.finish(new)
    let oldApplied = tracker.finish(old)
    #expect(newApplied)
    #expect(!oldApplied)
}

@Test func newerKeyCheckSupersedesOlderOneForSameConfiguration() {
    var tracker = KeyCheckTracker()
    let first = tracker.begin(.openAI)
    let second = tracker.begin(.openAI)
    #expect(!tracker.accepts(first))
    #expect(tracker.accepts(second))
    let firstApplied = tracker.finish(first)
    let secondApplied = tracker.finish(second)
    #expect(!firstApplied)
    #expect(secondApplied)
}

@Test func keyCheckVersionsArePerProvider() {
    var tracker = KeyCheckTracker()
    let openAI = tracker.begin(.openAI)
    let deepSeek = tracker.begin(.deepSeek)
    tracker.configurationChanged(.openAI)
    #expect(tracker.configurationVersion(of: .deepSeek) == 0)
    let openAIApplied = tracker.finish(openAI)
    let deepSeekApplied = tracker.finish(deepSeek)
    #expect(!openAIApplied)
    #expect(deepSeekApplied)
}

@Test func keyCheckResultIsAppliedAtMostOnce() {
    var tracker = KeyCheckTracker()
    let ticket = tracker.begin(.openAI)
    let first = tracker.finish(ticket)
    let second = tracker.finish(ticket)
    #expect(first)
    #expect(!second)
    #expect(!tracker.accepts(ticket))
}
