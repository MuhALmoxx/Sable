import Foundation
import Observation
import UIKit
import SubtitleKit
import LibraryKit
import TranslationKit

// OWNER: translation agent (batch translation, docs/FILES-AND-BATCH.md Part 2).
// AppServices constructs it with `init(storeURL:)`; the library screen calls `attach(_:)`.

/// One video picked in the review step, with the track to translate.
struct BatchSelection: Equatable, Sendable {
    let videoID: UUID
    let sourceTrackID: String
}

/// What the one confirmation of a batch shows before anything is sent.
struct BatchConfirmation: Equatable {
    enum Purpose: Equatable {
        case start
        case resume
        case retryFailed
    }

    var purpose: Purpose
    var providerID: String
    /// Videos that will be translated (or continued).
    var videos: Int
    /// Videos left out because an Arabic translation exists.
    var skipped: Int
    /// Videos whose subtitles could not be read: they are not in `estimate`, are not sent under
    /// this confirmation and are listed as failed.
    var unreadable: Int
    /// Everything that would be sent, added up over the videos.
    var estimate: CostEstimate
}

/// Runs a batch: one `BatchQueue`, driven through `TranslationService` (the same engine,
/// checkpoints, cache and providers as a single translation), saved to `storeURL` after every
/// change.
@Observable
@MainActor
final class BatchTranslationCoordinator {
    /// What happens between "Translate all" (or Resume after a relaunch) and the first request.
    enum Preparation: Equatable {
        /// "Reading subtitles 3 of 12" (`done` videos are read).
        case reading(done: Int, total: Int)
        /// A paid or plan provider: waiting for the person to confirm the totals.
        case confirming(BatchConfirmation)
    }

    let storeURL: URL

    /// The current batch: running, paused or finished. nil when there is none.
    private(set) var queue: BatchQueue?
    private(set) var preparation: Preparation?
    /// Why the last "Translate all" could not start.
    private(set) var startProblem: String?
    /// The batch sheet is on screen (on-device translation only runs while it is).
    private(set) var isSheetVisible = false
    /// While preparing ("Reading subtitles 3 of 12"): how far the reading of the current video's
    /// image subtitle track is. nil for text tracks and when nothing is being prepared.
    private(set) var readingDetail: SubtitleOCRProgress?
    /// Videos whose turn is reading an image subtitle track right now, with how far each is.
    private(set) var imageReading: [UUID: SubtitleOCRProgress] = [:]

    @ObservationIgnored private weak var services: AppServices?
    /// The task that walks one video through its turn.
    @ObservationIgnored private var runners: [UUID: Task<Void, Never>] = [:]
    /// Which run owns a video's turn right now; a stopped run finds another token (or none).
    @ObservationIgnored private var activeRuns: [UUID: UUID] = [:]
    /// Translation jobs this batch started and may cancel.
    @ObservationIgnored private var jobKeys: [UUID: TranslationJobKey] = [:]
    /// Which video of the batch is translating a given subtitle content (the engine's cache key).
    @ObservationIgnored private var contentHolders: [String: UUID] = [:]
    @ObservationIgnored private var prepareTask: Task<Void, Never>?
    @ObservationIgnored private var prepareGeneration = 0
    @ObservationIgnored private var pendingPlan: Plan?
    /// Paid and plan batches: the videos whose work a confirmation of this launch showed, with
    /// the model in use now. Nothing is sent for a video that is not in here (see `run`), so a
    /// relaunch, a model change, or subtitles that could not be read when the totals were shown
    /// always lead to a new confirmation for that video.
    @ObservationIgnored private var confirmedVideoIDs: Set<UUID> = []
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var keepAwakeTask: Task<Void, Never>?
    @ObservationIgnored private var activeObserver: NSObjectProtocol?

    /// Shown on a video of a paid or plan batch that was in no estimate the person confirmed.
    static let unconfirmedMessage = "This video was not part of the estimate you confirmed. Tap Retry to confirm it."

    /// What `confirm()` carries out.
    private struct Plan {
        var purpose: BatchConfirmation.Purpose
        var providerID: String
        var retranslate: Bool
        var items: [BatchQueue.NewItem]
        var retryIDs: Set<UUID>?
        /// The videos whose work is in the estimate that was shown.
        var covered: Set<UUID> = []
    }

    /// The result of reading the chosen sources.
    private struct Reading {
        var items: [BatchQueue.NewItem] = []
        var estimate = CostEstimate.zero
        var toTranslate = 0
        var skipped = 0
        var unreadable = 0
        /// The videos whose work is part of `estimate`.
        var estimated: Set<UUID> = []
    }

    /// One video to read while preparing.
    private struct ReadingRequest {
        var videoID: UUID
        var sourceTrackID: String
        /// Estimate the whole track although a checkpoint exists (it will be discarded).
        var fresh: Bool
    }

    init(storeURL: URL) {
        self.storeURL = storeURL
        if var saved = Self.load(from: storeURL) {
            // The jobs a saved batch describes as running ended with the app.
            saved.normalizeAfterLoad()
            if saved.items.isEmpty || (saved.isFinished && !saved.hasFailures) {
                // Nothing left to do or to retry: no reason to show it again.
                save()
            } else {
                queue = saved
            }
        }
        activeObserver = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                                                object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.appBecameActive() }
        }
    }

    /// Connects the coordinator to the app's services. Safe to call again.
    func attach(_ services: AppServices) {
        guard self.services !== services else { return }
        self.services = services
        libraryDidChange()
    }

    // MARK: State for the UI

    /// A batch is translating right now (it keeps the screen awake while it does).
    var isRunning: Bool { queue?.state == .running }

    /// A batch exists and still has videos to translate.
    var hasUnfinishedBatch: Bool {
        guard let queue else { return false }
        return queue.state != .finished
    }

    var pendingConfirmation: BatchConfirmation? {
        if let preparation, case let .confirming(confirmation) = preparation { return confirmation }
        return nil
    }

    /// "Reading subtitles 3 of 12": how many are read and how many there are.
    var readingProgress: (done: Int, total: Int)? {
        if let preparation, case let .reading(done, total) = preparation { return (done, total) }
        return nil
    }

    /// The video's current title (it may have been renamed since the batch started).
    func title(for item: BatchQueue.Item) -> String {
        services?.library.item(id: item.videoID)?.title ?? item.title
    }

    // MARK: Starting a batch

    /// "Translate all": reads the chosen subtitles of every video, adds the estimates up, then
    /// waits for `confirm()` (paid and plan providers) or starts at once (free providers).
    /// Nothing is sent before that. A new batch replaces the earlier one when it starts.
    func prepare(_ selection: [BatchSelection], providerID: String, retranslate: Bool) {
        guard let services, prepareTask == nil else { return }
        startProblem = nil
        pendingPlan = nil
        let requests = selection.map { ReadingRequest(videoID: $0.videoID, sourceTrackID: $0.sourceTrackID, fresh: retranslate) }
        guard !requests.isEmpty else {
            startProblem = "Choose at least one video with subtitles."
            return
        }
        prepareGeneration += 1
        let generation = prepareGeneration
        preparation = .reading(done: 0, total: requests.count)
        prepareTask = Task { [weak self] in
            guard let self else { return }
            guard let reading = await self.read(requests, providerID: providerID, skipExisting: !retranslate,
                                                generation: generation, services: services) else { return }
            self.prepareTask = nil
            guard !reading.items.isEmpty else {
                self.preparation = nil
                self.startProblem = "None of the chosen videos is in the library any more."
                return
            }
            let plan = Plan(purpose: .start, providerID: providerID, retranslate: retranslate, items: reading.items, retryIDs: nil,
                            covered: reading.estimated)
            self.proceed(with: plan, reading: reading, services: services)
        }
    }

    /// The person confirmed the totals: start, resume or retry as prepared.
    func confirm() {
        guard pendingConfirmation != nil, let plan = pendingPlan, let services else { return }
        pendingPlan = nil
        preparation = nil
        carryOut(plan, services: services)
    }

    /// "Not now", or the sheet closed while reading: nothing was sent, nothing changes.
    func cancelPreparation() {
        prepareGeneration += 1
        prepareTask?.cancel()
        prepareTask = nil
        pendingPlan = nil
        preparation = nil
        readingDetail = nil
        updateKeepAwake()
    }

    /// Confirmation first for paid and plan providers; free providers start at once. Resuming or
    /// retrying after a relaunch only comes here because the batch asks for a confirmation.
    private func proceed(with plan: Plan, reading: Reading, services: AppServices) {
        let descriptor = services.translation.descriptor(for: plan.providerID)
        let needsConfirmation = plan.purpose != .start || descriptor.isPaid || descriptor.usesSubscriptionAllowance
        if needsConfirmation, reading.toTranslate > 0 {
            pendingPlan = plan
            preparation = .confirming(BatchConfirmation(purpose: plan.purpose, providerID: plan.providerID,
                                                        videos: reading.toTranslate, skipped: reading.skipped,
                                                        unreadable: reading.unreadable, estimate: reading.estimate))
        } else {
            preparation = nil
            carryOut(plan, services: services)
        }
    }

    private func carryOut(_ plan: Plan, services: AppServices) {
        switch plan.purpose {
        case .start:
            // An earlier batch gives way; the videos it finished keep their translations.
            stopJobs()
            let service = services.translation
            let descriptor = service.descriptor(for: plan.providerID)
            let concurrency = BatchQueue.Settings.concurrency(
                usesSubscriptionAllowance: descriptor.usesSubscriptionAllowance,
                runsOnDevice: plan.providerID == AppleTranslationProvider.providerID)
            let settings = BatchQueue.Settings(providerID: plan.providerID, modelID: service.modelID(for: plan.providerID),
                                               targetLanguage: TranslationService.target.code.rawValue,
                                               concurrency: concurrency, retranslate: plan.retranslate,
                                               requiresConfirmation: descriptor.isPaid || descriptor.usesSubscriptionAllowance)
            queue = BatchQueue(settings: settings, items: plan.items)
            confirmedVideoIDs = plan.covered
            save()
            updateKeepAwake()
        case .resume:
            confirmedVideoIDs.formUnion(plan.covered)
            update { $0.resume(confirmed: true) }
        case .retryFailed:
            confirmedVideoIDs.formUnion(plan.covered)
            update { $0.retryFailed(plan.retryIDs, confirmed: true) }
        }
        pump()
    }

    // MARK: Controls

    /// Cancel: running videos stop after saving their checkpoints; Resume continues later.
    func cancel() {
        if preparation != nil { cancelPreparation() }
        update { $0.cancel() }
    }

    /// Continues a paused batch without redoing finished videos. A paid or plan batch that was
    /// loaded from disk (or whose model changed) first shows its confirmation again.
    func resume() {
        guard let services, let current = queue, current.state == .paused, prepareTask == nil else { return }
        libraryDidChange()
        syncModel(services)
        guard let refreshed = queue, refreshed.state == .paused else { return }
        if refreshed.awaitingConfirmation {
            let requests = refreshed.items.filter { $0.state.hasWorkLeft }.map {
                ReadingRequest(videoID: $0.videoID, sourceTrackID: $0.sourceTrackID, fresh: $0.retranslatePending)
            }
            confirmAgain(requests, purpose: .resume, retryIDs: nil, queue: refreshed, services: services)
        } else {
            update { $0.resume() }
            pump()
        }
    }

    /// Puts failed videos (all, or the listed ones) back into the queue.
    func retryFailed(_ videoIDs: Set<UUID>? = nil) {
        guard let services, let current = queue, prepareTask == nil else { return }
        let targets = current.items.filter { $0.state == .failed && (videoIDs?.contains($0.videoID) ?? true) }
        guard !targets.isEmpty else { return }
        // A confirmation on screen no longer matches what would run: withdraw it.
        if preparation != nil { cancelPreparation() }
        // A paid or plan batch confirms first what no confirmation of this launch covered: failed
        // videos after a relaunch, after a model change, and videos whose subtitles could not be
        // read when the totals were shown, so they were not part of any estimate.
        var confirmFirst = false
        if current.settings.requiresConfirmation {
            // Paused and waiting for its confirmation: Resume reads and shows these videos too.
            let coveredByResume = current.awaitingConfirmation && current.state == .paused
            confirmFirst = !coveredByResume && targets.contains { !confirmedVideoIDs.contains($0.videoID) }
        }
        if confirmFirst {
            let requests = targets.map {
                ReadingRequest(videoID: $0.videoID, sourceTrackID: $0.sourceTrackID, fresh: $0.retranslatePending)
            }
            syncModel(services)
            confirmAgain(requests, purpose: .retryFailed, retryIDs: Set(targets.map(\.videoID)), queue: current, services: services)
        } else {
            update { $0.retryFailed(videoIDs) }
            pump()
        }
    }

    /// Forgets the batch (the translations it saved stay). An unfinished batch is stopped first.
    func discard() {
        cancelPreparation()
        stopJobs()
        guard queue != nil else { return }
        queue = nil
        confirmedVideoIDs.removeAll()
        save()
        updateKeepAwake()
    }

    /// Reads what is left and shows the confirmation again before a paid or plan batch continues.
    private func confirmAgain(_ requests: [ReadingRequest], purpose: BatchConfirmation.Purpose, retryIDs: Set<UUID>?,
                              queue current: BatchQueue, services: AppServices) {
        let providerID = current.settings.providerID
        let skipExisting = !current.settings.retranslate
        prepareGeneration += 1
        let generation = prepareGeneration
        preparation = .reading(done: 0, total: requests.count)
        prepareTask = Task { [weak self] in
            guard let self else { return }
            guard let reading = await self.read(requests, providerID: providerID, skipExisting: skipExisting,
                                                generation: generation, services: services) else { return }
            self.prepareTask = nil
            let plan = Plan(purpose: purpose, providerID: providerID, retranslate: current.settings.retranslate,
                            items: [], retryIDs: retryIDs, covered: reading.estimated)
            self.proceed(with: plan, reading: reading, services: services)
        }
    }

    // MARK: Events from the app

    /// The batch sheet appeared.
    func sheetAppeared() {
        isSheetVisible = true
    }

    /// The batch sheet closed. Reading and confirming end with it; an on-device batch pauses,
    /// because Apple's translation session only exists while its host view is on screen.
    func sheetDisappeared() {
        isSheetVisible = false
        if preparation != nil { cancelPreparation() }
        guard let current = queue, current.state == .running,
              current.settings.providerID == AppleTranslationProvider.providerID else { return }
        update { $0.pause(.hostClosed) }
        services?.translation.pauseOnDeviceJobs()
    }

    /// The library changed: videos that were removed leave the batch.
    func libraryDidChange() {
        guard let services, let current = queue else { return }
        let existing = Set(services.library.items.map(\.id))
        guard current.items.contains(where: { !existing.contains($0.videoID) }) else { return }
        var removed: [UUID] = []
        update { removed = $0.removeVideos(notIn: existing) }
        for id in removed {
            if let key = jobKeys.removeValue(forKey: id) { services.translation.cancel(key) }
            runners.removeValue(forKey: id)?.cancel()
            activeRuns[id] = nil
            contentHolders = contentHolders.filter { $0.value != id }
        }
        if queue?.items.isEmpty == true {
            queue = nil
            save()
            updateKeepAwake()
        }
        pump()
    }

    /// Sable is active again: a batch that iOS paused continues by itself.
    private func appBecameActive() {
        guard let current = queue, current.continuesAutomatically else { return }
        resume()
    }

    /// The jobs iOS stopped may only report after Sable is active again (the app was suspended
    /// in between), when "active again" has already been announced: continue then, too.
    private func continueIfActive() {
        guard UIApplication.shared.applicationState == .active else { return }
        Task { [weak self] in
            self?.appBecameActive()
        }
    }

    /// The provider's model may have been changed in Settings since the batch was confirmed.
    private func syncModel(_ services: AppServices) {
        guard let current = queue else { return }
        let model = services.translation.modelID(for: current.settings.providerID)
        guard !model.isEmpty, model != current.settings.modelID else { return }
        // Every earlier confirmation showed the old model and its price.
        confirmedVideoIDs.removeAll()
        update { $0.changeModel(to: model) }
    }

    // MARK: Reading sources (before anything is sent)

    /// Reads every requested source and adds up what translating them would send.
    /// nil when the preparation was cancelled or replaced meanwhile.
    private func read(_ requests: [ReadingRequest], providerID: String, skipExisting: Bool, generation: Int,
                      services: AppServices) async -> Reading? {
        let service = services.translation
        let target = TranslationService.target.code
        var reading = Reading()
        for (index, request) in requests.enumerated() {
            guard isCurrentPreparation(generation) else { return nil }
            preparation = .reading(done: index, total: requests.count)
            guard let item = services.library.item(id: request.videoID) else { continue }
            let tracks = await services.subtitles.tracks(for: item)
            guard isCurrentPreparation(generation) else { return nil }
            guard let track = tracks.first(where: { $0.id == request.sourceTrackID }), Self.isUsableSource(track) else {
                reading.unreadable += 1
                reading.items.append(BatchQueue.NewItem(videoID: item.id, title: item.title, sourceTrackID: request.sourceTrackID,
                                                        problem: "That subtitle track is no longer available for this video."))
                continue
            }
            let label = BatchSourceChooser.label(for: track)
            let existing = BatchSourceChooser.existingTranslation(of: track.id, in: tracks, target: target)?.id
            if skipExisting, let existing {
                reading.skipped += 1
                reading.items.append(BatchQueue.NewItem(videoID: item.id, title: item.title, sourceTrackID: track.id,
                                                        sourceLabel: label, existingTranslationID: existing))
                continue
            }
            do {
                // An image track is read from its pictures here (once; the result is cached).
                let document = try await sourceDocument(of: track, item: item, services: services) { [weak self] progress in
                    guard let self, self.prepareGeneration == generation else { return }
                    self.readingDetail = progress
                    self.updateKeepAwake()
                }
                guard isCurrentPreparation(generation) else { return nil }
                let spec = service.makeSpec(itemID: item.id, track: track, document: document, providerID: providerID)
                let work: CostEstimate
                if request.fresh {
                    work = service.engine.freshEstimate(for: spec)
                } else {
                    let prepared = await service.prepare(spec)
                    work = prepared.hasCachedResult ? CostEstimate.zero : prepared.estimate
                }
                guard isCurrentPreparation(generation) else { return nil }
                reading.estimate = reading.estimate + work
                reading.toTranslate += 1
                reading.estimated.insert(item.id)
                reading.items.append(BatchQueue.NewItem(videoID: item.id, title: item.title, sourceTrackID: track.id,
                                                        sourceLabel: label, totalLines: document.cues.count,
                                                        existingTranslationID: existing))
            } catch {
                guard isCurrentPreparation(generation) else { return nil }
                reading.unreadable += 1
                reading.items.append(BatchQueue.NewItem(videoID: item.id, title: item.title, sourceTrackID: track.id,
                                                        sourceLabel: label,
                                                        problem: "Couldn't read this subtitle track. \(readableMessage(for: error))"))
            }
        }
        guard isCurrentPreparation(generation) else { return nil }
        preparation = .reading(done: requests.count, total: requests.count)
        return reading
    }

    private func isCurrentPreparation(_ generation: Int) -> Bool {
        generation == prepareGeneration && !Task.isCancelled
    }

    /// A track a batch can translate: text, or an image track whose text can be read on the
    /// device (PGS / VobSub in MKV).
    nonisolated static func isUsableSource(_ track: SubtitleTrackDescriptor) -> Bool {
        track.kind == .text || SubtitleRepository.canReadImageTrack(track)
    }

    /// The document of a source track. An image track is read with text recognition, which can
    /// take minutes the first time: `onReading` hears how far it is, and nil when it has ended.
    private func sourceDocument(of track: SubtitleTrackDescriptor, item: MediaItem, services: AppServices,
                                onReading: @escaping (SubtitleOCRProgress?) -> Void) async throws -> SubtitleDocument {
        guard track.kind == .image else {
            return try await services.subtitles.document(for: track, item: item)
        }
        onReading(.zero)
        defer { onReading(nil) }
        return try await services.subtitles.imageDocument(for: track, item: item) { progress in
            onReading(progress)
        }
    }

    // MARK: Running

    /// Starts as many waiting videos as the provider allows at once.
    private func pump() {
        guard services != nil, let current = queue, current.state == .running else {
            updateKeepAwake()
            return
        }
        // On-device translation needs the sheet (its session's host) on screen.
        if current.settings.providerID == AppleTranslationProvider.providerID, !isSheetVisible {
            update { $0.pause(.hostClosed) }
            return
        }
        for videoID in current.nextRunnable() {
            guard update({ $0.begin(videoID) }) == true else { continue }
            let token = UUID()
            activeRuns[videoID] = token
            runners[videoID] = Task { [weak self] in
                await self?.run(videoID, token: token)
            }
        }
        updateKeepAwake()
    }

    /// True while `token`'s run still owns the video's turn (the batch was not stopped meanwhile).
    private func owns(_ videoID: UUID, _ token: UUID) -> Bool {
        activeRuns[videoID] == token && queue?.item(videoID)?.state.isActive == true
    }

    /// One video's turn: source track, skip check, read, translate, outcome.
    private func run(_ videoID: UUID, token: UUID) async {
        defer { runEnded(videoID, token: token) }
        guard let services, owns(videoID, token), let entry = queue?.item(videoID), let settings = queue?.settings else { return }
        let service = services.translation
        guard let item = services.library.item(id: videoID) else {
            libraryDidChange()
            return
        }

        // A model changed in Settings: a paid or plan batch stops and asks again.
        syncModel(services)
        guard owns(videoID, token) else { return }

        let tracks = await services.subtitles.tracks(for: item)
        guard owns(videoID, token) else { return }
        guard let track = tracks.first(where: { $0.id == entry.sourceTrackID }), Self.isUsableSource(track) else {
            update { $0.fail(videoID, message: "That subtitle track is no longer available for this video.", scope: .item) }
            return
        }

        // Already translated (also by the Translate sheet, a moment ago): leave it out.
        if !settings.retranslate,
           let existing = BatchSourceChooser.existingTranslation(of: track.id, in: tracks, target: TranslationService.target.code) {
            update { $0.skip(videoID, existingTrackID: existing.id) }
            return
        }

        // A job for this very track is running outside the batch (the Translate sheet, or an
        // earlier run that is still stopping): wait for it rather than start a second one.
        let key = TranslationJobKey(itemID: videoID, sourceTrackID: track.id)
        if service.isRunning(key) {
            let earlier = await service.outcome(for: key)
            if case let .completed(trackID) = earlier {
                update { $0.complete(videoID, translatedTrackID: trackID) }
                return
            }
            guard owns(videoID, token) else { return }
        }

        let document: SubtitleDocument
        do {
            // The video's "Reading" step: an image track that was not read yet is read here.
            document = try await sourceDocument(of: track, item: item, services: services) { [weak self] progress in
                guard let self, self.activeRuns[videoID] == token else { return }
                self.imageReading[videoID] = progress
            }
        } catch {
            guard owns(videoID, token) else { return }
            update { $0.fail(videoID, message: "Couldn't read this subtitle track. \(readableMessage(for: error))", scope: .item) }
            return
        }
        guard owns(videoID, token) else { return }
        // Backstop: a paid or plan batch never sends a video that no confirmation of this launch
        // showed (its subtitles could not be read when the totals were added up, for example).
        if settings.requiresConfirmation, !confirmedVideoIDs.contains(videoID) {
            update { $0.fail(videoID, message: Self.unconfirmedMessage, scope: .item) }
            return
        }
        let spec = service.makeSpec(itemID: videoID, track: track, document: document, providerID: settings.providerID)

        // Two videos with the very same subtitles are one job for the engine. Let the other one
        // finish; this one then takes its cached result without sending anything.
        let contentKey = TranslationEngine.cacheKey(for: spec)
        while let holder = contentHolders[contentKey], holder != videoID, let other = runners[holder] {
            await other.value
            guard owns(videoID, token) else { return }
        }
        contentHolders[contentKey] = videoID

        // "Translate again": forget the earlier result and checkpoint, once per video.
        if entry.retranslatePending {
            await service.discardCachedResult(spec)
            await service.discard(spec, key: key)
            guard owns(videoID, token) else { return }
            update { $0.consumeRetranslate(videoID) }
        }

        guard update({ $0.beginTranslating(videoID, totalLines: document.cues.count) }) == true else { return }
        jobKeys[videoID] = key
        service.start(spec, key: key, services: services, onProgress: { [weak self] progress in
            self?.jobProgress(videoID, token: token, progress)
        })
        let outcome = await service.outcome(for: key)
        if activeRuns[videoID] == token { jobKeys[videoID] = nil }
        handle(outcome, videoID: videoID, token: token, services: services)
    }

    private func jobProgress(_ videoID: UUID, token: UUID, _ progress: TranslationProgress) {
        guard owns(videoID, token) else { return }
        update { $0.progress(videoID, completedLines: progress.completedCues, totalLines: progress.totalCues) }
    }

    private func handle(_ outcome: TranslationJobOutcome, videoID: UUID, token: UUID, services: AppServices) {
        switch outcome {
        case let .completed(trackID):
            // Also when the batch was stopped a moment ago: the translation is saved.
            update { $0.complete(videoID, translatedTrackID: trackID) }
        case let .stopped(bySystem):
            guard owns(videoID, token) else { return }
            // The batch did not stop this job: iOS ended the background time, or something else
            // cancelled it (the Translate sheet, a ChatGPT sign-out).
            update { $0.pause(bySystem ? .system : .interrupted) }
            if bySystem { continueIfActive() }
        case let .failed(message, error):
            guard owns(videoID, token) else { return }
            guard services.library.item(id: videoID) != nil else {
                libraryDidChange()
                return
            }
            var scope = BatchQueue.FailureScope.item
            if let error { scope = BatchQueue.failureScope(of: error) }
            if scope == .service, UIApplication.shared.applicationState == .background {
                // Connections and the on-device session end when iOS suspends the app.
                update { $0.pause(.system) }
            } else {
                update { $0.fail(videoID, message: message, scope: scope) }
            }
        }
    }

    private func runEnded(_ videoID: UUID, token: UUID) {
        if activeRuns[videoID] == token {
            activeRuns[videoID] = nil
            runners[videoID] = nil
            jobKeys[videoID] = nil
            if imageReading[videoID] != nil { imageReading[videoID] = nil }
            contentHolders = contentHolders.filter { $0.value != videoID }
            // A turn never ends while its video still counts as running.
            if queue?.item(videoID)?.state.isActive == true {
                update { $0.fail(videoID, message: "The translation stopped unexpectedly. Tap Retry.", scope: .item) }
            }
        }
        pump()
    }

    /// Stops every job and run of the batch; finished lines stay in the engine's checkpoints.
    private func stopJobs() {
        let translation = services?.translation
        for key in jobKeys.values { translation?.cancel(key) }
        for task in runners.values { task.cancel() }
        jobKeys.removeAll()
        runners.removeAll()
        activeRuns.removeAll()
        contentHolders.removeAll()
        if !imageReading.isEmpty { imageReading.removeAll() }
    }

    /// Every change to the batch goes through here: it is saved, a batch that is no longer
    /// running stops its jobs, and the screen-awake state follows.
    @discardableResult
    private func update<T>(_ change: (inout BatchQueue) -> T) -> T? {
        guard let previous = queue else { return nil }
        var current = previous
        let result = change(&current)
        guard current != previous else { return result }
        queue = current
        if current.state != .running { stopJobs() }
        save()
        updateKeepAwake()
        if previous.state == .running, current.state == .finished { announceFinish(current) }
        return result
    }

    /// One banner for the whole batch when it finishes while its sheet is closed.
    private func announceFinish(_ finished: BatchQueue) {
        guard !isSheetVisible, let services else { return }
        let totals = finished.totals
        var message: String
        if totals.done == 0, totals.failed == 0 {
            message = totals.videos == 1 ? "The video already had an Arabic translation."
                : "All \(totals.videos) videos already had an Arabic translation."
        } else {
            message = totals.done == 1 ? "Translated 1 video to Arabic." : "Translated \(totals.done) videos to Arabic."
        }
        if totals.failed > 0 {
            message += totals.failed == 1 ? " 1 video failed — open the batch to retry it."
                : " \(totals.failed) videos failed — open the batch to retry them."
        }
        services.banner = message
    }

    // MARK: Screen awake

    /// A batch is running, or image subtitles are being read while one is prepared (that takes
    /// minutes, and a locked iPhone suspends the reading).
    private var wantsScreenAwake: Bool { queue?.state == .running || readingDetail != nil }

    /// The screen stays awake while a batch runs and while image subtitles are read for one. The
    /// player sets the same flag for playback, so it is re-asserted meanwhile and only released
    /// here when no player is open; an open player sets it to its own state when the batch stops
    /// (`PlayerContentView`).
    private func updateKeepAwake() {
        if wantsScreenAwake {
            guard keepAwakeTask == nil else { return }
            UIApplication.shared.isIdleTimerDisabled = true
            keepAwakeTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    guard !Task.isCancelled, let self, self.wantsScreenAwake else { return }
                    if !UIApplication.shared.isIdleTimerDisabled { UIApplication.shared.isIdleTimerDisabled = true }
                }
            }
        } else if let task = keepAwakeTask {
            task.cancel()
            keepAwakeTask = nil
            if services?.playingItemID == nil { UIApplication.shared.isIdleTimerDisabled = false }
        }
    }

    // MARK: Persistence

    /// Writes the batch off the main actor; writes keep their order.
    private func save() {
        let snapshot = queue
        let url = storeURL
        let previous = saveTask
        saveTask = Task.detached(priority: .utility) {
            _ = await previous?.value
            BatchTranslationCoordinator.write(snapshot, to: url)
        }
    }

    /// Waits until every change so far is on disk.
    func flush() async {
        await saveTask?.value
    }

    nonisolated static func write(_ queue: BatchQueue?, to url: URL) {
        let fileManager = FileManager.default
        guard let queue else {
            try? fileManager.removeItem(at: url)
            return
        }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(queue)
            try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            NSLog("[Sable] Could not save the translation batch: %@", error.localizedDescription as NSString)
        }
    }

    nonisolated static func load(from url: URL) -> BatchQueue? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(BatchQueue.self, from: data)
    }
}
