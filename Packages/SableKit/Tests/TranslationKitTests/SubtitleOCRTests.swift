import Foundation
import XCTest
import SubtitleKit
@testable import TranslationKit

/// Reading image subtitle tracks as text (docs/IMAGE-SUBTITLES.md), without a text recogniser:
/// which tracks can be read, the reading with its partial-progress file (cancel, resume, cache),
/// the recognition language and the box conversion. The real recogniser (Apple's Vision) only
/// exists in the iPhone app; here a closure that already knows the text stands in for it.
final class SubtitleOCRTests: XCTestCase {
    // MARK: Which tracks can be read

    private func track(_ number: Int = 3, codecID: String, kind: SubtitleTrackKind = .image,
                       container: ContainerKind = .matroska) -> SubtitleTrackDescriptor {
        SubtitleTrackDescriptor(id: SubtitleTrackDescriptor.embeddedID(container: container, streamID: number), title: "English",
                                language: .english, format: .unknown, kind: kind,
                                origin: .embedded(container: container, streamID: number, codecID: codecID))
    }

    func testPGSAndVobSubInMatroskaCanBeRead() {
        XCTAssertEqual(SubtitleOCRSupport.codec(of: track(codecID: "S_HDMV/PGS")), .pgs)
        XCTAssertEqual(SubtitleOCRSupport.codec(of: track(codecID: "S_VOBSUB")), .vobsub)
        XCTAssertEqual(SubtitleOCRSupport.codec(of: track(codecID: "s_hdmv/pgs")), .pgs, "Codec ids are matched without regard to case")
        XCTAssertTrue(SubtitleOCRSupport.canRead(track(codecID: "S_HDMV/PGS")))
        XCTAssertTrue(SubtitleOCRSupport.canRead(track(codecID: "S_VOBSUB")))
        XCTAssertNil(SubtitleOCRSupport.unreadableReason(track(codecID: "S_HDMV/PGS")))
        XCTAssertNil(SubtitleOCRSupport.unreadableReason(track(codecID: "S_VOBSUB")))
    }

    func testOtherImageTracksSayWhyTheyCannotBeRead() {
        let dvb = track(codecID: "S_DVBSUB")
        XCTAssertFalse(SubtitleOCRSupport.canRead(dvb))
        XCTAssertEqual(SubtitleOCRSupport.unreadableReason(dvb), "This image subtitle format (DVB) can't be read")
        XCTAssertEqual(SubtitleOCRSupport.unreadableReason(track(codecID: "S_IMAGE/BMP")), "This image subtitle format (Bitmap) can't be read")
        XCTAssertEqual(SubtitleOCRSupport.unreadableReason(track(codecID: "S_FUTURE")), "This image subtitle format (S_FUTURE) can't be read")

        let inMP4 = track(codecID: "S_HDMV/PGS", container: .mp4)
        XCTAssertFalse(SubtitleOCRSupport.canRead(inMP4))
        XCTAssertEqual(SubtitleOCRSupport.unreadableReason(inMP4), "Image-based subtitles can only be read from MKV files")
        let external = SubtitleTrackDescriptor(id: "ext:a", title: "a", language: .english, format: .unknown, kind: .image,
                                               origin: .external(fileName: "a.sup"))
        XCTAssertEqual(SubtitleOCRSupport.unreadableReason(external), "Image-based subtitles can only be read from MKV files")
    }

    func testTextTracksAreNotImageTracks() {
        let text = track(codecID: "S_TEXT/UTF8", kind: .text)
        XCTAssertFalse(SubtitleOCRSupport.canRead(text))
        XCTAssertNil(SubtitleOCRSupport.codec(of: text))
        XCTAssertNil(SubtitleOCRSupport.unreadableReason(text), "A text track needs no reading, so it has no reason either")
        // A descriptor that claims an image codec but is text is not handed to the decoder.
        XCTAssertFalse(SubtitleOCRSupport.canRead(track(codecID: "S_HDMV/PGS", kind: .text)))
    }

    func testCodecNames() {
        XCTAssertEqual(SubtitleOCRSupport.codecName(forCodecID: "S_HDMV/PGS"), "PGS")
        XCTAssertEqual(SubtitleOCRSupport.codecName(forCodecID: "S_VOBSUB"), "VobSub")
        XCTAssertEqual(SubtitleOCRSupport.codecName(forCodecID: "S_DVBSUB"), "DVB")
    }

    // MARK: Recognition language

    private let visionLanguages = ["en-US", "fr-FR", "it-IT", "de-DE", "es-ES", "pt-BR", "zh-Hans", "zh-Hant", "ko-KR", "ja-JP",
                                   "ru-RU", "uk-UA", "ar-SA"]

    func testTheTrackLanguageIsMatchedToTheRecognisersList() {
        XCTAssertEqual(SubtitleOCRLanguage.recognitionLanguages(for: .english, supported: visionLanguages), ["en-US"])
        XCTAssertEqual(SubtitleOCRLanguage.recognitionLanguages(for: LanguageCode("fr"), supported: visionLanguages), ["fr-FR"])
        XCTAssertEqual(SubtitleOCRLanguage.recognitionLanguages(for: LanguageCode("pt-PT"), supported: visionLanguages), ["pt-BR"],
                       "Another region of a supported language still uses that language")
        XCTAssertEqual(SubtitleOCRLanguage.recognitionLanguages(for: LanguageCode("zh"), supported: visionLanguages), ["zh-Hans"])
        XCTAssertEqual(SubtitleOCRLanguage.recognitionLanguages(for: LanguageCode("zh-hant"), supported: visionLanguages), ["zh-Hant"],
                       "An exact match wins over the first entry of the same language")
        XCTAssertEqual(SubtitleOCRLanguage.recognitionLanguages(for: LanguageCode("EN_us"), supported: visionLanguages), ["en-US"])
    }

    func testEnglishIsAssumedWhenTheTrackHasNoLanguage() {
        XCTAssertEqual(SubtitleOCRLanguage.recognitionLanguages(for: nil, supported: visionLanguages), ["en-US"])
    }

    func testAnUnsupportedLanguageMeansAutomaticDetection() {
        XCTAssertNil(SubtitleOCRLanguage.recognitionLanguages(for: LanguageCode("he"), supported: visionLanguages))
        XCTAssertNil(SubtitleOCRLanguage.recognitionLanguages(for: LanguageCode("nor"), supported: visionLanguages))
        XCTAssertNil(SubtitleOCRLanguage.recognitionLanguages(for: .english, supported: []),
                     "A recogniser that lists nothing detects the language itself")
        XCTAssertNil(SubtitleOCRLanguage.recognitionLanguages(for: LanguageCode(""), supported: visionLanguages))
    }

    // MARK: Boxes

    func testBottomLeftBoxesBecomeTopLeftBoxes() {
        // A line in the upper part of the picture: Vision's y counts from the bottom.
        let line = RecognizedTextLine.fromBottomLeftBox(text: "Trust me.", x: 0.25, y: 0.5, width: 0.5, height: 0.25, confidence: 0.5)
        XCTAssertEqual(line.text, "Trust me.")
        XCTAssertEqual(line.minX, 0.25, accuracy: 1e-9)
        XCTAssertEqual(line.maxX, 0.75, accuracy: 1e-9)
        XCTAssertEqual(line.minY, 0.25, accuracy: 1e-9)
        XCTAssertEqual(line.maxY, 0.5, accuracy: 1e-9)
        XCTAssertEqual(line.confidence, 0.5, accuracy: 1e-9)

        // Two rows as Vision reports them come out in reading order.
        let upper = RecognizedTextLine.fromBottomLeftBox(text: "I can't sleep.", x: 0.25, y: 0.5, width: 0.5, height: 0.25, confidence: 1)
        let lower = RecognizedTextLine.fromBottomLeftBox(text: "The city is too loud tonight.", x: 0.125, y: 0.125, width: 0.75,
                                                         height: 0.25, confidence: 1)
        XCTAssertLessThan(upper.minY, lower.minY)
        XCTAssertEqual(OCRTextAssembler.text(from: [lower, upper]), "I can't sleep.\nThe city is too loud tonight.")
    }

    func testBoxesOutsideThePictureAreClamped() {
        let line = RecognizedTextLine.fromBottomLeftBox(text: "x", x: -0.25, y: 0.75, width: 2, height: 0.5, confidence: 1)
        XCTAssertEqual(line.minX, 0)
        XCTAssertEqual(line.maxX, 1)
        XCTAssertEqual(line.minY, 0)
        XCTAssertEqual(line.maxY, 0.25, accuracy: 1e-9)
        let broken = RecognizedTextLine.fromBottomLeftBox(text: "x", x: .nan, y: 0, width: 1, height: 1, confidence: 1)
        XCTAssertEqual(broken.minX, 0)
    }

    // MARK: Known text as recogniser lines

    private let dialogue = [
        "Mara, are you still awake?", "I can't sleep.\nThe city is too loud tonight.", "Then let's go up to the roof.",
        "Is it safe?", "Trust me.", "Look — every light down there\nis someone's story.",
        "You sound like your father, Idris.", "He taught me to watch the night.", "Then let's watch it together, Mara.",
    ]

    func testKnownTextSurvivesTheAssemblerUnchanged() {
        // The app's DEBUG mock recogniser and the tests rely on this round trip.
        for text in dialogue {
            let lines = SubtitleOCRPipeline.lines(forText: text)
            XCTAssertEqual(lines.count, text.components(separatedBy: "\n").count)
            XCTAssertEqual(OCRTextAssembler.cleaned(OCRTextAssembler.text(from: lines), language: .english), text)
        }
        XCTAssertEqual(SubtitleOCRPipeline.lines(forText: ""), [])
        XCTAssertEqual(SubtitleOCRPipeline.lines(forText: " \n "), [])
        for line in SubtitleOCRPipeline.lines(forText: "a\nb\nc") {
            XCTAssertTrue(line.minX >= 0 && line.maxX <= 1 && line.minY >= 0 && line.maxY <= 1 && line.minY < line.maxY)
        }
    }

    // MARK: Reading (synthetic pictures: the "picture" is the text itself, nil = nothing visible)

    /// Notes what a reading did.
    private final class Recorder {
        var recognised: [Int] = []
        var progress: [SubtitleOCRProgress] = []
    }

    private struct RecogniserDown: Error, LocalizedError {
        var errorDescription: String? { "The recogniser is not available." }
    }

    private func makeRequest(_ directory: URL, recognizerID: String = "test-recogniser", cache: Bool = true,
                             language: LanguageCode? = .english) -> SubtitleOCRPipeline.Request {
        SubtitleOCRPipeline.Request(mediaURL: directory.appendingPathComponent("video.mkv"), trackNumber: 7, language: language,
                                    title: "English", recognizerID: recognizerID,
                                    cacheURL: cache ? directory.appendingPathComponent("emb_mkv_7.json") : nil,
                                    checkpointURL: directory.appendingPathComponent("emb_mkv_7.partial.json"))
    }

    /// Reads `pictures` (subtitle `i` runs from 2i to 2i + 1.5 s). `failing` pictures make the
    /// recogniser throw; the reading is cancelled once `cancelAfter` pictures were recognised.
    private func read(_ pictures: [String?], _ request: SubtitleOCRPipeline.Request, recorder: Recorder,
                      failing: Set<Int> = [], cancelAfter: Int? = nil) throws -> SubtitleDocument {
        try SubtitleOCRPipeline.run(request, source: { decodeProgress, onItem in
            for (index, picture) in pictures.enumerated() {
                decodeProgress(Double(index) / Double(pictures.count))
                try onItem(SubtitleOCRPipeline.Item(index: index, start: Double(index) * 2, end: Double(index) * 2 + 1.5,
                                                    picture: { picture }))
            }
            decodeProgress(1)
        }, recognize: { (picture: String, context: SubtitleOCRPipeline.CueContext) in
            recorder.recognised.append(context.index)
            XCTAssertEqual(context.trackNumber, request.trackNumber)
            XCTAssertEqual(context.language, request.language)
            XCTAssertEqual(context.start, Double(context.index) * 2, accuracy: 1e-9)
            if failing.contains(context.index) { throw RecogniserDown() }
            return SubtitleOCRPipeline.lines(forText: picture)
        }, progress: { recorder.progress.append($0) }, isCancelled: {
            cancelAfter.map { recorder.recognised.count >= $0 } ?? false
        })
    }

    private func checkpoint(_ request: SubtitleOCRPipeline.Request) -> SubtitleOCRCheckpoint? {
        guard let url = request.checkpointURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(SubtitleOCRCheckpoint.self, from: data)
    }

    func testAReadingGivesADocumentAndCachesIt() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = makeRequest(directory)
        let recorder = Recorder()
        let document = try read(dialogue, request, recorder: recorder)

        XCTAssertEqual(document.cues.map(\.text), dialogue)
        XCTAssertEqual(document.cues.map(\.id), (1...dialogue.count).map { "o\($0)" })
        XCTAssertEqual(document.cues.map(\.index), Array(0..<dialogue.count))
        XCTAssertEqual(document.cues.map(\.start), dialogue.indices.map { Double($0) * 2 })
        XCTAssertEqual(document.cues.map(\.end), dialogue.indices.map { Double($0) * 2 + 1.5 })
        XCTAssertEqual(document.format, .srt)
        XCTAssertEqual(document.language, .english)
        XCTAssertEqual(document.title, "English")
        XCTAssertEqual(recorder.recognised, Array(0..<dialogue.count), "Every picture is recognised once, in order")

        // Progress only moves forward and ends complete.
        XCTAssertEqual(recorder.progress.first, SubtitleOCRProgress(fraction: 0, lines: 0))
        XCTAssertEqual(recorder.progress.last, SubtitleOCRProgress(fraction: 1, lines: dialogue.count))
        XCTAssertEqual(recorder.progress.map(\.fraction), recorder.progress.map(\.fraction).sorted())
        XCTAssertEqual(recorder.progress.map(\.lines), recorder.progress.map(\.lines).sorted())
        XCTAssertTrue(recorder.progress.contains { $0.fraction > 0 && $0.fraction < 1 && $0.lines > 0 }, "\(recorder.progress)")

        // The document is cached where the request says; the partial-progress file is gone.
        let cacheURL = try XCTUnwrap(request.cacheURL)
        let cached = try JSONDecoder().decode(SubtitleDocument.self, from: Data(contentsOf: cacheURL))
        XCTAssertEqual(cached, document)
        XCTAssertNil(checkpoint(request))
    }

    func testACancelledReadingContinuesWithoutRecognisingTheSamePicturesAgain() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = makeRequest(directory)

        let first = Recorder()
        XCTAssertThrowsError(try read(dialogue, request, recorder: first, cancelAfter: 4)) { error in
            XCTAssertEqual(error as? SubtitleError, .cancelled)
        }
        XCTAssertEqual(first.recognised, [0, 1, 2, 3])
        let saved = try XCTUnwrap(checkpoint(request), "What was read is kept when a reading is cancelled")
        XCTAssertEqual(saved.entries.map(\.index), [0, 1, 2, 3])
        XCTAssertEqual(saved.entries.map(\.text), Array(dialogue.prefix(4)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(request.cacheURL).path), "No document before the end")

        let second = Recorder()
        let document = try read(dialogue, request, recorder: second)
        XCTAssertEqual(second.recognised, [4, 5, 6, 7, 8], "Only the pictures that were not read yet are recognised")
        XCTAssertEqual(document.cues.map(\.text), dialogue)
        XCTAssertEqual(document.cues.map(\.start), dialogue.indices.map { Double($0) * 2 })
        XCTAssertEqual(second.progress.last, SubtitleOCRProgress(fraction: 1, lines: dialogue.count))
        XCTAssertNil(checkpoint(request))
    }

    func testCancellingTwiceKeepsEverythingReadSoFar() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = makeRequest(directory)
        XCTAssertThrowsError(try read(dialogue, request, recorder: Recorder(), cancelAfter: 3))
        let second = Recorder()
        XCTAssertThrowsError(try read(dialogue, request, recorder: second, cancelAfter: 2))
        XCTAssertEqual(second.recognised, [3, 4])
        XCTAssertEqual(checkpoint(request)?.entries.map(\.index), [0, 1, 2, 3, 4])
        // A reading cancelled before it reaches the earlier progress loses nothing either.
        XCTAssertThrowsError(try read(dialogue, request, recorder: Recorder(), cancelAfter: 0)) { error in
            XCTAssertEqual(error as? SubtitleError, .cancelled)
        }
        XCTAssertEqual(checkpoint(request)?.entries.map(\.index), [0, 1, 2, 3, 4])
        let third = Recorder()
        XCTAssertEqual(try read(dialogue, request, recorder: third).cues.map(\.text), dialogue)
        XCTAssertEqual(third.recognised, [5, 6, 7, 8])
    }

    func testProgressOfAnotherRecogniserLanguageOrFileIsNotUsed() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertThrowsError(try read(dialogue, makeRequest(directory), recorder: Recorder(), cancelAfter: 4))

        let other = Recorder()
        XCTAssertThrowsError(try read(dialogue, makeRequest(directory, recognizerID: "another-recogniser"), recorder: other, cancelAfter: 2))
        XCTAssertEqual(other.recognised, [0, 1], "Another recogniser starts over")
        let french = Recorder()
        XCTAssertThrowsError(try read(dialogue, makeRequest(directory, recognizerID: "another-recogniser", language: LanguageCode("fr")),
                                      recorder: french, cancelAfter: 1))
        XCTAssertEqual(french.recognised, [0], "Another recognition language starts over")

        // The file changed (another size): the saved progress does not belong to it any more.
        let request = makeRequest(directory, recognizerID: "another-recogniser", language: LanguageCode("fr"))
        try Data([1, 2, 3]).write(to: request.mediaURL)
        let changed = Recorder()
        _ = try read(dialogue, request, recorder: changed)
        XCTAssertEqual(changed.recognised, Array(0..<dialogue.count))

        let a = SubtitleOCRCheckpoint.fingerprint(mediaURL: request.mediaURL, trackNumber: 7, language: .english, recognizerID: "r")
        XCTAssertEqual(a, SubtitleOCRCheckpoint.fingerprint(mediaURL: request.mediaURL, trackNumber: 7, language: .english, recognizerID: "r"))
        XCTAssertNotEqual(a, SubtitleOCRCheckpoint.fingerprint(mediaURL: request.mediaURL, trackNumber: 8, language: .english, recognizerID: "r"))
        XCTAssertNotEqual(a, SubtitleOCRCheckpoint.fingerprint(mediaURL: request.mediaURL, trackNumber: 7, language: nil, recognizerID: "r"))
    }

    func testADamagedProgressFileIsIgnoredAndRemoved() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = makeRequest(directory)
        let url = try XCTUnwrap(request.checkpointURL)
        try Data("not json".utf8).write(to: url)
        XCTAssertNil(SubtitleOCRCheckpoint.load(from: url, fingerprint: "x"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try Data("not json".utf8).write(to: url)
        let recorder = Recorder()
        XCTAssertEqual(try read(dialogue, request, recorder: recorder).cues.count, dialogue.count)
        XCTAssertEqual(recorder.recognised.count, dialogue.count)
    }

    func testPicturesWithoutTextAreLeftOutAndNotReadAgain() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = makeRequest(directory)
        // 1: nothing visible (no picture at all); 3: a picture in which the recogniser finds nothing.
        let pictures: [String?] = ["One.", nil, "Three.", "", "Five.", "Six."]
        let first = Recorder()
        XCTAssertThrowsError(try read(pictures, request, recorder: first, cancelAfter: 4))
        XCTAssertEqual(first.recognised, [0, 2, 3, 4], "A subtitle without visible pixels is not handed to the recogniser")
        XCTAssertEqual(first.progress.last?.lines, 3)

        let second = Recorder()
        let document = try read(pictures, request, recorder: second)
        XCTAssertEqual(second.recognised, [5], "The empty answer for picture 3 was kept too")
        XCTAssertEqual(document.cues.map(\.text), ["One.", "Three.", "Five.", "Six."])
        XCTAssertEqual(document.cues.map(\.start), [0, 4, 8, 10], "Each line keeps the time of its own picture")
        XCTAssertEqual(document.cues.map(\.id), ["o1", "o2", "o3", "o4"])
        XCTAssertEqual(second.progress.last, SubtitleOCRProgress(fraction: 1, lines: 4))
    }

    func testARedrawnSubtitleBecomesOneLine() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // Subtitle i ends at 2i + 1.5 and the next starts at 2i + 2: not adjacent, so not merged.
        let document = try read(["Same.", "Same.", "Other."], makeRequest(directory), recorder: Recorder())
        XCTAssertEqual(document.cues.map(\.text), ["Same.", "Same.", "Other."])

        // Directly following pictures with the same text are one subtitle (the assembler's rule).
        let request = makeRequest(directory, recognizerID: "adjacent")
        let merged = try SubtitleOCRPipeline.run(request, source: { _, onItem in
            try onItem(SubtitleOCRPipeline.Item(index: 0, start: 1, end: 2, picture: { "Same." }))
            try onItem(SubtitleOCRPipeline.Item(index: 1, start: 2.04, end: 3, picture: { "Same." }))
            try onItem(SubtitleOCRPipeline.Item(index: 2, start: 5, end: 6, picture: { "Other." }))
        }, recognize: { (picture: String, _: SubtitleOCRPipeline.CueContext) in
            SubtitleOCRPipeline.lines(forText: picture)
        }, progress: nil, isCancelled: { false })
        XCTAssertEqual(merged.cues.map(\.text), ["Same.", "Other."])
        XCTAssertEqual(merged.cues.first?.start ?? -1, 1, accuracy: 1e-9)
        XCTAssertEqual(merged.cues.first?.end ?? -1, 3, accuracy: 1e-9)
    }

    func testOnePictureThatFailsIsLeftOut() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = Recorder()
        let document = try read(dialogue, makeRequest(directory), recorder: recorder, failing: [2, 5])
        XCTAssertEqual(recorder.recognised, Array(0..<dialogue.count))
        var expected = dialogue
        expected.remove(at: 5)
        expected.remove(at: 2)
        XCTAssertEqual(document.cues.map(\.text), expected)
    }

    func testARecogniserThatKeepsFailingEndsTheReading() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = makeRequest(directory)
        let recorder = Recorder()
        XCTAssertThrowsError(try read(dialogue, request, recorder: recorder, failing: [2, 3, 4, 5, 6, 7, 8])) { error in
            XCTAssertEqual(error as? SubtitleOCRPipeline.ReadError, .recognitionFailed("The recogniser is not available."))
            XCTAssertEqual((error as? LocalizedError)?.errorDescription, "Text recognition failed. The recogniser is not available.")
        }
        XCTAssertEqual(recorder.recognised, [0, 1, 2, 3, 4], "It stops at the third failure in a row")
        XCTAssertEqual(checkpoint(request)?.entries.map(\.index), [0, 1], "What was read before is kept")

        // The pictures that failed are tried again; the ones that were read are not.
        let again = Recorder()
        XCTAssertEqual(try read(dialogue, request, recorder: again).cues.map(\.text), dialogue)
        XCTAssertEqual(again.recognised, [2, 3, 4, 5, 6, 7, 8])
    }

    // MARK: Second look (the subtitle's other picture)

    private final class Looks {
        var seen: [String] = []
    }

    /// Reads subtitles given as a first and a second picture. A picture starting with "?" is
    /// read without confidence, one starting with "!" makes the recogniser throw, "(blank)" is
    /// read as nothing; every other picture is read with full confidence.
    private func readTwice(_ pictures: [(first: String?, second: String?)], _ request: SubtitleOCRPipeline.Request,
                           looks: Looks) throws -> SubtitleDocument {
        try SubtitleOCRPipeline.run(request, source: { _, onItem in
            for (index, pair) in pictures.enumerated() {
                try onItem(SubtitleOCRPipeline.Item(index: index, start: Double(index) * 2, end: Double(index) * 2 + 1.5,
                                                    picture: { pair.first }, secondPicture: { pair.second }))
            }
        }, recognize: { (picture: String, _: SubtitleOCRPipeline.CueContext) in
            looks.seen.append(picture)
            if picture.hasPrefix("!") { throw RecogniserDown() }
            if picture == "(blank)" { return [] }
            let unsure = picture.hasPrefix("?")
            return SubtitleOCRPipeline.lines(forText: unsure ? String(picture.dropFirst()) : picture).map { line in
                var line = line
                line.confidence = unsure ? 0.3 : 1
                return line
            }
        }, progress: nil, isCancelled: { false })
    }

    func testAPictureThatIsReadWellIsNotLookedAtTwice() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let looks = Looks()
        let document = try readTwice([(first: "Clear line.", second: "Something else.")], makeRequest(directory), looks: looks)
        XCTAssertEqual(document.cues.map(\.text), ["Clear line."])
        XCTAssertEqual(looks.seen, ["Clear line."])
    }

    func testAnUnsureReadingTakesTheSecondPictureWhenTheRecogniserIsSurerOfIt() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let looks = Looks()
        let document = try readTwice([(first: "?C1ear 1ine", second: "Clear line."), (first: "(blank)", second: "Found it.")],
                                     makeRequest(directory), looks: looks)
        XCTAssertEqual(document.cues.map(\.text), ["Clear line.", "Found it."])
        XCTAssertEqual(looks.seen, ["?C1ear 1ine", "Clear line.", "(blank)", "Found it."])
    }

    func testTheFirstAnswerStaysWhenTheSecondIsNoBetter() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let looks = Looks()
        let document = try readTwice([(first: "?Kept line one", second: "?Kep"),
                                      (first: "?Kept line two", second: "(blank)"),
                                      (first: "?Kept line three", second: "!broken"),
                                      (first: "?Kept line four", second: nil),
                                      (first: "?Kept line five", second: "!broken"),
                                      (first: "?Kept line six", second: "!broken")],
                                     makeRequest(directory), looks: looks)
        XCTAssertEqual(document.cues.map(\.text), ["Kept line one", "Kept line two", "Kept line three", "Kept line four",
                                                   "Kept line five", "Kept line six"],
                       "A second picture that fails or reads less never costs the first answer, and does not count as a failed picture")
    }

    func testASubtitleWithoutAFirstPictureIsReadFromItsSecond() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let looks = Looks()
        let document = try readTwice([(first: nil, second: "Only here."), (first: nil, second: nil), (first: "Plain.", second: nil)],
                                     makeRequest(directory), looks: looks)
        XCTAssertEqual(document.cues.map(\.text), ["Only here.", "Plain."])
        XCTAssertEqual(looks.seen, ["Only here.", "Plain."], "The second picture is not recognised twice")
    }

    func testWhenASecondLookIsWorthIt() {
        func line(_ text: String, _ confidence: Double) -> RecognizedTextLine {
            RecognizedTextLine(text: text, minX: 0, minY: 0, maxX: 1, maxY: 1, confidence: confidence)
        }
        XCTAssertTrue(SubtitleOCRPipeline.needsSecondLook([]))
        XCTAssertTrue(SubtitleOCRPipeline.needsSecondLook([line("— … !", 1)]), "No letters or digits at all")
        XCTAssertTrue(SubtitleOCRPipeline.needsSecondLook([line("Guessed", 0.3)]))
        XCTAssertFalse(SubtitleOCRPipeline.needsSecondLook([line("Read fine.", 1)]))
        XCTAssertFalse(SubtitleOCRPipeline.needsSecondLook([line("Read fine.", 0.5)]))
        XCTAssertFalse(SubtitleOCRPipeline.needsSecondLook([line("A long line that was read well.", 1), line("ok", 0.3)]),
                       "One short unsure piece does not outweigh the rest")
        XCTAssertEqual(SubtitleOCRPipeline.readability([line("abc 12", 0.5), line("—", 1)]), 2.5, accuracy: 1e-9)
        XCTAssertEqual(SubtitleOCRPipeline.readability([line("abc", .nan), line("abc", 7)]), 3, accuracy: 1e-9)
    }

    func testNoTextAtAllIsAFailureAndARetryReadsAgain() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = makeRequest(directory)
        let recorder = Recorder()
        XCTAssertThrowsError(try read(["", nil, " "], request, recorder: recorder)) { error in
            XCTAssertEqual(error as? SubtitleOCRPipeline.ReadError, .noText)
            XCTAssertEqual((error as? LocalizedError)?.errorDescription, "No text could be read from this image subtitle track.")
        }
        XCTAssertEqual(recorder.recognised, [0, 2])
        XCTAssertNil(checkpoint(request), "A retry reads the pictures again")
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(request.cacheURL).path))
        XCTAssertThrowsError(try read([], request, recorder: Recorder())) { error in
            XCTAssertEqual(error as? SubtitleOCRPipeline.ReadError, .noText)
        }
        let again = Recorder()
        XCTAssertThrowsError(try read(["", nil, " "], request, recorder: again))
        XCTAssertEqual(again.recognised, [0, 2])
    }

    func testAReadingCancelledBeforeItStartsThrowsCancelled() {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = Recorder()
        XCTAssertThrowsError(try read(dialogue, makeRequest(directory), recorder: recorder, cancelAfter: 0)) { error in
            XCTAssertEqual(error as? SubtitleError, .cancelled)
        }
        XCTAssertEqual(recorder.recognised, [])
    }

    func testARecogniserThatReportsCancellationCancelsTheReading() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = makeRequest(directory)
        var calls = 0
        XCTAssertThrowsError(try SubtitleOCRPipeline.run(request, source: { _, onItem in
            for index in 0..<4 {
                try onItem(SubtitleOCRPipeline.Item(index: index, start: Double(index), end: Double(index) + 0.5, picture: { "Line \(index)" }))
            }
        }, recognize: { (picture: String, _: SubtitleOCRPipeline.CueContext) in
            calls += 1
            if calls == 2 { throw CancellationError() }
            return SubtitleOCRPipeline.lines(forText: picture)
        }, progress: nil, isCancelled: { false })) { error in
            XCTAssertEqual(error as? SubtitleError, .cancelled)
        }
        XCTAssertEqual(checkpoint(request)?.entries.map(\.index), [0])
    }

    func testWithoutACachePlaceTheProgressFileKeepsTheWholeReading() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = makeRequest(directory, cache: false)
        _ = try read(dialogue, request, recorder: Recorder())
        XCTAssertEqual(checkpoint(request)?.entries.count, dialogue.count)
        let again = Recorder()
        XCTAssertEqual(try read(dialogue, request, recorder: again).cues.map(\.text), dialogue)
        XCTAssertEqual(again.recognised, [], "Nothing is recognised a second time")
    }

    func testCheckpointRoundTrip() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("nested/progress.json")
        let checkpoint = SubtitleOCRCheckpoint(fingerprint: "f", entries: [
            SubtitleOCRCheckpoint.Entry(index: 0, start: 1, end: 2, text: "A\nB"),
            SubtitleOCRCheckpoint.Entry(index: 1, start: 3, end: 4, text: ""),
        ])
        try checkpoint.save(to: url)
        XCTAssertEqual(SubtitleOCRCheckpoint.load(from: url, fingerprint: "f"), checkpoint)
        XCTAssertNil(SubtitleOCRCheckpoint.load(from: url, fingerprint: "g"), "Another fingerprint: not this reading's progress")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "…and the stale file is removed")
        XCTAssertNil(SubtitleOCRCheckpoint.load(from: directory.appendingPathComponent("missing.json"), fingerprint: "f"))
    }

    // MARK: The generated fixture (PGS + VobSub in Matroska), read with a recogniser that knows the text

    /// One track of Fixtures/UITestFixtures/night-roof.pgs.json.
    private struct ManifestTrack {
        var codec: String
        var trackNumber: Int
        var cues: [(start: Double, end: Double, text: String)]
    }

    private func fixtureDirectory() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // TranslationKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // SableKit
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // repository root
            .appendingPathComponent("Fixtures/UITestFixtures", isDirectory: true)
    }

    private func manifestTracks() throws -> [ManifestTrack] {
        let url = fixtureDirectory().appendingPathComponent("night-roof.pgs.json")
        guard let data = try? Data(contentsOf: url) else { throw XCTSkip("night-roof.pgs.json is not in this checkout") }
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let tracks = try XCTUnwrap(root["tracks"] as? [[String: Any]])
        return try tracks.map { track in
            let cues = try XCTUnwrap(track["cues"] as? [[String: Any]])
            return ManifestTrack(codec: try XCTUnwrap(track["codec"] as? String),
                                 trackNumber: try XCTUnwrap((track["trackNumber"] as? NSNumber)?.intValue),
                                 cues: try cues.map { cue in
                (start: try XCTUnwrap((cue["start"] as? NSNumber)?.doubleValue), end: try XCTUnwrap((cue["end"] as? NSNumber)?.doubleValue),
                 text: try XCTUnwrap(cue["text"] as? String))
            })
        }
    }

    func testTheFixtureTracksAreReadCueByCue() throws {
        let video = fixtureDirectory().appendingPathComponent("night-roof.pgs.mkv")
        guard FileManager.default.fileExists(atPath: video.path) else { throw XCTSkip("night-roof.pgs.mkv is not in this checkout") }
        let tracks = try manifestTracks()
        XCTAssertEqual(Set(tracks.map(\.codec)), ["pgs", "vobsub"])
        for track in tracks {
            let directory = temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let request = SubtitleOCRPipeline.Request(mediaURL: video, trackNumber: track.trackNumber, language: .english, title: "English",
                                                      recognizerID: "manifest", cacheURL: directory.appendingPathComponent("cache.json"),
                                                      checkpointURL: directory.appendingPathComponent("partial.json"))
            var pictures: [(index: Int, start: Double, width: Int, height: Int)] = []
            var progress: [SubtitleOCRProgress] = []
            let document = try SubtitleOCRPipeline.read(request, recognize: { image, context in
                pictures.append((context.index, context.start, image.width, image.height))
                XCTAssertEqual(image.gray.count, image.width * image.height)
                // The cue the decoder delivers at `index` is the manifest's cue at `index`.
                guard track.cues.indices.contains(context.index) else {
                    XCTFail("\(track.codec): the decoder delivered cue \(context.index), the manifest lists \(track.cues.count)")
                    return []
                }
                XCTAssertEqual(context.start, track.cues[context.index].start, accuracy: 0.05, "\(track.codec) cue \(context.index)")
                return SubtitleOCRPipeline.lines(forText: track.cues[context.index].text)
            }, progress: { progress.append($0) })

            XCTAssertEqual(pictures.map { $0.index }, Array(track.cues.indices), "\(track.codec): one picture per manifest cue, in order")
            XCTAssertTrue(pictures.allSatisfy { $0.width > 0 && $0.height > 0 })
            XCTAssertEqual(document.cues.map(\.text), track.cues.map(\.text), track.codec)
            for (cue, expected) in zip(document.cues, track.cues) {
                XCTAssertEqual(cue.start, expected.start, accuracy: 0.05, track.codec)
                XCTAssertEqual(cue.end, expected.end, accuracy: 0.05, track.codec)
            }
            XCTAssertEqual(progress.last, SubtitleOCRProgress(fraction: 1, lines: track.cues.count))
            XCTAssertEqual(try JSONDecoder().decode(SubtitleDocument.self, from: Data(contentsOf: directory.appendingPathComponent("cache.json"))),
                           document)

            // A cancelled reading of the real file continues where it stopped.
            let partial = SubtitleOCRPipeline.Request(mediaURL: video, trackNumber: track.trackNumber, language: .english,
                                                      recognizerID: "manifest", cacheURL: directory.appendingPathComponent("cache2.json"),
                                                      checkpointURL: directory.appendingPathComponent("partial2.json"))
            var firstRun: [Int] = []
            XCTAssertThrowsError(try SubtitleOCRPipeline.read(partial, recognize: { _, context in
                firstRun.append(context.index)
                return SubtitleOCRPipeline.lines(forText: track.cues[context.index].text)
            }, isCancelled: { firstRun.count >= 3 })) { error in
                XCTAssertEqual(error as? SubtitleError, .cancelled)
            }
            XCTAssertEqual(firstRun, [0, 1, 2])
            var secondRun: [Int] = []
            let resumed = try SubtitleOCRPipeline.read(partial, recognize: { _, context in
                secondRun.append(context.index)
                return SubtitleOCRPipeline.lines(forText: track.cues[context.index].text)
            })
            XCTAssertEqual(secondRun, Array(3..<track.cues.count), track.codec)
            XCTAssertEqual(resumed.cues.map(\.text), document.cues.map(\.text))
        }
    }
}
