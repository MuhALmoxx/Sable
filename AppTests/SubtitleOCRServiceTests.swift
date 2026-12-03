import XCTest
import UIKit
import Vision
import SubtitleKit
import TranslationKit
@testable import Sable

/// SubtitleOCRService: Apple's Vision reading the pictures of the image subtitle fixture
/// (night-roof.pgs.mkv: the same English lines as PGS and as VobSub pictures).
///
/// Vision's text recogniser needs its models, which a CI simulator may not have. The reading
/// test therefore first lets Vision read one sharp line drawn with UIKit, without any Sable
/// code. When that does not work the test is SKIPPED with the reason; it never passes without
/// having compared what Vision read from the fixture with the fixture's own text.
final class SubtitleOCRServiceTests: XCTestCase {
    // MARK: Pictures and languages (no recognition)

    func testAGrayPictureBecomesAnImageOfTheSameSize() throws {
        let picture = OCRImage(width: 4, height: 3, gray: [UInt8](repeating: 255, count: 12))
        let image = try XCTUnwrap(SubtitleOCRService.makeImage(picture))
        XCTAssertEqual(image.width, 4)
        XCTAssertEqual(image.height, 3)
        XCTAssertNil(SubtitleOCRService.makeImage(OCRImage(width: 4, height: 3, gray: [0, 0, 0])), "The buffer does not match the size")
        XCTAssertNil(SubtitleOCRService.makeImage(OCRImage(width: 0, height: 0, gray: [])))
    }

    func testTheTrackLanguageIsUsedWhenVisionSupportsIt() {
        let service = SubtitleOCRService()
        XCTAssertEqual(service.identifier, "vision-accurate-1")
        let supported = service.supportedLanguages()
        XCTAssertEqual(service.supportedLanguages(), supported, "The list is asked once")
        if supported.contains("en-US") {
            XCTAssertEqual(service.recognitionLanguages(for: .english), ["en-US"])
            XCTAssertEqual(service.recognitionLanguages(for: nil), ["en-US"], "English is assumed when the track does not say")
        } else {
            XCTAssertNil(service.recognitionLanguages(for: LanguageCode("zz")))
        }
        XCTAssertNil(service.recognitionLanguages(for: LanguageCode("zz")), "An unknown language is left to Vision's own detection")
        for language in supported {
            XCTAssertEqual(service.recognitionLanguages(for: LanguageCode(language)), [language])
        }
    }

    // MARK: Vision on the fixture

    func testVisionReadsTheLinesOfThePGSPictures() async throws {
        try await assertVisionReads(codec: "pgs")
    }

    func testVisionReadsTheLinesOfTheVobSubPictures() async throws {
        try await assertVisionReads(codec: "vobsub")
    }

    /// Decodes the fixture's `codec` track, lets SubtitleOCRService read every picture and
    /// compares each subtitle with the manifest: similarity >= 0.8, ignoring case, punctuation
    /// and line breaks.
    private func assertVisionReads(codec: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await Self.skipUnlessVisionCanRead()
        let (video, expected) = try fixtureTrack(codec)
        let trackNumber = expected.trackNumber
        let pictures = try await Task.detached(priority: .userInitiated) { () throws -> [(cue: ImageSubtitleCue, image: OCRImage)] in
            var pictures: [(cue: ImageSubtitleCue, image: OCRImage)] = []
            let reader = try MatroskaReader(url: video)
            _ = try reader.decodeImageSubtitles(trackNumber: trackNumber, onCue: { cue in
                if let image = ImageSubtitlePreprocessor.ocrImage(for: cue) { pictures.append((cue: cue, image: image)) }
            })
            return pictures
        }.value
        XCTAssertEqual(pictures.count, expected.cues.count, "\(codec): one picture per subtitle", file: file, line: line)

        let service = SubtitleOCRService()
        var report: [String] = []
        for (position, picture) in pictures.enumerated() where position < expected.cues.count {
            let context = SubtitleOCRPipeline.CueContext(index: picture.cue.index, start: picture.cue.start, end: picture.cue.end,
                                                         trackNumber: expected.trackNumber, language: .english)
            let lines = try await service.recognizedLines(in: picture.image, context: context)
            for recognised in lines {
                XCTAssertTrue(recognised.minX >= 0 && recognised.maxX <= 1 && recognised.minY >= 0 && recognised.maxY <= 1
                                && recognised.minX < recognised.maxX && recognised.minY < recognised.maxY,
                              "\(codec): a box outside the picture: \(recognised)", file: file, line: line)
            }
            let read = OCRTextAssembler.cleaned(OCRTextAssembler.text(from: lines), language: .english)
            let wanted = expected.cues[position].text
            let score = Self.similarity(read, wanted)
            report.append("\(String(format: "%.2f", score))  “\(wanted.replacingOccurrences(of: "\n", with: " / "))”  <-  “\(read.replacingOccurrences(of: "\n", with: " / "))”")
            XCTAssertGreaterThanOrEqual(score, 0.8, "\(codec) subtitle \(position + 1): Vision read “\(read)”, the picture shows “\(wanted)”",
                                        file: file, line: line)
            XCTAssertEqual(picture.cue.start, expected.cues[position].start, accuracy: 0.05, file: file, line: line)
        }
        // In the test log: what Vision made of every picture.
        print("[SubtitleOCRServiceTests] \(codec):\n" + report.joined(separator: "\n"))
    }

    // MARK: Similarity

    func testSimilarityIgnoresCasePunctuationAndLineBreaks() {
        XCTAssertEqual(Self.similarity("Mara, are you still awake?", "mara are you still awake"), 1, accuracy: 0.0001)
        XCTAssertEqual(Self.similarity("I can't sleep.\nThe city is too loud tonight.", "I cant sleep. The city is too loud tonight"), 1,
                       accuracy: 0.0001)
        XCTAssertEqual(Self.similarity("", ""), 1, accuracy: 0.0001)
        XCTAssertEqual(Self.similarity("Trust me.", ""), 0, accuracy: 0.0001)
        XCTAssertEqual(Self.similarity("", "Trust me."), 0, accuracy: 0.0001)
        // One wrong letter in a long line is fine; another line is not.
        XCTAssertGreaterThan(Self.similarity("You sound like your father, ldris.", "You sound like your father, Idris."), 0.9)
        XCTAssertLessThan(Self.similarity("Trust me.", "Is it safe?"), 0.5)
        XCTAssertLessThan(Self.similarity("Then let's go up to the roof.", "Then let's watch it together, Mara."), 0.8)
        XCTAssertEqual(Self.normalized("  Look — every   light\ndown there!"), "look every light down there")
    }

    /// 1 for the same text, 0 for nothing in common: 1 - edit distance / longer length, on the
    /// lowercased letters and digits with single spaces between words.
    static func similarity(_ a: String, _ b: String) -> Double {
        let left = Array(normalized(a))
        let right = Array(normalized(b))
        let longest = max(left.count, right.count)
        guard longest > 0 else { return 1 }
        guard !left.isEmpty, !right.isEmpty else { return 0 }
        var previous = Array(0...right.count)
        for (i, leftCharacter) in left.enumerated() {
            var current = [i + 1] + [Int](repeating: 0, count: right.count)
            for (j, rightCharacter) in right.enumerated() {
                let substitution = previous[j] + (leftCharacter == rightCharacter ? 0 : 1)
                current[j + 1] = min(substitution, previous[j + 1] + 1, current[j] + 1)
            }
            previous = current
        }
        return 1 - Double(previous[right.count]) / Double(longest)
    }

    /// Lowercased letters and digits, words separated by single spaces.
    static func normalized(_ text: String) -> String {
        var words: [String] = []
        var word = ""
        for character in text.lowercased() {
            if character.isLetter || character.isNumber {
                word.append(character)
            } else if character.isWhitespace || character == "—" || character == "-" {
                if !word.isEmpty { words.append(word) }
                word = ""
            }
        }
        if !word.isEmpty { words.append(word) }
        return words.joined(separator: " ")
    }

    // MARK: Helpers

    /// One track of the fixture's manifest (Fixtures/UITestFixtures/night-roof.pgs.json).
    private struct ExpectedTrack {
        var trackNumber: Int
        var cues: [(start: Double, end: Double, text: String)]
    }

    private func fixtureTrack(_ codec: String) throws -> (video: URL, track: ExpectedTrack) {
        let directory = try XCTUnwrap(Bundle.main.url(forResource: "UITestFixtures", withExtension: nil),
                                      "UITestFixtures is missing from the Debug app bundle")
        let video = directory.appendingPathComponent("night-roof.pgs.mkv")
        XCTAssertTrue(FileManager.default.fileExists(atPath: video.path), "night-roof.pgs.mkv is missing from UITestFixtures")
        let data = try Data(contentsOf: directory.appendingPathComponent("night-roof.pgs.json"))
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any], "The manifest is not a JSON object")
        let tracks = try XCTUnwrap(root["tracks"] as? [[String: Any]], "The manifest lists no tracks")
        let entry = try XCTUnwrap(tracks.first { $0["codec"] as? String == codec }, "The manifest lists no \(codec) track")
        let number = try XCTUnwrap((entry["trackNumber"] as? NSNumber)?.intValue)
        let rows = try XCTUnwrap(entry["cues"] as? [[String: Any]])
        var cues: [(start: Double, end: Double, text: String)] = []
        for row in rows {
            cues.append((start: try XCTUnwrap((row["start"] as? NSNumber)?.doubleValue),
                         end: try XCTUnwrap((row["end"] as? NSNumber)?.doubleValue),
                         text: try XCTUnwrap(row["text"] as? String)))
        }
        XCTAssertFalse(cues.isEmpty, "The manifest lists no \(codec) cues")
        return (video, ExpectedTrack(trackNumber: number, cues: cues))
    }

    private static let probeText = "SABLE 2468"

    /// A sharp line of black text on white, drawn with UIKit.
    @MainActor
    private static func probePicture() -> CGImage? {
        let size = CGSize(width: 640, height: 160)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let drawn = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.boldSystemFont(ofSize: 72),
                .foregroundColor: UIColor.black,
            ]
            (probeText as NSString).draw(at: CGPoint(x: 40, y: 36), withAttributes: attributes)
        }
        return drawn.cgImage
    }

    /// Throws `XCTSkip` unless Vision reads the probe picture. Vision is used directly here (not
    /// through SubtitleOCRService), so a skip says something about the simulator and nothing
    /// about Sable.
    private static func skipUnlessVisionCanRead() async throws {
        let probe = probeText
        guard let picture = await probePicture() else {
            throw XCTSkip("The probe picture for Vision could not be drawn in this environment")
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        do {
            try VNImageRequestHandler(cgImage: picture, options: [:]).perform([request])
        } catch {
            throw XCTSkip("Vision text recognition cannot run in this simulator: \(error.localizedDescription)")
        }
        let read = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
        guard similarity(read, probe) >= 0.8 else {
            throw XCTSkip("Vision text recognition does not work in this simulator: a sharp test line “\(probe)” was read as “\(read)”")
        }
    }
}
