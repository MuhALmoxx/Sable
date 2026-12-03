import SwiftUI
import SubtitleKit
import LibraryKit
import TranslationKit

// OWNER: translation agent (batch translation, docs/FILES-AND-BATCH.md Part 2).
// Presented from the library: review -> (reading -> confirmation) -> progress. Provider picker,
// confirmation, privacy note and account banners are the Translate sheet's own views
// (TranslationSharedViews.swift).

struct BatchTranslationSheet: View {
    let onStarted: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var model: BatchTranslationSheetModel

    init(services: AppServices, request: BatchSheetRequest, onStarted: @escaping () -> Void = {}) {
        self.onStarted = onStarted
        _model = State(initialValue: BatchTranslationSheetModel(services: services, request: request))
    }

    var body: some View {
        let screen = model.screen
        PixelSheet(title: "Batch translation", subtitle: subtitle(screen), onClose: { dismiss() }) {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: Spacing.lg) {
                        content(screen)
                    }
                    .padding(.horizontal, Spacing.md)
                    .padding(.vertical, Spacing.lg)
                }
                .scrollIndicators(.hidden)
                bottomBar(screen)
            }
        }
        .overlay {
            if model.showingPlanNotice {
                ChatGPTPlanNotice { model.dismissPlanNotice() }
            }
        }
        .modifier(AppleTranslationHost(broker: model.service.appleBroker))
        .task { await model.onAppear() }
        .onDisappear { model.coordinator.sheetDisappeared() }
        .onChange(of: model.batchStarted) { _, started in
            if started { onStarted() }
        }
        .sheet(isPresented: Bindable(model).showingKeyEntry) {
            ClaudeKeySheet(service: model.service, onSaved: { model.keySaved() })
        }
        // A container, like TrackSheet: without this the sheet's identifier replaces the
        // identifiers of its direct children (the bottom bar's buttons, the progress label).
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AX.Batch.sheet)
    }

    private func subtitle(_ screen: BatchTranslationSheetModel.Screen) -> String? {
        switch screen {
        case .replace, .review, .reading, .confirm:
            return BatchFormat.videos(model.entries.count) + " selected"
        case .progress:
            guard let queue = model.coordinator.queue else { return nil }
            return "English to Arabic · \(model.service.descriptor(for: queue.settings.providerID).displayName)"
        case .empty:
            return nil
        }
    }

    @ViewBuilder
    private func content(_ screen: BatchTranslationSheetModel.Screen) -> some View {
        switch screen {
        case .replace:
            replaceContent
        case .review:
            reviewContent
        case .reading:
            BatchReadingView(progress: model.coordinator.readingProgress, imageProgress: model.coordinator.readingDetail)
        case .confirm:
            confirmContent
        case .progress:
            progressContent
        case .empty:
            PixelMessage(glyph: .translate, title: "No batch",
                         message: "Select videos in the library, then choose Translate… to translate their subtitles together.")
        }
    }

    // MARK: Replace an unfinished batch

    private var replaceContent: some View {
        let left = model.coordinator.queue?.totals.remaining ?? 0
        return VStack(alignment: .leading, spacing: Spacing.sm) {
            SectionLabel("A batch is unfinished")
            Text(verbatim: "\(BatchFormat.videos(left)) of the current batch \(left == 1 ? "is" : "are") not translated yet. Starting a new batch replaces it; the videos it finished keep their translations.")
                .font(Typo.reading).foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Spacing.sm) {
                Button("View current batch") { model.keepCurrentBatch() }
                    .buttonStyle(PixelButtonStyle(kind: .secondary))
                    .accessibilityIdentifier(AX.Batch.keepCurrent)
                Button { model.confirmReplace() } label: {
                    Text("Replace it").frame(maxWidth: .infinity)
                }
                .buttonStyle(PixelButtonStyle(kind: .primary))
                .accessibilityHint("Stops the current batch and reviews the selected videos.")
                .accessibilityIdentifier(AX.Batch.replace)
            }
        }
        .padding(Spacing.sm)
        .pixelPanel(fill: Palette.surface, border: Palette.borderStrong)
    }

    // MARK: Review

    @ViewBuilder private var reviewContent: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            SectionLabel("Videos", trailing: "\(model.includedCount) of \(model.entries.count) included")
            ForEach(model.entries) { entry in
                BatchReviewRow(entry: entry,
                               onToggle: { model.toggleIncluded(entry.id) },
                               onSelectSource: { model.selectSource($0, for: entry.id) })
            }
            Text("Each video is translated from its own subtitles. Tap a track to choose another one.")
                .font(Typo.reading).foregroundStyle(Palette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        TranslationTargetSection()
        TranslationProviderSection(service: model.service, providerID: model.providerID,
                                   onSelectProvider: { model.selectProvider($0) },
                                   onAddKey: { model.showingKeyEntry = true },
                                   onSelectClaudeModel: { model.selectClaudeModel($0) },
                                   onSelectChatGPTModel: { model.selectChatGPTModel($0) })
        VStack(alignment: .leading, spacing: Spacing.xs) {
            SectionLabel("Options")
            PixelCheckRow(title: "Skip videos that already have an Arabic translation",
                          detail: skipDetail,
                          isOn: Bindable(model).skipExisting, accessibilityID: AX.Batch.skipExisting)
        }
        if let problem = model.coordinator.startProblem {
            Text(problem)
                .font(Typo.reading).foregroundStyle(Palette.danger)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(AX.Translation.error)
        }
        TranslationPrivacyNote(providerID: model.providerID, subject: "each chosen track", job: "the batch")
    }

    private var skipDetail: String {
        guard model.skipExisting else {
            return "Off: every chosen video is translated again; its earlier result is discarded when its turn starts."
        }
        let translated = model.alreadyTranslatedCount
        if translated == 0 { return "None of the chosen videos has one yet." }
        return translated == 1 ? "1 chosen video has one and will be skipped." : "\(translated) chosen videos have one and will be skipped."
    }

    // MARK: Confirmation

    @ViewBuilder private var confirmContent: some View {
        if let confirmation = model.coordinator.pendingConfirmation {
            BatchConfirmationView(service: model.service, confirmation: confirmation,
                                  onCancel: { model.coordinator.cancelPreparation() },
                                  onConfirm: { model.coordinator.confirm() })
            TranslationPrivacyNote(providerID: confirmation.providerID, subject: "each chosen track", job: "the batch")
        }
    }

    // MARK: Progress

    @ViewBuilder private var progressContent: some View {
        if let queue = model.coordinator.queue {
            let totals = queue.totals
            VStack(alignment: .leading, spacing: Spacing.sm) {
                SectionLabel(BatchFormat.stateTitle(queue), trailing: "\(Int((totals.fraction * 100).rounded()))%")
                    .accessibilityIdentifier(AX.Batch.status)
                PixelProgressBar(value: totals.fraction, height: 8)
                    .accessibilityLabel("Batch progress")
                    .accessibilityIdentifier(AX.Batch.progress)
                Text(verbatim: BatchFormat.progressLine(totals))
                    .font(Typo.mono).foregroundStyle(Palette.textPrimary)
                    .accessibilityIdentifier(AX.Batch.progressLabel)
                if let confirmation = model.coordinator.pendingConfirmation {
                    BatchConfirmationView(service: model.service, confirmation: confirmation,
                                          onCancel: { model.coordinator.cancelPreparation() },
                                          onConfirm: { model.coordinator.confirm() })
                } else if model.coordinator.readingProgress != nil {
                    BatchReadingView(progress: model.coordinator.readingProgress, imageProgress: model.coordinator.readingDetail)
                } else {
                    pauseSection(queue)
                }
                Text(verbatim: note(queue))
                    .font(Typo.reading).foregroundStyle(Palette.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: Spacing.xs) {
                SectionLabel("Videos", trailing: "\(queue.settings.concurrency) at a time")
                ForEach(queue.items) { item in
                    BatchProgressRow(item: item, title: model.coordinator.title(for: item),
                                     reading: model.coordinator.imageReading[item.videoID],
                                     onRetry: { model.coordinator.retryFailed([item.videoID]) })
                }
            }
        }
    }

    private func note(_ queue: BatchQueue) -> String {
        switch queue.state {
        case .running, .paused:
            if queue.settings.providerID == AppleTranslationProvider.providerID {
                return "Keep Sable open while translating, with this sheet on screen: on-device translation pauses when it closes."
            }
            return "Keep Sable open while translating. You can close this sheet; finished lines are saved after every request."
        case .finished:
            return "The Arabic track of each finished video is in its subtitles menu. Original subtitles are unchanged."
        }
    }

    /// Why the batch is paused, with the same message and action the Translate sheet shows for
    /// account problems.
    @ViewBuilder
    private func pauseSection(_ queue: BatchQueue) -> some View {
        if queue.state == .paused, let pause = queue.pause {
            let message = BatchFormat.pauseText(pause)
            switch pause.reason {
            case .account:
                if pause.accountIssue == .planUsageLimitReached {
                    TranslationPlanLimitBanner(message: message, onResume: { model.coordinator.resume() })
                } else {
                    TranslationFailureBanner(message: message, retryTitle: "Resume", retryGlyph: .play,
                                             offersAPIKey: offersAPIKey(pause, queue: queue),
                                             onRetry: { model.coordinator.resume() },
                                             onAPIKey: { model.showingKeyEntry = true })
                }
            case .service:
                TranslationFailureBanner(message: message, retryTitle: "Resume", retryGlyph: .play,
                                         onRetry: { model.coordinator.resume() })
            case .user, .system, .hostClosed, .interrupted, .modelChanged:
                TranslationBanner(glyph: .info, message: message, tint: Palette.textTertiary,
                                  accessibilityID: AX.Batch.pauseMessage) { EmptyView() }
            }
        }
    }

    private func offersAPIKey(_ pause: BatchQueue.Pause, queue: BatchQueue) -> Bool {
        guard queue.settings.providerID == ClaudeTranslationProvider.providerID else { return false }
        return pause.accountIssue == .missingAPIKey || pause.accountIssue == .invalidAPIKey || pause.accountIssue == .quotaExceeded
    }

    // MARK: Bottom bar

    @ViewBuilder
    private func bottomBar(_ screen: BatchTranslationSheetModel.Screen) -> some View {
        switch screen {
        case .review:
            BatchBottomBar {
                Button { model.translateAll() } label: {
                    Label { Text(verbatim: "Translate all (\(model.includedCount))") } icon: { PixelIcon(.translate, size: 18) }
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(PixelButtonStyle(kind: .primary))
                .disabled(!model.canStart)
                .accessibilityHint("Reads the subtitles of every chosen video. Nothing is sent before you confirm.")
                .accessibilityIdentifier(AX.Batch.start)
            }
        case .reading:
            BatchBottomBar {
                Button { model.coordinator.cancelPreparation() } label: {
                    Text("Cancel").frame(maxWidth: .infinity)
                }
                .buttonStyle(PixelButtonStyle(kind: .secondary))
                .accessibilityIdentifier(AX.Batch.cancelReading)
            }
        case .progress:
            progressBar
        case .replace, .confirm, .empty:
            EmptyView()
        }
    }

    @ViewBuilder private var progressBar: some View {
        if let queue = model.coordinator.queue, model.coordinator.pendingConfirmation == nil {
            let failed = queue.totals.failed
            BatchBottomBar {
                HStack(spacing: Spacing.sm) {
                    switch queue.state {
                    case .running:
                        Button { model.coordinator.cancel() } label: {
                            Text("Cancel").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(PixelButtonStyle(kind: .secondary))
                        .accessibilityHint("Stops translating. Finished lines are kept so you can resume.")
                        .accessibilityIdentifier(AX.Batch.cancel)
                    case .paused:
                        if failed > 0 { retryFailedButton(failed, kind: .secondary) }
                        Button { model.coordinator.resume() } label: {
                            Label { Text("Resume") } icon: { PixelIcon(.play, size: 18) }
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(PixelButtonStyle(kind: .primary))
                        .disabled(model.coordinator.readingProgress != nil)
                        .accessibilityHint("Continues without redoing finished videos.")
                        .accessibilityIdentifier(AX.Batch.resume)
                    case .finished:
                        if failed > 0 { retryFailedButton(failed, kind: .primary) }
                        Button {
                            model.coordinator.discard()
                            dismiss()
                        } label: {
                            Text("Done").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(PixelButtonStyle(kind: failed > 0 ? .secondary : .primary))
                        .accessibilityHint("Closes the batch. Translations stay with their videos.")
                        .accessibilityIdentifier(AX.Batch.done)
                    }
                }
            }
        }
    }

    private func retryFailedButton(_ count: Int, kind: PixelButtonKind) -> some View {
        Button { model.coordinator.retryFailed() } label: {
            Text(verbatim: "Retry failed (\(count))").frame(maxWidth: .infinity)
        }
        .buttonStyle(PixelButtonStyle(kind: kind))
        .disabled(model.coordinator.readingProgress != nil)
        .accessibilityIdentifier(AX.Batch.retryFailed)
    }
}

// MARK: - Pieces

/// The action row pinned under the sheet's scrolling content.
struct BatchBottomBar<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            PixelDivider()
            VStack(alignment: .leading, spacing: Spacing.xs) {
                content()
            }
            .padding(.horizontal, Spacing.md)
            .padding(.vertical, Spacing.sm)
        }
        .background(Palette.background)
    }
}

/// "Reading subtitles 3 of 12", before anything is sent. While the current video's subtitles
/// are pictures (PGS / VobSub), `imageProgress` says how far their reading is.
struct BatchReadingView: View {
    let progress: (done: Int, total: Int)?
    var imageProgress: SubtitleOCRProgress? = nil

    var body: some View {
        let done = progress?.done ?? 0
        let total = progress?.total ?? 0
        // The video being read counts by how far its pictures are read.
        let current = done < total ? (imageProgress?.fraction ?? 0) : 0
        VStack(alignment: .leading, spacing: Spacing.sm) {
            SectionLabel("Reading subtitles")
            PixelProgressBar(value: total > 0 ? (Double(done) + current) / Double(total) : 0, height: 8)
                .accessibilityLabel("Reading subtitles")
            Text(verbatim: "Reading subtitles \(min(done + 1, max(total, 1))) of \(max(total, 1))")
                .font(Typo.mono).foregroundStyle(Palette.textPrimary)
                .accessibilityIdentifier(AX.Batch.reading)
            if let imageProgress {
                Text(verbatim: ImageSubtitleWording.readingLine(imageProgress))
                    .font(Typo.mono).foregroundStyle(Palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(AX.ImageSubtitles.readingLabel)
                Text(verbatim: ImageSubtitleWording.onDeviceNote)
                    .font(Typo.reading).foregroundStyle(Palette.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(AX.ImageSubtitles.onDeviceNote)
            }
            Text("Embedded tracks are extracted once. Nothing is sent yet.")
                .font(Typo.reading).foregroundStyle(Palette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// One confirmation for the whole batch: the totals, then the Translate sheet's own panel.
struct BatchConfirmationView: View {
    let service: TranslationService
    let confirmation: BatchConfirmation
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            Text(verbatim: BatchFormat.summary(confirmation))
                .font(Typo.reading).foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(AX.Batch.estimate)
            TranslationConfirmationPanel(service: service, providerID: confirmation.providerID, estimate: confirmation.estimate,
                                         leadingFacts: [TranslationFact(label: "Videos", value: "\(confirmation.videos)")],
                                         onCancel: onCancel, onConfirm: onConfirm)
        }
    }
}

/// One video in the review list: its title, the track that will be translated (a menu when the
/// video has more than one), and the switch that leaves it out.
struct BatchReviewRow: View {
    let entry: BatchTranslationSheetModel.Entry
    let onToggle: () -> Void
    let onSelectSource: (String) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.sm) {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                LibraryTitleText(title: entry.title, lineLimit: 2)
                sourceLine
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            includeSwitch
        }
        .padding(.leading, Spacing.sm)
        .padding(.vertical, Spacing.xs)
        .frame(maxWidth: .infinity, minHeight: Spacing.rowTall, alignment: .leading)
        .pixelPanel(fill: Palette.surfaceRaised, border: Palette.border)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AX.Batch.reviewItem(entry.title))
    }

    @ViewBuilder private var sourceLine: some View {
        if !entry.isLoaded {
            Text("Reading tracks…")
                .font(Typo.callout).foregroundStyle(Palette.textTertiary)
        } else if let reason = entry.unavailable {
            Text(verbatim: entry.unavailableDetail ?? BatchTranslationSheetModel.reasonText(reason))
                .font(Typo.callout).foregroundStyle(Palette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(AX.Batch.source(entry.title))
        } else if let source = entry.source {
            let label = BatchSourceChooser.label(for: source)
            if entry.candidates.count > 1 {
                Menu {
                    ForEach(entry.candidates) { track in
                        Button(BatchSourceChooser.label(for: track)) { onSelectSource(track.id) }
                    }
                } label: {
                    HStack(spacing: Spacing.xxs) {
                        Text(verbatim: label)
                            .font(Typo.callout).foregroundStyle(Palette.textSecondary)
                            .multilineTextAlignment(.leading)
                        PixelIcon(.chevronDown, size: 12, color: Palette.textSecondary)
                    }
                    .frame(minHeight: Spacing.touch, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Subtitles to translate: \(label)")
                .accessibilityHint("Chooses another subtitle track of this video")
                .accessibilityIdentifier(AX.Batch.source(entry.title))
            } else {
                Text(verbatim: label)
                    .font(Typo.callout).foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(AX.Batch.source(entry.title))
            }
            if entry.hasTranslation {
                PixelTag("AR ready", tint: Palette.textTertiary)
                    .accessibilityLabel("Already has an Arabic translation")
            }
        }
    }

    private var includeSwitch: some View {
        Button(action: onToggle) {
            PixelSwitch(isOn: entry.isIncluded, isEnabled: entry.isUsable)
                .frame(minWidth: Spacing.touch + Spacing.md, minHeight: Spacing.touch)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!entry.isUsable)
        .accessibilityLabel("Include \(entry.title)")
        .accessibilityValue(entry.isIncluded ? "On" : "Off")
        .accessibilityAddTraits(.isToggle)
        .accessibilityIdentifier(AX.Batch.include(entry.title))
    }
}

/// One video in the progress list. `reading`: how far the reading of its image subtitle track
/// is, while its turn is at that step.
struct BatchProgressRow: View {
    let item: BatchQueue.Item
    let title: String
    var reading: SubtitleOCRProgress? = nil
    let onRetry: () -> Void

    /// "Reading", or "Reading from images · 34 % · 212 lines" while pictures are read.
    private var stateText: String {
        if item.state == .reading, let reading { return ImageSubtitleWording.batchRowLine(reading) }
        return BatchFormat.stateText(item)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(alignment: .top, spacing: Spacing.sm) {
                PixelIcon(glyph, size: 16, color: tint)
                    .frame(width: Spacing.icon, height: Spacing.icon)
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    LibraryTitleText(title: title, lineLimit: 2)
                    if !item.sourceLabel.isEmpty {
                        Text(verbatim: item.sourceLabel)
                            .font(Typo.callout).foregroundStyle(Palette.textTertiary)
                    }
                    Text(verbatim: stateText)
                        .font(Typo.callout).foregroundStyle(tint)
                    if item.state == .translating || (item.state == .paused && item.completedLines > 0) {
                        PixelProgressBar(value: item.fraction, height: 3)
                    } else if item.state == .reading, let reading {
                        PixelProgressBar(value: reading.fraction, height: 3)
                    }
                    if item.state == .failed, let message = item.message {
                        Text(verbatim: message)
                            .font(Typo.reading).foregroundStyle(Palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityText)
            .accessibilityValue(BatchFormat.stateWord(item.state))
            .accessibilityIdentifier(AX.Batch.item(title))
            if item.state == .failed {
                Button { onRetry() } label: {
                    Label { Text("Retry") } icon: { PixelIcon(.reset, size: 16) }
                }
                .buttonStyle(PixelButtonStyle(kind: .secondary, compact: true))
                .frame(minHeight: Spacing.touch)
                .accessibilityLabel("Retry \(title)")
                .accessibilityIdentifier(AX.Batch.retry(title))
            }
        }
        .padding(Spacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .pixelPanel(fill: Palette.surfaceRaised, border: item.state == .failed ? Palette.danger.opacity(0.6) : Palette.border)
    }

    private var accessibilityText: String {
        var parts = [title, stateText]
        if item.state == .failed, let message = item.message { parts.append(message) }
        return parts.joined(separator: ", ")
    }

    private var glyph: PixelGlyph {
        switch item.state {
        case .waiting: return .timer
        case .reading: return .file
        case .translating: return .translate
        case .paused: return .pause
        case .done, .skipped: return .check
        case .failed: return .warning
        }
    }

    private var tint: Color {
        switch item.state {
        case .waiting, .reading, .paused, .skipped: return Palette.textSecondary
        case .translating: return Palette.accent
        case .done: return Palette.success
        case .failed: return Palette.danger
        }
    }
}

/// One line above the library list while a batch exists: "Translating 3 of 12 — View".
struct BatchTranslationStrip: View {
    let queue: BatchQueue
    /// Opens the batch sheet; `true` continues the paused batch once the sheet is on screen.
    let onOpen: (Bool) -> Void
    let onDismiss: () -> Void

    var body: some View {
        let info = BatchFormat.strip(queue)
        HStack(spacing: 0) {
            Button { onOpen(info.resumes) } label: {
                HStack(spacing: Spacing.xs) {
                    PixelIcon(.translate, size: 16, color: queue.state == .running ? Palette.accent : Palette.textSecondary)
                    Text(verbatim: info.text)
                        .font(Typo.callout).foregroundStyle(Palette.textPrimary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: Spacing.xs)
                    Text(verbatim: info.action)
                        .font(Typo.callout).foregroundStyle(Palette.textSecondary)
                    PixelIcon(.chevronRight, size: 12, color: Palette.textTertiary)
                }
                .padding(.vertical, Spacing.xxs)
                .frame(maxWidth: .infinity, minHeight: Spacing.touch, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(info.text) — \(info.action)")
            .accessibilityHint(info.resumes ? "Opens the batch and continues it" : "Opens the batch")
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier(AX.Batch.strip)
            if queue.state == .finished {
                PixelIconButton(.close, label: "Dismiss batch", size: 12, tint: Palette.textSecondary, action: onDismiss)
                    .accessibilityIdentifier(AX.Batch.stripDismiss)
            }
        }
        .padding(.leading, Spacing.md)
        .padding(.trailing, queue.state == .finished ? Spacing.xxs : Spacing.md)
        .background(Palette.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Palette.border).frame(height: 1)
        }
    }
}
