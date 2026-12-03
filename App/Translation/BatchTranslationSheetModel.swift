import Foundation
import Observation
import SubtitleKit
import LibraryKit
import TranslationKit

// OWNER: translation agent (batch translation, docs/FILES-AND-BATCH.md Part 2).
// State behind BatchTranslationSheet's review step: which videos, which track of each, which
// provider. The batch itself lives in BatchTranslationCoordinator, so it survives the sheet.

/// How the batch sheet is opened.
struct BatchSheetRequest: Identifiable, Equatable {
    let id = UUID()
    /// The selected videos, in library order. Empty: show the current batch.
    var videoIDs: [UUID] = []
    /// Continue the paused batch as soon as the sheet is on screen (the strip's "Resume").
    var resume = false
}

@Observable
@MainActor
final class BatchTranslationSheetModel {
    /// One video in the review list.
    struct Entry: Identifiable, Equatable {
        let id: UUID
        var title: String
        /// False until the video's tracks are listed.
        var isLoaded = false
        /// The tracks that can be translated, in list order.
        var candidates: [SubtitleTrackDescriptor] = []
        /// The track Sable will translate (the person may pick another candidate).
        var sourceTrackID: String?
        /// Why the video has no track to translate.
        var unavailable: BatchSourceChooser.Unavailable?
        /// More exact wording of `unavailable` for image tracks that cannot be read ("This image
        /// subtitle format (DVB) can't be read").
        var unavailableDetail: String?
        /// Candidates that already have an Arabic translation.
        var translatedSourceIDs: Set<String> = []
        /// The switch of the row.
        var isIncluded = false

        var source: SubtitleTrackDescriptor? { candidates.first { $0.id == sourceTrackID } }
        var isUsable: Bool { sourceTrackID != nil }
        var hasTranslation: Bool { sourceTrackID.map { translatedSourceIDs.contains($0) } ?? false }
    }

    enum Screen: Equatable {
        /// An unfinished batch exists: replace it, or look at it?
        case replace
        case review
        /// "Reading subtitles 3 of 12" before a new batch starts.
        case reading
        /// The one confirmation of a paid or plan batch.
        case confirm
        case progress
        /// Opened without a selection and there is no batch.
        case empty
    }

    let services: AppServices
    var service: TranslationService { services.translation }
    var coordinator: BatchTranslationCoordinator { services.batch }

    private(set) var entries: [Entry]
    private(set) var providerID: String
    /// "Skip videos that already have an Arabic translation" (off = translate again).
    var skipExisting = true
    var showingKeyEntry = false
    /// The one-time "You're using your ChatGPT plan" notice is on screen.
    private(set) var showingPlanNotice = false

    /// The sheet was opened for a new selection and no batch was started from it yet.
    private var wantsReview: Bool
    private var replaceConfirmed = false
    private var didRequestStart = false
    /// The batch that existed when "Translate all" was tapped (a new one has another id).
    private var previousQueueID: UUID?
    private let resumeOnAppear: Bool
    @ObservationIgnored private var didAppear = false

    init(services: AppServices, request: BatchSheetRequest) {
        self.services = services
        self.providerID = services.translation.preferredProviderID
        self.resumeOnAppear = request.resume
        self.wantsReview = !request.videoIDs.isEmpty
        var seen = Set<UUID>()
        self.entries = request.videoIDs.compactMap { id in
            guard seen.insert(id).inserted, let item = services.library.item(id: id) else { return nil }
            return Entry(id: id, title: item.title)
        }
    }

    // MARK: What the sheet shows

    /// A batch was started from this sheet (its queue is not the one that existed before).
    /// "View current batch" leaves the review without starting one.
    var batchStarted: Bool {
        guard didRequestStart, let id = coordinator.queue?.id else { return false }
        return id != previousQueueID
    }

    var isReviewing: Bool { wantsReview && !batchStarted }

    var screen: Screen {
        guard isReviewing else { return coordinator.queue == nil ? .empty : .progress }
        if coordinator.pendingConfirmation != nil { return .confirm }
        if coordinator.readingProgress != nil { return .reading }
        if coordinator.hasUnfinishedBatch, !replaceConfirmed { return .replace }
        return .review
    }

    var providerOption: TranslationProviderOption? { service.providerOptions.first { $0.id == providerID } }

    var isLoadingEntries: Bool { entries.contains { !$0.isLoaded } }
    var includedEntries: [Entry] { entries.filter { $0.isIncluded && $0.isUsable } }
    var includedCount: Int { includedEntries.count }
    /// Included videos that already have an Arabic translation of their chosen track.
    var alreadyTranslatedCount: Int { includedEntries.filter(\.hasTranslation).count }
    var unusableCount: Int { entries.filter { $0.isLoaded && !$0.isUsable }.count }

    var selection: [BatchSelection] {
        includedEntries.compactMap { entry in
            entry.sourceTrackID.map { BatchSelection(videoID: entry.id, sourceTrackID: $0) }
        }
    }

    var canStart: Bool { !isLoadingEntries && includedCount > 0 && !showingPlanNotice }

    static func reasonText(_ reason: BatchSourceChooser.Unavailable) -> String {
        switch reason {
        case .noSubtitles: return "No subtitles"
        case .imageOnly: return "Only image-based subtitles"
        case .alreadyTarget: return "Already Arabic"
        }
    }

    /// The reason shown on a video that is left out. Image tracks Sable can read (PGS / VobSub
    /// in MKV) are sources, so "only image-based subtitles" is left for the ones it cannot read,
    /// and says why when every such track has the same reason.
    nonisolated static func unreadableImageDetail(in tracks: [SubtitleTrackDescriptor]) -> String? {
        let reasons = tracks.filter { $0.kind == .image }.compactMap { SubtitleRepository.imageTrackUnreadableReason($0) }
        guard let first = reasons.first, reasons.allSatisfy({ $0 == first }) else { return nil }
        return "Only image-based subtitles. \(first)."
    }

    // MARK: Appearing

    func onAppear() async {
        coordinator.attach(services)
        coordinator.sheetAppeared()
        guard !didAppear else { return }
        didAppear = true
        if !service.providerOptions.contains(where: { $0.id == providerID }) { providerID = service.preferredProviderID }
        if wantsReview {
            showPlanNoticeIfNeeded()
        } else if resumeOnAppear {
            coordinator.resume()
        }
        await loadEntries()
        await service.refreshAppleAvailability()
        if !service.providerOptions.contains(where: { $0.id == providerID }) { providerID = service.preferredProviderID }
    }

    /// Lists every video's tracks and picks its source with the single-video sheet's rule.
    private func loadEntries() async {
        let target = TranslationService.target.code
        for id in entries.map(\.id) {
            guard let item = services.library.item(id: id) else {
                entries.removeAll { $0.id == id }
                continue
            }
            let tracks = await services.subtitles.tracks(for: item)
            guard let index = entries.firstIndex(where: { $0.id == id }) else { continue }
            // Image tracks whose text can be read on the device are sources too; a text track is
            // still preferred (BatchSourceChooser).
            let readable: BatchSourceChooser.ImageTrackCheck = { SubtitleRepository.canReadImageTrack($0) }
            let choice = BatchSourceChooser.choose(from: tracks, target: target, readableImage: readable)
            let candidates = BatchSourceChooser.candidates(in: tracks, target: target, readableImage: readable)
            var entry = entries[index]
            entry.title = item.title
            entry.candidates = candidates
            entry.sourceTrackID = choice.sourceTrackID
            entry.unavailable = choice.unavailable
            entry.unavailableDetail = choice.unavailable == .imageOnly ? Self.unreadableImageDetail(in: tracks) : nil
            entry.translatedSourceIDs = Set(candidates.map(\.id).filter {
                BatchSourceChooser.existingTranslation(of: $0, in: tracks, target: target) != nil
            })
            entry.isIncluded = choice.sourceTrackID != nil
            entry.isLoaded = true
            entries[index] = entry
        }
    }

    // MARK: Review actions

    func setIncluded(_ included: Bool, for id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }), entries[index].isUsable else { return }
        entries[index].isIncluded = included
    }

    func toggleIncluded(_ id: UUID) {
        guard let entry = entries.first(where: { $0.id == id }) else { return }
        setIncluded(!entry.isIncluded, for: id)
    }

    func selectSource(_ trackID: String, for id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }),
              entries[index].candidates.contains(where: { $0.id == trackID }) else { return }
        entries[index].sourceTrackID = trackID
    }

    func confirmReplace() {
        replaceConfirmed = true
    }

    /// Look at the unfinished batch instead of starting a new one.
    func keepCurrentBatch() {
        wantsReview = false
    }

    // MARK: Provider (the same rules as the Translate sheet)

    func selectProvider(_ id: String) {
        guard let option = service.providerOptions.first(where: { $0.id == id }) else { return }
        if !option.isAvailable, id == ClaudeTranslationProvider.providerID {
            showingKeyEntry = true
            return
        }
        // Signed out (or no model yet): the row explains that sign-in happens in Settings.
        if !option.isAvailable, id == ChatGPTPlan.providerID { return }
        guard id != providerID else { return }
        providerID = id
        showPlanNoticeIfNeeded()
    }

    func selectClaudeModel(_ modelID: String) {
        guard service.settings.claudeModelID != modelID else { return }
        service.settings.claudeModelID = modelID
    }

    func selectChatGPTModel(_ slug: String) {
        guard service.settings.chatGPTModelID != slug else { return }
        service.settings.chatGPTModelID = slug
    }

    /// Shows the ChatGPT plan notice the first time the plan provider is in use (exactly once).
    func showPlanNoticeIfNeeded() {
        guard providerID == ChatGPTPlan.providerID, providerOption?.isAvailable == true,
              !service.settings.chatGPTPlanNoticeShown else { return }
        service.settings.chatGPTPlanNoticeShown = true
        showingPlanNotice = true
    }

    func dismissPlanNotice() {
        showingPlanNotice = false
    }

    func keySaved() {
        showingKeyEntry = false
        if isReviewing { providerID = ClaudeTranslationProvider.providerID }
    }

    // MARK: Starting

    /// "Translate all (N)": read the sources, then confirm (paid / plan) or start (free).
    func translateAll() {
        guard canStart else { return }
        guard let option = providerOption, option.isAvailable else {
            if providerID == ClaudeTranslationProvider.providerID { showingKeyEntry = true }
            return
        }
        let chosen = selection
        guard !chosen.isEmpty else { return }
        previousQueueID = coordinator.queue?.id
        didRequestStart = true
        coordinator.prepare(chosen, providerID: providerID, retranslate: !skipExisting)
    }
}
