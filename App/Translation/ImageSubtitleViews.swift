import SwiftUI
import TranslationKit

// OWNER: translation agent (image subtitles, docs/IMAGE-SUBTITLES.md).
// What the Translate sheet and the batch sheet show while the text of an image subtitle track
// (PGS / VobSub) is read from its pictures, and the note afterwards. Wording: ImageSubtitleWording.

/// The reading stage: percentage, lines read so far, the on-device note and (in the Translate
/// sheet) Cancel.
struct ImageSubtitleReadingView: View {
    let progress: SubtitleOCRProgress?
    /// nil: no Cancel button here (the batch sheet has its own in the bottom bar).
    var onCancel: (() -> Void)? = nil

    var body: some View {
        let fraction = progress?.fraction ?? 0
        VStack(alignment: .leading, spacing: Spacing.sm) {
            SectionLabel("Reading subtitles", trailing: ImageSubtitleWording.percent(fraction))
            PixelProgressBar(value: fraction, height: 8)
                .accessibilityLabel("Reading progress")
                .accessibilityIdentifier(AX.ImageSubtitles.readingProgress)
            Text(verbatim: ImageSubtitleWording.readingLine(progress))
                .font(Typo.mono).foregroundStyle(Palette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(AX.ImageSubtitles.readingLabel)
            Text(verbatim: ImageSubtitleWording.onDeviceNote)
                .font(Typo.reading).foregroundStyle(Palette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(AX.ImageSubtitles.onDeviceNote)
            if let onCancel {
                Button { onCancel() } label: {
                    Text("Cancel").frame(maxWidth: .infinity)
                }
                .buttonStyle(PixelButtonStyle(kind: .secondary))
                .accessibilityHint("Stops reading. The lines read so far are kept.")
                .accessibilityIdentifier(AX.ImageSubtitles.cancelReading)
            }
        }
    }
}

/// After Cancel: what was read is kept, and "Continue reading" goes on from there.
struct ImageSubtitleStoppedView: View {
    let progress: SubtitleOCRProgress?
    let onContinue: () -> Void

    var body: some View {
        TranslationBanner(glyph: .info, message: ImageSubtitleWording.stoppedLine(progress), tint: Palette.textTertiary,
                          accessibilityID: AX.ImageSubtitles.readingStopped) {
            Button { onContinue() } label: {
                Label { Text("Continue reading") } icon: { PixelIcon(.play, size: 16) }
            }
            .buttonStyle(PixelButtonStyle(kind: .primary, compact: true))
            .frame(minHeight: Spacing.touch)
            .accessibilityHint("Goes on from the lines that were already read.")
            .accessibilityIdentifier(AX.ImageSubtitles.continueReading)
        }
    }
}

/// "Read from images — a few characters may be misread."
struct ImageSubtitleNote: View {
    var body: some View {
        Text(verbatim: ImageSubtitleWording.readFromImagesNote)
            .font(Typo.reading).foregroundStyle(Palette.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier(AX.ImageSubtitles.note)
    }
}
