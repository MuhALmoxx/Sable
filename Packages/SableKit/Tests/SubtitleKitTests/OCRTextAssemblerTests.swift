import XCTest
@testable import SubtitleKit

final class OCRTextAssemblerTests: XCTestCase {
    private func line(_ text: String, x: Double = 0.1, y: Double, width: Double = 0.5, height: Double = 0.2, confidence: Double = 1) -> RecognizedTextLine {
        RecognizedTextLine(text: text, minX: x, minY: y, maxX: x + width, maxY: y + height, confidence: confidence)
    }

    // MARK: Lines -> text

    func testRowsTopToBottomAndPiecesLeftToRight() {
        XCTAssertEqual(OCRTextAssembler.text(from: []), "")
        XCTAssertEqual(OCRTextAssembler.text(from: [line("Hello.", y: 0.4)]), "Hello.")
        // Given bottom row first.
        XCTAssertEqual(OCRTextAssembler.text(from: [line("is someone's story.", y: 0.6), line("Look — every light down there", y: 0.2)]),
                       "Look — every light down there\nis someone's story.")
        // Two pieces of one row (a dialogue split in two), slightly out of line, plus a second row.
        let pieces = [
            line("- Fine.", x: 0.6, y: 0.21, width: 0.2),
            line("Where to?", x: 0.3, y: 0.62, width: 0.4),
            line("- You okay?", x: 0.1, y: 0.19, width: 0.3),
        ]
        XCTAssertEqual(OCRTextAssembler.text(from: pieces), "- You okay? - Fine.\nWhere to?")
        // Three rows.
        XCTAssertEqual(OCRTextAssembler.text(from: [line("c", y: 0.7), line("a", y: 0.1), line("b", y: 0.4)]), "a\nb\nc")
    }

    func testSmallPiecesJoinTheRowTheyStandIn() {
        // A dash or a note sign is far less high than the row's text.
        let pieces = [
            line("No.", x: 0.2, y: 0.5, width: 0.3, height: 0.3),
            line("-", x: 0.1, y: 0.62, width: 0.03, height: 0.04),
            line("♪", x: 0.6, y: 0.52, width: 0.05, height: 0.1),
            line("Above", x: 0.2, y: 0.1, width: 0.3, height: 0.3),
        ]
        XCTAssertEqual(OCRTextAssembler.text(from: pieces), "Above\n- No. ♪")
    }

    func testEmptyPiecesAndInnerLineBreaks() {
        let pieces = [line("  ", y: 0.1), line("", y: 0.3), line("  Kept  ", y: 0.5), line("two\nparts", y: 0.8, height: 0.1)]
        XCTAssertEqual(OCRTextAssembler.text(from: pieces), "Kept\ntwo parts")
        XCTAssertEqual(OCRTextAssembler.text(from: [line("   ", y: 0.1)]), "")
    }

    func testRightToLeftLanguagesOrderPiecesFromTheRight() {
        let pieces = [line("ثانيا", x: 0.1, y: 0.2, width: 0.3), line("أولا", x: 0.6, y: 0.2, width: 0.3)]
        XCTAssertEqual(OCRTextAssembler.text(from: pieces, language: .arabic), "أولا ثانيا")
        XCTAssertEqual(OCRTextAssembler.text(from: pieces, language: .english), "ثانيا أولا")
        XCTAssertEqual(OCRTextAssembler.text(from: pieces), "ثانيا أولا")
    }

    func testUpsideDownBoxesAreTolerated() {
        // minY > maxY (a caller that forgot to flip Vision's origin for one value).
        let odd = RecognizedTextLine(text: "b", minX: 0, minY: 0.9, maxX: 1, maxY: 0.7, confidence: 1)
        XCTAssertEqual(OCRTextAssembler.text(from: [odd, line("a", y: 0.1)]), "a\nb")
    }

    func testTextIsCleanedWithTheLanguage() {
        XCTAssertEqual(OCRTextAssembler.text(from: [line("|  am   here", y: 0.1)]), "I am here")
        XCTAssertEqual(OCRTextAssembler.text(from: [line("l am here", y: 0.1)], language: .english), "I am here")
        XCTAssertEqual(OCRTextAssembler.text(from: [line("l am here", y: 0.1)]), "l am here")
    }

    // MARK: Cleaning

    func testCleaningTrimsAndCollapsesSpaces() {
        XCTAssertEqual(OCRTextAssembler.cleaned("  Mara,   are you\tstill  awake?  ", language: .english), "Mara, are you still awake?")
        XCTAssertEqual(OCRTextAssembler.cleaned(" one \n\n  two  \r\n three ", language: nil), "one\ntwo\nthree")
        XCTAssertEqual(OCRTextAssembler.cleaned("", language: nil), "")
        XCTAssertEqual(OCRTextAssembler.cleaned(" \n \t ", language: .english), "")
        XCTAssertEqual(OCRTextAssembler.cleaned("no\u{00A0}break", language: nil), "no break")
    }

    func testPipeBecomesCapitalI() {
        XCTAssertEqual(OCRTextAssembler.cleaned("| can't sleep.", language: .english), "I can't sleep.")
        XCTAssertEqual(OCRTextAssembler.cleaned("|'m here. |t's late.", language: nil), "I'm here. It's late.")
        XCTAssertEqual(OCRTextAssembler.cleaned("Then | said no", language: LanguageCode("fr")), "Then I said no")
    }

    func testLoneLowercaseLBecomesIInEnglishOnly() {
        let english = LanguageCode.english
        XCTAssertEqual(OCRTextAssembler.cleaned("l can't sleep.", language: english), "I can't sleep.")
        XCTAssertEqual(OCRTextAssembler.cleaned("Then l said: l'm in, l'll go, l've seen it, l'd say.", language: english),
                       "Then I said: I'm in, I'll go, I've seen it, I'd say.")
        XCTAssertEqual(OCRTextAssembler.cleaned("- l know.\n(l think) \"l do\" l, too. Me and l.", language: english),
                       "- I know.\n(I think) \"I do\" I, too. Me and I.")
        XCTAssertEqual(OCRTextAssembler.cleaned("l’m sure", language: LanguageCode("en-GB")), "I’m sure")
        // Real words stay.
        let untouched = "lol, a llama all in oil; level l10 l'eau"
        XCTAssertEqual(OCRTextAssembler.cleaned(untouched, language: english), untouched)
        // Other languages and unknown ones are left alone.
        XCTAssertEqual(OCRTextAssembler.cleaned("l am", language: LanguageCode("fr")), "l am")
        XCTAssertEqual(OCRTextAssembler.cleaned("l am", language: nil), "l am")
    }

    func testDebrisAtTheEdgesIsRemoved() {
        XCTAssertEqual(OCRTextAssembler.cleaned("_ Trust me. ~", language: .english), "Trust me.")
        XCTAssertEqual(OCRTextAssembler.cleaned("` ^ Is it safe? = ·", language: .english), "Is it safe?")
        XCTAssertEqual(OCRTextAssembler.cleaned(", Then let's go.", language: .english), "Then let's go.")
        XCTAssertEqual(OCRTextAssembler.cleaned("first _\n~ second", language: nil), "first\nsecond")
        XCTAssertEqual(OCRTextAssembler.cleaned("~ _ ·", language: nil), "")
        // What belongs to subtitles stays: dashes, ellipses, quotes, brackets, inner symbols.
        for kept in ["- Hello.", "– Hello. –", "... and then", ". . . and then", "\"Quote\"", "(sighs)", "[door closes]", "Wait...",
                     "What?!", "50 % off", "a = b", "x_y", "¿Qué?", "«Oui.»", "It's 5 + 5"] {
            XCTAssertEqual(OCRTextAssembler.cleaned(kept, language: .english), kept, kept)
        }
    }

    func testMusicNotesAndTheirLookAlikesAreLeftAlone() {
        for kept in ["♪ La la la ♪", "♫ La la", "# La la la #", "J La la la J", "£ La la"] {
            XCTAssertEqual(OCRTextAssembler.cleaned(kept, language: .english), kept, kept)
        }
    }

    func testCleaningIsStable() {
        let samples = ["  | am _ here ~ ", "l'm l", "_ ~ a", "- l know.\n ♪ la ♪ ", "x  y\n\n z", "|||", "l", "l.", "\"l\""]
        for sample in samples {
            for language in [LanguageCode.english, nil] {
                let once = OCRTextAssembler.cleaned(sample, language: language)
                XCTAssertEqual(OCRTextAssembler.cleaned(once, language: language), once, sample)
            }
        }
    }

    // MARK: Cues -> document

    func testDocument() {
        let document = OCRTextAssembler.document(from: [
            (start: 3.0, end: 5.2, text: "Mara, are you still awake?"),
            (start: 7.5, end: 10.4, text: "I can't sleep.\nThe city is too loud tonight."),
            (start: 11.0, end: 11.5, text: "   "),                       // nothing read: dropped
            (start: 12.0, end: 12.04, text: "Then let's go up to the roof."),
            (start: 12.04, end: 12.08, text: "Then let's go up to the roof."), // the same text again, directly after
            (start: 12.15, end: 14.3, text: " Then let's go up to the roof.\n"), // …and after a short gap
            (start: 16.5, end: 17.6, text: "Is it safe?"),
            (start: 17.6, end: 19.4, text: "Trust me."),
            (start: 19.6, end: 20.0, text: "Trust me."),                  // 0.2 s later: a new cue
            (start: 20.05, end: 21.0, text: "Trust me!"),                 // different text: a new cue
            (start: 22.0, end: 23.0, text: ""),
        ])
        XCTAssertEqual(document.format, .srt)
        XCTAssertNil(document.language)
        XCTAssertEqual(document.cues.map(\.id), ["o1", "o2", "o3", "o4", "o5", "o6", "o7"])
        XCTAssertEqual(document.cues.map(\.index), Array(0..<7))
        XCTAssertEqual(document.cues.map(\.text), [
            "Mara, are you still awake?", "I can't sleep.\nThe city is too loud tonight.", "Then let's go up to the roof.",
            "Is it safe?", "Trust me.", "Trust me.", "Trust me!",
        ])
        XCTAssertEqual(document.cues.map(\.start), [3.0, 7.5, 12.0, 16.5, 17.6, 19.6, 20.05])
        XCTAssertEqual(document.cues.map(\.end), [5.2, 10.4, 14.3, 17.6, 19.4, 20.0, 21.0])
        XCTAssertEqual(document, document.normalized())
        // It can be written like any other subtitle document.
        XCTAssertTrue(SRTWriter.write(document, options: SRTExportOptions(lineEnding: "\n"))
            .contains("3\n00:00:12,000 --> 00:00:14,300\nThen let's go up to the roof.\n"))
    }

    func testDocumentOrdersByStartAndMergesOverlaps() {
        let document = OCRTextAssembler.document(from: [
            (start: 9.0, end: 10.0, text: "late"),
            (start: 1.0, end: 2.0, text: "early"),
            (start: 1.5, end: 3.0, text: "early"),   // overlaps the same text: one cue
            (start: 2.95, end: 2.5, text: "early"),  // an end before its start does not shorten anything
            (start: .nan, end: 4.0, text: "broken"),
        ])
        XCTAssertEqual(document.cues.map(\.text), ["early", "late"])
        XCTAssertEqual(document.cues.map(\.start), [1.0, 9.0])
        XCTAssertEqual(document.cues.map(\.end), [3.0, 10.0])
        XCTAssertEqual(document.cues.map(\.id), ["o1", "o2"])
        XCTAssertTrue(OCRTextAssembler.document(from: []).cues.isEmpty)
    }
}
