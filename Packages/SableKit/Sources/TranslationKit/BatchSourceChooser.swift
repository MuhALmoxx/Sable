import Foundation
import SubtitleKit

// OWNER: translation agent (batch translation, docs/FILES-AND-BATCH.md Part 2).

/// Which subtitle track of a video a translation starts from.
///
/// One rule for the single-video Translate sheet and for batch translation, so both always pick
/// the same track: the English text track flagged default, else the first English text track,
/// else the first text track that is not already in the target language. Translations made by
/// Sable are never sources.
///
/// Image-based tracks are sources only for a caller that can read their text (the iPhone app
/// recognises PGS and VobSub pictures on the device, docs/IMAGE-SUBTITLES.md): it passes
/// `readableImage`, and such a track is then used when the video has no text track to translate
/// (the same order of preference among the readable image tracks). Without `readableImage`
/// every image track is unavailable, as before.
public enum BatchSourceChooser {
    /// Says whether the caller can read an image track as text.
    public typealias ImageTrackCheck = (SubtitleTrackDescriptor) -> Bool

    /// Why a track (or a whole video) cannot be translated.
    public enum Unavailable: String, Codable, Hashable, Sendable, CaseIterable {
        /// The video has no subtitle tracks at all.
        case noSubtitles
        /// Image-based (PGS, VobSub, DVB, …) and the caller cannot read it as text.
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
    public static func unavailable(_ track: SubtitleTrackDescriptor, target: LanguageCode,
                                   readableImage: ImageTrackCheck = { _ in false }) -> Unavailable? {
        if track.kind == .image, !readableImage(track) { return .imageOnly }
        if track.language?.primary == target.primary { return .alreadyTarget }
        return nil
    }

    /// The tracks that can be translated into `target`, in list order (text tracks, and the
    /// image tracks `readableImage` accepts).
    public static func candidates(in tracks: [SubtitleTrackDescriptor], target: LanguageCode,
                                  readableImage: ImageTrackCheck = { _ in false }) -> [SubtitleTrackDescriptor] {
        tracks.filter { !isTranslation($0) && unavailable($0, target: target, readableImage: readableImage) == nil }
    }

    /// The default source track (see the type comment for the rule): a text track when the video
    /// has one that can be translated, else a readable image track.
    public static func defaultSource(in tracks: [SubtitleTrackDescriptor], target: LanguageCode,
                                     readableImage: ImageTrackCheck = { _ in false }) -> SubtitleTrackDescriptor? {
        let usable = candidates(in: tracks, target: target, readableImage: readableImage)
        return preferred(among: usable.filter { $0.kind == .text }) ?? preferred(among: usable.filter { $0.kind == .image })
    }

    /// English flagged default, else the first English track, else the first track.
    private static func preferred(among usable: [SubtitleTrackDescriptor]) -> SubtitleTrackDescriptor? {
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
    public static func choose(from tracks: [SubtitleTrackDescriptor], target: LanguageCode,
                              readableImage: ImageTrackCheck = { _ in false }) -> Choice {
        let usable = candidates(in: tracks, target: target, readableImage: readableImage)
        guard let source = defaultSource(in: tracks, target: target, readableImage: readableImage) else {
            let sources = tracks.filter { !isTranslation($0) }
            let reason: Unavailable
            if sources.isEmpty {
                reason = .noSubtitles
            } else if sources.allSatisfy({ $0.kind == .image && !readableImage($0) }) {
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
    /// · Signs", "English · SRT · file · Episode 01.en", and for an image track whose format is
    /// known "English · PGS · image". The track's own title is added only when it says more than
    /// the language does.
    public static func label(for track: SubtitleTrackDescriptor) -> String {
        let language = track.language?.displayName ?? "Unknown language"
        var parts = [language]
        if track.kind == .image, case let .embedded(_, _, codecID) = track.origin,
           let codec = ImageSubtitleCodec(matroskaCodecID: codecID) {
            parts += [codec.displayName, "image"]
        } else {
            parts.append(track.kind == .image ? "Image" : track.format.displayName)
            switch track.origin {
            case .embedded: parts.append("embedded")
            case .external: parts.append("file")
            case .translated: parts.append("translation")
            }
        }
        let title = track.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty, title.caseInsensitiveCompare(language) != .orderedSame {
            parts.append(title)
        }
        return parts.joined(separator: " · ")
    }
}
