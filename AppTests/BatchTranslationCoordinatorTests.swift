import XCTest
import SubtitleKit
import LibraryKit
import TranslationKit
@testable import Sable

/// BatchTranslationCoordinator with the real services, the bundled fixtures and the offline mock
/// provider (no network, no account). The mock answers one request per 0.4 s and declines a
/// request that contains `MockTranslationProvider.defaultFailureMarker`. Without the
/// `-mockTranslation` launch argument a mock job sends 20 lines per request, so a generated
/// 200-line subtitle file takes ten requests (4 s): long enough to cancel in the middle, while a
/// 3-line file is done after the first. The imported
/// videos are copies of one fixture, so their embedded subtitles are identical: the engine treats
/// identical subtitles as one job, and the batch lets the second video use the first one's result.
final class BatchTranslationCoordinatorTests: XCTestCase {
    private let mock = MockTranslationProvider.providerID
    private let mkvEnglish = "emb:mkv:4"

    // MARK: Two videos

    @MainActor
    func testTwoVideosAreTranslatedAndSavedLikeSingleTranslations() async throws {
        let services = try makeServices()
        let first = try importVideo(services, title: "Episode 01")
        let second = try importVideo(services, title: "Episode 02")
        let batch = services.batch

        batch.prepare([BatchSelection(videoID: first.id, sourceTrackID: mkvEnglish),
                       BatchSelection(videoID: second.id, sourceTrackID: mkvEnglish)],
                      providerID: mock, retranslate: false)
        XCTAssertNotNil(batch.readingProgress, "Reading the subtitles comes first")
        await wait("the batch finishes") { batch.queue?.state == .finished }

        let queue = try XCTUnwrap(batch.queue)
        XCTAssertNil(batch.preparation)
        XCTAssertNil(batch.pendingConfirmation, "The free mock needs no confirmation")
        XCTAssertEqual(queue.items.map(\.state), [.done, .done])
        XCTAssertEqual(queue.items.map(\.title), ["Episode 01", "Episode 02"])
        XCTAssertEqual(queue.settings.providerID, mock)
        XCTAssertEqual(queue.settings.concurrency, 2, "Two videos at a time with the mock")
        XCTAssertFalse(queue.settings.requiresConfirmation)
        XCTAssertEqual(queue.totals.finished, 2)
        XCTAssertEqual(queue.totals.fraction, 1, accuracy: 0.0001)
        for id in [first.id, second.id] {
            let item = try XCTUnwrap(services.library.item(id: id))
            XCTAssertEqual(item.translatedSubtitles.map(\.sourceTrackID), [mkvEnglish])
            XCTAssertEqual(item.translatedSubtitles.first?.language.primary, "ar")
            XCTAssertEqual(queue.item(id)?.translatedTrackID, item.translatedSubtitles.first?.id)
            let translation = try services.library.loadTranslation(try XCTUnwrap(item.translatedSubtitles.first))
            XCTAssertFalse(translation.cues.isEmpty)
            XCTAssertEqual(queue.item(id)?.totalLines, translation.cues.count)
            XCTAssertEqual(queue.item(id)?.completedLines, translation.cues.count)
        }

        await batch.flush()
        let saved = try XCTUnwrap(BatchTranslationCoordinator.load(from: batch.storeURL), "batch.json is written next to library.json")
        XCTAssertEqual(saved.state, .finished)
        XCTAssertEqual(saved.items.map(\.state), [.done, .done])
        XCTAssertEqual(batch.storeURL.deletingLastPathComponent().path, services.library.root.path)

        batch.discard()
        XCTAssertNil(batch.queue)
        await batch.flush()
        XCTAssertNil(BatchTranslationCoordinator.load(from: batch.storeURL), "Done forgets the batch record")
        XCTAssertEqual(services.library.item(id: first.id)?.translatedSubtitles.count, 1, "…but not the translations")
    }

    // MARK: Failures

    @MainActor
    func testAFailingVideoDoesNotStopTheOther() async throws {
        let services = try makeServices()
        let broken = try importVideo(services, title: "Broken")
        let fine = try importVideo(services, title: "Fine")
        let marked = try attachSubtitle(services, to: broken, lines: 6,
                                        firstLine: "This line fails \(MockTranslationProvider.defaultFailureMarker) on purpose.")
        let batch = services.batch

        batch.prepare([BatchSelection(videoID: broken.id, sourceTrackID: marked.id),
                       BatchSelection(videoID: fine.id, sourceTrackID: mkvEnglish)],
                      providerID: mock, retranslate: false)
        await wait("the batch finishes") { batch.queue?.state == .finished }

        var queue = try XCTUnwrap(batch.queue)
        XCTAssertEqual(queue.item(broken.id)?.state, .failed)
        XCTAssertEqual(queue.item(fine.id)?.state, .done, "The other video is translated all the same")
        XCTAssertTrue(queue.item(broken.id)?.message?.contains("Mock failure") ?? false, "\(String(describing: queue.item(broken.id)?.message))")
        XCTAssertNil(queue.pause, "An item-level failure never pauses the batch")
        XCTAssertTrue(queue.hasFailures)
        XCTAssertEqual(services.library.item(id: broken.id)?.translatedSubtitles.count, 0)
        XCTAssertEqual(services.library.item(id: fine.id)?.translatedSubtitles.count, 1)

        // Retry failed re-queues only the failed video.
        batch.retryFailed()
        await wait("the retry finishes") { batch.queue?.state == .finished && batch.queue?.item(broken.id)?.attempts == 2 }
        queue = try XCTUnwrap(batch.queue)
        XCTAssertEqual(queue.item(broken.id)?.state, .failed, "It still contains the failing line")
        XCTAssertEqual(queue.item(fine.id)?.attempts, 1, "A finished video is never redone")
        XCTAssertEqual(queue.item(fine.id)?.state, .done)
    }

    @MainActor
    func testAnUnreadableSourceIsListedAsFailed() async throws {
        let services = try makeServices()
        let video = try importVideo(services, title: "Episode 01")
        let other = try importVideo(services, title: "Episode 02")
        let batch = services.batch

        batch.prepare([BatchSelection(videoID: video.id, sourceTrackID: "ext:does-not-exist"),
                       BatchSelection(videoID: other.id, sourceTrackID: mkvEnglish)],
                      providerID: mock, retranslate: false)
        await wait("the batch finishes") { batch.queue?.state == .finished }
        let queue = try XCTUnwrap(batch.queue)
        XCTAssertEqual(queue.item(video.id)?.state, .failed)
        XCTAssertNotNil(queue.item(video.id)?.message)
        XCTAssertEqual(queue.item(other.id)?.state, .done)
    }

    // MARK: Cancel and resume

    @MainActor
    func testCancelThenResumeContinuesWithoutRedoingFinishedVideos() async throws {
        let services = try makeServices()
        let quick = try importVideo(services, title: "Quick")
        let long = try importVideo(services, title: "Long")
        let quickSubtitles = try attachSubtitle(services, to: quick, lines: 3, firstLine: "A short one.")
        let subtitles = try attachSubtitle(services, to: long, lines: 200)
        let batch = services.batch
        let longKey = TranslationJobKey(itemID: long.id, sourceTrackID: subtitles.id)

        batch.prepare([BatchSelection(videoID: quick.id, sourceTrackID: quickSubtitles.id),
                       BatchSelection(videoID: long.id, sourceTrackID: subtitles.id)],
                      providerID: mock, retranslate: false)
        await wait("the long video is part-way and the quick one is done") {
            (batch.queue?.item(long.id)?.completedLines ?? 0) > 0 && batch.queue?.item(quick.id)?.state == .done
        }
        XCTAssertEqual(batch.queue?.item(long.id)?.state, .translating)

        batch.cancel()
        var queue = try XCTUnwrap(batch.queue)
        XCTAssertEqual(queue.state, .paused)
        XCTAssertEqual(queue.pause?.reason, .user)
        XCTAssertEqual(queue.item(long.id)?.state, .paused)
        XCTAssertEqual(queue.item(quick.id)?.state, .done)
        await wait("the cancelled job stops") { !services.translation.isRunning(longKey) }
        let checkpoint = try XCTUnwrap(batch.queue?.item(long.id)?.completedLines)
        XCTAssertGreaterThan(checkpoint, 0)
        XCTAssertLessThan(checkpoint, 200, "Cancel must stop the job before it completes")
        XCTAssertEqual(services.library.item(id: long.id)?.translatedSubtitles.count, 0)
        XCTAssertEqual(batch.queue?.state, .paused, "A cancelled batch stays paused")

        batch.resume()
        XCTAssertEqual(batch.queue?.state, .running)
        var lowest = Int.max
        await wait("the resumed batch finishes") {
            if let item = batch.queue?.item(long.id), item.state == .translating { lowest = min(lowest, item.completedLines) }
            return batch.queue?.state == .finished
        }
        queue = try XCTUnwrap(batch.queue)
        XCTAssertEqual(queue.items.map(\.state), [.done, .done])
        XCTAssertGreaterThanOrEqual(lowest, checkpoint, "Resume continued from the checkpoint, not from 0")
        XCTAssertEqual(queue.item(quick.id)?.attempts, 1, "The finished video was not translated again")
        XCTAssertEqual(queue.item(long.id)?.attempts, 2)
        XCTAssertEqual(services.library.item(id: long.id)?.translatedSubtitles.map(\.sourceTrackID), [subtitles.id])
        let translation = try services.library.loadTranslation(try XCTUnwrap(services.library.item(id: long.id)?.translatedSubtitles.first))
        XCTAssertEqual(translation.cues.count, 200)
    }

    // MARK: Skip existing, translate again

    @MainActor
    func testASecondBatchSkipsTranslatedVideosUnlessToldToTranslateAgain() async throws {
        let services = try makeServices()
        let first = try importVideo(services, title: "Episode 01")
        let second = try importVideo(services, title: "Episode 02")
        let selection = [BatchSelection(videoID: first.id, sourceTrackID: mkvEnglish),
                         BatchSelection(videoID: second.id, sourceTrackID: mkvEnglish)]
        let batch = services.batch

        batch.prepare(selection, providerID: mock, retranslate: false)
        await wait("the first batch finishes") { batch.queue?.state == .finished && batch.preparation == nil }
        let firstBatchID = try XCTUnwrap(batch.queue?.id)
        let created = try XCTUnwrap(services.library.item(id: first.id)?.translatedSubtitles.first?.createdAt)

        // Skip existing (the default): nothing is translated, both are listed as skipped.
        batch.prepare(selection, providerID: mock, retranslate: false)
        await wait("the second batch replaces the first") { batch.queue.map { $0.id != firstBatchID } ?? false }
        var queue = try XCTUnwrap(batch.queue)
        XCTAssertEqual(queue.state, .finished)
        XCTAssertEqual(queue.items.map(\.state), [.skipped, .skipped])
        XCTAssertEqual(queue.items.map(\.attempts), [0, 0], "A skipped video never starts")
        XCTAssertEqual(queue.totals.fraction, 1, accuracy: 0.0001)
        XCTAssertEqual(services.library.item(id: first.id)?.translatedSubtitles.first?.createdAt, created)
        let secondBatchID = queue.id

        // Translate again: both videos are translated anew and saved under the same track.
        batch.prepare(selection, providerID: mock, retranslate: true)
        await wait("the third batch finishes") {
            guard let current = batch.queue, current.id != secondBatchID else { return false }
            return current.state == .finished
        }
        queue = try XCTUnwrap(batch.queue)
        XCTAssertEqual(queue.items.map(\.state), [.done, .done])
        XCTAssertTrue(queue.settings.retranslate)
        XCTAssertFalse(queue.items.contains { $0.retranslatePending })
        let again = try XCTUnwrap(services.library.item(id: first.id))
        XCTAssertEqual(again.translatedSubtitles.count, 1, "The new translation replaces the old one")
        XCTAssertGreaterThan(try XCTUnwrap(again.translatedSubtitles.first?.createdAt), created)
    }

    // MARK: Relaunch

    @MainActor
    func testARelaunchFindsTheBatchInterruptedAndResumeFinishesIt() async throws {
        let root = temporaryRoot()
        let services = try makeServices(root: root)
        let quick = try importVideo(services, title: "Quick")
        let long = try importVideo(services, title: "Long")
        let quickSubtitles = try attachSubtitle(services, to: quick, lines: 3, firstLine: "A short one.")
        let subtitles = try attachSubtitle(services, to: long, lines: 200)
        let longKey = TranslationJobKey(itemID: long.id, sourceTrackID: subtitles.id)
        let batch = services.batch

        batch.prepare([BatchSelection(videoID: quick.id, sourceTrackID: quickSubtitles.id),
                       BatchSelection(videoID: long.id, sourceTrackID: subtitles.id)],
                      providerID: mock, retranslate: false)
        await wait("the long video is part-way and the quick one is done") {
            (batch.queue?.item(long.id)?.completedLines ?? 0) > 0 && batch.queue?.item(quick.id)?.state == .done
        }
        // What is on disk at this moment is what a relaunch finds after the app was closed.
        await batch.flush()
        let onDisk = try Data(contentsOf: batch.storeURL)
        batch.cancel()
        await wait("the first launch's job stops") { !services.translation.isRunning(longKey) }
        await batch.flush()
        try onDisk.write(to: batch.storeURL, options: .atomic)

        let relaunched = try makeServices(root: root)
        let restored = try XCTUnwrap(relaunched.batch.queue, "The saved batch is loaded at launch")
        XCTAssertEqual(restored.state, .paused)
        XCTAssertEqual(restored.pause?.reason, .interrupted)
        XCTAssertEqual(restored.item(quick.id)?.state, .done)
        XCTAssertEqual(restored.item(long.id)?.state, .paused, "The video that was running is not listed as running")
        XCTAssertFalse(restored.awaitingConfirmation, "A free provider needs no confirmation")
        XCTAssertEqual(restored.totals.remaining, 1)
        XCTAssertFalse(relaunched.translation.isRunning(longKey), "Nothing runs before Resume")

        relaunched.batch.resume()
        await wait("the resumed batch finishes") { relaunched.batch.queue?.state == .finished }
        let finished = try XCTUnwrap(relaunched.batch.queue)
        XCTAssertEqual(finished.items.map(\.state), [.done, .done])
        XCTAssertEqual(finished.item(quick.id)?.attempts, 1, "The finished video was not translated again")
        XCTAssertEqual(relaunched.library.item(id: long.id)?.translatedSubtitles.map(\.sourceTrackID), [subtitles.id])
    }

    @MainActor
    func testAPaidBatchAsksForConfirmationAgainAfterARelaunch() async throws {
        let root = temporaryRoot()
        let services = try makeServices(root: root)
        let video = try importVideo(services, title: "Episode 01")
        let subtitles = try attachSubtitle(services, to: video, lines: 40)
        let key = TranslationJobKey(itemID: video.id, sourceTrackID: subtitles.id)

        // A batch of a paid provider that was running when the app was closed.
        let settings = BatchQueue.Settings(providerID: mock, modelID: services.translation.modelID(for: mock), targetLanguage: "ar",
                                           concurrency: 1, retranslate: false, requiresConfirmation: true)
        var saved = BatchQueue(settings: settings, items: [BatchQueue.NewItem(videoID: video.id, title: video.title,
                                                                              sourceTrackID: subtitles.id, totalLines: 40)])
        saved.begin(video.id)
        BatchTranslationCoordinator.write(saved, to: services.batch.storeURL)

        let relaunched = try makeServices(root: root)
        let batch = relaunched.batch
        XCTAssertEqual(batch.queue?.state, .paused)
        XCTAssertEqual(batch.queue?.awaitingConfirmation, true)

        batch.resume()
        await wait("the confirmation is shown") { batch.pendingConfirmation != nil }
        let confirmation = try XCTUnwrap(batch.pendingConfirmation)
        XCTAssertEqual(confirmation.purpose, .resume)
        XCTAssertEqual(confirmation.videos, 1)
        XCTAssertEqual(confirmation.estimate.cueCount, 40)
        XCTAssertGreaterThan(confirmation.estimate.requestCount, 0)
        XCTAssertEqual(batch.queue?.state, .paused, "Nothing is sent before the confirmation")
        XCTAssertFalse(relaunched.translation.isRunning(key))
        XCTAssertNil(relaunched.translation.job(for: key))

        batch.cancelPreparation()
        XCTAssertNil(batch.pendingConfirmation)
        XCTAssertEqual(batch.queue?.state, .paused, "Not now keeps the batch paused")
        XCTAssertEqual(batch.queue?.awaitingConfirmation, true)

        batch.resume()
        await wait("the confirmation is shown again") { batch.pendingConfirmation != nil }
        batch.confirm()
        XCTAssertEqual(batch.queue?.awaitingConfirmation, false)
        await wait("the confirmed batch finishes") { batch.queue?.state == .finished }
        XCTAssertEqual(batch.queue?.item(video.id)?.state, .done)
        XCTAssertEqual(relaunched.library.item(id: video.id)?.translatedSubtitles.count, 1)
    }

    // MARK: A confirmation covers the videos it showed, and no others

    @MainActor
    func testAfterARelaunchEveryRetryIsConfirmedForTheVideosItWouldSend() async throws {
        let root = temporaryRoot()
        let services = try makeServices(root: root)
        let failed = try importVideo(services, title: "Failed before")
        let other = try importVideo(services, title: "Also failed")
        let left = try importVideo(services, title: "Left")
        let failedSubtitles = try attachSubtitle(services, to: failed, lines: 9, firstLine: "The one that failed.")
        let otherSubtitles = try attachSubtitle(services, to: other, lines: 4, firstLine: "Another one that failed.")
        let leftSubtitles = try attachSubtitle(services, to: left, lines: 6, firstLine: "The one that was left.")
        let failedKey = TranslationJobKey(itemID: failed.id, sourceTrackID: failedSubtitles.id)
        let otherKey = TranslationJobKey(itemID: other.id, sourceTrackID: otherSubtitles.id)

        // A paid batch that was closed with two failed videos and one still to do.
        var saved = BatchQueue(settings: paidSettings(services, providerID: mock), items: [
            BatchQueue.NewItem(videoID: failed.id, title: failed.title, sourceTrackID: failedSubtitles.id, totalLines: 9),
            BatchQueue.NewItem(videoID: other.id, title: other.title, sourceTrackID: otherSubtitles.id, totalLines: 4),
            BatchQueue.NewItem(videoID: left.id, title: left.title, sourceTrackID: leftSubtitles.id, totalLines: 6),
        ])
        for id in [failed.id, other.id] {
            saved.begin(id)
            saved.beginTranslating(id, totalLines: 0)
            XCTAssertEqual(saved.fail(id, message: "Network problem: offline", scope: .item), .itemFailed)
        }
        BatchTranslationCoordinator.write(saved, to: services.batch.storeURL)

        let relaunched = try makeServices(root: root)
        let batch = relaunched.batch
        XCTAssertEqual(batch.queue?.state, .paused)
        XCTAssertEqual(batch.queue?.awaitingConfirmation, true)

        // Resume shows, and confirms, the one video that is left.
        batch.resume()
        await wait("the confirmation is shown") { batch.pendingConfirmation != nil }
        XCTAssertEqual(batch.pendingConfirmation?.purpose, .resume)
        XCTAssertEqual(batch.pendingConfirmation?.videos, 1)
        XCTAssertEqual(batch.pendingConfirmation?.estimate.cueCount, 6)
        batch.confirm()
        await wait("the confirmed video is translated") { batch.queue?.state == .finished }
        XCTAssertEqual(batch.queue?.item(left.id)?.state, .done)
        XCTAssertEqual(batch.queue?.totals.failed, 2)

        // The failed videos were in no confirmation of this launch: a retry asks for its own.
        batch.retryFailed([failed.id])
        await wait("the retry asks first", timeout: 20) { batch.pendingConfirmation != nil }
        XCTAssertEqual(batch.pendingConfirmation?.purpose, .retryFailed)
        XCTAssertEqual(batch.pendingConfirmation?.videos, 1)
        XCTAssertEqual(batch.pendingConfirmation?.estimate.cueCount, 9)
        XCTAssertNil(relaunched.translation.job(for: failedKey), "Nothing is sent before the confirmation")
        batch.confirm()
        await wait("the retried video is translated") {
            batch.queue?.item(failed.id)?.state == .done && batch.queue?.state == .finished
        }

        // …and confirming one retry does not cover the other failed video.
        batch.retryFailed()
        await wait("the second retry asks too", timeout: 20) { batch.pendingConfirmation != nil }
        XCTAssertEqual(batch.pendingConfirmation?.videos, 1)
        XCTAssertEqual(batch.pendingConfirmation?.estimate.cueCount, 4)
        XCTAssertNil(relaunched.translation.job(for: otherKey), "Nothing is sent before the confirmation")
        batch.confirm()
        await wait("the last video is translated") { batch.queue?.item(other.id)?.state == .done }
        XCTAssertEqual(relaunched.library.item(id: other.id)?.translatedSubtitles.count, 1)
    }

    @MainActor
    func testAVideoThatWasInNoEstimateIsNotSentUnderTheConfirmation() async throws {
        let root = temporaryRoot()
        let services = try makeServices(root: root)
        let readable = try importVideo(services, title: "Readable")
        let late = try importVideo(services, title: "Readable later")
        let readableSubtitles = try attachSubtitle(services, to: readable, lines: 12, firstLine: "The one that can be read.")
        let lateSubtitles = try attachSubtitle(services, to: late, lines: 9, firstLine: "The one that cannot be read yet.")
        let lateKey = TranslationJobKey(itemID: late.id, sourceTrackID: lateSubtitles.id)
        let saved = BatchQueue(settings: paidSettings(services, providerID: mock), items: [
            BatchQueue.NewItem(videoID: readable.id, title: readable.title, sourceTrackID: readableSubtitles.id, totalLines: 12),
            BatchQueue.NewItem(videoID: late.id, title: late.title, sourceTrackID: lateSubtitles.id, totalLines: 9),
        ])
        BatchTranslationCoordinator.write(saved, to: services.batch.storeURL)
        // The second video's subtitles cannot be read while the confirmation is prepared.
        let location = try hideSubtitleFile(lateSubtitles, of: late, in: services)

        let relaunched = try makeServices(root: root)
        let batch = relaunched.batch
        batch.resume()
        await wait("the confirmation is shown") { batch.pendingConfirmation != nil }
        XCTAssertEqual(batch.pendingConfirmation?.videos, 1)
        XCTAssertEqual(batch.pendingConfirmation?.unreadable, 1)
        XCTAssertEqual(batch.pendingConfirmation?.estimate.cueCount, 12, "The unreadable video is not in the totals")

        // They can be read again when its turn comes: it still was in no estimate.
        try FileManager.default.moveItem(at: location.hidden, to: location.file)
        batch.confirm()
        await wait("the batch finishes") { batch.queue?.state == .finished }
        XCTAssertEqual(batch.queue?.item(readable.id)?.state, .done)
        XCTAssertEqual(batch.queue?.item(late.id)?.state, .failed)
        XCTAssertEqual(batch.queue?.item(late.id)?.message, BatchTranslationCoordinator.unconfirmedMessage)
        XCTAssertNil(relaunched.translation.job(for: lateKey), "Nothing was sent for the video the confirmation left out")
        XCTAssertEqual(relaunched.library.item(id: late.id)?.translatedSubtitles.count, 0)

        // Retry shows its own confirmation, and only then translates it.
        batch.retryFailed([late.id])
        await wait("the retry asks first", timeout: 20) { batch.pendingConfirmation != nil }
        XCTAssertEqual(batch.pendingConfirmation?.videos, 1)
        XCTAssertEqual(batch.pendingConfirmation?.estimate.cueCount, 9)
        XCTAssertNil(relaunched.translation.job(for: lateKey))
        batch.confirm()
        await wait("the retried video is translated") { batch.queue?.item(late.id)?.state == .done }
        XCTAssertEqual(relaunched.library.item(id: late.id)?.translatedSubtitles.count, 1)
    }

    @MainActor
    func testARetryWithdrawsAConfirmationThatWouldNoLongerMatch() async throws {
        let root = temporaryRoot()
        let services = try makeServices(root: root)
        let failed = try importVideo(services, title: "Failed before")
        let left = try importVideo(services, title: "Left")
        let failedSubtitles = try attachSubtitle(services, to: failed, lines: 9, firstLine: "The one that failed.")
        let leftSubtitles = try attachSubtitle(services, to: left, lines: 6, firstLine: "The one that was left.")
        var saved = BatchQueue(settings: paidSettings(services, providerID: mock), items: [
            BatchQueue.NewItem(videoID: failed.id, title: failed.title, sourceTrackID: failedSubtitles.id, totalLines: 9),
            BatchQueue.NewItem(videoID: left.id, title: left.title, sourceTrackID: leftSubtitles.id, totalLines: 6),
        ])
        saved.begin(failed.id)
        saved.beginTranslating(failed.id, totalLines: 0)
        XCTAssertEqual(saved.fail(failed.id, message: "Network problem: offline", scope: .item), .itemFailed)
        BatchTranslationCoordinator.write(saved, to: services.batch.storeURL)

        let relaunched = try makeServices(root: root)
        let batch = relaunched.batch
        batch.resume()
        await wait("the confirmation is shown") { batch.pendingConfirmation != nil }
        XCTAssertEqual(batch.pendingConfirmation?.videos, 1)
        XCTAssertEqual(batch.pendingConfirmation?.estimate.cueCount, 6)

        // The failed row's Retry is on screen under the confirmation. Tapping it puts a second
        // video in the queue, so the confirmation that showed one video is taken back.
        batch.retryFailed([failed.id])
        XCTAssertNil(batch.preparation, "The confirmation for one video is withdrawn")
        XCTAssertEqual(batch.queue?.item(failed.id)?.state, .waiting)
        XCTAssertEqual(batch.queue?.state, .paused)
        XCTAssertEqual(batch.queue?.awaitingConfirmation, true)
        batch.confirm()
        XCTAssertEqual(batch.queue?.state, .paused, "There is nothing to confirm any more")

        // Resume shows both.
        batch.resume()
        await wait("the confirmation for both is shown") { batch.pendingConfirmation != nil }
        XCTAssertEqual(batch.pendingConfirmation?.videos, 2)
        XCTAssertEqual(batch.pendingConfirmation?.estimate.cueCount, 15)
        batch.confirm()
        await wait("both are translated") { batch.queue?.state == .finished }
        XCTAssertEqual(batch.queue?.items.map(\.state), [.done, .done])
    }

    @MainActor
    func testAModelChangeAsksAgainAlsoForAVideoThatFailedBeforeIt() async throws {
        let root = temporaryRoot()
        let services = try makeServices(root: root)
        let claude = ClaudeTranslationProvider.providerID
        try XCTSkipIf(services.translation.hasClaudeKey, "This simulator's Keychain holds a Claude key; the test must not send anything")
        let failing = try importVideo(services, title: "Fails first")
        let waiting = try importVideo(services, title: "Waits")
        let failingSubtitles = try attachSubtitle(services, to: failing, lines: 9, firstLine: "The one that fails.")
        let waitingSubtitles = try attachSubtitle(services, to: waiting, lines: 6, firstLine: "The one that waits.")
        let failingKey = TranslationJobKey(itemID: failing.id, sourceTrackID: failingSubtitles.id)
        // One video at a time, so the order of events below is fixed.
        let saved = BatchQueue(settings: paidSettings(services, providerID: claude), items: [
            BatchQueue.NewItem(videoID: failing.id, title: failing.title, sourceTrackID: failingSubtitles.id, totalLines: 9),
            BatchQueue.NewItem(videoID: waiting.id, title: waiting.title, sourceTrackID: waitingSubtitles.id, totalLines: 6),
        ])
        BatchTranslationCoordinator.write(saved, to: services.batch.storeURL)

        let relaunched = try makeServices(root: root)
        let batch = relaunched.batch
        let originalModel = relaunched.settings.claudeModelID
        defer { relaunched.settings.claudeModelID = originalModel }
        batch.resume()
        await wait("the confirmation is shown") { batch.pendingConfirmation != nil }
        XCTAssertEqual(batch.pendingConfirmation?.videos, 2)

        // After the totals were shown the first video's subtitles become unreadable: it fails on
        // its own. The second one stops the batch at the missing key.
        let location = try hideSubtitleFile(failingSubtitles, of: failing, in: relaunched)
        batch.confirm()
        await wait("the first video failed and the batch paused at the missing key") {
            batch.queue?.item(failing.id)?.state == .failed && batch.queue?.pause?.reason == .account
        }
        XCTAssertEqual(batch.queue?.item(waiting.id)?.state, .paused)

        // Another model is chosen in Settings: Resume asks again for what is left.
        let otherModel = try XCTUnwrap(ClaudeModels.options.first { $0.id != originalModel })
        relaunched.settings.claudeModelID = otherModel.id
        batch.resume()
        await wait("the new model is confirmed first") { batch.pendingConfirmation != nil }
        XCTAssertEqual(batch.pendingConfirmation?.videos, 1)
        XCTAssertEqual(batch.queue?.settings.modelID, otherModel.id)
        batch.confirm()
        await wait("the batch pauses at the missing key again") {
            batch.preparation == nil && batch.queue?.pause?.reason == .account && batch.queue?.item(waiting.id)?.attempts == 2
        }

        // The failed video was only ever confirmed with the old model and its price.
        try FileManager.default.moveItem(at: location.hidden, to: location.file)
        batch.retryFailed([failing.id])
        await wait("the retry asks first", timeout: 20) { batch.pendingConfirmation != nil }
        XCTAssertEqual(batch.pendingConfirmation?.purpose, .retryFailed)
        XCTAssertEqual(batch.pendingConfirmation?.videos, 1)
        XCTAssertNil(relaunched.translation.job(for: failingKey), "Nothing is sent with the new model before it is confirmed")
        batch.discard()
    }

    // MARK: Paid providers and account problems

    @MainActor
    func testAPaidProviderWaitsForOneConfirmationAndAMissingKeyPausesTheWholeBatch() async throws {
        let services = try makeServices()
        let first = try importVideo(services, title: "Episode 01")
        let second = try importVideo(services, title: "Episode 02")
        let batch = services.batch
        let claude = ClaudeTranslationProvider.providerID
        try XCTSkipIf(services.translation.hasClaudeKey, "This simulator's Keychain holds a Claude key; the test must not send anything")

        batch.prepare([BatchSelection(videoID: first.id, sourceTrackID: mkvEnglish),
                       BatchSelection(videoID: second.id, sourceTrackID: mkvEnglish)],
                      providerID: claude, retranslate: false)
        await wait("the confirmation is shown") { batch.pendingConfirmation != nil }
        let confirmation = try XCTUnwrap(batch.pendingConfirmation)
        XCTAssertEqual(confirmation.purpose, .start)
        XCTAssertEqual(confirmation.providerID, claude)
        XCTAssertEqual(confirmation.videos, 2)
        XCTAssertEqual(confirmation.skipped, 0)
        let single = try XCTUnwrap(services.library.item(id: first.id))
        let tracks = await services.subtitles.tracks(for: single)
        let track = try XCTUnwrap(tracks.first { $0.id == mkvEnglish })
        let document = try await services.subtitles.document(for: track, item: single)
        XCTAssertEqual(confirmation.estimate.cueCount, document.cues.count * 2, "One estimate for all videos")
        XCTAssertGreaterThan(confirmation.estimate.estimatedInputTokens, 0)
        XCTAssertNil(batch.queue, "Nothing starts before the confirmation")

        batch.cancelPreparation()
        XCTAssertNil(batch.pendingConfirmation)
        XCTAssertNil(batch.queue, "Not now starts nothing")

        batch.prepare([BatchSelection(videoID: first.id, sourceTrackID: mkvEnglish),
                       BatchSelection(videoID: second.id, sourceTrackID: mkvEnglish)],
                      providerID: claude, retranslate: false)
        await wait("the confirmation is shown again") { batch.pendingConfirmation != nil }
        batch.confirm()
        XCTAssertEqual(batch.queue?.settings.requiresConfirmation, true)
        XCTAssertEqual(batch.queue?.settings.concurrency, 2, "Two videos at a time with Claude")

        // No key is saved: an account problem pauses the batch instead of failing both videos.
        await wait("the batch pauses") { batch.queue?.state == .paused }
        var queue = try XCTUnwrap(batch.queue)
        XCTAssertEqual(queue.pause?.reason, .account)
        XCTAssertEqual(queue.pause?.accountIssue, .missingAPIKey)
        XCTAssertEqual(queue.pause?.message, TranslationService.message(for: TranslationError.missingAPIKey),
                       "The same message the Translate sheet shows")
        XCTAssertFalse(queue.hasFailures)
        XCTAssertEqual(queue.totals.remaining, 2)
        XCTAssertEqual(services.library.item(id: first.id)?.translatedSubtitles.count, 0)

        // Resume in the same session needs no new confirmation; the key is still missing.
        batch.resume()
        XCTAssertNil(batch.pendingConfirmation)
        await wait("the batch pauses again") { batch.queue?.state == .paused && (batch.queue?.items.first?.attempts ?? 0) >= 2 }
        queue = try XCTUnwrap(batch.queue)
        XCTAssertEqual(queue.pause?.accountIssue, .missingAPIKey)
        XCTAssertFalse(queue.hasFailures)
        batch.discard()
    }

    // MARK: Review

    @MainActor
    func testReviewPicksEachVideosOwnSourceWithTheSingleSheetRule() async throws {
        let services = try makeServices()
        let first = try importVideo(services, title: "Episode 01")
        let second = try importVideo(services, title: "Episode 02")
        let external = try attachSubtitle(services, to: second, lines: 4)
        let model = BatchTranslationSheetModel(services: services,
                                               request: BatchSheetRequest(videoIDs: [first.id, second.id, UUID(), first.id]))
        XCTAssertEqual(model.entries.map(\.title), ["Episode 01", "Episode 02"], "Unknown and repeated videos are left out")
        XCTAssertEqual(model.screen, .review)
        XCTAssertFalse(model.canStart, "Not before the tracks are listed")

        await model.onAppear()
        XCTAssertTrue(services.batch.isSheetVisible)
        XCTAssertTrue(model.entries.allSatisfy(\.isLoaded))
        XCTAssertEqual(model.entries.map(\.sourceTrackID), [mkvEnglish, mkvEnglish],
                       "The embedded English default track, as in the Translate sheet")
        XCTAssertEqual(model.entries[0].candidates.map(\.id), ["emb:mkv:4", "emb:mkv:5", "emb:mkv:6"])
        XCTAssertEqual(model.entries[1].candidates.last?.id, external.id)
        XCTAssertTrue(model.entries.allSatisfy(\.isIncluded))
        XCTAssertEqual(model.includedCount, 2)
        XCTAssertEqual(model.alreadyTranslatedCount, 0)
        XCTAssertTrue(model.canStart)
        XCTAssertTrue(model.skipExisting, "Skipping translated videos is the default")

        // Each video keeps its own choice; a switch leaves a video out.
        model.selectSource(external.id, for: second.id)
        model.selectSource("ext:of-another-video", for: first.id)
        XCTAssertEqual(model.entries.map(\.sourceTrackID), [mkvEnglish, external.id])
        model.toggleIncluded(first.id)
        XCTAssertEqual(model.selection, [BatchSelection(videoID: second.id, sourceTrackID: external.id)])
        model.toggleIncluded(first.id)
        XCTAssertEqual(model.selection.map(\.videoID), [first.id, second.id], "In the order they were selected")

        // After a batch, the same videos are shown as already translated.
        services.batch.prepare(model.selection, providerID: mock, retranslate: false)
        await wait("the batch finishes") { services.batch.queue?.state == .finished }
        let later = BatchTranslationSheetModel(services: services, request: BatchSheetRequest(videoIDs: [first.id, second.id]))
        await later.onAppear()
        XCTAssertEqual(later.screen, .review, "A finished batch is replaced without asking")
        XCTAssertEqual(later.entries.map(\.hasTranslation), [true, false],
                       "The second video's default track has no translation; its attached file has one")
        XCTAssertEqual(later.alreadyTranslatedCount, 1)
        later.selectSource(external.id, for: second.id)
        XCTAssertEqual(later.alreadyTranslatedCount, 2)

        // Without a selection the sheet shows the current batch.
        let viewer = BatchTranslationSheetModel(services: services, request: BatchSheetRequest())
        XCTAssertEqual(viewer.screen, .progress)
        services.batch.discard()
        XCTAssertEqual(viewer.screen, .empty)
        services.batch.sheetDisappeared()
        XCTAssertFalse(services.batch.isSheetVisible)
    }

    @MainActor
    func testANewSelectionAsksBeforeReplacingAnUnfinishedBatch() async throws {
        let services = try makeServices()
        let running = try importVideo(services, title: "Running")
        let other = try importVideo(services, title: "Other")
        let subtitles = try attachSubtitle(services, to: running, lines: 200)
        let batch = services.batch
        batch.prepare([BatchSelection(videoID: running.id, sourceTrackID: subtitles.id)], providerID: mock, retranslate: false)
        await wait("the batch runs") { batch.queue?.state == .running }
        XCTAssertTrue(batch.hasUnfinishedBatch)

        let keeping = BatchTranslationSheetModel(services: services, request: BatchSheetRequest(videoIDs: [other.id]))
        XCTAssertEqual(keeping.screen, .replace)
        keeping.keepCurrentBatch()
        XCTAssertEqual(keeping.screen, .progress, "View current batch")
        XCTAssertFalse(keeping.isReviewing)
        XCTAssertFalse(keeping.batchStarted, "Looking at the current batch starts none, so the library keeps its selection")

        let replacing = BatchTranslationSheetModel(services: services, request: BatchSheetRequest(videoIDs: [other.id]))
        XCTAssertEqual(replacing.screen, .replace)
        replacing.confirmReplace()
        XCTAssertEqual(replacing.screen, .review)
        XCTAssertEqual(batch.queue?.state, .running, "The old batch goes on until the new one starts")

        // Starting the new batch replaces the old one; its unfinished video is simply not continued.
        let oldID = try XCTUnwrap(batch.queue?.id)
        batch.prepare([BatchSelection(videoID: other.id, sourceTrackID: mkvEnglish)], providerID: mock, retranslate: false)
        await wait("the new batch finishes") { batch.queue.map { $0.id != oldID && $0.state == .finished } ?? false }
        XCTAssertEqual(batch.queue?.items.map(\.videoID), [other.id])
        await wait("the replaced batch's job stops") {
            !services.translation.isRunning(TranslationJobKey(itemID: running.id, sourceTrackID: subtitles.id))
        }
        XCTAssertEqual(services.library.item(id: running.id)?.translatedSubtitles.count, 0)
        XCTAssertEqual(services.library.item(id: other.id)?.translatedSubtitles.count, 1)
    }

    // MARK: Library changes

    @MainActor
    func testARemovedVideoLeavesTheBatch() async throws {
        let services = try makeServices()
        let kept = try importVideo(services, title: "Kept")
        let removed = try importVideo(services, title: "Removed")
        // Different text, so the two videos are two jobs that run side by side.
        let keptSubtitles = try attachSubtitle(services, to: kept, lines: 100, firstLine: "The one that stays.")
        let removedSubtitles = try attachSubtitle(services, to: removed, lines: 100, firstLine: "The one that goes.")
        let batch = services.batch

        batch.prepare([BatchSelection(videoID: kept.id, sourceTrackID: keptSubtitles.id),
                       BatchSelection(videoID: removed.id, sourceTrackID: removedSubtitles.id)],
                      providerID: mock, retranslate: false)
        await wait("both videos are being translated") { batch.queue?.totals.translating == 2 }

        try services.removeItem(id: removed.id)
        batch.libraryDidChange()   // the library screen does this on every library revision
        XCTAssertEqual(batch.queue?.items.map(\.videoID), [kept.id])
        await wait("the remaining video finishes") { batch.queue?.state == .finished }
        XCTAssertEqual(batch.queue?.items.map(\.state), [.done])
        XCTAssertEqual(services.library.item(id: kept.id)?.translatedSubtitles.count, 1)
    }

    // MARK: Jobs without a player

    @MainActor
    func testAJobStartedWithoutAPlayerReportsItsOutcome() async throws {
        let services = try makeServices()
        let video = try importVideo(services, title: "Episode 01")
        let subtitles = try attachSubtitle(services, to: video, lines: 5)
        let service = services.translation
        let item = try XCTUnwrap(services.library.item(id: video.id))
        let tracks = await services.subtitles.tracks(for: item)
        let track = try XCTUnwrap(tracks.first { $0.id == subtitles.id })
        let document = try await services.subtitles.document(for: track, item: item)
        let spec = service.makeSpec(itemID: video.id, track: track, document: document, providerID: mock)
        let key = TranslationJobKey(itemID: video.id, sourceTrackID: track.id)

        let nothing = await service.outcome(for: key)
        XCTAssertEqual(nothing, .stopped(bySystem: false), "No job has run for this track")

        var reported: [Int] = []
        let revision = services.libraryRevision
        service.start(spec, key: key, services: services, onProgress: { reported.append($0.completedCues) })
        XCTAssertTrue(service.isRunning(key))
        let outcome = await service.outcome(for: key)
        let translatedID = SubtitleTrackDescriptor.translatedID(target: .arabic, sourceTrackID: track.id)
        XCTAssertEqual(outcome, .completed(trackID: translatedID))
        XCTAssertFalse(service.isRunning(key))
        XCTAssertEqual(reported, reported.sorted(), "Progress never goes backwards")
        XCTAssertNotEqual(services.libraryRevision, revision, "An open player learns about the new track from the revision")
        XCTAssertEqual(services.library.item(id: video.id)?.translatedSubtitles.map(\.id), [translatedID])
        let again = await service.outcome(for: key)
        XCTAssertEqual(again, outcome, "The outcome of the last job stays available")

        // A cancelled job reports that it stopped; a failing one reports the provider's error.
        let longSubtitles = try attachSubtitle(services, to: video, lines: 60)
        let refreshed = try XCTUnwrap(services.library.item(id: video.id))
        let refreshedTracks = await services.subtitles.tracks(for: refreshed)
        let longTrack = try XCTUnwrap(refreshedTracks.first { $0.id == longSubtitles.id })
        let longDocument = try await services.subtitles.document(for: longTrack, item: refreshed)
        let longKey = TranslationJobKey(itemID: video.id, sourceTrackID: longTrack.id)
        service.start(service.makeSpec(itemID: video.id, track: longTrack, document: longDocument, providerID: mock),
                      key: longKey, services: services)
        service.cancel(longKey)
        let cancelled = await service.outcome(for: longKey)
        XCTAssertEqual(cancelled, .stopped(bySystem: false))

        let unknownKey = TranslationJobKey(itemID: video.id, sourceTrackID: "ext:unknown-provider")
        var unknownSpec = spec
        unknownSpec.providerID = "no-such-provider"
        service.start(unknownSpec, key: unknownKey, services: services)
        let failed = await service.outcome(for: unknownKey)
        guard case let .failed(message, error) = failed else { return XCTFail("Expected a failure, got \(failed)") }
        XCTAssertFalse(message.isEmpty)
        XCTAssertEqual(error, .providerUnavailable("Unknown translation provider."))
    }

    // MARK: Wording

    func testProgressAndStripWording() throws {
        XCTAssertEqual(BatchFormat.grouped(0), "0")
        XCTAssertEqual(BatchFormat.grouped(999), "999")
        XCTAssertEqual(BatchFormat.grouped(1380), "1\u{202F}380")
        XCTAssertEqual(BatchFormat.grouped(1_234_567), "1\u{202F}234\u{202F}567")

        let ids = (1...3).map { UUID(uuidString: "00000000-0000-0000-0000-00000000000\($0)")! }
        let settings = BatchQueue.Settings(providerID: "mock", modelID: "m", targetLanguage: "ar", concurrency: 1,
                                           retranslate: false, requiresConfirmation: false)
        var queue = BatchQueue(settings: settings, items: [
            BatchQueue.NewItem(videoID: ids[0], title: "A", sourceTrackID: "emb:mkv:4", totalLines: 1000),
            BatchQueue.NewItem(videoID: ids[1], title: "B", sourceTrackID: "emb:mkv:4", totalLines: 500),
            BatchQueue.NewItem(videoID: ids[2], title: "C", sourceTrackID: "emb:mkv:4", totalLines: 300, existingTranslationID: "tr:ar:emb:mkv:4"),
        ])
        XCTAssertEqual(BatchFormat.progressLine(queue.totals), "1 of 3 videos · 0 / 1\u{202F}500 lines")
        XCTAssertEqual(BatchFormat.strip(queue).text, "Translating 2 of 3")
        XCTAssertEqual(BatchFormat.strip(queue).action, "View")

        queue.begin(ids[0])
        queue.beginTranslating(ids[0], totalLines: 1000)
        queue.progress(ids[0], completedLines: 120, totalLines: 1000)
        XCTAssertEqual(BatchFormat.stateText(queue.items[0]), "Translating (120 / 1\u{202F}000 lines)")
        XCTAssertEqual(BatchFormat.stateText(queue.items[2]), "Skipped (already translated)")
        XCTAssertEqual(BatchFormat.stateWord(.skipped), "Skipped")

        queue.cancel()
        let paused = BatchFormat.strip(queue)
        XCTAssertEqual(paused.text, "Batch paused · 2 left")
        XCTAssertEqual(paused.action, "Resume")
        XCTAssertTrue(paused.resumes)
        XCTAssertEqual(BatchFormat.stateText(queue.items[0]), "Paused (120 / 1\u{202F}000 lines)")
        XCTAssertEqual(BatchFormat.stateTitle(queue), "Paused")

        queue.resume()
        queue.begin(ids[0])
        queue.beginTranslating(ids[0], totalLines: 1000)
        _ = queue.fail(ids[0], message: "You've reached your ChatGPT plan's usage limit.", scope: .account(.planUsageLimitReached))
        XCTAssertEqual(BatchFormat.strip(queue).action, "View", "An account problem is looked at, not resumed blindly")
        XCTAssertFalse(BatchFormat.strip(queue).resumes)
        XCTAssertEqual(BatchFormat.pauseText(try XCTUnwrap(queue.pause)), "You've reached your ChatGPT plan's usage limit.")
    }

    // MARK: Helpers

    private func temporaryRoot() -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SableBatchTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }
        return root
    }

    /// Services on `root` (a new temporary library when nil), with the batch coordinator attached
    /// the way the library screen attaches it.
    @MainActor
    private func makeServices(root: URL? = nil) throws -> AppServices {
        let services = try AppServices(root: root ?? temporaryRoot())
        services.batch.attach(services)
        return services
    }

    private func fixtureURL(_ name: String) throws -> URL {
        let directory = try XCTUnwrap(Bundle.main.url(forResource: "UITestFixtures", withExtension: nil),
                                      "UITestFixtures is missing from the Debug app bundle")
        return directory.appendingPathComponent(name)
    }

    /// The settings of a batch whose provider needs a confirmation, one video at a time. With
    /// the mock's id the batch behaves like a paid one and still runs offline.
    @MainActor
    private func paidSettings(_ services: AppServices, providerID: String) -> BatchQueue.Settings {
        BatchQueue.Settings(providerID: providerID, modelID: services.translation.modelID(for: providerID), targetLanguage: "ar",
                            concurrency: 1, retranslate: false, requiresConfirmation: true)
    }

    /// Makes an attached subtitle file unreadable, also when it was read before. Move `hidden`
    /// back to `file` to make it readable again.
    @MainActor
    private func hideSubtitleFile(_ ref: ExternalSubtitleRef, of item: MediaItem,
                                  in services: AppServices) throws -> (file: URL, hidden: URL) {
        let file = services.library.subtitleURL(for: ref)
        let hidden = file.appendingPathExtension("hidden")
        try FileManager.default.moveItem(at: file, to: hidden)
        services.subtitles.forget(itemID: item.id)
        return (file, hidden)
    }

    /// A copy of night-roof.mkv (embedded English SRT `emb:mkv:4`, 9 lines) under `title`.
    @MainActor
    private func importVideo(_ services: AppServices, title: String) throws -> MediaItem {
        var item = try services.library.importVideo(from: try fixtureURL("night-roof.mkv"), copy: true)
        item.title = title
        try services.library.update(item)
        return services.library.item(id: item.id) ?? item
    }

    /// Attaches a generated English SRT file with `lines` lines to `item`.
    @MainActor
    private func attachSubtitle(_ services: AppServices, to item: MediaItem, lines: Int,
                                firstLine: String = "Line 1 of the story.") throws -> ExternalSubtitleRef {
        var text = ""
        for index in 0..<lines {
            let line = index == 0 ? firstLine : "Line \(index + 1) of the story."
            text += "\(index + 1)\n\(Self.timestamp(index * 2)) --> \(Self.timestamp(index * 2 + 1))\n\(line)\n\n"
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("batch-\(UUID().uuidString).en.srt")
        try Data(text.utf8).write(to: url)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return try services.library.attachSubtitle(from: url, to: item.id, copy: true)
    }

    private static func timestamp(_ seconds: Int) -> String {
        String(format: "%02d:%02d:%02d,000", seconds / 3600, (seconds / 60) % 60, seconds % 60)
    }

    /// Polls `condition` on the main actor until it holds (the batch works in tasks of its own).
    @MainActor
    private func wait(_ what: String, timeout: TimeInterval = 60, file: StaticString = #filePath, line: UInt = #line,
                      until condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("Timed out waiting until \(what)", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}
