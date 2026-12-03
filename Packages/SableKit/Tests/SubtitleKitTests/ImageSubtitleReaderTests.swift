import XCTest
@testable import SubtitleKit

/// `MatroskaReader.decodeImageSubtitles` on Matroska files built in the test: how blocks, their
/// times and their encodings reach the decoders.
final class ImageSubtitleReaderTests: XCTestCase {
    private let small: [[UInt8]] = [[2, 1, 1, 0], [2, 1, 1, 1], [2, 2, 0, 3]]
    private let rows: [[UInt8]] = [[1, 1, 1, 1], [2, 0, 0, 2], [0, 3, 3, 0]]

    private func pgsTrack(_ number: Int = 2, encodings: [[UInt8]] = []) -> MKVTrackSpec {
        MKVTrackSpec(number: number, codecID: "S_HDMV/PGS", language: "eng", name: "English", encodings: encodings)
    }

    private func vobsubTrack(_ number: Int = 3, codecID: String = "S_VOBSUB", encodings: [[UInt8]] = []) -> MKVTrackSpec {
        MKVTrackSpec(number: number, codecID: codecID, language: "eng", codecPrivate: bytes(SPU.header), encodings: encodings)
    }

    private func decode(_ file: [UInt8], track: Int) throws -> (cues: [ImageSubtitleCue], summary: ImageSubtitleSummary) {
        let reader = try MatroskaReader(url: temporaryFile(file))
        var cues: [ImageSubtitleCue] = []
        let summary = try reader.decodeImageSubtitles(trackNumber: track) { cues.append($0) }
        return (cues, summary)
    }

    // MARK: Codecs

    func testCodecMapping() {
        XCTAssertEqual(ImageSubtitleCodec(matroskaCodecID: "S_HDMV/PGS"), .pgs)
        XCTAssertEqual(ImageSubtitleCodec(matroskaCodecID: "s_hdmv/pgs"), .pgs)
        XCTAssertEqual(ImageSubtitleCodec(matroskaCodecID: "S_VOBSUB"), .vobsub)
        XCTAssertEqual(ImageSubtitleCodec(matroskaCodecID: "S_VobSub"), .vobsub)
        XCTAssertEqual(ImageSubtitleCodec(matroskaCodecID: "S_VOBSUB/ZLIB"), .vobsub)
        for other in ["S_DVBSUB", "S_TEXT/UTF8", "S_TEXT/ASS", "S_HDMV/TEXTST", "S_IMAGE/BMP", "V_MPEG4/ISO/AVC", "A_AAC", ""] {
            XCTAssertNil(ImageSubtitleCodec(matroskaCodecID: other), other)
        }
        XCTAssertEqual(ImageSubtitleCodec.allCases, [.pgs, .vobsub])
        XCTAssertEqual(ImageSubtitleCodec.pgs.displayName, "PGS")
        XCTAssertEqual(ImageSubtitleCodec.vobsub.displayName, "VobSub")
        XCTAssertEqual(ImageSubtitleCodec.pgs.rawValue, "pgs")
        XCTAssertEqual(ImageSubtitleCodec.vobsub.rawValue, "vobsub")
        // What the track lists say about these codecs has not changed.
        XCTAssertEqual(MatroskaCodec.subtitleKind(forCodecID: "S_HDMV/PGS"), .image)
        XCTAssertEqual(MatroskaCodec.subtitleKind(forCodecID: "S_VOBSUB"), .image)
        XCTAssertEqual(MatroskaCodec.displayName(forCodecID: "S_HDMV/PGS"), "PGS · image")
        XCTAssertEqual(MatroskaCodec.displayName(forCodecID: "S_VOBSUB"), "VobSub · image")
    }

    // MARK: Blocks and times

    func testSimpleBlocksBlockGroupsAndTimestampScale() throws {
        // Ticks of 0.5 ms; the PGS track as SimpleBlocks, the VobSub track as BlockGroups.
        let file = MKV.file([
            MKV.info(timestampScale: 500_000, duration: 40_000),
            MKV.tracks([MKV.videoTrack, pgsTrack(), vobsubTrack(), MKV.srtTrack(4)]),
            MKV.cluster(timestamp: 2000, [
                MKV.simpleBlock(track: 1, timestamp: 0, [UInt8](repeating: 0xAB, count: 300)),
                MKV.simpleBlock(track: 2, timestamp: 0, PGS.show(small, x: 7, y: 8)),
                MKV.blockGroup(track: 3, timestamp: 1000, SPU.picture(rows), duration: 3000),
                MKV.blockGroup(track: 4, timestamp: 1000, bytes("Text"), duration: 1000),
                MKV.simpleBlock(track: 2, timestamp: 5000, PGS.clear()),
            ]),
            MKV.cluster(timestamp: 20000, [
                MKV.blockGroup(track: 2, timestamp: -2000, PGS.show(small), duration: 1000),
                MKV.blockGroup(track: 3, timestamp: 0, SPU.picture(rows, stopDate: 88), duration: nil),
                MKV.simpleBlock(track: 2, timestamp: 4000, PGS.clear()),
            ]),
        ])
        let pgs = try decode(file, track: 2)
        XCTAssertEqual(pgs.summary, ImageSubtitleSummary(cueCount: 2, skippedPackets: 0))
        XCTAssertEqual(pgs.cues.map(\.index), [0, 1])
        XCTAssertEqual(pgs.cues.map(\.start), [1.0, 9.0])
        XCTAssertEqual(pgs.cues.map(\.end), [3.5, 9.5], "the second ends with its BlockDuration, before the clearing set")
        XCTAssertEqual(pgs.cues[0].bitmaps.count, 1)
        XCTAssertEqual([pgs.cues[0].bitmaps[0].x, pgs.cues[0].bitmaps[0].y], [7, 8])
        XCTAssertEqual(pgs.cues[0].canvasHeight, 1080)

        let vobsub = try decode(file, track: 3)
        XCTAssertEqual(vobsub.summary, ImageSubtitleSummary(cueCount: 2, skippedPackets: 0))
        XCTAssertEqual(vobsub.cues.map(\.start), [1.5, 10.0])
        XCTAssertEqual(vobsub.cues[0].end, 3.0)
        XCTAssertEqual(vobsub.cues[1].end, 10 + 88 * 1024.0 / 90000, accuracy: 1e-9)
        XCTAssertEqual(vobsub.cues[0].canvasWidth, 720)
        XCTAssertEqual(vobsub.cues[0].canvasHeight, 480)
        XCTAssertEqual(vobsub.cues[0].bitmaps[0].pixel(0, 0), SPU.colour(1))
    }

    func testUnknownSizeClustersAndSegment() throws {
        let file = MKV.file(unknownSegmentSize: true, [
            MKV.tracks([pgsTrack()]),
            MKV.cluster(timestamp: 1000, [MKV.simpleBlock(track: 2, timestamp: 0, PGS.show(small))], unknownSize: true),
            MKV.cluster(timestamp: 3000, [MKV.simpleBlock(track: 2, timestamp: 0, PGS.clear())], unknownSize: true),
        ])
        let result = try decode(file, track: 2)
        XCTAssertEqual(result.cues.map(\.start), [1])
        XCTAssertEqual(result.cues.map(\.end), [3])
    }

    func testLacedBlocks() throws {
        // The segments of one display set as the frames of a laced block, in each lacing.
        let head = PGS.presentation([.init(id: 0, x: 0, y: 0)]) + PGS.window() + PGS.palette(PGS.greys())
        let middle = PGS.object(0, rows: small).flatMap { $0 }
        let tail = PGS.end
        var blocks: [[UInt8]] = []
        // Xiph: frame count - 1, then the sizes of all frames but the last.
        blocks.append(MKV.simpleBlock(track: 2, timestamp: 0, [2, UInt8(head.count), UInt8(middle.count)] + head + middle + tail, flags: 0x82))
        blocks.append(MKV.simpleBlock(track: 2, timestamp: 1000, PGS.clear()))
        // EBML: first size, then signed differences.
        let delta = middle.count - head.count
        blocks.append(MKV.simpleBlock(track: 2, timestamp: 2000,
                                      [2] + EBML.vint(UInt64(head.count)) + [UInt8(0x80 | (delta + 63))] + head + middle + tail, flags: 0x86))
        blocks.append(MKV.simpleBlock(track: 2, timestamp: 3000, PGS.clear()))
        // Fixed size: two frames of equal length (a display set each, the second one clearing).
        let show = PGS.show(small)
        let clear = PGS.clear() + PGS.segment(0x17, [UInt8](repeating: 0, count: show.count - PGS.clear().count - 3))
        XCTAssertEqual(show.count, clear.count)
        blocks.append(MKV.simpleBlock(track: 2, timestamp: 4000, PGS.show(small)))
        blocks.append(MKV.simpleBlock(track: 2, timestamp: 5000, [1] + clear + show, flags: 0x84))
        blocks.append(MKV.simpleBlock(track: 2, timestamp: 6000, PGS.clear()))
        XCTAssertTrue((-63...63).contains(delta))
        let result = try decode(MKV.file([MKV.tracks([pgsTrack()]), MKV.cluster(timestamp: 0, blocks)]), track: 2)
        XCTAssertEqual(result.cues.map(\.start), [0, 2, 4, 5])
        XCTAssertEqual(result.cues.map(\.end), [1, 3, 5, 6])
        XCTAssertEqual(result.summary.skippedPackets, 0)
        XCTAssertEqual(Set(result.cues.map { $0.bitmaps[0].rgba }).count, 1)
    }

    // MARK: Content encodings

    func testZlibCompressedAndHeaderStrippedBlocks() throws {
        let show = PGS.show(small)
        let clear = PGS.clear()
        let zlib = MKV.file([
            MKV.tracks([pgsTrack(encodings: [MKV.zlibEncoding()])]),
            MKV.cluster(timestamp: 0, [
                MKV.simpleBlock(track: 2, timestamp: 100, zlibStored(show)),
                MKV.simpleBlock(track: 2, timestamp: 900, zlibStored(clear)),
            ]),
        ])
        let fromZlib = try decode(zlib, track: 2)
        XCTAssertEqual(fromZlib.cues.map(\.start), [0.1])
        XCTAssertEqual(fromZlib.cues.map(\.end), [0.9])

        // Both blocks start with the presentation segment's type and the high byte of its size.
        XCTAssertEqual(Array(show.prefix(2)), [0x16, 0x00])
        let stripped = MKV.file([
            MKV.tracks([pgsTrack(encodings: [MKV.headerStripping([0x16, 0x00])])]),
            MKV.cluster(timestamp: 0, [
                MKV.simpleBlock(track: 2, timestamp: 100, Array(show.dropFirst(2))),
                MKV.simpleBlock(track: 2, timestamp: 900, Array(clear.dropFirst(2))),
            ]),
        ])
        let fromStripped = try decode(stripped, track: 2)
        XCTAssertEqual(fromStripped.cues.map(\.bitmaps), fromZlib.cues.map(\.bitmaps))
        XCTAssertEqual(fromStripped.summary, ImageSubtitleSummary(cueCount: 1, skippedPackets: 0))
    }

    func testVobSubBlocksCompressedByRealZlib() throws {
        // What mkvmerge writes for DVD subtitles: every block deflated. This unit was compressed by
        // Python's zlib (level 9; one dynamic-Huffman block). It shows a 160 x 24 pattern in all four
        // pixel values at (100, 400): value(x, y) = ((x / 3) * 7 + (y / 2) * 3 + (x * y) / 97) % 4,
        // with the palette colours 0...3, value 0 transparent, stopped after 176 * 1024 / 90000 s.
        let compressed = base64("eNp1kT+Lo1AUxc06O/WUUb/Esp8gU+3YrEkrKTLFViLsdFaBFJIihQQGCYvFpgiSQlhBpkghWFmkcAMWKWxSWFgE1sYihdlznwmZzOzy9L7z7p/34Pz4r/ynZP+/FddZs4yTSJ2TsLO6Sy0adVkIMg65h+DisFb2cVZv+/XGoiqOUZhVYVZ61FPoSU4DkBqVL8qkmkv9ZgdvHYYbS8TbdhbUAjpk1Nq1yjLSYN8+DFNHKvTYErf9KhTWSu691p3MOAyF2HJ3zkVUob2xtEJvMzFItNyTY+t9dAvdXCvn+K1c6mY88q+jfBXHhS63g8pfzGd9Q3Lz5b+P297kfvW0mD9PxxNFQ/5xhsyLf5XpctxbFvJFdhgCIWmcPhvfcEgGCGZChhMkACBGO4cxLBcsqRIIlwroMqjHpPt3znfyX4PH8Be53IvC1Ck9PCInBKJbC1FI31op9OYny8+/+Jvj9mZExsLqoPQarcH20pOjUIUeZIRg25fElKjYm1GovlYBSHUiH6ZBUaXy59MJgWBo5tPRaojxoCpPhjIAq6EqmGxL0ayJNm1u/pO7wxwKZC9sZu5izJDQggGWgO+TL9se815U7XTWG49eGKGTWj4+M0S4HVz4h1vupvWD/3x3c/zz8faeF1pu68j94h8+HP8CW3EZsw==")
        XCTAssertEqual(compressed.count, 499)
        let file = MKV.file([
            MKV.info(),
            MKV.tracks([vobsubTrack(encodings: [MKV.zlibEncoding()])]),
            MKV.cluster(timestamp: 0, [MKV.blockGroup(track: 3, timestamp: 1500, compressed, duration: 2500)]),
        ])
        let result = try decode(file, track: 3)
        XCTAssertEqual(result.summary, ImageSubtitleSummary(cueCount: 1, skippedPackets: 0))
        let cue = try XCTUnwrap(result.cues.first)
        XCTAssertEqual(cue.start, 1.5)
        XCTAssertEqual(cue.end, 1.5 + 176 * 1024.0 / 90000, accuracy: 1e-9)
        let bitmap = cue.bitmaps[0]
        XCTAssertEqual([bitmap.width, bitmap.height, bitmap.x, bitmap.y], [160, 24, 100, 400])
        var wrong = 0
        for y in 0..<24 {
            for x in 0..<160 {
                let value = ((x / 3) * 7 + (y / 2) * 3 + (x * y) / 97) % 4
                if bitmap.pixel(x, y) != (value == 0 ? [0, 0, 0, 0] : SPU.colour(value)) { wrong += 1 }
            }
        }
        XCTAssertEqual(wrong, 0)
    }

    func testObsoleteZlibCodecID() throws {
        // "S_VOBSUB/ZLIB": deflated packets without a ContentEncoding.
        let file = MKV.file([
            MKV.tracks([vobsubTrack(codecID: "S_VOBSUB/ZLIB")]),
            MKV.cluster(timestamp: 0, [
                MKV.blockGroup(track: 3, timestamp: 1000, zlibStored(SPU.picture(rows)), duration: 2000),
                MKV.blockGroup(track: 3, timestamp: 5000, SPU.picture(rows), duration: 1000), // not compressed: taken as it is
            ]),
        ])
        let result = try decode(file, track: 3)
        XCTAssertEqual(result.cues.map(\.start), [1, 5])
        XCTAssertEqual(result.cues.map(\.end), [3, 6])
    }

    func testDamagedCompressedBlockIsSkippedAndCounted() throws {
        var broken = zlibStored(PGS.show(small))
        broken[broken.count - 1] ^= 0xFF // checksum
        let file = MKV.file([
            MKV.tracks([pgsTrack(encodings: [MKV.zlibEncoding()])]),
            MKV.cluster(timestamp: 0, [
                MKV.simpleBlock(track: 2, timestamp: 100, broken),
                MKV.simpleBlock(track: 2, timestamp: 200, [0x78, 0x9C, 0xFF, 0xFF]),
                MKV.simpleBlock(track: 2, timestamp: 300, zlibStored(PGS.show(small))),
                MKV.simpleBlock(track: 2, timestamp: 900, zlibStored(PGS.clear())),
            ]),
        ])
        let result = try decode(file, track: 2)
        XCTAssertEqual(result.cues.map(\.start), [0.3])
        XCTAssertEqual(result.summary, ImageSubtitleSummary(cueCount: 1, skippedPackets: 2))
    }

    // MARK: Errors

    func testTracksThatCannotBeDecodedThrow() throws {
        let file = MKV.file([
            MKV.tracks([
                MKV.videoTrack,
                pgsTrack(2, encodings: [MKV.encryption()]),
                MKVTrackSpec(number: 3, codecID: "S_DVBSUB"),
                MKV.srtTrack(4),
                pgsTrack(5, encodings: [EBML.master(MKVID.contentEncoding, [
                    EBML.uint(MKVID.contentEncodingType, 0),
                    EBML.master(MKVID.contentCompression, [EBML.uint(MKVID.contentCompAlgo, 1)]), // bzlib
                ])]),
            ]),
            MKV.cluster(timestamp: 0, [MKV.simpleBlock(track: 2, timestamp: 0, PGS.show(small))]),
        ])
        let reader = try MatroskaReader(url: temporaryFile(file))
        func error(_ track: Int) -> ImageSubtitleError? {
            var result: ImageSubtitleError?
            XCTAssertThrowsError(try reader.decodeImageSubtitles(trackNumber: track) { _ in XCTFail("no cue expected") }) {
                result = $0 as? ImageSubtitleError
            }
            return result
        }
        XCTAssertEqual(error(2), .encrypted)
        XCTAssertEqual(error(3), .unsupportedCodec("S_DVBSUB"))
        XCTAssertEqual(error(4), .unsupportedCodec("S_TEXT/UTF8"))
        XCTAssertEqual(error(1), .unsupportedCodec("V_MPEG4/ISO/AVC"))
        XCTAssertEqual(error(5), .unsupportedCompression)
        XCTAssertEqual(error(9), .trackNotFound(9))
        for case let e? in [error(2), error(3), error(5), error(9)] {
            XCTAssertFalse((e.errorDescription ?? "").isEmpty)
        }
    }

    func testCancellationAndErrorsFromTheCallback() throws {
        var blocks: [[UInt8]] = []
        for i in 0..<50 {
            blocks.append(MKV.simpleBlock(track: 2, timestamp: Int16(i * 200), PGS.show(small)))
            blocks.append(MKV.simpleBlock(track: 2, timestamp: Int16(i * 200 + 100), PGS.clear()))
        }
        let reader = try MatroskaReader(url: temporaryFile(MKV.file([MKV.tracks([pgsTrack()]), MKV.cluster(timestamp: 0, blocks)])))

        // Cancelled before anything happens.
        XCTAssertThrowsError(try reader.decodeImageSubtitles(trackNumber: 2, isCancelled: { true }) { _ in XCTFail("no cue expected") }) {
            XCTAssertEqual($0 as? SubtitleError, .cancelled)
        }
        // Cancelled while a cue is being handled: no further cue is delivered.
        var cancelled = false
        var seen = 0
        XCTAssertThrowsError(try reader.decodeImageSubtitles(trackNumber: 2, isCancelled: { cancelled }) { cue in
            seen += 1
            if cue.index == 2 { cancelled = true }
        }) {
            XCTAssertEqual($0 as? SubtitleError, .cancelled)
        }
        XCTAssertEqual(seen, 3)
        // An error thrown by the callback comes out unchanged.
        struct Stop: Error {}
        seen = 0
        XCTAssertThrowsError(try reader.decodeImageSubtitles(trackNumber: 2) { _ in
            seen += 1
            throw Stop()
        }) {
            XCTAssertTrue($0 is Stop)
        }
        XCTAssertEqual(seen, 1)
        // The reader can be used again afterwards, and gives the same cues every time.
        var first: [ImageSubtitleCue] = [], second: [ImageSubtitleCue] = []
        XCTAssertEqual(try reader.decodeImageSubtitles(trackNumber: 2) { first.append($0) }.cueCount, 50)
        XCTAssertEqual(try reader.decodeImageSubtitles(trackNumber: 2) { second.append($0) }.cueCount, 50)
        XCTAssertEqual(first.map(\.index), Array(0..<50))
        XCTAssertEqual(first.map(\.start), second.map(\.start))
        XCTAssertEqual(first.map(\.bitmaps), second.map(\.bitmaps))
    }

    func testProgressRisesToOne() throws {
        var clusters: [[UInt8]] = []
        for i in 0..<40 {
            clusters.append(MKV.cluster(timestamp: UInt64(i * 1000), [
                MKV.simpleBlock(track: 1, timestamp: 0, [UInt8](repeating: 0, count: 2000)),
                MKV.simpleBlock(track: 2, timestamp: 0, PGS.show(small)),
                MKV.simpleBlock(track: 2, timestamp: 500, PGS.clear()),
            ]))
        }
        let reader = try MatroskaReader(url: temporaryFile(MKV.file([MKV.tracks([MKV.videoTrack, pgsTrack()])] + clusters)))
        var reported: [Double] = []
        let summary = try reader.decodeImageSubtitles(trackNumber: 2, progress: { reported.append($0) }) { _ in }
        XCTAssertEqual(summary.cueCount, 40)
        XCTAssertEqual(reported.first, 0)
        XCTAssertEqual(reported.last, 1)
        XCTAssertEqual(reported, reported.sorted())
        XCTAssertGreaterThan(reported.count, 10)
        XCTAssertTrue(reported.allSatisfy { $0 >= 0 && $0 <= 1 })
    }

    // MARK: Reading only what is needed

    func testOtherTracksPayloadsAreNotRead() throws {
        var clusters: [[UInt8]] = []
        for i in 0..<12 {
            clusters.append(MKV.cluster(timestamp: UInt64(i * 1000), [
                MKV.simpleBlock(track: 1, timestamp: 0, [UInt8](repeating: 0x5A, count: 400_000)),
                MKV.simpleBlock(track: 2, timestamp: 100, PGS.show(small)),
                MKV.simpleBlock(track: 3, timestamp: 150, SPU.picture(rows, stopDate: 44)),
                MKV.simpleBlock(track: 2, timestamp: 600, PGS.clear()),
            ]))
        }
        let file = MKV.file([MKV.info(), MKV.tracks([MKV.videoTrack, pgsTrack(), vobsubTrack()])] + clusters)
        XCTAssertGreaterThan(file.count, 4_800_000)
        let reader = try MatroskaReader(url: temporaryFile(file))
        XCTAssertEqual(try reader.decodeImageSubtitles(trackNumber: 2) { _ in }.cueCount, 12)
        XCTAssertEqual(try reader.decodeImageSubtitles(trackNumber: 3) { _ in }.cueCount, 12)
        XCTAssertLessThan(reader.io.bytesRead, 400_000, "the video blocks must be skipped with seeks")
    }

    func testATrackIsLimitedTo20000Cues() throws {
        // 20 050 pictures, each replacing the previous one.
        let palette = PGS.palette(PGS.greys())
        var clusters: [[UInt8]] = []
        var number = 0
        for c in 0..<401 {
            var blocks: [[UInt8]] = []
            for i in 0..<50 {
                let rows: [[UInt8]] = [[1, UInt8(1 + number % 2), UInt8(1 + number / 2 % 2)]]
                let set = PGS.presentation([.init(id: 0, x: number % 1000, y: 5)], width: 1920, height: 1080) + palette
                    + PGS.object(0, rows: rows).flatMap { $0 } + PGS.end
                blocks.append(MKV.simpleBlock(track: 2, timestamp: Int16(i * 100), set))
                number += 1
            }
            clusters.append(MKV.cluster(timestamp: UInt64(c * 5000), blocks))
        }
        let reader = try MatroskaReader(url: temporaryFile(MKV.file([MKV.tracks([pgsTrack()])] + clusters)))
        var last: ImageSubtitleCue?
        var count = 0
        let summary = try reader.decodeImageSubtitles(trackNumber: 2) { cue in
            XCTAssertEqual(cue.index, count)
            count += 1
            last = cue
        }
        XCTAssertEqual(summary.cueCount, 20_000)
        XCTAssertEqual(count, 20_000)
        XCTAssertEqual(last?.index, 19_999)
        XCTAssertEqual(try XCTUnwrap(last?.start), 1999.9, accuracy: 1e-6)
    }
}
