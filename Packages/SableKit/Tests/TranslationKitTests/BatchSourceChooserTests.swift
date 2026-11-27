import XCTest
import SubtitleKit
@testable import TranslationKit

final class BatchSourceChooserTests: XCTestCase {
    private let arabic = LanguageCode.arabic

    private func embedded(_ number: Int, _ language: String?, format: SubtitleFormat = .srt, title: String = "",
                          kind: SubtitleTrackKind = .text, isDefault: Bool = false, isForced: Bool = false) -> SubtitleTrackDescriptor {
        SubtitleTrackDescriptor(id: "emb:mkv:\(number)", title: title, language: language.map { LanguageCode($0) }, format: format,
                                kind: kind, origin: .embedded(container: .matroska, streamID: number, codecID: "S_TEXT/UTF8"),
                                isDefault: isDefault, isForced: isForced)
    }

    private func external(_ name: String, _ language: String?, format: SubtitleFormat = .srt) -> SubtitleTrackDescriptor {
        SubtitleTrackDescriptor(id: "ext:\(name)", title: name, language: language.map { LanguageCode($0) }, format: format,
                                kind: .text, origin: .external(fileName: "\(name).srt"))
    }

    private func translation(of source: String, _ language: String = "ar") -> SubtitleTrackDescriptor {
        SubtitleTrackDescriptor(id: SubtitleTrackDescriptor.translatedID(target: LanguageCode(language), sourceTrackID: source),
                                title: "Arabic (translated)", language: LanguageCode(language), format: .srt, kind: .text,
                                origin: .translated(sourceTrackID: source, providerID: "mock", modelID: nil))
    }

    // MARK: Default source

    func testEnglishDefaultTrackWinsOverEarlierEnglishTracks() {
        let tracks = [embedded(3, "fr"), embedded(4, "en"), embedded(5, "en", isDefault: true), external("late", "en")]
        XCTAssertEqual(BatchSourceChooser.defaultSource(in: tracks, target: arabic)?.id, "emb:mkv:5")
    }

    func testFirstEnglishTrackWhenNoneIsDefault() {
        let tracks = [embedded(3, "fr", isDefault: true), embedded(4, "en"), embedded(5, "en")]
        XCTAssertEqual(BatchSourceChooser.defaultSource(in: tracks, target: arabic)?.id, "emb:mkv:4",
                       "A default track in another language does not beat English")
    }

    func testEnglishVariantsCountAsEnglish() {
        let tracks = [embedded(3, "fr"), embedded(4, "en-US")]
        XCTAssertEqual(BatchSourceChooser.defaultSource(in: tracks, target: arabic)?.id, "emb:mkv:4")
    }

    func testFirstTranslatableTrackWhenThereIsNoEnglish() {
        let tracks = [embedded(2, "en", kind: .image), embedded(3, "ar"), embedded(4, "fr"), embedded(5, nil)]
        XCTAssertEqual(BatchSourceChooser.defaultSource(in: tracks, target: arabic)?.id, "emb:mkv:4")
        let unknownOnly = [embedded(5, nil)]
        XCTAssertEqual(BatchSourceChooser.defaultSource(in: unknownOnly, target: arabic)?.id, "emb:mkv:5",
                       "A track without a language tag can still be translated")
    }

    func testTranslationsAndImageTracksAreNeverSources() {
        let tracks = [translation(of: "emb:mkv:4", "en"), embedded(2, "en", kind: .image, isDefault: true), external("subs", "en")]
        XCTAssertEqual(BatchSourceChooser.defaultSource(in: tracks, target: arabic)?.id, "ext:subs")
        XCTAssertEqual(BatchSourceChooser.candidates(in: tracks, target: arabic).map(\.id), ["ext:subs"])
    }

    func testForcedTracksFollowTheSameRuleAsTheSingleSheet() {
        // The single-video sheet does not treat forced tracks specially; neither does the batch.
        let tracks = [embedded(4, "en", isForced: true), embedded(5, "en")]
        XCTAssertEqual(BatchSourceChooser.defaultSource(in: tracks, target: arabic)?.id, "emb:mkv:4")
    }

    // MARK: Reasons

    func testNoSubtitles() {
        let choice = BatchSourceChooser.choose(from: [], target: arabic)
        XCTAssertNil(choice.sourceTrackID)
        XCTAssertEqual(choice.unavailable, .noSubtitles)
        XCTAssertEqual(choice.candidateIDs, [])
        XCTAssertNil(choice.existingTranslationID)
    }

    func testOnlyATranslationLeftCountsAsNoSubtitles() {
        // The source file was removed; only Sable's own translation is listed.
        let choice = BatchSourceChooser.choose(from: [translation(of: "ext:gone")], target: arabic)
        XCTAssertNil(choice.sourceTrackID)
        XCTAssertEqual(choice.unavailable, .noSubtitles)
    }

    func testOnlyImageBasedSubtitles() {
        let choice = BatchSourceChooser.choose(from: [embedded(2, "en", kind: .image), embedded(3, "fr", kind: .image)], target: arabic)
        XCTAssertNil(choice.sourceTrackID)
        XCTAssertEqual(choice.unavailable, .imageOnly)
    }

    func testAlreadyArabic() {
        let onlyArabic = BatchSourceChooser.choose(from: [embedded(3, "ar")], target: arabic)
        XCTAssertNil(onlyArabic.sourceTrackID)
        XCTAssertEqual(onlyArabic.unavailable, .alreadyTarget)
        XCTAssertEqual(BatchSourceChooser.choose(from: [embedded(2, "en", kind: .image), embedded(3, "ar-EG")], target: arabic).unavailable,
                       .alreadyTarget, "Text exists, but it is already in the target language")
    }

    func testPerTrackReason() {
        XCTAssertEqual(BatchSourceChooser.unavailable(embedded(2, "en", kind: .image), target: arabic), .imageOnly)
        XCTAssertEqual(BatchSourceChooser.unavailable(embedded(3, "ar"), target: arabic), .alreadyTarget)
        XCTAssertEqual(BatchSourceChooser.unavailable(embedded(3, "AR-eg"), target: arabic), .alreadyTarget)
        XCTAssertNil(BatchSourceChooser.unavailable(embedded(4, "en"), target: arabic))
        XCTAssertNil(BatchSourceChooser.unavailable(embedded(4, nil), target: arabic))
        XCTAssertEqual(BatchSourceChooser.unavailable(embedded(2, "ar", kind: .image), target: arabic), .imageOnly,
                       "Image-based is the stronger reason")
    }

    // MARK: Choice

    func testChoiceListsCandidatesInOrderAndTheExistingTranslation() {
        let tracks = [embedded(4, "en", isDefault: true), embedded(5, "en", format: .ass), embedded(6, "fr"),
                      embedded(7, "en", kind: .image), external("late", "en"), translation(of: "emb:mkv:4")]
        let choice = BatchSourceChooser.choose(from: tracks, target: arabic)
        XCTAssertEqual(choice.sourceTrackID, "emb:mkv:4")
        XCTAssertEqual(choice.candidateIDs, ["emb:mkv:4", "emb:mkv:5", "emb:mkv:6", "ext:late"])
        XCTAssertNil(choice.unavailable)
        XCTAssertEqual(choice.existingTranslationID, "tr:ar:emb:mkv:4")
    }

    func testExistingTranslationBelongsToItsSourceAndTarget() {
        let tracks = [embedded(4, "en"), embedded(5, "en"), translation(of: "emb:mkv:5"), translation(of: "emb:mkv:4", "fr")]
        XCTAssertNil(BatchSourceChooser.existingTranslation(of: "emb:mkv:4", in: tracks, target: arabic),
                     "A French translation of track 4 is not an Arabic one")
        XCTAssertEqual(BatchSourceChooser.existingTranslation(of: "emb:mkv:5", in: tracks, target: arabic)?.id, "tr:ar:emb:mkv:5")
        XCTAssertNil(BatchSourceChooser.existingTranslation(of: "emb:mkv:9", in: tracks, target: arabic))
        XCTAssertNil(BatchSourceChooser.choose(from: tracks, target: arabic).existingTranslationID,
                     "The default source (track 4) has no Arabic translation yet")
    }

    func testIsTranslation() {
        XCTAssertTrue(BatchSourceChooser.isTranslation(translation(of: "emb:mkv:4")))
        XCTAssertFalse(BatchSourceChooser.isTranslation(embedded(4, "en")))
        XCTAssertFalse(BatchSourceChooser.isTranslation(external("a", "en")))
    }

    // MARK: Labels

    func testLabels() {
        XCTAssertEqual(BatchSourceChooser.label(for: embedded(4, "en")), "English · SRT · embedded")
        XCTAssertEqual(BatchSourceChooser.label(for: embedded(4, "en", title: "English")), "English · SRT · embedded",
                       "A title that repeats the language adds nothing")
        XCTAssertEqual(BatchSourceChooser.label(for: embedded(5, "en", format: .ass, title: "Signs & Songs")),
                       "English · ASS · embedded · Signs & Songs")
        XCTAssertEqual(BatchSourceChooser.label(for: external("Episode 01.en", "en")), "English · SRT · file · Episode 01.en")
        XCTAssertEqual(BatchSourceChooser.label(for: embedded(6, nil, title: " ")), "Unknown language · SRT · embedded")
        XCTAssertEqual(BatchSourceChooser.label(for: embedded(2, "en", kind: .image)), "English · Image · embedded")
    }
}
