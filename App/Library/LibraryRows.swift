import SwiftUI
import UIKit
import LibraryKit

// OWNER: library agent.

/// 16:9 thumbnail with a 1-px border; a film glyph while none exists.
struct LibraryThumbnail: View {
    let image: UIImage?

    var body: some View {
        Color.clear
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .background(Palette.surface)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    PixelIcon(.film, size: 22, color: Palette.textTertiary)
                }
            }
            .clipped()
            .overlay(Rectangle().stroke(Palette.border, lineWidth: 1))
            .accessibilityHidden(true)
    }
}

/// Title text that switches to IBM Plex Sans Arabic (right-to-left) for Arabic titles.
struct LibraryTitleText: View {
    let title: String
    var lineLimit = 2

    var body: some View {
        if LibraryFormat.containsArabic(title) {
            // Inside the right-to-left environment "leading" is the right edge.
            Text("\u{200F}" + title)
                .font(Typo.arabic)
                .foregroundStyle(Palette.textPrimary)
                .lineLimit(lineLimit)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .environment(\.layoutDirection, .rightToLeft)
        } else {
            Text(title)
                .font(Typo.headline)
                .foregroundStyle(Palette.textPrimary)
                .lineLimit(lineLimit)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// "12:31 · [MKV] · Played 2 days ago", wrapping to a stack at large text sizes.
struct LibraryMetaLine: View {
    let item: MediaItem

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { parts(separated: true) }
            VStack(alignment: .leading, spacing: 4) { parts(separated: false) }
        }
    }

    @ViewBuilder
    private func parts(separated: Bool) -> some View {
        Text(item.duration.map(LibraryFormat.clock) ?? "--:--")
            .font(Typo.mono)
            .foregroundStyle(Palette.textSecondary)
            .lineLimit(1)
        if separated { dot }
        PixelTag(LibraryFormat.containerTag(item), tint: Palette.textTertiary)
        if let played = item.lastPlayedAt {
            if separated { dot }
            Text(LibraryFormat.lastPlayed(played))
                .font(Typo.callout)
                .foregroundStyle(Palette.textTertiary)
                .lineLimit(1)
        }
    }

    private var dot: some View {
        Text("·").font(Typo.callout).foregroundStyle(Palette.textTertiary)
    }
}

/// Thin watch-progress bar plus the "Resume 12:31" hint.
struct LibraryProgressInfo: View {
    let item: MediaItem
    let showResumeHint: Bool

    var body: some View {
        let fraction = item.progressFraction
        if fraction > 0 || (showResumeHint && LibraryFormat.resumePosition(item) != nil) {
            VStack(alignment: .leading, spacing: 4) {
                if showResumeHint, let position = LibraryFormat.resumePosition(item) {
                    Text("Resume \(LibraryFormat.clock(position))")
                        .font(Typo.callout)
                        .foregroundStyle(Palette.textSecondary)
                } else if item.playback.completed {
                    Text("Watched")
                        .font(Typo.callout)
                        .foregroundStyle(Palette.textTertiary)
                }
                if fraction > 0 {
                    PixelProgressBar(value: fraction, height: 3)
                        .accessibilityHidden(true)
                }
            }
        }
    }
}

/// A row's part in select mode (nil outside it).
struct LibraryRowSelection: Equatable {
    var isSelected: Bool
    /// A video whose file is missing cannot be selected.
    var isSelectable: Bool = true
}

/// The square check drawn on rows and cards in select mode.
struct LibrarySelectionMark: View {
    let selection: LibraryRowSelection

    var body: some View {
        ZStack {
            Rectangle().fill(selection.isSelected ? Palette.accent : Palette.background)
            Rectangle().stroke(borderColor, lineWidth: 1)
            if selection.isSelected { PixelIcon(.check, size: 14, color: Palette.onAccent) }
        }
        .frame(width: 22, height: 22)
        .accessibilityHidden(true)
    }

    private var borderColor: Color {
        if selection.isSelected { return Palette.accent }
        return selection.isSelectable ? Palette.borderStrong : Palette.border
    }
}

/// Accessibility text shared by the list row and the grid cell.
enum LibraryRowAccessibility {
    static func label(for item: MediaItem, isMissing: Bool) -> String {
        let base = LibraryFormat.accessibilityLabel(for: item)
        return isMissing ? "\(base), file missing" : base
    }

    static func hint(isMissing: Bool, selection: LibraryRowSelection?) -> String {
        guard let selection else { return isMissing ? "The video file is missing" : "Plays the video" }
        if !selection.isSelectable { return "The video file is missing, so it cannot be selected" }
        return selection.isSelected ? "Removes the video from the selection" : "Adds the video to the selection"
    }
}

/// One library list row: thumbnail left, text right. The whole row plays the video (in select
/// mode it toggles the check instead). `isMissing`: the file is gone from the Sable folder.
struct LibraryRow: View {
    let item: MediaItem
    let thumbnail: UIImage?
    let showResumeHint: Bool
    var isMissing: Bool = false
    var selection: LibraryRowSelection? = nil
    let onPlay: () -> Void

    @ScaledMetric(relativeTo: .body) private var thumbnailWidth: CGFloat = 128

    var body: some View {
        Button(action: onPlay) {
            HStack(alignment: .top, spacing: Spacing.sm) {
                if let selection {
                    LibrarySelectionMark(selection: selection)
                        .padding(.top, Spacing.xxs)
                }
                LibraryThumbnail(image: thumbnail)
                    .frame(width: min(thumbnailWidth, 180))
                    .opacity(isMissing ? 0.35 : 1)
                VStack(alignment: .leading, spacing: Spacing.xxs + 2) {
                    LibraryTitleText(title: item.title)
                        .opacity(isMissing ? 0.7 : 1)
                    if isMissing {
                        PixelTag("Missing", tint: Palette.danger)
                    }
                    LibraryMetaLine(item: item)
                        .opacity(isMissing ? 0.7 : 1)
                    LibraryProgressInfo(item: item, showResumeHint: showResumeHint)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, Spacing.xs)
            .frame(minHeight: Spacing.touch)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(LibraryRowAccessibility.label(for: item, isMissing: isMissing))
        .accessibilityValue(isMissing ? "Missing" : "")
        .accessibilityHint(LibraryRowAccessibility.hint(isMissing: isMissing, selection: selection))
        .accessibilityAddTraits(selection?.isSelected == true ? .isSelected : [])
        .accessibilityIdentifier(AX.Library.item(item.title))
    }
}

/// Compact grid cell: thumbnail on top, title and meta below.
struct LibraryGridCell: View {
    let item: MediaItem
    let thumbnail: UIImage?
    let showResumeHint: Bool
    var isMissing: Bool = false
    var selection: LibraryRowSelection? = nil
    let onPlay: () -> Void

    var body: some View {
        Button(action: onPlay) {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                ZStack(alignment: .bottom) {
                    LibraryThumbnail(image: thumbnail)
                        .opacity(isMissing ? 0.35 : 1)
                    if item.progressFraction > 0 {
                        PixelProgressBar(value: item.progressFraction, height: 3)
                            .padding(1)
                            .accessibilityHidden(true)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if let selection {
                        LibrarySelectionMark(selection: selection)
                            .padding(Spacing.xxs)
                    }
                }
                LibraryTitleText(title: item.title, lineLimit: 2)
                    .opacity(isMissing ? 0.7 : 1)
                HStack(spacing: 6) {
                    Text(item.duration.map(LibraryFormat.clock) ?? "--:--")
                        .font(Typo.mono)
                        .foregroundStyle(Palette.textSecondary)
                        .lineLimit(1)
                    PixelTag(LibraryFormat.containerTag(item), tint: Palette.textTertiary)
                    if isMissing {
                        PixelTag("Missing", tint: Palette.danger)
                    }
                }
                if showResumeHint, let position = LibraryFormat.resumePosition(item) {
                    Text("Resume \(LibraryFormat.clock(position))")
                        .font(Typo.callout)
                        .foregroundStyle(Palette.textSecondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(LibraryRowAccessibility.label(for: item, isMissing: isMissing))
        .accessibilityValue(isMissing ? "Missing" : "")
        .accessibilityHint(LibraryRowAccessibility.hint(isMissing: isMissing, selection: selection))
        .accessibilityAddTraits(selection?.isSelected == true ? .isSelected : [])
        .accessibilityIdentifier(AX.Library.item(item.title))
    }
}

/// Progress/error row for one file being imported.
struct ImportJobRow: View {
    let job: ImportCoordinator.Job
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.sm) {
            PixelIcon(glyph, size: 18, color: tint)
                .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: Spacing.xxs + 2) {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                    Text(job.fileName)
                        .font(Typo.bodyMedium)
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: Spacing.xs)
                    Text(job.phase.label.uppercased())
                        .font(Typo.micro)
                        .tracking(1)
                        .foregroundStyle(tint)
                }
                switch job.phase {
                case let .failed(message), let .warning(message):
                    Text(message)
                        .font(Typo.reading)
                        .foregroundStyle(Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                default:
                    PixelProgressBar(value: job.phase.fraction, height: 3)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityElement(children: .combine)
            if case .failed = job.phase {
                PixelIconButton(.close, label: "Dismiss", size: 12, action: onDismiss)
            } else if case .warning = job.phase {
                PixelIconButton(.close, label: "Dismiss", size: 12, action: onDismiss)
            }
        }
        .padding(.vertical, Spacing.xs)
        .accessibilityIdentifier(AX.Library.importJob)
    }

    private var glyph: PixelGlyph {
        switch job.phase {
        case .failed: return .warning
        case .warning: return .info
        case .done: return .check
        default: return .importFile
        }
    }

    private var tint: Color {
        switch job.phase {
        case .failed: return Palette.danger
        case .done: return Palette.success
        case .warning: return Palette.textSecondary
        default: return Palette.accent
        }
    }
}
