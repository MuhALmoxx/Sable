import XCTest
@testable import SubtitleKit

/// The PGS decoder against hand-built display sets (Support/ImageSubtitleStreamBuilders.swift).
final class PGSDecoderTests: XCTestCase {
    private let white: [UInt8] = [255, 255, 255, 255]
    private let black: [UInt8] = [0, 0, 0, 255]
    private let none: [UInt8] = [0, 0, 0, 0]

    /// 4 x 3: a white bar with a black frame on the left.
    private let small: [[UInt8]] = [
        [2, 1, 1, 0],
        [2, 1, 1, 1],
        [2, 2, 0, 3],
    ]
    private let other: [[UInt8]] = [[1, 2], [2, 1]]

    // MARK: Display sets

    func testDisplaySetBecomesACueThatEndsAtTheNextDisplaySet() throws {
        let result = try PGS.decode([
            .init(time: 1.0, bytes: PGS.show(small, x: 640, y: 900)),
            .init(time: 3.5, bytes: PGS.clear()),
        ])
        XCTAssertEqual(result.skipped, 0)
        XCTAssertEqual(result.cues.count, 1)
        let cue = try XCTUnwrap(result.cues.first)
        XCTAssertEqual(cue.start, 1.0)
        XCTAssertEqual(cue.end, 3.5)
        XCTAssertEqual(cue.canvasWidth, 1920)
        XCTAssertEqual(cue.canvasHeight, 1080)
        XCTAssertFalse(cue.isForced)
        XCTAssertEqual(cue.bitmaps.count, 1)
        let bitmap = cue.bitmaps[0]
        XCTAssertEqual([bitmap.width, bitmap.height, bitmap.x, bitmap.y], [4, 3, 640, 900])
        XCTAssertEqual(bitmap.rgba.count, 4 * 3 * 4)
        XCTAssertEqual(bitmap.pixel(0, 0), black)
        XCTAssertEqual(bitmap.pixel(1, 0), white)
        XCTAssertEqual(bitmap.pixel(3, 0), none)
        XCTAssertEqual(bitmap.pixel(3, 1), white)
        XCTAssertEqual(bitmap.pixel(1, 2), black)
        XCTAssertEqual(bitmap.pixel(2, 2), none)
        XCTAssertEqual(bitmap.pixel(3, 2), [255, 255, 255, 128]) // straight alpha: the colour is not darkened
    }

    func testOneSegmentPerBlockGivesTheSameCues() throws {
        // Older muxers store every segment in its own block.
        let segments: [[UInt8]] = [PGS.presentation([.init(id: 0, x: 10, y: 20)]), PGS.window(), PGS.palette(PGS.greys())]
            + PGS.object(0, rows: small) + [PGS.end]
        var packets = segments.map { PGS.Packet(time: 2.0, bytes: $0) }
        packets += [PGS.presentation([], state: PGS.normal), PGS.window(), PGS.end].map { PGS.Packet(time: 4.0, bytes: $0) }
        let split = try PGS.decode(packets)
        let whole = try PGS.decode([.init(time: 2.0, bytes: PGS.show(small, x: 10, y: 20)), .init(time: 4.0, bytes: PGS.clear())])
        XCTAssertEqual(split.cues.count, 1)
        XCTAssertEqual(split.cues[0].bitmaps, whole.cues[0].bitmaps)
        XCTAssertEqual(split.cues[0].start, 2.0)
        XCTAssertEqual(split.cues[0].end, 4.0)
        XCTAssertEqual(split.skipped, 0)
    }

    func testSegmentsWithTheSupFilePrefixAreAccepted() throws {
        func prefixed(_ segments: [[UInt8]]) -> [UInt8] {
            segments.flatMap { [0x50, 0x47, 0, 1, 2, 3, 0, 0, 0, 0] + $0 }
        }
        let show: [[UInt8]] = [PGS.presentation([.init(id: 0, x: 1, y: 2)]), PGS.window(), PGS.palette(PGS.greys())]
            + PGS.object(0, rows: small) + [PGS.end]
        let result = try PGS.decode([
            .init(time: 1, bytes: prefixed(show)),
            .init(time: 2, bytes: prefixed([PGS.presentation([], state: PGS.normal), PGS.end])),
        ])
        XCTAssertEqual(result.cues.count, 1)
        XCTAssertEqual(result.cues.first?.bitmaps.first?.pixel(1, 0), white)
        XCTAssertEqual(result.skipped, 0)
    }

    func testDisplaySetWithoutEndIsShownWhenTheNextOneStarts() throws {
        let unfinished = PGS.presentation([.init(id: 0, x: 0, y: 0)]) + PGS.palette(PGS.greys()) + PGS.object(0, rows: small).flatMap { $0 }
        let result = try PGS.decode([.init(time: 1, bytes: unfinished), .init(time: 2, bytes: PGS.clear())])
        XCTAssertEqual(result.cues.map(\.start), [1])
        XCTAssertEqual(result.cues.map(\.end), [2])
    }

    func testANewPictureEndsThePreviousCue() throws {
        // No clearing display set in between: the first cue ends where the second starts.
        let result = try PGS.decode([
            .init(time: 1.0, bytes: PGS.show(small)),
            .init(time: 2.5, bytes: PGS.show(other)),
            .init(time: 4.0, bytes: PGS.clear()),
        ])
        XCTAssertEqual(result.cues.count, 2)
        XCTAssertEqual(result.cues.map(\.start), [1.0, 2.5])
        XCTAssertEqual(result.cues.map(\.end), [2.5, 4.0])
        XCTAssertEqual(result.cues.map { $0.bitmaps[0].width }, [4, 2])
    }

    // MARK: Run-length data

    func testRunLengthForms() {
        let data: [UInt8] = [
            5,                      // one pixel of colour 5
            0x00, 0x03,             // 3 pixels of colour 0
            0x00, 0x83, 7,          // 3 pixels of colour 7
            0x00, 0x00,             // end of line
            0x00, 0x41, 0x00,       // 256 pixels of colour 0
            0x00, 0xC1, 0x04, 9,    // 260 pixels of colour 9
            0x00, 0x00,
            8, 8, 8, 8, 8, 8, 8, 8, // too long for the line: cut off
            0x00, 0x00,
            4,                      // short line: the rest stays 0
        ]
        let out = PGSDecoder.decodeRLE(data, width: 7, height: 5)
        XCTAssertEqual(Array(out[0..<7]), [5, 0, 0, 0, 7, 7, 7])
        XCTAssertEqual(Array(out[7..<14]), [0, 0, 0, 0, 0, 0, 0]) // the 256 transparent pixels fill the line; the rest is cut off
        XCTAssertEqual(Array(out[14..<21]), [8, 8, 8, 8, 8, 8, 8])
        XCTAssertEqual(Array(out[21..<28]), [4, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(Array(out[28..<35]), [0, 0, 0, 0, 0, 0, 0]) // missing line
        let wide = PGSDecoder.decodeRLE(data, width: 600, height: 2)
        XCTAssertEqual(wide[600 + 255], 0)
        XCTAssertEqual(wide[600 + 256], 9)
        XCTAssertEqual(wide[600 + 515], 9)
        XCTAssertEqual(wide[600 + 516], 0)
        // Nothing may be written outside the picture, whatever the data says.
        XCTAssertEqual(PGSDecoder.decodeRLE([0x00, 0xFF, 0xFF, 1, 1, 1, 1], width: 3, height: 1), [1, 1, 1])
        XCTAssertEqual(PGSDecoder.decodeRLE([0x00], width: 2, height: 2), [0, 0, 0, 0])
        XCTAssertEqual(PGSDecoder.decodeRLE([], width: 2, height: 1), [0, 0])
    }

    func testEncoderAndDecoderAgreeOnLongRuns() {
        var generator = SplitMix64(seed: 7)
        var rows: [[UInt8]] = []
        for _ in 0..<12 {
            var row: [UInt8] = []
            while row.count < 700 {
                let run = [1, 2, 3, 5, 63, 64, 65, 300].randomElement(using: &generator)!
                row += [UInt8](repeating: UInt8.random(in: 0...4, using: &generator), count: run)
            }
            rows.append(Array(row.prefix(700)))
        }
        XCTAssertEqual(PGSDecoder.decodeRLE(PGS.rle(rows), width: 700, height: 12), rows.flatMap { $0 })
    }

    func testObjectSplitOverSeveralSegments() throws {
        let rows: [[UInt8]] = (0..<40).map { (y: Int) -> [UInt8] in (0..<90).map { (x: Int) -> UInt8 in UInt8((x / 7 + y / 5) % 3) } }
        func stream(parts: Int, separateBlocks: Bool) -> [PGS.Packet] {
            let segments: [[UInt8]] = [PGS.presentation([.init(id: 0, x: 5, y: 6)]), PGS.window(), PGS.palette(PGS.greys())]
                + PGS.object(0, rows: rows, parts: parts) + [PGS.end]
            let shown = separateBlocks ? segments.map { PGS.Packet(time: 1, bytes: $0) } : [PGS.Packet(time: 1, bytes: segments.flatMap { $0 })]
            return shown + [PGS.Packet(time: 2, bytes: PGS.clear())]
        }
        let whole = try PGS.decode(stream(parts: 1, separateBlocks: false))
        XCTAssertEqual(whole.cues.count, 1)
        XCTAssertEqual(whole.cues[0].bitmaps[0].width, 90)
        XCTAssertEqual(whole.cues[0].bitmaps[0].pixel(7, 0), white)
        for (parts, separate) in [(2, false), (3, false), (5, true)] {
            let split = try PGS.decode(stream(parts: parts, separateBlocks: separate))
            XCTAssertEqual(split.cues.count, 1, "\(parts) parts")
            XCTAssertEqual(split.cues.first?.bitmaps, whole.cues[0].bitmaps, "\(parts) parts")
            XCTAssertEqual(split.skipped, 0)
        }
    }

    // MARK: Composition

    func testCroppedObject() throws {
        let rows: [[UInt8]] = [
            [1, 1, 1, 1, 1, 1, 1, 1],
            [1, 2, 2, 0, 1, 2, 1, 1],
            [1, 2, 0, 2, 1, 1, 2, 1],
            [1, 1, 1, 1, 1, 1, 1, 1],
        ]
        func cues(crop: (Int, Int, Int, Int)?) throws -> [DecodedImageCue] {
            let shown = PGS.presentation([.init(id: 0, x: 100, y: 200, crop: crop)]) + PGS.palette(PGS.greys())
                + PGS.object(0, rows: rows).flatMap { $0 } + PGS.end
            return try PGS.decode([.init(time: 1, bytes: shown), .init(time: 2, bytes: PGS.clear())]).cues
        }
        let cropped = try XCTUnwrap(cues(crop: (1, 1, 4, 2)).first?.bitmaps.first)
        XCTAssertEqual([cropped.width, cropped.height, cropped.x, cropped.y], [4, 2, 100, 200])
        XCTAssertEqual((0..<4).map { cropped.pixel($0, 0) }, [black, black, none, white])
        XCTAssertEqual((0..<4).map { cropped.pixel($0, 1) }, [black, none, black, white])
        // A crop that reaches outside the object is cut to it; one entirely outside shows nothing.
        let clamped = try XCTUnwrap(cues(crop: (6, 2, 50, 50)).first?.bitmaps.first)
        XCTAssertEqual([clamped.width, clamped.height], [2, 2])
        XCTAssertEqual(clamped.pixel(0, 0), black)
        XCTAssertTrue(try cues(crop: (8, 0, 4, 4)).isEmpty)
        XCTAssertEqual(try cues(crop: nil).first?.bitmaps.first?.width, 8)
    }

    func testSeveralObjectsBecomePicturesOrderedTopToBottom() throws {
        // Listed bottom one first, as some discs do.
        let shown = PGS.presentation([.init(id: 0, x: 300, y: 950), .init(id: 1, x: 500, y: 80, forced: true), .init(id: 2, x: 100, y: 950)])
            + PGS.palette(PGS.greys()) + PGS.object(0, rows: small).flatMap { $0 } + PGS.object(1, rows: other).flatMap { $0 }
            + PGS.object(2, rows: [[1]]).flatMap { $0 } + PGS.end
        let result = try PGS.decode([.init(time: 1, bytes: shown), .init(time: 2, bytes: PGS.clear())])
        let cue = try XCTUnwrap(result.cues.first)
        XCTAssertEqual(result.cues.count, 1)
        XCTAssertEqual(cue.bitmaps.map(\.y), [80, 950, 950])
        XCTAssertEqual(cue.bitmaps.map(\.x), [500, 100, 300])
        XCTAssertEqual(cue.bitmaps.map(\.width), [2, 1, 4])
        XCTAssertTrue(cue.isForced, "one forced picture makes the cue forced")
    }

    func testForcedFlag() throws {
        func forced(_ flag: Bool) throws -> Bool? {
            let shown = PGS.presentation([.init(id: 0, x: 0, y: 0, forced: flag)]) + PGS.palette(PGS.greys())
                + PGS.object(0, rows: small).flatMap { $0 } + PGS.end
            return try PGS.decode([.init(time: 1, bytes: shown), .init(time: 2, bytes: PGS.clear())]).cues.first?.isForced
        }
        XCTAssertEqual(try forced(true), true)
        XCTAssertEqual(try forced(false), false)
    }

    func testCanvasSizeComesFromThePresentationSegment() throws {
        let result = try PGS.decode([.init(time: 1, bytes: PGS.show(small, width: 1280, height: 720)),
                                     .init(time: 2, bytes: PGS.clear(width: 1280, height: 720))])
        XCTAssertEqual(result.cues.first?.canvasWidth, 1280)
        XCTAssertEqual(result.cues.first?.canvasHeight, 720)
    }

    // MARK: Epochs

    func testObjectsAndPalettesLastUntilTheNextEpochStart() throws {
        // Loaded by a display set that shows nothing, shown later without being sent again.
        let load = PGS.presentation([]) + PGS.window() + PGS.palette(PGS.greys()) + PGS.object(0, rows: small).flatMap { $0 } + PGS.end
        let show = PGS.presentation([.init(id: 0, x: 40, y: 50)], state: PGS.normal) + PGS.window() + PGS.end
        let showAgain = PGS.presentation([.init(id: 0, x: 400, y: 50)], state: PGS.normal) + PGS.end
        // A new epoch forgets the object: showing it without sending it cannot be drawn.
        let stale = PGS.presentation([.init(id: 0, x: 40, y: 50)], state: PGS.epochStart) + PGS.palette(PGS.greys()) + PGS.end
        let result = try PGS.decode([
            .init(time: 0.5, bytes: load),
            .init(time: 1.0, bytes: show),
            .init(time: 2.0, bytes: PGS.clear()),
            .init(time: 3.0, bytes: showAgain),
            .init(time: 4.0, bytes: PGS.clear()),
            .init(time: 5.0, bytes: stale),
            .init(time: 6.0, bytes: PGS.clear()),
        ])
        XCTAssertEqual(result.cues.map(\.start), [1.0, 3.0])
        XCTAssertEqual(result.cues.map(\.end), [2.0, 4.0])
        XCTAssertEqual(result.cues.map { $0.bitmaps[0].x }, [40, 400])
        XCTAssertEqual(result.cues[0].bitmaps[0].pixel(1, 0), white)
        XCTAssertEqual(result.skipped, 1)
    }

    func testAcquisitionPointAndEpochContinueKeepTheEpoch() throws {
        // Both may rely on what the epoch already holds (here: the palette).
        for state in [PGS.acquisitionPoint, 0xC0] {
            let again = PGS.presentation([.init(id: 0, x: 0, y: 0)], state: state) + PGS.object(0, rows: other).flatMap { $0 } + PGS.end
            let result = try PGS.decode([
                .init(time: 1, bytes: PGS.show(small)),
                .init(time: 2, bytes: PGS.clear()),
                .init(time: 3, bytes: again),
                .init(time: 4, bytes: PGS.clear()),
            ])
            XCTAssertEqual(result.cues.map(\.start), [1, 3])
            XCTAssertEqual(result.cues.last?.bitmaps.first?.pixel(0, 0), white)
            XCTAssertEqual(result.skipped, 0)
        }
    }

    func testRedrawOfTheSamePictureIsTheSameCue() throws {
        // Sent again by an acquisition point, and again by a new epoch: still one subtitle.
        let result = try PGS.decode([
            .init(time: 1.0, bytes: PGS.show(small)),
            .init(time: 2.0, bytes: PGS.show(small, state: PGS.acquisitionPoint)),
            .init(time: 3.0, bytes: PGS.show(small, state: PGS.epochStart)),
            .init(time: 4.0, bytes: PGS.clear()),
            // …but not after it was cleared.
            .init(time: 5.0, bytes: PGS.show(small)),
            .init(time: 6.0, bytes: PGS.clear()),
        ])
        XCTAssertEqual(result.cues.map(\.start), [1.0, 5.0])
        XCTAssertEqual(result.cues.map(\.end), [4.0, 6.0])
    }

    func testMovedPictureIsTheSameCue() throws {
        let moved = PGS.presentation([.init(id: 0, x: 300, y: 300)], state: PGS.normal) + PGS.end
        let result = try PGS.decode([
            .init(time: 1, bytes: PGS.show(small, x: 100, y: 100)),
            .init(time: 2, bytes: moved),
            .init(time: 3, bytes: PGS.clear()),
        ])
        XCTAssertEqual(result.cues.count, 1)
        XCTAssertEqual(result.cues.first?.end, 3)
    }

    func testWipeIsOneCueButAnotherPartOfTheObjectIsAnother() throws {
        // One object holding two rows of text; cropping decides what is shown.
        let rows: [[UInt8]] = [
            [1, 1, 2, 2, 1, 1, 2, 2],
            [1, 2, 1, 2, 1, 2, 1, 2],
            [2, 2, 2, 2, 1, 1, 1, 1],
            [2, 1, 2, 1, 2, 1, 2, 1],
        ]
        func show(_ crop: (Int, Int, Int, Int), first: Bool = false) -> [UInt8] {
            var set = PGS.presentation([.init(id: 0, x: 50, y: 60, crop: crop)], state: first ? PGS.epochStart : PGS.normal)
            if first { set += PGS.palette(PGS.greys()) + PGS.object(0, rows: rows).flatMap { $0 } }
            return set + PGS.end
        }
        let result = try PGS.decode([
            // The upper row is uncovered from the left in three steps…
            .init(time: 1.0, bytes: show((0, 0, 2, 2), first: true)),
            .init(time: 1.1, bytes: show((0, 0, 5, 2))),
            .init(time: 1.2, bytes: show((0, 0, 8, 2))),
            // …then the lower row replaces it.
            .init(time: 3.0, bytes: show((0, 2, 8, 2))),
            .init(time: 5.0, bytes: PGS.clear()),
        ])
        XCTAssertEqual(result.cues.map(\.start), [1.0, 3.0])
        XCTAssertEqual(result.cues.map(\.end), [3.0, 5.0])
        XCTAssertEqual(result.cues.map { $0.bitmaps[0].width }, [8, 8])
        XCTAssertEqual(result.cues[0].bitmaps[0].pixel(7, 1), black)
        XCTAssertEqual(result.cues[1].bitmaps[0].pixel(7, 0), white)
        XCTAssertEqual(result.skipped, 0)
    }

    // MARK: Fades

    func testFadeIsOneCueWithItsMostOpaquePictures() throws {
        func update(_ opacity: Double, version: Int) -> [UInt8] {
            PGS.presentation([.init(id: 0, x: 100, y: 900)], state: PGS.normal, paletteUpdate: true)
                + PGS.palette(PGS.greys(opacity: opacity), version: version) + PGS.end
        }
        let result = try PGS.decode([
            .init(time: 10.00, bytes: PGS.show(small, palette: PGS.greys(opacity: 0.25))),
            .init(time: 10.04, bytes: update(0.5, version: 1)),
            .init(time: 10.08, bytes: update(1.0, version: 2)),
            .init(time: 12.00, bytes: update(0.5, version: 3)),
            .init(time: 12.04, bytes: update(0.0, version: 4)), // faded out: nothing is on screen from here
            .init(time: 12.50, bytes: PGS.clear()),
        ])
        XCTAssertEqual(result.cues.count, 1)
        let cue = try XCTUnwrap(result.cues.first)
        XCTAssertEqual(cue.start, 10.00)
        XCTAssertEqual(cue.end, 12.04)
        XCTAssertEqual(cue.bitmaps[0].pixel(1, 0), white)
        XCTAssertEqual(cue.bitmaps[0].pixel(0, 0), black)
        XCTAssertEqual(cue.bitmaps[0].maxAlpha, 255)
        XCTAssertEqual(result.skipped, 0)
    }

    func testFullyTransparentPictureIsNotACue() throws {
        let transparent = try PGS.decode([
            .init(time: 1, bytes: PGS.show(small, palette: PGS.greys(opacity: 0))),
            .init(time: 2, bytes: PGS.clear()),
        ])
        XCTAssertTrue(transparent.cues.isEmpty)
        XCTAssertEqual(transparent.skipped, 0)
        let empty = try PGS.decode([.init(time: 1, bytes: PGS.show([[0, 0], [0, 0]])), .init(time: 2, bytes: PGS.clear())])
        XCTAssertTrue(empty.cues.isEmpty)
    }

    // MARK: Colours

    func testColourMatrixFollowsTheCanvasHeight() throws {
        // The same red, coded for HD (BT.709) and for SD (BT.601).
        func colour(_ entry: PGS.Entry, height: Int) throws -> [UInt8] {
            let result = try PGS.decode([.init(time: 1, bytes: PGS.show([[1]], palette: [entry], width: 1920, height: height)),
                                         .init(time: 2, bytes: PGS.clear())])
            return try XCTUnwrap(result.cues.first?.bitmaps.first?.pixel(0, 0))
        }
        let hd = try colour((1, 63, 240, 102, 255), height: 1080)
        let sd = try colour((1, 81, 240, 90, 255), height: 480)
        for pixel in [hd, sd] {
            XCTAssertGreaterThanOrEqual(pixel[0], 252)
            XCTAssertLessThanOrEqual(pixel[1], 3)
            XCTAssertLessThanOrEqual(pixel[2], 3)
            XCTAssertEqual(pixel[3], 255)
        }
        // 600 lines and more count as HD.
        XCTAssertEqual(try colour((1, 63, 240, 102, 255), height: 600), hd)
        XCTAssertNotEqual(try colour((1, 63, 240, 102, 255), height: 576), hd)
        // Limited range: 16 is black, 235 is white, and values outside are clipped.
        XCTAssertEqual(PGSDecoder.rgb(y: 16, cr: 128, cb: 128, bt709: true).r, 0)
        XCTAssertEqual(PGSDecoder.rgb(y: 235, cr: 128, cb: 128, bt709: false).g, 255)
        XCTAssertEqual(PGSDecoder.rgb(y: 255, cr: 128, cb: 128, bt709: true).b, 255)
        XCTAssertEqual(PGSDecoder.rgb(y: 0, cr: 128, cb: 128, bt709: true).b, 0)
        XCTAssertEqual(try colour((1, 126, 128, 128, 77), height: 1080), [128, 128, 128, 77])
    }

    func testPaletteEntriesAddUpAndUndefinedOnesAreTransparent() throws {
        // Index 2 is defined by a second palette segment; index 9 by none.
        let shown = PGS.presentation([.init(id: 0, x: 0, y: 0)]) + PGS.palette([(1, 235, 128, 128, 255)])
            + PGS.palette([(2, 16, 128, 128, 200)], version: 1) + PGS.object(0, rows: [[1, 2, 9]]).flatMap { $0 } + PGS.end
        let bitmap = try XCTUnwrap(PGS.decode([.init(time: 1, bytes: shown), .init(time: 2, bytes: PGS.clear())]).cues.first?.bitmaps.first)
        XCTAssertEqual(bitmap.pixel(0, 0), white)
        XCTAssertEqual(bitmap.pixel(1, 0), [0, 0, 0, 200])
        XCTAssertEqual(bitmap.pixel(2, 0)[3], 0)
    }

    // MARK: Ends

    func testBlockDurationEndsACueWhenItComesFirst() throws {
        let result = try PGS.decode([
            .init(time: 1, bytes: PGS.show(small), duration: 2),
            .init(time: 5, bytes: PGS.show(other), duration: 10),
            .init(time: 6, bytes: PGS.clear()),
            .init(time: 7, bytes: PGS.show(small), duration: 1.5),
        ])
        XCTAssertEqual(result.cues.map(\.start), [1, 5, 7])
        XCTAssertEqual(result.cues.map(\.end), [3, 6, 8.5])
    }

    func testCueStillOpenAtTheEndOfTheStream() throws {
        let open = [PGS.Packet(time: 100, bytes: PGS.show(small))]
        XCTAssertEqual(try PGS.decode(open).cues.map(\.end), [105])
        XCTAssertEqual(try PGS.decode(open, streamEnd: 102.5).cues.map(\.end), [102.5])
        XCTAssertEqual(try PGS.decode(open, streamEnd: 4000).cues.map(\.end), [105])
        XCTAssertEqual(try PGS.decode(open, streamEnd: 50).cues.map(\.end), [105], "a wrong file duration is ignored")
    }

    func testDisplaySetsAtTheSameTimeLeaveNoEmptyCue() throws {
        let result = try PGS.decode([
            .init(time: 1, bytes: PGS.show(small) + PGS.show(other)),
            .init(time: 2, bytes: PGS.clear()),
        ])
        XCTAssertEqual(result.cues.count, 1)
        XCTAssertEqual(result.cues.first?.bitmaps.first?.width, 2)
    }

    // MARK: Damage

    func testDamagedDataIsSkippedAndCounted() throws {
        let good = PGS.show(small)
        // Cut in the middle of the object segment.
        let truncated = try PGS.decode([.init(time: 1, bytes: Array(good.prefix(good.count - 9))), .init(time: 2, bytes: PGS.clear())])
        XCTAssertTrue(truncated.cues.isEmpty)
        XCTAssertGreaterThanOrEqual(truncated.skipped, 1)

        // Less run-length data than the object announces.
        let short = PGS.presentation([.init(id: 0, x: 0, y: 0)]) + PGS.palette(PGS.greys())
            + PGS.object(0, width: 4, height: 3, rle: PGS.rle(small), declaredLength: 500).flatMap { $0 } + PGS.end
        let shortResult = try PGS.decode([.init(time: 1, bytes: short), .init(time: 2, bytes: PGS.clear())])
        XCTAssertTrue(shortResult.cues.isEmpty)
        XCTAssertGreaterThanOrEqual(shortResult.skipped, 1)

        // Impossible sizes.
        for (width, height) in [(0, 3), (4, 0), (4097, 3), (4, 2161), (65535, 65535)] {
            let huge = PGS.presentation([.init(id: 0, x: 0, y: 0)]) + PGS.palette(PGS.greys())
                + PGS.object(0, width: width, height: height, rle: PGS.rle(small)).flatMap { $0 } + PGS.end
            let result = try PGS.decode([.init(time: 1, bytes: huge), .init(time: 2, bytes: PGS.clear())])
            XCTAssertTrue(result.cues.isEmpty, "\(width) x \(height)")
            XCTAssertGreaterThanOrEqual(result.skipped, 1, "\(width) x \(height)")
        }

        // No palette at all, a continuation without a beginning, an unknown segment, loose bytes.
        let noPalette = PGS.presentation([.init(id: 0, x: 0, y: 0)]) + PGS.object(0, rows: small).flatMap { $0 } + PGS.end
        XCTAssertEqual(try PGS.decode([.init(time: 1, bytes: noPalette), .init(time: 2, bytes: PGS.clear())]).skipped, 1)
        let orphan = PGS.segment(0x15, [0, 0, 0, 0x40, 1, 2, 3])
        XCTAssertEqual(try PGS.decode([.init(time: 1, bytes: orphan)]).skipped, 1)
        XCTAssertEqual(try PGS.decode([.init(time: 1, bytes: PGS.segment(0x99, [1, 2, 3]))]).skipped, 1)
        XCTAssertEqual(try PGS.decode([.init(time: 1, bytes: [0x16])]).skipped, 1)
        XCTAssertEqual(try PGS.decode([.init(time: 1, bytes: [0x16, 0xFF, 0xFF, 0, 1])]).skipped, 1)
        XCTAssertEqual(try PGS.decode([.init(time: 1, bytes: [])]).skipped, 0)

        // The stream goes on after damage.
        let after = try PGS.decode([
            .init(time: 1, bytes: Array(good.prefix(40))),
            .init(time: 2, bytes: PGS.show(other)),
            .init(time: 3, bytes: PGS.clear()),
        ])
        XCTAssertEqual(after.cues.map(\.start), [2])
        XCTAssertGreaterThanOrEqual(after.skipped, 1)
    }

    func testOneLargePictureIsDecodedButAbsurdCompositionsAreNot() throws {
        // 4096 x 2160 is the largest picture; showing it twice in one display set goes over the
        // limit for one cue, so only the first is drawn.
        let row: [UInt8] = [0x00, 0xD0, 0x00, 1, 0x00, 0x00] // 4096 x colour 1, end of line
        let rle = [UInt8]((0..<2160).flatMap { _ in row })
        let shown = PGS.presentation([.init(id: 0, x: 0, y: 0), .init(id: 0, x: 0, y: 0)], width: 4096, height: 2160)
            + PGS.palette(PGS.greys()) + PGS.object(0, width: 4096, height: 2160, rle: rle).flatMap { $0 } + PGS.end
        let result = try PGS.decode([.init(time: 1, bytes: shown), .init(time: 2, bytes: PGS.clear(width: 4096, height: 2160))])
        XCTAssertEqual(result.cues.count, 1)
        XCTAssertEqual(result.cues.first?.bitmaps.count, 1)
        XCTAssertEqual(result.cues.first?.bitmaps.first?.width, 4096)
        XCTAssertEqual(result.cues.first?.bitmaps.first?.height, 2160)
        XCTAssertEqual(result.cues.first?.bitmaps.first?.pixel(4095, 2159), white)
    }
}
