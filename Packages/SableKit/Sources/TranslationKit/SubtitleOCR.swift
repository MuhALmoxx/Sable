import Foundation
import SubtitleKit

// OWNER: translation agent (image subtitles, docs/IMAGE-SUBTITLES.md).
//
// Reading an image subtitle track (PGS / VobSub) as text, minus the text recogniser itself:
// which tracks can be read, the reading (decode -> picture -> recogniser -> text) with its
// partial-progress file, and the choice of the recognition language. Nothing here needs Vision,
// UIKit or SwiftUI; the recogniser is passed in as a closure (the iPhone app passes Apple's
// Vision, see App/Subtitles/SubtitleOCRService.swift).

// MARK: - Which tracks can be read

/// Which image subtitle tracks can be read as text, and why the others cannot.
public enum SubtitleOCRSupport {
    /// The image codec of an embedded Matroska track when it can be decoded; nil for every
    /// other track (text tracks, other containers, other image codecs).
    public static func codec(of track: SubtitleTrackDescriptor) -> ImageSubtitleCodec? {
        guard track.kind == .image, case let .embedded(container, _, codecID) = track.origin,
              container == .matroska else { return nil }
        return ImageSubtitleCodec(matroskaCodecID: codecID)
    }

    /// True for an image track whose text can be read from its pictures.
    public static func canRead(_ track: SubtitleTrackDescriptor) -> Bool {
        codec(of: track) != nil
    }

    /// Why an image track cannot be read. nil when it can, and for text tracks.
    public static func unreadableReason(_ track: SubtitleTrackDescriptor) -> String? {
        guard track.kind == .image, codec(of: track) == nil else { return nil }
        guard case let .embedded(container, _, codecID) = track.origin, container == .matroska else {
            return "Image-based subtitles can only be read from MKV files"
        }
        return "This image subtitle format (\(codecName(forCodecID: codecID))) can't be read"
    }

    /// "PGS", "VobSub", "DVB", … for a Matroska codec id (the id itself when it is unknown).
    public static func codecName(forCodecID codecID: String) -> String {
        if let codec = ImageSubtitleCodec(matroskaCodecID: codecID) { return codec.displayName }
        let name = MatroskaCodec.displayName(forCodecID: codecID)
        return name.components(separatedBy: " · ").first ?? name
    }
}

// MARK: - Progress

/// How far the reading of an image subtitle track is.
public struct SubtitleOCRProgress: Sendable, Equatable {
    /// 0...1: how much of the file the decoder has gone through.
    public var fraction: Double
    /// Subtitle lines whose text has been read so far.
    public var lines: Int

    public init(fraction: Double, lines: Int) {
        self.fraction = fraction
        self.lines = lines
    }

    public static let zero = SubtitleOCRProgress(fraction: 0, lines: 0)
}

// MARK: - Partial progress

/// What a reading has recognised so far, saved so a cancelled or interrupted reading continues
/// without recognising the same pictures again.
public struct SubtitleOCRCheckpoint: Codable, Sendable, Equatable {
    /// One picture that was read. `text` is empty when the picture held no text.
    public struct Entry: Codable, Sendable, Equatable {
        public var index: Int
        public var start: TimeInterval
        public var end: TimeInterval
        public var text: String

        public init(index: Int, start: TimeInterval, end: TimeInterval, text: String) {
            self.index = index
            self.start = start
            self.end = end
            self.text = text
        }
    }

    public static let currentVersion = 1

    public var version: Int
    /// The file, track, language and recogniser the entries belong to.
    public var fingerprint: String
    public var entries: [Entry]

    public init(fingerprint: String, entries: [Entry]) {
        self.version = Self.currentVersion
        self.fingerprint = fingerprint
        self.entries = entries
    }

    /// Identifies what was read with what: another file, track, language or recogniser never
    /// continues from this progress.
    public static func fingerprint(mediaURL: URL, trackNumber: Int, language: LanguageCode?, recognizerID: String) -> String {
        let attributes = try? FileManager.default.attributesOfItem(atPath: mediaURL.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? -1
        let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "v\(currentVersion)|\(size)|\(Int64(modified.rounded()))|\(trackNumber)|\(language?.rawValue ?? "-")|\(recognizerID)"
    }

    /// The saved progress at `url` when it belongs to `fingerprint`; nil otherwise (a file that
    /// cannot be used is removed).
    public static func load(from url: URL, fingerprint: String) -> SubtitleOCRCheckpoint? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let saved = try? JSONDecoder().decode(SubtitleOCRCheckpoint.self, from: data),
              saved.version == currentVersion, saved.fingerprint == fingerprint else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return saved
    }

    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(self)
        try data.write(to: url, options: .atomic)
    }
}

// MARK: - Reading

/// Decodes an image subtitle track, hands every picture to a text recogniser and assembles the
/// answers into a `SubtitleDocument`. Synchronous and slow (the recogniser runs once per
/// picture): call it on a background thread.
public enum SubtitleOCRPipeline {
    /// What to read and where its files go.
    public struct Request: Sendable {
        public var mediaURL: URL
        /// Matroska TrackNumber of the image track.
        public var trackNumber: Int
        /// The track's language; nil when the file does not say.
        public var language: LanguageCode?
        public var title: String?
        /// Names the recogniser and its settings (part of the partial-progress fingerprint).
        public var recognizerID: String
        /// Where the finished document is written (JSON `SubtitleDocument`); nil: nowhere.
        public var cacheURL: URL?
        /// Where partial progress is kept between attempts; nil: every attempt starts over.
        public var checkpointURL: URL?

        public init(mediaURL: URL, trackNumber: Int, language: LanguageCode?, title: String? = nil,
                    recognizerID: String, cacheURL: URL? = nil, checkpointURL: URL? = nil) {
            self.mediaURL = mediaURL
            self.trackNumber = trackNumber
            self.language = language
            self.title = title
            self.recognizerID = recognizerID
            self.cacheURL = cacheURL
            self.checkpointURL = checkpointURL
        }
    }

    /// What a recogniser is told about the picture it reads.
    public struct CueContext: Sendable, Equatable {
        /// 0-based position of the subtitle in the track.
        public var index: Int
        public var start: TimeInterval
        public var end: TimeInterval
        public var trackNumber: Int
        public var language: LanguageCode?

        public init(index: Int, start: TimeInterval, end: TimeInterval, trackNumber: Int, language: LanguageCode?) {
            self.index = index
            self.start = start
            self.end = end
            self.trackNumber = trackNumber
            self.language = language
        }
    }

    public enum ReadError: Error, Equatable, Sendable, LocalizedError {
        /// The track was decoded but no picture gave any text.
        case noText
        /// The recogniser failed on several pictures in a row.
        case recognitionFailed(String)

        public var errorDescription: String? {
            switch self {
            case .noText: return "No text could be read from this image subtitle track."
            case let .recognitionFailed(message): return "Text recognition failed. \(message)"
            }
        }
    }

    /// A recogniser gives up on the whole track after this many failed pictures in a row
    /// (a single picture that fails is left out).
    public static let consecutiveFailureLimit = 3

    /// Reads the track of `request`. `recognize` is called once per picture that is not in the
    /// partial-progress file yet, on the calling thread. `progress` is called on the calling
    /// thread too. Throws `SubtitleError.cancelled` once `isCancelled()` is true (what was read
    /// stays in the partial-progress file), `ReadError.noText` when nothing could be read, and
    /// the decoder's error when the track cannot be decoded.
    public static func read(_ request: Request,
                            recognize: (OCRImage, CueContext) throws -> [RecognizedTextLine],
                            progress: ((SubtitleOCRProgress) -> Void)? = nil,
                            isCancelled: () -> Bool = { false }) throws -> SubtitleDocument {
        try run(request, source: { decodeProgress, onItem in
            let reader = try MatroskaReader(url: request.mediaURL)
            _ = try reader.decodeImageSubtitles(trackNumber: request.trackNumber, progress: decodeProgress,
                                                isCancelled: isCancelled, onCue: { cue in
                try onItem(Item(index: cue.index, start: cue.start, end: cue.end,
                                picture: { ImageSubtitlePreprocessor.ocrImage(for: cue) },
                                secondPicture: { ImageSubtitlePreprocessor.plainImage(for: cue) }))
            })
        }, recognize: recognize, progress: progress, isCancelled: isCancelled)
    }

    /// The rows of a known text as a recogniser would return them: one line per row, stacked
    /// top to bottom. For recognisers that already know the text (tests, the app's DEBUG mock).
    public static func lines(forText text: String) -> [RecognizedTextLine] {
        let rows = text.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !rows.isEmpty else { return [] }
        let height = 1 / Double(rows.count)
        return rows.enumerated().map { offset, row in
            RecognizedTextLine(text: row, minX: 0.1, minY: Double(offset) * height + height * 0.1,
                               maxX: 0.9, maxY: Double(offset + 1) * height - height * 0.1, confidence: 1)
        }
    }

    // MARK: Core (generic over the picture type so tests can feed it without a video file)

    /// One subtitle of the track: its position and time span, and how to get its picture.
    struct Item<Picture> {
        var index: Int
        var start: TimeInterval
        var end: TimeInterval
        /// nil when the subtitle has no visible pixels.
        var picture: () -> Picture?
        /// The same subtitle prepared another way, shown to the recogniser when it reads little
        /// or nothing from `picture` (see `needsSecondLook`). nil: there is no other way.
        var secondPicture: (() -> Picture?)? = nil
    }

    /// How much text an answer of the recogniser holds: its letters and digits, each counted by
    /// the confidence of its line.
    static func readability(_ lines: [RecognizedTextLine]) -> Double {
        lines.reduce(0) { sum, line in
            let confidence = line.confidence.isFinite ? min(1, max(0, line.confidence)) : 0
            return sum + Double(letterCount(line.text)) * confidence
        }
    }

    /// True when the recogniser read nothing, or was unsure about what it read: the subtitle's
    /// other picture is then worth a look.
    static func needsSecondLook(_ lines: [RecognizedTextLine]) -> Bool {
        let letters = lines.reduce(0) { $0 + letterCount($1.text) }
        guard letters > 0 else { return true }
        return readability(lines) / Double(letters) < secondLookBelow
    }

    /// Mean confidence under which the second picture is tried (Vision gives about 0.3 to text
    /// it guessed at, 0.5 or 1 to text it read).
    static let secondLookBelow = 0.45

    private static func letterCount(_ text: String) -> Int {
        text.unicodeScalars.reduce(0) { $0 + (CharacterSet.alphanumerics.contains($1) ? 1 : 0) }
    }

    /// What changes while a reading runs.
    private final class RunState {
        var entries: [SubtitleOCRCheckpoint.Entry] = []
        var lines = 0
        var fraction = 0.0
        var reportedFraction = -1.0
        var unsavedEntries = 0
        var lastSave = Date()
        var consecutiveFailures = 0
    }

    /// `source` produces the subtitles in order by calling its second argument, and reports
    /// how far it is (0...1) through its first.
    static func run<Picture>(_ request: Request,
                             source: (_ decodeProgress: @escaping (Double) -> Void,
                                      _ onItem: (Item<Picture>) throws -> Void) throws -> Void,
                             recognize: (Picture, CueContext) throws -> [RecognizedTextLine],
                             progress: ((SubtitleOCRProgress) -> Void)?,
                             isCancelled: () -> Bool) throws -> SubtitleDocument {
        // `source` is handed a closure that calls `recognize` and `isCancelled`; none of them
        // outlives this call.
        try withoutActuallyEscaping(recognize) { recognize in
            try withoutActuallyEscaping(isCancelled) { isCancelled in
                try runEscapable(request, source: source, recognize: recognize, progress: progress, isCancelled: isCancelled)
            }
        }
    }

    private static func runEscapable<Picture>(_ request: Request,
                                              source: (_ decodeProgress: @escaping (Double) -> Void,
                                                       _ onItem: (Item<Picture>) throws -> Void) throws -> Void,
                                              recognize: @escaping (Picture, CueContext) throws -> [RecognizedTextLine],
                                              progress: ((SubtitleOCRProgress) -> Void)?,
                                              isCancelled: @escaping () -> Bool) throws -> SubtitleDocument {
        let fingerprint = SubtitleOCRCheckpoint.fingerprint(mediaURL: request.mediaURL, trackNumber: request.trackNumber,
                                                            language: request.language, recognizerID: request.recognizerID)
        var earlier: [Int: SubtitleOCRCheckpoint.Entry] = [:]
        if let url = request.checkpointURL, let saved = SubtitleOCRCheckpoint.load(from: url, fingerprint: fingerprint) {
            for entry in saved.entries { earlier[entry.index] = entry }
        }
        // What an earlier attempt read, by subtitle index.
        let known = earlier

        let state = RunState()
        let report: () -> Void = {
            state.reportedFraction = state.fraction
            progress?(SubtitleOCRProgress(fraction: min(1, max(0, state.fraction)), lines: state.lines))
        }
        let save: () -> Void = {
            guard let url = request.checkpointURL, state.unsavedEntries > 0 else { return }
            // Entries of an earlier attempt that this one has not reached yet are kept as well.
            var merged = known
            for entry in state.entries { merged[entry.index] = entry }
            let checkpoint = SubtitleOCRCheckpoint(fingerprint: fingerprint,
                                                   entries: merged.values.sorted { $0.index < $1.index })
            try? checkpoint.save(to: url)
            state.unsavedEntries = 0
            state.lastSave = Date()
        }

        if isCancelled() { throw SubtitleError.cancelled }
        report()
        do {
            try source({ fraction in
                guard fraction.isFinite, fraction > state.fraction else { return }
                state.fraction = fraction
                if fraction >= 1 || fraction - state.reportedFraction >= 0.01 { report() }
            }, { item in
                if isCancelled() { throw SubtitleError.cancelled }
                var text = ""
                if let saved = known[item.index], abs(saved.start - item.start) < 0.0005 {
                    // Read by an earlier attempt: not recognised again.
                    text = saved.text
                } else if let (picture, other) = pictures(of: item) {
                    let context = CueContext(index: item.index, start: item.start, end: item.end,
                                             trackNumber: request.trackNumber, language: request.language)
                    do {
                        var lines = try recognize(picture, context)
                        // Little or nothing read: the subtitle's other picture may do better. It
                        // only replaces the first answer when the recogniser is surer of it.
                        if needsSecondLook(lines), let second = other?(), !isCancelled(),
                           let again = try? recognize(second, context), readability(again) > readability(lines) {
                            lines = again
                        }
                        text = OCRTextAssembler.cleaned(OCRTextAssembler.text(from: lines), language: request.language)
                        state.consecutiveFailures = 0
                    } catch let error as SubtitleError where error == .cancelled {
                        throw error
                    } catch is CancellationError {
                        throw SubtitleError.cancelled
                    } catch {
                        // One picture that cannot be read is left out; several in a row mean the
                        // recogniser does not work at all.
                        state.consecutiveFailures += 1
                        if state.consecutiveFailures >= consecutiveFailureLimit {
                            throw ReadError.recognitionFailed(message(for: error))
                        }
                        return
                    }
                    state.unsavedEntries += 1
                }
                state.entries.append(SubtitleOCRCheckpoint.Entry(index: item.index, start: item.start, end: item.end, text: text))
                if !text.isEmpty {
                    state.lines += 1
                    report()
                }
                if state.unsavedEntries >= 16 || (state.unsavedEntries > 0 && Date().timeIntervalSince(state.lastSave) >= 2) {
                    save()
                }
            })
        } catch {
            save()
            throw error
        }

        state.fraction = 1
        report()
        let ordered = state.entries.sorted { $0.index < $1.index }
        var document = OCRTextAssembler.document(from: ordered.map { (start: $0.start, end: $0.end, text: $0.text) })
        guard !document.cues.isEmpty else {
            // Nothing readable: a retry reads the pictures again instead of repeating this answer.
            if let url = request.checkpointURL { try? FileManager.default.removeItem(at: url) }
            throw ReadError.noText
        }
        if document.language == nil { document.language = request.language }
        if document.title == nil { document.title = request.title }

        if let cacheURL = request.cacheURL {
            do {
                try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(document).write(to: cacheURL, options: .atomic)
                if let url = request.checkpointURL { try? FileManager.default.removeItem(at: url) }
            } catch {
                // The result could not be cached: keep the partial-progress file, so the next
                // reading is quick all the same.
                state.unsavedEntries = max(state.unsavedEntries, 1)
                save()
            }
        } else {
            state.unsavedEntries = max(state.unsavedEntries, 1)
            save()
        }
        return document
    }

    /// The picture to recognise first and, when there is one, how to get the other. A subtitle
    /// whose first picture is empty starts with its second one. nil: nothing visible.
    private static func pictures<Picture>(of item: Item<Picture>) -> (first: Picture, other: (() -> Picture?)?)? {
        if let first = item.picture() { return (first, item.secondPicture) }
        if let second = item.secondPicture?() { return (second, nil) }
        return nil
    }

    private static func message(for error: Error) -> String {
        if let localized = error as? LocalizedError, let text = localized.errorDescription, !text.isEmpty { return text }
        return String(describing: error)
    }
}

// MARK: - Recognition language

/// Which recognition language to ask a recogniser for.
public enum SubtitleOCRLanguage {
    /// The entry of `supported` (the recogniser's own language identifiers, e.g. "en-US",
    /// "fr-FR", "zh-Hans") that matches the track's language (English when the track does not
    /// say). nil when the recogniser does not list that language: use its automatic detection.
    public static func recognitionLanguages(for language: LanguageCode?, supported: [String]) -> [String]? {
        let wanted = language ?? .english
        let raw = wanted.rawValue.replacingOccurrences(of: "_", with: "-").lowercased()
        if let exact = supported.first(where: { $0.lowercased() == raw }) { return [exact] }
        let primary = wanted.primary
        guard !primary.isEmpty, let match = supported.first(where: { LanguageCode($0).primary == primary }) else { return nil }
        return [match]
    }
}

// MARK: - Boxes

extension RecognizedTextLine {
    /// A line whose box is given with the origin at the BOTTOM-left of the picture (Apple's
    /// Vision reports boxes that way); the result uses the top-left origin of this type.
    public static func fromBottomLeftBox(text: String, x: Double, y: Double, width: Double, height: Double,
                                         confidence: Double) -> RecognizedTextLine {
        func unit(_ value: Double) -> Double { value.isFinite ? min(1, max(0, value)) : 0 }
        return RecognizedTextLine(text: text, minX: unit(x), minY: unit(1 - (y + height)),
                                  maxX: unit(x + width), maxY: unit(1 - y), confidence: confidence)
    }
}
