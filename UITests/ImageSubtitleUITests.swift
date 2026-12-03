import XCTest

/// Image subtitles (docs/IMAGE-SUBTITLES.md). `-seedImageSubtitles` adds "Night Roof (PGS)": the
/// fixture clip without any text subtitle track; its English subtitles are pictures (a PGS track
/// and a VobSub track). `-mockOCR` replaces Apple's Vision with a recogniser that returns the
/// fixture's known lines, so these journeys do not depend on Vision being available in the CI
/// simulator (what Vision really reads is a unit test, SubtitleOCRServiceTests).
/// `-mockOCRDelay <seconds>` makes the mock take that long per picture, so the reading stage stays
/// on screen long enough to be looked at and cancelled.
final class ImageSubtitleUITests: SableUITestCase {
    private enum Pictures {
        static let title = "Night Roof (PGS)"
        static let launch = ["-uiTesting", "-seedImageSubtitles", "-mockOCR", "-mockTranslation"]
        /// Both subtitle tracks of the fixture are embedded Matroska image tracks.
        static let trackPrefix = "emb:mkv:"
        /// Nine pictures at 3 s each: the reading takes about 27 s however fast the machine is,
        /// so a slow CI runner still finds the reading stage on screen.
        static let slowReading = ["-mockOCRDelay", "3.0"]
    }

    // MARK: Journeys

    /// Translate sheet: the image track can be chosen, its text is read from the pictures (with
    /// progress), then it is translated like a text track and the Arabic track is drawn.
    func testTranslateAnImageSubtitleTrackToArabic() throws {
        launch(Pictures.launch + Pictures.slowReading + ["-mockTranslationDelay", "0.3"])
        openLibraryItem(Pictures.title)
        openTranslationSheet()

        // The video has no text track, so the English image track is the source and the sheet
        // starts reading it at once. Only a few looks are taken while the reading runs; the rest
        // is checked when it has finished.
        waitFor(AX.ImageSubtitles.readingLabel, timeout: Timeout.screen)
        var lastReading = ""
        let counted = waitUntil("the reading reports lines", timeout: Timeout.playback) {
            guard let label = self.readingText() else { return false }
            lastReading = label
            return (Self.linesRead(in: label) ?? 0) >= 1
        }
        XCTAssertTrue(counted, "The reading never reported a line (last text: '\(lastReading)')")
        XCTAssertTrue(lastReading.contains("Reading the subtitles from images"), "Unexpected reading text: \(lastReading)")
        XCTAssertNotNil(Self.progressFraction(from: lastReading), "The reading text shows no percentage: \(lastReading)")
        if let note = try? element(AX.ImageSubtitles.onDeviceNote).snapshot() {
            XCTAssertTrue(note.label.contains("on this iPhone"), "The reading stage says where recognition runs: \(note.label)")
            XCTAssertTrue(element(AX.ImageSubtitles.cancelReading).exists, "The reading stage offers Cancel")
            bringIntoView(element(AX.ImageSubtitles.readingLabel))
            attachScreenshot("16-image-subtitles-reading")
        } else {
            XCTAssertTrue(element(AX.Translation.start).exists, "The on-device note is missing from the reading stage")
        }

        // When the reading is done the sheet continues as for a text track.
        waitFor(AX.Translation.start, timeout: Timeout.translation)
        XCTAssertFalse(element(AX.ImageSubtitles.readingLabel).exists, "The reading stage stayed after the reading finished")
        let readNote = waitFor(AX.ImageSubtitles.note, timeout: Timeout.control)
        XCTAssertTrue(readNote.label.contains("Read from images"), "Unexpected note: \(readNote.label)")
        let track = elements(withIdentifierPrefix: AX.Translation.sourceTrack(Pictures.trackPrefix)).firstMatch
        XCTAssertTrue(track.waitForExistence(timeout: Timeout.control), "The image track is not listed as a source")
        XCTAssertTrue(track.isEnabled, "A PGS track in an MKV file must be selectable")
        XCTAssertTrue(track.isSelected, "The image track should be the selected source")
        XCTAssertTrue(track.label.contains("Image"), "The row should carry the Image tag: \(track.label)")
        startMockTranslation()
        waitForTranslationToFinish()
        attachScreenshot("16b-image-subtitles-translated")

        showArabicTrack()
        restartPlaybackFromBeginning()   // the clip is only 40 s long and kept playing meanwhile
        let arabic = waitForSubtitleText(timeout: 30, description: "Arabic subtitle text is shown") { self.containsArabic($0) }
        XCTAssertFalse(containsEnglishDialogue(arabic), "The overlay should show the translation, not the English line: \(arabic)")
        _ = playerControl(AX.Player.playPause)
        attachScreenshot("16c-image-subtitles-arabic")
    }

    /// Cancel stops the reading and keeps what was read; "Continue reading" finishes it.
    func testCancelReadingThenContinue() throws {
        launch(Pictures.launch + Pictures.slowReading)
        openLibraryItem(Pictures.title)
        openTranslationSheet()

        waitFor(AX.ImageSubtitles.readingLabel, timeout: Timeout.screen)
        var lastReading = ""
        let counted = waitUntil("the reading reports lines", timeout: Timeout.playback) {
            guard let label = self.readingText() else { return false }
            lastReading = label
            return (Self.linesRead(in: label) ?? 0) >= 1
        }
        XCTAssertTrue(counted, "The reading never reported a line (last text: '\(lastReading)')")
        waitFor(AX.ImageSubtitles.cancelReading, timeout: Timeout.control).tap()

        let resume = waitFor(AX.ImageSubtitles.continueReading, timeout: Timeout.control)
        let stopped = waitFor(AX.ImageSubtitles.readingStopped, timeout: Timeout.control)
        XCTAssertTrue(stopped.label.contains("Reading stopped"), "Unexpected text after Cancel: \(stopped.label)")
        XCTAssertFalse(element(AX.ImageSubtitles.readingLabel).exists, "The reading stage stayed after Cancel")
        XCTAssertFalse(element(AX.Translation.start).exists, "A track that was only partly read cannot be translated")
        bringIntoView(resume)
        attachScreenshot("16d-image-subtitles-stopped")

        resume.tap()
        XCTAssertTrue(waitUntil("the reading continues or has finished", timeout: Timeout.control) {
            self.element(AX.ImageSubtitles.readingLabel).exists || self.element(AX.Translation.start).exists
        }, "Continue reading did nothing")
        waitFor(AX.Translation.start, timeout: Timeout.translation)
        XCTAssertTrue(element(AX.ImageSubtitles.note).exists, "The note about reading from images is missing")
    }

    /// Batch: a video whose only subtitles are pictures is not left out; its image track is
    /// chosen, read and translated together with a video that has text subtitles.
    func testABatchIncludesTheVideoWhoseSubtitlesArePictures() throws {
        launch(["-uiTesting", "-seedLibrary", "-seedImageSubtitles", "-mockOCR", "-mockTranslation", "-mockTranslationDelay", "0.3"])

        waitFor(AX.LibrarySelection.toggle, timeout: Timeout.screen).tap()
        waitFor(AX.LibrarySelection.bar, timeout: Timeout.control)
        for title in [Pictures.title, Fixture.mkvTitle] {
            waitFor(AX.Library.item(title), timeout: Timeout.screen).tap()
        }
        let count = waitFor(AX.LibrarySelection.count, timeout: Timeout.control)
        waitForLabel(of: count, timeout: Timeout.control, description: "two videos are selected") { $0.hasPrefix("2 ") }
        waitFor(AX.LibrarySelection.translate, timeout: Timeout.control).tap()
        waitFor(AX.Batch.sheet, timeout: Timeout.screen)

        // Review: both videos are included; the picture video shows its image track.
        let start = waitFor(AX.Batch.start, timeout: Timeout.screen)
        let ready = waitUntil("the review lists both videos' subtitles", timeout: Timeout.playback) {
            start.exists && start.isEnabled && start.label.contains("(2)")
        }
        XCTAssertTrue(ready, "Translate all never offered both videos (label '\(start.exists ? start.label : "")')")
        let source = waitFor(AX.Batch.source(Pictures.title), timeout: Timeout.control)
        XCTAssertTrue(source.label.contains("PGS") && source.label.contains("image"),
                      "The review should show the image track that will be read: \(source.label)")
        XCTAssertFalse(source.label.contains("Only image-based"), "The video is still left out: \(source.label)")
        let include = waitFor(AX.Batch.include(Pictures.title), timeout: Timeout.control)
        XCTAssertEqual(include.value as? String, "On", "The video with image subtitles should be included")
        attachScreenshot("17-batch-image-subtitles-review")

        start.tap()
        XCTAssertFalse(element(AX.Translation.confirmPaid).waitForExistence(timeout: 2),
                       "The paid confirmation appeared: -mockTranslation selects the free mock provider")
        waitForBatchItem(Pictures.title, toBe: "Done")
        waitForBatchItem(Fixture.mkvTitle, toBe: "Done")
        attachScreenshot("17b-batch-image-subtitles-done")
        finishBatch()

        // The Arabic track of the picture video is a normal text track in the player.
        openLibraryItem(Pictures.title)
        selectSubtitleTrack(prefix: "tr:ar:")
        restartPlaybackFromBeginning()
        let arabic = waitForSubtitleText(timeout: 30, description: "Arabic subtitle text is shown") { self.containsArabic($0) }
        XCTAssertFalse(containsEnglishDialogue(arabic), "The overlay should show the translation, not the English line: \(arabic)")
    }

    // MARK: Helpers

    private func openTranslationSheet() {
        tapPlayerAction(AX.Player.translateButton)
        waitFor(AX.Translation.sheet, timeout: Timeout.screen)
    }

    /// The text of the reading stage, or nil when it is not on screen. Reads through `snapshot()`
    /// (which throws instead of failing the test): the stage disappears when the reading ends.
    private func readingText() -> String? {
        (try? element(AX.ImageSubtitles.readingLabel).snapshot())?.label
    }

    /// "Reading the subtitles from images… 34 % · 212 lines" -> 212.
    static func linesRead(in label: String) -> Int? {
        guard let range = label.range(of: #"\d+(?=\s+lines?\b)"#, options: .regularExpression) else { return nil }
        return Int(label[range])
    }

    /// Scrolls the sheet until `target` is on screen (for screenshots; a failure only means the
    /// screenshot shows the upper part of the sheet).
    private func bringIntoView(_ target: XCUIElement) {
        for _ in 0..<3 where !isVisible(target) {
            app.swipeUp()
        }
    }

    /// Starts the translation with the mock provider (free: no confirmation may appear).
    private func startMockTranslation(file: StaticString = #filePath, line: UInt = #line) {
        let start = waitFor(AX.Translation.start, timeout: Timeout.screen, file: file, line: line)
        let mockOption = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'mock'")).firstMatch
        if mockOption.exists && mockOption.isHittable && !mockOption.isSelected {
            mockOption.tap()
        }
        start.tap()
        let confirm = element(AX.Translation.confirmPaid)
        if confirm.waitForExistence(timeout: 2) {
            XCTFail("The paid-provider confirmation appeared: -mockTranslation should select the free mock provider",
                    file: file, line: line)
        }
    }

    /// Fraction 0...1 from the translation progress label, or the progress bar's value.
    private func translationFraction() -> Double? {
        if let snap = try? element(AX.Translation.progressLabel).snapshot(),
           let fraction = Self.progressFraction(from: snap.label) { return fraction }
        if let snap = try? element(AX.Translation.progress).snapshot() {
            if let value = snap.value as? String, let fraction = Self.progressFraction(from: value) { return fraction }
            if let fraction = Self.progressFraction(from: snap.label) { return fraction }
        }
        return nil
    }

    private func waitForTranslationToFinish(file: StaticString = #filePath, line: UInt = #line) {
        var last: Double?
        let done = waitUntil("translation reaches 100 %", timeout: Timeout.translation) {
            last = self.translationFraction() ?? last
            if let last, last >= 0.999 { return true }
            return self.element(AX.Translation.showArabic).exists || self.element(AX.Translation.export).exists
        }
        XCTAssertTrue(done, "Translation did not complete (last progress \(String(describing: last)))", file: file, line: line)
    }

    /// Activates the Arabic track: the sheet's "show Arabic" action, else the tr:ar: row.
    private func showArabicTrack(file: StaticString = #filePath, line: UInt = #line) {
        let showArabic = element(AX.Translation.showArabic)
        if showArabic.waitForExistence(timeout: Timeout.control) {
            showArabic.tap()
        } else {
            closeSheetIfPresent(AX.Translation.sheet)
            selectSubtitleTrack(prefix: "tr:ar:", file: file, line: line)
        }
        closeSheetIfPresent(AX.Translation.sheet)
    }

    /// Waits until the batch's progress row of `title` reports `state` as its accessibility value.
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
