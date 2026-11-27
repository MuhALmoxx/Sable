import Foundation
import Observation
import UIKit
import LibraryKit

// OWNER: library agent (docs/FILES-AND-BATCH.md, Part 1).

/// The Sable folder in the Files app ("On My iPhone › Sable"). The app's Documents folder is the
/// library's media directory, and it belongs to the person: videos appear, are renamed, moved
/// into sub-folders and deleted there without Sable being told. This service keeps the library
/// in step with the folder:
/// - at launch it moves videos of earlier versions into the folder and starts watching it;
/// - a rescan (launch, app became active, pull-to-refresh, the folder changed, a file was opened
///   in place) lists the folder off the main actor and lets `LibraryStore.reconcile` add, relink,
///   drop or mark entries; subtitle files next to a video are attached to it once;
/// - an empty folder gets a short "About this folder.txt", because the Files app only lists an
///   app's folder when it has content.
/// The rules themselves live in LibraryKit, where they are tested on Linux.
@Observable
@MainActor
final class FilesFolderService {
    /// Why a rescan was asked for.
    enum RescanReason: String, Equatable, Sendable {
        case launch, becameActive, manual, folderChanged, openedInPlace
    }

    /// Entries whose video is gone from the folder but which are kept (played, or with subtitles
    /// or translations). The library shows them dimmed with a "Missing" tag.
    private(set) var missingItemIDs: Set<UUID> = []
    /// True while a rescan is running or waiting for imports to finish.
    private(set) var isScanning = false

    static let aboutFileName = "About this folder.txt"
    /// Plain ASCII on purpose: it is read in the Files app's preview.
    static let aboutText = """
    This is Sable's video folder.

    Put video files here, in sub-folders if you like. Subtitle files with the same name are picked up too, for example Episode 01.mkv with Episode 01.en.srt.

    The videos appear in Sable when you open it. Deleting a video here removes it from Sable.

    """
    /// Shown when the Files app could not be opened at the folder.
    static let folderLocationMessage = "Open the Files app and go to Browse › On My iPhone › Sable."
    private static let ledgerFileName = "sidecars.json"
    /// Longest a rescan waits for running imports before it scans anyway.
    private static let importWaitLimit: TimeInterval = 30

    /// A file modified less than this many seconds ago is probably still being copied; it is left
    /// for a later pass.
    @ObservationIgnored var minimumFileAge: TimeInterval = 3
    /// Fill in durations and thumbnails of added and changed videos. Unit tests that use
    /// placeholder files turn this off.
    @ObservationIgnored var repairsMetadata = true

    @ObservationIgnored private var didStart = false
    @ObservationIgnored private var migratedThisLaunch = false
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var followUpReason: RescanReason?
    /// `rescan(reason: .openedInPlace)` calls that have not returned yet. While there is one, no
    /// pass waits for imports and no "Added…" message is shown: the tapped video should start.
    @ObservationIgnored private var inPlaceOpensWaiting = 0
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    @ObservationIgnored private var pendingTask: Task<Void, Never>?
    @ObservationIgnored private var monitor: DispatchSourceFileSystemObject?
    @ObservationIgnored private var ledger = SidecarLedger()
    @ObservationIgnored private var ledgerURL: URL?
    @ObservationIgnored private var repairQueue: [UUID] = []
    @ObservationIgnored private var isRepairing = false

    init() {}

    // MARK: Launch

    /// Called once at launch: moves videos an earlier version kept inside Application Support
    /// into the folder, starts watching the folder and runs the first scan (which also writes
    /// the about file when the folder is empty).
    func start(services: AppServices) {
        guard !didStart else { return }
        didStart = true
        let library = services.library
        loadLedgerIfNeeded(for: library)
        if library.usesCustomMediaDirectory {
            let outcome = library.migrateLegacyMedia()
            if outcome.moved > 0 {
                migratedThisLaunch = true
                services.libraryDidChange()
            }
        }
        startMonitoring(services: services)
        Task { await self.rescan(services: services, reason: .launch) }
    }

    /// Stops watching the folder and drops scheduled passes. The app's own service runs for the
    /// life of the app; tests call this when they are done.
    func stop() {
        monitor?.cancel()
        monitor = nil
        debounceTask?.cancel()
        debounceTask = nil
        pendingTask?.cancel()
        pendingTask = nil
    }

    // MARK: Rescan

    /// Brings the library in line with the folder and returns when that is done. Calls made while
    /// a scan runs share one follow-up pass and return when it has finished, so a caller always
    /// gets a pass that started after its call.
    func rescan(services: AppServices, reason: RescanReason) async {
        if reason == .openedInPlace { inPlaceOpensWaiting += 1 }
        defer { if reason == .openedInPlace { inPlaceOpensWaiting -= 1 } }
        if let running = scanTask {
            followUpReason = reason
            await running.value
            return
        }
        isScanning = true
        let task = Task { await self.runPasses(services: services, firstReason: reason) }
        scanTask = task
        await task.value
    }

    private func runPasses(services: AppServices, firstReason: RescanReason) async {
        var reason = firstReason
        while true {
            followUpReason = nil
            await performPass(services: services, reason: reason)
            guard let next = followUpReason else { break }
            reason = next
        }
        scanTask = nil
        isScanning = false
    }

    private func performPass(services: AppServices, reason: RescanReason) async {
        // A video tapped in the Files app should start now, not after someone else's import
        // (`waitForImports` also gives up as soon as such a request is waiting on this pass).
        if reason != .openedInPlace { await waitForImports(services) }
        let library = services.library
        loadLedgerIfNeeded(for: library)

        let directory = library.mediaDirectory
        let writesNote = library.usesCustomMediaDirectory
        let noteName = Self.aboutFileName
        let noteText = Self.aboutText
        let minimumAge = minimumFileAge
        let snapshot = await Task.detached(priority: .userInitiated) { () -> MediaDirectorySnapshot in
            if writesNote {
                LibraryStore.writeNoteIfDirectoryIsEmpty(directory, fileName: noteName, text: noteText)
            }
            return LibraryStore.scanMediaDirectory(directory, now: Date(), minimumAge: minimumAge)
        }.value

        // The video on screen is never dropped under the player, whatever happened to its file.
        var protected: Set<UUID> = []
        if let playing = services.playingItemID { protected.insert(playing) }
        let result = library.reconcile(with: snapshot, keeping: protected)
        // An unreadable folder says nothing: keep what is known and try again on the next pass.
        guard result.isComplete else { return }

        for item in result.removed {
            services.timing.removeAll(videoID: item.id)
            services.subtitles.forget(itemID: item.id)
            ledger.forget(itemID: item.id)
        }
        if !result.removed.isEmpty { saveLedger() }
        for id in result.resized {
            // Another file under the same name: probe results and cached subtitles are stale.
            services.subtitles.forget(itemID: id)
            services.imports.forgetRepairAttempt(for: id)
        }
        let attached = await attachSidecars(in: snapshot, services: services)

        let missingChanged = missingItemIDs != result.missing
        if missingChanged { missingItemIDs = result.missing }
        if result.changedLibrary || attached > 0 || missingChanged { services.libraryDidChange() }

        announce(result, reason: reason, services: services)
        queueMetadataRepair(for: result.added.map(\.id) + result.resized, services: services)
        if result.pendingCount > 0 { schedulePendingPass(services: services) }
    }

    /// A scan during an import could see the new file before the import has registered it.
    /// Registration is idempotent, so that would be harmless, but the import's own progress row
    /// is the better place for the news: wait for the queue, though not forever.
    private func waitForImports(_ services: AppServices) async {
        var waited: TimeInterval = 0
        while services.imports.hasActiveJobs, inPlaceOpensWaiting == 0, waited < Self.importWaitLimit {
            try? await Task.sleep(for: .milliseconds(250))
            waited += 0.25
        }
    }

    private func announce(_ result: MediaReconcileResult, reason: RescanReason, services: AppServices) {
        let count = result.added.count
        // A video opened from the Files app starts playing: no message needed (also not from a
        // pass another reason started and the open is waiting on).
        guard count > 0, reason != .openedInPlace, inPlaceOpensWaiting == 0 else { return }
        // The scan right after an older library was moved into the folder is not news, and a
        // launch scan must not cover a message about the library itself.
        if reason == .launch, migratedThisLaunch || services.banner != nil { return }
        services.banner = count == 1
            ? "Added 1 video from the Sable folder."
            : "Added \(count) videos from the Sable folder."
    }

    /// Files that were still being written: look again in a moment.
    private func schedulePendingPass(services: AppServices) {
        pendingTask?.cancel()
        pendingTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            await self.rescan(services: services, reason: .folderChanged)
        }
    }

    // MARK: Sidecar subtitles

    /// Attaches subtitle files that sit next to a video and carry its name. Each file is offered
    /// to its video once (the ledger remembers path and size), so a subtitle the person removed
    /// in Sable does not come back. Returns how many were attached or refreshed.
    private func attachSidecars(in snapshot: MediaDirectorySnapshot, services: AppServices) async -> Int {
        let library = services.library
        let matches = library.unprocessedSidecars(in: snapshot, ledger: ledger)
        guard !matches.isEmpty else { return 0 }
        var attached = 0
        for match in matches {
            var processed = true
            do {
                if try library.attachSidecar(match) != nil {
                    attached += 1
                    services.subtitles.forget(itemID: match.itemID)
                }
            } catch let error as LibraryError {
                switch error {
                case .invalidSubtitle, .unsupportedSubtitleType, .unsupportedFileType, .itemNotFound:
                    // Not a usable subtitle file: remembered, so it is not parsed on every scan.
                    processed = true
                case .fileNotFound, .copyFailed, .outOfSpace, .io:
                    // Could not be read or stored right now: try again on a later scan.
                    processed = false
                }
            } catch {
                processed = false
            }
            if processed {
                ledger.markProcessed(itemID: match.itemID, relativePath: match.relativePath, size: match.size)
            }
            await Task.yield()
        }
        saveLedger()
        return attached
    }

    /// An entry was removed in Sable: forget what was remembered for it.
    func itemWasRemoved(_ itemID: UUID, services: AppServices) {
        loadLedgerIfNeeded(for: services.library)
        ledger.forget(itemID: itemID)
        saveLedger()
        if missingItemIDs.contains(itemID) { missingItemIDs.remove(itemID) }
    }

    private func loadLedgerIfNeeded(for library: LibraryStore) {
        let url = library.root.appendingPathComponent(Self.ledgerFileName)
        guard ledgerURL != url else { return }
        ledgerURL = url
        ledger = SidecarLedger.load(from: url)
    }

    private func saveLedger() {
        guard let url = ledgerURL else { return }
        try? ledger.save(to: url)
    }

    // MARK: Durations and thumbnails

    /// Added and changed videos get their duration and thumbnail through the import pipeline's
    /// repair path, one at a time. (Library rows ask for the same repair when they appear; the
    /// coordinator runs it once per video.)
    private func queueMetadataRepair(for ids: [UUID], services: AppServices) {
        guard repairsMetadata, !ids.isEmpty else { return }
        repairQueue.append(contentsOf: ids)
        guard !isRepairing else { return }
        isRepairing = true
        Task {
            while !self.repairQueue.isEmpty {
                let id = self.repairQueue.removeFirst()
                guard let item = services.library.item(id: id) else { continue }
                await services.imports.repairMetadataIfNeeded(for: item, services: services)
            }
            self.isRepairing = false
        }
    }

    // MARK: Watching the folder

    /// Watches the folder itself (its top level): the Files app adding, renaming or deleting
    /// something there while Sable is open leads to a rescan about a second later.
    private func startMonitoring(services: AppServices) {
        guard monitor == nil else { return }
        let descriptor = open(services.library.mediaDirectory.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
                                                               eventMask: [.write, .rename, .delete],
                                                               queue: DispatchQueue.main)
        source.setEventHandler { [weak self, weak services] in
            // Delivered on the main queue.
            MainActor.assumeIsolated {
                if let services { self?.folderDidChange(services: services) }
            }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        monitor = source
    }

    private func folderDidChange(services: AppServices) {
        // A copy produces a burst of events: wait until the folder has been quiet for a second.
        debounceTask?.cancel()
        debounceTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await self.rescan(services: services, reason: .folderChanged)
        }
    }

    // MARK: Show in Files

    /// Opens the Files app at the Sable folder. Best effort: when iOS does not open it, a banner
    /// says where the folder is.
    func openInFiles(services: AppServices) {
        guard let url = Self.filesAppURL(for: services.library.mediaDirectory) else {
            services.banner = Self.folderLocationMessage
            return
        }
        UIApplication.shared.open(url, options: [:], completionHandler: { opened in
            guard !opened else { return }
            Task { @MainActor in
                services.banner = FilesFolderService.folderLocationMessage
            }
        })
    }

    /// "shareddocuments://<path>": the Files app's URL for a local folder.
    nonisolated static func filesAppURL(for directory: URL) -> URL? {
        guard directory.isFileURL,
              var components = URLComponents(url: directory, resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = "shareddocuments"
        return components.url
    }
}
