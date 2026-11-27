import Foundation

// OWNER: translation agent (batch translation, docs/FILES-AND-BATCH.md Part 2).

/// The state of one batch translation: which videos, in which order, with which provider, and
/// how far each one got. A pure value: every change is one of the transitions below, so the
/// rules can be tested without a provider, a library or a clock.
///
/// Rules every transition keeps:
/// - Transitions are total: an unknown video id, or a transition that does not apply to the
///   video's current state, changes nothing (the call returns `false` / `.ignored`).
/// - A video that is `done` or `skipped` never changes again.
/// - At most `settings.concurrency` videos are `reading` or `translating`.
/// - Nothing starts while the batch is paused, finished or waiting for a confirmation.
public struct BatchQueue: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    // MARK: Settings

    public struct Settings: Codable, Sendable, Equatable {
        public var providerID: String
        public var modelID: String
        /// Target language code ("ar").
        public var targetLanguage: String
        /// Videos translated at the same time (at least 1).
        public var concurrency: Int
        /// Translate again although a translation exists: each video's cached result and
        /// checkpoint are discarded the first time its turn starts.
        public var retranslate: Bool
        /// Paid or plan-backed provider: nothing is sent before an explicit confirmation, also
        /// after the app was closed and opened again.
        public var requiresConfirmation: Bool

        public init(providerID: String, modelID: String, targetLanguage: String, concurrency: Int,
                    retranslate: Bool, requiresConfirmation: Bool) {
            self.providerID = providerID
            self.modelID = modelID
            self.targetLanguage = targetLanguage
            self.concurrency = max(1, concurrency)
            self.retranslate = retranslate
            self.requiresConfirmation = requiresConfirmation
        }

        /// One video at a time for on-device and plan-backed providers (the on-device session and
        /// a plan's usage limits are shared), two for API providers.
        public static func concurrency(usesSubscriptionAllowance: Bool, runsOnDevice: Bool) -> Int {
            usesSubscriptionAllowance || runsOnDevice ? 1 : 2
        }

        private enum CodingKeys: String, CodingKey {
            case providerID, modelID, targetLanguage, concurrency, retranslate, requiresConfirmation
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            providerID = try c.decode(String.self, forKey: .providerID)
            modelID = try c.decodeIfPresent(String.self, forKey: .modelID) ?? ""
            targetLanguage = try c.decodeIfPresent(String.self, forKey: .targetLanguage) ?? "ar"
            concurrency = max(1, try c.decodeIfPresent(Int.self, forKey: .concurrency) ?? 1)
            retranslate = try c.decodeIfPresent(Bool.self, forKey: .retranslate) ?? false
            // Unknown: be careful and ask before sending anything.
            requiresConfirmation = try c.decodeIfPresent(Bool.self, forKey: .requiresConfirmation) ?? true
        }
    }

    // MARK: Items

    public enum ItemState: String, Codable, Sendable, CaseIterable {
        /// In the queue; starts when a slot is free.
        case waiting
        /// Its turn started: the source subtitles are being read.
        case reading
        /// Lines are being translated.
        case translating
        /// Was started and then stopped with the batch (finished lines are in its checkpoint).
        case paused
        case done
        /// Left out because a translation already exists.
        case skipped
        case failed

        /// Occupies one of the concurrency slots.
        public var isActive: Bool { self == .reading || self == .translating }
        /// Final: never changes again.
        public var isSettled: Bool { self == .done || self == .skipped }
        /// Still to be translated by this batch (without a retry).
        public var hasWorkLeft: Bool { self == .waiting || self == .reading || self == .translating || self == .paused }
    }

    public struct Item: Codable, Sendable, Equatable, Identifiable {
        public let videoID: UUID
        public fileprivate(set) var title: String
        public fileprivate(set) var sourceTrackID: String
        /// "English · SRT · embedded".
        public fileprivate(set) var sourceLabel: String
        public fileprivate(set) var state: ItemState
        public fileprivate(set) var completedLines: Int
        /// 0 while unknown.
        public fileprivate(set) var totalLines: Int
        /// Why the video failed.
        public fileprivate(set) var message: String?
        /// How many times this video's turn started.
        public fileprivate(set) var attempts: Int
        /// The translated track once it exists (done or skipped).
        public fileprivate(set) var translatedTrackID: String?
        /// "Translate again": the cached result and checkpoint still have to be discarded.
        public fileprivate(set) var retranslatePending: Bool

        public var id: UUID { videoID }

        /// 0...1 for this video's own bar.
        public var fraction: Double {
            if state.isSettled { return 1 }
            guard totalLines > 0 else { return 0 }
            return min(1, max(0, Double(completedLines) / Double(totalLines)))
        }

        fileprivate init(_ new: NewItem, retranslate: Bool) {
            videoID = new.videoID
            title = new.title
            sourceTrackID = new.sourceTrackID
            sourceLabel = new.sourceLabel
            completedLines = 0
            totalLines = max(0, new.totalLines)
            attempts = 0
            retranslatePending = retranslate
            if let problem = new.problem {
                state = .failed
                message = problem
                translatedTrackID = nil
            } else if !retranslate, let existing = new.existingTranslationID {
                state = .skipped
                message = nil
                translatedTrackID = existing
                retranslatePending = false
            } else {
                state = .waiting
                message = nil
                translatedTrackID = nil
            }
        }

        private enum CodingKeys: String, CodingKey {
            case videoID, title, sourceTrackID, sourceLabel, state, completedLines, totalLines, message, attempts
            case translatedTrackID, retranslatePending
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            videoID = try c.decode(UUID.self, forKey: .videoID)
            title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
            sourceTrackID = try c.decode(String.self, forKey: .sourceTrackID)
            sourceLabel = try c.decodeIfPresent(String.self, forKey: .sourceLabel) ?? ""
            state = try c.decode(ItemState.self, forKey: .state)
            totalLines = max(0, try c.decodeIfPresent(Int.self, forKey: .totalLines) ?? 0)
            completedLines = max(0, try c.decodeIfPresent(Int.self, forKey: .completedLines) ?? 0)
            message = try c.decodeIfPresent(String.self, forKey: .message)
            attempts = max(0, try c.decodeIfPresent(Int.self, forKey: .attempts) ?? 0)
            translatedTrackID = try c.decodeIfPresent(String.self, forKey: .translatedTrackID)
            retranslatePending = try c.decodeIfPresent(Bool.self, forKey: .retranslatePending) ?? false
        }
    }

    /// One video handed to a new batch.
    public struct NewItem: Sendable, Equatable {
        public var videoID: UUID
        public var title: String
        public var sourceTrackID: String
        public var sourceLabel: String
        /// Lines in the source track (0 when it could not be read).
        public var totalLines: Int
        /// A translation of the source that already exists: without `retranslate` the video is
        /// listed as skipped.
        public var existingTranslationID: String?
        /// The source could not be read while preparing: the video is listed as failed (Retry
        /// reads it again).
        public var problem: String?

        public init(videoID: UUID, title: String, sourceTrackID: String, sourceLabel: String = "", totalLines: Int = 0,
                    existingTranslationID: String? = nil, problem: String? = nil) {
            self.videoID = videoID
            self.title = title
            self.sourceTrackID = sourceTrackID
            self.sourceLabel = sourceLabel
            self.totalLines = totalLines
            self.existingTranslationID = existingTranslationID
            self.problem = problem
        }
    }

    // MARK: Batch state

    public enum State: String, Codable, Sendable, CaseIterable {
        case running
        /// Stopped with work left; `pause` says why.
        case paused
        /// Nothing left to run. Failed videos may remain (`retryFailed`).
        case finished
    }

    public enum PauseReason: String, Codable, Sendable, CaseIterable {
        /// The person tapped Cancel.
        case user
        /// The provider account needs attention (key, sign-in, plan limit, quota).
        case account
        /// The provider or the connection stopped several videos in a row.
        case service
        /// iOS suspended the app; continues by itself when the app is active again.
        case system
        /// On-device translation needs the batch sheet on screen, and it was closed.
        case hostClosed
        /// The app was closed, or a job was stopped from outside, while the batch ran.
        case interrupted
        /// The provider's model was changed in Settings; a paid or plan batch asks again first.
        case modelChanged
    }

    /// Account problems that stop every video the same way.
    public enum AccountIssue: String, Codable, Sendable, CaseIterable {
        case missingAPIKey, invalidAPIKey, quotaExceeded, signInRequired, planUsageLimitReached, planNotEligible
    }

    public struct Pause: Codable, Sendable, Equatable {
        public var reason: PauseReason
        /// The provider's message, for account and service pauses.
        public var message: String?
        public var accountIssue: AccountIssue?

        public init(reason: PauseReason, message: String? = nil, accountIssue: AccountIssue? = nil) {
            self.reason = reason
            self.message = message
            self.accountIssue = accountIssue
        }
    }

    /// How far a failure reaches.
    public enum FailureScope: Equatable, Sendable {
        /// Only this video (unreadable track, a response that could not be repaired, …).
        case item
        /// The account: every remaining video would fail the same way, so the batch pauses.
        case account(AccountIssue)
        /// The provider or the connection (network, rate limit, server error, provider not
        /// running). The first one fails its video; a second one in a row pauses the batch.
        case service
    }

    public enum FailureEffect: Equatable, Sendable {
        /// Unknown video, or it was not running.
        case ignored
        /// The video is listed as failed; the batch goes on.
        case itemFailed
        /// The batch paused; the video went back into the queue with its finished lines.
        case batchPaused
    }

    /// Service failures in a row after which the batch pauses instead of failing more videos.
    public static let serviceFailureLimit = 2

    public private(set) var version: Int
    public let id: UUID
    public let createdAt: Date
    public private(set) var settings: Settings
    public private(set) var items: [Item]
    public private(set) var state: State
    public private(set) var pause: Pause?
    /// A paid or plan batch that was loaded from disk (or whose model changed) sends nothing
    /// until `resume(confirmed: true)` / `retryFailed(confirmed: true)`.
    public private(set) var awaitingConfirmation: Bool
    /// Service failures since the last line was translated.
    public private(set) var serviceFailureStreak: Int

    /// A new, running batch. Videos listed twice keep their first entry. Videos with an existing
    /// translation start as `skipped` (unless `settings.retranslate`), unreadable ones as `failed`.
    public init(id: UUID = UUID(), createdAt: Date = Date(), settings: Settings, items newItems: [NewItem]) {
        self.version = Self.currentVersion
        self.id = id
        self.createdAt = createdAt
        self.settings = settings
        var seen = Set<UUID>()
        self.items = newItems.compactMap { new in
            guard seen.insert(new.videoID).inserted else { return nil }
            return Item(new, retranslate: settings.retranslate)
        }
        self.state = .running
        self.pause = nil
        self.awaitingConfirmation = false
        self.serviceFailureStreak = 0
        settle()
    }

    private enum CodingKeys: String, CodingKey {
        case version, id, createdAt, settings, items, state, pause, awaitingConfirmation, serviceFailureStreak
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        id = try c.decode(UUID.self, forKey: .id)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date(timeIntervalSince1970: 0)
        settings = try c.decode(Settings.self, forKey: .settings)
        var seen = Set<UUID>()
        items = try c.decode([Item].self, forKey: .items).filter { seen.insert($0.videoID).inserted }
        state = try c.decode(State.self, forKey: .state)
        pause = try c.decodeIfPresent(Pause.self, forKey: .pause)
        awaitingConfirmation = try c.decodeIfPresent(Bool.self, forKey: .awaitingConfirmation) ?? false
        serviceFailureStreak = max(0, try c.decodeIfPresent(Int.self, forKey: .serviceFailureStreak) ?? 0)
    }

    // MARK: Queries

    public func item(_ videoID: UUID) -> Item? { items.first { $0.videoID == videoID } }

    private func index(of videoID: UUID) -> Int? { items.firstIndex { $0.videoID == videoID } }

    /// Videos reading or translating right now.
    public var activeCount: Int { items.reduce(0) { $0 + ($1.state.isActive ? 1 : 0) } }

    /// Some video is waiting, running or paused.
    public var hasWorkLeft: Bool { items.contains { $0.state.hasWorkLeft } }

    public var hasFailures: Bool { items.contains { $0.state == .failed } }

    public var isRunning: Bool { state == .running }
    public var isFinished: Bool { state == .finished }

    /// Paused by iOS and allowed to continue by itself (no confirmation outstanding).
    public var continuesAutomatically: Bool {
        state == .paused && pause?.reason == .system && !awaitingConfirmation
    }

    /// The waiting videos that may start now, in list order, within the concurrency limit.
    public func nextRunnable() -> [UUID] {
        guard state == .running, !awaitingConfirmation else { return [] }
        let free = settings.concurrency - activeCount
        guard free > 0 else { return [] }
        return Array(items.lazy.filter { $0.state == .waiting }.map(\.videoID).prefix(free))
    }

    public struct Totals: Equatable, Sendable {
        public var videos = 0
        public var waiting = 0
        public var reading = 0
        public var translating = 0
        public var paused = 0
        public var done = 0
        public var skipped = 0
        public var failed = 0
        /// Lines translated so far, over the videos that are not skipped.
        public var completedLines = 0
        /// Lines of the videos that are not skipped (videos whose length is unknown count 0).
        public var totalLines = 0

        public init() {}

        /// Videos that need nothing more: done or skipped.
        public var finished: Int { done + skipped }
        /// Videos still to be translated without a retry.
        public var remaining: Int { waiting + reading + translating + paused }
        public var active: Int { reading + translating }
        /// The video the batch is working on, counted from 1 ("Translating 3 of 12").
        public var position: Int { min(videos, finished + failed + 1) }

        /// Overall 0...1: by lines when the lengths are known, else by videos.
        public var fraction: Double {
            if totalLines > 0 { return min(1, max(0, Double(completedLines) / Double(totalLines))) }
            return videos > 0 ? min(1, Double(finished) / Double(videos)) : 0
        }
    }

    public var totals: Totals {
        var t = Totals()
        t.videos = items.count
        for item in items {
            switch item.state {
            case .waiting: t.waiting += 1
            case .reading: t.reading += 1
            case .translating: t.translating += 1
            case .paused: t.paused += 1
            case .done: t.done += 1
            case .skipped: t.skipped += 1
            case .failed: t.failed += 1
            }
            if item.state != .skipped {
                t.totalLines += item.totalLines
                t.completedLines += min(item.completedLines, item.totalLines)
            }
        }
        return t
    }

    // MARK: Item transitions

    /// A waiting video's turn starts (`reading`). Refused while the batch is not running, waits
    /// for a confirmation, or every slot is taken.
    @discardableResult
    public mutating func begin(_ videoID: UUID) -> Bool {
        guard state == .running, !awaitingConfirmation, activeCount < settings.concurrency,
              let i = index(of: videoID), items[i].state == .waiting else { return false }
        items[i].state = .reading
        items[i].message = nil
        items[i].attempts += 1
        return true
    }

    /// True exactly once for a running video of a "translate again" batch: the caller then
    /// discards that video's cached result and checkpoint. A later resume keeps its checkpoint.
    @discardableResult
    public mutating func consumeRetranslate(_ videoID: UUID) -> Bool {
        guard let i = index(of: videoID), items[i].state.isActive, items[i].retranslatePending else { return false }
        items[i].retranslatePending = false
        return true
    }

    /// The source is read; lines go to the provider now.
    @discardableResult
    public mutating func beginTranslating(_ videoID: UUID, totalLines: Int) -> Bool {
        guard let i = index(of: videoID), items[i].state == .reading else { return false }
        items[i].state = .translating
        if totalLines > 0 {
            items[i].totalLines = totalLines
            items[i].completedLines = min(items[i].completedLines, totalLines)
        }
        return true
    }

    /// Progress of a translating video. Never moves backwards for the same total.
    @discardableResult
    public mutating func progress(_ videoID: UUID, completedLines: Int, totalLines: Int) -> Bool {
        guard let i = index(of: videoID), items[i].state == .translating else { return false }
        let total = totalLines > 0 ? totalLines : items[i].totalLines
        var completed = max(0, completedLines)
        if total > 0 { completed = min(completed, total) }
        if total == items[i].totalLines, completed <= items[i].completedLines { return false }
        if completed > items[i].completedLines { serviceFailureStreak = 0 }
        items[i].totalLines = total
        items[i].completedLines = completed
        return true
    }

    /// The translation was saved. Accepted in any state but `done`/`skipped`: a job that finished
    /// just as the batch was stopped still counts.
    @discardableResult
    public mutating func complete(_ videoID: UUID, translatedTrackID: String?) -> Bool {
        guard let i = index(of: videoID), !items[i].state.isSettled else { return false }
        items[i].state = .done
        items[i].message = nil
        items[i].translatedTrackID = translatedTrackID
        items[i].retranslatePending = false
        if items[i].totalLines > 0 { items[i].completedLines = items[i].totalLines }
        serviceFailureStreak = 0
        settle()
        return true
    }

    /// A translation already exists, so the video is left out. Only for a video whose turn has
    /// started (or that waits / is paused); never for a failed, done or skipped one.
    @discardableResult
    public mutating func skip(_ videoID: UUID, existingTrackID: String?) -> Bool {
        guard let i = index(of: videoID), items[i].state.hasWorkLeft else { return false }
        items[i].state = .skipped
        items[i].message = nil
        items[i].translatedTrackID = existingTrackID
        items[i].retranslatePending = false
        settle()
        return true
    }

    /// A running video failed. `scope` decides how far it reaches (see `FailureScope`).
    @discardableResult
    public mutating func fail(_ videoID: UUID, message: String, scope: FailureScope = .item) -> FailureEffect {
        guard let i = index(of: videoID), items[i].state.isActive else { return .ignored }
        switch scope {
        case .item:
            markFailed(i, message)
            return .itemFailed
        case let .account(issue):
            stop(Pause(reason: .account, message: message, accountIssue: issue))
            return .batchPaused
        case .service:
            serviceFailureStreak += 1
            if serviceFailureStreak >= Self.serviceFailureLimit {
                stop(Pause(reason: .service, message: message))
                return .batchPaused
            }
            markFailed(i, message)
            return .itemFailed
        }
    }

    private mutating func markFailed(_ i: Int, _ message: String) {
        items[i].state = .failed
        items[i].message = message
        settle()
    }

    // MARK: Batch transitions

    /// Stops the batch with work left. Running videos become `paused` (their finished lines are
    /// kept by the engine's checkpoint). A second pause keeps the first reason, except that an
    /// explicit Cancel (`.user`) always wins.
    @discardableResult
    public mutating func pause(_ reason: PauseReason, message: String? = nil, accountIssue: AccountIssue? = nil) -> Bool {
        switch state {
        case .finished:
            return false
        case .paused:
            guard reason == .user, pause?.reason != .user else { return false }
            pause = Pause(reason: .user)
            return true
        case .running:
            stop(Pause(reason: reason, message: message, accountIssue: accountIssue))
            return true
        }
    }

    /// Cancel: stop now; Resume continues later.
    @discardableResult
    public mutating func cancel() -> Bool { pause(.user) }

    private mutating func stop(_ newPause: Pause) {
        for i in items.indices where items[i].state.isActive { items[i].state = .paused }
        state = .paused
        pause = newPause
        settle()
    }

    /// Continues a paused batch: paused videos go back into the queue (done and skipped ones are
    /// never redone). While a confirmation is outstanding only `confirmed: true` resumes.
    @discardableResult
    public mutating func resume(confirmed: Bool = false) -> Bool {
        guard state == .paused else { return false }
        if awaitingConfirmation {
            guard confirmed else { return false }
            awaitingConfirmation = false
        }
        for i in items.indices where items[i].state == .paused { items[i].state = .waiting }
        state = .running
        pause = nil
        serviceFailureStreak = 0
        settle()
        return true
    }

    /// Puts failed videos (all, or the listed ones) back into the queue; nothing else changes.
    /// A finished batch runs again (after `confirmed: true` when a confirmation is outstanding);
    /// a paused one runs them on Resume.
    @discardableResult
    public mutating func retryFailed(_ videoIDs: Set<UUID>? = nil, confirmed: Bool = false) -> Bool {
        let targets = items.indices.filter { i in
            items[i].state == .failed && (videoIDs?.contains(items[i].videoID) ?? true)
        }
        guard !targets.isEmpty else { return false }
        if state == .finished, awaitingConfirmation {
            guard confirmed else { return false }
            awaitingConfirmation = false
        }
        for i in targets {
            items[i].state = .waiting
            items[i].message = nil
        }
        serviceFailureStreak = 0
        if state == .finished {
            state = .running
            pause = nil
        }
        return true
    }

    /// Drops the videos that are no longer in the library. Returns the dropped ids.
    @discardableResult
    public mutating func removeVideos(notIn existing: Set<UUID>) -> [UUID] {
        let removed = items.filter { !existing.contains($0.videoID) }.map(\.videoID)
        guard !removed.isEmpty else { return [] }
        items.removeAll { !existing.contains($0.videoID) }
        settle()
        return removed
    }

    /// The provider's model changed since the batch was confirmed. Later videos would use the new
    /// model, so a paid or plan batch with work left stops until it is confirmed again.
    @discardableResult
    public mutating func changeModel(to modelID: String) -> Bool {
        guard modelID != settings.modelID else { return false }
        settings.modelID = modelID
        guard settings.requiresConfirmation, hasWorkLeft else { return true }
        awaitingConfirmation = true
        if state == .running { stop(Pause(reason: .modelChanged)) }
        return true
    }

    /// Call once after decoding a saved batch: the jobs it describes as running are gone. Running
    /// videos become `paused`, a running batch becomes paused (`interrupted`), a pause that would
    /// have continued by itself needs a tap now, and a paid or plan batch asks for confirmation
    /// again before anything is sent.
    public mutating func normalizeAfterLoad() {
        for i in items.indices where items[i].state.isActive { items[i].state = .paused }
        switch state {
        case .running:
            state = .paused
            pause = Pause(reason: .interrupted)
        case .paused:
            let reason = pause?.reason
            if reason == nil || reason == .system || reason == .hostClosed { pause = Pause(reason: .interrupted) }
        case .finished:
            pause = nil
        }
        serviceFailureStreak = 0
        settle()
        awaitingConfirmation = settings.requiresConfirmation && (hasWorkLeft || hasFailures)
    }

    /// A batch with nothing left to run is finished, whatever stopped it.
    private mutating func settle() {
        guard state != .finished, !hasWorkLeft else { return }
        state = .finished
        pause = nil
    }
}

// MARK: - Failure classification

extension BatchQueue {
    /// Whether a provider error concerns one video, the account, or the service as a whole.
    public static func failureScope(of error: TranslationError) -> FailureScope {
        switch error {
        case .missingAPIKey: return .account(.missingAPIKey)
        case .invalidAPIKey: return .account(.invalidAPIKey)
        case .quotaExceeded: return .account(.quotaExceeded)
        case .signInRequired: return .account(.signInRequired)
        case .planUsageLimitReached: return .account(.planUsageLimitReached)
        case .planNotEligible: return .account(.planNotEligible)
        case .rateLimited, .network, .providerUnavailable: return .service
        case let .server(status, _):
            return status >= 500 || status == 408 || status == 409 || status == 429 ? .service : .item
        case .refused, .malformedResponse, .mappingMismatch, .unsupportedLanguagePair, .nothingToTranslate:
            return .item
        }
    }
}
