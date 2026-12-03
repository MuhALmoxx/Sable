import XCTest
@testable import SubtitleKit

/// `ImageSubtitlePreprocessor.plainImage(for:)`: the cue's pictures as they look over a video
/// (mid-grey screen), for the recogniser's second look when the fill-and-outline picture could
/// not be read.
final class ImageSubtitlePlainImageTests: XCTestCase {
    private let white: [UInt8] = [255, 255, 255, 255]
    private let black: [UInt8] = [0, 0, 0, 255]
    private let margin = 24
    private let grey = ImageSubtitlePreprocessor.plainBackground

    func testFillAndOutlineBothStandOutAgainstTheGreyScreen() throws {
        // A white block with a black rim, somewhere on a 1080p screen.
        let bitmap = picture(["#####", "#ooo#", "#ooo#", "#####"], colours: ["#": black, "o": white], scale: 4, x: 700, y: 900)
        let image = try XCTUnwrap(ImageSubtitlePreprocessor.plainImage(for: imageCue([bitmap])))
        XCTAssertEqual(image.width, 20 + 2 * margin)
        XCTAssertEqual(image.height, 16 + 2 * margin)
        XCTAssertEqual(image.gray.count, image.width * image.height)
        XCTAssertEqual(image.value(0, 0), grey, "The margin is the grey screen")
        XCTAssertEqual(image.value(margin - 1, margin + 4), grey)
        XCTAssertEqual(image.value(margin + 1, margin + 1), 0, "The black rim stays black")
        XCTAssertEqual(image.value(margin + 10, margin + 8), 255, "The white fill stays white")
    }

    func testTransparentSurroundingsAreCroppedAway() throws {
        let bitmap = picture(["........", "..oo....", "..oo....", "........"], colours: ["o": white], scale: 5, x: 10, y: 20)
        let image = try XCTUnwrap(ImageSubtitlePreprocessor.plainImage(for: imageCue([bitmap])))
        XCTAssertEqual(image.width, 10 + 2 * margin)
        XCTAssertEqual(image.height, 10 + 2 * margin)
        XCTAssertEqual(image.value(margin, margin), 255)
        XCTAssertEqual(image.value(margin + 9, margin + 9), 255)
    }

    func testHalfTransparentPixelsBlendWithTheScreen() throws {
        let bitmap = picture(["oo", "oo"], colours: ["o": [255, 255, 255, 128]], scale: 6)
        let image = try XCTUnwrap(ImageSubtitlePreprocessor.plainImage(for: imageCue([bitmap])))
        XCTAssertEqual(Double(image.value(margin + 3, margin + 3)), 192, accuracy: 2)
    }

    func testColoursBecomeTheirBrightness() throws {
        let yellow = picture(["oo", "oo"], colours: ["o": [255, 255, 0, 255]], scale: 6)
        let blue = picture(["oo", "oo"], colours: ["o": [0, 0, 255, 255]], scale: 6)
        let light = try XCTUnwrap(ImageSubtitlePreprocessor.plainImage(for: imageCue([yellow])))
        let dark = try XCTUnwrap(ImageSubtitlePreprocessor.plainImage(for: imageCue([blue])))
        XCTAssertGreaterThan(light.value(margin + 3, margin + 3), 200)
        XCTAssertLessThan(dark.value(margin + 3, margin + 3), 60)
    }

    func testPicturesKeepTheirPlacesOnTheScreen() throws {
        let upper = picture(["oooo"], colours: ["o": white], scale: 4, x: 100, y: 100)
        let lower = picture(["oo"], colours: ["o": white], scale: 4, x: 140, y: 150)
        let image = try XCTUnwrap(ImageSubtitlePreprocessor.plainImage(for: imageCue([upper, lower])))
        // Union: x 100..<148 (the lower one ends at 148), y 100..<154.
        XCTAssertEqual(image.width, 48 + 2 * margin)
        XCTAssertEqual(image.height, 54 + 2 * margin)
        XCTAssertEqual(image.value(margin + 1, margin + 1), 255, "The upper picture is at the top left")
        XCTAssertEqual(image.value(margin + 41, margin + 51), 255, "The lower picture is 40 px to the right and 50 px down")
        XCTAssertEqual(image.value(margin + 1, margin + 51), grey, "Nothing is drawn left of the lower picture")
    }

    func testDVDSizedPicturesAreEnlarged() throws {
        let bitmap = picture(["oooo", "oooo"], colours: ["o": white], scale: 5, x: 300, y: 400)
        let dvd = try XCTUnwrap(ImageSubtitlePreprocessor.plainImage(for: imageCue([bitmap], canvas: (720, 480))))
        XCTAssertEqual(dvd.width, 40 + 2 * margin)
        XCTAssertEqual(dvd.height, 20 + 2 * margin)
        let hd = try XCTUnwrap(ImageSubtitlePreprocessor.plainImage(for: imageCue([bitmap], canvas: (1280, 720))))
        XCTAssertEqual(hd.width, 30 + 2 * margin)
        XCTAssertEqual(hd.height, 15 + 2 * margin)
    }

    func testNothingVisibleGivesNoPicture() {
        let clear = picture(["oo", "oo"], colours: ["o": [255, 255, 255, 0]], scale: 4)
        XCTAssertNil(ImageSubtitlePreprocessor.plainImage(for: imageCue([clear])))
        XCTAssertNil(ImageSubtitlePreprocessor.plainImage(for: imageCue([])))
        let broken = SubtitleBitmap(width: 4, height: 4, rgba: [255, 255, 255, 255], x: 0, y: 0)
        XCTAssertNil(ImageSubtitlePreprocessor.plainImage(for: imageCue([broken])), "A picture whose buffer does not match its size is ignored")
    }

    func testPicturesTooFarApartGiveNoPicture() {
        let near = picture(["o"], colours: ["o": white], scale: 4, x: 0, y: 0)
        let far = picture(["o"], colours: ["o": white], scale: 4, x: 60000, y: 60000)
        XCTAssertNil(ImageSubtitlePreprocessor.plainImage(for: imageCue([near, far])))
    }

    func testAVeryLargePictureIsShrunkToTheLargestSide() throws {
        let wide = SubtitleBitmap(width: 4000, height: 40, rgba: [UInt8](repeating: 255, count: 4000 * 40 * 4), x: 0, y: 0)
        let image = try XCTUnwrap(ImageSubtitlePreprocessor.plainImage(for: imageCue([wide], canvas: (4096, 2160))))
        XCTAssertLessThanOrEqual(image.width, ImageSubtitlePreprocessor.maximumSide)
        XCTAssertLessThanOrEqual(image.height, ImageSubtitlePreprocessor.maximumSide)
        XCTAssertGreaterThan(image.width, 2000)
    }

    func testEveryFixtureCueHasAPlainPicture() throws {
        for codec in ImageSubtitleCodec.allCases {
            for cue in try ImageFixture.cues(codec) {
                let image = try XCTUnwrap(ImageSubtitlePreprocessor.plainImage(for: cue), "\(codec.rawValue) cue \(cue.index)")
                XCTAssertEqual(image.gray.count, image.width * image.height)
                XCTAssertLessThanOrEqual(image.width, ImageSubtitlePreprocessor.maximumSide)
                XCTAssertLessThanOrEqual(image.height, ImageSubtitlePreprocessor.maximumSide)
                XCTAssertEqual(image.value(0, 0), grey)
                // Light letters with a dark outline: both ends of the grey scale are present.
                XCTAssertTrue(image.gray.contains { $0 >= 215 }, "\(codec.rawValue) cue \(cue.index) has no light pixels")
                XCTAssertTrue(image.gray.contains { $0 <= 40 }, "\(codec.rawValue) cue \(cue.index) has no dark pixels")
            }
        }
    }

    /// Set SABLE_OCR_DUMP_DIR to keep the plain pictures (PGM) for a look.
    func testDumpPlainPicturesWhenAsked() throws {
        guard let folder = ProcessInfo.processInfo.environment["SABLE_OCR_DUMP_DIR"] else {
            throw XCTSkip("SABLE_OCR_DUMP_DIR is not set")
        }
        let directory = URL(fileURLWithPath: folder)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for codec in ImageSubtitleCodec.allCases {
            for cue in try ImageFixture.cues(codec) {
                guard let image = ImageSubtitlePreprocessor.plainImage(for: cue) else { continue }
                try image.pgm.write(to: directory.appendingPathComponent("plain-\(codec.rawValue)-\(cue.index).pgm"))
            }
        }
    }
}
