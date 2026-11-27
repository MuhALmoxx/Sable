import Foundation
import SubtitleKit

// OWNER: library agent.

/// Remembers which subtitle files from the media folder were already offered to which video, so
/// each file is processed once: removing an attached subtitle inside the app does not bring it
/// back on the next scan. A file counts as new again when its size changes.
public struct SidecarLedger: Codable, Equatable, Sendable {
    /// "<item id>|<relative path>" -> the file's size in bytes when it was processed.
    public private(set) var processed: [String: Int64]

    public init() {
        processed = [:]
    }

    public var isEmpty: Bool { processed.isEmpty }

    public func isProcessed(itemID: UUID, relativePath: String, size: Int64) -> Bool {
        processed[Self.key(itemID: itemID, relativePath: relativePath)] == size
    }

    public mutating func markProcessed(itemID: UUID, relativePath: String, size: Int64) {
        processed[Self.key(itemID: itemID, relativePath: relativePath)] = size
    }

    /// Drops everything remembered for one video (it was removed from the library).
    public mutating func forget(itemID: UUID) {
        let prefix = itemID.uuidString + "|"
        processed = processed.filter { !$0.key.hasPrefix(prefix) }
    }

    /// Drops what is remembered for videos that are no longer in the library.
    public mutating func keepOnly(itemIDs: Set<UUID>) {
        let known = Set(itemIDs.map(\.uuidString))
        processed = processed.filter { entry in
            guard let separator = entry.key.firstIndex(of: "|") else { return false }
            return known.contains(String(entry.key[..<separator]))
        }
    }

    private static func key(itemID: UUID, relativePath: String) -> String {
        itemID.uuidString + "|" + relativePath
    }

    /// An empty ledger when the file is missing or damaged (the worst case is that a sidecar the
    /// person removed is attached once more).
    public static func load(from url: URL) -> SidecarLedger {
        guard let data = try? Data(contentsOf: url),
              let ledger = try? JSONDecoder().decode(SidecarLedger.self, from: data) else { return SidecarLedger() }
        return ledger
    }

    public func save(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            try encoder.encode(self).write(to: url, options: .atomic)
        } catch {
            throw LibraryError.io(error.localizedDescription)
        }
    }
}

/// One subtitle file in the media folder that belongs to a library video and has not been
/// processed for it yet.
public struct SidecarMatch: Equatable, Sendable {
    public let itemID: UUID
    /// The subtitle file's path relative to the media directory.
    public let relativePath: String
    public let size: Int64

    public init(itemID: UUID, relativePath: String, size: Int64) {
        self.itemID = itemID; self.relativePath = relativePath; self.size = size
    }
}

extension LibraryStore {
    /// The subtitle files of `snapshot` that sit next to a library video, carry its name
    /// (`LibraryFileNaming.sidecarAssignments`) and are not in `ledger` for that video yet.
    /// Ordered by video path, then subtitle path.
    public func unprocessedSidecars(in snapshot: MediaDirectorySnapshot, ledger: SidecarLedger) -> [SidecarMatch] {
        guard !snapshot.subtitles.isEmpty, !items.isEmpty else { return [] }
        var itemIDByPath: [String: UUID] = [:]
        for item in items where itemIDByPath[item.fileName] == nil { itemIDByPath[item.fileName] = item.id }
        var sizeByPath: [String: Int64] = [:]
        for subtitle in snapshot.subtitles where sizeByPath[subtitle.relativePath] == nil {
            sizeByPath[subtitle.relativePath] = subtitle.size
        }
        let assignments = LibraryFileNaming.sidecarAssignments(videos: Array(itemIDByPath.keys),
                                                               subtitles: snapshot.subtitlePaths)
        var matches: [SidecarMatch] = []
        for video in assignments.keys.sorted() {
            guard let itemID = itemIDByPath[video], let paths = assignments[video] else { continue }
            for path in paths.sorted() {
                guard let size = sizeByPath[path],
                      !ledger.isProcessed(itemID: itemID, relativePath: path, size: size) else { continue }
                matches.append(SidecarMatch(itemID: itemID, relativePath: path, size: size))
            }
        }
        return matches
    }

    /// Attaches one sidecar: the file is copied into the Subtitles store (the person's file is
    /// never modified or moved) and the new ref carries `sidecarPath`.
    /// - A sidecar attached earlier from the same path (the file was edited) is refreshed in
    ///   place: same track id, so its timing and the selection survive.
    /// - Returns nil without attaching when the video already has a subtitle with exactly these
    ///   bytes (the same file under a new name, or one the person attached by hand).
    /// Throws like `attachSubtitle` when the file is not a usable subtitle file.
    @discardableResult
    public func attachSidecar(_ match: SidecarMatch) throws -> ExternalSubtitleRef? {
        guard let index = items.firstIndex(where: { $0.id == match.itemID }) else { throw LibraryError.itemNotFound }
        let source = mediaDirectory.appendingPathComponent(match.relativePath)
        let name = source.lastPathComponent
        if let size = (try? fileManager.attributesOfItem(atPath: source.path)).map(Self.fileSize(of:)),
           size > Self.maxSubtitleFileSize {
            throw LibraryError.unsupportedSubtitleType(name)
        }
        let data: Data
        do {
            data = try Data(contentsOf: source)
        } catch {
            if !fileManager.fileExists(atPath: source.path) { throw LibraryError.fileNotFound(name) }
            throw LibraryError.copyFailed(error.localizedDescription)
        }

        let existing = items[index].externalSubtitles
        if let position = existing.firstIndex(where: { $0.sidecarPath == match.relativePath }) {
            let ref = existing[position]
            let stored = subtitleURL(for: ref)
            if (try? Data(contentsOf: stored)) == data { return nil }
            let validated = try Self.validateSubtitle(data: data, fileName: name)
            try write(data, to: stored)
            var refreshed = ref
            refreshed.format = validated.format
            refreshed.language = LibraryFileNaming.guessLanguage(fromFileName: name) ?? validated.language
            guard refreshed != ref else { return ref }
            items[index].externalSubtitles[position] = refreshed
            do {
                try save()
            } catch {
                items[index].externalSubtitles[position] = ref
                throw error
            }
            return refreshed
        }
        for ref in existing where (try? Data(contentsOf: subtitleURL(for: ref))) == data { return nil }
        return try attachSubtitle(from: source, to: match.itemID, copy: true, sidecarPath: match.relativePath)
    }
}
