import XCTest
@testable import SubtitleKit

/// The preprocessor on drawn test text: letters made of bars, in every colour arrangement a disc
/// might use. (Real rendered text is covered by ImageSubtitleFixtureTests and ImageSubtitleOCRTests.)
final class ImageSubtitlePreprocessorTests: XCTestCase {
    // MARK: Test text

    /// A row of block letters. `fill[y * width + x]` is true inside a letter.
    struct BlockText {
        var width: Int
        var height: Int
        var fill: [Bool]

        /// `capital` = letter height, `stroke` = bar thickness, `padding` = empty space around.
        init(_ letters: String = "HELIOT.", capital: Int, stroke: Int, padding: Int = 8) {
            let letterWidth = max(stroke * 3, capital * 3 / 5), gap = max(3, stroke + 2)
            width = padding * 2 + letters.count * letterWidth + (letters.count - 1) * gap
            height = padding * 2 + capital
            fill = [Bool](repeating: false, count: width * height)
            var left = padding
            for letter in letters {
                let right = left + letterWidth, top = padding, bottom = padding + capital
                let middleX = left + (letterWidth - stroke) / 2, middleY = top + (capital - stroke) / 2
                func bar(_ x: Range<Int>, _ y: Range<Int>) {
                    for py in y { for px in x { fill[py * width + px] = true } }
                }
                switch letter {
                case "H":
                    bar(left..<(left + stroke), top..<bottom)
                    bar((right - stroke)..<right, top..<bottom)
                    bar(left..<right, middleY..<(middleY + stroke))
                case "E":
                    bar(left..<(left + stroke), top..<bottom)
                    bar(left..<right, top..<(top + stroke))
                    bar(left..<right, middleY..<(middleY + stroke))
                    bar(left..<right, (bottom - stroke)..<bottom)
                case "L":
                    bar(left..<(left + stroke), top..<bottom)
                    bar(left..<right, (bottom - stroke)..<bottom)
                case "I":
                    bar(middleX..<(middleX + stroke), top..<bottom)
                case "O":
                    bar(left..<(left + stroke), top..<bottom)
                    bar((right - stroke)..<right, top..<bottom)
                    bar(left..<right, top..<(top + stroke))
                    bar(left..<right, (bottom - stroke)..<bottom)
                case "T":
                    bar(left..<right, top..<(top + stroke))
                    bar(middleX..<(middleX + stroke), top..<bottom)
                case ".":
                    bar(left..<(left + stroke), (bottom - stroke)..<bottom)
                default:
                    break
                }
                left = right + gap
            }
        }

        func isFill(_ x: Int, _ y: Int) -> Bool { x >= 0 && y >= 0 && x < width && y < height && fill[y * width + x] }

        /// True when a fill pixel lies within `distance` (chessboard) of (x, y).
        func nearFill(_ x: Int, _ y: Int, distance: Int) -> Bool {
            for dy in -distance...distance {
                for dx in -distance...distance where isFill(x + dx, y + dy) { return true }
            }
            return false
        }

        var fillBounds: (minX: Int, minY: Int, maxX: Int, maxY: Int) {
            var b = (width, height, -1, -1)
            for y in 0..<height {
                for x in 0..<width where fill[y * width + x] {
                    b = (min(b.0, x), min(b.1, y), max(b.2, x), max(b.3, y))
                }
            }
            return b
        }

        /// The picture: `colour(x, y)` decides every pixel (nil = transparent).
        func bitmap(x: Int = 0, y: Int = 0, _ colour: (Int, Int) -> [UInt8]?) -> SubtitleBitmap {
            var rgba = [UInt8](repeating: 0, count: width * height * 4)
            for py in 0..<height {
                for px in 0..<width {
                    if let c = colour(px, py) { rgba.replaceSubrange(((py * width + px) * 4)..<((py * width + px) * 4 + 4), with: c) }
                }
            }
            return SubtitleBitmap(width: width, height: height, rgba: rgba, x: x, y: y)
        }

        /// Fill colour inside the letters, `outline` in a ring of `ring` pixels around them.
        func outlined(fill fillColour: [UInt8], outline: [UInt8]?, ring: Int = 3, x: Int = 0, y: Int = 0) -> SubtitleBitmap {
            bitmap(x: x, y: y) { px, py in
                if isFill(px, py) { return fillColour }
                if let outline, nearFill(px, py, distance: ring) { return outline }
                return nil
            }
        }
    }

    private let white: [UInt8] = [255, 255, 255, 255]
    private let black: [UInt8] = [0, 0, 0, 255]

    /// Checks that the letters came out dark and everything else white. Pixels well inside a
    /// letter must be darker than `dark` (pixels on a letter's edge, which scaling blends with
    /// the background, darker than mid grey), pixels away from any letter lighter than `light`.
    /// `rim` = pixels around the letters that carry some ink too (a smoothing rim), which the
    /// crop therefore includes.
    private func assertDarkTextOnWhite(_ bitmap: SubtitleBitmap, _ text: BlockText, dark: UInt8 = 70, light: UInt8 = 200,
                                       rim: Int = 0, outline expected: Bool? = nil, file: StaticString = #filePath, line: UInt = #line) {
        guard let prepared = ImageSubtitlePreprocessor.prepare(imageCue([bitmap])) else {
            return XCTFail("no picture", file: file, line: line)
        }
        let image = prepared.image
        let bounds = text.fillBounds
        var wrongInside = 0, wrongOutside = 0, inside = 0, outside = 0
        for y in 0..<text.height {
            for x in 0..<text.width {
                let ox = Int(Double(prepared.margin) + (Double(x - bounds.minX + rim) + 0.5) * prepared.scale)
                let oy = Int(Double(prepared.margin) + (Double(y - bounds.minY + rim) + 0.5) * prepared.scale)
                guard ox >= 0, oy >= 0, ox < image.width, oy < image.height else { continue }
                let value = image.value(ox, oy)
                let core = text.isFill(x, y) && text.isFill(x - 1, y) && text.isFill(x + 1, y) && text.isFill(x, y - 1) && text.isFill(x, y + 1)
                // Not the tips of a bar: a neighbour of the letter on each axis.
                let inLetter = text.isFill(x, y) && (text.isFill(x - 1, y) || text.isFill(x + 1, y)) && (text.isFill(x, y - 1) || text.isFill(x, y + 1))
                if inLetter {
                    inside += 1
                    if value > (core ? dark : 140) { wrongInside += 1 }
                } else if !text.nearFill(x, y, distance: 2) {
                    outside += 1
                    if value < light { wrongOutside += 1 }
                }
            }
        }
        XCTAssertGreaterThan(inside, 50, file: file, line: line)
        XCTAssertGreaterThan(outside, 50, file: file, line: line)
        XCTAssertEqual(wrongInside, 0, "letter pixels that are not dark (of \(inside))", file: file, line: line)
        XCTAssertEqual(wrongOutside, 0, "background pixels that are not white (of \(outside))", file: file, line: line)
        if wrongInside + wrongOutside > 0 { print("\(prepared.styles) scale \(prepared.scale)\n\(image.sketch)") }
        // The corners are background.
        XCTAssertEqual(image.value(0, 0), 255, file: file, line: line)
        XCTAssertEqual(image.value(image.width - 1, image.height - 1), 255, file: file, line: line)
        if let expected { XCTAssertEqual(prepared.styles.first?.hasOutline, expected, file: file, line: line) }
    }

    // MARK: Polarity

    func testWhiteTextWithBlackOutline() throws {
        for (capital, stroke) in [(40, 6), (20, 3), (12, 2)] {
            let text = BlockText(capital: capital, stroke: stroke)
            let bitmap = text.outlined(fill: white, outline: black, ring: max(1, stroke / 2))
            assertDarkTextOnWhite(bitmap, text, outline: true)
            let style = try XCTUnwrap(ImageSubtitlePreprocessor.prepare(imageCue([bitmap]))?.styles.first)
            XCTAssertEqual(style.fill, [255, 255, 255])
            XCTAssertEqual(style.outline, [0, 0, 0])
        }
    }

    func testOtherColoursGiveTheSamePicture() throws {
        // Whatever the disc's colours: dark fill with a light outline, yellow on blue, grey on red…
        let text = BlockText(capital: 40, stroke: 6)
        let reference = try XCTUnwrap(ImageSubtitlePreprocessor.ocrImage(for: imageCue([text.outlined(fill: white, outline: black)])))
        let pairs: [([UInt8], [UInt8])] = [
            ([0, 0, 0, 255], [255, 255, 255, 255]),
            ([255, 220, 0, 255], [0, 0, 96, 255]),
            ([20, 30, 160, 255], [250, 250, 210, 255]),
            ([200, 200, 200, 255], [150, 0, 0, 255]),
            ([0, 255, 255, 255], [40, 40, 40, 255]),
            ([255, 255, 255, 120], [0, 0, 0, 120]), // half transparent as a whole
            ([255, 255, 255, 255], [0, 0, 0, 90]),  // only the outline is translucent
        ]
        for (fill, outline) in pairs {
            let bitmap = text.outlined(fill: fill, outline: outline)
            assertDarkTextOnWhite(bitmap, text, outline: true)
            XCTAssertEqual(ImageSubtitlePreprocessor.ocrImage(for: imageCue([bitmap])), reference, "\(fill) on \(outline)")
        }
    }

    func testThickOutlineAroundThinLetters() {
        // More outline than fill: the fill is still the enclosed colour.
        let text = BlockText(capital: 40, stroke: 3, padding: 12)
        assertDarkTextOnWhite(text.outlined(fill: white, outline: black, ring: 7), text, outline: true)
        assertDarkTextOnWhite(text.outlined(fill: black, outline: white, ring: 7), text, outline: true)
    }

    func testTextWithoutOutline() throws {
        for colour in [white, black, [255, 230, 0, 255], [200, 30, 30, 255], [255, 255, 255, 100]] as [[UInt8]] {
            for (capital, stroke) in [(40, 6), (14, 2)] {
                let text = BlockText(capital: capital, stroke: stroke)
                let bitmap = text.outlined(fill: colour, outline: nil)
                assertDarkTextOnWhite(bitmap, text, outline: false)
                XCTAssertEqual(ImageSubtitlePreprocessor.prepare(imageCue([bitmap]))?.styles.first?.fill, Array(colour.prefix(3)))
            }
        }
    }

    func testTextWithDropShadow() {
        // No outline, a shadow to the lower right: the letters are the deeper colour.
        let text = BlockText(capital: 40, stroke: 6, padding: 12)
        for (fill, shadow) in [(white, [0, 0, 0, 255]), (white, [0, 0, 0, 110]), ([255, 240, 80, 255], [30, 30, 30, 255])] as [([UInt8], [UInt8])] {
            let bitmap = text.bitmap { x, y in
                if text.isFill(x, y) { return fill }
                if text.isFill(x - 3, y - 3) || text.isFill(x - 2, y - 2) || text.isFill(x - 1, y - 1) { return shadow }
                return nil
            }
            // The diagonal shadow lies within 3 pixels of the letters, so only pixels beyond it are checked as background.
            let prepared = ImageSubtitlePreprocessor.prepare(imageCue([bitmap]))
            XCTAssertEqual(prepared?.styles.first?.fill, Array(fill.prefix(3)))
            assertDarkTextOnWhite(bitmap, text, outline: true)
        }
    }

    func testTextInABox() {
        let text = BlockText(capital: 40, stroke: 6, padding: 14)
        let boxes: [([UInt8], [UInt8])] = [
            (white, [0, 0, 0, 255]),              // white on an opaque black box
            (white, [0, 0, 0, 140]),              // …on a translucent one
            ([10, 10, 10, 255], [255, 255, 160, 255]), // dark on a light box
            ([255, 255, 0, 255], [0, 0, 150, 255]),
        ]
        for (fill, box) in boxes {
            // The box fills the whole picture: nothing is transparent.
            assertDarkTextOnWhite(text.bitmap { x, y in text.isFill(x, y) ? fill : box }, text, outline: true)
            // …or leaves a transparent border.
            assertDarkTextOnWhite(text.bitmap { x, y in
                if text.isFill(x, y) { return fill }
                return x >= 3 && y >= 3 && x < text.width - 3 && y < text.height - 3 ? box : nil
            }, text, outline: true)
        }
    }

    func testFourColourDVDStyles() {
        let text = BlockText(capital: 20, stroke: 4, padding: 10)
        let grey: [UInt8] = [128, 128, 128, 255]
        // Fill, a grey anti-aliasing ring (half ink), then the black outline.
        assertDarkTextOnWhite(text.bitmap { x, y in
            if text.isFill(x, y) { return self.white }
            if text.nearFill(x, y, distance: 1) { return grey }
            return text.nearFill(x, y, distance: 3) ? self.black : nil
        }, text, rim: 1, outline: true)
        // Fill, the black outline, then a translucent grey rim outside.
        assertDarkTextOnWhite(text.bitmap { x, y in
            if text.isFill(x, y) { return self.white }
            if text.nearFill(x, y, distance: 2) { return self.black }
            return text.nearFill(x, y, distance: 3) ? [128, 128, 128, 119] : nil
        }, text, outline: true)
        // The same with a dark fill and light rings.
        assertDarkTextOnWhite(text.bitmap { x, y in
            if text.isFill(x, y) { return [16, 16, 16, 255] }
            if text.nearFill(x, y, distance: 2) { return [235, 235, 235, 255] }
            return text.nearFill(x, y, distance: 3) ? grey : nil
        }, text, outline: true)
    }

    func testLightRimAroundLightTextIsNotTakenForAnOutline() throws {
        // White letters with a one-pixel light grey rim and nothing else: the rim is smoothing.
        // The letters stay dark and the rim comes out as a grey edge, not as white.
        let text = BlockText(capital: 40, stroke: 6)
        let bitmap = text.bitmap { x, y in
            if text.isFill(x, y) { return self.white }
            return text.nearFill(x, y, distance: 1) ? [170, 170, 170, 255] : nil
        }
        assertDarkTextOnWhite(bitmap, text, rim: 1)
        let prepared = try XCTUnwrap(ImageSubtitlePreprocessor.prepare(imageCue([bitmap])))
        // Just left of the first letter's left bar (the crop starts at the rim, one pixel out).
        let rim = prepared.image.value(prepared.margin, prepared.margin + 20)
        XCTAssertTrue((60...110).contains(rim), "rim \(rim)")
        XCTAssertLessThan(prepared.image.value(prepared.margin + 3, prepared.margin + 20), 10)
    }

    func testSecondFillColour() {
        // Two speakers in two colours in one picture, both outlined in black: both must be dark.
        let text = BlockText("HELIOT", capital: 40, stroke: 6)
        for second in [[255, 255, 0, 255], [0, 80, 255, 255], [255, 40, 40, 255], [0, 255, 255, 255]] as [[UInt8]] {
            let bitmap = text.bitmap { x, y in
                if text.isFill(x, y) { return x < text.width / 2 ? self.white : second }
                return text.nearFill(x, y, distance: 3) ? self.black : nil
            }
            assertDarkTextOnWhite(bitmap, text, dark: 70, outline: true)
        }
    }

    // MARK: Anti-aliasing

    func testAntiAliasingIsKept() throws {
        // Large text is not scaled, so pixels can be compared one to one.
        let text = BlockText("IL", capital: 40, stroke: 8, padding: 8)
        let bounds = text.fillBounds
        // The left column of the first letter is a half-way blend of fill and outline; its right
        // column is fill at half coverage… (in the outlined picture: again a blend).
        let edgeX = bounds.minX, y = bounds.minY + 20
        let outlined = text.bitmap { px, py in
            if text.isFill(px, py) { return px == edgeX ? [128, 128, 128, 255] : self.white }
            return text.nearFill(px, py, distance: 3) ? self.black : nil
        }
        let plain = text.bitmap { px, py in
            guard text.isFill(px, py) else { return nil }
            return px == edgeX ? [255, 255, 255, 128] : self.white
        }
        for bitmap in [outlined, plain] {
            let prepared = try XCTUnwrap(ImageSubtitlePreprocessor.prepare(imageCue([bitmap])))
            XCTAssertEqual(prepared.scale, 1)
            let m = prepared.margin
            // The crop starts at the blended column (it holds enough ink to count).
            XCTAssertEqual(Int(prepared.image.value(m, m + 20)), 127, accuracy: 3)
            XCTAssertEqual(prepared.image.value(m + 1, m + 20), 0)
            XCTAssertEqual(prepared.image.value(m - 1, m + 20), 255)
            _ = y
        }
    }

    /// Slanted block letters, white with a black outline, drawn `factor` times too large and
    /// averaged down: small italic text with the grey steps of real anti-aliasing. `capital`,
    /// `stroke` and `ring` (the outline's thickness) are in pixels of the large drawing, so the
    /// edges fall between the pixels of the result. `coverage` is the share of fill in every pixel.
    private func slantedText(capital: Int, stroke: Int, ring: Int, factor: Int = 4) -> (bitmap: SubtitleBitmap, coverage: [Double]) {
        let text = BlockText(capital: capital, stroke: stroke, padding: 8 * factor + 1)
        let lean = text.height / 3
        let bigWidth = (text.width + lean + factor - 1) / factor * factor, bigHeight = text.height / factor * factor
        var fill = [Bool](repeating: false, count: bigWidth * bigHeight)
        for y in 0..<bigHeight {
            let shift = (text.height - y) / 3
            for x in 0..<bigWidth where text.isFill(x - shift, y) { fill[y * bigWidth + x] = true }
        }
        // The outline: the fill grown by `ring` to every side.
        var wide = [Bool](repeating: false, count: bigWidth * bigHeight)
        for y in 0..<bigHeight {
            for x in 0..<bigWidth where fill[y * bigWidth + x] {
                for nx in max(0, x - ring)...min(bigWidth - 1, x + ring) { wide[y * bigWidth + nx] = true }
            }
        }
        var grown = [Bool](repeating: false, count: bigWidth * bigHeight)
        for y in 0..<bigHeight {
            for x in 0..<bigWidth where wide[y * bigWidth + x] {
                for ny in max(0, y - ring)...min(bigHeight - 1, y + ring) { grown[ny * bigWidth + x] = true }
            }
        }
        let width = bigWidth / factor, height = bigHeight / factor
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        var coverage = [Double](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                var filled = 0, covered = 0
                for by in (y * factor)..<((y + 1) * factor) {
                    for bx in (x * factor)..<((x + 1) * factor) {
                        if fill[by * bigWidth + bx] { filled += 1 }
                        if grown[by * bigWidth + bx] { covered += 1 }
                    }
                }
                guard covered > 0 else { continue }
                let grey = UInt8((255 * Double(filled) / Double(covered)).rounded())
                let alpha = UInt8((255 * Double(covered) / Double(factor * factor)).rounded())
                rgba.replaceSubrange(((y * width + x) * 4)..<((y * width + x) * 4 + 4), with: [grey, grey, grey, alpha])
                coverage[y * width + x] = Double(filled) / Double(factor * factor)
            }
        }
        return (SubtitleBitmap(width: width, height: height, rgba: rgba, x: 0, y: 0), coverage)
    }

    func testSmallSlantedTextKeepsItsAntiAliasing() throws {
        // In small slanted text much of every letter is a blend of fill and outline.
        for (capital, stroke, ring) in [(61, 10, 5), (53, 9, 3), (45, 7, 3), (83, 14, 5)] {
            let (bitmap, coverage) = slantedText(capital: capital, stroke: stroke, ring: ring)
            let name = "capital \(capital), stroke \(stroke), ring \(ring)"
            let layer = try XCTUnwrap(ImageSubtitlePreprocessor.inkLayer(bitmap), name)
            XCTAssertTrue(layer.style.hasOutline, name)
            XCTAssertTrue(layer.style.fill.allSatisfy { $0 >= 230 }, "\(name): fill \(layer.style.fill)")
            XCTAssertTrue(layer.style.outline.allSatisfy { $0 <= 40 }, "\(name): outline \(layer.style.outline)")
            // The ink is the fill's share of every pixel: the anti-aliasing survives as it is.
            var wrong = 0
            for y in 0..<layer.height {
                for x in 0..<layer.width {
                    let expected = 255 * coverage[(y + layer.y) * bitmap.width + x + layer.x]
                    if abs(Double(layer.ink[y * layer.width + x]) - expected) > 40 { wrong += 1 }
                }
            }
            XCTAssertEqual(wrong, 0, "\(name): pixels whose ink is not the fill's share (of \(layer.width * layer.height))")
            // The whole pipeline: scaled up, dark letters on white.
            let prepared = try XCTUnwrap(ImageSubtitlePreprocessor.prepare(imageCue([bitmap])), name)
            XCTAssertGreaterThan(prepared.scale, 1.5, name)
            let dark = prepared.image.gray.filter { $0 < 128 }.count
            let filled = coverage.reduce(0, +) * prepared.scale * prepared.scale
            XCTAssertEqual(Double(dark), filled, accuracy: 0.2 * filled, name)
        }
    }

    func testBlendsOfFillAndOutlineAreNotColoursOfTheirOwn() throws {
        // Seen with small italics: a light grey that lies deeper inside the letters than the
        // white (it borders white only) and a dark grey between white and outline. Both are
        // steps between fill and outline; neither may pass for the fill, which would turn the
        // white into an "outline" and the picture inside out.
        let text = BlockText(capital: 24, stroke: 4, padding: 10)
        let lightGrey: [UInt8] = [207, 207, 207, 255], darkGrey: [UInt8] = [40, 40, 40, 255]
        for (fill, outline, light, dark) in [(white, black, lightGrey, darkGrey), (black, white, darkGrey, lightGrey)] {
            let bitmap = text.bitmap { x, y in
                if text.isFill(x, y) {
                    let core = text.isFill(x - 1, y) && text.isFill(x + 1, y) && text.isFill(x, y - 1) && text.isFill(x, y + 1)
                    return core ? light : fill
                }
                if text.nearFill(x, y, distance: 1) { return dark }
                return text.nearFill(x, y, distance: 2) ? outline : nil
            }
            // The ring next to the letters carries a little ink, so the crop includes it.
            assertDarkTextOnWhite(bitmap, text, rim: 1, outline: true)
            let style = try XCTUnwrap(ImageSubtitlePreprocessor.prepare(imageCue([bitmap]))?.styles.first)
            XCTAssertEqual(style.fill, Array(fill.prefix(3)))
            XCTAssertEqual(style.outline, Array(outline.prefix(3)))
        }
    }

    // MARK: Layout

    func testPicturesAreStackedTopToBottomKeepingTheirHorizontalPlaces() throws {
        // Given bottom first; on screen "I" is at the top right, "HELIOT" at the bottom left.
        let top = BlockText("I", capital: 40, stroke: 8, padding: 0)
        let bottom = BlockText("HELIOT", capital: 40, stroke: 8, padding: 0)
        let cue = imageCue([bottom.outlined(fill: white, outline: nil, x: 300, y: 900),
                            top.outlined(fill: white, outline: nil, x: 700, y: 100)])
        let prepared = try XCTUnwrap(ImageSubtitlePreprocessor.prepare(cue))
        XCTAssertEqual(prepared.scale, 1)
        XCTAssertEqual(prepared.capitalHeight, 40)
        let image = prepared.image, m = prepared.margin
        func columns(inRows rows: Range<Int>) -> [Int] {
            (0..<image.width).filter { x in rows.contains { image.value(x, $0) < 128 } }
        }
        // First 40 rows: the "I" (8 wide, at x = 700 + 8 on screen, i.e. 408 right of the other picture's left edge).
        let upper = columns(inRows: m..<(m + 40))
        XCTAssertEqual(upper.first, m + 408)
        XCTAssertEqual(upper.count, 8)
        // The gap between far-apart pictures is cut to 1.2 capital heights = 48 rows.
        XCTAssertTrue(columns(inRows: (m + 40)..<(m + 88)).isEmpty)
        let lower = columns(inRows: (m + 88)..<(m + 128))
        XCTAssertEqual(lower.first, m)
        XCTAssertEqual(lower.last, m + bottom.width - 1)
        XCTAssertEqual(image.height, 40 + 48 + 40 + 2 * m)
        XCTAssertEqual(image.width, max(bottom.width, 408 + 8) + 2 * m)
        // The order of the pictures in the cue does not matter.
        XCTAssertEqual(ImageSubtitlePreprocessor.ocrImage(for: imageCue(cue.bitmaps.reversed())), image)
    }

    func testTouchingAndOverlappingPicturesStaySeparateRows() throws {
        let row = BlockText("HELIOT", capital: 40, stroke: 8, padding: 0)
        for secondY in [140, 120, 100] { // directly below, overlapping, at the same height
            let cue = imageCue([row.outlined(fill: white, outline: nil, x: 0, y: 100),
                                row.outlined(fill: white, outline: nil, x: 0, y: secondY)])
            let prepared = try XCTUnwrap(ImageSubtitlePreprocessor.prepare(cue))
            let image = prepared.image, m = prepared.margin
            // Half a capital height (20 rows) of white between the two rows.
            XCTAssertEqual(image.height, 40 + 20 + 40 + 2 * m, "y \(secondY)")
            for y in (m + 40)..<(m + 60) {
                XCTAssertFalse((0..<image.width).contains { image.value($0, y) < 250 }, "row \(y), y \(secondY)")
            }
        }
    }

    func testLargeEmptyBandInsideOnePictureIsShortened() throws {
        // A DVD picture that covers the whole frame: one row of text at the top, one at the bottom.
        let row = BlockText("HELIOT", capital: 20, stroke: 4, padding: 0)
        var rgba = [UInt8](repeating: 0, count: 720 * 480 * 4)
        for (left, top) in [(100, 30), (300, 440)] {
            for y in 0..<row.height {
                for x in 0..<row.width where row.fill[y * row.width + x] {
                    rgba.replaceSubrange((((top + y) * 720 + left + x) * 4)..<(((top + y) * 720 + left + x) * 4 + 4), with: white)
                }
            }
        }
        let prepared = try XCTUnwrap(ImageSubtitlePreprocessor.prepare(imageCue([SubtitleBitmap(width: 720, height: 480, rgba: rgba, x: 0, y: 0)], canvas: (720, 480))))
        XCTAssertEqual(prepared.capitalHeight, 20)
        XCTAssertEqual(prepared.scale, 1.8, accuracy: 0.001)
        // 20 + 24 (the shortened band) + 20 source rows instead of 430.
        XCTAssertEqual(prepared.image.height, Int((64 * 1.8).rounded()) + 2 * prepared.margin)
        XCTAssertEqual(prepared.image.width, Int((Double(200 + row.width) * 1.8).rounded()) + 2 * prepared.margin)
    }

    // MARK: Size

    func testSmallTextIsScaledUpAndLargeTextIsLeftAlone() throws {
        func prepared(capital: Int, stroke: Int) throws -> (ImageSubtitlePreprocessor.Prepared, BlockText) {
            let text = BlockText(capital: capital, stroke: stroke, padding: 6)
            return (try XCTUnwrap(ImageSubtitlePreprocessor.prepare(imageCue([text.outlined(fill: white, outline: black, ring: 2)]))), text)
        }
        for (capital, stroke, scale) in [(12, 2, 3.0), (18, 3, 2.0), (24, 4, 1.5), (30, 4, 1.2), (34, 5, 1.0), (36, 6, 1.0), (60, 8, 1.0), (6, 1, 4.0)] {
            let (result, text) = try prepared(capital: capital, stroke: stroke)
            let bounds = text.fillBounds
            XCTAssertEqual(result.capitalHeight, Double(capital), "capital \(capital)")
            XCTAssertEqual(result.scale, scale, accuracy: 0.001, "capital \(capital)")
            XCTAssertGreaterThanOrEqual(result.margin, 16)
            XCTAssertEqual(result.image.width, Int((Double(bounds.maxX - bounds.minX + 1) * scale).rounded()) + 2 * result.margin, "capital \(capital)")
            XCTAssertEqual(result.image.height, Int((Double(capital) * scale).rounded()) + 2 * result.margin, "capital \(capital)")
            if capital >= 12 {
                // Capital letters end up at least 28 pixels high.
                XCTAssertGreaterThanOrEqual(Double(capital) * result.scale, 28, "capital \(capital)")
            }
        }
    }

    func testCapitalHeightIgnoresPunctuationAndOversizedShapes() throws {
        // Twelve letters and dots, plus a tall bar at the right (a bracket, a box edge).
        let text = BlockText("HELIOT.HEL.IOT", capital: 20, stroke: 3, padding: 30)
        let bitmap = text.bitmap { x, y in
            if text.isFill(x, y) { return self.white }
            return x >= text.width - 8 && x < text.width - 4 ? self.white : nil
        }
        let prepared = try XCTUnwrap(ImageSubtitlePreprocessor.prepare(imageCue([bitmap])))
        XCTAssertEqual(prepared.capitalHeight, 20)
        // Shapes of fewer than three pixels are specks; diagonal neighbours belong together.
        XCTAssertEqual(ImageSubtitlePreprocessor.shapeHeights([255, 255, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255], width: 4, height: 3), [])
        XCTAssertEqual(ImageSubtitlePreprocessor.shapeHeights([255, 255, 0, 0, 0, 0, 255, 0, 0, 0, 0, 255], width: 4, height: 3), [3])
        XCTAssertEqual(ImageSubtitlePreprocessor.shapeHeights([255, 0, 0, 255, 255, 0, 0, 255, 0, 255, 0, 255], width: 4, height: 3).sorted(), [3, 3])
    }

    func testOutputSizeIsCapped() throws {
        // 4000 pixels of large text: scaled down to fit 2400.
        let text = BlockText(String(repeating: "HELIOT", count: 25), capital: 40, stroke: 6, padding: 4)
        XCTAssertGreaterThan(text.width, 4000)
        let prepared = try XCTUnwrap(ImageSubtitlePreprocessor.prepare(imageCue([text.outlined(fill: white, outline: black)])))
        XCTAssertLessThanOrEqual(prepared.image.width, 2400)
        XCTAssertGreaterThan(prepared.image.width, 2300)
        XCTAssertLessThan(prepared.scale, 1)
        XCTAssertGreaterThanOrEqual(prepared.margin, 16)
        XCTAssertGreaterThan(prepared.image.gray.filter { $0 < 80 }.count, 10_000)
        // Tiny text in a very wide picture: scaled up only as far as it fits.
        let small = BlockText(String(repeating: "HELIOT", count: 15), capital: 10, stroke: 2, padding: 2)
        let preparedSmall = try XCTUnwrap(ImageSubtitlePreprocessor.prepare(imageCue([small.outlined(fill: white, outline: nil)])))
        XCTAssertLessThanOrEqual(preparedSmall.image.width, 2400)
        XCTAssertGreaterThan(preparedSmall.scale, 1)
        XCTAssertLessThan(preparedSmall.scale, 3.6)
    }

    func testResampling() {
        // Flat areas stay flat, the size is exact, and an edge stays an edge.
        let flat = ImageSubtitlePreprocessor.resample([UInt8](repeating: 200, count: 30), width: 6, height: 5, toWidth: 15, toHeight: 11)
        XCTAssertEqual(flat.count, 15 * 11)
        XCTAssertTrue(flat.allSatisfy { $0 == 200 })
        var half = [UInt8](repeating: 0, count: 20 * 4)
        for y in 0..<4 { for x in 10..<20 { half[y * 20 + x] = 255 } }
        for (toWidth, toHeight) in [(60, 12), (40, 8), (10, 2), (7, 3)] {
            let out = ImageSubtitlePreprocessor.resample(half, width: 20, height: 4, toWidth: toWidth, toHeight: toHeight)
            XCTAssertEqual(out.count, toWidth * toHeight)
            XCTAssertLessThan(out[toWidth / 5], 8, "\(toWidth)")
            XCTAssertGreaterThan(out[toWidth * 4 / 5], 247, "\(toWidth)")
            for (a, b) in zip(out.prefix(toWidth), out.suffix(toWidth)) { XCTAssertEqual(Int(a), Int(b), accuracy: 1, "rows are alike") }
        }
    }

    // MARK: Nothing to read

    func testCuesWithoutVisiblePixelsGiveNoPicture() {
        XCTAssertNil(ImageSubtitlePreprocessor.ocrImage(for: imageCue([])))
        let transparent = SubtitleBitmap(width: 40, height: 20, rgba: [UInt8](repeating: 0, count: 40 * 20 * 4), x: 0, y: 0)
        XCTAssertNil(ImageSubtitlePreprocessor.ocrImage(for: imageCue([transparent])))
        // Colour without alpha is still nothing.
        var hidden = [UInt8](repeating: 255, count: 40 * 20 * 4)
        for i in stride(from: 3, to: hidden.count, by: 4) { hidden[i] = 0 }
        XCTAssertNil(ImageSubtitlePreprocessor.ocrImage(for: imageCue([SubtitleBitmap(width: 40, height: 20, rgba: hidden, x: 0, y: 0)])))
        // Pictures whose buffer does not match their size are ignored instead of read out of bounds.
        for broken in [SubtitleBitmap(width: 40, height: 20, rgba: [255, 255, 255, 255], x: 0, y: 0),
                       SubtitleBitmap(width: 0, height: 20, rgba: [], x: 0, y: 0),
                       SubtitleBitmap(width: -4, height: -1, rgba: [1, 2, 3, 4], x: 0, y: 0)] {
            XCTAssertNil(ImageSubtitlePreprocessor.ocrImage(for: imageCue([broken])))
        }
        // A readable picture next to an empty one is read.
        let text = BlockText(capital: 40, stroke: 6)
        XCTAssertNotNil(ImageSubtitlePreprocessor.ocrImage(for: imageCue([transparent, text.outlined(fill: white, outline: black)])))
    }

    func testSinglePixelAndSolidPictures() throws {
        // Degenerate but visible input must give some picture, never a crash.
        let dot = try XCTUnwrap(ImageSubtitlePreprocessor.ocrImage(for: imageCue([SubtitleBitmap(width: 1, height: 1, rgba: [255, 255, 255, 255], x: 5, y: 5)])))
        XCTAssertGreaterThanOrEqual(dot.width, 33)
        XCTAssertEqual(dot.gray.filter { $0 < 128 }.isEmpty, false)
        let solid = SubtitleBitmap(width: 50, height: 30, rgba: [UInt8](repeating: 255, count: 50 * 30 * 4), x: 0, y: 0)
        XCTAssertNotNil(ImageSubtitlePreprocessor.ocrImage(for: imageCue([solid])))
    }
}
