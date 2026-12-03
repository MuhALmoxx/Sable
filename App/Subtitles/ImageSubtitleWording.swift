import Foundation
import TranslationKit

// OWNER: translation agent (image subtitles, docs/IMAGE-SUBTITLES.md).

/// The text shown while and after an image subtitle track (PGS / VobSub) is read, in the
/// Translate sheet and in the batch sheet.
enum ImageSubtitleWording {
    /// Under the progress while the pictures are read.
    static let onDeviceNote = "Text recognition runs on this iPhone. Nothing is sent."

    /// Shown once the text of an image track has been read.
    static let readFromImagesNote = "Read from images — a few characters may be misread."

    /// "34 %".
    static func percent(_ fraction: Double) -> String {
        let clamped = fraction.isFinite ? min(1, max(0, fraction)) : 0
        return "\(Int((clamped * 100).rounded())) %"
    }

    /// "1 line" / "212 lines".
    static func lines(_ count: Int) -> String {
        count == 1 ? "1 line" : "\(max(0, count)) lines"
    }

    /// "34 % · 212 lines".
    static func amount(_ progress: SubtitleOCRProgress) -> String {
        "\(percent(progress.fraction)) · \(lines(progress.lines))"
    }

    /// "Reading the subtitles from images… 34 % · 212 lines".
    static func readingLine(_ progress: SubtitleOCRProgress?) -> String {
        "Reading the subtitles from images… \(amount(progress ?? .zero))"
    }

    /// What the Translate sheet says after Cancel.
    static func stoppedLine(_ progress: SubtitleOCRProgress?) -> String {
        let read = progress?.lines ?? 0
        guard read > 0 else { return "Reading stopped. Continue reading to go on." }
        return "Reading stopped. \(lines(read)) read so far \(read == 1 ? "is" : "are") kept — Continue reading goes on from there."
    }

    /// A video of a batch whose pictures are being read: "Reading from images · 34 % · 212 lines".
    static func batchRowLine(_ progress: SubtitleOCRProgress) -> String {
        "Reading from images · \(amount(progress))"
    }
}
