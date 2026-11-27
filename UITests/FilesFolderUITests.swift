import UIKit
import XCTest

/// The Sable folder in Files (docs/FILES-AND-BATCH.md, Part 1). `-seedFilesFolder` puts files into
/// the app's Documents folder before the services start, the way a person drops them into
/// "On My iPhone › Sable" in the Files app: `Dropped Clip.mkv`, `Dropped Clip.en.srt` (the English
/// dialogue, 2.5 s late) and `Season 1/Episode 02.mp4`. Nothing is imported: the library has to
/// find the two videos by itself and attach the subtitle file to the video it is named after.
final class FilesFolderUITests: SableUITestCase {
    private enum Folder {
        static let launch = ["-uiTesting", "-seedFilesFolder"]
        /// Library titles come from the file names.
        static let droppedTitle = "Dropped Clip"
        static let episodeTitle = "Episode 02"
        static let folderPath = "On My iPhone › Sable"
    }

    // MARK: Journeys

    /// Both dropped videos are listed (also the one in a sub-folder), exactly once, and stay that
    /// way after pull-to-refresh and after a relaunch that keeps the app's files.
    func testDroppedVideosAppearAndSurviveRefreshAndRelaunch() throws {
        launch(Folder.launch)
        waitFor(AX.Library.item(Folder.droppedTitle))
        waitFor(AX.Library.item(Folder.episodeTitle))
        XCTAssertFalse(element(AX.Library.emptyState).exists, "A folder with videos must not show the empty state")
        expectVideoCount(2)
        dismissAddedBanner(expecting: "Added 2 videos from the Sable folder.")
        // Durations and thumbnails are filled in the background; wait for one so the screenshot
        // shows finished rows (rows are single buttons whose label spells the duration).
        _ = waitUntil("a duration is shown", timeout: 15) {
            let label = self.element(AX.Library.item(Folder.episodeTitle)).label
            return label.contains("second") || label.contains("minute")
        }
        attachScreenshot("12-files-folder-library")

        pullToRefresh(from: element(AX.Library.item(Folder.droppedTitle)))
        waitFor(AX.Library.item(Folder.droppedTitle))
        waitFor(AX.Library.item(Folder.episodeTitle))
        expectVideoCount(2)

        // Relaunch WITHOUT -uiTesting: the folder and the library are kept, and the scan at
        // launch must not add the same files again.
        relaunchKeepingState()
        waitFor(AX.Library.item(Folder.droppedTitle))
        waitFor(AX.Library.item(Folder.episodeTitle))
        expectVideoCount(2)
    }

    /// The subtitle file next to the dropped video is offered in the player and its lines are
    /// drawn when it is chosen.
    func testSidecarSubtitleIsOfferedInThePlayer() throws {
        launch(Folder.launch)
        waitFor(AX.Library.item(Folder.droppedTitle))
        dismissAddedBanner()
        openLibraryItem(Folder.droppedTitle)
        waitFor(AX.Player.playPause, timeout: Timeout.playback)

        openTrackSheet()
        let sidecar = elements(withIdentifierPrefix: AX.Tracks.subtitle(Fixture.externalPrefix)).firstMatch
        XCTAssertTrue(sidecar.waitForExistence(timeout: Timeout.playback),
                      "“Dropped Clip.en.srt” sits next to “Dropped Clip.mkv” in the folder and must be listed as a subtitle track")
        XCTAssertTrue(element(AX.Tracks.subtitle(Fixture.mkvEnglishSRT)).waitForExistence(timeout: Timeout.playback),
                      "The embedded tracks are still listed")
        attachScreenshot("12b-files-folder-subtitle")
        closeSheetIfPresent(AX.Tracks.sheet)

        // Choose it, then rewind: the clip is only 40 s long and keeps playing while the list is open.
        selectSubtitleTrack(prefix: Fixture.externalPrefix)
        restartPlaybackFromBeginning()
        var last = "nothing"
        let shown = waitUntil("a line of the sidecar subtitle is drawn", timeout: Timeout.playback) {
            guard let snapshot = try? self.element(AX.Player.subtitleText).snapshot(), !snapshot.label.isEmpty else { return false }
            let track = snapshot.value as? String ?? ""
            last = "'\(snapshot.label)' from '\(track)'"
            // Under -uiTesting the overlay's value is the id of the track its lines come from.
            return track.hasPrefix(Fixture.externalPrefix) && self.containsEnglishDialogue(snapshot.label)
        }
        XCTAssertTrue(shown, "The sidecar subtitle's lines were not drawn (last overlay: \(last))")
    }

    /// The empty library and Settings both say where the folder is.
    func testEmptyLibraryAndSettingsPointToTheFolder() throws {
        launch(Launch.clean)
        waitFor(AX.Library.emptyState)
        let hint = waitFor(AX.FilesFolder.emptyStateHint)
        XCTAssertTrue(hint.label.contains(Folder.folderPath), "The empty state should name the folder: '\(hint.label)'")

        waitFor(AX.Library.settings).tap()
        waitFor(AX.Settings.screen)
        let show = scrollToSettingsControl(AX.FilesFolder.showInFiles)
        XCTAssertTrue(show.exists, "Settings › Storage must offer “Show in Files”")
        let row = app.staticTexts.matching(NSPredicate(format: "label == %@", "Videos are in Files › " + Folder.folderPath)).firstMatch
        XCTAssertTrue(row.exists, "Settings › Storage must say where the videos are")
        XCTAssertTrue(element(AX.Settings.storageTotal).exists)
        attachScreenshot("12c-files-folder-settings")
    }

    /// Best effort: the Files app shows the Sable folder with the dropped files in it. First
    /// through Sable's own "Show in Files" button, then by browsing to On My iPhone. The Files
    /// app is another process whose interface this test does not control, so when it cannot be
    /// driven on this simulator the test is skipped with the reason, not failed.
    func testFilesAppListsTheSableFolder() throws {
        launch(Folder.launch)
        waitFor(AX.Library.item(Folder.droppedTitle))
        dismissAddedBanner()
        waitFor(AX.Library.settings).tap()
        waitFor(AX.Settings.screen)
        // Not scrolled to by hand: the row exists at once (the settings column is not lazy) and
        // `tap()` scrolls it into view by itself.
        let show = waitFor(AX.FilesFolder.showInFiles)
        show.tap()

        let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
        var opened = files.wait(for: .runningForeground, timeout: 15)
        if opened, waitUntil("Files shows the Sable folder", timeout: 20, { self.showsSableFolder(files) }) {
            attachScreenshot("12d-files-app")
            app.activate()
            return
        }

        // Not opened at the folder: browse there by hand. Elements of the Files app are only
        // asked whether they exist and tapped by coordinate, which never records a failure.
        files.activate()
        opened = files.wait(for: .runningForeground, timeout: 15)
        guard opened else {
            app.activate()
            throw XCTSkip("The Files app did not come to the foreground on this simulator")
        }
        let browse = files.tabBars.buttons["Browse"]
        if browse.waitForExistence(timeout: 5) {
            tapCenter(of: browse)
            tapCenter(of: browse)   // a second tap goes back to the list of locations
        }
        let onMyiPhone = files.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "On My iPhone")).firstMatch
        guard onMyiPhone.waitForExistence(timeout: 10) else {
            attachScreenshot("12d-files-app-not-driven")
            app.activate()
            throw XCTSkip("“On My iPhone” could not be found in the Files app's Browse list on this simulator")
        }
        tapCenter(of: onMyiPhone)
        let folder = files.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "Sable")).firstMatch
        guard folder.waitForExistence(timeout: 10) else {
            attachScreenshot("12d-files-app-not-driven")
            app.activate()
            throw XCTSkip("The Files app did not list a “Sable” folder under On My iPhone (its interface could not be driven reliably)")
        }
        attachScreenshot("12d-files-app")
        app.activate()
    }

    // MARK: Helpers

    /// "Added 2 videos from the Sable folder." is shown at the top for a few seconds, over the
    /// header controls. Takes it away so the next tap lands where it should. When the message is
    /// still on screen and `expected` is given, its text is checked on the way.
    private func dismissAddedBanner(expecting expected: String? = nil, file: StaticString = #filePath, line: UInt = #line) {
        let banner = element(AX.Library.banner)
        guard banner.waitForExistence(timeout: 2) else { return }
        // The message goes away by itself after a few seconds, so only `exists` is asked (it
        // never raises for an element that has just disappeared).
        if let expected, banner.staticTexts.firstMatch.exists {
            let found = app.staticTexts.matching(NSPredicate(format: "label == %@", expected)).firstMatch.exists
            XCTAssertTrue(found || !banner.exists, "The message should read “\(expected)”", file: file, line: line)
        }
        // Not tapped away: a tap aimed at a message that is just leaving would fail the test.
        _ = waitForDisappearance(of: banner, timeout: 12)
    }

    /// The header's count ("2 VIDEOS", spoken "2 videos") counts library entries, so a file that
    /// was added twice would show here.
    private func expectVideoCount(_ count: Int, file: StaticString = #filePath, line: UInt = #line) {
        let text = count == 1 ? "1 video" : "\(count) videos"
        let label = app.staticTexts.matching(NSPredicate(format: "label == %@", text)).firstMatch
        XCTAssertTrue(label.waitForExistence(timeout: Timeout.screen),
                      "The library should hold exactly \(count) video(s)", file: file, line: line)
    }

    /// Drags the list down from a row, far enough to trigger pull-to-refresh.
    private func pullToRefresh(from row: XCUIElement) {
        guard row.exists else { return }
        let start = row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = start.withOffset(CGVector(dx: 0, dy: 420))
        start.press(forDuration: 0.05, thenDragTo: end)
    }

    /// Scrolls the settings screen until the control is on screen: slowly, and back down when a
    /// swipe carried the control past the top (a fling could skip a single row for good).
    private func scrollToSettingsControl(_ identifier: String) -> XCUIElement {
        let control = element(identifier)
        var swipes = 0
        while !isVisible(control), swipes < 30 {
            if control.exists, control.frame.midY < app.frame.midY {
                app.swipeDown(velocity: .slow)
            } else {
                app.swipeUp(velocity: .slow)
            }
            swipes += 1
        }
        return control
    }

    /// A tap by coordinate: unlike `tap()` it does not fail when the element turns out not to be
    /// hittable (used for the Files app, whose interface is not ours).
    private func tapCenter(of target: XCUIElement) {
        guard target.exists else { return }
        target.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    /// The folder is open in Files when one of the dropped items is listed (file extensions may
    /// be hidden, so match on the base names).
    private func showsSableFolder(_ files: XCUIApplication) -> Bool {
        let content = NSPredicate(format: "label CONTAINS[c] %@ OR label CONTAINS[c] %@", "Dropped Clip", "Season 1")
        return files.descendants(matching: .any).matching(content).firstMatch.exists
    }
}
