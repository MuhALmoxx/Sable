#if DEBUG
import Foundation
import Security
import UIKit
import LibraryKit
import SubtitleKit
import TranslationKit

// OWNER: build/QA agent. DEBUG-only hooks driven by launch arguments from UITests:
//   -uiTesting            start from a clean slate (library root, UserDefaults domain, the app's
//                         Keychain items, Documents exports) and disable UIKit animations
//   -seedLibrary          import the bundled fixtures (UITestFixtures/*) into the library
//   -seedFilesFolder      (with -uiTesting) copy fixtures into Documents the way a person drops
//                         files into "On My iPhone › Sable" (see the Files folder section below)
//   -mockTranslation      the translation feature registers a deterministic, offline, clearly
//                         labelled mock provider (reads `useMockTranslation`, optional
//                         `mockTranslationDelay` and `referenceTranslations()` below)
//   -seedImageSubtitles   import the fixture whose only subtitles are pictures (PGS + VobSub) as
//                         "Night Roof (PGS)" (see the image subtitles section below)
//   -mockOCR              image subtitles are "read" by a deterministic recogniser that returns
//                         the fixture's known lines instead of Apple's Vision (optional
//                         `-mockOCRDelay <seconds>` per picture)
// None of this is compiled into Release builds; the fixtures folder is excluded from Release too.
enum UITestSupport {
    static var arguments: [String] { ProcessInfo.processInfo.arguments }
    static var isUITesting: Bool { arguments.contains("-uiTesting") }
    static var shouldSeedLibrary: Bool { arguments.contains("-seedLibrary") }
    static var useMockTranslation: Bool { arguments.contains("-mockTranslation") }

    /// Seconds the mock translation provider should wait per chunk so UI tests can observe
    /// progress and cancel mid-way. `-mockTranslationDelay <seconds>`; default 0.8 s.
    static var mockTranslationDelay: TimeInterval {
        guard let index = arguments.firstIndex(of: "-mockTranslationDelay"), index + 1 < arguments.count,
              let value = Double(arguments[index + 1]), value >= 0 else { return 0.8 }
        return value
    }

    /// Titles given to the seeded fixture items (UI tests look them up via `AX.Library.item`).
    enum SeedTitles {
        static let mkv = "Night Roof (MKV)"
        static let mp4 = "Night Roof (MP4)"
    }

    /// The bundled fixtures folder (Debug builds only), or nil.
    static var fixturesDirectory: URL? {
        Bundle.main.url(forResource: "UITestFixtures", withExtension: nil)
    }

    /// Human-written Arabic for the fixture dialogue, keyed by the English plain text
    /// (`SubtitleCue.plainText`). Used by the mock translation provider so screenshots show real,
    /// correctly shaped Arabic. Empty when the fixture is missing.
    static func referenceTranslations() -> [String: String] {
        guard let url = fixturesDirectory?.appendingPathComponent("reference-translations.ar.json"),
              let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        var result: [String: String] = [:]
        for (key, value) in object where !key.hasPrefix("_") {
            if let text = value as? String { result[key] = text }
        }
        return result
    }

    // MARK: Hooks called by AppServices.bootstrap()

    /// Runs before AppServices is created. With `-uiTesting`: wipes the library root, the app's
    /// UserDefaults domain, the app's Keychain items and exported files, and disables animations.
    @MainActor
    static func prepareFileSystemIfNeeded(root: URL) {
        guard isUITesting else { return }
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: root.path) {
            do {
                try fileManager.removeItem(at: root)
            } catch {
                note("could not wipe the library root: \(error.localizedDescription)")
            }
        }
        if let domain = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: domain)
        }
        // API keys from a previous run must never leak into a test (no paid provider can run).
        let keychainQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.murisixz.sable",
        ]
        SecItemDelete(keychainQuery as CFDictionary)
        // Documents is the Sable folder in Files (videos, sub-folders, SRT exports): start empty.
        if let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first,
           let contents = try? fileManager.contentsOfDirectory(at: documents, includingPropertiesForKeys: nil) {
            for url in contents { try? fileManager.removeItem(at: url) }
        }
        // Files folder (Part 1): put files into the emptied folder before the services start.
        if shouldSeedFilesFolder { seedFilesFolder() }
        UIView.setAnimationsEnabled(false)
        note("clean launch: library, defaults, keychain and exports reset; animations disabled")
    }

    /// Runs after AppServices is created: seeds the fixtures when `-seedLibrary` is passed.
    @MainActor
    static func configure(_ services: AppServices) {
        if isUITesting {
            // Some code paths re-enable animations; keep them off for the whole UI test run.
            UIView.setAnimationsEnabled(false)
        }
        if shouldSeedLibrary {
            seedLibrary(services)
        }
        // Image subtitles (docs/IMAGE-SUBTITLES.md): a third item, only when asked for.
        if shouldSeedImageSubtitles {
            seedImageSubtitles(services)
        }
    }

    // MARK: Seeding

    /// Imports night-roof.mkv and night-roof.mp4 (copies), attaches the 2.5 s-late English SRT to
    /// the MP4, sets the titles, then fills durations and thumbnails in the background. Idempotent:
    /// an item that already exists (same title) is not imported again.
    @MainActor
    static func seedLibrary(_ services: AppServices) {
        guard let fixtures = fixturesDirectory else {
            note("seedLibrary: UITestFixtures folder missing from the bundle")
            services.banner = "UI-test fixtures are missing from this build."
            return
        }
        let library = services.library
        var seededIDs: [UUID] = []

        func existingItem(titled title: String) -> MediaItem? {
            library.items.first { $0.title == title }
        }

        func importFixture(_ fileName: String, title: String) -> MediaItem? {
            if let existing = existingItem(titled: title) { return existing }
            do {
                let imported = try library.importVideo(from: fixtures.appendingPathComponent(fileName), copy: true)
                guard var item = library.item(id: imported.id) else { return imported }
                item.title = title
                try library.update(item)
                return library.item(id: item.id) ?? item
            } catch {
                note("seedLibrary: importing \(fileName) failed: \(error.localizedDescription)")
                return nil
            }
        }

        if let mkv = importFixture("night-roof.mkv", title: SeedTitles.mkv) {
            seededIDs.append(mkv.id)
        }
        if let mp4 = importFixture("night-roof.mp4", title: SeedTitles.mp4) {
            seededIDs.append(mp4.id)
            let current = library.item(id: mp4.id) ?? mp4
            if current.externalSubtitles.isEmpty {
                do {
                    try library.attachSubtitle(from: fixtures.appendingPathComponent("night-roof.late.en.srt"),
                                               to: mp4.id, copy: true)
                } catch {
                    note("seedLibrary: attaching night-roof.late.en.srt failed: \(error.localizedDescription)")
                }
            }
        }
        do {
            try library.save()
        } catch {
            note("seedLibrary: saving the library failed: \(error.localizedDescription)")
        }
        services.libraryDidChange()
        note("seedLibrary: \(seededIDs.count) item(s) ready")

        // Durations + thumbnails (async; the list refreshes again when they are ready).
        let ids = seededIDs
        Task { @MainActor [weak services] in
            for id in ids {
                guard let services, let item = services.library.item(id: id) else { continue }
                let result = await services.probe.probe(url: services.library.mediaURL(for: item))
                if let duration = result.duration, var fresh = services.library.item(id: id) {
                    fresh.duration = duration
                    try? services.library.update(fresh)
                }
                if let fresh = services.library.item(id: id), fresh.thumbnailFileName == nil,
                   let thumbnail = await services.thumbnails.generateThumbnail(for: fresh),
                   var latest = services.library.item(id: id) {
                    latest.thumbnailFileName = thumbnail
                    try? services.library.update(latest)
                }
                services.libraryDidChange()
            }
            try? services?.library.save()
            UITestSupport.note("seedLibrary: durations and thumbnails generated")
        }
    }

    private static func note(_ message: String) {
        NSLog("[Sable UITestSupport] %@", message as NSString)
    }

    // MARK: Batch translation (docs/FILES-AND-BATCH.md, Part 2)

    /// `-mockTranslationFail <text>`: the mock translation provider declines every request that
    /// contains `text` (an item-level failure), so a test can make one video of a batch fail while
    /// the others go on. nil: only the mock's built-in marker fails
    /// (`MockTranslationProvider.defaultFailureMarker`). The mock reads the argument itself.
    static var mockTranslationFailureMarker: String? {
        guard let index = arguments.firstIndex(of: "-mockTranslationFail"), index + 1 < arguments.count,
              !arguments[index + 1].isEmpty else { return nil }
        return arguments[index + 1]
    }
}

// MARK: - Files folder (docs/FILES-AND-BATCH.md, Part 1)

extension UITestSupport {
    /// `-seedFilesFolder` (together with `-uiTesting`): before the services start, files are put
    /// into Documents the way a person drops them into "On My iPhone › Sable" in the Files app.
    /// Nothing is imported: the library has to find them by itself.
    static var shouldSeedFilesFolder: Bool { arguments.contains("-seedFilesFolder") }

    /// What `-seedFilesFolder` copies: bundled fixture -> path inside Documents. Two videos (one
    /// in a sub-folder) and a subtitle file named after the first video.
    static let filesFolderSeed: [(fixture: String, relativePath: String)] = [
        ("night-roof.mkv", "Dropped Clip.mkv"),
        ("night-roof.late.en.srt", "Dropped Clip.en.srt"),
        ("night-roof.mp4", "Season 1/Episode 02.mp4"),
    ]

    /// Library titles of the dropped videos (derived from their file names).
    enum FilesFolderTitles {
        static let dropped = "Dropped Clip"
        static let episode = "Episode 02"
    }

    static func seedFilesFolder() {
        let fileManager = FileManager.default
        guard let fixtures = fixturesDirectory,
              let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else {
            note("seedFilesFolder: the fixtures or the Documents folder are missing")
            return
        }
        var copied = 0
        for entry in filesFolderSeed {
            let destination = documents.appendingPathComponent(entry.relativePath)
            if fileManager.fileExists(atPath: destination.path) { continue }
            do {
                try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fileManager.copyItem(at: fixtures.appendingPathComponent(entry.fixture), to: destination)
                // A file written this second looks like a copy in progress to the folder scan;
                // files a person dropped earlier are older.
                try? fileManager.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)],
                                               ofItemAtPath: destination.path)
                copied += 1
            } catch {
                note("seedFilesFolder: copying \(entry.fixture) failed: \(error.localizedDescription)")
            }
        }
        note("seedFilesFolder: \(copied) file(s) copied into Documents")
    }
}
// MARK: - Image subtitles (docs/IMAGE-SUBTITLES.md)

extension UITestSupport {
    /// `-seedImageSubtitles`: imports night-roof.pgs.mkv as "Night Roof (PGS)". The clip has no
    /// text subtitle track: its English subtitles are pictures, once as PGS (the default track)
    /// and once as VobSub. Works with or without `-seedLibrary` (it is then the third item).
    static var shouldSeedImageSubtitles: Bool { arguments.contains("-seedImageSubtitles") }

    /// `-mockOCR`: `MockSubtitleRecognizer` reads image subtitles instead of Apple's Vision, so
    /// UI journeys do not depend on Vision being available in the CI simulator.
    static var useMockOCR: Bool { arguments.contains("-mockOCR") }

    /// `-mockOCRDelay <seconds>`: how long the mock recogniser takes per picture, so a UI test
    /// can watch the reading and cancel it. Default 0.
    static var mockOCRDelay: TimeInterval {
        guard let index = arguments.firstIndex(of: "-mockOCRDelay"), index + 1 < arguments.count,
              let value = Double(arguments[index + 1]), value >= 0 else { return 0 }
        return value
    }

    /// The image subtitle fixture (generated by Fixtures/make_image_subtitle_fixtures.py).
    enum ImageSubtitleSeed {
        static let fileName = "night-roof.pgs.mkv"
        /// Every cue's start, end and text, per track.
        static let manifestName = "night-roof.pgs.json"
        static let title = "Night Roof (PGS)"
    }

    /// The fixture's manifest; nil when the fixtures are missing from the bundle.
    static func imageSubtitleManifest() -> ImageSubtitleManifest? {
        guard let url = fixturesDirectory?.appendingPathComponent(ImageSubtitleSeed.manifestName),
              let data = try? Data(contentsOf: url) else { return nil }
        return ImageSubtitleManifest(data: data)
    }

    /// Imports the image subtitle fixture (a copy) under its title, then fills its duration and
    /// thumbnail in the background. Idempotent: an item with that title is not imported again.
    @MainActor
    static func seedImageSubtitles(_ services: AppServices) {
        guard let fixtures = fixturesDirectory else {
            note("seedImageSubtitles: UITestFixtures folder missing from the bundle")
            services.banner = "UI-test fixtures are missing from this build."
            return
        }
        let library = services.library
        if library.items.contains(where: { $0.title == ImageSubtitleSeed.title }) { return }
        let seededID: UUID
        do {
            let imported = try library.importVideo(from: fixtures.appendingPathComponent(ImageSubtitleSeed.fileName), copy: true)
            seededID = imported.id
            if var item = library.item(id: imported.id) {
                item.title = ImageSubtitleSeed.title
                try library.update(item)
            }
            try library.save()
        } catch {
            note("seedImageSubtitles: importing \(ImageSubtitleSeed.fileName) failed: \(error.localizedDescription)")
            return
        }
        services.libraryDidChange()
        note("seedImageSubtitles: 1 item ready")

        Task { @MainActor [weak services] in
            guard let services, let item = services.library.item(id: seededID) else { return }
            let result = await services.probe.probe(url: services.library.mediaURL(for: item))
            if let duration = result.duration, var fresh = services.library.item(id: seededID) {
                fresh.duration = duration
                try? services.library.update(fresh)
            }
            if let fresh = services.library.item(id: seededID), fresh.thumbnailFileName == nil,
               let thumbnail = await services.thumbnails.generateThumbnail(for: fresh),
               var latest = services.library.item(id: seededID) {
                latest.thumbnailFileName = thumbnail
                try? services.library.update(latest)
            }
            services.libraryDidChange()
            try? services.library.save()
        }
    }
}

/// What the image subtitle fixture shows: per track, every cue's time span and text
/// (Fixtures/UITestFixtures/night-roof.pgs.json).
struct ImageSubtitleManifest: Sendable, Equatable {
    struct Cue: Sendable, Equatable {
        var start: TimeInterval
        var end: TimeInterval
        var text: String
    }

    struct Track: Sendable, Equatable {
        /// "pgs" or "vobsub".
        var codec: String
        /// Matroska TrackNumber.
        var trackNumber: Int
        var name: String
        var cues: [Cue]
    }

    var tracks: [Track]

    init(tracks: [Track]) {
        self.tracks = tracks
    }

    /// nil when `data` is not a manifest.
    init?(data: Data) {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let entries = root["tracks"] as? [[String: Any]] else { return nil }
        var tracks: [Track] = []
        for entry in entries {
            guard let codec = entry["codec"] as? String, let number = (entry["trackNumber"] as? NSNumber)?.intValue,
                  let rows = entry["cues"] as? [[String: Any]] else { return nil }
            var cues: [Cue] = []
            for row in rows {
                guard let start = (row["start"] as? NSNumber)?.doubleValue, let end = (row["end"] as? NSNumber)?.doubleValue,
                      let text = row["text"] as? String else { return nil }
                cues.append(Cue(start: start, end: end, text: text))
            }
            tracks.append(Track(codec: codec, trackNumber: number, name: entry["name"] as? String ?? "", cues: cues))
        }
        self.tracks = tracks
    }

    func track(number: Int) -> Track? {
        tracks.first { $0.trackNumber == number }
    }

    /// The text of the cue a decoder delivers as number `cueIndex` of track `trackNumber`,
    /// starting at `start`: the cue at that index when its time fits, else the cue that starts
    /// closest (within a second). nil when the manifest has no such cue.
    func text(trackNumber: Int, cueIndex: Int, start: TimeInterval) -> String? {
        guard let cues = track(number: trackNumber)?.cues, !cues.isEmpty else { return nil }
        if cues.indices.contains(cueIndex), abs(cues[cueIndex].start - start) <= 0.25 { return cues[cueIndex].text }
        guard let nearest = cues.min(by: { abs($0.start - start) < abs($1.start - start) }),
              abs(nearest.start - start) <= 1 else { return nil }
        return nearest.text
    }
}

/// The `-mockOCR` recogniser: no picture is looked at. For the image subtitle fixture it returns
/// the line the manifest lists for the cue; for any other video a numbered placeholder line.
struct MockSubtitleRecognizer: SubtitleTextRecognizing {
    let identifier = "mock-ocr-1"
    /// Seconds spent per picture (`-mockOCRDelay`).
    var delay: TimeInterval = 0
    var manifest: ImageSubtitleManifest?

    static func fromLaunchArguments() -> MockSubtitleRecognizer {
        MockSubtitleRecognizer(delay: UITestSupport.mockOCRDelay, manifest: UITestSupport.imageSubtitleManifest())
    }

    func recognizeText(in image: OCRImage, context: SubtitleOCRPipeline.CueContext) throws -> [RecognizedTextLine] {
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        let known = manifest?.text(trackNumber: context.trackNumber, cueIndex: context.index, start: context.start)
        return SubtitleOCRPipeline.lines(forText: known ?? "Line \(context.index + 1)")
    }
}
#endif
