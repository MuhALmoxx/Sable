import XCTest

/// Batch translation with the offline mock provider (-mockTranslation): select the two seeded
/// videos in the library, translate them together, find the Arabic track in the player, and see a
/// second batch skip both. Also: the one confirmation of a paid provider, and the library strip
/// while a batch runs with its sheet closed.
final class BatchTranslationUITests: SableUITestCase {
    func testSelectTwoVideosTranslateAllThenASecondBatchSkipsBoth() throws {
        launch(Launch.seededWithMockTranslation + ["-mockTranslationDelay", "0.3"])

        openBatchSheetForBothSeededVideos()
        let start = waitForReviewToBeReady()
        XCTAssertTrue(element(AX.Batch.source(Fixture.mkvTitle)).exists, "The review shows the track that will be translated")
        attachScreenshot("13-batch-review")
        start.tap()
        XCTAssertFalse(element(AX.Translation.confirmPaid).waitForExistence(timeout: 2),
                       "The paid confirmation appeared: -mockTranslation selects the free mock provider")

        waitForBatchItem(Fixture.mkvTitle, toBe: "Done")
        waitForBatchItem(Fixture.mp4Title, toBe: "Done")
        let progress = waitFor(AX.Batch.progressLabel, timeout: Timeout.control)
        waitForLabel(of: progress, timeout: Timeout.control, description: "the overall progress shows 2 of 2 videos") {
            $0.contains("2 of 2 videos")
        }
        attachScreenshot("13b-batch-done")
        finishBatch()

        // The Arabic track of a translated video is in the player's subtitle list.
        openLibraryItem(Fixture.mkvTitle)
        selectSubtitleTrack(prefix: "tr:ar:")
        restartPlaybackFromBeginning()
        let arabic = waitForSubtitleText(timeout: 30, description: "Arabic subtitle text is shown") { self.containsArabic($0) }
        XCTAssertFalse(containsEnglishDialogue(arabic), "The overlay should show the translation, not the English line: \(arabic)")
        let close = playerControl(AX.Player.close)
        XCTAssertTrue(isVisible(close), "The player's close button is not reachable")
        close.tap()
        XCTAssertTrue(waitForDisappearance(of: element(AX.Player.screen), timeout: Timeout.screen), "The player did not close")

        // A second batch over the same videos has nothing to translate.
        openBatchSheetForBothSeededVideos()
        waitForReviewToBeReady().tap()
        waitForBatchItem(Fixture.mkvTitle, toBe: "Skipped")
        waitForBatchItem(Fixture.mp4Title, toBe: "Skipped")
        attachScreenshot("13c-batch-skipped")
        finishBatch()
    }

    func testAPaidProviderShowsOneConfirmationBeforeAnythingIsSent() throws {
        launch(Launch.seededWithMockTranslation + ["-mockTranslationDelay", "0.2", "-mockTranslationPaid"])

        openBatchSheetForBothSeededVideos()
        waitForReviewToBeReady().tap()

        // One confirmation for both videos; nothing is translated before it.
        let confirm = waitFor(AX.Translation.confirmPaid, timeout: Timeout.translation)
        let estimate = waitFor(AX.Batch.estimate, timeout: Timeout.control)
        XCTAssertTrue(estimate.label.contains("2 videos"), "The totals should cover both videos: \(estimate.label)")
        XCTAssertFalse(element(AX.Batch.item(Fixture.mkvTitle)).exists, "Progress rows appeared before the confirmation")
        attachScreenshot("14-batch-confirmation")

        // "Not now" goes back to the review without starting anything.
        waitFor(AX.Translation.cancelConfirm, timeout: Timeout.control).tap()
        XCTAssertTrue(waitForDisappearance(of: confirm), "The confirmation stayed after Not now")
        XCTAssertFalse(element(AX.Batch.item(Fixture.mkvTitle)).exists, "Not now must not start the batch")

        waitForReviewToBeReady().tap()
        waitFor(AX.Translation.confirmPaid, timeout: Timeout.translation).tap()
        waitForBatchItem(Fixture.mkvTitle, toBe: "Done")
        waitForBatchItem(Fixture.mp4Title, toBe: "Done")
        finishBatch()
    }

    func testClosingTheSheetKeepsTranslatingAndTheStripOpensTheBatchAgain() throws {
        // 3 lines per request, 2 s per request: long enough to close the sheet while it works.
        launch(Launch.seededWithMockTranslation + ["-mockTranslationDelay", "2.0"])

        openBatchSheetForBothSeededVideos()
        waitForReviewToBeReady().tap()
        waitFor(AX.Batch.progressLabel, timeout: Timeout.translation)
        closeSheetIfPresent(AX.Batch.sheet)
        XCTAssertTrue(waitForDisappearance(of: element(AX.Batch.sheet), timeout: Timeout.control), "The batch sheet did not close")

        // The library shows one line about the batch; select mode has ended.
        let strip = waitFor(AX.Batch.strip, timeout: Timeout.control)
        XCTAssertTrue(strip.label.contains("Translating") || strip.label.contains("Batch finished"),
                      "Unexpected strip text: \(strip.label)")
        XCTAssertFalse(element(AX.LibrarySelection.bar).exists, "Select mode should end once the batch has started")
        attachScreenshot("15-batch-strip")

        strip.tap()
        waitFor(AX.Batch.sheet, timeout: Timeout.screen)
        waitForBatchItem(Fixture.mkvTitle, toBe: "Done")
        waitForBatchItem(Fixture.mp4Title, toBe: "Done")
        finishBatch()
        XCTAssertTrue(waitForDisappearance(of: element(AX.Batch.strip), timeout: Timeout.control),
                      "Done should clear the batch and its strip")
    }

    // MARK: Helpers

    /// Select mode -> both seeded videos -> "Translate…".
    private func openBatchSheetForBothSeededVideos(file: StaticString = #filePath, line: UInt = #line) {
        waitFor(AX.LibrarySelection.toggle, timeout: Timeout.screen, file: file, line: line).tap()
        waitFor(AX.LibrarySelection.bar, timeout: Timeout.control, file: file, line: line)
        for title in [Fixture.mkvTitle, Fixture.mp4Title] {
            waitFor(AX.Library.item(title), timeout: Timeout.screen, file: file, line: line).tap()
        }
        let count = waitFor(AX.LibrarySelection.count, timeout: Timeout.control, file: file, line: line)
        waitForLabel(of: count, timeout: Timeout.control, description: "two videos are selected", file: file, line: line) {
            $0.hasPrefix("2 ")
        }
        waitFor(AX.LibrarySelection.translate, timeout: Timeout.control, file: file, line: line).tap()
        waitFor(AX.Batch.sheet, timeout: Timeout.screen, file: file, line: line)
    }

    /// The review is ready when both videos' tracks are listed: "Translate all (2)" is enabled.
    @discardableResult
    private func waitForReviewToBeReady(file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let start = waitFor(AX.Batch.start, timeout: Timeout.screen, file: file, line: line)
        let ready = waitUntil("the review lists both videos' subtitles", timeout: Timeout.playback) {
            start.exists && start.isEnabled && start.label.contains("(2)")
        }
        XCTAssertTrue(ready, "Translate all never became available (label '\(start.exists ? start.label : "")')", file: file, line: line)
        return start
    }

    /// Waits until the progress row of `title` reports `state` ("Done", "Skipped", …) as its
    /// accessibility value. Reads through `snapshot()`, which throws instead of failing the test
    /// while the sheet is still switching from the review to the progress list.
    private func waitForBatchItem(_ title: String, toBe state: String, timeout: TimeInterval = Timeout.translation,
                                  file: StaticString = #filePath, line: UInt = #line) {
        let row = element(AX.Batch.item(title))
        var last = "not shown"
        let reached = waitUntil("'\(title)' is \(state)", timeout: timeout) {
            guard let snapshot = try? row.snapshot() else { return false }
            last = (snapshot.value as? String) ?? snapshot.label
            return last == state
        }
        XCTAssertTrue(reached, "'\(title)' never became \(state) (last state: \(last))", file: file, line: line)
    }

    /// "Done" in a finished batch closes the sheet and forgets the batch.
    private func finishBatch(file: StaticString = #filePath, line: UInt = #line) {
        waitFor(AX.Batch.done, timeout: Timeout.control, file: file, line: line).tap()
        if !waitForDisappearance(of: element(AX.Batch.sheet), timeout: Timeout.control) {
            closeSheetIfPresent(AX.Batch.sheet)
        }
        XCTAssertFalse(element(AX.Batch.sheet).exists, "The batch sheet stayed open after Done", file: file, line: line)
    }
}
