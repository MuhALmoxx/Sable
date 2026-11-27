import SwiftUI

// OWNER: translation agent (batch translation, docs/FILES-AND-BATCH.md Part 2).

/// The bar under the library while videos are being selected: "N selected", Select all,
/// Translate… (the one primary action) and Done.
struct LibrarySelectionBar: View {
    /// Every selected video, also the ones a search hides right now.
    let selectedCount: Int
    /// "Select all" would add something: a video that is shown (and not missing) is not selected yet.
    let canSelectAll: Bool
    let onSelectAll: () -> Void
    let onTranslate: () -> Void
    let onDone: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Palette.border).frame(height: 1)
            // One row normally; two at large text sizes.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spacing.xs) {
                    countLabel
                    Spacer(minLength: Spacing.xs)
                    selectAllButton
                    translateButton
                    doneButton
                }
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: Spacing.xs) {
                        countLabel
                        Spacer(minLength: Spacing.xs)
                        doneButton
                    }
                    HStack(spacing: Spacing.xs) {
                        selectAllButton
                        translateButton
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(.horizontal, Spacing.md)
            .padding(.vertical, Spacing.xxs)
        }
        .background(Palette.surface.ignoresSafeArea(edges: .bottom))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AX.LibrarySelection.bar)
    }

    private var countLabel: some View {
        Text(verbatim: "\(selectedCount) selected")
            .font(Typo.bodyMedium)
            .foregroundStyle(Palette.textPrimary)
            .lineLimit(1)
            .accessibilityIdentifier(AX.LibrarySelection.count)
    }

    private var selectAllButton: some View {
        Button("Select all") { onSelectAll() }
            .buttonStyle(PixelButtonStyle(kind: .ghost, compact: true))
            .frame(minHeight: Spacing.touch)
            .disabled(!canSelectAll)
            .accessibilityHint("Selects every video shown")
            .accessibilityIdentifier(AX.LibrarySelection.selectAll)
    }

    private var translateButton: some View {
        Button { onTranslate() } label: {
            HStack(spacing: Spacing.xs) {
                PixelIcon(.translate, size: 14)
                Text("Translate…")
            }
        }
        .buttonStyle(PixelButtonStyle(kind: .primary, compact: true))
        .frame(minHeight: Spacing.touch)
        .disabled(selectedCount == 0)
        .accessibilityLabel("Translate the selected videos")
        .accessibilityHint("Opens the batch translation sheet")
        .accessibilityIdentifier(AX.LibrarySelection.translate)
    }

    private var doneButton: some View {
        Button("Done") { onDone() }
            .buttonStyle(PixelButtonStyle(kind: .secondary, compact: true))
            .frame(minHeight: Spacing.touch)
            .accessibilityLabel("Done selecting")
            .accessibilityIdentifier(AX.LibrarySelection.done)
    }
}
