import SwiftUI
import LibraryKit
import SubtitleKit
import TranslationKit

// OWNER: library agent (app shell). Other agents: do not edit — ask the integrator for changes.

/// Dependency container injected through the SwiftUI environment.
@Observable
@MainActor
final class AppServices {
    let library: LibraryStore
    let timing: TimingStore
    let settings: AppSettings
    let keychain: KeychainStore
    let probe: MediaProbeService
    let thumbnails: ThumbnailService
    let subtitles: SubtitleRepository
    let translation: TranslationService
    /// Video import queue (Files picker, "Open in Sable") and lazy thumbnail/duration repair.
    let imports: ImportCoordinator
    /// The Sable folder in Files (Documents): migration, rescans, sidecar subtitles.
    /// Declared by the integrator (docs/FILES-AND-BATCH.md, Part 1) — keep this declaration.
    let filesFolder: FilesFolderService
    /// Batch subtitle translation queue (docs/FILES-AND-BATCH.md, Part 2) — keep this declaration.
    let batch: BatchTranslationCoordinator

    /// Bumped whenever library contents change so list views refresh.
    var libraryRevision = 0
    /// Item currently open in the full-screen player (nil = library).
    var playingItemID: UUID?
    /// User-visible error banner.
    var banner: String?
    /// Subtitle files opened from another app while several videos could own them; the root view
    /// asks which video to attach the first one to.
    var pendingSubtitleFiles: [URL] = []

    /// `root` holds Sable's own data (library file, thumbnails, subtitles, translations).
    /// `mediaDirectory` is where the videos live: the app passes its Documents folder, which the
    /// Files app shows as "On My iPhone › Sable"; nil keeps them in `root/Media` (tests).
    init(root: URL, mediaDirectory: URL? = nil) throws {
        library = try LibraryStore(root: root, mediaDirectory: mediaDirectory)
        timing = TimingStore(fileURL: library.timingFileURL)
        settings = AppSettings()
        keychain = KeychainStore(service: "com.murisixz.sable")
        probe = MediaProbeService()
        thumbnails = ThumbnailService(library: library)
        subtitles = SubtitleRepository(library: library, probe: probe)
        translation = TranslationService(library: library, settings: settings, keychain: keychain)
        imports = ImportCoordinator()
        filesFolder = FilesFolderService()
        batch = BatchTranslationCoordinator(storeURL: library.root.appendingPathComponent("batch.json"))

        if let issue = library.loadIssue {
            banner = issue.message
        } else if library.adoptedOrphanCount > 0 {
            let count = library.adoptedOrphanCount
            banner = count == 1
                ? "Recovered 1 video from an interrupted import."
                : "Recovered \(count) videos from an interrupted import."
        }
    }

    static var defaultRoot: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Sable", isDirectory: true)
    }

    /// The app's Documents folder: the Sable folder in the Files app, where every video is kept.
    static var defaultMediaDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static func bootstrap() -> AppServices {
        #if DEBUG
        UITestSupport.prepareFileSystemIfNeeded(root: defaultRoot)
        #endif
        do {
            let services = try AppServices(root: defaultRoot, mediaDirectory: defaultMediaDirectory)
            #if DEBUG
            UITestSupport.configure(services)
            #endif
            // Moves videos of earlier versions into the folder, scans it and starts watching it.
            services.filesFolder.start(services: services)
            return services
        } catch {
            // Fall back to a temporary library so the app still launches and can report the problem.
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent("Sable-fallback", isDirectory: true)
            try? FileManager.default.removeItem(at: temp)
            // swiftlint:disable:next force_try
            let services = try! AppServices(root: temp)
            services.banner = "Your library could not be opened (\(error.localizedDescription)). Using a temporary library."
            return services
        }
    }

    func libraryDidChange() { libraryRevision &+= 1 }

    // MARK: Library actions

    /// Removes an item with all its files and its subtitle timing. The video file is deleted
    /// from the Sable folder in Files too.
    func removeItem(id: UUID) throws {
        try library.remove(itemID: id)
        timing.removeAll(videoID: id)
        subtitles.forget(itemID: id)
        filesFolder.itemWasRemoved(id, services: self)
        if playingItemID == id { playingItemID = nil }
        libraryDidChange()
    }

    /// Queues videos for import into the Sable folder (move when the file is a private copy, copy
    /// otherwise; a file that is already in the folder is used where it is).
    func importVideos(_ urls: [URL]) {
        imports.importVideos(urls, services: self)
    }

    /// Attaches subtitle files to a video and reports the outcome in the banner.
    /// Returns the refs that were added.
    @discardableResult
    func attachSubtitles(_ urls: [URL], to itemID: UUID) -> [ExternalSubtitleRef] {
        guard let item = library.item(id: itemID) else {
            banner = LibraryError.itemNotFound.localizedDescription
            return []
        }
        var added: [ExternalSubtitleRef] = []
        var failures: [String] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let ref = try library.attachSubtitle(from: url, to: itemID, copy: !ImportPaths.isPrivateCopy(url))
                added.append(ref)
            } catch {
                failures.append(error.localizedDescription)
                ImportPaths.discardInboxCopy(url)
            }
        }
        if !added.isEmpty { libraryDidChange() }

        if let failure = failures.first, added.isEmpty {
            banner = failures.count == 1 ? failure : "\(failures.count) subtitle files could not be added. \(failure)"
        } else if added.count == 1, let ref = added.first {
            let language = ref.language.map { " (\($0.displayName))" } ?? ""
            let suffix = failures.isEmpty ? "" : " \(failures.count) other file(s) could not be added."
            banner = "Added “\(ref.displayName)”\(language) to \(item.title). Pick it from the subtitles menu while playing.\(suffix)"
        } else if !added.isEmpty {
            let suffix = failures.isEmpty ? "" : " \(failures.count) other file(s) could not be added."
            banner = "Added \(added.count) subtitle files to \(item.title).\(suffix)"
        }
        return added
    }

    // MARK: Files opened from other apps

    /// Entry point for `.onOpenURL`: videos are imported, subtitle files are attached to the
    /// playing video, the only video, or a video the person picks. A video tapped inside the
    /// Sable folder in Files is already in the library's folder: it is played where it is.
    func handleOpenedURL(_ url: URL) {
        guard url.isFileURL else { return }
        switch LibraryFileNaming.kind(ofFileExtension: url.pathExtension) {
        case .subtitle:
            handleOpenedSubtitle(url)
        case .video, .unknown:
            if let relativePath = ImportPaths.relativePath(of: url, inMediaDirectory: library.mediaDirectory) {
                openVideoInPlace(url, relativePath: relativePath)
            } else {
                importVideos([url])
            }
        }
    }

    /// Nothing is copied: the folder is rescanned so the file has an entry, then that entry plays.
    private func openVideoInPlace(_ url: URL, relativePath: String) {
        Task {
            await self.filesFolder.rescan(services: self, reason: .openedInPlace)
            var entry = self.library.items.first { $0.fileName == relativePath }
            if entry == nil, ImportPaths.isImportableVideo(url) {
                // The scan left it out (still settling after a copy, or an unusual extension).
                entry = try? self.library.registerExistingVideo(relativePath: relativePath)
                if entry != nil { self.libraryDidChange() }
            }
            guard let opened = entry, !self.library.isMediaMissing(opened) else {
                self.banner = "“\(url.lastPathComponent)” could not be opened as a video."
                return
            }
            self.playingItemID = opened.id
        }
    }

    private func handleOpenedSubtitle(_ url: URL) {
        if let playing = playingItemID, library.item(id: playing) != nil {
            attachSubtitles([url], to: playing)
        } else if library.items.isEmpty {
            banner = "Import the video first, then open the subtitle file again."
            ImportPaths.discardInboxCopy(url)
        } else if library.items.count == 1, let only = library.items.first {
            attachSubtitles([url], to: only.id)
        } else {
            pendingSubtitleFiles.append(url)
        }
    }

    /// Attaches a pending subtitle file to `itemID`.
    func attachPendingSubtitle(_ url: URL, to itemID: UUID) {
        guard let index = pendingSubtitleFiles.firstIndex(of: url) else { return }
        pendingSubtitleFiles.remove(at: index)
        attachSubtitles([url], to: itemID)
    }

    /// Drops a pending subtitle file (the person cancelled). No-op if it is no longer pending.
    func cancelPendingSubtitle(_ url: URL) {
        guard let index = pendingSubtitleFiles.firstIndex(of: url) else { return }
        pendingSubtitleFiles.remove(at: index)
        ImportPaths.discardInboxCopy(url)
    }
}
