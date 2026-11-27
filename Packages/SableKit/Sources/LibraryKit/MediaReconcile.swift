import Foundation

// OWNER: library agent.

/// What `LibraryStore.reconcile(with:)` changed, for the app to follow up on.
public struct MediaReconcileResult: Equatable, Sendable {
    /// New entries for video files that had none.
    public var added: [MediaItem] = []
    /// Entries that now point at a renamed or moved file (the entry after the change).
    public var relinked: [MediaItem] = []
    /// Entries dropped because their file is gone and they held nothing worth keeping. They are
    /// already deleted from the store, with their thumbnails, extractions and sidecar copies.
    public var removed: [MediaItem] = []
    /// Entries kept although their file is gone (played, or with subtitles or translations).
    public var missing: Set<UUID> = []
    /// Entries whose file changed size: `fileSize` updated, duration and thumbnail cleared.
    public var resized: [UUID] = []
    /// Files too recently modified to be trusted yet (`MediaDirectorySnapshot.pendingCount`).
    public var pendingCount = 0
    /// False when the snapshot was incomplete (the folder could not be read): nothing was changed
    /// and `missing` says nothing.
    public var isComplete = true

    public init() {}

    /// True when library entries were added, changed or dropped.
    public var changedLibrary: Bool {
        !added.isEmpty || !relinked.isEmpty || !removed.isEmpty || !resized.isEmpty
    }
}

extension LibraryStore {
    enum ReconcilePolicy {
        /// Follow the folder: add, relink, prune, mark missing, update sizes.
        case full
        /// Only add entries for files that have none (what the default `root/Media` always did).
        case adoptOnly
    }

    /// Brings the library in line with what `scanMediaDirectory` found:
    /// - a video file without an entry gets one (title from the file name, `addedAt` = the time
    ///   of this call, so files found now sort first under "Recently added" whatever their own
    ///   dates say);
    /// - an entry whose file is gone, and a new file with the same byte size and extension, are
    ///   the same video when that pairing is unique: the entry keeps its id, playback position,
    ///   subtitles, translations and timing and follows the file (also its title, while that was
    ///   still the automatic one). When several gone entries or new files share a size (a folder
    ///   of equal-sized videos was renamed), the file name decides, if it is unique on both sides;
    /// - any other entry whose file is gone is dropped when it holds nothing worth keeping (never
    ///   played, no translations, no subtitles the person attached), otherwise it stays and is
    ///   listed in `missing`;
    /// - an entry whose file changed size gets the new size and loses its duration, thumbnail
    ///   and extraction cache, so they are rebuilt.
    /// An entry is only treated as gone after a direct look at the file, so entries for files the
    /// snapshot left out (too recent, not yet migrated, unusual extension) are never touched.
    /// `protectedIDs` are never dropped (the video that is playing, say). Saves once at the end.
    @discardableResult
    public func reconcile(with snapshot: MediaDirectorySnapshot, keeping protectedIDs: Set<UUID> = []) -> MediaReconcileResult {
        reconcile(with: snapshot, policy: .full, protectedIDs: protectedIDs)
    }

    func reconcile(with snapshot: MediaDirectorySnapshot, policy: ReconcilePolicy, protectedIDs: Set<UUID>) -> MediaReconcileResult {
        var result = MediaReconcileResult()
        result.pendingCount = snapshot.pendingCount
        guard snapshot.isComplete else {
            result.isComplete = false
            return result
        }

        var videosByPath: [String: MediaDirectorySnapshot.Video] = [:]
        for video in snapshot.videos where videosByPath[video.relativePath] == nil {
            videosByPath[video.relativePath] = video
        }
        var claimedPaths = Set(items.map(\.fileName))
        var newVideos: [MediaDirectorySnapshot.Video] = []
        for video in snapshot.videos where claimedPaths.insert(video.relativePath).inserted {
            newVideos.append(video)
        }

        var staleFiles: [MediaItem] = []
        if policy == .full {
            // The snapshot is a moment old (it was taken off the main actor): a file that has
            // gone since (removed in the app, say) must not come back as a new entry.
            newVideos = newVideos.filter { video in
                fileManager.fileExists(atPath: mediaDirectory.appendingPathComponent(video.relativePath).path)
            }

            // Known entries: still there (maybe with another size), or gone?
            var goneIDs: [UUID] = []
            for index in items.indices {
                let item = items[index]
                if let video = videosByPath[item.fileName] {
                    guard video.size != item.fileSize else { continue }
                    items[index].fileSize = video.size
                    items[index].duration = nil
                    items[index].thumbnailFileName = nil
                    staleFiles.append(item)
                    result.resized.append(item.id)
                } else if !fileManager.fileExists(atPath: mediaURL(for: item).path) {
                    goneIDs.append(item.id)
                }
            }

            // Renamed or moved: one gone entry and one new file of the same size and extension.
            struct PairKey: Hashable {
                let size: Int64
                let fileExtension: String
            }
            // Several videos of one size (a folder of equal-sized files renamed or moved): the
            // file name decides, when it is unique on both sides too.
            struct NameKey: Hashable {
                let pair: PairKey
                let name: String
            }
            var goneByKey: [PairKey: [UUID]] = [:]
            var goneCountByName: [NameKey: Int] = [:]
            for id in goneIDs {
                guard let item = item(id: id), item.fileSize > 0 else { continue }
                let key = PairKey(size: item.fileSize, fileExtension: item.fileExtension)
                goneByKey[key, default: []].append(id)
                goneCountByName[NameKey(pair: key, name: (item.fileName as NSString).lastPathComponent), default: 0] += 1
            }
            var newByKey: [PairKey: [Int]] = [:]
            var newByName: [NameKey: [Int]] = [:]
            for (offset, video) in newVideos.enumerated() where video.size > 0 {
                let ext = (video.relativePath as NSString).pathExtension.lowercased()
                let key = PairKey(size: video.size, fileExtension: ext)
                newByKey[key, default: []].append(offset)
                newByName[NameKey(pair: key, name: (video.relativePath as NSString).lastPathComponent), default: []].append(offset)
            }
            var relinkedIDs: Set<UUID> = []
            var takenOffsets: Set<Int> = []
            for id in goneIDs {
                guard let index = items.firstIndex(where: { $0.id == id }) else { continue }
                let item = items[index]
                let key = PairKey(size: item.fileSize, fileExtension: item.fileExtension)
                let oldName = (item.fileName as NSString).lastPathComponent
                let nameKey = NameKey(pair: key, name: oldName)
                let offset: Int
                if goneByKey[key]?.count == 1, let offsets = newByKey[key], offsets.count == 1, let only = offsets.first {
                    offset = only
                } else if item.fileSize > 0, goneCountByName[nameKey] == 1, let offsets = newByName[nameKey],
                          offsets.count == 1, let only = offsets.first {
                    offset = only
                } else {
                    continue
                }
                let video = newVideos[offset]
                let newName = (video.relativePath as NSString).lastPathComponent
                if item.title == LibraryFileNaming.title(fromFileName: oldName) {
                    items[index].title = LibraryFileNaming.title(fromFileName: newName)
                }
                items[index].fileName = video.relativePath
                relinkedIDs.insert(id)
                takenOffsets.insert(offset)
                result.relinked.append(items[index])
            }
            newVideos = newVideos.enumerated().filter { !takenOffsets.contains($0.offset) }.map(\.element)

            // Gone for good (for now): keep what matters, drop the rest.
            for id in goneIDs where !relinkedIDs.contains(id) {
                guard let index = items.firstIndex(where: { $0.id == id }) else { continue }
                let item = items[index]
                if protectedIDs.contains(id) || Self.isWorthKeeping(item) {
                    result.missing.insert(id)
                } else {
                    items.remove(at: index)
                    result.removed.append(item)
                }
            }
        }

        // A file a rescan finds is news now: a copy often keeps the creation date of its
        // original, which would file it far down "Recently added". Only the default folder's own
        // adoption (`adoptOnly`) dates an entry by its file, as it always did.
        let foundAt: Date? = policy == .full && !newVideos.isEmpty ? now() : nil
        for video in newVideos {
            let name = (video.relativePath as NSString).lastPathComponent
            let addedAt = foundAt ?? video.creationDate ?? video.modificationDate ?? now()
            let item = MediaItem(title: LibraryFileNaming.title(fromFileName: name), fileName: video.relativePath,
                                 fileSize: video.size, addedAt: addedAt)
            items.append(item)
            result.added.append(item)
        }

        guard result.changedLibrary else { return result }
        try? save()
        // Files the library made for content that is no longer current. Thumbnails/ is listed
        // once for all of them (a listing per entry freezes on a large clean-out).
        let thumbnails = staleFiles.isEmpty && result.removed.isEmpty ? [:] : thumbnailNamesByItemID()
        for item in staleFiles {
            deleteThumbnails(of: item, named: thumbnails[item.id.uuidString] ?? [])
            try? fileManager.removeItem(at: extractedDirectory(for: item.id))
        }
        for item in result.removed { deleteOwnedFiles(of: item, thumbnailNames: thumbnails[item.id.uuidString] ?? []) }
        return result
    }

    /// An entry is worth keeping without its file when the person did something with it: played
    /// it, translated it, or attached a subtitle file to it. Subtitles the library picked up by
    /// itself from the folder (`sidecarPath`) do not count.
    static func isWorthKeeping(_ item: MediaItem) -> Bool {
        let played = item.lastPlayedAt != nil || item.playback.position > 0 || item.playback.completed
        return played || !item.translatedSubtitles.isEmpty || item.externalSubtitles.contains { $0.sidecarPath == nil }
    }

    /// Moves the videos earlier versions kept in `root/Media` into the custom media directory,
    /// one file at a time (a rename: both are on the same volume). A file that cannot be moved
    /// stays where it is and keeps playing (`mediaURL(for:)` looks there too). When the target
    /// name is taken by another file, the video gets the next free name and its entry follows.
    /// Nothing is deleted. Safe to interrupt and to run again; does nothing in the default
    /// configuration.
    @discardableResult
    public func migrateLegacyMedia() -> (moved: Int, failed: Int) {
        guard let destination = customMediaDirectory else { return (0, 0) }
        let legacy = legacyMediaDirectory
        guard let names = try? fileManager.contentsOfDirectory(atPath: legacy.path) else { return (0, 0) }
        var moved = 0
        var failed = 0
        for name in names.sorted() where !name.hasPrefix(".") {
            let source = legacy.appendingPathComponent(name)
            guard let attributes = try? fileManager.attributesOfItem(atPath: source.path),
                  Self.fileType(of: attributes) == .typeRegular else { continue }
            var ownerIndex = items.firstIndex { $0.fileName == name }
            var targetName = name
            let sameName = destination.appendingPathComponent(name)
            if let occupant = try? fileManager.attributesOfItem(atPath: sameName.path) {
                // Another file already has this name in the folder. The entry called `name`
                // describes the legacy file unless its size says it is the other one.
                if let index = ownerIndex {
                    let entrySize = items[index].fileSize
                    if entrySize != Self.fileSize(of: attributes), entrySize == Self.fileSize(of: occupant) { ownerIndex = nil }
                }
                targetName = LibraryFileNaming.uniqueFileName(name) { candidate in
                    fileManager.fileExists(atPath: destination.appendingPathComponent(candidate).path)
                        || fileManager.fileExists(atPath: legacy.appendingPathComponent(candidate).path)
                }
            }
            let target = destination.appendingPathComponent(targetName)

            if let index = ownerIndex, targetName != name {
                // Save the new name first: if this run is interrupted before the file moves, the
                // next run moves it to the same free name and the entry finds it again.
                items[index].fileName = targetName
                do {
                    try save()
                } catch {
                    items[index].fileName = name
                    failed += 1
                    continue
                }
                do {
                    try fileManager.moveItem(at: source, to: target)
                } catch {
                    items[index].fileName = name
                    try? save()
                    failed += 1
                    continue
                }
            } else {
                do {
                    try fileManager.moveItem(at: source, to: target)
                } catch {
                    failed += 1
                    continue
                }
            }
            moved += 1
        }
        return (moved, failed)
    }
}
