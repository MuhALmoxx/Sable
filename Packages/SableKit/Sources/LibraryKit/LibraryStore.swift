import Foundation
import SubtitleKit

// OWNER: library agent.

/// On-disk layout under `root` (Application Support/Sable in the app):
///   library.json          — {"version": 1, "items": [MediaItem]}
///   Media/                — imported video files (the default media directory)
///   Subtitles/            — imported subtitle files and translated documents (JSON)
///   Thumbnails/           — JPEG thumbnails
///   Extracted/<itemID>/   — cached embedded-subtitle extractions (JSON SubtitleDocument)
///   Translations/         — TranslationEngine store (checkpoints + completed cache)
///   timing.json           — TimingStore
///
/// The videos can live somewhere else: pass `mediaDirectory` (the iPhone app passes its Documents
/// folder, which the Files app shows as "On My iPhone › Sable"). `root/Media` is then only the
/// *legacy* directory, where earlier versions kept the videos: `mediaURL(for:)` still finds a
/// file there until `migrateLegacyMedia()` has moved it. A custom media directory belongs to the
/// person, not to Sable: files appear, move and disappear there without the library being told,
/// so the app calls `scanMediaDirectory` (off the main actor) and `reconcile(with:)` to follow.
///
/// Not thread-safe: use from one actor (the app uses it on the main actor). Writes are atomic.
/// The static helpers (`transferFile`, `measureStorage`, `scanMediaDirectory`) touch only the file
/// system and may run off the main actor.
public final class LibraryStore {
    public static let currentVersion = 1

    public let root: URL
    /// Where the videos live when that is not `root/Media`; nil in the default configuration.
    public let customMediaDirectory: URL?
    public internal(set) var items: [MediaItem] = []
    /// Set when library.json was damaged at launch (the app shows a one-time banner).
    public private(set) var loadIssue: LibraryLoadIssue?
    /// Video files found in Media/ without a library entry and re-added at launch.
    public private(set) var adoptedOrphanCount = 0

    public var didRecoverFromCorruption: Bool { loadIssue != nil }

    public var libraryFileURL: URL { root.appendingPathComponent("library.json") }
    /// The folder video files are imported into and looked up in.
    public var mediaDirectory: URL { customMediaDirectory ?? legacyMediaDirectory }
    /// `root/Media`: the media directory itself by default; with a custom media directory, the
    /// place earlier versions stored videos in.
    public var legacyMediaDirectory: URL { root.appendingPathComponent("Media", isDirectory: true) }
    public var usesCustomMediaDirectory: Bool { customMediaDirectory != nil }
    public var subtitlesDirectory: URL { root.appendingPathComponent("Subtitles", isDirectory: true) }
    public var thumbnailsDirectory: URL { root.appendingPathComponent("Thumbnails", isDirectory: true) }
    public var extractedDirectory: URL { root.appendingPathComponent("Extracted", isDirectory: true) }
    public var translationsDirectory: URL { root.appendingPathComponent("Translations", isDirectory: true) }
    public var timingFileURL: URL { root.appendingPathComponent("timing.json") }

    let fileManager: FileManager
    let now: () -> Date

    public convenience init(root: URL) throws {
        try self.init(root: root, mediaDirectory: nil, fileManager: .default, now: Date.init)
    }

    /// `now` is injectable for tests (corrupt-file timestamps, addedAt).
    public convenience init(root: URL, fileManager: FileManager, now: @escaping () -> Date) throws {
        try self.init(root: root, mediaDirectory: nil, fileManager: fileManager, now: now)
    }

    /// `mediaDirectory: nil` keeps the videos in `root/Media` and re-adopts files found there
    /// without an entry, exactly as before. With a custom media directory nothing is scanned
    /// here: the caller runs `migrateLegacyMedia()`, then `scanMediaDirectory` + `reconcile`.
    public init(root: URL, mediaDirectory: URL? = nil, fileManager: FileManager = .default,
                now: @escaping () -> Date = Date.init) throws {
        self.root = root
        let legacy = root.appendingPathComponent("Media", isDirectory: true)
        if let mediaDirectory, mediaDirectory.standardizedFileURL.path != legacy.standardizedFileURL.path {
            self.customMediaDirectory = mediaDirectory
        } else {
            self.customMediaDirectory = nil
        }
        self.fileManager = fileManager
        self.now = now
        try createDirectories()
        try load()
        if customMediaDirectory == nil {
            adoptOrphanedMedia()
        } else {
            // Leftovers of imports that were interrupted mid-copy (never a finished file).
            Self.removeInterruptedTransfers(in: self.mediaDirectory, onlyGeneratedNames: true, fileManager: fileManager)
            Self.removeInterruptedTransfers(in: legacyMediaDirectory, onlyGeneratedNames: false, fileManager: fileManager)
        }
    }

    // MARK: Lookup

    public func item(id: UUID) -> MediaItem? { items.first { $0.id == id } }

    /// Where the item's video is. With a custom media directory, a file that has not been moved
    /// out of the legacy directory yet is found there.
    public func mediaURL(for item: MediaItem) -> URL {
        let primary = mediaDirectory.appendingPathComponent(item.fileName)
        guard customMediaDirectory != nil, !fileManager.fileExists(atPath: primary.path) else { return primary }
        let legacy = legacyMediaDirectory.appendingPathComponent(item.fileName)
        return fileManager.fileExists(atPath: legacy.path) ? legacy : primary
    }

    /// True when the item's video file is not where the library expects it.
    public func isMediaMissing(_ item: MediaItem) -> Bool {
        !fileManager.fileExists(atPath: mediaURL(for: item).path)
    }

    public func thumbnailURL(for item: MediaItem) -> URL? {
        item.thumbnailFileName.map { thumbnailsDirectory.appendingPathComponent($0) }
    }

    public func subtitleURL(for ref: ExternalSubtitleRef) -> URL {
        subtitlesDirectory.appendingPathComponent(ref.fileName)
    }

    public func translationURL(for ref: TranslatedSubtitleRef) -> URL {
        subtitlesDirectory.appendingPathComponent(ref.fileName)
    }

    /// Cache folder for embedded-subtitle extractions of one item (not created here).
    public func extractedDirectory(for itemID: UUID) -> URL {
        extractedDirectory.appendingPathComponent(itemID.uuidString, isDirectory: true)
    }

    // MARK: Import

    /// Moves (or copies when `copy` is true) a picked file into Media/, de-duplicating the file
    /// name, and appends a new item. Title defaults to the file name without extension.
    @discardableResult
    public func importVideo(from url: URL, copy: Bool) throws -> MediaItem {
        let sourceName = url.lastPathComponent
        if LibraryFileNaming.kind(ofFileExtension: url.pathExtension) == .subtitle {
            throw LibraryError.unsupportedFileType(sourceName)
        }
        let transferred = try Self.transferFile(from: url, toDirectory: mediaDirectory, copy: copy)
        return try registerImportedVideo(transferred, originalFileName: sourceName)
    }

    /// Second half of an import whose file was already placed in the media directory by
    /// `transferFile` (typically off the main actor). Appends and saves the item; on a failed save
    /// the file is deleted again so nothing is left orphaned. A file name that already has an
    /// entry returns that entry, so an import and a rescan can never make two entries for one file.
    @discardableResult
    public func registerImportedVideo(_ file: TransferredFile, originalFileName: String? = nil) throws -> MediaItem {
        if let existing = items.first(where: { $0.fileName == file.fileName }) { return existing }
        let item = MediaItem(
            title: LibraryFileNaming.title(fromFileName: originalFileName ?? file.fileName),
            fileName: file.fileName,
            fileSize: file.fileSize,
            addedAt: now()
        )
        items.append(item)
        do {
            try save()
        } catch {
            items.removeAll { $0.id == item.id }
            try? fileManager.removeItem(at: mediaDirectory.appendingPathComponent(file.fileName))
            throw error
        }
        return item
    }

    /// Adds an entry for a video that already sits in the media directory (opened in place from
    /// the Files app, say) at `relativePath` ("Show/Ep 01.mkv"). Returns the existing entry when
    /// there is one. The file is never copied, moved or deleted, also not when saving fails.
    /// `addedAt` is the time of the call, as for a file a rescan finds (`reconcile(with:)`).
    @discardableResult
    public func registerExistingVideo(relativePath: String) throws -> MediaItem {
        if let existing = items.first(where: { $0.fileName == relativePath }) { return existing }
        let name = (relativePath as NSString).lastPathComponent
        let path = mediaDirectory.appendingPathComponent(relativePath).path
        guard let attributes = try? fileManager.attributesOfItem(atPath: path),
              Self.fileType(of: attributes) == .typeRegular else {
            throw LibraryError.fileNotFound(name)
        }
        let item = MediaItem(
            title: LibraryFileNaming.title(fromFileName: name),
            fileName: relativePath,
            fileSize: Self.fileSize(of: attributes),
            addedAt: now()
        )
        items.append(item)
        do {
            try save()
        } catch {
            items.removeAll { $0.id == item.id }
            throw error
        }
        return item
    }

    /// Result of placing a file into a library folder.
    public struct TransferredFile: Equatable, Sendable {
        public let fileName: String
        public let fileSize: Int64
        public init(fileName: String, fileSize: Int64) { self.fileName = fileName; self.fileSize = fileSize }
    }

    /// Moves (or copies) `source` into `directory` under a unique, sanitized name. The data is
    /// first written to a hidden ".partial-…" file and renamed when complete, so an interrupted
    /// import never leaves a truncated file with a real name. A failed move falls back to a copy.
    /// `reservedNames` are treated as taken although no file has them (the names of library
    /// entries whose file is gone, so another video does not land on such an entry).
    public static func transferFile(from source: URL, toDirectory directory: URL, copy: Bool,
                                    preferredName: String? = nil,
                                    reservedNames: Set<String> = []) throws -> TransferredFile {
        let fm = FileManager.default
        let sourceName = source.lastPathComponent
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: source.path, isDirectory: &isDirectory) else {
            throw LibraryError.fileNotFound(sourceName)
        }
        if isDirectory.boolValue { throw LibraryError.unsupportedFileType(sourceName) }
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw mapCopyError(error)
        }

        let desired = LibraryFileNaming.sanitizedFileName(preferredName ?? sourceName,
                                                          fallbackExtension: source.pathExtension)
        let ext = (desired as NSString).pathExtension
        let partial = directory.appendingPathComponent(".partial-\(UUID().uuidString)" + (ext.isEmpty ? "" : ".\(ext)"))

        do {
            if copy {
                try fm.copyItem(at: source, to: partial)
            } else {
                do {
                    try fm.moveItem(at: source, to: partial)
                } catch {
                    if LibraryError.isOutOfSpace(error) { throw error }
                    try fm.copyItem(at: source, to: partial)
                    try? fm.removeItem(at: source)
                }
            }
        } catch {
            try? fm.removeItem(at: partial)
            throw mapCopyError(error)
        }

        var finalName = ""
        var attempts = 0
        while true {
            finalName = LibraryFileNaming.uniqueFileName(desired) { name in
                reservedNames.contains(name) || fm.fileExists(atPath: directory.appendingPathComponent(name).path)
            }
            do {
                try fm.moveItem(at: partial, to: directory.appendingPathComponent(finalName))
                break
            } catch {
                attempts += 1
                // Another import took the name between the check and the rename: try the next one.
                if attempts < 5, fm.fileExists(atPath: directory.appendingPathComponent(finalName).path) { continue }
                try? fm.removeItem(at: partial)
                throw mapCopyError(error)
            }
        }

        let finalURL = directory.appendingPathComponent(finalName)
        let size = (try? fm.attributesOfItem(atPath: finalURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        return TransferredFile(fileName: finalName, fileSize: size)
    }

    private static func mapCopyError(_ error: Error) -> LibraryError {
        if let libraryError = error as? LibraryError { return libraryError }
        if LibraryError.isOutOfSpace(error) { return .outOfSpace }
        return .copyFailed(error.localizedDescription)
    }

    // MARK: Subtitles

    /// Copies a subtitle file into Subtitles/ and attaches it to the item. Validates by parsing
    /// (while the parser is unavailable, by extension). The language is guessed from the file
    /// name ("movie.ar.srt"), falling back to the language the parser reports.
    @discardableResult
    public func attachSubtitle(from url: URL, to itemID: UUID, copy: Bool) throws -> ExternalSubtitleRef {
        try attachSubtitle(from: url, to: itemID, copy: copy, sidecarPath: nil)
    }

    /// `sidecarPath` marks a file the library attached by itself (see `attachSidecar`).
    func attachSubtitle(from url: URL, to itemID: UUID, copy: Bool, sidecarPath: String?) throws -> ExternalSubtitleRef {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { throw LibraryError.itemNotFound }
        let sourceName = url.lastPathComponent
        if let size = (try? fileManager.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value,
           size > Self.maxSubtitleFileSize {
            throw LibraryError.unsupportedSubtitleType(sourceName)
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            if !fileManager.fileExists(atPath: url.path) { throw LibraryError.fileNotFound(sourceName) }
            throw LibraryError.copyFailed(error.localizedDescription)
        }
        let validated = try Self.validateSubtitle(data: data, fileName: sourceName)

        // Store with a real subtitle extension even if the source had none (e.g. sniffed .txt).
        var storedName = sourceName
        let ext = (sourceName as NSString).pathExtension.lowercased()
        if SubtitleFormat.fromFileExtension(ext) == nil, let canonical = Self.canonicalExtension(validated.format) {
            storedName = (sourceName as NSString).deletingPathExtension + ".\(canonical)"
        }
        let transferred = try Self.transferFile(from: url, toDirectory: subtitlesDirectory, copy: copy,
                                                preferredName: storedName)
        let displayBase = (sourceName as NSString).deletingPathExtension
        let ref = ExternalSubtitleRef(
            id: "ext:\(UUID().uuidString)",
            fileName: transferred.fileName,
            displayName: displayBase.isEmpty ? sourceName : displayBase,
            language: LibraryFileNaming.guessLanguage(fromFileName: sourceName) ?? validated.language,
            format: validated.format,
            addedAt: now(),
            sidecarPath: sidecarPath
        )
        items[index].externalSubtitles.append(ref)
        do {
            try save()
        } catch {
            items[index].externalSubtitles.removeAll { $0.id == ref.id }
            try? fileManager.removeItem(at: subtitlesDirectory.appendingPathComponent(transferred.fileName))
            throw error
        }
        return ref
    }

    /// Detaches an imported subtitle file and deletes it.
    public func removeSubtitle(id: String, from itemID: UUID) throws {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { throw LibraryError.itemNotFound }
        guard let ref = items[index].externalSubtitles.first(where: { $0.id == id }) else { return }
        items[index].externalSubtitles.removeAll { $0.id == id }
        if items[index].playback.subtitleTrackID == id { items[index].playback.subtitleTrackID = nil }
        try save()
        deleteOwnedFile(named: ref.fileName, in: subtitlesDirectory)
    }

    /// Subtitle files are text; anything larger than this is not one.
    public static let maxSubtitleFileSize: Int64 = 64 * 1024 * 1024

    public struct ValidatedSubtitle: Equatable, Sendable {
        public let format: SubtitleFormat
        public let language: LanguageCode?
        public let cueCount: Int?
    }

    /// Parses `data` to make sure it is a usable subtitle file. When `SubtitleParser` is not
    /// implemented yet, accepts SRT/WebVTT/ASS/SSA by extension.
    public static func validateSubtitle(data: Data, fileName: String) throws -> ValidatedSubtitle {
        let ext = (fileName as NSString).pathExtension.lowercased()
        let extensionFormat = SubtitleFormat.fromFileExtension(ext)
        if data.isEmpty { throw LibraryError.invalidSubtitle(SubtitleError.empty.errorDescription ?? "empty file") }
        do {
            let document = try SubtitleParser.parse(data: data, fileExtension: ext.isEmpty ? nil : ext)
            var format = document.format
            if format == .unknown, let extensionFormat { format = extensionFormat }
            return ValidatedSubtitle(format: format, language: document.language, cueCount: document.cues.count)
        } catch SubtitleError.notImplemented {
            guard let extensionFormat else { throw LibraryError.unsupportedSubtitleType(fileName) }
            return ValidatedSubtitle(format: extensionFormat, language: nil, cueCount: nil)
        } catch let error as SubtitleError {
            // Not a subtitle extension and not recognisable content: wrong kind of file.
            if extensionFormat == nil { throw LibraryError.unsupportedSubtitleType(fileName) }
            throw LibraryError.invalidSubtitle(error.errorDescription ?? "\(error)")
        } catch {
            if extensionFormat == nil { throw LibraryError.unsupportedSubtitleType(fileName) }
            throw LibraryError.invalidSubtitle(error.localizedDescription)
        }
    }

    private static func canonicalExtension(_ format: SubtitleFormat) -> String? {
        switch format {
        case .srt: return "srt"
        case .webvtt: return "vtt"
        case .ass: return "ass"
        case .ssa: return "ssa"
        case .tx3g, .unknown: return nil
        }
    }

    // MARK: Translations

    /// Stores a translated document (JSON) and attaches/replaces the ref on the item.
    /// The target language is `document.language` (Arabic when the document does not say).
    @discardableResult
    public func saveTranslation(_ document: SubtitleDocument, sourceTrackID: String, providerID: String,
                                modelID: String?, to itemID: UUID) throws -> TranslatedSubtitleRef {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { throw LibraryError.itemNotFound }
        let target = document.language ?? .arabic
        let id = SubtitleTrackDescriptor.translatedID(target: target, sourceTrackID: sourceTrackID)
        let fileName = "\(itemID.uuidString).\(LibraryFileNaming.safeComponent(id)).json"
        let url = subtitlesDirectory.appendingPathComponent(fileName)

        var stored = document
        stored.language = target
        let data: Data
        do {
            data = try Self.encoder().encode(stored)
        } catch {
            throw LibraryError.io(error.localizedDescription)
        }
        try write(data, to: url)

        let ref = TranslatedSubtitleRef(id: id, sourceTrackID: sourceTrackID, language: target, providerID: providerID,
                                        modelID: modelID, fileName: fileName, createdAt: now())
        let previous = items[index].translatedSubtitles
        if let existing = previous.firstIndex(where: { $0.id == id }) {
            let oldFile = previous[existing].fileName
            items[index].translatedSubtitles[existing] = ref
            if oldFile != fileName { deleteOwnedFile(named: oldFile, in: subtitlesDirectory) }
        } else {
            items[index].translatedSubtitles.append(ref)
        }
        do {
            try save()
        } catch {
            items[index].translatedSubtitles = previous
            throw error
        }
        return ref
    }

    public func loadTranslation(_ ref: TranslatedSubtitleRef) throws -> SubtitleDocument {
        let url = translationURL(for: ref)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw LibraryError.fileNotFound(ref.fileName)
        }
        do {
            return try JSONDecoder().decode(SubtitleDocument.self, from: data)
        } catch {
            throw LibraryError.invalidSubtitle("the saved translation is damaged (\(error.localizedDescription))")
        }
    }

    /// Deletes a translated track (its JSON document and the ref).
    public func removeTranslation(id: String, from itemID: UUID) throws {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { throw LibraryError.itemNotFound }
        guard let ref = items[index].translatedSubtitles.first(where: { $0.id == id }) else { return }
        items[index].translatedSubtitles.removeAll { $0.id == id }
        if items[index].playback.subtitleTrackID == id { items[index].playback.subtitleTrackID = nil }
        try save()
        deleteOwnedFile(named: ref.fileName, in: subtitlesDirectory)
    }

    // MARK: Updates

    /// Replaces the stored item with the same id and saves.
    public func update(_ item: MediaItem) throws {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { throw LibraryError.itemNotFound }
        let previous = items[index]
        items[index] = item
        do {
            try save()
        } catch {
            items[index] = previous
            throw error
        }
    }

    /// Mutates the item's playback memory and saves. `markPlayed` also stamps `lastPlayedAt`
    /// (used by the "Recently played" sort).
    public func updatePlayback(itemID: UUID, markPlayed: Bool = true, _ mutate: (inout PlaybackMemory) -> Void) throws {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { throw LibraryError.itemNotFound }
        let previous = items[index]
        mutate(&items[index].playback)
        if markPlayed { items[index].lastPlayedAt = now() }
        if items[index] == previous { return }
        do {
            try save()
        } catch {
            items[index] = previous
            throw error
        }
    }

    /// "Mark as unwatched": clears position, completion and the last-played date.
    public func markUnwatched(itemID: UUID) throws {
        guard var item = item(id: itemID) else { throw LibraryError.itemNotFound }
        item.playback.position = 0
        item.playback.completed = false
        item.lastPlayedAt = nil
        try update(item)
    }

    /// Renames the item's title (the file on disk keeps its name). Empty titles are rejected.
    public func rename(itemID: UUID, to title: String) throws {
        guard var item = item(id: itemID) else { throw LibraryError.itemNotFound }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != item.title else { return }
        item.title = trimmed
        try update(item)
    }

    /// Removes the item, its media file, thumbnail, subtitles, translations and extractions.
    /// Timing is removed by the app (`TimingStore.removeAll(videoID:)`). Only a file (or a link)
    /// inside the media folder is ever deleted: an entry whose name is damaged, or is now the
    /// name of a folder, leaves the file system alone. The same holds for the names it records
    /// for its subtitle, translation and thumbnail files (`deleteOwnedFile`).
    public func remove(itemID: UUID) throws {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { throw LibraryError.itemNotFound }
        let item = items[index]
        items.remove(at: index)
        do {
            try save()
        } catch {
            items.insert(item, at: index)
            throw error
        }
        // Only ever one file inside the media folder: a damaged name ("", "..", a folder's
        // name) must not take the folder, or something outside it, along.
        if Self.isPlainRelativePath(item.fileName) {
            let url = mediaURL(for: item)
            if let attributes = try? fileManager.attributesOfItem(atPath: url.path),
               let type = Self.fileType(of: attributes), type == .typeRegular || type == .typeSymbolicLink {
                try? fileManager.removeItem(at: url)
            }
        }
        deleteOwnedFiles(of: item)
    }

    /// A relative path that stays inside the folder it is appended to.
    static func isPlainRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        return !path.split(separator: "/", omittingEmptySubsequences: false)
            .contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    /// Deletes what the library itself made for an item: thumbnails, attached subtitle copies,
    /// translations and extractions. Never touches the video file. `thumbnailNames`: see
    /// `deleteThumbnails(of:named:)`.
    func deleteOwnedFiles(of item: MediaItem, thumbnailNames: [String]? = nil) {
        deleteThumbnails(of: item, named: thumbnailNames)
        for ref in item.externalSubtitles { deleteOwnedFile(named: ref.fileName, in: subtitlesDirectory) }
        for ref in item.translatedSubtitles { deleteOwnedFile(named: ref.fileName, in: subtitlesDirectory) }
        try? fileManager.removeItem(at: extractedDirectory(for: item.id))
    }

    /// Deletes one file the library made in `directory` (Subtitles/ or Thumbnails/) under a name
    /// an entry records. Such a name can be damaged like the entry's own: only the plain name of
    /// a file (or a link) right inside `directory` is deleted, never a folder ("" and "." are
    /// `directory` itself) and nothing outside it ("..", a path).
    func deleteOwnedFile(named name: String, in directory: URL) {
        guard !name.contains("/"), Self.isPlainRelativePath(name) else { return }
        let url = directory.appendingPathComponent(name)
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let type = Self.fileType(of: attributes), type == .typeRegular || type == .typeSymbolicLink else { return }
        try? fileManager.removeItem(at: url)
    }

    /// `known`: the item's files in Thumbnails/ when the caller has already listed the folder
    /// (`thumbnailNamesByItemID`); nil lists it here.
    func deleteThumbnails(of item: MediaItem, named known: [String]? = nil) {
        if let recorded = item.thumbnailFileName { deleteOwnedFile(named: recorded, in: thumbnailsDirectory) }
        // Thumbnails written under the item's id but not (yet) recorded on the item.
        let names = known ?? ((try? fileManager.contentsOfDirectory(atPath: thumbnailsDirectory.path)) ?? [])
            .filter { $0.hasPrefix(item.id.uuidString) }
        for name in names { try? fileManager.removeItem(at: thumbnailsDirectory.appendingPathComponent(name)) }
    }

    /// One listing of Thumbnails/, grouped by the item id each name starts with.
    func thumbnailNamesByItemID() -> [String: [String]] {
        var byID: [String: [String]] = [:]
        for name in (try? fileManager.contentsOfDirectory(atPath: thumbnailsDirectory.path)) ?? [] {
            byID[String(name.prefix(36)), default: []].append(name)
        }
        return byID
    }

    // MARK: Caches

    /// Deletes every thumbnail and clears the references (the app regenerates them on demand).
    public func clearThumbnails() throws {
        try removeContents(of: thumbnailsDirectory)
        var changed = false
        for index in items.indices where items[index].thumbnailFileName != nil {
            items[index].thumbnailFileName = nil
            changed = true
        }
        if changed { try save() }
    }

    /// Deletes every cached embedded-subtitle extraction (re-extracted on next use).
    public func clearExtractionCache() throws {
        try removeContents(of: extractedDirectory)
    }

    private func removeContents(of directory: URL) throws {
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names {
            do {
                try fileManager.removeItem(at: directory.appendingPathComponent(name))
            } catch {
                throw LibraryError.io(error.localizedDescription)
            }
        }
    }

    /// Bytes used per area of the library.
    public struct StorageUsage: Equatable, Sendable {
        public var media: Int64 = 0
        public var subtitles: Int64 = 0
        public var thumbnails: Int64 = 0
        public var extracted: Int64 = 0
        public var translations: Int64 = 0
        public var other: Int64 = 0
        public init() {}
        public var caches: Int64 { thumbnails + extracted }
        public var total: Int64 { media + subtitles + thumbnails + extracted + translations + other }
    }

    public func storageUsage() -> StorageUsage { Self.measureStorage(root: root, mediaDirectory: customMediaDirectory) }

    /// Like `measureStorage(root:)`, and the video files in a custom media directory count as
    /// `media` too (other files the person keeps in that folder are not Sable's and are left out).
    /// File-system walk; safe to call off the main actor.
    public static func measureStorage(root: URL, mediaDirectory: URL?) -> StorageUsage {
        var usage = measureStorage(root: root)
        guard let mediaDirectory else { return usage }
        let legacy = root.appendingPathComponent("Media", isDirectory: true)
        guard mediaDirectory.standardizedFileURL.path != legacy.standardizedFileURL.path else { return usage }
        let snapshot = scanMediaDirectory(mediaDirectory, now: Date(), minimumAge: 0)
        usage.media += snapshot.videos.reduce(Int64(0)) { $0 + $1.size }
        return usage
    }

    /// File-system walk; safe to call off the main actor.
    public static func measureStorage(root: URL) -> StorageUsage {
        var usage = StorageUsage()
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return usage }
        for name in names {
            let url = root.appendingPathComponent(name)
            let size = allocatedSize(of: url)
            switch name {
            case "Media": usage.media += size
            case "Subtitles": usage.subtitles += size
            case "Thumbnails": usage.thumbnails += size
            case "Extracted": usage.extracted += size
            case "Translations": usage.translations += size
            default: usage.other += size
            }
        }
        return usage
    }

    private static func allocatedSize(of url: URL) -> Int64 {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return 0 }
        if !isDirectory.boolValue {
            return (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        }
        var total: Int64 = 0
        guard let enumerator = fm.enumerator(atPath: url.path) else { return 0 }
        while let relative = enumerator.nextObject() as? String {
            let path = url.appendingPathComponent(relative).path
            guard let attributes = try? fm.attributesOfItem(atPath: path), isRegularFile(attributes) else { continue }
            total += (attributes[.size] as? NSNumber)?.int64Value ?? 0
        }
        return total
    }

    private static func isRegularFile(_ attributes: [FileAttributeKey: Any]) -> Bool {
        fileType(of: attributes) == .typeRegular
    }

    /// The item's own type (a symbolic link is reported as a link, not as what it points to).
    static func fileType(of attributes: [FileAttributeKey: Any]) -> FileAttributeType? {
        if let type = attributes[.type] as? FileAttributeType { return type }
        if let raw = attributes[.type] as? String { return FileAttributeType(rawValue: raw) }
        return nil
    }

    static func fileSize(of attributes: [FileAttributeKey: Any]) -> Int64 {
        (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }

    // MARK: Persistence

    private struct LibraryFile: Codable {
        var version: Int
        var items: [MediaItem]
    }

    /// Decodes each item on its own so one damaged entry does not take the whole library down.
    private struct LossyLibraryFile: Decodable {
        var version: Int
        var items: [MediaItem]
        var droppedCount: Int

        private enum CodingKeys: String, CodingKey { case version, items }
        /// Consumes one array element of any shape without reading it.
        private struct Skip: Decodable { init(from decoder: Decoder) throws {} }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            version = try container.decode(Int.self, forKey: .version)
            var list = try container.nestedUnkeyedContainer(forKey: .items)
            var decoded: [MediaItem] = []
            var dropped = 0
            while !list.isAtEnd {
                if let item = try? list.decode(MediaItem.self) {
                    decoded.append(item)
                } else {
                    _ = try? list.decode(Skip.self)
                    dropped += 1
                }
            }
            items = decoded
            droppedCount = dropped
        }
    }

    public func save() throws {
        let data: Data
        do {
            data = try Self.encoder().encode(LibraryFile(version: Self.currentVersion, items: items))
        } catch {
            throw LibraryError.io(error.localizedDescription)
        }
        try write(data, to: libraryFileURL)
    }

    func write(_ data: Data, to url: URL) throws {
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            if LibraryError.isOutOfSpace(error) { throw LibraryError.outOfSpace }
            throw LibraryError.io(error.localizedDescription)
        }
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private func createDirectories() throws {
        for directory in [root, mediaDirectory, subtitlesDirectory, thumbnailsDirectory, extractedDirectory, translationsDirectory] {
            do {
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            } catch {
                throw LibraryError.io(error.localizedDescription)
            }
        }
        #if canImport(Darwin)
        // Caches can be rebuilt: keep them out of device backups.
        for var directory in [thumbnailsDirectory, extractedDirectory] {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? directory.setResourceValues(values)
        }
        #endif
    }

    private func load() throws {
        let url = libraryFileURL
        guard fileManager.fileExists(atPath: url.path) else { items = []; return }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            // Unreadable (not undecodable): never overwrite it with an empty library.
            throw LibraryError.io(error.localizedDescription)
        }
        let decoder = JSONDecoder()
        if let file = try? decoder.decode(LossyLibraryFile.self, from: data) {
            items = file.items
            if file.droppedCount > 0 {
                let backup = try backupCorruptFile(move: false)
                loadIssue = .itemsDropped(count: file.droppedCount, backupFileName: backup)
                try save()
            }
            return
        }
        // Pre-release layout: a bare array of items.
        if let legacy = try? decoder.decode([MediaItem].self, from: data) {
            items = legacy
            try save()
            return
        }
        let backup = try backupCorruptFile(move: true)
        loadIssue = .corruptFileReplaced(backupFileName: backup)
        items = []
        try save()
    }

    /// Moves (or copies) library.json aside to "library.corrupt-<timestamp>.json".
    private func backupCorruptFile(move: Bool) throws -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: now())
        let name = LibraryFileNaming.uniqueFileName("library.corrupt-\(stamp).json") { candidate in
            fileManager.fileExists(atPath: root.appendingPathComponent(candidate).path)
        }
        let destination = root.appendingPathComponent(name)
        do {
            if move {
                try fileManager.moveItem(at: libraryFileURL, to: destination)
            } else {
                try fileManager.copyItem(at: libraryFileURL, to: destination)
            }
        } catch {
            throw LibraryError.io(error.localizedDescription)
        }
        return name
    }

    /// Re-adds files that sit in `root/Media` without an entry (after a damaged library file, or
    /// an import interrupted between copying and saving). Leftover ".partial-" files are deleted.
    /// Default configuration only; the same scan + reconcile code a custom media directory uses,
    /// restricted to what this always did: top level only, any file type, links to files count,
    /// and nothing is pruned, relinked or resized.
    private func adoptOrphanedMedia() {
        Self.removeInterruptedTransfers(in: mediaDirectory, onlyGeneratedNames: false, fileManager: fileManager)
        let snapshot = Self.scanMediaDirectory(mediaDirectory, now: now(), minimumAge: 0, options: .flatAnyFile,
                                               fileManager: fileManager)
        let result = reconcile(with: snapshot, policy: .adoptOnly, protectedIDs: [])
        adoptedOrphanCount = result.added.count
    }

    /// Deletes ".partial-…" files `transferFile` left at the top level of `directory` when an
    /// import was interrupted. In a folder the person also uses, only names `transferFile`
    /// generates (".partial-<UUID>…") are touched.
    static func removeInterruptedTransfers(in directory: URL, onlyGeneratedNames: Bool, fileManager: FileManager) {
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return }
        let prefix = ".partial-"
        for name in names where name.hasPrefix(prefix) {
            if onlyGeneratedNames, UUID(uuidString: String(name.dropFirst(prefix.count).prefix(36))) == nil { continue }
            try? fileManager.removeItem(at: directory.appendingPathComponent(name))
        }
    }
}
