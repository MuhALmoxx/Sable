import XCTest
import Foundation
@testable import LibraryKit
import SubtitleKit

/// Subtitle files that sit next to a video in the media folder: the naming rule (pure), the
/// ledger that makes each file count once, and attaching through the store.
final class SidecarSubtitleTests: XCTestCase {
    // MARK: Naming rule (pure)

    func testContractExamples() {
        let candidates = ["Ep 01.srt", "Ep 01.en.srt", "Ep 01.eng.forced.srt", "Ep 01.ar.ass", "Ep 01_English.srt",
                          "Ep 02.en.srt", "Ep 010.en.srt", "Ep 01.mkv", "Ep 01.txt", "Ep 01.en.txt"]
        XCTAssertEqual(LibraryFileNaming.sidecarSubtitles(forVideo: "Ep 01.mkv", among: candidates),
                       ["Ep 01.srt", "Ep 01.en.srt", "Ep 01.eng.forced.srt", "Ep 01.ar.ass", "Ep 01_English.srt"])
        XCTAssertEqual(LibraryFileNaming.sidecarSubtitles(forVideo: "Ep 02.mkv", among: candidates), ["Ep 02.en.srt"])
        XCTAssertEqual(LibraryFileNaming.sidecarSubtitles(forVideo: "Ep 03.mkv", among: candidates), [])
    }

    func testNumbersAreNeverStripped() {
        // Sequels and numbered parts are other videos, whatever separates the number.
        let sequels = ["Movie 2.en.srt", "Movie 2.srt", "Movie.2.srt", "Movie.2.en.srt", "Movie-2.srt", "Movie_2.srt",
                       "Movie (2).srt", "Movie2.srt", "Movie.en.2.srt", "Movie.Part.1.srt", "Movie II.srt"]
        XCTAssertEqual(LibraryFileNaming.sidecarSubtitles(forVideo: "Movie.mkv", among: sequels), [])
        XCTAssertEqual(LibraryFileNaming.sidecarSubtitles(forVideo: "Movie 2.mkv", among: sequels), ["Movie 2.en.srt", "Movie 2.srt"])
        XCTAssertEqual(LibraryFileNaming.sidecarSubtitles(forVideo: "Movie.2.mkv", among: sequels), ["Movie.2.srt", "Movie.2.en.srt"])
        XCTAssertEqual(LibraryFileNaming.sidecarSubtitles(forVideo: "Ep 1.mkv", among: ["Ep 10.srt", "Ep 11.en.srt", "Ep 1.srt"]), ["Ep 1.srt"])
        XCTAssertEqual(LibraryFileNaming.sidecarSubtitles(forVideo: "Show.S01E01.mkv",
                                                          among: ["Show.S01E01.en.srt", "Show.S01E02.en.srt", "Show.S01E010.srt"]),
                       ["Show.S01E01.en.srt"])
    }

    func testLanguageAndFlagComponents() {
        let video = "Night Roof.mkv"
        let accepted = [
            "Night Roof.srt", "Night Roof.vtt", "Night Roof.ass", "Night Roof.ssa", "Night Roof.webvtt",
            "Night Roof.en.srt", "Night Roof.eng.srt", "Night Roof.ara.srt", "Night Roof.en-US.srt", "Night Roof.pt_BR.srt",
            "Night Roof.zh-Hans.srt", "Night Roof.es-419.srt", "Night Roof.English.srt", "Night Roof.en.forced.srt",
            "Night Roof.en.sdh.srt", "Night Roof.en.hi.srt", "Night Roof.forced.srt", "Night Roof.eng.forced.default.srt",
            "Night Roof_English.srt", "Night Roof-eng.srt", "Night Roof_ar.srt", "Night Roof Arabic.srt",
            "Night Roof - English.srt", "Night Roof (English).srt", "Night Roof [eng].srt", "Night Roof_en_forced.srt",
            "night roof.EN.SRT",
        ]
        XCTAssertEqual(LibraryFileNaming.sidecarSubtitles(forVideo: video, among: accepted), accepted)

        let rejected = [
            "Night Roof.final.srt", "Night Roof.v2.srt", "Night Roof.1080p.en.srt", "Night Roof Returns.srt",
            "Night Roof Returns.en.srt", "Night Roofs.srt", "Night Roof.en.srt.bak", "Night.srt", "Night Roof", "Roof.en.srt",
            "Night Roof_it.srt", "Night Roof no.srt", "Night Roof-cat.srt", "Night Roof_final.srt", "Night Roof en2.srt",
            "Night Roof.mkv", "Night Roof.en.mkv",
        ]
        XCTAssertEqual(LibraryFileNaming.sidecarSubtitles(forVideo: video, among: rejected), [])
    }

    func testSuffixRule() {
        for suffix in [".en", ".eng.forced", ".pt-BR", "_English", " - Arabic", " (eng)", "-ar", ".forced", "..en", ". en"] {
            XCTAssertTrue(LibraryFileNaming.isSidecarSuffix(suffix), suffix)
        }
        for suffix in ["", "en", ".", "_", " ", ".2", " 2", ".en.2", ".x", "_it", " ii", ".final", "2.en"] {
            XCTAssertFalse(LibraryFileNaming.isSidecarSuffix(suffix), "'\(suffix)'")
        }
    }

    func testOnlyTheSameFolderCounts() {
        let candidates = ["Ep 01.en.srt", "Show/Ep 01.en.srt", "Show/Season 1/Ep 01.en.srt", "Other/Ep 01.en.srt", "Show/Ep 01.ar.srt"]
        XCTAssertEqual(LibraryFileNaming.sidecarSubtitles(forVideo: "Show/Ep 01.mkv", among: candidates),
                       ["Show/Ep 01.en.srt", "Show/Ep 01.ar.srt"])
        XCTAssertEqual(LibraryFileNaming.sidecarSubtitles(forVideo: "Ep 01.mkv", among: candidates), ["Ep 01.en.srt"])
        XCTAssertEqual(LibraryFileNaming.sidecarSubtitles(forVideo: "Show/Season 1/Ep 01.mkv", among: candidates),
                       ["Show/Season 1/Ep 01.en.srt"])
        XCTAssertEqual(LibraryFileNaming.sidecarSubtitles(forVideo: "show/Ep 01.mkv", among: candidates), [],
                       "folders are compared as they are")
    }

    func testUnicodeAndSpacesInSidecarNames() {
        XCTAssertEqual(LibraryFileNaming.sidecarSubtitles(forVideo: "الحلقة ٠١.mkv",
                                                          among: ["الحلقة ٠١.ar.srt", "الحلقة ٠١.srt", "الحلقة ٠٢.ar.srt"]),
                       ["الحلقة ٠١.ar.srt", "الحلقة ٠١.srt"])
        XCTAssertEqual(LibraryFileNaming.sidecarSubtitles(forVideo: "Épisode 01 – été.mkv",
                                                          among: ["épisode 01 – été.fr.srt", "Épisode 01 – été_French.srt"]),
                       ["épisode 01 – été.fr.srt", "Épisode 01 – été_French.srt"])
        // Precomposed and decomposed forms of the same name are the same name.
        let precomposed = "Caf\u{E9} 01.mkv"
        let decomposed = "Cafe\u{301} 01.en.srt"
        XCTAssertEqual(LibraryFileNaming.sidecarSubtitles(forVideo: precomposed, among: [decomposed]), [decomposed])
        XCTAssertEqual(LibraryFileNaming.sidecarSubtitles(forVideo: "[Group] Show - 01 (1080p) [ABCD1234].mkv",
                                                          among: ["[Group] Show - 01 (1080p) [ABCD1234].eng.ass",
                                                                  "[Group] Show - 02 (1080p) [ABCD1234].eng.ass"]),
                       ["[Group] Show - 01 (1080p) [ABCD1234].eng.ass"])
        XCTAssertEqual(LibraryFileNaming.sidecarSubtitles(forVideo: "", among: [".srt", "a.srt"]), [])
    }

    func testAssignmentsPreferTheLongestVideoName() {
        let videos = ["Movie.mkv", "Movie.it.mkv", "Movie 2.mkv", "Show/Ep 01.mkv", "Show/Ep 01.mp4", "Lonely.mkv"]
        let subtitles = ["Movie.srt", "Movie.it.srt", "Movie.it.forced.srt", "Movie.en.srt", "Movie 2.en.srt", "Movie 3.en.srt",
                         "Show/Ep 01.en.srt", "Show/Ep 02.en.srt", "Ep 01.en.srt", "notes.txt"]
        let assignments = LibraryFileNaming.sidecarAssignments(videos: videos, subtitles: subtitles)
        XCTAssertEqual(assignments["Movie.mkv"], ["Movie.srt", "Movie.en.srt"])
        XCTAssertEqual(assignments["Movie.it.mkv"], ["Movie.it.srt", "Movie.it.forced.srt"],
                       "the more specific video gets it, not 'Movie.mkv' as its Italian track")
        XCTAssertEqual(assignments["Movie 2.mkv"], ["Movie 2.en.srt"])
        XCTAssertEqual(assignments["Show/Ep 01.mkv"], ["Show/Ep 01.en.srt"])
        XCTAssertEqual(assignments["Show/Ep 01.mp4"], ["Show/Ep 01.en.srt"], "videos that differ only in extension both get it")
        XCTAssertNil(assignments["Lonely.mkv"])
        XCTAssertEqual(assignments.count, 5)
        XCTAssertEqual(LibraryFileNaming.sidecarAssignments(videos: [], subtitles: subtitles), [:])
        XCTAssertEqual(LibraryFileNaming.sidecarAssignments(videos: videos, subtitles: []), [:])
    }

    func testAssignmentsAgreeWithTheSingleVideoRule() {
        let videos = ["A.mkv", "A B.mkv", "Dir/A.mkv", "x.y.z.mkv"]
        let subtitles = ["A.srt", "A.en.srt", "A B.srt", "A B_English.srt", "A.B.srt", "Dir/A.ar.ass", "x.y.z.eng.srt", "x.y.srt", "A 2.srt"]
        let assignments = LibraryFileNaming.sidecarAssignments(videos: videos, subtitles: subtitles)
        for video in videos {
            XCTAssertEqual(assignments[video] ?? [], LibraryFileNaming.sidecarSubtitles(forVideo: video, among: subtitles), video)
        }
    }

    // MARK: Relative paths (pure)

    func testRelativePaths() {
        let directory = "/var/mobile/Containers/Data/Application/ABC/Documents"
        XCTAssertEqual(LibraryFileNaming.relativePath(ofPath: directory + "/Ep 01.mkv", insideDirectoryPath: directory), "Ep 01.mkv")
        XCTAssertEqual(LibraryFileNaming.relativePath(ofPath: directory + "/Show/Season 1/Ep 01.mkv", insideDirectoryPath: directory),
                       "Show/Season 1/Ep 01.mkv")
        XCTAssertEqual(LibraryFileNaming.relativePath(ofPath: directory + "/Show/Ep 01.mkv", insideDirectoryPath: directory + "/"),
                       "Show/Ep 01.mkv")
        XCTAssertEqual(LibraryFileNaming.relativePath(ofPath: directory + "/Show/", insideDirectoryPath: directory), "Show")
        XCTAssertNil(LibraryFileNaming.relativePath(ofPath: directory, insideDirectoryPath: directory))
        XCTAssertNil(LibraryFileNaming.relativePath(ofPath: directory + "/", insideDirectoryPath: directory))
        XCTAssertNil(LibraryFileNaming.relativePath(ofPath: directory + "-other/Ep 01.mkv", insideDirectoryPath: directory),
                     "a sibling folder whose name merely starts the same is outside")
        XCTAssertNil(LibraryFileNaming.relativePath(ofPath: "/tmp/Ep 01.mkv", insideDirectoryPath: directory))
        XCTAssertNil(LibraryFileNaming.relativePath(ofPath: directory + "/../Library/x.mkv", insideDirectoryPath: directory))
        XCTAssertNil(LibraryFileNaming.relativePath(ofPath: directory + "/a//b.mkv", insideDirectoryPath: directory))
        XCTAssertNil(LibraryFileNaming.relativePath(ofPath: "/x", insideDirectoryPath: ""))
        XCTAssertEqual(LibraryFileNaming.relativePath(ofPath: "/x/y.mkv", insideDirectoryPath: "/"), "x/y.mkv")
    }

    // MARK: Ledger

    func testLedgerRemembersPathAndSizePerVideo() throws {
        let a = UUID()
        let b = UUID()
        var ledger = SidecarLedger()
        XCTAssertTrue(ledger.isEmpty)
        XCTAssertFalse(ledger.isProcessed(itemID: a, relativePath: "Ep 01.en.srt", size: 100))
        ledger.markProcessed(itemID: a, relativePath: "Ep 01.en.srt", size: 100)
        ledger.markProcessed(itemID: a, relativePath: "Show/Ep 01.ar.srt", size: 7)
        ledger.markProcessed(itemID: b, relativePath: "Ep 01.en.srt", size: 100)
        XCTAssertTrue(ledger.isProcessed(itemID: a, relativePath: "Ep 01.en.srt", size: 100))
        XCTAssertFalse(ledger.isProcessed(itemID: a, relativePath: "Ep 01.en.srt", size: 101), "a changed file counts as new")
        XCTAssertFalse(ledger.isProcessed(itemID: UUID(), relativePath: "Ep 01.en.srt", size: 100), "remembered per video")
        XCTAssertFalse(ledger.isProcessed(itemID: a, relativePath: "ep 01.en.srt", size: 100))

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("SidecarLedger-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try ledger.save(to: url)
        XCTAssertEqual(SidecarLedger.load(from: url), ledger)

        var forgotten = ledger
        forgotten.forget(itemID: a)
        XCTAssertFalse(forgotten.isProcessed(itemID: a, relativePath: "Ep 01.en.srt", size: 100))
        XCTAssertTrue(forgotten.isProcessed(itemID: b, relativePath: "Ep 01.en.srt", size: 100))

        var kept = ledger
        kept.keepOnly(itemIDs: [a])
        XCTAssertTrue(kept.isProcessed(itemID: a, relativePath: "Show/Ep 01.ar.srt", size: 7))
        XCTAssertFalse(kept.isProcessed(itemID: b, relativePath: "Ep 01.en.srt", size: 100))

        // A missing or damaged file is an empty ledger, never an error.
        XCTAssertEqual(SidecarLedger.load(from: url.appendingPathExtension("missing")), SidecarLedger())
        try Data("{ not json".utf8).write(to: url)
        XCTAssertEqual(SidecarLedger.load(from: url), SidecarLedger())
    }

    // MARK: Attaching through the store

    private var base: URL!
    private var root: URL!
    private var media: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        base = fm.temporaryDirectory.appendingPathComponent("SidecarSubtitleTests-\(UUID().uuidString)", isDirectory: true)
        root = base.appendingPathComponent("Sable", isDirectory: true)
        media = base.appendingPathComponent("Documents", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: base)
    }

    private func makeStore() throws -> LibraryStore {
        try LibraryStore(root: root, mediaDirectory: media)
    }

    @discardableResult
    private func write(_ relativePath: String, _ contents: String) throws -> URL {
        let url = media.appendingPathComponent(relativePath)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: url.path)
        return url
    }

    private func scan() -> MediaDirectorySnapshot {
        LibraryStore.scanMediaDirectory(media, now: Date(), minimumAge: 3)
    }

    private func srt(_ line: String) -> String {
        "1\n00:00:03,000 --> 00:00:05,200\n\(line)\n\n2\n00:00:07,500 --> 00:00:10,400\nI can't sleep.\n\n"
    }

    /// One service-style pass: reconcile, then attach what the ledger has not seen.
    @discardableResult
    private func pass(_ store: LibraryStore, _ ledger: inout SidecarLedger) throws -> [ExternalSubtitleRef] {
        let snapshot = scan()
        store.reconcile(with: snapshot)
        var attached: [ExternalSubtitleRef] = []
        for match in store.unprocessedSidecars(in: snapshot, ledger: ledger) {
            if let ref = try? store.attachSidecar(match) { attached.append(ref) }
            ledger.markProcessed(itemID: match.itemID, relativePath: match.relativePath, size: match.size)
        }
        return attached
    }

    func testSidecarsAreAttachedOnceAndTheOriginalIsUntouched() throws {
        let store = try makeStore()
        try write("Ep 01.mkv", "video one")
        try write("Ep 02.mkv", "video two!")
        let english = try write("Ep 01.en.srt", srt("Mara, are you still awake?"))
        try write("Ep 01.ar.srt", srt("مارا، هل ما زلتِ مستيقظة؟"))
        try write("Ep 02.srt", srt("Second episode."))
        try write("Ep 03.en.srt", srt("No video for this one."))
        var ledger = SidecarLedger()

        let attached = try pass(store, &ledger)
        XCTAssertEqual(attached.count, 3)
        let first = try XCTUnwrap(store.items.first { $0.fileName == "Ep 01.mkv" })
        let second = try XCTUnwrap(store.items.first { $0.fileName == "Ep 02.mkv" })
        XCTAssertEqual(first.externalSubtitles.map(\.sidecarPath), ["Ep 01.ar.srt", "Ep 01.en.srt"])
        XCTAssertEqual(first.externalSubtitles.map(\.language), [.arabic, .english])
        XCTAssertEqual(first.externalSubtitles.map(\.displayName), ["Ep 01.ar", "Ep 01.en"])
        XCTAssertEqual(first.externalSubtitles.map(\.format), [.srt, .srt])
        XCTAssertTrue(first.externalSubtitles.allSatisfy { $0.id.hasPrefix("ext:") })
        XCTAssertEqual(second.externalSubtitles.map(\.sidecarPath), ["Ep 02.srt"])
        XCTAssertNil(second.externalSubtitles.first?.language)

        // Copied into the internal Subtitles store; the person's file is where it was, unchanged.
        let englishRef = try XCTUnwrap(first.externalSubtitles.last)
        XCTAssertTrue(store.subtitleURL(for: englishRef).path.hasPrefix(store.subtitlesDirectory.path + "/"))
        XCTAssertEqual(try Data(contentsOf: store.subtitleURL(for: englishRef)), try Data(contentsOf: english))
        XCTAssertEqual(try String(contentsOf: english, encoding: .utf8), srt("Mara, are you still awake?"))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: media.path).sorted(),
                       ["Ep 01.ar.srt", "Ep 01.en.srt", "Ep 01.mkv", "Ep 02.mkv", "Ep 02.srt", "Ep 03.en.srt"])

        // Nothing left to do on the next passes (also after a reload).
        XCTAssertEqual(try pass(store, &ledger), [])
        XCTAssertEqual(store.unprocessedSidecars(in: scan(), ledger: ledger), [])
        let reopened = try makeStore()
        XCTAssertEqual(try pass(reopened, &ledger), [])
        XCTAssertEqual(reopened.item(id: first.id)?.externalSubtitles, first.externalSubtitles, "sidecarPath survives the library file")
    }

    func testARemovedSidecarDoesNotComeBack() throws {
        let store = try makeStore()
        try write("Ep 01.mkv", "video")
        try write("Ep 01.en.srt", srt("Hello."))
        var ledger = SidecarLedger()
        let ref = try XCTUnwrap(try pass(store, &ledger).first)
        let item = try XCTUnwrap(store.items.first)

        try store.removeSubtitle(id: ref.id, from: item.id)
        XCTAssertEqual(try pass(store, &ledger), [], "removed inside Sable: the file in the folder is not offered again")
        XCTAssertEqual(store.item(id: item.id)?.externalSubtitles, [])
        XCTAssertTrue(fm.fileExists(atPath: media.appendingPathComponent("Ep 01.en.srt").path), "the person's file is never deleted")

        // A new file next to the video is still picked up.
        try write("Ep 01.ar.srt", srt("مرحبا."))
        XCTAssertEqual(try pass(store, &ledger).map(\.sidecarPath), ["Ep 01.ar.srt"])
    }

    func testAnEditedSidecarIsRefreshedInPlace() throws {
        let store = try makeStore()
        try write("Ep 01.mkv", "video")
        try write("Ep 01.en.srt", srt("Helo."))
        var ledger = SidecarLedger()
        let original = try XCTUnwrap(try pass(store, &ledger).first)
        let item = try XCTUnwrap(store.items.first)
        try store.updatePlayback(itemID: item.id) { $0.subtitleTrackID = original.id }

        // The person fixes a typo in the file (its size changes).
        try write("Ep 01.en.srt", srt("Hello there."))
        let refreshed = try pass(store, &ledger)
        XCTAssertEqual(refreshed.map(\.id), [original.id], "same track id: timing and the selection stay attached to it")
        let refs = try XCTUnwrap(store.item(id: item.id)?.externalSubtitles)
        XCTAssertEqual(refs.count, 1, "no second copy of the same sidecar")
        XCTAssertEqual(try String(contentsOf: store.subtitleURL(for: refs[0]), encoding: .utf8), srt("Hello there."))
        XCTAssertEqual(store.item(id: item.id)?.playback.subtitleTrackID, original.id)
        XCTAssertEqual(try pass(store, &ledger), [])
    }

    func testTheSameBytesAreNeverAttachedTwice() throws {
        let store = try makeStore()
        let video = try write("Ep 01.mkv", "video bytes")
        let subtitle = try write("Ep 01.en.srt", srt("Hello."))
        var ledger = SidecarLedger()
        XCTAssertEqual(try pass(store, &ledger).count, 1)
        let item = try XCTUnwrap(store.items.first)

        // Video and subtitle are renamed together in Files: the entry follows the video, and the
        // subtitle (a new path) is recognised as the one already attached.
        try fm.moveItem(at: video, to: media.appendingPathComponent("Episode 01.mkv"))
        try fm.moveItem(at: subtitle, to: media.appendingPathComponent("Episode 01.en.srt"))
        XCTAssertEqual(try pass(store, &ledger), [])
        XCTAssertEqual(store.items.map(\.id), [item.id])
        XCTAssertEqual(store.items.first?.fileName, "Episode 01.mkv")
        XCTAssertEqual(store.items.first?.externalSubtitles.count, 1)
        XCTAssertEqual(store.unprocessedSidecars(in: scan(), ledger: ledger), [])

        // A subtitle the person attached by hand is not attached again from the folder either.
        try write("Other.mkv", "another video")
        try write("Other.en.srt", srt("By hand."))
        store.reconcile(with: scan())
        let other = try XCTUnwrap(store.items.first { $0.fileName == "Other.mkv" })
        let byHand = try store.attachSubtitle(from: media.appendingPathComponent("Other.en.srt"), to: other.id, copy: true)
        XCTAssertNil(byHand.sidecarPath)
        XCTAssertEqual(try pass(store, &ledger), [])
        XCTAssertEqual(store.item(id: other.id)?.externalSubtitles, [byHand])
    }

    func testUnusableSidecarsThrowAndAttachNothing() throws {
        let store = try makeStore()
        try write("Ep 01.mkv", "video")
        try write("Ep 01.en.srt", "")
        try write("Ep 01.ar.srt", "this is not a subtitle file at all")
        store.reconcile(with: scan())
        let item = try XCTUnwrap(store.items.first)
        let matches = store.unprocessedSidecars(in: scan(), ledger: SidecarLedger())
        XCTAssertEqual(matches.map(\.relativePath), ["Ep 01.ar.srt", "Ep 01.en.srt"])
        for match in matches {
            XCTAssertThrowsError(try store.attachSidecar(match)) { error in
                guard case .invalidSubtitle? = error as? LibraryError else { return XCTFail("\(error)") }
            }
        }
        XCTAssertEqual(store.item(id: item.id)?.externalSubtitles, [])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: store.subtitlesDirectory.path), [])

        XCTAssertThrowsError(try store.attachSidecar(SidecarMatch(itemID: UUID(), relativePath: "Ep 01.en.srt", size: 0))) { error in
            XCTAssertEqual(error as? LibraryError, .itemNotFound)
        }
        XCTAssertThrowsError(try store.attachSidecar(SidecarMatch(itemID: item.id, relativePath: "gone.en.srt", size: 1))) { error in
            XCTAssertEqual(error as? LibraryError, .fileNotFound("gone.en.srt"))
        }
    }

    func testSidecarsInSubfoldersAndForVideosAddedLater() throws {
        let store = try makeStore()
        // The subtitle arrives first; its video a pass later.
        try write("Show/Season 1/Ep 01.en.srt", srt("Early subtitle."))
        var ledger = SidecarLedger()
        XCTAssertEqual(try pass(store, &ledger), [])
        XCTAssertTrue(ledger.isEmpty, "a subtitle without its video is not marked as processed")

        try write("Show/Season 1/Ep 01.mkv", "video")
        try write("Ep 01.mkv", "another video with the same name, one folder up")
        let attached = try pass(store, &ledger)
        XCTAssertEqual(attached.map(\.sidecarPath), ["Show/Season 1/Ep 01.en.srt"])
        let nested = try XCTUnwrap(store.items.first { $0.fileName == "Show/Season 1/Ep 01.mkv" })
        let top = try XCTUnwrap(store.items.first { $0.fileName == "Ep 01.mkv" })
        XCTAssertEqual(nested.externalSubtitles.count, 1)
        XCTAssertEqual(top.externalSubtitles, [], "only the video in the same folder")
    }

    func testOlderLibraryFilesWithoutSidecarPathStillLoad() throws {
        let json = """
        {"id":"ext:1","fileName":"a.en.srt","displayName":"a.en","language":"en","format":"srt","addedAt":0}
        """
        let ref = try JSONDecoder().decode(ExternalSubtitleRef.self, from: Data(json.utf8))
        XCTAssertNil(ref.sidecarPath)
        XCTAssertEqual(ref.fileName, "a.en.srt")
        // A ref without a sidecar path is written exactly as before (no new key).
        let encoded = try JSONEncoder().encode(ref)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("sidecarPath"))
        var marked = ref
        marked.sidecarPath = "Show/a.en.srt"
        XCTAssertEqual(try JSONDecoder().decode(ExternalSubtitleRef.self, from: JSONEncoder().encode(marked)), marked)
    }
}
