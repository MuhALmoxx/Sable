import XCTest
import SubtitleKit
import LibraryKit
import TranslationKit
@testable import Sable

/// A batch and an open player on the same video (PlayerSession without an engine, as in
/// SubtitleSwitchingTests): the batch saves the Arabic track, the player lists it after the
/// library revision changed, and the track it shows stays the one the person chose.
final class BatchTranslationPlayerTests: XCTestCase {
    private let mkvEnglish = "emb:mkv:4"

    @MainActor
    func testABatchNeverSwitchesTheTrackOfAnOpenPlayer() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SableBatchPlayerTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }
        let services = try AppServices(root: root)
        services.batch.attach(services)
        let fixtures = try XCTUnwrap(Bundle.main.url(forResource: "UITestFixtures", withExtension: nil),
                                     "UITestFixtures is missing from the Debug app bundle")
        let video = try services.library.importVideo(from: fixtures.appendingPathComponent("night-roof.mkv"), copy: true)

        let session = PlayerSession(item: video, services: services)
        defer { session.tearDown() }
        await session.reloadSubtitleTracks()
        await session.selectSubtitleTrack(mkvEnglish)
        XCTAssertEqual(session.activeSubtitle?.descriptor.id, mkvEnglish)
        let shownDocument = try XCTUnwrap(session.activeSubtitle?.document)
        let revision = services.libraryRevision

        services.batch.prepare([BatchSelection(videoID: video.id, sourceTrackID: mkvEnglish)],
                               providerID: MockTranslationProvider.providerID, retranslate: false)
        let deadline = Date().addingTimeInterval(60)
        while services.batch.queue?.state != .finished, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(services.batch.queue?.items.map(\.state), [.done])
        XCTAssertNotEqual(services.libraryRevision, revision, "The batch signals the library change")

        // What the player screen does when the library revision changes.
        await session.reloadSubtitleTracks()
        let translatedID = SubtitleTrackDescriptor.translatedID(target: .arabic, sourceTrackID: mkvEnglish)
        XCTAssertTrue(session.subtitleTracks.contains { $0.id == translatedID }, "The Arabic track is offered in the player")
        XCTAssertEqual(session.activeSubtitle?.descriptor.id, mkvEnglish, "The shown track did not change")
        XCTAssertEqual(session.activeSubtitle?.document, shownDocument)
        XCTAssertNil(session.loadingSubtitleTrackID)

        // The person can switch to it; it is a normal translated track.
        await session.selectSubtitleTrack(translatedID)
        XCTAssertEqual(session.activeSubtitle?.descriptor.id, translatedID)
        XCTAssertEqual(session.activeSubtitle?.document.cues.count, shownDocument.cues.count)
        XCTAssertEqual(session.activeSubtitle?.document.cues.map(\.id), shownDocument.cues.map(\.id), "Same cue ids as the source")
        XCTAssertEqual(session.activeSubtitle?.document.cues.map(\.start), shownDocument.cues.map(\.start), "Original timestamps")
    }
}
