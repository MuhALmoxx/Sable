import XCTest
@testable import TranslationKit

final class BatchQueueTests: XCTestCase {
    // MARK: Fixtures

    private let ids: [UUID] = (1...6).map { UUID(uuidString: "00000000-0000-0000-0000-00000000000\($0)")! }
    private var a: UUID { ids[0] }
    private var b: UUID { ids[1] }
    private var c: UUID { ids[2] }
    private var d: UUID { ids[3] }
    private let unknown = UUID(uuidString: "FFFFFFFF-0000-0000-0000-000000000000")!

    private func settings(concurrency: Int = 2, retranslate: Bool = false, paid: Bool = false,
                          provider: String = "mock", model: String = "mock-1") -> BatchQueue.Settings {
        BatchQueue.Settings(providerID: provider, modelID: model, targetLanguage: "ar", concurrency: concurrency,
                            retranslate: retranslate, requiresConfirmation: paid)
    }

    private func newItem(_ id: UUID, lines: Int = 10, existing: String? = nil, problem: String? = nil) -> BatchQueue.NewItem {
        BatchQueue.NewItem(videoID: id, title: "Episode \(id.uuidString.suffix(1))", sourceTrackID: "emb:mkv:4",
                           sourceLabel: "English · SRT · embedded", totalLines: lines, existingTranslationID: existing, problem: problem)
    }

    private func queue(_ count: Int = 3, concurrency: Int = 2, retranslate: Bool = false, paid: Bool = false) -> BatchQueue {
        BatchQueue(settings: settings(concurrency: concurrency, retranslate: retranslate, paid: paid),
                   items: ids.prefix(count).map { newItem($0) })
    }

    private func states(_ queue: BatchQueue) -> [BatchQueue.ItemState] { queue.items.map(\.state) }

    /// Starts `id` and takes it to `translating`.
    private func translate(_ queue: inout BatchQueue, _ id: UUID, lines: Int = 10, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(queue.begin(id), "begin", file: file, line: line)
        XCTAssertTrue(queue.beginTranslating(id, totalLines: lines), "beginTranslating", file: file, line: line)
    }

    /// A two-video queue whose first video is in `state` (the second one waits, so the batch is not finished).
    private func queueWithFirstItem(in state: BatchQueue.ItemState) -> BatchQueue {
        switch state {
        case .waiting:
            return queue(2)
        case .reading:
            var q = queue(2)
            q.begin(a)
            return q
        case .translating:
            var q = queue(2)
            translate(&q, a)
            q.progress(a, completedLines: 3, totalLines: 10)
            return q
        case .paused:
            var q = queue(2)
            translate(&q, a)
            q.progress(a, completedLines: 3, totalLines: 10)
            q.cancel()
            return q
        case .done:
            var q = queue(2)
            translate(&q, a)
            q.complete(a, translatedTrackID: "tr:ar:emb:mkv:4")
            return q
        case .skipped:
            return BatchQueue(settings: settings(), items: [newItem(a, existing: "tr:ar:emb:mkv:4"), newItem(b)])
        case .failed:
            var q = queue(2)
            translate(&q, a)
            q.fail(a, message: "Bad track", scope: .item)
            return q
        }
    }

    // MARK: Creation

    func testNewQueueIsRunningWithEveryVideoWaiting() {
        let q = queue(3)
        XCTAssertEqual(q.version, BatchQueue.currentVersion)
        XCTAssertEqual(q.state, .running)
        XCTAssertNil(q.pause)
        XCTAssertFalse(q.awaitingConfirmation)
        XCTAssertEqual(states(q), [.waiting, .waiting, .waiting])
        XCTAssertEqual(q.items.map(\.attempts), [0, 0, 0])
        XCTAssertEqual(q.items.map(\.totalLines), [10, 10, 10])
        XCTAssertEqual(q.item(a)?.sourceLabel, "English · SRT · embedded")
        XCTAssertTrue(q.hasWorkLeft)
        XCTAssertFalse(q.hasFailures)
    }

    func testExistingTranslationsStartSkippedUnlessRetranslating() {
        let items = [newItem(a, existing: "tr:ar:x"), newItem(b)]
        let skipping = BatchQueue(settings: settings(), items: items)
        XCTAssertEqual(states(skipping), [.skipped, .waiting])
        XCTAssertEqual(skipping.item(a)?.translatedTrackID, "tr:ar:x")
        XCTAssertFalse(skipping.item(a)?.retranslatePending ?? true)

        let again = BatchQueue(settings: settings(retranslate: true), items: items)
        XCTAssertEqual(states(again), [.waiting, .waiting])
        XCTAssertTrue(again.items.allSatisfy(\.retranslatePending))
    }

    func testUnreadableSourcesStartFailed() {
        let q = BatchQueue(settings: settings(), items: [newItem(a, lines: 0, problem: "Couldn't read this subtitle track."), newItem(b)])
        XCTAssertEqual(states(q), [.failed, .waiting])
        XCTAssertEqual(q.item(a)?.message, "Couldn't read this subtitle track.")
        XCTAssertEqual(q.state, .running)
    }

    func testQueueWithNothingToDoIsFinishedAtOnce() {
        XCTAssertEqual(BatchQueue(settings: settings(), items: []).state, .finished)
        let allSkipped = BatchQueue(settings: settings(), items: [newItem(a, existing: "t1"), newItem(b, existing: "t2")])
        XCTAssertEqual(allSkipped.state, .finished)
        XCTAssertEqual(allSkipped.totals.fraction, 1)
        XCTAssertEqual(allSkipped.nextRunnable(), [])
        let skippedAndFailed = BatchQueue(settings: settings(), items: [newItem(a, existing: "t1"), newItem(b, problem: "x")])
        XCTAssertEqual(skippedAndFailed.state, .finished)
        XCTAssertTrue(skippedAndFailed.hasFailures)
    }

    func testDuplicateVideosKeepTheirFirstEntry() {
        var second = newItem(a)
        second.sourceTrackID = "emb:mkv:5"
        let q = BatchQueue(settings: settings(), items: [newItem(a), second, newItem(b)])
        XCTAssertEqual(q.items.map(\.videoID), [a, b])
        XCTAssertEqual(q.item(a)?.sourceTrackID, "emb:mkv:4")
    }

    func testConcurrencyIsAtLeastOne() {
        XCTAssertEqual(settings(concurrency: 0).concurrency, 1)
        XCTAssertEqual(settings(concurrency: -3).concurrency, 1)
        XCTAssertEqual(BatchQueue.Settings.concurrency(usesSubscriptionAllowance: false, runsOnDevice: false), 2, "Claude, mock")
        XCTAssertEqual(BatchQueue.Settings.concurrency(usesSubscriptionAllowance: true, runsOnDevice: false), 1, "ChatGPT plan")
        XCTAssertEqual(BatchQueue.Settings.concurrency(usesSubscriptionAllowance: false, runsOnDevice: true), 1, "Apple on-device")
    }

    // MARK: Running and the concurrency limit

    func testNextRunnableFollowsListOrderWithinTheLimit() {
        var q = queue(4, concurrency: 2)
        XCTAssertEqual(q.nextRunnable(), [a, b])
        XCTAssertTrue(q.begin(a))
        XCTAssertEqual(q.nextRunnable(), [b])
        XCTAssertTrue(q.begin(b))
        XCTAssertEqual(q.nextRunnable(), [], "Both slots are taken")
        XCTAssertFalse(q.begin(c), "A third video cannot start")
        XCTAssertEqual(q.item(c)?.state, .waiting)
        XCTAssertEqual(q.activeCount, 2)

        q.beginTranslating(a, totalLines: 10)
        XCTAssertEqual(q.nextRunnable(), [], "Translating still occupies its slot")
        q.complete(a, translatedTrackID: "t")
        XCTAssertEqual(q.nextRunnable(), [c])
    }

    func testOneAtATime() {
        var q = queue(3, concurrency: 1)
        XCTAssertEqual(q.nextRunnable(), [a])
        q.begin(a)
        XCTAssertEqual(q.nextRunnable(), [])
        XCTAssertFalse(q.begin(b))
        q.fail(a, message: "x", scope: .item)
        XCTAssertEqual(q.nextRunnable(), [b], "A failed video frees its slot")
    }

    func testBeginCountsAttemptsAndClearsTheOldMessage() {
        var q = queue(2)
        translate(&q, a)
        q.fail(a, message: "Bad track", scope: .item)
        XCTAssertEqual(q.item(a)?.attempts, 1)
        q.retryFailed()
        XCTAssertNil(q.item(a)?.message)
        XCTAssertTrue(q.begin(a))
        XCTAssertEqual(q.item(a)?.attempts, 2)
        XCTAssertEqual(q.item(a)?.state, .reading)
    }

    func testTheWholeHappyPath() {
        var q = queue(2, concurrency: 1)
        translate(&q, a, lines: 12)
        XCTAssertEqual(q.item(a)?.totalLines, 12, "The real line count replaces the prepared one")
        XCTAssertTrue(q.progress(a, completedLines: 6, totalLines: 12))
        XCTAssertEqual(q.item(a)?.fraction ?? 0, 0.5, accuracy: 0.0001)
        XCTAssertTrue(q.complete(a, translatedTrackID: "tr:ar:emb:mkv:4"))
        XCTAssertEqual(q.item(a)?.completedLines, 12)
        XCTAssertEqual(q.item(a)?.fraction, 1)
        XCTAssertEqual(q.state, .running)

        translate(&q, b)
        XCTAssertTrue(q.complete(b, translatedTrackID: "tr:ar:emb:mkv:4"))
        XCTAssertEqual(q.state, .finished)
        XCTAssertNil(q.pause)
        XCTAssertEqual(q.nextRunnable(), [])
        XCTAssertFalse(q.begin(a))
    }

    // MARK: Progress

    func testProgressOnlyForTranslatingVideosAndNeverBackwards() {
        var q = queue(2)
        XCTAssertFalse(q.progress(a, completedLines: 3, totalLines: 10), "Waiting")
        q.begin(a)
        XCTAssertFalse(q.progress(a, completedLines: 3, totalLines: 10), "Reading")
        q.beginTranslating(a, totalLines: 10)
        XCTAssertTrue(q.progress(a, completedLines: 3, totalLines: 10))
        XCTAssertFalse(q.progress(a, completedLines: 3, totalLines: 10), "No change")
        XCTAssertFalse(q.progress(a, completedLines: 2, totalLines: 10), "Backwards")
        XCTAssertEqual(q.item(a)?.completedLines, 3)
        XCTAssertTrue(q.progress(a, completedLines: 99, totalLines: 10), "Clamped to the total")
        XCTAssertEqual(q.item(a)?.completedLines, 10)
        XCTAssertTrue(q.progress(a, completedLines: -5, totalLines: 20), "A new total is taken as reported")
        XCTAssertEqual(q.item(a)?.completedLines, 0)
        XCTAssertEqual(q.item(a)?.totalLines, 20)
        XCTAssertTrue(q.progress(a, completedLines: 4, totalLines: 0), "An unknown total keeps the known one")
        XCTAssertEqual(q.item(a)?.totalLines, 20)
        XCTAssertEqual(q.item(a)?.completedLines, 4)
    }

    func testBeginTranslatingOnlyFromReading() {
        var q = queue(2)
        XCTAssertFalse(q.beginTranslating(a, totalLines: 5), "Waiting")
        q.begin(a)
        XCTAssertTrue(q.beginTranslating(a, totalLines: 0), "An unknown count keeps the prepared one")
        XCTAssertEqual(q.item(a)?.totalLines, 10)
        XCTAssertFalse(q.beginTranslating(a, totalLines: 5), "Already translating")
    }

    // MARK: Failures

    func testItemLevelFailureDoesNotStopTheOthers() {
        var q = queue(3, concurrency: 2)
        translate(&q, a)
        translate(&q, b)
        XCTAssertEqual(q.fail(a, message: "Line 7 could not be matched.", scope: .item), .itemFailed)
        XCTAssertEqual(states(q), [.failed, .translating, .waiting])
        XCTAssertEqual(q.item(a)?.message, "Line 7 could not be matched.")
        XCTAssertEqual(q.state, .running)
        XCTAssertNil(q.pause)
        XCTAssertEqual(q.nextRunnable(), [c])

        q.complete(b, translatedTrackID: "t")
        translate(&q, c)
        q.complete(c, translatedTrackID: "t")
        XCTAssertEqual(q.state, .finished, "Finished with one failed video")
        XCTAssertTrue(q.hasFailures)
        XCTAssertEqual(q.totals.failed, 1)
    }

    func testAccountLevelFailurePausesTheWholeBatchAndKeepsEveryVideo() {
        var q = queue(4, concurrency: 2)
        translate(&q, a)
        translate(&q, b)
        q.progress(a, completedLines: 4, totalLines: 10)
        q.progress(b, completedLines: 2, totalLines: 10)
        XCTAssertEqual(q.fail(a, message: "You've reached your ChatGPT plan's usage limit.", scope: .account(.planUsageLimitReached)),
                       .batchPaused)
        XCTAssertEqual(q.state, .paused)
        XCTAssertEqual(q.pause, BatchQueue.Pause(reason: .account, message: "You've reached your ChatGPT plan's usage limit.",
                                                 accountIssue: .planUsageLimitReached))
        XCTAssertEqual(states(q), [.paused, .paused, .waiting, .waiting], "Nothing failed; the other running video stopped too")
        XCTAssertFalse(q.hasFailures)
        XCTAssertEqual(q.item(a)?.completedLines, 4, "Finished lines stay")
        XCTAssertNil(q.item(a)?.message)
        XCTAssertEqual(q.nextRunnable(), [])
        XCTAssertFalse(q.begin(c))

        // The other job's own outcome arrives after the pause: it changes nothing.
        XCTAssertEqual(q.fail(b, message: "cancelled", scope: .item), .ignored)
        XCTAssertEqual(q.item(b)?.state, .paused)

        XCTAssertTrue(q.resume())
        XCTAssertEqual(states(q), [.waiting, .waiting, .waiting, .waiting])
        XCTAssertEqual(q.nextRunnable(), [a, b], "The interrupted videos come first again")
        XCTAssertEqual(q.item(a)?.completedLines, 4)
    }

    func testEveryAccountIssuePauses() {
        for issue in BatchQueue.AccountIssue.allCases {
            var q = queue(2, concurrency: 1)
            translate(&q, a)
            XCTAssertEqual(q.fail(a, message: "m", scope: .account(issue)), .batchPaused, "\(issue)")
            XCTAssertEqual(q.pause?.accountIssue, issue)
            XCTAssertEqual(q.pause?.reason, .account)
            XCTAssertEqual(q.item(a)?.state, .paused)
        }
    }

    func testOneServiceFailureFailsItsVideoASecondInARowPausesTheBatch() {
        var q = queue(4, concurrency: 1)
        translate(&q, a)
        XCTAssertEqual(q.fail(a, message: "Network problem: offline", scope: .service), .itemFailed)
        XCTAssertEqual(q.item(a)?.state, .failed)
        XCTAssertEqual(q.serviceFailureStreak, 1)
        XCTAssertEqual(q.state, .running)

        translate(&q, b)
        q.progress(b, completedLines: 2, totalLines: 10)
        XCTAssertEqual(q.serviceFailureStreak, 0, "A translated line shows the service works again")
        XCTAssertEqual(q.fail(b, message: "Network problem: offline", scope: .service), .itemFailed)

        translate(&q, c)
        XCTAssertEqual(q.fail(c, message: "Network problem: offline", scope: .service), .batchPaused)
        XCTAssertEqual(q.state, .paused)
        XCTAssertEqual(q.pause, BatchQueue.Pause(reason: .service, message: "Network problem: offline"))
        XCTAssertEqual(states(q), [.failed, .failed, .paused, .waiting], "The second video in a row is kept, not failed")

        // Resume starts counting again.
        XCTAssertTrue(q.resume())
        XCTAssertEqual(q.serviceFailureStreak, 0)
        translate(&q, c)
        XCTAssertEqual(q.fail(c, message: "Network problem: offline", scope: .service), .itemFailed)
        translate(&q, d)
        q.complete(d, translatedTrackID: "t")
        XCTAssertEqual(q.serviceFailureStreak, 0)
        XCTAssertEqual(q.state, .finished)
    }

    func testFailOnlyAppliesToRunningVideos() {
        for state in BatchQueue.ItemState.allCases where !state.isActive {
            var q = queueWithFirstItem(in: state)
            let before = q
            for scope in [BatchQueue.FailureScope.item, .account(.invalidAPIKey), .service] {
                XCTAssertEqual(q.fail(a, message: "late", scope: scope), .ignored, "\(state) / \(scope)")
            }
            XCTAssertEqual(q, before, "\(state)")
        }
        var reading = queueWithFirstItem(in: .reading)
        XCTAssertEqual(reading.fail(a, message: "Couldn't read this subtitle track.", scope: .item), .itemFailed)
        XCTAssertEqual(reading.item(a)?.state, .failed)
    }

    func testFailureScopeOfEveryProviderError() {
        XCTAssertEqual(BatchQueue.failureScope(of: .missingAPIKey), .account(.missingAPIKey))
        XCTAssertEqual(BatchQueue.failureScope(of: .invalidAPIKey), .account(.invalidAPIKey))
        XCTAssertEqual(BatchQueue.failureScope(of: .quotaExceeded), .account(.quotaExceeded))
        XCTAssertEqual(BatchQueue.failureScope(of: .signInRequired("expired")), .account(.signInRequired))
        XCTAssertEqual(BatchQueue.failureScope(of: .planUsageLimitReached), .account(.planUsageLimitReached))
        XCTAssertEqual(BatchQueue.failureScope(of: .planNotEligible("no")), .account(.planNotEligible))

        XCTAssertEqual(BatchQueue.failureScope(of: .network("offline")), .service)
        XCTAssertEqual(BatchQueue.failureScope(of: .rateLimited(retryAfter: 600)), .service)
        XCTAssertEqual(BatchQueue.failureScope(of: .rateLimited(retryAfter: nil)), .service)
        XCTAssertEqual(BatchQueue.failureScope(of: .providerUnavailable("On-device translation did not start.")), .service)
        XCTAssertEqual(BatchQueue.failureScope(of: .server(status: 503, message: "overloaded")), .service)
        XCTAssertEqual(BatchQueue.failureScope(of: .server(status: 429, message: "slow down")), .service)
        XCTAssertEqual(BatchQueue.failureScope(of: .server(status: 408, message: "timeout")), .service)

        XCTAssertEqual(BatchQueue.failureScope(of: .server(status: 400, message: "bad request")), .item)
        XCTAssertEqual(BatchQueue.failureScope(of: .server(status: 413, message: "too large")), .item)
        XCTAssertEqual(BatchQueue.failureScope(of: .refused("policy")), .item)
        XCTAssertEqual(BatchQueue.failureScope(of: .malformedResponse("json")), .item)
        XCTAssertEqual(BatchQueue.failureScope(of: .mappingMismatch(missing: ["3"], unexpected: [])), .item)
        XCTAssertEqual(BatchQueue.failureScope(of: .unsupportedLanguagePair), .item)
        XCTAssertEqual(BatchQueue.failureScope(of: .nothingToTranslate), .item)
    }

    // MARK: Skip and complete

    func testSkipWhenATranslationAppearedMeanwhile() {
        var q = queue(2, concurrency: 1)
        q.begin(a)
        XCTAssertTrue(q.skip(a, existingTrackID: "tr:ar:emb:mkv:4"))
        XCTAssertEqual(q.item(a)?.state, .skipped)
        XCTAssertEqual(q.item(a)?.translatedTrackID, "tr:ar:emb:mkv:4")
        XCTAssertEqual(q.nextRunnable(), [b])
        XCTAssertTrue(q.skip(b, existingTrackID: nil), "A waiting video can be skipped too")
        XCTAssertEqual(q.state, .finished)
    }

    func testSkipNeverTouchesFailedDoneOrSkippedVideos() {
        for state in [BatchQueue.ItemState.failed, .done, .skipped] {
            var q = queueWithFirstItem(in: state)
            let before = q
            XCTAssertFalse(q.skip(a, existingTrackID: "other"), "\(state)")
            XCTAssertEqual(q, before)
        }
    }

    func testALateCompletionStillCountsAfterTheBatchWasStopped() {
        var q = queue(2, concurrency: 1)
        translate(&q, a)
        q.cancel()
        XCTAssertEqual(q.item(a)?.state, .paused)
        XCTAssertTrue(q.complete(a, translatedTrackID: "tr:ar:emb:mkv:4"), "The job finished just before the cancel reached it")
        XCTAssertEqual(q.item(a)?.state, .done)
        XCTAssertEqual(q.state, .paused, "The other video is still waiting")
        XCTAssertTrue(q.resume())
        XCTAssertEqual(q.nextRunnable(), [b])
    }

    func testCompletingTheLastPausedVideoFinishesAPausedBatch() {
        var q = queue(1, concurrency: 1)
        translate(&q, a)
        q.cancel()
        XCTAssertTrue(q.complete(a, translatedTrackID: "t"))
        XCTAssertEqual(q.state, .finished)
        XCTAssertNil(q.pause)
        XCTAssertFalse(q.resume(), "Nothing to resume")
    }

    // MARK: Done and skipped never move backwards

    func testSettledVideosIgnoreEveryTransition() {
        for state in [BatchQueue.ItemState.done, .skipped] {
            let original = queueWithFirstItem(in: state)
            let settled = original.item(a)

            var q = original
            XCTAssertFalse(q.begin(a))
            XCTAssertFalse(q.consumeRetranslate(a))
            XCTAssertFalse(q.beginTranslating(a, totalLines: 3))
            XCTAssertFalse(q.progress(a, completedLines: 1, totalLines: 3))
            XCTAssertFalse(q.complete(a, translatedTrackID: "other"))
            XCTAssertFalse(q.skip(a, existingTrackID: "other"))
            XCTAssertEqual(q.fail(a, message: "x", scope: .item), .ignored)
            XCTAssertEqual(q.fail(a, message: "x", scope: .account(.quotaExceeded)), .ignored)
            XCTAssertEqual(q.fail(a, message: "x", scope: .service), .ignored)
            XCTAssertFalse(q.retryFailed([a]))
            XCTAssertEqual(q, original, "\(state): none of the item transitions may change anything")

            q.cancel()
            XCTAssertEqual(q.item(a), settled, "\(state) after cancel")
            q.resume()
            XCTAssertEqual(q.item(a), settled, "\(state) after resume")
            q.pause(.system)
            q.normalizeAfterLoad()
            XCTAssertEqual(q.item(a), settled, "\(state) after a reload")
            q.resume(confirmed: true)
            q.retryFailed(confirmed: true)
            q.changeModel(to: "other-model")
            XCTAssertEqual(q.item(a), settled, "\(state) after retry and a model change")
            XCTAssertFalse(q.nextRunnable().contains(a))
        }
    }

    // MARK: Cancel and resume

    func testCancelStopsRunningVideosAndResumeContinuesWithoutRedoingFinishedOnes() {
        var q = BatchQueue(settings: settings(concurrency: 2),
                           items: [newItem(a), newItem(b, existing: "t0"), newItem(c), newItem(d), newItem(ids[4])])
        translate(&q, a)
        q.complete(a, translatedTrackID: "t1")
        translate(&q, c)
        q.progress(c, completedLines: 6, totalLines: 10)
        q.begin(d)
        XCTAssertEqual(states(q), [.done, .skipped, .translating, .reading, .waiting])

        XCTAssertTrue(q.cancel())
        XCTAssertEqual(q.state, .paused)
        XCTAssertEqual(q.pause, BatchQueue.Pause(reason: .user))
        XCTAssertEqual(states(q), [.done, .skipped, .paused, .paused, .waiting])
        XCTAssertEqual(q.item(c)?.completedLines, 6)
        XCTAssertEqual(q.nextRunnable(), [])
        XCTAssertFalse(q.begin(ids[4]), "Nothing starts while cancelled")
        XCTAssertFalse(q.progress(c, completedLines: 9, totalLines: 10), "A stopped video takes no more progress")

        XCTAssertTrue(q.resume())
        XCTAssertEqual(q.state, .running)
        XCTAssertNil(q.pause)
        XCTAssertEqual(states(q), [.done, .skipped, .waiting, .waiting, .waiting])
        XCTAssertEqual(q.nextRunnable(), [c, d], "Only unfinished videos run again, in order")
        XCTAssertEqual(q.item(a)?.translatedTrackID, "t1")
        XCTAssertEqual(q.item(c)?.completedLines, 6, "The checkpoint's lines stay counted")
        XCTAssertEqual(q.item(c)?.attempts, 1)
        q.begin(c)
        XCTAssertEqual(q.item(c)?.attempts, 2)
    }

    func testCancelAndResumeWhenTheyDoNotApply() {
        var running = queue(2)
        XCTAssertFalse(running.resume(), "Already running")

        var finished = queue(1, concurrency: 1)
        translate(&finished, a)
        finished.complete(a, translatedTrackID: "t")
        let before = finished
        XCTAssertFalse(finished.cancel())
        XCTAssertFalse(finished.pause(.system))
        XCTAssertFalse(finished.resume())
        XCTAssertEqual(finished, before)
    }

    func testASecondPauseKeepsTheFirstReasonExceptForCancel() {
        var q = queue(2)
        translate(&q, a)
        XCTAssertTrue(q.pause(.system))
        XCTAssertEqual(q.pause?.reason, .system)
        XCTAssertTrue(q.continuesAutomatically)
        XCTAssertFalse(q.pause(.hostClosed), "Already paused")
        XCTAssertEqual(q.pause?.reason, .system)
        XCTAssertTrue(q.cancel(), "Cancel wins, so the batch does not continue by itself")
        XCTAssertEqual(q.pause?.reason, .user)
        XCTAssertFalse(q.continuesAutomatically)
        XCTAssertFalse(q.cancel(), "Cancelled already")
    }

    func testPauseReasons() {
        for reason in BatchQueue.PauseReason.allCases {
            var q = queue(2)
            translate(&q, a)
            XCTAssertTrue(q.pause(reason, message: "why"))
            XCTAssertEqual(q.state, .paused)
            XCTAssertEqual(q.pause?.reason, reason)
            XCTAssertEqual(q.pause?.message, "why")
            XCTAssertEqual(states(q), [.paused, .waiting])
            XCTAssertEqual(q.continuesAutomatically, reason == .system)
            XCTAssertTrue(q.resume())
            XCTAssertEqual(q.nextRunnable(), [a, b])
        }
    }

    // MARK: Retry failed

    func testRetryFailedRequeuesOnlyFailedVideos() {
        var q = BatchQueue(settings: settings(concurrency: 1), items: [newItem(a), newItem(b), newItem(c, existing: "t0"), newItem(d)])
        translate(&q, a)
        q.complete(a, translatedTrackID: "t1")
        translate(&q, b)
        q.fail(b, message: "Bad", scope: .item)
        translate(&q, d)
        q.fail(d, message: "Worse", scope: .item)
        XCTAssertEqual(q.state, .finished)
        XCTAssertEqual(states(q), [.done, .failed, .skipped, .failed])

        XCTAssertTrue(q.retryFailed())
        XCTAssertEqual(q.state, .running, "A finished batch runs again")
        XCTAssertEqual(states(q), [.done, .waiting, .skipped, .waiting])
        XCTAssertNil(q.item(b)?.message)
        XCTAssertEqual(q.nextRunnable(), [b])
        XCTAssertFalse(q.retryFailed(), "Nothing failed any more")
    }

    func testRetryOneFailedVideoWhileTheBatchRuns() {
        var q = queue(4, concurrency: 1)
        translate(&q, a)
        q.fail(a, message: "Bad", scope: .item)
        translate(&q, b)
        q.fail(b, message: "Bad", scope: .item)
        translate(&q, c)
        XCTAssertFalse(q.retryFailed([unknown]))
        XCTAssertFalse(q.retryFailed([c]), "Not failed")
        XCTAssertTrue(q.retryFailed([b]))
        XCTAssertEqual(states(q), [.failed, .waiting, .translating, .waiting])
        XCTAssertEqual(q.state, .running)
        XCTAssertEqual(q.nextRunnable(), [], "It waits for a free slot")
        q.complete(c, translatedTrackID: "t")
        XCTAssertEqual(q.nextRunnable(), [b])
    }

    func testRetryFailedOnAPausedBatchWaitsForResume() {
        var q = queue(3, concurrency: 1)
        translate(&q, a)
        q.fail(a, message: "Bad", scope: .item)
        translate(&q, b)
        q.cancel()
        XCTAssertTrue(q.retryFailed())
        XCTAssertEqual(q.state, .paused)
        XCTAssertEqual(states(q), [.waiting, .paused, .waiting])
        XCTAssertEqual(q.nextRunnable(), [])
        q.resume()
        XCTAssertEqual(q.nextRunnable(), [a])
    }

    // MARK: Retranslate

    func testRetranslateIsConsumedOncePerVideo() {
        var q = queue(2, concurrency: 1, retranslate: true)
        XCTAssertFalse(q.consumeRetranslate(a), "Not before its turn starts")
        q.begin(a)
        XCTAssertTrue(q.consumeRetranslate(a))
        XCTAssertFalse(q.consumeRetranslate(a), "Only once")
        q.beginTranslating(a, totalLines: 10)
        q.progress(a, completedLines: 5, totalLines: 10)
        q.cancel()
        q.resume()
        q.begin(a)
        XCTAssertFalse(q.consumeRetranslate(a), "A resumed video keeps its new checkpoint")
        XCTAssertTrue(q.item(b)?.retranslatePending ?? false)

        var plain = queue(1)
        plain.begin(a)
        XCTAssertFalse(plain.consumeRetranslate(a), "Not a translate-again batch")
    }

    // MARK: Removed videos

    func testRemovedVideosAreDropped() {
        var q = queue(4, concurrency: 2)
        translate(&q, a)
        translate(&q, b)
        XCTAssertEqual(q.removeVideos(notIn: Set(ids)), [], "Everything still exists")
        XCTAssertEqual(q.removeVideos(notIn: [a, c]), [b, d])
        XCTAssertEqual(q.items.map(\.videoID), [a, c])
        XCTAssertEqual(q.activeCount, 1)
        XCTAssertEqual(q.nextRunnable(), [c], "The removed running video freed its slot")
        XCTAssertEqual(q.state, .running)

        q.complete(a, translatedTrackID: "t")
        XCTAssertEqual(q.removeVideos(notIn: [a]), [c])
        XCTAssertEqual(q.state, .finished, "Nothing left to run")
        XCTAssertEqual(q.removeVideos(notIn: []), [a])
        XCTAssertTrue(q.items.isEmpty)
        XCTAssertEqual(q.state, .finished)
    }

    func testRemovingTheLastUnfinishedVideoFinishesAPausedBatch() {
        var q = queue(2, concurrency: 1)
        translate(&q, a)
        q.complete(a, translatedTrackID: "t")
        translate(&q, b)
        q.cancel()
        q.removeVideos(notIn: [a])
        XCTAssertEqual(q.state, .finished)
        XCTAssertNil(q.pause)
    }

    // MARK: Model changes

    func testModelChangeStopsAPaidBatchUntilConfirmed() {
        var q = queue(3, concurrency: 1, paid: true)
        translate(&q, a)
        XCTAssertFalse(q.changeModel(to: "mock-1"), "Same model")
        XCTAssertTrue(q.changeModel(to: "mock-2"))
        XCTAssertEqual(q.settings.modelID, "mock-2")
        XCTAssertEqual(q.state, .paused)
        XCTAssertEqual(q.pause?.reason, .modelChanged)
        XCTAssertTrue(q.awaitingConfirmation)
        XCTAssertEqual(q.item(a)?.state, .paused)
        XCTAssertFalse(q.resume(), "Needs a confirmation")
        XCTAssertEqual(q.state, .paused)
        XCTAssertTrue(q.resume(confirmed: true))
        XCTAssertFalse(q.awaitingConfirmation)
        XCTAssertEqual(q.nextRunnable(), [a])
    }

    func testModelChangeOnAFreeOrFinishedBatchOnlyRecordsTheModel() {
        var free = queue(2, concurrency: 1)
        translate(&free, a)
        XCTAssertTrue(free.changeModel(to: "mock-2"))
        XCTAssertEqual(free.state, .running)
        XCTAssertFalse(free.awaitingConfirmation)
        XCTAssertEqual(free.item(a)?.state, .translating)

        var done = queue(1, concurrency: 1, paid: true)
        translate(&done, a)
        done.complete(a, translatedTrackID: "t")
        XCTAssertTrue(done.changeModel(to: "mock-2"))
        XCTAssertEqual(done.state, .finished)
        XCTAssertFalse(done.awaitingConfirmation, "Nothing left that could be sent")

        var paused = queue(2, concurrency: 1, paid: true)
        translate(&paused, a)
        paused.cancel()
        XCTAssertTrue(paused.changeModel(to: "mock-2"))
        XCTAssertEqual(paused.pause?.reason, .user, "Already paused: the reason stays")
        XCTAssertTrue(paused.awaitingConfirmation)
    }

    // MARK: Loading a saved batch

    func testARunningBatchIsInterruptedOnLoad() {
        var q = queue(4, concurrency: 2)
        translate(&q, a)
        q.complete(a, translatedTrackID: "t")
        translate(&q, b)
        q.progress(b, completedLines: 7, totalLines: 10)
        q.begin(c)
        q.normalizeAfterLoad()
        XCTAssertEqual(q.state, .paused)
        XCTAssertEqual(q.pause, BatchQueue.Pause(reason: .interrupted))
        XCTAssertEqual(states(q), [.done, .paused, .paused, .waiting])
        XCTAssertEqual(q.item(b)?.completedLines, 7)
        XCTAssertFalse(q.awaitingConfirmation, "A free provider needs no confirmation")
        XCTAssertFalse(q.continuesAutomatically, "Offered, not continued by itself")
        XCTAssertEqual(q.nextRunnable(), [])
        XCTAssertTrue(q.resume())
        XCTAssertEqual(q.nextRunnable(), [b, c])
    }

    func testAPaidBatchAsksAgainAfterLoad() {
        var q = queue(3, concurrency: 2, paid: true)
        translate(&q, a)
        q.normalizeAfterLoad()
        XCTAssertTrue(q.awaitingConfirmation)
        XCTAssertFalse(q.resume())
        XCTAssertFalse(q.begin(b))
        XCTAssertEqual(q.nextRunnable(), [])
        XCTAssertEqual(q.state, .paused)
        XCTAssertTrue(q.resume(confirmed: true))
        XCTAssertFalse(q.awaitingConfirmation)
        XCTAssertEqual(q.nextRunnable(), [a, b])
        // In the same session a later cancel and resume needs no new confirmation.
        q.begin(a)
        q.cancel()
        XCTAssertTrue(q.resume())
    }

    func testPausesThatWouldContinueByThemselvesNeedATapAfterLoad() {
        for reason in [BatchQueue.PauseReason.system, .hostClosed] {
            var q = queue(2)
            translate(&q, a)
            q.pause(reason)
            q.normalizeAfterLoad()
            XCTAssertEqual(q.pause?.reason, .interrupted, "\(reason)")
            XCTAssertFalse(q.continuesAutomatically)
        }
        for reason in [BatchQueue.PauseReason.user, .account, .service, .modelChanged, .interrupted] {
            var q = queue(2)
            translate(&q, a)
            q.pause(reason, message: "kept")
            q.normalizeAfterLoad()
            XCTAssertEqual(q.pause?.reason, reason)
            XCTAssertEqual(q.pause?.message, "kept")
        }
    }

    func testAFinishedBatchStaysFinishedAfterLoad() {
        var clean = queue(1, concurrency: 1, paid: true)
        translate(&clean, a)
        clean.complete(a, translatedTrackID: "t")
        clean.normalizeAfterLoad()
        XCTAssertEqual(clean.state, .finished)
        XCTAssertFalse(clean.awaitingConfirmation, "Nothing could be sent any more")

        var withFailure = queue(2, concurrency: 1, paid: true)
        translate(&withFailure, a)
        withFailure.complete(a, translatedTrackID: "t")
        translate(&withFailure, b)
        withFailure.fail(b, message: "Bad", scope: .item)
        withFailure.normalizeAfterLoad()
        XCTAssertEqual(withFailure.state, .finished)
        XCTAssertTrue(withFailure.awaitingConfirmation, "Retrying would send requests")
        XCTAssertFalse(withFailure.retryFailed(), "Needs a confirmation after a relaunch")
        XCTAssertEqual(withFailure.item(b)?.state, .failed)
        XCTAssertTrue(withFailure.retryFailed(confirmed: true))
        XCTAssertEqual(withFailure.state, .running)
        XCTAssertFalse(withFailure.awaitingConfirmation)
        XCTAssertEqual(withFailure.nextRunnable(), [b])
    }

    func testNormalizingTwiceChangesNothingMore() {
        var q = queue(3, concurrency: 2, paid: true)
        translate(&q, a)
        q.begin(b)
        q.normalizeAfterLoad()
        let once = q
        q.normalizeAfterLoad()
        XCTAssertEqual(q, once)
    }

    // MARK: Totals

    func testTotals() {
        var q = BatchQueue(settings: settings(concurrency: 2), items: [
            newItem(a, lines: 100), newItem(b, lines: 200, existing: "t0"), newItem(c, lines: 300),
            newItem(d, lines: 400), newItem(ids[4], lines: 50), newItem(ids[5], lines: 0, problem: "unreadable"),
        ])
        var t = q.totals
        XCTAssertEqual(t.videos, 6)
        XCTAssertEqual([t.waiting, t.skipped, t.failed], [4, 1, 1])
        XCTAssertEqual(t.totalLines, 850, "Skipped videos do not count; unknown lengths count 0")
        XCTAssertEqual(t.completedLines, 0)
        XCTAssertEqual(t.finished, 1)
        XCTAssertEqual(t.remaining, 4)
        XCTAssertEqual(t.position, 3, "One skipped and one failed are behind us")
        XCTAssertEqual(t.fraction, 0)

        translate(&q, a, lines: 100)
        q.complete(a, translatedTrackID: "t1")
        translate(&q, c, lines: 300)
        q.progress(c, completedLines: 70, totalLines: 300)
        q.begin(d)
        t = q.totals
        XCTAssertEqual([t.done, t.skipped, t.translating, t.reading, t.waiting, t.failed, t.paused], [1, 1, 1, 1, 1, 1, 0])
        XCTAssertEqual(t.active, 2)
        XCTAssertEqual(t.completedLines, 170)
        XCTAssertEqual(t.totalLines, 850)
        XCTAssertEqual(t.fraction, 170.0 / 850.0, accuracy: 0.0001)
        XCTAssertEqual(t.finished, 2)
        XCTAssertEqual(t.remaining, 3)
        XCTAssertEqual(t.position, 4)
        XCTAssertEqual(t.done + t.skipped + t.translating + t.reading + t.waiting + t.failed + t.paused, t.videos)

        q.cancel()
        t = q.totals
        XCTAssertEqual(t.paused, 2)
        XCTAssertEqual(t.remaining, 3)
        XCTAssertEqual(t.completedLines, 170)
    }

    func testFractionFallsBackToVideosWhenLengthsAreUnknown() {
        var q = BatchQueue(settings: settings(concurrency: 1), items: [newItem(a, lines: 0), newItem(b, lines: 0)])
        XCTAssertEqual(q.totals.fraction, 0)
        q.begin(a)
        q.beginTranslating(a, totalLines: 0)
        q.complete(a, translatedTrackID: "t")
        XCTAssertEqual(q.totals.fraction, 0.5, accuracy: 0.0001)
        XCTAssertEqual(q.totals.position, 2)
        XCTAssertEqual(BatchQueue(settings: settings(), items: []).totals.fraction, 0)
    }

    func testPositionNeverExceedsTheNumberOfVideos() {
        var q = queue(1, concurrency: 1)
        translate(&q, a)
        q.complete(a, translatedTrackID: "t")
        XCTAssertEqual(q.totals.position, 1)
    }

    // MARK: Unknown ids

    func testUnknownIDsAreIgnoredByEveryTransition() {
        var q = queue(3)
        translate(&q, a)
        let before = q
        XCTAssertFalse(q.begin(unknown))
        XCTAssertFalse(q.consumeRetranslate(unknown))
        XCTAssertFalse(q.beginTranslating(unknown, totalLines: 5))
        XCTAssertFalse(q.progress(unknown, completedLines: 1, totalLines: 5))
        XCTAssertFalse(q.complete(unknown, translatedTrackID: "t"))
        XCTAssertFalse(q.skip(unknown, existingTrackID: "t"))
        XCTAssertEqual(q.fail(unknown, message: "x", scope: .item), .ignored)
        XCTAssertEqual(q.fail(unknown, message: "x", scope: .account(.signInRequired)), .ignored)
        XCTAssertEqual(q.fail(unknown, message: "x", scope: .service), .ignored)
        XCTAssertFalse(q.retryFailed([unknown]))
        XCTAssertNil(q.item(unknown))
        XCTAssertEqual(q, before)
    }

    // MARK: Codable

    func testCodableRoundTripInEveryState() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        var q = BatchQueue(id: UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!,
                           createdAt: Date(timeIntervalSince1970: 1_800_000_000),
                           settings: settings(concurrency: 2, retranslate: true, paid: true, provider: "anthropic-claude", model: "claude-opus-5-5"),
                           items: [newItem(a, lines: 120), newItem(b, lines: 80), newItem(c, lines: 0, problem: "Couldn't read it."),
                                   newItem(d, lines: 40), newItem(ids[4], lines: 9)])
        func roundTrip(_ queue: BatchQueue, _ note: String, line: UInt = #line) throws {
            let data = try encoder.encode(queue)
            XCTAssertEqual(try decoder.decode(BatchQueue.self, from: data), queue, note, line: line)
        }
        try roundTrip(q, "new")
        translate(&q, a, lines: 120)
        q.consumeRetranslate(a)
        q.progress(a, completedLines: 33, totalLines: 120)
        q.begin(b)
        try roundTrip(q, "running")
        q.complete(a, translatedTrackID: "tr:ar:emb:mkv:4")
        _ = q.fail(b, message: "Your API account has no remaining credit or quota.", scope: .account(.quotaExceeded))
        try roundTrip(q, "paused by the account")
        q.normalizeAfterLoad()
        XCTAssertTrue(q.awaitingConfirmation)
        try roundTrip(q, "after a reload")
        q.resume(confirmed: true)
        translate(&q, b, lines: 80)
        _ = q.fail(b, message: "Network problem: offline", scope: .service)
        try roundTrip(q, "with a failed video and a streak")
        q.cancel()
        try roundTrip(q, "cancelled")

        let json = try XCTUnwrap(String(data: try encoder.encode(q), encoding: .utf8))
        XCTAssertTrue(json.contains("\"state\":\"paused\""), json)
        XCTAssertTrue(json.contains("\"reason\":\"user\""), json)
        XCTAssertTrue(json.contains("\"providerID\":\"anthropic-claude\""), json)
    }

    func testDecodingToleratesMissingOptionalFieldsAndDuplicateVideos() throws {
        let json = """
        {"id":"AAAAAAAA-0000-0000-0000-000000000001","state":"running",
         "settings":{"providerID":"chatgpt-plan"},
         "items":[{"videoID":"00000000-0000-0000-0000-000000000001","sourceTrackID":"emb:mkv:4","state":"translating"},
                  {"videoID":"00000000-0000-0000-0000-000000000001","sourceTrackID":"emb:mkv:5","state":"waiting"},
                  {"videoID":"00000000-0000-0000-0000-000000000002","sourceTrackID":"ext:1","state":"done","totalLines":-4}]}
        """
        var q = try JSONDecoder().decode(BatchQueue.self, from: Data(json.utf8))
        XCTAssertEqual(q.version, 1)
        XCTAssertEqual(q.settings.concurrency, 1)
        XCTAssertEqual(q.settings.targetLanguage, "ar")
        XCTAssertTrue(q.settings.requiresConfirmation, "Unknown means ask first")
        XCTAssertEqual(q.items.map(\.videoID), [a, b])
        XCTAssertEqual(q.item(a)?.sourceTrackID, "emb:mkv:4")
        XCTAssertEqual(q.item(b)?.totalLines, 0)
        q.normalizeAfterLoad()
        XCTAssertEqual(q.state, .paused)
        XCTAssertEqual(q.item(a)?.state, .paused)
        XCTAssertTrue(q.awaitingConfirmation)
    }

    func testDecodingRejectsGarbage() {
        XCTAssertThrowsError(try JSONDecoder().decode(BatchQueue.self, from: Data("{}".utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(BatchQueue.self, from: Data("[1,2]".utf8)))
        let unknownState = """
        {"id":"AAAAAAAA-0000-0000-0000-000000000001","state":"exploded","settings":{"providerID":"x"},"items":[]}
        """
        XCTAssertThrowsError(try JSONDecoder().decode(BatchQueue.self, from: Data(unknownState.utf8)))
    }

    // MARK: Invariants under arbitrary sequences

    /// Small deterministic generator, so a failure can be reproduced from its seed.
    private struct Generator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state >> 33
        }
        mutating func pick(_ count: Int) -> Int { Int(next() % UInt64(count)) }
    }

    func testInvariantsHoldUnderRandomTransitionSequences() {
        for seed in 1...300 {
            var generator = Generator(state: UInt64(seed) &* 0x9E3779B97F4A7C15)
            let concurrency = 1 + generator.pick(3)
            let paid = generator.pick(2) == 0
            var q = BatchQueue(settings: settings(concurrency: concurrency, retranslate: generator.pick(4) == 0, paid: paid),
                               items: ids.map { newItem($0, lines: 5 + generator.pick(20), existing: generator.pick(6) == 0 ? "t0" : nil) })
            var settled: [UUID: BatchQueue.Item] = [:]
            for step in 0..<120 {
                let id = generator.pick(8) == 0 ? unknown : ids[generator.pick(ids.count)]
                switch generator.pick(16) {
                case 0, 1: q.begin(id)
                case 2: q.beginTranslating(id, totalLines: generator.pick(30))
                case 3: q.progress(id, completedLines: generator.pick(40) - 5, totalLines: generator.pick(30))
                case 4: q.complete(id, translatedTrackID: "t")
                case 5: q.skip(id, existingTrackID: "t")
                case 6: _ = q.fail(id, message: "m", scope: .item)
                case 7: _ = q.fail(id, message: "m", scope: .account(.planUsageLimitReached))
                case 8: _ = q.fail(id, message: "m", scope: .service)
                case 9: q.cancel()
                case 10: q.resume(confirmed: generator.pick(2) == 0)
                case 11: q.retryFailed(generator.pick(2) == 0 ? nil : [id], confirmed: generator.pick(2) == 0)
                case 12: q.pause(BatchQueue.PauseReason.allCases[generator.pick(BatchQueue.PauseReason.allCases.count)])
                case 13: q.normalizeAfterLoad()
                case 14: q.changeModel(to: "model-\(generator.pick(3))")
                default: q.consumeRetranslate(id)
                }
                let context = "seed \(seed) step \(step)"
                XCTAssertLessThanOrEqual(q.activeCount, q.settings.concurrency, context)
                XCTAssertEqual(q.state == .finished, !q.hasWorkLeft, context)
                XCTAssertEqual(q.pause != nil, q.state == .paused, context)
                if q.state != .running {
                    XCTAssertEqual(q.activeCount, 0, context)
                    XCTAssertEqual(q.nextRunnable(), [], context)
                }
                if q.awaitingConfirmation {
                    XCTAssertNotEqual(q.state, .running, context)
                    XCTAssertTrue(q.settings.requiresConfirmation, context)
                }
                XCTAssertLessThanOrEqual(q.nextRunnable().count, max(0, q.settings.concurrency - q.activeCount), context)
                XCTAssertTrue(q.nextRunnable().allSatisfy { q.item($0)?.state == .waiting }, context)
                let t = q.totals
                XCTAssertEqual(t.waiting + t.reading + t.translating + t.paused + t.done + t.skipped + t.failed, t.videos, context)
                XCTAssertLessThanOrEqual(t.completedLines, t.totalLines, context)
                XCTAssertTrue((0...1).contains(t.fraction), context)
                for item in q.items {
                    if let before = settled[item.videoID] {
                        XCTAssertEqual(item, before, "\(context): a done or skipped video changed")
                    } else if item.state.isSettled {
                        settled[item.videoID] = item
                    }
                    XCTAssertLessThanOrEqual(item.completedLines, max(item.totalLines, item.completedLines), context)
                    if item.state == .failed { XCTAssertNotNil(item.message, context) }
                }
            }
        }
    }
}
