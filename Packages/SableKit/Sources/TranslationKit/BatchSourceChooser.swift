import Foundation
import SubtitleKit

// OWNER: translation agent (batch translation, docs/FILES-AND-BATCH.md Part 2).

/// Which subtitle track of a video a translation starts from.
///
/// One rule for the single-video Translate sheet and for batch translation, so both always pick
/// the same track: the English text track flagged default, else the first English text track,
/// else the first text track that is not already in the target language. Translations made by
/// Sable and image-based tracks are never sources.
public enum BatchSourceChooser {
    /// Why a track (or a whole video) cannot be translated.
    public enum Unavailable: String, Codable, Hashable, Sendable, CaseIterable {
        /// The video has no subtitle tracks at all.
        case noSubtitles
        /// Image-based (PGS, VobSub): cannot be read as text.
        case imageOnly
        /// Already in the target language.
        case alreadyTarget
    }

    public struct Choice: Hashable, Sendable {
        /// The track translated by default; nil when the video has none that can be translated.
        public var sourceTrackID: String?
        /// Every track that can be translated, in list order (what a picker offers).
        public var candidateIDs: [String]
        /// Why `sourceTrackID` is nil.
        public var unavailable: Unavailable?
        /// The existing translation of `sourceTrackID` into the target language, if any.
        public var existingTranslationID: String?

        public init(sourceTrackID: String?, candidateIDs: [String], unavailable: Unavailable?, existingTranslationID: String?) {
            self.sourceTrackID = sourceTrackID
            self.candidateIDs = candidateIDs
            self.unavailable = unavailable
            self.existingTranslationID = existingTranslationID
        }
    }

    /// True for a track Sable produced by translating another one.
    public static func isTranslation(_ track: SubtitleTrackDescriptor) -> Bool {
        if case .translated = track.origin { return true }
        return false
    }

    /// nil when `track` can be translated into `target`; otherwise why not.
    public static func unavailable(_ track: SubtitleTrackDescriptor, target: LanguageCode) -> Unavailable? {
        if track.kind == .image { return .imageOnly }
        if track.language?.primary == target.primary { return .alreadyTarget }
        return nil
    }

    /// The tracks that can be translated into `target`, in list order.
    public static func candidates(in tracks: [SubtitleTrackDescriptor], target: LanguageCode) -> [SubtitleTrackDescriptor] {
        tracks.filter { !isTranslation($0) && unavailable($0, target: target) == nil }
    }

    /// The default source track (see the type comment for the rule).
    public static func defaultSource(in tracks: [SubtitleTrackDescriptor], target: LanguageCode) -> SubtitleTrackDescriptor? {
        let usable = candidates(in: tracks, target: target)
        let english = usable.filter { $0.language?.primary == LanguageCode.english.primary }
        return english.first { $0.isDefault } ?? english.first ?? usable.first
    }

    /// The translation of `sourceTrackID` into `target` that already exists, if any.
    public static func existingTranslation(of sourceTrackID: String, in tracks: [SubtitleTrackDescriptor],
                                           target: LanguageCode) -> SubtitleTrackDescriptor? {
        tracks.first { track in
            if case let .translated(source, _, _) = track.origin {
                return source == sourceTrackID && track.language?.primary == target.primary
            }
            return false
        }
    }

    /// Default source, the alternatives, the reason when there is none, and an existing translation.
    public static func choose(from tracks: [SubtitleTrackDescriptor], target: LanguageCode) -> Choice {
        let usable = candidates(in: tracks, target: target)
        guard let source = defaultSource(in: tracks, target: target) else {
            let sources = tracks.filter { !isTranslation($0) }
            let reason: Unavailable
            if sources.isEmpty {
                reason = .noSubtitles
            } else if sources.allSatisfy({ $0.kind == .image }) {
                reason = .imageOnly
            } else {
                reason = .alreadyTarget
            }
            return Choice(sourceTrackID: nil, candidateIDs: [], unavailable: reason, existingTranslationID: nil)
        }
        return Choice(sourceTrackID: source.id, candidateIDs: usable.map(\.id), unavailable: nil,
                      existingTranslationID: existingTranslation(of: source.id, in: tracks, target: target)?.id)
    }

    /// One-line description of a source track: "English · SRT · embedded", "English · ASS · embedded
    /// · Signs", "English · SRT · file · Episode 01.en". The track's own title is added only when it
    /// says more than the language does.
    public static func label(for track: SubtitleTrackDescriptor) -> String {
        let language = track.language?.displayName ?? "Unknown language"
        var parts = [language, track.kind == .image ? "Image" : track.format.displayName]
        switch track.origin {
        case .embedded: parts.append("embedded")
        case .external: parts.append("file")
        case .translated: parts.append("translation")
        }
        let title = track.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty, title.caseInsensitiveCompare(language) != .orderedSame {
            parts.append(title)
        }
        return parts.joined(separator: " · ")
    }
}
