import XCTest
@testable import SubtitleKit

/// The VobSub decoder against hand-built subpicture units (Support/ImageSubtitleStreamBuilders.swift).
final class VobSubDecoderTests: XCTestCase {
    /// 6 x 5; every row differs, so swapped or shifted fields would show.
    private let rows: [[UInt8]] = [
        [1, 1, 1, 1, 1, 1],
        [2, 0, 0, 0, 0, 2],
        [0, 3, 3, 3, 3, 0],
        [1, 2, 3, 0, 1, 2],
        [0, 0, 0, 2, 2, 2],
    ]

    // MARK: Header

    func testIndexHeader() {
        let header = VobSubDecoder.parseHeader("""
        # VobSub index file, v7 (do not modify this line!)
        size: 720x576
        org: 0, 0
        scale: 100%, 100%
        alpha: 100%
        palette: 000000, f0f0f0, cccccc, 999999, 3333fa, 1111bb, fa3333, bb1111, 33fa33, 11bb11, fafa33, bbbb11, fa33fa, bb11bb, 33fafa, 11bbbb
        custom colors: OFF, tridx: 0000, colors: 000000, 000000, 000000, 000000
        langidx: 0
        """)
        XCTAssertEqual(header.width, 720)
        XCTAssertEqual(header.height, 576)
        XCTAssertEqual(header.palette.count, 16)
        XCTAssertEqual(header.palette[1], 0xF0F0F0)
        XCTAssertEqual(header.palette[4], 0x3333FA)
        XCTAssertEqual(header.palette[15], 0x11BBBB)

        // CRLF line ends, no spaces, upper case, a trailing NUL.
        let compact = VobSubDecoder.parseHeader("SIZE:1920X1080\r\nPalette:" + [String](repeating: "0A0B0C", count: 16).joined(separator: ",") + "\r\n\0")
        XCTAssertEqual(compact.width, 1920)
        XCTAssertEqual(compact.height, 1080)
        XCTAssertEqual(compact.palette, [UInt32](repeating: 0x0A0B0C, count: 16))

        // Nothing usable: PAL frame size and a grey ramp from black to white.
        for text in ["", "size: 0x0\npalette: 000000, zzzzzz", "size: 99999x99999\npalette: 000000, 111111, 222222"] {
            let fallback = VobSubDecoder.parseHeader(text)
            XCTAssertEqual(fallback.width, 720, text)
            XCTAssertEqual(fallback.height, 576, text)
            XCTAssertEqual(fallback.palette.first, 0x000000, text)
            XCTAssertEqual(fallback.palette[8], 0x888888, text)
            XCTAssertEqual(fallback.palette.last, 0xFFFFFF, text)
        }
    }

    // MARK: Pictures

    func testPictureWithBothFieldsColoursAndAlpha() throws {
        let unit = SPU.picture(rows, x: 120, y: 400, colours: [3, 7, 9, 12], alpha: [0, 15, 8, 1], stopDate: 176)
        let result = try SPU.decode([.init(time: 10, bytes: unit)])
        XCTAssertEqual(result.skipped, 0)
        XCTAssertEqual(result.cues.count, 1)
        let cue = try XCTUnwrap(result.cues.first)
        XCTAssertEqual(cue.canvasWidth, 720)
        XCTAssertEqual(cue.canvasHeight, 480)
        XCTAssertFalse(cue.isForced)
        let bitmap = try XCTUnwrap(cue.bitmaps.first)
        XCTAssertEqual([bitmap.width, bitmap.height, bitmap.x, bitmap.y], [6, 5, 120, 400])
        // (Fully transparent pixels carry no colour.)
        let colours: [[UInt8]] = [[0, 0, 0, 0], SPU.colour(7), SPU.colour(9, alpha: 8), SPU.colour(12, alpha: 1)]
        for (y, row) in rows.enumerated() {
            for (x, value) in row.enumerated() {
                XCTAssertEqual(bitmap.pixel(x, y), colours[Int(value)], "pixel \(x), \(y)")
            }
        }
        XCTAssertEqual(bitmap.pixel(0, 0), [112, 143, 7, 255])
        XCTAssertEqual(bitmap.pixel(1, 2), [192, 63, 12, 17])
    }

    func testRunLengthForms() throws {
        // Runs of every code length (1...3, 4...15, 16...63, 64...255 pixels) and "to the end of the line".
        var generator = SplitMix64(seed: 11)
        let width = 700
        var picture: [[UInt8]] = []
        for _ in 0..<9 {
            var row: [UInt8] = []
            while row.count < width {
                let run = [1, 2, 3, 4, 9, 15, 16, 40, 63, 64, 200, 255].randomElement(using: &generator)!
                row += [UInt8](repeating: UInt8.random(in: 0...3, using: &generator), count: run)
            }
            picture.append(Array(row.prefix(width)))
        }
        picture.append([UInt8](repeating: 2, count: width)) // one run longer than any code: needs "to the end"
        for fill in [true, false] {
            let packet = SPU.packet(rows: picture, sequences: [
                .init(date: 0, commands: SPU.colours([0, 1, 2, 3]) + SPU.alpha([15, 15, 15, 15])
                      + SPU.area(x: 0, y: 0, width: width, height: picture.count) + SPU.start),
            ], fillLineEnds: fill)
            XCTAssertLessThan(packet.count, 65536)
            let decoded = try XCTUnwrap(VobSubDecoder.decodePicture(packet, palette: VobSubDecoder.parseHeader(SPU.header).palette)?.bitmap)
            XCTAssertEqual(decoded.width, width)
            for (y, row) in picture.enumerated() {
                let got = (0..<width).map { UInt8(decoded.pixel($0, y)[2]) } // blue = the palette index
                XCTAssertEqual(got, row, "row \(y), fill \(fill)")
            }
        }
    }

    func testFieldsAreInterlaced() {
        // Top field = lines 0, 2, 4…; bottom field = lines 1, 3…
        var column = [UInt8](repeating: 0, count: 5)
        VobSubDecoder.decodeField([0x50, 0x60, 0x70], offset: 0, into: &column, width: 1, height: 5, firstLine: 0)
        VobSubDecoder.decodeField([0x70, 0x60], offset: 0, into: &column, width: 1, height: 5, firstLine: 1)
        XCTAssertEqual(column, [1, 3, 2, 2, 3])
        // Data that ends early leaves the rest untouched; nothing is written past the picture.
        var short = [UInt8](repeating: 0, count: 6)
        VobSubDecoder.decodeField([0xFF], offset: 0, into: &short, width: 3, height: 2, firstLine: 0)
        XCTAssertEqual(short, [3, 3, 3, 0, 0, 0])
        VobSubDecoder.decodeField([0x00, 0x01], offset: 9, into: &short, width: 3, height: 2, firstLine: 1)
        XCTAssertEqual(short, [3, 3, 3, 0, 0, 0])
    }

    func testMissingPaletteGivesGreys() throws {
        let unit = SPU.picture(rows, colours: [0, 15, 8, 4])
        let bitmap = try XCTUnwrap(SPU.decode([.init(time: 1, bytes: unit, duration: 1)], header: nil).cues.first?.bitmaps.first)
        XCTAssertEqual(bitmap.pixel(0, 0), [255, 255, 255, 255])
        XCTAssertEqual(bitmap.pixel(0, 1), [136, 136, 136, 255])
        XCTAssertEqual(bitmap.pixel(1, 2), [68, 68, 68, 255])
        XCTAssertEqual(bitmap.pixel(1, 1)[3], 0)
    }

    func testPictureOutsideTheDeclaredFrameWidensTheCanvas() throws {
        let cue = try XCTUnwrap(SPU.decode([.init(time: 1, bytes: SPU.picture(rows, x: 716, y: 478), duration: 1)]).cues.first)
        XCTAssertEqual(cue.canvasWidth, 722)
        XCTAssertEqual(cue.canvasHeight, 483)
    }

    // MARK: Control sequences

    func testStartAndStopDelays() throws {
        // Delays count in 1024/90000 s after the block's timestamp.
        let unit = SPU.picture(rows, startDate: 44, stopDate: 264)
        let cue = try XCTUnwrap(SPU.decode([.init(time: 20, bytes: unit, duration: 9)]).cues.first)
        XCTAssertEqual(cue.start, 20 + 44 * 1024.0 / 90000, accuracy: 1e-9)
        XCTAssertEqual(cue.end, 20 + 264 * 1024.0 / 90000, accuracy: 1e-9)
    }

    func testForcedStart() throws {
        XCTAssertEqual(try SPU.decode([.init(time: 1, bytes: SPU.picture(rows, stopDate: 100, forced: true))]).cues.first?.isForced, true)
        XCTAssertEqual(try SPU.decode([.init(time: 1, bytes: SPU.picture(rows, stopDate: 100))]).cues.first?.isForced, false)
    }

    func testMostOpaqueLookOfAFadeIsUsed() throws {
        // Shown transparent, faded in over two changes (the second also changes a colour), faded
        // out again, then stopped; a change after the stop does not count.
        let unit = SPU.packet(rows: rows, sequences: [
            .init(date: 0, commands: SPU.colours([0, 1, 2, 3]) + SPU.alpha([0, 0, 0, 0])
                  + SPU.area(x: 10, y: 20, width: 6, height: 5) + SPU.start),
            .init(date: 4, commands: SPU.alpha([0, 6, 6, 6])),
            .init(date: 8, commands: SPU.colours([0, 5, 2, 3]) + SPU.alpha([0, 15, 14, 13])),
            .init(date: 200, commands: SPU.alpha([0, 3, 3, 3])),
            .init(date: 204, commands: SPU.stop),
            .init(date: 208, commands: SPU.alpha([15, 15, 15, 15])),
        ])
        let result = try SPU.decode([.init(time: 5, bytes: unit)])
        XCTAssertEqual(result.cues.count, 1)
        let cue = try XCTUnwrap(result.cues.first)
        XCTAssertEqual(cue.start, 5)
        XCTAssertEqual(cue.end, 5 + 204 * 1024.0 / 90000, accuracy: 1e-9)
        let bitmap = cue.bitmaps[0]
        XCTAssertEqual(bitmap.pixel(0, 0), SPU.colour(5))
        XCTAssertEqual(bitmap.pixel(0, 1), SPU.colour(2, alpha: 14))
        XCTAssertEqual(bitmap.pixel(1, 2), SPU.colour(3, alpha: 13))
        XCTAssertEqual(bitmap.pixel(1, 1)[3], 0)
    }

    func testColoursSetBeforeTheStartCommandAndColourContrastChanges() throws {
        // Set-up in one sequence, the start in a later one; command 07 (changes inside the
        // picture, used for karaoke) is skipped over.
        let unit = SPU.packet(rows: rows, sequences: [
            .init(date: 0, commands: SPU.colours([0, 4, 5, 6]) + SPU.alpha([0, 15, 15, 15]) + SPU.area(x: 0, y: 0, width: 6, height: 5)),
            .init(date: 10, commands: [0x07, 0x00, 0x06, 0xAA, 0xBB, 0xCC, 0xDD] + SPU.start),
            .init(date: 110, commands: SPU.stop),
        ])
        let cue = try XCTUnwrap(SPU.decode([.init(time: 0, bytes: unit)]).cues.first)
        XCTAssertEqual(cue.start, 10 * 1024.0 / 90000, accuracy: 1e-9)
        XCTAssertEqual(cue.end, 110 * 1024.0 / 90000, accuracy: 1e-9)
        XCTAssertEqual(cue.bitmaps[0].pixel(0, 0), SPU.colour(4))
    }

    // MARK: Durations

    func testDurationFromStopCommandThenBlockDurationThenNextPacket() throws {
        let result = try SPU.decode([
            .init(time: 10, bytes: SPU.picture(rows, stopDate: 88), duration: 7),   // stop command wins
            .init(time: 20, bytes: SPU.picture(rows), duration: 3),                 // block duration
            .init(time: 30, bytes: SPU.picture(rows)),                              // until the next packet
            .init(time: 34, bytes: SPU.picture(rows)),                              // …at most 10 s
            .init(time: 60, bytes: SPU.picture(rows)),                              // the last one: 5 s
        ])
        XCTAssertEqual(result.cues.map(\.start), [10, 20, 30, 34, 60])
        XCTAssertEqual(result.cues[0].end, 10 + 88 * 1024.0 / 90000, accuracy: 1e-9)
        XCTAssertEqual(result.cues.dropFirst().map(\.end), [23, 34, 44, 65])
        XCTAssertEqual(result.skipped, 0)
    }

    func testLastPictureEndsWithTheFile() throws {
        let last = [SPU.Packet(time: 60, bytes: SPU.picture(rows))]
        XCTAssertEqual(try SPU.decode(last, streamEnd: 62).cues.map(\.end), [62])
        XCTAssertEqual(try SPU.decode(last, streamEnd: 900).cues.map(\.end), [70])
        XCTAssertEqual(try SPU.decode(last, streamEnd: 10).cues.map(\.end), [65])
    }

    func testAPictureEndsWhenTheNextOneAppears() throws {
        // The stop command lies after the next picture's start: on a DVD the new picture replaces it.
        let result = try SPU.decode([
            .init(time: 10, bytes: SPU.picture(rows, stopDate: 880)),
            .init(time: 12, bytes: SPU.picture(rows, startDate: 44, stopDate: 264)),
        ])
        XCTAssertEqual(result.cues.count, 2)
        XCTAssertEqual(result.cues[0].end, 12 + 44 * 1024.0 / 90000, accuracy: 1e-9)
        XCTAssertEqual(result.cues[1].start, 12 + 44 * 1024.0 / 90000, accuracy: 1e-9)
    }

    func testUnitThatShowsNothingEndsThePicture() throws {
        // A unit with only a stop command, and one whose pixels are all transparent.
        let stopOnly = SPU.packet(rows: [[0]], sequences: [.init(date: 22, commands: SPU.stop)], addOffsets: false)
        let transparent = SPU.picture(rows, alpha: [0, 0, 0, 0], stopDate: 50)
        let result = try SPU.decode([
            .init(time: 10, bytes: SPU.picture(rows)),
            .init(time: 12, bytes: stopOnly),
            .init(time: 20, bytes: SPU.picture(rows)),
            .init(time: 23, bytes: transparent),
            .init(time: 40, bytes: transparent),
        ])
        XCTAssertEqual(result.cues.map(\.start), [10, 20])
        XCTAssertEqual(result.cues[0].end, 12 + 22 * 1024.0 / 90000, accuracy: 1e-9)
        XCTAssertEqual(result.cues[1].end, 23)
        XCTAssertEqual(result.skipped, 0)
    }

    // MARK: Damage

    func testDamagedUnitsAreSkippedAndCounted() throws {
        let good = SPU.picture(rows, stopDate: 100)
        let palette = VobSubDecoder.parseHeader(SPU.header).palette
        XCTAssertNotNil(VobSubDecoder.decodePicture(good, palette: palette)?.bitmap)

        var damaged: [[UInt8]] = [[], [0x00], [0x00, 0x10, 0x00], [0, 0, 0, 0, 0, 0, 0, 0]]
        // Control offset before the data, behind the end, and at the very end.
        for offset in [0, 3, good.count, good.count - 2, 0xFFFF] {
            var unit = good
            unit[2] = UInt8(offset >> 8)
            unit[3] = UInt8(offset & 0xFF)
            damaged.append(unit)
        }
        // No display area, no field offsets, no commands at all.
        damaged.append(SPU.packet(rows: rows, sequences: [.init(date: 0, commands: SPU.start)]))
        damaged.append(SPU.packet(rows: rows, sequences: [.init(date: 0, commands: SPU.area(x: 0, y: 0, width: 6, height: 5) + SPU.start)], addOffsets: false))
        damaged.append(SPU.packet(rows: rows, sequences: [.init(date: 0, commands: [])], addOffsets: false))
        // An area that is inside out, and field offsets behind the end.
        damaged.append(SPU.packet(rows: rows, sequences: [.init(date: 0, commands: [0x05, 0x06, 0x40, 0x0A, 0x00, 0x00, 0x04] + SPU.start)]))
        damaged.append(SPU.packet(rows: rows, sequences: [.init(date: 0, commands: [0x06, 0xFF, 0xF0, 0xFF, 0xF8]
                                                               + SPU.area(x: 0, y: 0, width: 6, height: 5) + SPU.start)], addOffsets: false))
        for unit in damaged {
            XCTAssertNil(VobSubDecoder.decodePicture(unit, palette: palette), "\(unit.prefix(12))")
        }
        let result = try SPU.decode(damaged.map { .init(time: 1, bytes: $0) } + [.init(time: 5, bytes: good)])
        XCTAssertEqual(result.skipped, damaged.count)
        XCTAssertEqual(result.cues.map(\.start), [5])

        // Every truncation of a good unit either decodes (possibly with missing rows) or is skipped.
        for length in 0..<good.count {
            let cut = Array(good.prefix(length))
            if let picture = VobSubDecoder.decodePicture(cut, palette: palette), let bitmap = picture.bitmap {
                XCTAssertEqual(bitmap.rgba.count, bitmap.width * bitmap.height * 4)
            }
        }
    }

    func testAreaLargerThanTheDataAndLargerThanTheLimit() throws {
        // 12-bit coordinates allow 4096 x 4096: more than the limit, refused.
        let palette = VobSubDecoder.parseHeader(SPU.header).palette
        let tooTall = SPU.packet(rows: [[1]], sequences: [.init(date: 0, commands: [0x05, 0x00, 0x0F, 0xFF, 0x00, 0x0F, 0xFF] + SPU.start)])
        XCTAssertNil(VobSubDecoder.decodePicture(tooTall, palette: palette))
        // The largest allowed area with next to no pixel data: decoded, the missing rows stay empty.
        let wide = SPU.packet(rows: [[1, 1, 1]], sequences: [.init(date: 0, commands: SPU.area(x: 0, y: 0, width: 4095, height: 2160) + SPU.start)])
        let bitmap = try XCTUnwrap(VobSubDecoder.decodePicture(wide, palette: palette)?.bitmap)
        XCTAssertEqual([bitmap.width, bitmap.height], [4095, 2160])
        XCTAssertEqual(bitmap.rgba.count, 4095 * 2160 * 4)
        XCTAssertEqual(bitmap.pixel(0, 0), SPU.colour(1))
        XCTAssertEqual(bitmap.pixel(4094, 2159)[3], 0)
    }
}
