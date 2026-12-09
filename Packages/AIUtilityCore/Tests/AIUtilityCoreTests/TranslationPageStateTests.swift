import Foundation
import Testing
@testable import AIUtilityCore

// Translation-page state shared by all windows (review P2-1 … P2-4).
// Mutating calls stay outside #expect/#require, whose expansion may pass the receiver as an immutable value.

// MARK: - OCR text belongs to one image; edits are never overwritten silently

@Test func screenshotTextFromThePreviousImageNeedsRecognitionOrConfirmation() {
    var draft = ScreenshotTextDraft()
    draft.imageChanged()
    var outcome = draft.recognized("first image text", image: draft.image)
    #expect(outcome == .applied)
    #expect(!draft.isFromAnotherImage)

    // A new image is shown; its recognition fails or is cancelled, so no result arrives. The old text stays but is
    // marked as coming from another image until it is re-recognised or confirmed.
    draft.imageChanged()
    #expect(draft.text == "first image text")
    #expect(draft.isFromAnotherImage)
    draft.confirmForCurrentImage()
    #expect(!draft.isFromAnotherImage)

    // A late result for an image that is no longer shown is dropped.
    let started = draft.image
    draft.imageChanged()
    outcome = draft.recognized("late text", image: started)
    #expect(outcome == .staleImage)
    #expect(draft.text == "first image text")
    #expect(draft.isFromAnotherImage)

    // Recognising the image shown now replaces unedited recognition text and clears the mark.
    outcome = draft.recognized("third image text", image: draft.image)
    #expect(outcome == .applied)
    #expect(draft.text == "third image text")
    #expect(!draft.isFromAnotherImage)
}

@Test func screenshotTextTypedIntoAnEmptyFieldBelongsToTheShownImage() {
    var draft = ScreenshotTextDraft()
    draft.imageChanged()
    // Recognition of the first image failed; the user types the text by hand.
    draft.edit("typed by hand")
    #expect(!draft.isFromAnotherImage)
    #expect(draft.hasManualEdits)
    draft.imageChanged()
    #expect(draft.isFromAnotherImage)
    // Clearing the text and typing again attaches it to the image shown now.
    draft.edit("")
    draft.edit("typed again")
    #expect(!draft.isFromAnotherImage)
}

@Test func reRecognitionNeverOverwritesManualEditsSilently() {
    var draft = ScreenshotTextDraft()
    draft.imageChanged()
    var outcome = draft.recognized("recognised", image: draft.image)
    #expect(outcome == .applied)
    #expect(!draft.hasManualEdits)
    draft.edit("recognised, proofread")
    #expect(draft.hasManualEdits)

    // A new result waits for the user's choice; the edited text stays.
    outcome = draft.recognized("recognised again", image: draft.image)
    #expect(outcome == .needsConfirmation)
    #expect(draft.text == "recognised, proofread")
    #expect(draft.pendingRecognition == "recognised again")

    // Keeping drops the pending result.
    draft.keepEditedText()
    #expect(draft.pendingRecognition == nil)
    #expect(draft.text == "recognised, proofread")

    // Replacing keeps the edited version restorable, and restoring can be undone.
    outcome = draft.recognized("recognised once more", image: draft.image)
    #expect(outcome == .needsConfirmation)
    let accepted = draft.acceptPendingRecognition()
    #expect(accepted)
    #expect(draft.text == "recognised once more")
    #expect(draft.canRestorePrevious)
    draft.restorePrevious()
    #expect(draft.text == "recognised, proofread")
    draft.restorePrevious()
    #expect(draft.text == "recognised once more")

    // A new image drops a pending result.
    draft.edit("edited again")
    outcome = draft.recognized("pending", image: draft.image)
    #expect(outcome == .needsConfirmation)
    draft.imageChanged()
    #expect(draft.pendingRecognition == nil)
    let acceptedAfterImageChange = draft.acceptPendingRecognition()
    #expect(!acceptedAfterImageChange)
    #expect(draft.text == "edited again")
}

@Test func emptyRecognitionKeepsExistingTextAndUneditedTextIsRestorable() {
    var draft = ScreenshotTextDraft()
    draft.imageChanged()
    var outcome = draft.recognized("long recognised text", image: draft.image)
    #expect(outcome == .applied)
    outcome = draft.recognized("  \n", image: draft.image)
    #expect(outcome == .keptExisting)
    #expect(draft.text == "long recognised text")

    // Unedited recognition text is replaced without a prompt, but the replaced text can still be restored.
    draft.imageChanged()
    outcome = draft.recognized("next image", image: draft.image)
    #expect(outcome == .applied)
    draft.restorePrevious()
    #expect(draft.text == "long recognised text")
    #expect(draft.isFromAnotherImage)
}

// MARK: - Operations shared by windows are owned by the page that started them

@Test func sharedOperationsRunOnceAndBelongToTheirStarter() throws {
    var operations = OwnedOperations<String>()
    let windowA = UUID(), windowB = UUID()
    let started = operations.begin("translate", owner: windowA)
    let first = try #require(started)
    // A second window cannot start the same operation while it runs; it sees the first window as the owner.
    let second = operations.begin("translate", owner: windowB)
    #expect(second == nil)
    #expect(operations.owner(of: "translate") == windowA)
    // Window B disappearing cancels only what B owns.
    #expect(operations.tickets(ownedBy: windowB).isEmpty)
    #expect(operations.tickets(ownedBy: windowA) == [first])
    let recognition = operations.begin("recognize", owner: windowB)
    let ocr = try #require(recognition)
    #expect(operations.tickets(ownedBy: windowB) == [ocr])

    var finished = operations.finish(first)
    #expect(finished)
    #expect(!operations.isCurrent(first))
    // A newer run by another window: the old ticket can no longer apply results or finish it.
    let restarted = operations.begin("translate", owner: windowB)
    let newer = try #require(restarted)
    #expect(newer != first)
    finished = operations.finish(first)
    #expect(!finished)
    #expect(operations.isCurrent(newer))
}

// MARK: - Language pair: one loaded state per feature, versioned reads and saves

@Test func lateLanguageReadsNeverReplaceANewerSelectionOrAnotherFeature() throws {
    var selections = TranslationLanguageSelections()
    // Not loaded yet: nothing to translate or recognise with, and selections are ignored.
    #expect(selections.languages(for: .discordScreenshot) == nil)
    let early = selections.select(TranslationLanguages(source: .japanese, target: .english), for: .discordScreenshot)
    #expect(early == nil)

    // Screenshot → subtitle → screenshot before the reads return.
    let firstRead = selections.beginLoad(.discordScreenshot)
    let screenshotRead = try #require(firstRead)
    let secondRead = selections.beginLoad(.videoSubtitle)
    let subtitleRead = try #require(secondRead)
    let thirdRead = selections.beginLoad(.discordScreenshot)
    let newerScreenshotRead = try #require(thirdRead)
    var applied = selections.finishLoad(subtitleRead, value: TranslationLanguages(source: .korean, target: .simplifiedChinese))
    #expect(applied)
    applied = selections.finishLoad(screenshotRead, value: TranslationLanguages(source: .english, target: .japanese))
    #expect(!applied)
    #expect(selections.languages(for: .discordScreenshot) == nil)
    applied = selections.finishLoad(newerScreenshotRead, value: TranslationLanguages(source: .japanese, target: .simplifiedChinese))
    #expect(applied)
    #expect(selections.languages(for: .discordScreenshot) == TranslationLanguages(source: .japanese, target: .simplifiedChinese))
    #expect(selections.languages(for: .videoSubtitle) == TranslationLanguages(source: .korean, target: .simplifiedChinese))

    // A re-read still in flight when the user picks a pair is dropped when it returns.
    let reread = selections.beginLoad(.discordScreenshot)
    let rereadTicket = try #require(reread)
    let chosen = TranslationLanguages(source: .english, target: .korean)
    let selected = selections.select(chosen, for: .discordScreenshot)
    #expect(selected != nil)
    applied = selections.finishLoad(rereadTicket, value: TranslationLanguages())
    #expect(!applied)
    #expect(selections.languages(for: .discordScreenshot) == chosen)
    // The other feature is untouched.
    #expect(selections.languages(for: .videoSubtitle) == TranslationLanguages(source: .korean, target: .simplifiedChinese))
}

@Test func onlyTheNewestLanguageSaveIsWrittenAndReported() throws {
    var selections = TranslationLanguageSelections()
    let read = selections.beginLoad(.videoSubtitle)
    selections.finishLoad(try #require(read), value: TranslationLanguages())
    let first = selections.select(TranslationLanguages(source: .japanese, target: .simplifiedChinese), for: .videoSubtitle)
    let firstSave = try #require(first)
    let second = selections.select(TranslationLanguages(source: .korean, target: .simplifiedChinese), for: .videoSubtitle)
    let secondSave = try #require(second)
    // The older save is skipped (the newer one writes); its failure would not be reported.
    #expect(!selections.isLatestSave(firstSave))
    #expect(selections.isLatestSave(secondSave))
    var recorded = selections.finishSave(firstSave, succeeded: false)
    #expect(!recorded)
    #expect(selections.problem(for: .videoSubtitle) == nil)
    // While a save is pending, a page re-read cannot replace the newer pair with what is on disk.
    let blockedRead = selections.beginLoad(.videoSubtitle)
    #expect(blockedRead == nil)

    // A failed save keeps the selection in use (OCR and translation keep using what is shown) and is reported.
    recorded = selections.finishSave(secondSave, succeeded: false)
    #expect(recorded)
    #expect(selections.problem(for: .videoSubtitle) == .saveFailed)
    #expect(selections.languages(for: .videoSubtitle) == TranslationLanguages(source: .korean, target: .simplifiedChinese))
    let readAfterFailure = selections.beginLoad(.videoSubtitle)
    #expect(readAfterFailure == nil)
    // Unchanged selections do not start a save.
    let unchanged = selections.select(TranslationLanguages(source: .korean, target: .simplifiedChinese), for: .videoSubtitle)
    #expect(unchanged == nil)
}

@Test func failedLanguageReadFallsBackToDefaultsOnce() throws {
    var selections = TranslationLanguageSelections()
    let read = selections.beginLoad(.discordScreenshot)
    let applied = selections.finishLoad(try #require(read), value: nil)
    #expect(applied)
    #expect(selections.languages(for: .discordScreenshot) == TranslationLanguages())
    #expect(selections.problem(for: .discordScreenshot) == .loadFailed)
    // A later read that fails keeps the pair already shown; one that succeeds replaces it and clears the problem.
    let chosen = TranslationLanguages(source: .japanese, target: .english)
    let selected = selections.select(chosen, for: .discordScreenshot)
    selections.finishSave(try #require(selected), succeeded: true)
    let failedAgain = selections.beginLoad(.discordScreenshot)
    selections.finishLoad(try #require(failedAgain), value: nil)
    #expect(selections.languages(for: .discordScreenshot) == chosen)
    let succeeded = selections.beginLoad(.discordScreenshot)
    selections.finishLoad(try #require(succeeded), value: chosen)
    #expect(selections.problem(for: .discordScreenshot) == nil)
}
