import XCTest
import LibraryKit
import SubtitleKit
@testable import Sable

/// The Sable folder in Files (docs/FILES-AND-BATCH.md, Part 1), driven through `AppServices` on a
/// temporary root + media folder pair. The app's real Documents folder is never touched. The
/// folder rules themselves are tested in SableKit (LibraryKitTests); these tests cover what the
/// app adds: the service, the import paths, opening in place and removal.
final class FilesFolderServiceTests: XCTestCase {
    private struct Folders {
        let base: URL
        /// Sable's own data (Application Support/Sable in the app).
        let root: URL
        /// The folder the person sees in Files (Documents in the app).
        let media: URL
        /// Somewhere that is neither.
        let outside: URL
    }

    private let fm = FileManager.default

    // MARK: Rescan

    @MainActor
    func testRescanAddsVideosFromTheFolderAndItsSubfolders() async throws {
        let folders = try makeFolders()
        let services = try makeServices(folders)
        try write("Dropped Clip.mkv", bytes: 100, in: folders.media)
        try write("Season 1/Episode 02.mp4", bytes: 200, in: folders.media)
        try write("notes.txt", bytes: 10, in: folders.media)
        try write(".hidden.mkv", bytes: 10, in: folders.media)
        let revision = services.libraryRevision

        await services.filesFolder.rescan(services: services, reason: .manual)

        XCTAssertEqual(services.library.items.map(\.fileName).sorted(), ["Dropped Clip.mkv", "Season 1/Episode 02.mp4"])
        XCTAssertEqual(services.library.items.map(\.title).sorted(), ["Dropped Clip", "Episode 02"])
        XCTAssertEqual(services.banner, "Added 2 videos from the Sable folder.")
        XCTAssertNotEqual(services.libraryRevision, revision, "the library screen must refresh")
        XCTAssertFalse(services.filesFolder.isScanning)
        XCTAssertEqual(services.filesFolder.missingItemIDs, [])
        for item in services.library.items {
            XCTAssertEqual(services.library.mediaURL(for: item).path, folders.media.appendingPathComponent(item.fileName).path,
                           "the video is used where the person put it")
        }
        XCTAssertFalse(fm.fileExists(atPath: folders.root.appendingPathComponent("Media").path), "nothing is copied into Sable's own data")

        // Nothing new: no message, no duplicate entries.
        services.banner = nil
        await services.filesFolder.rescan(services: services, reason: .becameActive)
        XCTAssertNil(services.banner)
        XCTAssertEqual(services.library.items.count, 2)

        // One more file: the singular form.
        try write("Season 1/Episode 03.mp4", bytes: 300, in: folders.media)
        await services.filesFolder.rescan(services: services, reason: .folderChanged)
        XCTAssertEqual(services.banner, "Added 1 video from the Sable folder.")
        XCTAssertEqual(services.library.items.count, 3)
    }

    @MainActor
    func testConcurrentRescansNeverDuplicateEntries() async throws {
        let folders = try makeFolders()
        let services = try makeServices(folders)
        for index in 1...6 { try write("Show/Ep 0\(index).mkv", bytes: 100 + index, in: folders.media) }

        let first = Task { await services.filesFolder.rescan(services: services, reason: .launch) }
        let second = Task { await services.filesFolder.rescan(services: services, reason: .becameActive) }
        let third = Task { await services.filesFolder.rescan(services: services, reason: .manual) }
        await first.value
        await second.value
        await third.value

        XCTAssertEqual(services.library.items.count, 6)
        XCTAssertEqual(Set(services.library.items.map(\.fileName)).count, 6)
        XCTAssertFalse(services.filesFolder.isScanning)
        // A later call still works (the coalescing left nothing stuck).
        try write("Show/Ep 07.mkv", bytes: 107, in: folders.media)
        await services.filesFolder.rescan(services: services, reason: .manual)
        XCTAssertEqual(services.library.items.count, 7)
    }

    @MainActor
    func testFilesStillBeingCopiedAreAddedOnceTheySettle() async throws {
        let folders = try makeFolders()
        let services = try makeServices(folders)
        services.filesFolder.minimumFileAge = 3
        let copying = try write("Big.mkv", bytes: 100, in: folders.media)   // modified "now"

        await services.filesFolder.rescan(services: services, reason: .manual)
        XCTAssertEqual(services.library.items, [], "a file modified a moment ago is left for a later pass")
        XCTAssertNil(services.banner)

        // The copy is done; the pass the service scheduled for itself (about 3 s later) adds it.
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: copying.path)
        await waitUntil("the pending file is added", timeout: 15) { services.library.items.count == 1 }
        XCTAssertEqual(services.library.items.first?.fileName, "Big.mkv")
        services.filesFolder.stop()
    }

    // MARK: Sidecar subtitles

    @MainActor
    func testSidecarSubtitleIsAttachedOnceAndStaysRemoved() async throws {
        let folders = try makeFolders()
        let services = try makeServices(folders)
        try write("Ep 01.mkv", bytes: 100, in: folders.media)
        let subtitle = try write("Ep 01.en.srt", in: folders.media, contents: Data(sampleSRT.utf8))
        try write("Ep 02.en.srt", in: folders.media, contents: Data(sampleSRT.utf8))   // no such video

        await services.filesFolder.rescan(services: services, reason: .manual)
        let item = try XCTUnwrap(services.library.items.first)
        let ref = try XCTUnwrap(item.externalSubtitles.first, "the subtitle next to the video is attached")
        XCTAssertEqual(item.externalSubtitles.count, 1)
        XCTAssertEqual(ref.language, .english)
        XCTAssertEqual(ref.sidecarPath, "Ep 01.en.srt")
        XCTAssertTrue(services.library.subtitleURL(for: ref).path.hasPrefix(folders.root.path + "/"),
                      "a copy in Sable's own Subtitles store")
        XCTAssertEqual(try String(contentsOf: subtitle, encoding: .utf8), sampleSRT, "the person's file is untouched")

        // Removed inside Sable: it does not come back, not on the next scan and not after a relaunch.
        try services.library.removeSubtitle(id: ref.id, from: item.id)
        await services.filesFolder.rescan(services: services, reason: .manual)
        XCTAssertEqual(services.library.item(id: item.id)?.externalSubtitles, [])
        XCTAssertTrue(fm.fileExists(atPath: subtitle.path))

        let relaunched = try makeServices(folders)
        await relaunched.filesFolder.rescan(services: relaunched, reason: .launch)
        XCTAssertEqual(relaunched.library.item(id: item.id)?.externalSubtitles, [])
        XCTAssertEqual(relaunched.library.items.count, 1)
    }

    // MARK: Renamed, moved and deleted files

    @MainActor
    func testRenamedFileKeepsItsEntry() async throws {
        let folders = try makeFolders()
        let services = try makeServices(folders)
        let original = try write("Ep 01.mkv", bytes: 4321, in: folders.media)
        await services.filesFolder.rescan(services: services, reason: .manual)
        let item = try XCTUnwrap(services.library.items.first)
        try services.library.updatePlayback(itemID: item.id) { $0.position = 301 }
        services.banner = nil

        let moved = folders.media.appendingPathComponent("Show/Episode 1.mkv")
        try fm.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: original, to: moved)
        await services.filesFolder.rescan(services: services, reason: .becameActive)

        XCTAssertEqual(services.library.items.map(\.id), [item.id], "same entry, not a new one")
        let relinked = try XCTUnwrap(services.library.item(id: item.id))
        XCTAssertEqual(relinked.fileName, "Show/Episode 1.mkv")
        XCTAssertEqual(relinked.title, "Episode 1")
        XCTAssertEqual(relinked.playback.position, 301)
        XCTAssertNil(services.banner, "a renamed file is not announced as added")
        XCTAssertEqual(services.filesFolder.missingItemIDs, [])
    }

    @MainActor
    func testDeletedFilesArePrunedOrKeptAsMissing() async throws {
        let folders = try makeFolders()
        let services = try makeServices(folders)
        let plainURL = try write("Never played.mkv", bytes: 111, in: folders.media)
        let playedURL = try write("Played.mkv", bytes: 222, in: folders.media)
        await services.filesFolder.rescan(services: services, reason: .manual)
        let plain = try XCTUnwrap(services.library.items.first { $0.fileName == "Never played.mkv" })
        let played = try XCTUnwrap(services.library.items.first { $0.fileName == "Played.mkv" })
        try services.library.updatePlayback(itemID: played.id) { $0.position = 42 }
        let timingKey = TimingStore.key(videoID: plain.id, timingGroupID: "emb:mkv:4")
        services.timing.setTiming(SubtitleTiming(offset: 1.5), forKey: timingKey, undoable: false)

        try fm.removeItem(at: plainURL)
        try fm.removeItem(at: playedURL)
        await services.filesFolder.rescan(services: services, reason: .becameActive)

        XCTAssertNil(services.library.item(id: plain.id), "nothing worth keeping: dropped")
        XCTAssertTrue(services.timing.timing(forKey: timingKey).isIdentity, "its timing goes with it")
        XCTAssertNotNil(services.library.item(id: played.id), "played: kept")
        XCTAssertEqual(services.filesFolder.missingItemIDs, [played.id])
        XCTAssertEqual(services.library.item(id: played.id)?.playback.position, 42)

        // The file comes back: no longer missing.
        try write("Played.mkv", bytes: 222, in: folders.media)
        await services.filesFolder.rescan(services: services, reason: .becameActive)
        XCTAssertEqual(services.filesFolder.missingItemIDs, [])
        XCTAssertEqual(services.library.items.map(\.id), [played.id])
    }

    @MainActor
    func testRemovingAVideoInSableDeletesItsFileFromTheFolder() async throws {
        let folders = try makeFolders()
        let services = try makeServices(folders)
        let url = try write("Show/Ep 01.mkv", bytes: 100, in: folders.media)
        let keptURL = try write("Show/Ep 02.mkv", bytes: 200, in: folders.media)
        await services.filesFolder.rescan(services: services, reason: .manual)
        let item = try XCTUnwrap(services.library.items.first { $0.fileName == "Show/Ep 01.mkv" })

        try services.removeItem(id: item.id)
        XCTAssertFalse(fm.fileExists(atPath: url.path), "Remove deletes the file from the Sable folder")
        XCTAssertTrue(fm.fileExists(atPath: keptURL.path))
        await services.filesFolder.rescan(services: services, reason: .manual)
        XCTAssertEqual(services.library.items.map(\.fileName), ["Show/Ep 02.mkv"], "and it does not come back")

        // Remove also works for a kept entry whose file is already gone.
        let kept = try XCTUnwrap(services.library.items.first)
        try services.library.updatePlayback(itemID: kept.id) { $0.position = 9 }
        try fm.removeItem(at: keptURL)
        await services.filesFolder.rescan(services: services, reason: .manual)
        XCTAssertEqual(services.filesFolder.missingItemIDs, [kept.id])
        try services.removeItem(id: kept.id)
        XCTAssertEqual(services.filesFolder.missingItemIDs, [])
        XCTAssertEqual(services.library.items, [])
    }

    // MARK: Launch: about file, migration, folder monitor

    @MainActor
    func testAnEmptyFolderGetsTheAboutFileOnlyWhileItIsEmpty() async throws {
        let folders = try makeFolders()
        let services = try makeServices(folders)
        let about = folders.media.appendingPathComponent(FilesFolderService.aboutFileName)

        await services.filesFolder.rescan(services: services, reason: .launch)
        XCTAssertEqual(try String(contentsOf: about, encoding: .utf8), FilesFolderService.aboutText)
        XCTAssertEqual(FilesFolderService.aboutFileName, "About this folder.txt")
        XCTAssertTrue(FilesFolderService.aboutText.contains("Episode 01.en.srt"))
        XCTAssertTrue(FilesFolderService.aboutText.allSatisfy(\.isASCII))
        XCTAssertEqual(services.library.items, [], "the about file is not a video")
        XCTAssertNil(services.banner)

        // The person deletes it while a video is in the folder: it is not written again.
        try fm.removeItem(at: about)
        try write("Ep 01.mkv", bytes: 100, in: folders.media)
        await services.filesFolder.rescan(services: services, reason: .manual)
        XCTAssertFalse(fm.fileExists(atPath: about.path))
        XCTAssertEqual(services.library.items.count, 1)
    }

    @MainActor
    func testStartMovesAnOlderLibraryIntoTheFolder() async throws {
        let folders = try makeFolders()
        // A library as an earlier version left it: the video inside Application Support.
        let itemID: UUID
        do {
            let old = try LibraryStore(root: folders.root)
            let source = try write("Night Roof.mkv", bytes: 4096, in: folders.outside)
            let imported = try old.importVideo(from: source, copy: false)
            try old.updatePlayback(itemID: imported.id) { $0.position = 77 }
            itemID = imported.id
        }
        let legacyFile = folders.root.appendingPathComponent("Media/Night Roof.mkv")
        XCTAssertTrue(fm.fileExists(atPath: legacyFile.path))

        let services = try makeServices(folders)
        services.filesFolder.start(services: services)
        await services.filesFolder.rescan(services: services, reason: .manual)

        XCTAssertFalse(fm.fileExists(atPath: legacyFile.path))
        XCTAssertTrue(fm.fileExists(atPath: folders.media.appendingPathComponent("Night Roof.mkv").path),
                      "the video is now in the folder the Files app shows")
        XCTAssertEqual(services.library.items.map(\.id), [itemID], "same entry")
        XCTAssertEqual(services.library.item(id: itemID)?.playback.position, 77)
        XCTAssertNil(services.banner, "the move is not announced")
        XCTAssertFalse(fm.fileExists(atPath: folders.media.appendingPathComponent(FilesFolderService.aboutFileName).path),
                       "a folder with a video in it needs no about file")
        services.filesFolder.stop()
    }

    @MainActor
    func testTheFolderIsWatchedAfterStart() async throws {
        let folders = try makeFolders()
        let services = try makeServices(folders)
        services.filesFolder.start(services: services)
        await services.filesFolder.rescan(services: services, reason: .manual)
        XCTAssertEqual(services.library.items, [])

        // Dropped into the folder while Sable is open: picked up without anyone asking.
        try write("Dropped while open.mkv", bytes: 100, in: folders.media)
        await waitUntil("the dropped file is added", timeout: 15) { services.library.items.count == 1 }
        XCTAssertEqual(services.library.items.first?.title, "Dropped while open")
        services.filesFolder.stop()
    }

    // MARK: Opening in place and importing

    @MainActor
    func testOpeningAVideoInsideTheFolderPlaysItWithoutCopying() async throws {
        let folders = try makeFolders()
        let services = try makeServices(folders)
        let url = try write("Show/Ep 03.mkv", bytes: 100, in: folders.media)

        services.handleOpenedURL(url)
        await waitUntil("the opened video plays") { services.playingItemID != nil }

        let playing = try XCTUnwrap(services.playingItemID.flatMap { services.library.item(id: $0) })
        XCTAssertEqual(playing.fileName, "Show/Ep 03.mkv")
        XCTAssertEqual(services.library.items.count, 1)
        XCTAssertTrue(services.imports.jobs.isEmpty, "opening in place is not an import")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folders.media.path), ["Show"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folders.media.appendingPathComponent("Show").path), ["Ep 03.mkv"],
                       "no copy was made")
        XCTAssertNil(services.banner)

        // Opening it again plays the same entry.
        services.playingItemID = nil
        services.handleOpenedURL(url)
        await waitUntil("the video plays again") { services.playingItemID == playing.id }
        XCTAssertEqual(services.library.items.count, 1)
    }

    /// The app became active a moment before the tapped file's URL arrived, so the folder is
    /// already being scanned for another reason. The tapped video starts and no "Added…" message
    /// is shown for it, exactly as when its own scan had found it.
    @MainActor
    func testAVideoOpenedWhileAnotherScanRunsStartsWithoutAnAddedMessage() async throws {
        let folders = try makeFolders()
        let services = try makeServices(folders)
        let url = try write("Tapped.mkv", bytes: 100, in: folders.media)

        let becameActive = Task { await services.filesFolder.rescan(services: services, reason: .becameActive) }
        services.handleOpenedURL(url)
        await waitUntil("the opened video plays") { services.playingItemID != nil }
        await becameActive.value

        XCTAssertEqual(services.library.items.map(\.fileName), ["Tapped.mkv"])
        XCTAssertEqual(services.playingItemID, services.library.items.first?.id)
        XCTAssertNil(services.banner, "a video opened from Files plays; it is not announced as added")
        XCTAssertFalse(services.filesFolder.isScanning)

        // Later scans announce new files as before.
        try write("Dropped later.mkv", bytes: 120, in: folders.media)
        await services.filesFolder.rescan(services: services, reason: .becameActive)
        XCTAssertEqual(services.banner, "Added 1 video from the Sable folder.")
    }

    func testPathsInsideTheFolder() {
        // Paths that do not exist (and cross no symbolic link), so only the path logic is tested.
        let folder = URL(fileURLWithPath: "/sable-nonexistent/Documents", isDirectory: true)
        XCTAssertEqual(ImportPaths.relativePath(of: folder.appendingPathComponent("Ep 01.mkv"), inMediaDirectory: folder), "Ep 01.mkv")
        XCTAssertEqual(ImportPaths.relativePath(of: folder.appendingPathComponent("Show/Season 1/Ep 01.mkv"), inMediaDirectory: folder),
                       "Show/Season 1/Ep 01.mkv")
        XCTAssertNil(ImportPaths.relativePath(of: folder.appendingPathComponent("Inbox/Ep 01.mkv"), inMediaDirectory: folder),
                     "the system Inbox holds private copies; they are moved, not used in place")
        XCTAssertNil(ImportPaths.relativePath(of: URL(fileURLWithPath: "/sable-nonexistent/Elsewhere/Ep 01.mkv"), inMediaDirectory: folder))
        XCTAssertNil(ImportPaths.relativePath(of: URL(fileURLWithPath: "/sable-nonexistent/Documents-other/Ep 01.mkv"),
                                              inMediaDirectory: folder))
        XCTAssertNil(ImportPaths.relativePath(of: folder, inMediaDirectory: folder))
    }

    @MainActor
    func testImportsLandInTheFolderAndAFileAlreadyThereIsNotCopied() async throws {
        let fixture = try fixtureURL("night-roof.mp4")
        let folders = try makeFolders()
        let services = try makeServices(folders)

        // A picked file (a private copy somewhere else) is placed in the folder.
        let picked = folders.outside.appendingPathComponent("Picked.mp4")
        try fm.copyItem(at: fixture, to: picked)
        services.importVideos([picked])
        await waitUntil("the import finishes", timeout: 60) { !services.imports.hasActiveJobs }
        let imported = try XCTUnwrap(services.library.items.first)
        XCTAssertEqual(imported.fileName, "Picked.mp4")
        XCTAssertTrue(fm.fileExists(atPath: folders.media.appendingPathComponent("Picked.mp4").path),
                      "imports land in the Sable folder")
        XCTAssertEqual(imported.duration ?? 0, 40, accuracy: 0.5)

        // A rescan after the import finds nothing new.
        services.banner = nil
        await services.filesFolder.rescan(services: services, reason: .manual)
        XCTAssertEqual(services.library.items.count, 1)
        XCTAssertNil(services.banner)

        // Importing a file that is already in the folder uses it in place.
        let inside = folders.media.appendingPathComponent("Season 1/Already here.mp4")
        try fm.createDirectory(at: inside.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: fixture, to: inside)
        services.importVideos([inside])
        await waitUntil("the in-place import finishes", timeout: 60) { !services.imports.hasActiveJobs }
        XCTAssertEqual(services.library.items.map(\.fileName).sorted(), ["Picked.mp4", "Season 1/Already here.mp4"])
        XCTAssertTrue(fm.fileExists(atPath: inside.path), "the file stays where it is")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: inside.deletingLastPathComponent().path), ["Already here.mp4"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folders.media.path).filter { !$0.hasPrefix(".") }.sorted(),
                       ["Picked.mp4", "Season 1"], "no second copy at the top of the folder")

        // The import picker hands over a copy even for a file from the Sable folder itself: a
        // copy of a video the library already has is dropped, not stored as "Picked (2).mp4".
        let again = folders.outside.appendingPathComponent("Picked.mp4")
        try fm.copyItem(at: fixture, to: again)
        services.importVideos([again])
        await waitUntil("the duplicate import finishes", timeout: 60) { !services.imports.hasActiveJobs }
        XCTAssertEqual(services.library.items.count, 2)
        XCTAssertFalse(fm.fileExists(atPath: again.path), "the private copy is discarded")
        XCTAssertFalse(fm.fileExists(atPath: folders.media.appendingPathComponent("Picked (2).mp4").path))
        XCTAssertEqual(services.banner, "“Picked” is already in your library.")
    }

    /// A watched video was deleted in the Files app, so its entry is kept as Missing. Importing
    /// another video that happens to have the same file name must not land on that entry (and
    /// inherit its position and subtitles); importing the same video again revives it.
    @MainActor
    func testAnImportNeverTakesOverTheMissingEntryOfAnotherVideo() async throws {
        let folders = try makeFolders()
        let services = try makeServices(folders)
        let first = try write("video.mp4", bytes: 5000, in: folders.media)
        await services.filesFolder.rescan(services: services, reason: .manual)
        let filmA = try XCTUnwrap(services.library.items.first)
        try services.library.updatePlayback(itemID: filmA.id) { $0.position = 1234 }
        try fm.removeItem(at: first)
        await services.filesFolder.rescan(services: services, reason: .becameActive)
        XCTAssertEqual(services.filesFolder.missingItemIDs, [filmA.id])

        // Another film under the same generic name.
        let other = try write("video.mp4", bytes: 9999, in: folders.outside)
        services.importVideos([other])
        await waitUntil("the other film is imported", timeout: 60) {
            services.library.items.count == 2 && !services.imports.hasActiveJobs
        }
        let filmB = try XCTUnwrap(services.library.items.first { $0.id != filmA.id })
        XCTAssertEqual(filmB.fileName, "video (2).mp4")
        XCTAssertEqual(filmB.fileSize, 9999)
        XCTAssertEqual(filmB.playback.position, 0, "a different video starts from nothing")
        XCTAssertEqual(services.library.item(id: filmA.id)?.fileName, "video.mp4")
        XCTAssertEqual(services.library.item(id: filmA.id)?.playback.position, 1234)
        await services.filesFolder.rescan(services: services, reason: .manual)
        XCTAssertEqual(services.filesFolder.missingItemIDs, [filmA.id], "film A is still missing")

        // Film A itself is imported again: its entry is back, with what it had.
        let same = try write("video.mp4", bytes: 5000, in: folders.outside)
        services.importVideos([same])
        await waitUntil("film A is imported again", timeout: 60) {
            !services.imports.hasActiveJobs && fm.fileExists(atPath: folders.media.appendingPathComponent("video.mp4").path)
        }
        await services.filesFolder.rescan(services: services, reason: .manual)
        XCTAssertEqual(services.library.items.count, 2)
        XCTAssertEqual(services.filesFolder.missingItemIDs, [])
        XCTAssertEqual(services.library.item(id: filmA.id)?.playback.position, 1234)
        // (The about file is there too: the folder was empty for a moment after the deletion.)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folders.media.path).filter { $0.hasSuffix(".mp4") }.sorted(),
                       ["video (2).mp4", "video.mp4"])
    }

    // MARK: Show in Files

    func testFilesAppURL() throws {
        let folder = URL(fileURLWithPath: "/var/mobile/Containers/Data/Application/ABC-123/Documents", isDirectory: true)
        let url = try XCTUnwrap(FilesFolderService.filesAppURL(for: folder))
        XCTAssertEqual(url.scheme, "shareddocuments")
        XCTAssertEqual(url.path, "/var/mobile/Containers/Data/Application/ABC-123/Documents")
        XCTAssertTrue(url.absoluteString.hasPrefix("shareddocuments:///var/mobile/"), url.absoluteString)

        let spaced = try XCTUnwrap(FilesFolderService.filesAppURL(for: URL(fileURLWithPath: "/tmp/My Folder/Documents", isDirectory: true)))
        XCTAssertEqual(spaced.path, "/tmp/My Folder/Documents")
        XCTAssertNil(FilesFolderService.filesAppURL(for: try XCTUnwrap(URL(string: "https://example.com/Documents"))))
    }

    @MainActor
    func testTheAppItselfKeepsItsVideosInDocuments() {
        let documents = AppServices.defaultMediaDirectory
        XCTAssertEqual(documents.lastPathComponent, "Documents")
        XCTAssertNotEqual(documents.path, AppServices.defaultRoot.path)
        XCTAssertFalse(AppServices.defaultRoot.path.hasPrefix(documents.path + "/"),
                       "Sable's own data is not inside the folder the person sees")
    }

    // MARK: UI-test seed

    #if DEBUG
    /// What `-seedFilesFolder` copies must exist in the bundle and behave like dropped files:
    /// the titles the UI tests look for, and a subtitle the library recognises as a sidecar.
    func testFilesFolderSeedMatchesTheUITests() throws {
        XCTAssertFalse(UITestSupport.shouldSeedFilesFolder, "hosted unit tests run without the UI-test arguments")
        XCTAssertEqual(UITestSupport.filesFolderSeed.map { $0.relativePath },
                       ["Dropped Clip.mkv", "Dropped Clip.en.srt", "Season 1/Episode 02.mp4"])
        XCTAssertEqual(LibraryFileNaming.title(fromFileName: "Dropped Clip.mkv"), UITestSupport.FilesFolderTitles.dropped)
        XCTAssertEqual(LibraryFileNaming.title(fromFileName: "Episode 02.mp4"), UITestSupport.FilesFolderTitles.episode)
        XCTAssertEqual(LibraryFileNaming.sidecarSubtitles(forVideo: "Dropped Clip.mkv", among: ["Dropped Clip.en.srt"]),
                       ["Dropped Clip.en.srt"])
        guard let fixtures = UITestSupport.fixturesDirectory else {
            throw XCTSkip("UITestFixtures is not in this bundle")
        }
        for entry in UITestSupport.filesFolderSeed {
            XCTAssertTrue(fm.fileExists(atPath: fixtures.appendingPathComponent(entry.fixture).path),
                          "\(entry.fixture) is missing from UITestFixtures")
        }
    }
    #endif

    // MARK: Helpers

    private let sampleSRT = """
    1
    00:00:03,000 --> 00:00:05,200
    Mara, are you still awake?

    2
    00:00:07,500 --> 00:00:10,400
    I can't sleep.

    """

    private func makeFolders() throws -> Folders {
        let base = fm.temporaryDirectory.appendingPathComponent("SableFilesFolderTests-\(UUID().uuidString)", isDirectory: true)
        let folders = Folders(base: base,
                              root: base.appendingPathComponent("Application Support/Sable", isDirectory: true),
                              media: base.appendingPathComponent("Documents", isDirectory: true),
                              outside: base.appendingPathComponent("Elsewhere", isDirectory: true))
        try fm.createDirectory(at: folders.media, withIntermediateDirectories: true)
        try fm.createDirectory(at: folders.outside, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: base)
        }
        return folders
    }

    /// Services on the temporary folders. Files written by a test count as settled at once, and
    /// placeholder "videos" are not probed.
    @MainActor
    private func makeServices(_ folders: Folders) throws -> AppServices {
        let services = try AppServices(root: folders.root, mediaDirectory: folders.media)
        services.filesFolder.minimumFileAge = 0
        services.filesFolder.repairsMetadata = false
        return services
    }

    @discardableResult
    private func write(_ relativePath: String, bytes: Int = 64, in directory: URL, contents: Data? = nil) throws -> URL {
        let url = directory.appendingPathComponent(relativePath)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (contents ?? Data((0..<bytes).map { UInt8($0 % 251) })).write(to: url)
        return url
    }

    private func fixtureURL(_ name: String) throws -> URL {
        guard let directory = Bundle.main.url(forResource: "UITestFixtures", withExtension: nil) else {
            throw XCTSkip("UITestFixtures is not in this bundle")
        }
        return directory.appendingPathComponent(name)
    }

    /// Polls on the main actor until `condition` holds.
    @MainActor
    private func waitUntil(_ what: String, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(condition(), "Timed out waiting until \(what)", file: file, line: line)
    }
}
