import Foundation

// From what a text recogniser returns for the pictures of an image subtitle track to subtitle
// text and a SubtitleDocument. Pure text work: the recogniser itself (Apple's Vision in the
// iPhone app) lives outside this package.

/// One line returned by a text recogniser. The box is normalised 0...1 with the origin at the
/// TOP-left of the picture (callers convert from Vision's bottom-left origin).
public struct RecognizedTextLine: Sendable, Equatable {
    public var text: String
    public var minX: Double, minY: Double, maxX: Double, maxY: Double
    public var confidence: Double

    public init(text: String, minX: Double, minY: Double, maxX: Double, maxY: Double, confidence: Double) {
        self.text = text
        self.minX = minX
        self.minY = minY
        self.maxX = maxX
        self.maxY = maxY
        self.confidence = confidence
    }
}

public enum OCRTextAssembler {
    /// Lines of one cue → its text: rows ordered top to bottom, pieces of one row left to right
    /// and joined by a space, rows joined by "\n"; then `cleaned`.
    public static func text(from lines: [RecognizedTextLine]) -> String {
        text(from: lines, language: nil)
    }

    /// The same with the language of the text: the pieces of a row are ordered right to left for
    /// right-to-left languages, and `cleaned` gets the language.
    public static func text(from lines: [RecognizedTextLine], language: LanguageCode?) -> String {
        struct Row {
            var top: Double
            var bottom: Double
            var pieces: [RecognizedTextLine]
        }
        let usable = lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        var rows: [Row] = []
        // Tall pieces first, so a row's vertical extent is settled before small pieces (a dash, a
        // note sign) are matched against it.
        for line in usable.sorted(by: { ($0.maxY - $0.minY) > ($1.maxY - $1.minY) }) {
            let top = min(line.minY, line.maxY), bottom = max(line.minY, line.maxY)
            let middle = (top + bottom) / 2
            var best: Int?
            var bestOverlap = 0.0
            for (i, row) in rows.enumerated() {
                let overlap = min(bottom, row.bottom) - max(top, row.top)
                let smaller = min(bottom - top, row.bottom - row.top)
                // Same row: the boxes share at least half of the smaller one's height, or the
                // piece's middle lies inside the row.
                let same = smaller > 0 ? overlap >= 0.5 * smaller : (middle >= row.top && middle <= row.bottom)
                if same, best == nil || overlap > bestOverlap {
                    best = i
                    bestOverlap = overlap
                }
            }
            if let best {
                rows[best].pieces.append(line)
            } else {
                rows.append(Row(top: top, bottom: bottom, pieces: [line]))
            }
        }
        rows.sort { ($0.top, $0.bottom) < ($1.top, $1.bottom) }
        let rightToLeft = language?.isRightToLeft ?? false
        let text = rows.map { row in
            row.pieces
                .sorted { rightToLeft ? $0.maxX > $1.maxX : $0.minX < $1.minX }
                .map { $0.text.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ") }
                .joined(separator: " ")
        }.joined(separator: "\n")
        return cleaned(text, language: language)
    }

    /// Conservative fixes for subtitle OCR: trims, collapses spaces, "|" → "I", stray
    /// leading/trailing punctuation debris, "l" standing alone as a word → "I" (English only),
    /// music-note look-alikes left as they are. Never invents text.
    public static func cleaned(_ text: String, language: LanguageCode?) -> String {
        let english = language?.primary == "en"
        var rows: [String] = []
        for rawRow in text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true) {
            var words = rawRow.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\u{00A0}" || $0 == "\u{3000}" })
                .map { String($0).replacingOccurrences(of: "|", with: "I").replacingOccurrences(of: "¦", with: "I") }
            // Specks the recogniser turned into symbols, at either end of the row.
            while let first = words.first, isDebris(first, leading: true) { words.removeFirst() }
            while let last = words.last, isDebris(last, leading: false) { words.removeLast() }
            if english { words = words.map(fixLoneL) }
            let row = words.joined(separator: " ")
            if !row.isEmpty { rows.append(row) }
        }
        return rows.joined(separator: "\n")
    }

    /// Recognised cues → a document: cues with empty text dropped; a cue directly following
    /// (gap ≤ 0.1 s) another with identical text is merged into it (PGS fades and re-draws);
    /// ids "o1", "o2", … in order; `format` = .srt.
    public static func document(from cues: [(start: TimeInterval, end: TimeInterval, text: String)]) -> SubtitleDocument {
        var merged: [(start: TimeInterval, end: TimeInterval, text: String)] = []
        let ordered = cues.enumerated().sorted { a, b in (a.element.start, a.offset) < (b.element.start, b.offset) }.map(\.element)
        for cue in ordered {
            let text = cue.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, cue.start.isFinite, cue.end.isFinite else { continue }
            if let last = merged.last, last.text == text, cue.start - last.end <= 0.1 {
                merged[merged.count - 1].end = max(last.end, cue.end)
            } else {
                merged.append((cue.start, max(cue.start, cue.end), text))
            }
        }
        let result = merged.enumerated().map { i, cue in
            SubtitleCue(id: "o\(i + 1)", index: i, start: cue.start, end: cue.end, text: cue.text)
        }
        return SubtitleDocument(format: .srt, cues: result)
    }

    // MARK: Cleaning

    /// Characters that never stand alone at the edge of a subtitle row.
    private static let debris: Set<Character> = ["_", "~", "^", "`", "´", "¨", "¸", "°", "·", "•", "\\", "=", "+", "<", ">", "{", "}", "¬", "¯"]
    /// Punctuation that cannot START a row on its own.
    private static let leadingDebris: Set<Character> = [",", ";", ":"]

    private static func isDebris(_ word: String, leading: Bool) -> Bool {
        guard !word.isEmpty, word.count <= 2 else { return false }
        if word.allSatisfy({ debris.contains($0) }) { return true }
        // A lone "," ";" ":" before the text is a speck (full stops are left: ". . . and then").
        return leading && word.count == 1 && leadingDebris.contains(word.first!)
    }

    /// "l" alone, or before 'm / 'll / 've / 'd / 's, is a capital I the recogniser misread:
    /// "l am", "(l think", "l'm", "- l'll go."
    private static func fixLoneL(_ word: String) -> String {
        var characters = Array(word)
        // Opening punctuation before the word stays.
        var start = 0
        while start < characters.count, "\"'“‘«([-–—…¿¡".contains(characters[start]) { start += 1 }
        guard start < characters.count, characters[start] == "l" else { return word }
        let rest = String(characters[(start + 1)...]).lowercased()
        let endings = ["'m", "'ll", "'ve", "'d", "’m", "’ll", "’ve", "’d"]
        let alone = rest.allSatisfy { ".,!?;:…\"'”’»)]-–—".contains($0) }
        let contraction = endings.contains { rest.hasPrefix($0) && !(rest.dropFirst($0.count).first?.isLetter ?? false) }
        guard alone || contraction else { return word }
        characters[start] = "I"
        return String(characters)
    }
}
