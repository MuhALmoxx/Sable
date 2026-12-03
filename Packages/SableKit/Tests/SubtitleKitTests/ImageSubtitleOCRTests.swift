import XCTest
@testable import SubtitleKit

/// Real text recognition over the fixture's pictures, to prove that the decoders and the
/// preprocessor deliver legible text. Local only: needs /usr/bin/tesseract with English data
/// (skipped everywhere else, e.g. on CI; the iPhone app uses Apple's Vision instead).
///
/// Set SABLE_OCR_DUMP_DIR to a folder to keep the preprocessed pictures (PGM) for a look.
final class ImageSubtitleOCRTests: XCTestCase {
    private static let tesseract = "/usr/bin/tesseract"

    func testTesseractReadsThePGSTrack() throws {
        try assertTesseractReads(.pgs)
    }

    func testTesseractReadsTheVobSubTrack() throws {
        try assertTesseractReads(.vobsub)
    }

    private func assertTesseractReads(_ codec: ImageSubtitleCodec, file: StaticString = #filePath, line: UInt = #line) throws {
        #if os(Linux) || os(macOS)
        let dataArguments = try Self.englishDataArguments()
        let expected = try ImageFixtureManifest.load().track(codec).cues
        let cues = try ImageFixture.cues(codec)
        XCTAssertEqual(cues.count, expected.count, file: file, line: line)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sable-ocr-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let dump = ProcessInfo.processInfo.environment["SABLE_OCR_DUMP_DIR"].map { URL(fileURLWithPath: $0) }
        if let dump { try FileManager.default.createDirectory(at: dump, withIntermediateDirectories: true) }

        var report: [String] = []
        for (cue, truth) in zip(cues, expected) {
            let image = try XCTUnwrap(ImageSubtitlePreprocessor.ocrImage(for: cue), "cue \(cue.index)", file: file, line: line)
            let url = folder.appendingPathComponent("\(codec.rawValue)-\(cue.index).pgm")
            try image.pgm.write(to: url)
            if let dump { try image.pgm.write(to: dump.appendingPathComponent(url.lastPathComponent)) }
            let read = try Self.run([url.path, "stdout", "--psm", "6", "-l", "eng"] + dataArguments)
            let text = OCRTextAssembler.cleaned(read, language: .english)
            let similarity = LooseText.similarity(text, truth.text)
            report.append(String(format: "%@ cue %d  %.3f  %@", codec.rawValue, cue.index, similarity,
                                 text.replacingOccurrences(of: "\n", with: " / ")))
            XCTAssertGreaterThanOrEqual(similarity, 0.85, "\(codec.rawValue) cue \(cue.index): read \"\(text)\", expected \"\(truth.text)\"",
                                        file: file, line: line)
        }
        print(report.joined(separator: "\n"))
        #else
        throw XCTSkip("tesseract cannot be run on this platform")
        #endif
    }

    #if os(Linux) || os(macOS)
    /// Extra arguments that make English data available; throws XCTSkip when there is none.
    private static func englishDataArguments() throws -> [String] {
        guard FileManager.default.isExecutableFile(atPath: tesseract) else { throw XCTSkip("tesseract is not installed") }
        if let languages = try? run(["--list-langs"]), languages.split(separator: "\n").contains("eng") { return [] }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [ProcessInfo.processInfo.environment["TESSDATA_PREFIX"], "\(home)/.local/share/tessdata",
                          "/usr/share/tessdata", "/usr/local/share/tessdata", "/usr/share/tesseract-ocr/5/tessdata"]
        for case let folder? in candidates where FileManager.default.fileExists(atPath: "\(folder)/eng.traineddata") {
            return ["--tessdata-dir", folder]
        }
        throw XCTSkip("tesseract has no English data (eng.traineddata)")
    }

    private static func run(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tesseract)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
    #endif
}
