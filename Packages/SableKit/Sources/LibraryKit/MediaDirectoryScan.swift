import Foundation

// OWNER: library agent.

/// What a walk over the media directory found. A plain value, so the walk can run off the main
/// actor and the result be handed to `LibraryStore.reconcile(with:)`.
public struct MediaDirectorySnapshot: Equatable, Sendable {
    public struct Video: Equatable, Sendable {
        /// Path relative to the media directory, "/"-separated: "Ep 01.mkv", "Show/Ep 01.mkv".
        public var relativePath: String
        public var size: Int64
        public var creationDate: Date?
        public var modificationDate: Date?

        public init(relativePath: String, size: Int64, creationDate: Date? = nil, modificationDate: Date? = nil) {
            self.relativePath = relativePath; self.size = size
            self.creationDate = creationDate; self.modificationDate = modificationDate
        }
    }

    public struct Subtitle: Equatable, Sendable {
        public var relativePath: String
        public var size: Int64

        public init(relativePath: String, size: Int64) {
            self.relativePath = relativePath; self.size = size
        }
    }

    /// Video files, in folder order (names sorted, a sub-folder's content where its name sorts).
    public var videos: [Video]
    /// Subtitle files (candidates for sidecar matching), same order.
    public var subtitles: [Subtitle]
    /// Video and subtitle files left out because they were modified less than `minimumAge` ago:
    /// probably still being copied. Scan again a little later.
    public var pendingCount: Int
    /// False when the directory itself could not be listed. Nothing can be concluded from such a
    /// snapshot (in particular not that files are gone).
    public var isComplete: Bool

    public init(videos: [Video] = [], subtitles: [Subtitle] = [], pendingCount: Int = 0, isComplete: Bool = true) {
        self.videos = videos; self.subtitles = subtitles
        self.pendingCount = pendingCount; self.isComplete = isComplete
    }

    /// Relative paths of the subtitle files.
    public var subtitlePaths: [String] { subtitles.map(\.relativePath) }
}

/// Which files a walk takes.
public struct MediaScanOptions: Equatable, Sendable {
    /// How many folders deep the walk goes below the directory (0 = top level only).
    public var maximumFolderDepth: Int
    /// A symbolic link to a file counts as that file (links to folders are never followed).
    public var followsSymbolicLinks: Bool
    /// Only files with a video extension are videos (and subtitle files are listed); otherwise
    /// every file counts as a video, whatever its name.
    public var videoFilesOnly: Bool
    /// Skip the top-level "Inbox" folder (iOS keeps "Open in…" copies there).
    public var skipsInbox: Bool

    public init(maximumFolderDepth: Int, followsSymbolicLinks: Bool, videoFilesOnly: Bool, skipsInbox: Bool) {
        self.maximumFolderDepth = maximumFolderDepth; self.followsSymbolicLinks = followsSymbolicLinks
        self.videoFilesOnly = videoFilesOnly; self.skipsInbox = skipsInbox
    }

    /// A folder the person fills through the Files app: sub-folders up to 8 deep, video and
    /// subtitle files only, symbolic links and the system Inbox skipped.
    public static let filesFolder = MediaScanOptions(maximumFolderDepth: LibraryStore.maximumMediaFolderDepth,
                                                     followsSymbolicLinks: false, videoFilesOnly: true, skipsInbox: true)
    /// What `root/Media` has always been to the library: one flat folder in which every file is a
    /// video (the Linux app keeps symbolic links to the person's files there).
    public static let flatAnyFile = MediaScanOptions(maximumFolderDepth: 0, followsSymbolicLinks: true,
                                                     videoFilesOnly: false, skipsInbox: false)
}

extension LibraryStore {
    /// Videos may sit inside at most this many nested folders of a custom media directory.
    public static let maximumMediaFolderDepth = 8

    /// Lists the video and subtitle files in `directory`. Touches only the file system: call it
    /// off the main actor, then pass the result to `reconcile(with:)`.
    ///
    /// Skipped: hidden names (leading "."), symbolic links, anything that is not a video or
    /// subtitle file, the top-level "Inbox" folder and folders deeper than
    /// `maximumMediaFolderDepth` (see `MediaScanOptions.filesFolder`). Files modified within
    /// `minimumAge` seconds before `now` are only counted in `pendingCount`.
    public static func scanMediaDirectory(_ directory: URL, now: Date, minimumAge: TimeInterval,
                                          options: MediaScanOptions = .filesFolder) -> MediaDirectorySnapshot {
        scanMediaDirectory(directory, now: now, minimumAge: minimumAge, options: options, fileManager: .default)
    }

    static func scanMediaDirectory(_ directory: URL, now: Date, minimumAge: TimeInterval, options: MediaScanOptions,
                                   fileManager: FileManager) -> MediaDirectorySnapshot {
        var snapshot = MediaDirectorySnapshot()
        guard let topLevel = try? fileManager.contentsOfDirectory(atPath: directory.path) else {
            snapshot.isComplete = false
            return snapshot
        }
        var walk = MediaDirectoryWalk(fileManager: fileManager, now: now, minimumAge: minimumAge, options: options,
                                      snapshot: snapshot)
        walk.visit(names: topLevel, folderPath: directory.path, prefix: "", depth: 0)
        return walk.snapshot
    }

    /// Writes `text` to `directory/fileName` when the directory holds nothing a person would see
    /// in the Files app (hidden names and the system "Inbox" do not count). iOS only lists an
    /// app's folder under "On My iPhone" when it has content, so this keeps an empty folder
    /// visible. Returns true when the file was written. Safe to call off the main actor.
    @discardableResult
    public static func writeNoteIfDirectoryIsEmpty(_ directory: URL, fileName: String, text: String) -> Bool {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return false }
        guard !names.contains(where: { !$0.hasPrefix(".") && $0 != "Inbox" }) else { return false }
        do {
            try Data(text.utf8).write(to: directory.appendingPathComponent(fileName), options: .atomic)
            return true
        } catch {
            return false
        }
    }
}

/// The recursive part of `LibraryStore.scanMediaDirectory`.
private struct MediaDirectoryWalk {
    let fileManager: FileManager
    let now: Date
    let minimumAge: TimeInterval
    let options: MediaScanOptions
    var snapshot: MediaDirectorySnapshot

    /// A modification date this far in the future is a wrong clock, not a copy in progress.
    private static let futureTolerance: TimeInterval = 60

    mutating func visit(names: [String], folderPath: String, prefix: String, depth: Int) {
        for name in names.sorted() {
            if name.hasPrefix(".") { continue }
            if depth == 0, options.skipsInbox, name == "Inbox" { continue }
            let path = folderPath + "/" + name
            let relativePath = prefix.isEmpty ? name : prefix + "/" + name
            // The item's own attributes: a symbolic link is reported as a link.
            guard let attributes = try? fileManager.attributesOfItem(atPath: path) else { continue }
            var type = LibraryStore.fileType(of: attributes)

            if !options.videoFilesOnly || type == .typeSymbolicLink {
                if type == .typeSymbolicLink, !options.followsSymbolicLinks { continue }
                // "Any file" mode, and links that are followed: whatever exists and is not a folder.
                var isDirectory: ObjCBool = false
                guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory) else { continue }
                if isDirectory.boolValue {
                    if type == .typeSymbolicLink { continue }
                    type = .typeDirectory
                } else {
                    type = .typeRegular
                }
            }

            if type == .typeDirectory {
                guard depth < options.maximumFolderDepth,
                      let children = try? fileManager.contentsOfDirectory(atPath: path) else { continue }
                visit(names: children, folderPath: path, prefix: relativePath, depth: depth + 1)
                continue
            }
            guard type == .typeRegular else { continue }

            let kind = LibraryFileNaming.kind(ofFileExtension: (name as NSString).pathExtension)
            let isVideo = !options.videoFilesOnly || kind == .video
            let isSubtitle = options.videoFilesOnly && kind == .subtitle
            guard isVideo || isSubtitle else { continue }

            let modified = attributes[.modificationDate] as? Date
            if minimumAge > 0, let modified, isRecent(modified) {
                snapshot.pendingCount += 1
                continue
            }
            let size = LibraryStore.fileSize(of: attributes)
            if isVideo {
                snapshot.videos.append(.init(relativePath: relativePath, size: size,
                                             creationDate: attributes[.creationDate] as? Date, modificationDate: modified))
            } else {
                snapshot.subtitles.append(.init(relativePath: relativePath, size: size))
            }
        }
    }

    private func isRecent(_ modified: Date) -> Bool {
        let age = now.timeIntervalSince(modified)
        return age < minimumAge && age > -Self.futureTolerance
    }
}
