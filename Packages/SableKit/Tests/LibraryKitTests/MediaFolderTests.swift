import XCTest
import Foundation
@testable import LibraryKit
import SubtitleKit

/// A custom media directory (the iPhone app's Documents folder, "On My iPhone › Sable"): relative
/// paths, legacy migration, the scan + reconcile rules, idempotent registration and storage.
/// Every test works on real temporary folders.
final class MediaFolderTests: XCTestCase {
    private var base: URL!
    private var root: URL!
    private var media: URL!
    private var outside: URL!
    private var clock = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private let fm = FileManager.default

    override func setUpWithError() throws {
        base = fm.temporaryDirectory.appendingPathComponent("MediaFolderTests-\(UUID().uuidString)", isDirectory: true)
        root = base.appendingPathComponent("Application Support/Sable", isDirectory: true)
        media = base.appendingPathComponent("Documents", isDirectory: true)
        outside = base.appendingPathComponent("Elsewhere", isDirectory: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: base)
    }

    // MARK: Helpers

    /// A store whose videos live in `media` (custom media directory).
    private func makeStore() throws -> LibraryStore {
        try LibraryStore(root: root, mediaDirectory: media, fileManager: .default, now: { [unowned self] in self.clock })
    }

    /// A store in the default configuration (videos in `root/Media`), as earlier versions and the
    /// Linux app use it.
    private func makeDefaultStore() throws -> LibraryStore {
        try LibraryStore(root: root, fileManager: .default, now: { [unowned self] in self.clock })
    }

    private var legacy: URL { root.appendingPathComponent("Media", isDirectory: true) }

    /// Writes `bytes` bytes to `directory/relativePath` (creating folders) and backdates the file
    /// by `age` seconds so the scan does not take it for a copy in progress.
    @discardableResult
    private func write(_ relativePath: String, bytes: Int = 1024, in directory: URL? = nil, age: TimeInterval = 3600,
                       contents: Data? = nil) throws -> URL {
        let url = (directory ?? media).appendingPathComponent(relativePath)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (contents ?? Data((0..<bytes).map { UInt8($0 % 251) })).write(to: url)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: url.path)
        return url
    }

    private func scan(minimumAge: TimeInterval = 3) -> MediaDirectorySnapshot {
        LibraryStore.scanMediaDirectory(media, now: Date(), minimumAge: minimumAge)
    }

    @discardableResult
    private func rescan(_ store: LibraryStore, keeping protected: Set<UUID> = []) -> MediaReconcileResult {
        store.reconcile(with: scan(), keeping: protected)
    }

    private func exists(_ url: URL) -> Bool { fm.fileExists(atPath: url.path) }

    private func entry(_ store: LibraryStore, _ fileName: String, file: StaticString = #filePath, line: UInt = #line) throws -> MediaItem {
        try XCTUnwrap(store.items.first { $0.fileName == fileName }, "no entry for \(fileName) in \(store.items.map(\.fileName))",
                      file: file, line: line)
    }

    private let sampleSRT = """
    1
    00:00:03,000 --> 00:00:05,200
    Mara, are you still awake?

    2
    00:00:07,500 --> 00:00:10,400
    I can't sleep.

    """

    private func arabicDocument() -> SubtitleDocument {
        SubtitleDocument(format: .srt, cues: [
            SubtitleCue(id: "1", index: 0, start: 3, end: 5.2, text: "مارا، هل ما زلتِ مستيقظة؟"),
        ], language: .arabic)
    }

    // MARK: Layout and initialisers

    func testCustomMediaDirectoryLayout() throws {
        let store = try makeStore()
        XCTAssertTrue(store.usesCustomMediaDirectory)
        XCTAssertEqual(store.mediaDirectory.path, media.path)
        XCTAssertEqual(store.customMediaDirectory?.path, media.path)
        XCTAssertEqual(store.legacyMediaDirectory.path, legacy.path)
        var isDirectory: ObjCBool = false
        XCTAssertTrue(fm.fileExists(atPath: media.path, isDirectory: &isDirectory) && isDirectory.boolValue)
        // Internal data stays under the root, not in the folder the person sees.
        for directory in [store.subtitlesDirectory, store.thumbnailsDirectory, store.extractedDirectory, store.translationsDirectory] {
            XCTAssertTrue(directory.path.hasPrefix(root.path + "/"), directory.path)
            XCTAssertTrue(exists(directory))
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: media.path), [], "the store itself puts nothing in the folder")
        XCTAssertEqual(store.adoptedOrphanCount, 0)
    }

    func testEveryInitialiserFormStillResolves() throws {
        let plain = try LibraryStore(root: root)
        XCTAssertFalse(plain.usesCustomMediaDirectory)
        XCTAssertEqual(plain.mediaDirectory.path, legacy.path)
        XCTAssertNil(plain.customMediaDirectory)
        let injected = try LibraryStore(root: root, fileManager: .default, now: Date.init)
        XCTAssertEqual(injected.mediaDirectory.path, legacy.path)
        let explicitNil = try LibraryStore(root: root, mediaDirectory: nil)
        XCTAssertFalse(explicitNil.usesCustomMediaDirectory)
        let custom = try LibraryStore(root: root, mediaDirectory: media)
        XCTAssertEqual(custom.mediaDirectory.path, media.path)
        // Passing root/Media explicitly is the default configuration, not a custom folder.
        let sameAsLegacy = try LibraryStore(root: root, mediaDirectory: root.appendingPathComponent("Media"))
        XCTAssertFalse(sameAsLegacy.usesCustomMediaDirectory)
    }

    func testImportLandsInCustomDirectoryAndRemoveDeletesIt() throws {
        let store = try makeStore()
        let source = try write("Night Roof.mkv", bytes: 2048, in: outside)
        let item = try store.importVideo(from: source, copy: true)
        XCTAssertEqual(item.fileName, "Night Roof.mkv")
        XCTAssertEqual(store.mediaURL(for: item).path, media.appendingPathComponent("Night Roof.mkv").path)
        XCTAssertTrue(exists(media.appendingPathComponent("Night Roof.mkv")))
        XCTAssertFalse(exists(legacy), "nothing is created in the legacy folder")
        XCTAssertFalse(store.isMediaMissing(item))

        try store.remove(itemID: item.id)
        XCTAssertFalse(exists(media.appendingPathComponent("Night Roof.mkv")), "removing a video deletes its file from the folder")
        XCTAssertTrue(exists(source))
    }

    func testRemoveDeletesAFileInASubfolderAndKeepsTheFolder() throws {
        let store = try makeStore()
        try write("Show/Season 1/Ep 01.mkv")
        try write("Show/Season 1/Ep 02.mkv", bytes: 2000)
        rescan(store)
        let first = try entry(store, "Show/Season 1/Ep 01.mkv")
        XCTAssertEqual(store.mediaURL(for: first).path, media.appendingPathComponent("Show/Season 1/Ep 01.mkv").path)
        try store.remove(itemID: first.id)
        XCTAssertFalse(exists(media.appendingPathComponent("Show/Season 1/Ep 01.mkv")))
        XCTAssertTrue(exists(media.appendingPathComponent("Show/Season 1/Ep 02.mkv")))
        XCTAssertEqual(store.items.map(\.fileName), ["Show/Season 1/Ep 02.mkv"])
    }

    /// An entry's name can be damaged (a broken or hand-edited library.json). Removing such an
    /// entry takes the entry away and nothing else: not the folder, not a sub-folder, nothing
    /// outside the folder.
    func testRemovingAnEntryWithADamagedNameDeletesNoFolderAndNothingOutside() throws {
        let precious = base.appendingPathComponent("Preferences/precious.plist")
        try fm.createDirectory(at: precious.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: precious)
        try write("Keep.mkv")
        try write("Season 1/Ep 01.mkv")
        let damagedNames = ["", ".", "..", "../Preferences/precious.plist", "../Preferences", "Season 1", "Season 1/",
                            "Season 1/../Keep.mkv", "/Keep.mkv"]
        let writer = try makeStore()
        let damaged = try damagedNames.map { try writer.registerImportedVideo(.init(fileName: $0, fileSize: 1024)) }
        XCTAssertEqual(Set(damaged.map(\.id)).count, damagedNames.count)

        // As a launch finds them in library.json.
        let store = try makeStore()
        XCTAssertEqual(store.items.map(\.fileName), damagedNames)
        for item in damaged { try store.remove(itemID: item.id) }
        XCTAssertEqual(store.items, [])
        XCTAssertTrue(exists(media))
        XCTAssertTrue(exists(media.appendingPathComponent("Keep.mkv")))
        XCTAssertTrue(exists(media.appendingPathComponent("Season 1/Ep 01.mkv")))
        XCTAssertTrue(exists(precious))
        XCTAssertEqual(try makeStore().items, [], "the entries themselves are gone")

        // The names of the files the library made for the entry can be damaged the same way.
        let bystanders = try makeBystanders(in: store)
        for (offset, name) in damagedOwnedNames.enumerated() {
            let item = try addEntry("Damaged \(offset).mkv", ownedFilesNamed: name, to: try makeStore())
            let reopened = try makeStore()
            XCTAssertEqual(reopened.item(id: item.id)?.thumbnailFileName, name)
            try reopened.remove(itemID: item.id)
            XCTAssertNil(reopened.item(id: item.id))
            XCTAssertFalse(exists(media.appendingPathComponent("Damaged \(offset).mkv")), "the video is deleted as always")
            assertIntact(bystanders, "removing an entry with files named \(name.debugDescription)")
        }
        XCTAssertEqual(try makeStore().items.map(\.fileName), ["Bystander.mkv"])
    }

    /// What a damaged library.json can carry where the library expects the plain name of a file
    /// it made in Subtitles/ or Thumbnails/.
    private let damagedOwnedNames = ["", ".", "..", "../library.json", "../Subtitles", "../Thumbnails",
                                     "../../../Preferences/precious.plist", "../../../Preferences", "Nested", "Nested/",
                                     "Nested/inner.json", "/library.json"]

    /// Everything an entry with damaged names must leave alone: library.json, the store's folders
    /// and a folder inside each, another video with its thumbnail, attached subtitle and saved
    /// translation, and a file outside the library altogether.
    private func makeBystanders(in store: LibraryStore) throws -> [URL] {
        let precious = base.appendingPathComponent("Preferences/precious.plist")
        try fm.createDirectory(at: precious.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: precious)
        let video = try write("Bystander.mkv", bytes: 2222)
        let item = try store.registerExistingVideo(relativePath: "Bystander.mkv")
        let subtitle = try write("mine.en.srt", in: outside, contents: Data(sampleSRT.utf8))
        let attached = try store.attachSubtitle(from: subtitle, to: item.id, copy: true)
        let translation = try store.saveTranslation(arabicDocument(), sourceTrackID: attached.id, providerID: "p", modelID: nil,
                                                    to: item.id)
        let thumbnail = store.thumbnailsDirectory.appendingPathComponent("\(item.id.uuidString).jpg")
        try Data([0xFF, 0xD8]).write(to: thumbnail)
        var withThumbnail = try XCTUnwrap(store.item(id: item.id))
        withThumbnail.thumbnailFileName = thumbnail.lastPathComponent
        try store.update(withThumbnail)

        var urls = [store.libraryFileURL, store.subtitlesDirectory, store.thumbnailsDirectory, precious, video,
                    store.subtitleURL(for: attached), store.translationURL(for: translation), thumbnail]
        for directory in [store.subtitlesDirectory, store.thumbnailsDirectory] {
            let inner = directory.appendingPathComponent("Nested/inner.json")
            try fm.createDirectory(at: inner.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: inner)
            urls.append(inner)
        }
        return urls
    }

    private func assertIntact(_ urls: [URL], _ context: String, file: StaticString = #filePath, line: UInt = #line) {
        for url in urls { XCTAssertTrue(exists(url), "\(context): \(url.path) is gone", file: file, line: line) }
    }

    /// A video in the folder whose entry records `name` for its thumbnail, its subtitle and (unless
    /// `sidecarOnly`: an entry a rescan may drop) its translation.
    private func addEntry(_ fileName: String, ownedFilesNamed name: String, sidecarOnly: Bool = false,
                          to store: LibraryStore) throws -> MediaItem {
        try write(fileName)
        var item = try store.registerExistingVideo(relativePath: fileName)
        item.thumbnailFileName = name
        item.externalSubtitles = [ExternalSubtitleRef(id: "ext:\(UUID().uuidString)", fileName: name, displayName: "Damaged",
                                                      language: .english, format: .srt, addedAt: clock,
                                                      sidecarPath: sidecarOnly ? "Damaged.en.srt" : nil)]
        if !sidecarOnly {
            item.translatedSubtitles = [TranslatedSubtitleRef(
                id: SubtitleTrackDescriptor.translatedID(target: .arabic, sourceTrackID: "emb:mkv:4"), sourceTrackID: "emb:mkv:4",
                language: .arabic, providerID: "p", modelID: nil, fileName: name, createdAt: clock)]
        }
        try store.update(item)
        return item
    }

    /// The same damaged names on every other way the library deletes a file of its own: a subtitle
    /// or a translation removed by hand, a translation saved again, an entry a rescan drops, a
    /// video whose file changed.
    func testDamagedSubtitleTranslationAndThumbnailNamesNeverDeleteAnythingElse() throws {
        let store = try makeStore()
        let bystanders = try makeBystanders(in: store)
        for (offset, name) in damagedOwnedNames.enumerated() {
            let context = "files named \(name.debugDescription)"

            let edited = try addEntry("Edited \(offset).mkv", ownedFilesNamed: name, to: store)
            try store.removeSubtitle(id: edited.externalSubtitles[0].id, from: edited.id)
            assertIntact(bystanders, "removing a subtitle, \(context)")
            try store.removeTranslation(id: edited.translatedSubtitles[0].id, from: edited.id)
            assertIntact(bystanders, "removing a translation, \(context)")
            XCTAssertEqual(store.item(id: edited.id)?.externalSubtitles, [])
            XCTAssertEqual(store.item(id: edited.id)?.translatedSubtitles, [])

            let again = try addEntry("Again \(offset).mkv", ownedFilesNamed: name, to: store)
            let saved = try store.saveTranslation(arabicDocument(), sourceTrackID: "emb:mkv:4", providerID: "p", modelID: nil,
                                                  to: again.id)
            XCTAssertEqual(store.item(id: again.id)?.translatedSubtitles, [saved], "the damaged ref is replaced")
            XCTAssertTrue(exists(store.translationURL(for: saved)), "saving a translation again, \(context)")
            assertIntact(bystanders, "saving a translation again, \(context)")

            let pruned = try addEntry("Pruned \(offset).mkv", ownedFilesNamed: name, sidecarOnly: true, to: store)
            try fm.removeItem(at: media.appendingPathComponent("Pruned \(offset).mkv"))
            let resized = try addEntry("Resized \(offset).mkv", ownedFilesNamed: name, to: store)
            try write("Resized \(offset).mkv", bytes: 9000)
            let result = rescan(store)
            XCTAssertEqual(result.removed.map(\.id), [pruned.id])
            XCTAssertEqual(result.resized, [resized.id])
            assertIntact(bystanders, "a rescan dropping one entry and refreshing another, \(context)")
        }
    }

    /// The check is on the name and on what is there, nothing more: a file of the library's own is
    /// deleted under any plain name, and a link without what it points to.
    func testOwnedFilesWithPlainNamesAreDeletedAndALinkWithoutItsTarget() throws {
        let store = try makeStore()
        let bystanders = try makeBystanders(in: store)
        let target = try write("Their subtitle.srt", in: outside, contents: Data(sampleSRT.utf8))
        for (offset, name) in ["...", "..srt", "ترجمة (2).srt", "Linked.srt"].enumerated() {
            let item = try addEntry("Plain \(offset).mkv", ownedFilesNamed: name, to: store)
            let owned = [store.subtitlesDirectory.appendingPathComponent(name), store.thumbnailsDirectory.appendingPathComponent(name)]
            for url in owned {
                if name == "Linked.srt" {
                    try fm.createSymbolicLink(atPath: url.path, withDestinationPath: target.path)
                } else {
                    try Data(sampleSRT.utf8).write(to: url)
                }
            }
            try store.remove(itemID: item.id)
            for url in owned {
                XCTAssertNil(try? fm.attributesOfItem(atPath: url.path), "\(name): \(url.path) is still there")
            }
        }
        XCTAssertTrue(exists(target))

        // A translation saved again under another file name takes the place of the old file.
        let item = try addEntry("Old name.mkv", ownedFilesNamed: "old-name.json", to: store)
        let old = store.subtitlesDirectory.appendingPathComponent("old-name.json")
        try Data("{}".utf8).write(to: old)
        let saved = try store.saveTranslation(arabicDocument(), sourceTrackID: "emb:mkv:4", providerID: "p", modelID: nil, to: item.id)
        XCTAssertFalse(exists(old))
        XCTAssertTrue(exists(store.translationURL(for: saved)))
        try store.removeTranslation(id: saved.id, from: item.id)
        XCTAssertFalse(exists(store.translationURL(for: saved)))
        assertIntact(bystanders, "plain names")
    }

    func testRemovingAnEntryWhoseNameIsNowAFolderKeepsTheFolder() throws {
        let store = try makeStore()
        let url = try write("Trip.mov", bytes: 3000)
        rescan(store)
        let trip = try entry(store, "Trip.mov")
        try store.updatePlayback(itemID: trip.id) { $0.position = 9 }
        try fm.removeItem(at: url)
        XCTAssertEqual(rescan(store).missing, [trip.id])

        // The person makes a folder with the deleted video's name and puts another video in it.
        try write("Trip.mov/Day 1.mkv", bytes: 4000)
        rescan(store)
        try store.remove(itemID: trip.id)
        XCTAssertTrue(exists(media.appendingPathComponent("Trip.mov/Day 1.mkv")), "a folder is never deleted with an entry")
        XCTAssertEqual(store.items.map(\.fileName), ["Trip.mov/Day 1.mkv"])
    }

    func testRemoveStillDeletesAVideoWaitingInTheLegacyFolder() throws {
        let old = try makeLegacyLibrary([("Old.mkv", 700)])
        let store = try makeStore()
        XCTAssertTrue(exists(legacy.appendingPathComponent("Old.mkv")))
        try store.remove(itemID: old[0].id)
        XCTAssertFalse(exists(legacy.appendingPathComponent("Old.mkv")))
        XCTAssertEqual(store.items, [])
    }

    // MARK: Scan

    func testScanListsVideosAndSubtitlesWithRelativePaths() throws {
        let top = try write("Ep 01.mkv", bytes: 100)
        try write("Ep 01.en.srt", contents: Data(sampleSRT.utf8))
        try write("Show/Season 1/Ep 02.MP4", bytes: 200)
        try write("Show/Season 1/Ep 02.ar.ass", bytes: 30)
        try write("Show/readme.txt", bytes: 5)
        try write("cover.jpg", bytes: 5)

        let snapshot = scan()
        XCTAssertTrue(snapshot.isComplete)
        XCTAssertEqual(snapshot.pendingCount, 0)
        XCTAssertEqual(snapshot.videos.map(\.relativePath), ["Ep 01.mkv", "Show/Season 1/Ep 02.MP4"])
        XCTAssertEqual(snapshot.videos.map(\.size), [100, 200])
        XCTAssertEqual(snapshot.subtitlePaths, ["Ep 01.en.srt", "Show/Season 1/Ep 02.ar.ass"])
        XCTAssertEqual(snapshot.subtitles.map(\.size), [Int64(sampleSRT.utf8.count), 30])
        let attributes = try fm.attributesOfItem(atPath: top.path)
        XCTAssertEqual(snapshot.videos[0].modificationDate, attributes[.modificationDate] as? Date)
        XCTAssertEqual(snapshot.videos[0].creationDate, attributes[.creationDate] as? Date)
    }

    func testScanSkipsHiddenInboxSymlinksOtherFilesAndDeepFolders() throws {
        try write("Kept.mkv")
        try write(".hidden.mkv")
        try write(".Trash/deleted.mkv")
        try write(".partial-\(UUID().uuidString).mkv")
        try write("Inbox/opened-in.mkv")
        try write("Show/Inbox/Ep 01.mkv")           // only the top-level Inbox is the system's
        try write("Show/.cache/thumb.mkv")
        try write("notes.txt")
        try write("Folder.mkv/inside.mkv")          // a folder named like a video is a folder
        let target = try write("target.mkv", in: outside)
        try fm.createSymbolicLink(atPath: media.appendingPathComponent("link.mkv").path, withDestinationPath: target.path)
        try write("Linked/elsewhere.mkv", in: outside)
        try fm.createSymbolicLink(atPath: media.appendingPathComponent("LinkedFolder").path,
                                  withDestinationPath: outside.appendingPathComponent("Linked").path)
        try fm.createSymbolicLink(atPath: media.appendingPathComponent("dangling.mkv").path,
                                  withDestinationPath: outside.appendingPathComponent("nowhere.mkv").path)

        let eight = (1...8).map { "d\($0)" }.joined(separator: "/")
        try write(eight + "/deep8.mkv")
        try write(eight + "/d9/deep9.mkv")

        let snapshot = scan()
        XCTAssertEqual(snapshot.videos.map(\.relativePath).sorted(),
                       ["Folder.mkv/inside.mkv", "Kept.mkv", "Show/Inbox/Ep 01.mkv", eight + "/deep8.mkv"].sorted())
        XCTAssertEqual(snapshot.subtitles, [])
        XCTAssertEqual(snapshot.pendingCount, 0)
        XCTAssertEqual(LibraryStore.maximumMediaFolderDepth, 8)
    }

    func testScanLeavesRecentlyModifiedFilesPending() throws {
        try write("Settled.mkv", age: 3600)
        try write("Copying.mkv", age: 0)
        try write("Copying.en.srt", age: 1, contents: Data(sampleSRT.utf8))
        try write("Just old enough.mkv", age: 10)

        let snapshot = scan(minimumAge: 3)
        XCTAssertEqual(snapshot.videos.map(\.relativePath), ["Just old enough.mkv", "Settled.mkv"])
        XCTAssertEqual(snapshot.subtitles, [])
        XCTAssertEqual(snapshot.pendingCount, 2)

        // Without a minimum age everything is listed.
        let all = scan(minimumAge: 0)
        XCTAssertEqual(all.videos.count, 3)
        XCTAssertEqual(all.subtitles.count, 1)
        XCTAssertEqual(all.pendingCount, 0)

        // The clock decides, not the wall time: a later `now` settles the same files.
        let later = LibraryStore.scanMediaDirectory(media, now: Date(timeIntervalSinceNow: 10), minimumAge: 3)
        XCTAssertEqual(later.pendingCount, 0)
        XCTAssertEqual(later.videos.count, 3)
    }

    func testScanTreatsAFarFutureModificationDateAsSettled() throws {
        let url = try write("From the future.mkv")
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 86_400)], ofItemAtPath: url.path)
        let snapshot = scan(minimumAge: 3)
        XCTAssertEqual(snapshot.videos.map(\.relativePath), ["From the future.mkv"])
        XCTAssertEqual(snapshot.pendingCount, 0, "a wrong clock must not keep the folder pending forever")
    }

    func testScanOfAMissingDirectoryIsIncompleteAndChangesNothing() throws {
        let store = try makeStore()
        try write("Ep 01.mkv")
        rescan(store)
        try store.updatePlayback(itemID: try entry(store, "Ep 01.mkv").id) { $0.position = 12 }
        let before = store.items

        let snapshot = LibraryStore.scanMediaDirectory(base.appendingPathComponent("does-not-exist"), now: Date(), minimumAge: 3)
        XCTAssertFalse(snapshot.isComplete)
        XCTAssertEqual(snapshot.videos, [])
        let result = store.reconcile(with: snapshot)
        XCTAssertFalse(result.isComplete)
        XCTAssertFalse(result.changedLibrary)
        XCTAssertEqual(result.missing, [], "an unreadable folder says nothing about missing files")
        XCTAssertEqual(store.items, before)
    }

    func testUnicodeAndSpacesInNames() throws {
        let store = try makeStore()
        let names = ["عربي/الحلقة ٠١.mkv", "Été 2024/Épisode 01 – final.mkv", "日本語  二重スペース.mp4", "100% real #1 (final).webm"]
        for (index, name) in names.enumerated() { try write(name, bytes: 100 + index) }
        try write("عربي/الحلقة ٠١.ar.srt", contents: Data(sampleSRT.utf8))

        let result = rescan(store)
        XCTAssertEqual(Set(result.added.map(\.fileName)), Set(names))
        for name in names {
            let item = try entry(store, name)
            XCTAssertTrue(exists(store.mediaURL(for: item)), name)
            XCTAssertFalse(store.isMediaMissing(item), name)
        }
        XCTAssertEqual(try entry(store, "عربي/الحلقة ٠١.mkv").title, "الحلقة ٠١")
        XCTAssertEqual(try entry(store, "Été 2024/Épisode 01 – final.mkv").title, "Épisode 01 – final")

        // The same names survive a save + reload and a second scan adds nothing.
        let reopened = try makeStore()
        XCTAssertEqual(Set(reopened.items.map(\.fileName)), Set(names))
        let again = rescan(reopened)
        XCTAssertFalse(again.changedLibrary)
        XCTAssertEqual(again.missing, [])
        XCTAssertEqual(reopened.unprocessedSidecars(in: scan(), ledger: SidecarLedger()).map(\.relativePath), ["عربي/الحلقة ٠١.ar.srt"])
    }

    // MARK: Reconcile — added

    func testNewFilesAreAddedWithTitleSizeAndTheTimeOfTheScan() throws {
        let store = try makeStore()
        // Backdated by a day: a file's own dates say nothing about when Sable first saw it.
        try write("The.Night_Roof.2024.mkv", bytes: 4096, age: 86_400)
        try write("Show/Ep 01.mp4", bytes: 512)

        let result = rescan(store)
        XCTAssertEqual(result.added.map(\.fileName), ["Show/Ep 01.mp4", "The.Night_Roof.2024.mkv"])
        XCTAssertEqual(result.relinked, [])
        XCTAssertEqual(result.removed, [])
        XCTAssertEqual(result.missing, [])
        XCTAssertEqual(result.resized, [])
        XCTAssertTrue(result.changedLibrary)

        let item = try entry(store, "The.Night_Roof.2024.mkv")
        XCTAssertEqual(item.title, "The Night Roof 2024")
        XCTAssertEqual(item.fileSize, 4096)
        XCTAssertNil(item.duration)
        XCTAssertNil(item.lastPlayedAt)
        XCTAssertEqual(item.addedAt, clock, "addedAt is the time of the scan that found the file, not a date of the file")
        XCTAssertEqual(try entry(store, "Show/Ep 01.mp4").addedAt, clock, "files found by one scan share its time")
        XCTAssertEqual(try entry(store, "Show/Ep 01.mp4").title, "Ep 01", "the title comes from the file name, not the folder")

        // Saved: a fresh store knows them, and scanning again changes nothing.
        let reopened = try makeStore()
        XCTAssertEqual(reopened.items, store.items)
        XCTAssertFalse(rescan(reopened).changedLibrary)

        // A file dropped later is found by a later scan and sorts first under "Recently added",
        // although the file itself is older than the others.
        let firstScan = clock
        clock = clock.addingTimeInterval(600)
        try write("An Old Recording.mkv", bytes: 300, age: 30 * 86_400)
        XCTAssertEqual(rescan(store).added.map(\.fileName), ["An Old Recording.mkv"])
        XCTAssertEqual(try entry(store, "An Old Recording.mkv").addedAt, clock)
        XCTAssertEqual(try entry(store, "The.Night_Roof.2024.mkv").addedAt, firstScan, "known entries keep their date")
        XCTAssertEqual(LibraryQuery.sorted(store.items, by: .recentlyAdded).map(\.fileName),
                       ["An Old Recording.mkv", "Show/Ep 01.mp4", "The.Night_Roof.2024.mkv"])
    }

    func testFilesStillBeingCopiedAreAddedOnALaterPass() throws {
        let store = try makeStore()
        let copying = try write("Big.mkv", bytes: 100, age: 0)
        let first = rescan(store)
        XCTAssertEqual(first.added, [])
        XCTAssertEqual(first.pendingCount, 1)
        XCTAssertTrue(store.items.isEmpty)

        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: copying.path)
        let second = rescan(store)
        XCTAssertEqual(second.added.map(\.fileName), ["Big.mkv"])
        XCTAssertEqual(second.pendingCount, 0)
    }

    func testAStaleSnapshotDoesNotBringBackAFileThatIsGone() throws {
        let store = try makeStore()
        let removed = try write("Removed meanwhile.mkv", bytes: 1500)
        try write("Still here.mkv", bytes: 2000)
        // The folder is listed off the main actor; by the time the library looks at the list,
        // one of the files has been deleted (removed in the app, say).
        let snapshot = scan()
        XCTAssertEqual(snapshot.videos.count, 2)
        try fm.removeItem(at: removed)

        let result = store.reconcile(with: snapshot)
        XCTAssertEqual(result.added.map(\.fileName), ["Still here.mkv"])
        XCTAssertEqual(store.items.map(\.fileName), ["Still here.mkv"])

        // The same for a rename target that vanished: the gone entry is not pointed at nothing.
        let original = try write("Episode.mkv", bytes: 777)
        rescan(store)
        let episode = try entry(store, "Episode.mkv")
        try store.updatePlayback(itemID: episode.id) { $0.position = 4 }
        let renamed = media.appendingPathComponent("Episode renamed.mkv")
        try fm.moveItem(at: original, to: renamed)
        let stale = scan()
        try fm.removeItem(at: renamed)
        let second = store.reconcile(with: stale)
        XCTAssertEqual(second.relinked, [])
        XCTAssertEqual(second.added, [])
        XCTAssertEqual(second.missing, [episode.id])
        XCTAssertEqual(store.item(id: episode.id)?.fileName, "Episode.mkv")
    }

    // MARK: Reconcile — registration never duplicates

    func testRegisterImportedVideoIsIdempotentAndNeverRacesARescan() throws {
        let store = try makeStore()
        let source = try write("clip.webm", bytes: 10, in: outside)
        let placed = try LibraryStore.transferFile(from: source, toDirectory: store.mediaDirectory, copy: true)

        let first = try store.registerImportedVideo(placed, originalFileName: "clip.webm")
        let second = try store.registerImportedVideo(placed, originalFileName: "Some Other Name.webm")
        XCTAssertEqual(first, second)
        XCTAssertEqual(store.items.count, 1)

        // Import first, rescan second.
        XCTAssertFalse(rescan(store).changedLibrary)
        XCTAssertEqual(store.items.count, 1)

        // Rescan first, import second: the import gets the entry the scan made.
        try write("dropped.mkv", bytes: 77)
        let scanned = try XCTUnwrap(rescan(store).added.first)
        let registered = try store.registerImportedVideo(.init(fileName: "dropped.mkv", fileSize: 77))
        XCTAssertEqual(registered.id, scanned.id)
        XCTAssertEqual(store.items.count, 2)
        XCTAssertTrue(exists(media.appendingPathComponent("dropped.mkv")))
    }

    /// The names an import keeps free (what the app passes as `reservedNames`): those of entries
    /// whose recorded size says they are another video than the incoming file.
    private func namesOfOtherVideos(in store: LibraryStore, than incoming: URL) -> Set<String> {
        let size = ((try? fm.attributesOfItem(atPath: incoming.path))?[.size] as? NSNumber)?.int64Value
        return Set(store.items.filter { $0.fileSize != size }.map(\.fileName))
    }

    func testAnImportNeverTakesOverTheMissingEntryOfAnotherVideo() throws {
        let store = try makeStore()
        let first = try write("video.mp4", bytes: 5000)
        rescan(store)
        let filmA = try entry(store, "video.mp4")
        try store.updatePlayback(itemID: filmA.id) { $0.position = 1234 }
        try fm.removeItem(at: first)
        XCTAssertEqual(rescan(store).missing, [filmA.id])

        // Another film with the same generic name is imported: it gets its own name and entry.
        let other = try write("video.mp4", bytes: 9999, in: outside)
        let placed = try LibraryStore.transferFile(from: other, toDirectory: store.mediaDirectory, copy: false,
                                                   reservedNames: namesOfOtherVideos(in: store, than: other))
        XCTAssertEqual(placed.fileName, "video (2).mp4")
        let filmB = try store.registerImportedVideo(placed, originalFileName: "video.mp4")
        XCTAssertNotEqual(filmB.id, filmA.id)
        XCTAssertEqual(filmB.playback.position, 0)
        XCTAssertEqual(filmB.title, "video")
        let afterOther = rescan(store)
        XCTAssertFalse(afterOther.changedLibrary)
        XCTAssertEqual(afterOther.missing, [filmA.id], "film A is still missing, with what it had")
        XCTAssertEqual(store.item(id: filmA.id)?.playback.position, 1234)

        // Film A itself comes back through an import (same name, same size): its entry revives.
        let same = try write("video.mp4", bytes: 5000, in: outside)
        let placedSame = try LibraryStore.transferFile(from: same, toDirectory: store.mediaDirectory, copy: false,
                                                       reservedNames: namesOfOtherVideos(in: store, than: same))
        XCTAssertEqual(placedSame.fileName, "video.mp4")
        XCTAssertEqual(try store.registerImportedVideo(placedSame, originalFileName: "video.mp4").id, filmA.id)
        let afterSame = rescan(store)
        XCTAssertFalse(afterSame.changedLibrary)
        XCTAssertEqual(afterSame.missing, [])
        XCTAssertEqual(store.items.count, 2)
    }

    func testReservedNamesCountAsTakenAndTheDefaultReservesNothing() throws {
        let store = try makeStore()
        try write("clip.mkv", bytes: 10)
        let source = try write("clip.mkv", bytes: 20, in: outside)
        XCTAssertEqual(try LibraryStore.transferFile(from: source, toDirectory: store.mediaDirectory, copy: true).fileName,
                       "clip (2).mkv")
        XCTAssertEqual(try LibraryStore.transferFile(from: source, toDirectory: store.mediaDirectory, copy: true,
                                                     reservedNames: ["clip (3).mkv"]).fileName, "clip (4).mkv")
        XCTAssertFalse(exists(media.appendingPathComponent("clip (3).mkv")), "a reserved name is only kept free")
    }

    func testRegisterExistingVideoAddsAnEntryInPlace() throws {
        let store = try makeStore()
        let url = try write("Show/Ep 03.mkv", bytes: 321)
        let before = try Data(contentsOf: url)

        let item = try store.registerExistingVideo(relativePath: "Show/Ep 03.mkv")
        XCTAssertEqual(item.fileName, "Show/Ep 03.mkv")
        XCTAssertEqual(item.title, "Ep 03")
        XCTAssertEqual(item.fileSize, 321)
        XCTAssertEqual(item.addedAt, clock, "registered now, like a file a rescan finds")
        XCTAssertEqual(try store.registerExistingVideo(relativePath: "Show/Ep 03.mkv").id, item.id)
        XCTAssertEqual(store.items.count, 1)
        XCTAssertEqual(try Data(contentsOf: url), before, "the file is used where it is")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: media.path), ["Show"])
        XCTAssertFalse(rescan(store).changedLibrary)

        XCTAssertThrowsError(try store.registerExistingVideo(relativePath: "Show/missing.mkv")) { error in
            XCTAssertEqual(error as? LibraryError, .fileNotFound("missing.mkv"))
        }
        XCTAssertThrowsError(try store.registerExistingVideo(relativePath: "Show")) { error in
            XCTAssertEqual(error as? LibraryError, .fileNotFound("Show"))
        }
        XCTAssertEqual(store.items.count, 1)
    }

    func testEntriesTheScanDoesNotListAreNeverTreatedAsGone() throws {
        let store = try makeStore()
        // An unusual extension (registered by hand), and a file too recent for the scan.
        try write("lecture.unusual", bytes: 50)
        let odd = try store.registerExistingVideo(relativePath: "lecture.unusual")
        let fresh = try write("Just imported.mkv", bytes: 60)
        let imported = try store.registerImportedVideo(.init(fileName: "Just imported.mkv", fileSize: 60))
        try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: fresh.path)

        let snapshot = scan()
        XCTAssertEqual(snapshot.videos, [], "neither file is in the snapshot")
        XCTAssertEqual(snapshot.pendingCount, 1)
        let result = store.reconcile(with: snapshot)
        XCTAssertFalse(result.changedLibrary)
        XCTAssertEqual(result.missing, [])
        XCTAssertEqual(Set(store.items.map(\.id)), [odd.id, imported.id])
    }

    // MARK: Reconcile — gone files

    func testNeverPlayedPlainEntriesArePrunedWithTheirDerivedFiles() throws {
        let store = try makeStore()
        let url = try write("Ep 01.mkv", bytes: 500)
        try write("Keep.mkv", bytes: 600)
        rescan(store)
        var item = try entry(store, "Ep 01.mkv")
        let thumbName = "\(item.id.uuidString).jpg"
        try Data([0xFF, 0xD8]).write(to: store.thumbnailsDirectory.appendingPathComponent(thumbName))
        item.thumbnailFileName = thumbName
        item.duration = 1200
        try store.update(item)
        let extracted = store.extractedDirectory(for: item.id)
        try fm.createDirectory(at: extracted, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: extracted.appendingPathComponent("emb_mkv_3.json"))

        try fm.removeItem(at: url)
        let result = rescan(store)
        XCTAssertEqual(result.removed.map(\.id), [item.id])
        XCTAssertEqual(result.missing, [])
        XCTAssertEqual(store.items.map(\.fileName), ["Keep.mkv"])
        XCTAssertFalse(exists(store.thumbnailsDirectory.appendingPathComponent(thumbName)))
        XCTAssertFalse(exists(extracted))
        XCTAssertEqual(try makeStore().items.map(\.fileName), ["Keep.mkv"], "the removal is saved")
    }

    func testPruningAndResizingDeleteExactlyTheirOwnThumbnails() throws {
        let store = try makeStore()
        let names = ["Ep 01.mkv", "Ep 02.mkv", "Ep 03.mkv", "Kept.mkv", "Replaced.mkv"]
        for (offset, name) in names.enumerated() { try write(name, bytes: 500 + offset) }
        rescan(store)
        // Per video: the thumbnail on record and one written under its id but not recorded yet.
        var thumbnails: [String: [URL]] = [:]
        for name in names {
            var item = try entry(store, name)
            let recorded = store.thumbnailsDirectory.appendingPathComponent("\(item.id.uuidString).jpg")
            let unrecorded = store.thumbnailsDirectory.appendingPathComponent("\(item.id.uuidString)-poster.jpg")
            try Data([0xFF, 0xD8]).write(to: recorded)
            try Data([0xFF, 0xD8]).write(to: unrecorded)
            item.thumbnailFileName = recorded.lastPathComponent
            try store.update(item)
            thumbnails[name] = [recorded, unrecorded]
        }
        let stray = store.thumbnailsDirectory.appendingPathComponent("not-an-id.jpg")
        try Data([0xFF, 0xD8]).write(to: stray)

        for name in names.prefix(3) { try fm.removeItem(at: media.appendingPathComponent(name)) }
        try write("Replaced.mkv", bytes: 9000)
        let result = rescan(store)
        XCTAssertEqual(result.removed.map(\.fileName), ["Ep 01.mkv", "Ep 02.mkv", "Ep 03.mkv"])
        XCTAssertEqual(result.resized.count, 1)
        for name in ["Ep 01.mkv", "Ep 02.mkv", "Ep 03.mkv", "Replaced.mkv"] {
            for url in thumbnails[name] ?? [] { XCTAssertFalse(exists(url), "\(name): \(url.lastPathComponent)") }
        }
        for url in thumbnails["Kept.mkv"] ?? [] { XCTAssertTrue(exists(url), "an untouched video keeps its thumbnails") }
        XCTAssertTrue(exists(stray))
        XCTAssertEqual(thumbnails.count, 5)
    }

    func testEntriesWorthKeepingStayAsMissingAndRevive() throws {
        let store = try makeStore()
        for name in ["Played.mkv", "Finished.mkv", "Translated.mkv", "Subtitled.mkv", "Sidecar only.mkv", "Plain.mkv"] {
            try write(name, bytes: 100 + name.count)
        }
        let sidecar = try write("Sidecar only.en.srt", contents: Data(sampleSRT.utf8))
        let subtitle = try write("mine.en.srt", in: outside, contents: Data(sampleSRT.utf8))
        rescan(store)

        let played = try entry(store, "Played.mkv")
        try store.updatePlayback(itemID: played.id) { $0.position = 42 }
        let finished = try entry(store, "Finished.mkv")
        try store.updatePlayback(itemID: finished.id, markPlayed: false) { $0.completed = true }
        let translated = try entry(store, "Translated.mkv")
        let translation = try store.saveTranslation(arabicDocument(), sourceTrackID: "emb:mkv:4", providerID: "p", modelID: nil,
                                                    to: translated.id)
        let subtitled = try entry(store, "Subtitled.mkv")
        let attached = try store.attachSubtitle(from: subtitle, to: subtitled.id, copy: true)
        let sidecarOnly = try entry(store, "Sidecar only.mkv")
        let matches = store.unprocessedSidecars(in: scan(), ledger: SidecarLedger())
        XCTAssertEqual(matches.map(\.itemID), [sidecarOnly.id])
        let sidecarRef = try XCTUnwrap(try store.attachSidecar(matches[0]))
        let plain = try entry(store, "Plain.mkv")

        // Everything disappears from the folder.
        for name in ["Played.mkv", "Finished.mkv", "Translated.mkv", "Subtitled.mkv", "Sidecar only.mkv", "Plain.mkv"] {
            try fm.removeItem(at: media.appendingPathComponent(name))
        }
        try fm.removeItem(at: sidecar)

        let result = rescan(store)
        XCTAssertEqual(result.missing, [played.id, finished.id, translated.id, subtitled.id])
        XCTAssertEqual(Set(result.removed.map(\.id)), [sidecarOnly.id, plain.id],
                       "a subtitle Sable picked up by itself is not a reason to keep an entry")
        XCTAssertEqual(Set(store.items.map(\.id)), [played.id, finished.id, translated.id, subtitled.id])
        XCTAssertFalse(exists(store.subtitleURL(for: sidecarRef)), "the pruned entry's sidecar copy is deleted")
        // Kept entries keep everything.
        XCTAssertEqual(store.item(id: played.id)?.playback.position, 42)
        XCTAssertTrue(exists(store.translationURL(for: translation)))
        XCTAssertTrue(exists(store.subtitleURL(for: attached)))
        for id in result.missing { XCTAssertTrue(store.isMediaMissing(try XCTUnwrap(store.item(id: id)))) }

        // Still missing on the next pass, and nothing else changes.
        let again = rescan(store)
        XCTAssertEqual(again.missing, result.missing)
        XCTAssertFalse(again.changedLibrary)

        // The file comes back at the same path: the entry revives as it was.
        try write("Played.mkv", bytes: 100 + "Played.mkv".count)
        let revived = rescan(store)
        XCTAssertEqual(revived.missing, [finished.id, translated.id, subtitled.id])
        XCTAssertFalse(revived.changedLibrary)
        XCTAssertEqual(store.item(id: played.id)?.playback.position, 42)
        XCTAssertFalse(store.isMediaMissing(try XCTUnwrap(store.item(id: played.id))))

        // Remove still works on a missing entry.
        try store.remove(itemID: translated.id)
        XCTAssertNil(store.item(id: translated.id))
        XCTAssertFalse(exists(store.translationURL(for: translation)))
    }

    func testProtectedEntriesAreNeverPruned() throws {
        let store = try makeStore()
        let url = try write("Playing now.mkv")
        rescan(store)
        let item = try entry(store, "Playing now.mkv")
        try fm.removeItem(at: url)

        let result = rescan(store, keeping: [item.id])
        XCTAssertEqual(result.removed, [])
        XCTAssertEqual(result.missing, [item.id])
        XCTAssertNotNil(store.item(id: item.id))
        XCTAssertEqual(rescan(store).removed.map(\.id), [item.id], "without protection it goes")
    }

    // MARK: Reconcile — renamed and moved files

    func testRenamedFileKeepsItsEntryAndAutomaticTitleFollows() throws {
        let store = try makeStore()
        let url = try write("Ep 01.mkv", bytes: 5000)
        let subtitle = try write("mine.en.srt", in: outside, contents: Data(sampleSRT.utf8))
        rescan(store)
        let original = try entry(store, "Ep 01.mkv")
        try store.updatePlayback(itemID: original.id) { $0.position = 301; $0.subtitleTrackID = "emb:mkv:4" }
        let ref = try store.attachSubtitle(from: subtitle, to: original.id, copy: true)
        let translation = try store.saveTranslation(arabicDocument(), sourceTrackID: ref.id, providerID: "p", modelID: nil,
                                                    to: original.id)
        var withDuration = try XCTUnwrap(store.item(id: original.id))
        withDuration.duration = 1440
        withDuration.thumbnailFileName = "\(original.id.uuidString).jpg"
        try store.update(withDuration)

        // Renamed and moved into a new sub-folder in the Files app.
        let moved = media.appendingPathComponent("Show/Season 1/Episode 1 - Pilot.mkv")
        try fm.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: url, to: moved)

        let result = rescan(store)
        XCTAssertEqual(result.relinked.map(\.id), [original.id])
        XCTAssertEqual(result.added, [])
        XCTAssertEqual(result.removed, [])
        XCTAssertEqual(result.missing, [])
        XCTAssertEqual(store.items.count, 1)
        let item = try XCTUnwrap(store.item(id: original.id))
        XCTAssertEqual(item.fileName, "Show/Season 1/Episode 1 - Pilot.mkv")
        XCTAssertEqual(item.title, "Episode 1 - Pilot", "the automatic title follows the new name")
        XCTAssertEqual(item.playback.position, 301)
        XCTAssertEqual(item.playback.subtitleTrackID, "emb:mkv:4")
        XCTAssertEqual(item.externalSubtitles, [ref])
        XCTAssertEqual(item.translatedSubtitles, [translation])
        XCTAssertEqual(item.duration, 1440, "same bytes: duration and thumbnail stay")
        XCTAssertEqual(item.thumbnailFileName, "\(original.id.uuidString).jpg")
        XCTAssertEqual(item.addedAt, original.addedAt)
        XCTAssertEqual(store.mediaURL(for: item).path, moved.path)
        XCTAssertEqual(try makeStore().item(id: original.id)?.fileName, "Show/Season 1/Episode 1 - Pilot.mkv")
    }

    func testRenamedFileKeepsATitleThePersonChose() throws {
        let store = try makeStore()
        let url = try write("ep01.mkv", bytes: 700)
        rescan(store)
        let original = try entry(store, "ep01.mkv")
        try store.rename(itemID: original.id, to: "The One Where It Starts")

        try fm.moveItem(at: url, to: media.appendingPathComponent("Episode 01.mkv"))
        let result = rescan(store)
        XCTAssertEqual(result.relinked.map(\.id), [original.id])
        XCTAssertEqual(store.item(id: original.id)?.title, "The One Where It Starts")
        XCTAssertEqual(store.item(id: original.id)?.fileName, "Episode 01.mkv")
    }

    func testAMissingEntryRevivesThroughTheSizePairing() throws {
        let store = try makeStore()
        let url = try write("Ep 01.mkv", bytes: 900)
        rescan(store)
        let original = try entry(store, "Ep 01.mkv")
        try store.updatePlayback(itemID: original.id) { $0.position = 10 }

        // Taken out of the folder (to another app, a computer…): the entry stays as missing.
        let parked = outside.appendingPathComponent("parked.mkv")
        try fm.moveItem(at: url, to: parked)
        XCTAssertEqual(rescan(store).missing, [original.id])

        // Later it comes back under another name.
        try fm.moveItem(at: parked, to: media.appendingPathComponent("Episode One.mkv"))
        let result = rescan(store)
        XCTAssertEqual(result.relinked.map(\.id), [original.id])
        XCTAssertEqual(result.missing, [])
        XCTAssertEqual(store.items.count, 1)
        XCTAssertEqual(store.item(id: original.id)?.playback.position, 10)
        XCTAssertEqual(store.item(id: original.id)?.title, "Episode One")
    }

    func testAmbiguousPairingsAreNotRelinked() throws {
        let store = try makeStore()
        // Two entries of identical size and extension vanish; one such file appears.
        let first = try write("A.mkv", bytes: 1000)
        let second = try write("B.mkv", bytes: 1000)
        rescan(store)
        let a = try entry(store, "A.mkv")
        let b = try entry(store, "B.mkv")
        try store.updatePlayback(itemID: a.id) { $0.position = 5 }
        try store.updatePlayback(itemID: b.id) { $0.position = 6 }
        try fm.removeItem(at: first)
        try fm.moveItem(at: second, to: media.appendingPathComponent("C.mkv"))

        let result = rescan(store)
        XCTAssertEqual(result.relinked, [], "which of the two entries the new file is cannot be known")
        XCTAssertEqual(result.added.map(\.fileName), ["C.mkv"])
        XCTAssertEqual(result.missing, [a.id, b.id])
        XCTAssertEqual(store.items.count, 3)
        XCTAssertEqual(store.item(id: a.id)?.fileName, "A.mkv")
        XCTAssertEqual(store.item(id: b.id)?.fileName, "B.mkv")
    }

    func testOneGoneEntryAndTwoCandidatesIsNotRelinked() throws {
        let store = try makeStore()
        let url = try write("Original.mkv", bytes: 800)
        rescan(store)
        let original = try entry(store, "Original.mkv")
        try store.updatePlayback(itemID: original.id) { $0.position = 9 }
        try fm.removeItem(at: url)
        try write("Copy 1.mkv", bytes: 800)
        try write("Copy 2.mkv", bytes: 800)

        let result = rescan(store)
        XCTAssertEqual(result.relinked, [])
        XCTAssertEqual(result.added.map(\.fileName), ["Copy 1.mkv", "Copy 2.mkv"])
        XCTAssertEqual(result.missing, [original.id])
    }

    func testARenamedFolderOfEqualSizedVideosKeepsEveryEntry() throws {
        let store = try makeStore()
        try write("S1/Ep 01.mkv", bytes: 4000)
        try write("S1/Ep 02.mkv", bytes: 4000)
        try write("S1/Ep 03.mkv", bytes: 5000)
        rescan(store)
        var positions: [UUID: TimeInterval] = [:]
        var names: [UUID: String] = [:]
        for (offset, item) in store.items.enumerated() {
            try store.updatePlayback(itemID: item.id) { $0.position = TimeInterval(offset + 1) }
            positions[item.id] = TimeInterval(offset + 1)
            names[item.id] = (item.fileName as NSString).lastPathComponent
        }
        try fm.moveItem(at: media.appendingPathComponent("S1"), to: media.appendingPathComponent("Season 1"))

        let result = rescan(store)
        XCTAssertEqual(result.relinked.count, 3, "two share a size: their file names tell them apart")
        XCTAssertEqual(result.missing, [])
        XCTAssertEqual(result.added, [])
        XCTAssertEqual(store.items.count, 3)
        for item in store.items {
            XCTAssertEqual(item.fileName, "Season 1/" + (names[item.id] ?? "?"))
            XCTAssertEqual(item.playback.position, positions[item.id])
        }
    }

    func testAMovedVideoFollowsItsOwnNameWhenACopyHasTheSameSize() throws {
        let store = try makeStore()
        let url = try write("Ep 01.mkv", bytes: 4000)
        rescan(store)
        let original = try entry(store, "Ep 01.mkv")
        try store.updatePlayback(itemID: original.id) { $0.position = 5 }
        try fm.createDirectory(at: media.appendingPathComponent("Archive"), withIntermediateDirectories: true)
        try fm.moveItem(at: url, to: media.appendingPathComponent("Archive/Ep 01.mkv"))
        try write("Archive/Ep 01 copy.mkv", bytes: 4000)

        let result = rescan(store)
        XCTAssertEqual(result.relinked.map(\.id), [original.id])
        XCTAssertEqual(store.item(id: original.id)?.fileName, "Archive/Ep 01.mkv")
        XCTAssertEqual(result.added.map(\.fileName), ["Archive/Ep 01 copy.mkv"])
        XCTAssertEqual(result.missing, [])
    }

    func testEqualSizesAndEqualNamesStayUnrelinked() throws {
        let store = try makeStore()
        // The same name and size in two folders: nothing tells the two apart.
        try write("A/Ep.mkv", bytes: 4000)
        try write("B/Ep.mkv", bytes: 4000)
        rescan(store)
        for item in store.items { try store.updatePlayback(itemID: item.id) { $0.position = 5 } }
        try fm.moveItem(at: media.appendingPathComponent("A"), to: media.appendingPathComponent("C"))
        try fm.moveItem(at: media.appendingPathComponent("B"), to: media.appendingPathComponent("D"))

        let result = rescan(store)
        XCTAssertEqual(result.relinked, [])
        XCTAssertEqual(result.missing.count, 2)
        XCTAssertEqual(result.added.map(\.fileName), ["C/Ep.mkv", "D/Ep.mkv"])
    }

    func testPairingNeedsTheSameSizeAndExtension() throws {
        let store = try makeStore()
        let url = try write("Old.mkv", bytes: 640)
        let empty = try write("Empty.mkv", bytes: 0)
        rescan(store)
        let old = try entry(store, "Old.mkv")
        let zero = try entry(store, "Empty.mkv")
        try store.updatePlayback(itemID: old.id) { $0.position = 3 }
        try store.updatePlayback(itemID: zero.id) { $0.position = 3 }
        try fm.removeItem(at: url)
        try fm.removeItem(at: empty)
        try write("Same size other type.mp4", bytes: 640)
        try write("Other size.mkv", bytes: 641)
        try write("Also empty.mkv", bytes: 0)

        let result = rescan(store)
        XCTAssertEqual(result.relinked, [], "another extension, another size, or no bytes at all is not the same video")
        XCTAssertEqual(result.missing, [old.id, zero.id])
        XCTAssertEqual(result.added.count, 3)
    }

    func testExtensionCaseDoesNotBlockTheSizePairing() throws {
        let store = try makeStore()
        let url = try write("clip.MKV", bytes: 555)
        rescan(store)
        let original = try entry(store, "clip.MKV")
        try fm.moveItem(at: url, to: media.appendingPathComponent("Clip renamed.mkv"))
        let result = rescan(store)
        XCTAssertEqual(result.relinked.map(\.id), [original.id])
        XCTAssertEqual(store.items.count, 1)
    }

    // MARK: Reconcile — size changes

    func testAChangedFileSizeClearsDurationThumbnailAndExtractions() throws {
        let store = try makeStore()
        let url = try write("Ep 01.mkv", bytes: 1000)
        try write("Other.mkv", bytes: 300)
        rescan(store)
        var item = try entry(store, "Ep 01.mkv")
        let other = try entry(store, "Other.mkv")
        let thumbName = "\(item.id.uuidString).jpg"
        try Data([0xFF, 0xD8]).write(to: store.thumbnailsDirectory.appendingPathComponent(thumbName))
        item.thumbnailFileName = thumbName
        item.duration = 1440
        try store.update(item)
        try store.updatePlayback(itemID: item.id) { $0.position = 77 }
        let extracted = store.extractedDirectory(for: item.id)
        try fm.createDirectory(at: extracted, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: extracted.appendingPathComponent("emb_mkv_4.json"))

        // The copy finished (or the file was replaced): more bytes under the same name.
        try write("Ep 01.mkv", bytes: 9000)
        XCTAssertEqual(try fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber, 9000)

        let result = rescan(store)
        XCTAssertEqual(result.resized, [item.id])
        XCTAssertEqual(result.added, [])
        XCTAssertEqual(result.missing, [])
        let updated = try XCTUnwrap(store.item(id: item.id))
        XCTAssertEqual(updated.fileSize, 9000)
        XCTAssertNil(updated.duration)
        XCTAssertNil(updated.thumbnailFileName)
        XCTAssertEqual(updated.playback.position, 77, "what the person did with the video stays")
        XCTAssertFalse(exists(store.thumbnailsDirectory.appendingPathComponent(thumbName)))
        XCTAssertFalse(exists(extracted))
        XCTAssertEqual(store.item(id: other.id), other)
        XCTAssertEqual(try makeStore().item(id: item.id)?.fileSize, 9000)
        XCTAssertFalse(rescan(store).changedLibrary)
    }

    // MARK: Legacy migration

    /// A library as an earlier version left it: videos in `root/Media`, entries with plain names.
    private func makeLegacyLibrary(_ files: [(name: String, bytes: Int)]) throws -> [MediaItem] {
        let old = try makeDefaultStore()
        var items: [MediaItem] = []
        for file in files {
            let source = try write(file.name, bytes: file.bytes, in: outside)
            items.append(try old.importVideo(from: source, copy: false))
        }
        return items
    }

    func testLegacyFilesStayPlayableBeforeMigration() throws {
        let old = try makeLegacyLibrary([("Night Roof.mkv", 4096)])
        let store = try makeStore()
        XCTAssertEqual(store.items, old)
        let item = try XCTUnwrap(store.items.first)
        XCTAssertEqual(store.mediaURL(for: item).path, legacy.appendingPathComponent("Night Roof.mkv").path,
                       "a file that has not been moved yet is found in the legacy folder")
        XCTAssertFalse(store.isMediaMissing(item))
        // A rescan before the migration must not take the entry for gone.
        let result = rescan(store)
        XCTAssertFalse(result.changedLibrary)
        XCTAssertEqual(result.missing, [])
    }

    func testMigrationMovesEveryLegacyVideoAndKeepsEntries() throws {
        let old = try makeLegacyLibrary([("Night Roof.mkv", 4096), ("Ep 02.mp4", 512), ("Ep 03.mp4", 513)])
        let store = try makeStore()
        try store.updatePlayback(itemID: old[0].id) { $0.position = 99 }
        let before = store.items

        let outcome = store.migrateLegacyMedia()
        XCTAssertEqual(outcome.moved, 3)
        XCTAssertEqual(outcome.failed, 0)
        XCTAssertEqual(store.items, before, "entries are untouched: same ids, names, playback memory")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: media.path).sorted(), ["Ep 02.mp4", "Ep 03.mp4", "Night Roof.mkv"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: legacy.path), [])
        for item in store.items {
            XCTAssertEqual(store.mediaURL(for: item).path, media.appendingPathComponent(item.fileName).path)
            XCTAssertEqual((try fm.attributesOfItem(atPath: store.mediaURL(for: item).path)[.size] as? NSNumber)?.int64Value, item.fileSize)
        }

        // Idempotent, and the first scan afterwards finds nothing new.
        let second = store.migrateLegacyMedia()
        XCTAssertEqual(second.moved, 0)
        XCTAssertEqual(second.failed, 0)
        let result = rescan(store)
        XCTAssertFalse(result.changedLibrary, "migrated videos are not 'added' again")
        XCTAssertEqual(result.missing, [])
        XCTAssertEqual(try makeStore().items, before)
    }

    func testMigrationDoesNothingInTheDefaultConfiguration() throws {
        _ = try makeLegacyLibrary([("Night Roof.mkv", 100)])
        let store = try makeDefaultStore()
        let outcome = store.migrateLegacyMedia()
        XCTAssertEqual(outcome.moved, 0)
        XCTAssertEqual(outcome.failed, 0)
        XCTAssertTrue(exists(legacy.appendingPathComponent("Night Roof.mkv")))
    }

    func testMigrationCollisionKeepsBothFilesAndTheEntryFollowsItsVideo() throws {
        let old = try makeLegacyLibrary([("Ep 01.mkv", 4000), ("Ep 01 (2).mkv", 4500)])
        // The person already put another video with the first name into the folder.
        let theirs = try write("Ep 01.mkv", bytes: 123)
        let store = try makeStore()
        try store.updatePlayback(itemID: old[0].id) { $0.position = 50 }

        let outcome = store.migrateLegacyMedia()
        XCTAssertEqual(outcome.moved, 2)
        XCTAssertEqual(outcome.failed, 0)
        XCTAssertEqual((try fm.attributesOfItem(atPath: theirs.path)[.size] as? NSNumber)?.intValue, 123, "their file is untouched")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: media.path).sorted(), ["Ep 01 (2).mkv", "Ep 01 (3).mkv", "Ep 01.mkv"])

        let first = try XCTUnwrap(store.item(id: old[0].id))
        XCTAssertEqual(first.fileName, "Ep 01 (3).mkv", "the next free name, not one another video owns")
        XCTAssertEqual(first.title, "Ep 01", "the title is not changed by the migration")
        XCTAssertEqual(first.playback.position, 50)
        XCTAssertEqual((try fm.attributesOfItem(atPath: store.mediaURL(for: first).path)[.size] as? NSNumber)?.int64Value, 4000)
        let second = try XCTUnwrap(store.item(id: old[1].id))
        XCTAssertEqual(second.fileName, "Ep 01 (2).mkv")
        XCTAssertEqual((try fm.attributesOfItem(atPath: store.mediaURL(for: second).path)[.size] as? NSNumber)?.int64Value, 4500)

        // Saved, and the scan then adds their file as its own entry without disturbing the others.
        XCTAssertEqual(try makeStore().item(id: old[0].id)?.fileName, "Ep 01 (3).mkv")
        let result = rescan(store)
        XCTAssertEqual(result.added.map(\.fileName), ["Ep 01.mkv"])
        XCTAssertEqual(result.added.first?.fileSize, 123)
        XCTAssertEqual(result.resized, [])
        XCTAssertEqual(result.missing, [])
        XCTAssertEqual(store.items.count, 3)
    }

    func testCollisionNeverTakesANameAnotherLegacyVideoStillNeeds() throws {
        // Without an extension "clip" sorts before "clip (2)": the colliding file is handled
        // while "clip (2)" is still waiting in the legacy folder, and must not be given its name.
        let old = try makeLegacyLibrary([("clip", 4000), ("clip (2)", 4500)])
        let theirs = try write("clip", bytes: 123)
        let store = try makeStore()

        let outcome = store.migrateLegacyMedia()
        XCTAssertEqual(outcome.moved, 2)
        XCTAssertEqual(outcome.failed, 0)
        let first = try XCTUnwrap(store.item(id: old[0].id))
        let second = try XCTUnwrap(store.item(id: old[1].id))
        XCTAssertEqual(first.fileName, "clip (3)")
        XCTAssertEqual(second.fileName, "clip (2)")
        XCTAssertEqual((try fm.attributesOfItem(atPath: store.mediaURL(for: first).path)[.size] as? NSNumber)?.intValue, 4000)
        XCTAssertEqual((try fm.attributesOfItem(atPath: store.mediaURL(for: second).path)[.size] as? NSNumber)?.intValue, 4500)
        XCTAssertEqual((try fm.attributesOfItem(atPath: theirs.path)[.size] as? NSNumber)?.intValue, 123)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: legacy.path), [])
    }

    func testInterruptedMigrationContinuesOnTheNextRun() throws {
        let old = try makeLegacyLibrary([("A.mkv", 100), ("B.mkv", 200), ("C.mkv", 300)])
        // Killed after the first rename: A is already in the folder, B and C are not.
        try fm.createDirectory(at: media, withIntermediateDirectories: true)
        try fm.moveItem(at: legacy.appendingPathComponent("A.mkv"), to: media.appendingPathComponent("A.mkv"))

        let store = try makeStore()
        XCTAssertEqual(store.items.map(\.id), old.map(\.id))
        for item in store.items { XCTAssertFalse(store.isMediaMissing(item), "\(item.fileName) plays in the meantime") }

        let outcome = store.migrateLegacyMedia()
        XCTAssertEqual(outcome.moved, 2)
        XCTAssertEqual(outcome.failed, 0)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: media.path).sorted(), ["A.mkv", "B.mkv", "C.mkv"])
        XCTAssertEqual(store.items.map(\.fileName), ["A.mkv", "B.mkv", "C.mkv"])
        XCTAssertFalse(rescan(store).changedLibrary)
    }

    func testInterruptedCollisionRenameFindsItsFileOnTheNextRun() throws {
        let old = try makeLegacyLibrary([("Ep 01.mkv", 4000)])
        try write("Ep 01.mkv", bytes: 123)
        // Killed between "save the entry under its new name" and "move the file": the entry
        // already says "Ep 01 (2).mkv", the file is still in the legacy folder under "Ep 01.mkv".
        do {
            let store = try makeStore()
            var renamed = try XCTUnwrap(store.item(id: old[0].id))
            renamed.fileName = "Ep 01 (2).mkv"
            try store.update(renamed)
        }

        let store = try makeStore()
        let outcome = store.migrateLegacyMedia()
        XCTAssertEqual(outcome.moved, 1)
        XCTAssertEqual(outcome.failed, 0)
        let item = try XCTUnwrap(store.item(id: old[0].id))
        XCTAssertEqual(item.fileName, "Ep 01 (2).mkv")
        XCTAssertFalse(store.isMediaMissing(item))
        XCTAssertEqual((try fm.attributesOfItem(atPath: store.mediaURL(for: item).path)[.size] as? NSNumber)?.int64Value, 4000)
        XCTAssertEqual((try fm.attributesOfItem(atPath: media.appendingPathComponent("Ep 01.mkv").path)[.size] as? NSNumber)?.intValue, 123)
        let result = rescan(store)
        XCTAssertEqual(result.added.map(\.fileName), ["Ep 01.mkv"])
        XCTAssertEqual(result.missing, [])
        XCTAssertEqual(store.items.count, 2)
    }

    func testAFailedMoveLeavesTheVideoPlayableAndIsRetried() throws {
        let old = try makeLegacyLibrary([("Night Roof.mkv", 4096), ("Ep 02.mp4", 512)])
        let store = try makeStore()
        // Make every move fail (for any user, also root): the folder is replaced by a plain file.
        try fm.removeItem(at: media)
        try Data("not a folder".utf8).write(to: media)

        let outcome = store.migrateLegacyMedia()
        XCTAssertEqual(outcome.moved, 0)
        XCTAssertEqual(outcome.failed, 2)
        XCTAssertEqual(store.items, old, "a failure changes nothing")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: legacy.path).sorted(), ["Ep 02.mp4", "Night Roof.mkv"], "nothing is deleted")
        for item in store.items {
            XCTAssertFalse(store.isMediaMissing(item))
            XCTAssertEqual(store.mediaURL(for: item).path, legacy.appendingPathComponent(item.fileName).path)
        }

        // The folder is back: the next run moves them.
        try fm.removeItem(at: media)
        try fm.createDirectory(at: media, withIntermediateDirectories: true)
        let retry = store.migrateLegacyMedia()
        XCTAssertEqual(retry.moved, 2)
        XCTAssertEqual(retry.failed, 0)
        for item in store.items {
            XCTAssertEqual(store.mediaURL(for: item).path, media.appendingPathComponent(item.fileName).path)
        }
    }

    func testMigrationMovesLegacyFilesWithoutAnEntryToo() throws {
        _ = try makeLegacyLibrary([("Known.mkv", 100)])
        try write("Lost_Film.mkv", bytes: 7, in: legacy)
        try write(".partial-\(UUID().uuidString).mkv", bytes: 3, in: legacy)
        try write("Folder/inside.mkv", bytes: 9, in: legacy)

        // The default configuration would adopt the orphan when it opens; skip that here, as an
        // update from an older version would.
        let store = try LibraryStore(root: root, mediaDirectory: media, fileManager: .default, now: { [unowned self] in self.clock })
        XCTAssertEqual(store.items.map(\.fileName), ["Known.mkv"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: legacy.path).sorted(), ["Folder", "Known.mkv", "Lost_Film.mkv"],
                       "the leftover of an interrupted import is cleaned up as before")

        let outcome = store.migrateLegacyMedia()
        XCTAssertEqual(outcome.moved, 2)
        XCTAssertEqual(outcome.failed, 0)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: media.path).sorted(), ["Known.mkv", "Lost_Film.mkv"])
        XCTAssertTrue(exists(legacy.appendingPathComponent("Folder/inside.mkv")), "folders are left alone")
        let result = rescan(store)
        XCTAssertEqual(result.added.map(\.title), ["Lost Film"])
        XCTAssertEqual(store.items.count, 2)
    }

    // MARK: Interrupted transfers in the person's folder

    func testOnlyGeneratedPartialFilesAreCleanedInACustomFolder() throws {
        let generated = try write(".partial-\(UUID().uuidString).mkv")
        let theirs = try write(".partial-download.mkv")
        let nested = try write("Show/.partial-\(UUID().uuidString).mkv")
        _ = try makeStore()
        XCTAssertFalse(exists(generated), "a leftover of Sable's own interrupted import")
        XCTAssertTrue(exists(theirs), "a hidden file Sable did not make is not Sable's to delete")
        XCTAssertTrue(exists(nested))
    }

    // MARK: Default configuration is unchanged

    func testDefaultConfigurationAdoptsFlatAnyFileAndFollowsLinks() throws {
        let mediaFolder = legacy
        try fm.createDirectory(at: mediaFolder, withIntermediateDirectories: true)
        // The Linux app keeps symbolic links to the person's files in Media/.
        let target = try write("Their Movie.mkv", bytes: 5000, in: outside)
        let link = mediaFolder.appendingPathComponent("11111111-2222-3333-4444-555555555555.mkv")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: target.path)
        try fm.createSymbolicLink(atPath: mediaFolder.appendingPathComponent("dangling.mkv").path,
                                  withDestinationPath: outside.appendingPathComponent("gone.mkv").path)
        try fm.createSymbolicLink(atPath: mediaFolder.appendingPathComponent("linked-folder").path, withDestinationPath: outside.path)
        try write("no-extension", bytes: 11, in: mediaFolder)
        try write("notes.txt", bytes: 12, in: mediaFolder)
        try write("Sub/inside.mkv", bytes: 13, in: mediaFolder)
        try write(".hidden.mkv", bytes: 14, in: mediaFolder)
        try write(".partial-anything.mkv", bytes: 15, in: mediaFolder)
        try write("Fresh.mkv", bytes: 16, in: mediaFolder, age: 0)

        let store = try makeDefaultStore()
        XCTAssertEqual(store.items.map(\.fileName),
                       ["11111111-2222-3333-4444-555555555555.mkv", "Fresh.mkv", "no-extension", "notes.txt"],
                       "top level only, sorted, any file type, links to files included, nothing is 'pending'")
        XCTAssertEqual(store.adoptedOrphanCount, 4)
        let linkAttributes = try fm.attributesOfItem(atPath: link.path)
        XCTAssertEqual(store.items[0].fileSize, (linkAttributes[.size] as? NSNumber)?.int64Value, "the link's own size, as before")
        XCTAssertEqual(store.items[0].addedAt,
                       (linkAttributes[.creationDate] as? Date) ?? (linkAttributes[.modificationDate] as? Date))
        XCTAssertFalse(exists(mediaFolder.appendingPathComponent(".partial-anything.mkv")))
        XCTAssertTrue(exists(mediaFolder.appendingPathComponent(".hidden.mkv")))
        XCTAssertEqual(store.mediaURL(for: store.items[0]).path, link.path)

        let reopened = try makeDefaultStore()
        XCTAssertEqual(reopened.adoptedOrphanCount, 0)
        XCTAssertEqual(reopened.items, store.items)
    }

    /// The Linux app's entries are symbolic links in Media/ (also dangling ones): removing an
    /// entry deletes the link, never the person's file it points to.
    func testDefaultConfigurationRemoveDeletesTheLinkAndNotItsTarget() throws {
        let mediaFolder = root.appendingPathComponent("Media", isDirectory: true)
        try fm.createDirectory(at: mediaFolder, withIntermediateDirectories: true)
        let target = try write("Their Movie.mkv", bytes: 5000, in: outside)
        let vanished = try write("Vanished.mkv", bytes: 5000, in: outside)
        try fm.createSymbolicLink(atPath: mediaFolder.appendingPathComponent("A.mkv").path, withDestinationPath: target.path)
        try fm.createSymbolicLink(atPath: mediaFolder.appendingPathComponent("B.mkv").path, withDestinationPath: vanished.path)
        let store = try makeDefaultStore()
        XCTAssertEqual(store.items.map(\.fileName), ["A.mkv", "B.mkv"])
        try fm.removeItem(at: vanished)

        for item in store.items { try store.remove(itemID: item.id) }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: mediaFolder.path), [])
        XCTAssertTrue(exists(target))
        XCTAssertEqual(store.items, [])
    }

    func testDefaultConfigurationNeverPrunesOrRelinksByItself() throws {
        let old = try makeLegacyLibrary([("Kept.mkv", 100), ("Moved.mkv", 200)])
        try fm.removeItem(at: legacy.appendingPathComponent("Kept.mkv"))
        try fm.moveItem(at: legacy.appendingPathComponent("Moved.mkv"), to: legacy.appendingPathComponent("Renamed.mkv"))

        let store = try makeDefaultStore()
        XCTAssertEqual(store.items.prefix(2).map(\.id), old.map(\.id), "entries without a file stay, as before")
        XCTAssertEqual(store.items.prefix(2).map(\.fileName), ["Kept.mkv", "Moved.mkv"])
        XCTAssertEqual(store.items.map(\.fileName), ["Kept.mkv", "Moved.mkv", "Renamed.mkv"], "the renamed file is adopted as a new entry")
        XCTAssertEqual(store.adoptedOrphanCount, 1)
        XCTAssertEqual(store.mediaURL(for: store.items[0]).path, legacy.appendingPathComponent("Kept.mkv").path)
    }

    // MARK: Storage

    func testStorageCountsVideosInTheCustomFolder() throws {
        let store = try makeStore()
        try write("Ep 01.mkv", bytes: 5000)
        try write("Show/Ep 02.mp4", bytes: 3000)
        try write("Ep 01.en.srt", bytes: 400)
        try write("About this folder.txt", bytes: 200)
        try write("Just copied.mkv", bytes: 1000, age: 0)
        rescan(store)
        try Data(count: 300).write(to: store.thumbnailsDirectory.appendingPathComponent("x.jpg"))

        let usage = store.storageUsage()
        XCTAssertEqual(usage.media, 9000, "video files in the folder, wherever they sit and however new they are")
        XCTAssertEqual(usage.thumbnails, 300)
        XCTAssertGreaterThan(usage.other, 0)
        XCTAssertEqual(LibraryStore.measureStorage(root: root, mediaDirectory: media), usage)
        XCTAssertEqual(LibraryStore.measureStorage(root: root).media, 0, "the root alone holds no videos")
        XCTAssertEqual(LibraryStore.measureStorage(root: root, mediaDirectory: nil), LibraryStore.measureStorage(root: root))
    }

    func testStorageStillCountsVideosWaitingInTheLegacyFolder() throws {
        _ = try makeLegacyLibrary([("Old.mkv", 4096)])
        let store = try makeStore()
        try write("New.mkv", bytes: 1000)
        XCTAssertEqual(store.storageUsage().media, 5096)
        _ = store.migrateLegacyMedia()
        XCTAssertEqual(store.storageUsage().media, 5096)
    }

    // MARK: Folder note

    func testNoteIsWrittenOnlyWhenTheFolderHasNoVisibleContent() throws {
        try fm.createDirectory(at: media, withIntermediateDirectories: true)
        let note = media.appendingPathComponent("About this folder.txt")
        XCTAssertTrue(LibraryStore.writeNoteIfDirectoryIsEmpty(media, fileName: "About this folder.txt", text: "Put videos here."))
        XCTAssertEqual(try String(contentsOf: note, encoding: .utf8), "Put videos here.")
        XCTAssertFalse(LibraryStore.writeNoteIfDirectoryIsEmpty(media, fileName: "About this folder.txt", text: "changed"),
                       "the note itself is content")
        XCTAssertEqual(try String(contentsOf: note, encoding: .utf8), "Put videos here.")

        // Deleted while a video is there: not recreated.
        try fm.removeItem(at: note)
        try write("Ep 01.mkv")
        XCTAssertFalse(LibraryStore.writeNoteIfDirectoryIsEmpty(media, fileName: "About this folder.txt", text: "x"))
        XCTAssertFalse(exists(note))

        // Hidden files and the system Inbox are not something a person sees in Files.
        try fm.removeItem(at: media.appendingPathComponent("Ep 01.mkv"))
        try write(".DS_Store", bytes: 1)
        try write("Inbox/opened.mkv")
        XCTAssertTrue(LibraryStore.writeNoteIfDirectoryIsEmpty(media, fileName: "About this folder.txt", text: "again"))
        XCTAssertEqual(try String(contentsOf: note, encoding: .utf8), "again")

        XCTAssertFalse(LibraryStore.writeNoteIfDirectoryIsEmpty(base.appendingPathComponent("nope"), fileName: "a.txt", text: "x"),
                       "a folder that cannot be listed is left alone")
        // The note is neither a video nor a subtitle for the scan.
        XCTAssertEqual(scan().videos, [])
        XCTAssertEqual(scan().subtitles, [])
    }
}
