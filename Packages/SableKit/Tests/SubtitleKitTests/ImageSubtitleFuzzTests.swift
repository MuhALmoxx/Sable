import XCTest
@testable import SubtitleKit

/// Damaged input must only ever be skipped or make the reader throw: no crash, no hang, no absurd
/// allocation. Deterministic (fixed seeds). SABLE_FUZZ_SCALE=20 runs twenty times as many cases.
final class ImageSubtitleFuzzTests: XCTestCase {
    private static let scale = max(1, Int(ProcessInfo.processInfo.environment["SABLE_FUZZ_SCALE"] ?? "") ?? 1)

    /// Truncation, bit flips, overwritten, inserted and removed bytes.
    private func damage(_ bytes: [UInt8], using generator: inout SplitMix64) -> [UInt8] {
        var out = bytes
        guard !out.isEmpty else { return out }
        for _ in 0..<Int.random(in: 1...3, using: &generator) {
            guard !out.isEmpty else { break }
            switch Int.random(in: 0..<7, using: &generator) {
            case 0:
                out.removeLast(Int.random(in: 1...out.count, using: &generator))
            case 1, 2:
                for _ in 0..<Int.random(in: 1...8, using: &generator) {
                    out[Int.random(in: 0..<out.count, using: &generator)] ^= UInt8(1) << UInt8.random(in: 0..<8, using: &generator)
                }
            case 3:
                // Headers are where damage hurts most.
                let i = Int.random(in: 0..<min(out.count, 48), using: &generator)
                out[i] = UInt8.random(in: 0...255, using: &generator)
            case 4:
                let i = Int.random(in: 0..<out.count, using: &generator)
                let n = min(out.count - i, Int.random(in: 1...16, using: &generator))
                for k in i..<(i + n) { out[k] = [0x00, 0xFF, UInt8.random(in: 0...255, using: &generator)].randomElement(using: &generator)! }
            case 5:
                let i = Int.random(in: 0...out.count, using: &generator)
                out.insert(contentsOf: (0..<Int.random(in: 1...6, using: &generator)).map { _ in UInt8.random(in: 0...255, using: &generator) }, at: i)
            default:
                let i = Int.random(in: 0..<out.count, using: &generator)
                out.removeSubrange(i..<min(out.count, i + Int.random(in: 1...6, using: &generator)))
            }
        }
        return out
    }

    private func check(_ cue: DecodedImageCue, _ context: @autoclosure () -> String) {
        XCTAssertGreaterThan(cue.end, cue.start, context())
        XCTAssertFalse(cue.bitmaps.isEmpty, context())
        var pixels = 0
        for bitmap in cue.bitmaps {
            XCTAssertTrue(bitmap.width > 0 && bitmap.width <= 4096 && bitmap.height > 0 && bitmap.height <= 2160, context())
            XCTAssertEqual(bitmap.rgba.count, bitmap.width * bitmap.height * 4, context())
            pixels += bitmap.width * bitmap.height
        }
        XCTAssertLessThanOrEqual(pixels, 4096 * 2160, context())
    }

    private func frames(ofFixtureTrack codec: ImageSubtitleCodec) throws -> [MatroskaRawFrame] {
        let number = try ImageFixtureManifest.load().track(codec).trackNumber
        let reader = try MatroskaReader(url: Fixtures.url(ImageFixture.unitFile))
        let track = try XCTUnwrap(reader.readTracks().first { $0.number == number })
        var frames: [MatroskaRawFrame] = []
        try reader.scanFrames(targets: [number: track], progress: nil, isCancelled: { false }) { _, frame in frames.append(frame) }
        return frames
    }

    // MARK: Packets

    func testPGSDecoderSurvivesDamagedPackets() throws {
        let small: [[UInt8]] = [[2, 1, 1, 0], [2, 1, 1, 1], [2, 2, 0, 3]]
        let wide: [[UInt8]] = (0..<12).map { (y: Int) -> [UInt8] in (0..<300).map { (x: Int) -> UInt8 in UInt8((x / 9 + y / 3) % 4) } }
        func update(_ opacity: Double) -> [UInt8] {
            PGS.presentation([.init(id: 0, x: 1, y: 2)], state: PGS.normal, paletteUpdate: true) + PGS.palette(PGS.greys(opacity: opacity)) + PGS.end
        }
        let cropped = PGS.presentation([.init(id: 0, x: 9, y: 9, forced: true, crop: (1, 1, 100, 5)), .init(id: 1, x: 0, y: 0)])
            + PGS.window() + PGS.palette(PGS.greys()) + PGS.object(0, rows: wide, parts: 3).flatMap { $0 } + PGS.object(1, rows: small).flatMap { $0 } + PGS.end
        let streams: [[[UInt8]]] = [
            [PGS.show(small), PGS.clear()],
            [PGS.show(small, palette: PGS.greys(opacity: 0.3)), update(0.6), update(1), update(0), PGS.clear()],
            [cropped, PGS.show(small, state: PGS.acquisitionPoint), PGS.clear()],
            [PGS.presentation([]) + PGS.palette(PGS.greys()) + PGS.object(0, rows: wide).flatMap { $0 } + PGS.end,
             PGS.presentation([.init(id: 0, x: 0, y: 0)], state: PGS.normal) + PGS.end, PGS.show(wide), PGS.clear()],
        ]
        var generator = SplitMix64(seed: 0x5AB1E)
        var cues = 0, skipped = 0
        for round in 0..<(4000 * Self.scale) {
            let stream = streams[round % streams.count]
            let decoder = PGSDecoder()
            for (i, packet) in stream.enumerated() {
                let bytes = Bool.random(using: &generator) ? damage(packet, using: &generator) : packet
                try decoder.decode(packet: bytes, start: Double(i), duration: Bool.random(using: &generator) ? 0.5 : nil) {
                    check($0, "PGS round \(round)")
                    cues += 1
                }
            }
            try decoder.finish(streamEnd: nil) {
                check($0, "PGS round \(round)")
                cues += 1
            }
            skipped += decoder.skippedPackets
        }
        // Both happen: damage is noticed, and what is intact still decodes.
        XCTAssertGreaterThan(cues, 1000)
        XCTAssertGreaterThan(skipped, 1000)
    }

    func testVobSubDecoderSurvivesDamagedPackets() throws {
        let rows: [[UInt8]] = (0..<10).map { (y: Int) -> [UInt8] in (0..<40).map { (x: Int) -> UInt8 in UInt8((x / 3 + y) % 4) } }
        let fade = SPU.packet(rows: rows, sequences: [
            .init(date: 0, commands: SPU.colours([0, 1, 2, 3]) + SPU.alpha([0, 2, 2, 2]) + SPU.area(x: 10, y: 20, width: 40, height: 10) + SPU.start),
            .init(date: 4, commands: SPU.alpha([0, 15, 15, 15])),
            .init(date: 9, commands: [0x07, 0x00, 0x04, 0x11, 0x22]),
            .init(date: 200, commands: SPU.stop),
        ])
        let units = [SPU.picture(rows, stopDate: 100), SPU.picture(rows, forced: true), fade,
                     SPU.packet(rows: [[0]], sequences: [.init(date: 5, commands: SPU.stop)], addOffsets: false)]
        var generator = SplitMix64(seed: 0xD7D)
        var cues = 0, skipped = 0
        for round in 0..<(6000 * Self.scale) {
            let decoder = VobSubDecoder(codecPrivate: round % 7 == 0 ? damage(bytes(SPU.header), using: &generator) : bytes(SPU.header))
            for i in 0..<3 {
                let unit = units[Int.random(in: 0..<units.count, using: &generator)]
                let bytes = Bool.random(using: &generator) ? damage(unit, using: &generator) : unit
                try decoder.decode(packet: bytes, start: Double(i) * 2, duration: Bool.random(using: &generator) ? 1.5 : nil) {
                    check($0, "VobSub round \(round)")
                    cues += 1
                }
            }
            try decoder.finish(streamEnd: 7) {
                check($0, "VobSub round \(round)")
                cues += 1
            }
            skipped += decoder.skippedPackets
        }
        XCTAssertGreaterThan(cues, 1000)
        XCTAssertGreaterThan(skipped, 1000)
    }

    func testDecodersSurviveDamagedFixturePackets() throws {
        // The real packets ffmpeg wrote, damaged one at a time.
        var generator = SplitMix64(seed: 0xF1C7)
        for codec in ImageSubtitleCodec.allCases {
            let frames = try frames(ofFixtureTrack: codec)
            XCTAssertGreaterThan(frames.count, 8)
            let header = try MatroskaReader(url: Fixtures.url(ImageFixture.unitFile)).readTracks().first { ImageSubtitleCodec(matroskaCodecID: $0.codecID) == codec }?.codecPrivate
            for round in 0..<(60 * Self.scale) {
                let decoder: ImageSubtitlePacketDecoder = codec == .pgs ? PGSDecoder() : VobSubDecoder(codecPrivate: header.map { [UInt8]($0) })
                let victim = Int.random(in: 0..<frames.count, using: &generator)
                // A window of packets around the damaged one keeps the rounds short.
                for (i, frame) in frames.enumerated() where abs(i - victim) <= 2 {
                    let bytes = i == victim ? damage(frame.data, using: &generator) : frame.data
                    try decoder.decode(packet: bytes, start: frame.start, duration: frame.duration) { check($0, "\(codec) round \(round)") }
                }
                try decoder.finish(streamEnd: 40) { check($0, "\(codec) round \(round)") }
            }
        }
    }

    // MARK: Files

    func testReaderSurvivesDamagedFiles() throws {
        // Random truncations and bit flips of the whole fixture file: the reader throws or the
        // decoders skip, and whatever comes out is well-formed.
        let original = [UInt8](try Fixtures.data(ImageFixture.unitFile))
        let numbers = try ImageFixtureManifest.load().tracks.map(\.trackNumber)
        var generator = SplitMix64(seed: 0xB10B)
        var opened = 0, thrown = 0, cues = 0, skipped = 0
        for round in 0..<(40 * Self.scale) {
            var file = original
            switch round % 4 {
            case 0:
                file.removeLast(Int.random(in: 1..<file.count, using: &generator))
            case 1:
                for _ in 0..<Int.random(in: 1...40, using: &generator) {
                    file[Int.random(in: 0..<file.count, using: &generator)] ^= UInt8(1) << UInt8.random(in: 0..<8, using: &generator)
                }
            case 2:
                // Damage near the front: the EBML header, the track list, the first cluster.
                for _ in 0..<Int.random(in: 1...6, using: &generator) {
                    file[Int.random(in: 0..<min(file.count, 2500), using: &generator)] = UInt8.random(in: 0...255, using: &generator)
                }
            default:
                let i = Int.random(in: 0..<file.count, using: &generator)
                let n = min(file.count - i, Int.random(in: 1...3000, using: &generator))
                for k in i..<(i + n) { file[k] = UInt8.random(in: 0...255, using: &generator) }
                if Bool.random(using: &generator) { file.removeLast(Int.random(in: 1..<(file.count / 2), using: &generator)) }
            }
            let url = try temporaryFile(file)
            defer { try? FileManager.default.removeItem(at: url) }
            for number in numbers + [1, 2] {
                do {
                    let reader = try MatroskaReader(url: url)
                    opened += 1
                    let summary = try reader.decodeImageSubtitles(trackNumber: number) { cue in
                        check(DecodedImageCue(start: cue.start, end: cue.end, bitmaps: cue.bitmaps, canvasWidth: cue.canvasWidth,
                                              canvasHeight: cue.canvasHeight, isForced: cue.isForced), "file round \(round)")
                        cues += 1
                    }
                    XCTAssertLessThanOrEqual(summary.cueCount, 20_000)
                    skipped += summary.skippedPackets
                } catch {
                    thrown += 1
                }
            }
        }
        XCTAssertGreaterThan(opened, 0)
        XCTAssertGreaterThan(thrown, 0)
        XCTAssertGreaterThan(cues, 100)
        XCTAssertGreaterThan(skipped, 0)
    }

    // MARK: Pictures and text

    func testPreprocessorSurvivesArbitraryPictures() {
        var generator = SplitMix64(seed: 0xA11CE)
        for round in 0..<(600 * Self.scale) {
            // Mostly near each other, as on a screen; now and then anywhere at all.
            let spread = round % 10 == 0 ? 70_000 : 400
            var bitmaps: [SubtitleBitmap] = []
            for _ in 0..<Int.random(in: 0...3, using: &generator) {
                let width = Int.random(in: 1...48, using: &generator), height = Int.random(in: 1...32, using: &generator)
                var rgba = [UInt8](repeating: 0, count: width * height * 4)
                let palette = (0..<Int.random(in: 1...5, using: &generator)).map { _ in
                    [UInt8.random(in: 0...255, using: &generator), UInt8.random(in: 0...255, using: &generator),
                     UInt8.random(in: 0...255, using: &generator), [0, 0, 60, 128, 255, 255].randomElement(using: &generator)!]
                }
                let blocky = Bool.random(using: &generator)
                for y in 0..<height {
                    for x in 0..<width {
                        let pick = blocky ? (x / 5 + y / 4 * 3) % palette.count : Int.random(in: 0..<palette.count, using: &generator)
                        rgba.replaceSubrange(((y * width + x) * 4)..<((y * width + x) * 4 + 4), with: palette[pick])
                    }
                }
                if round % 50 == 0 { rgba.removeLast() } // inconsistent on purpose
                bitmaps.append(SubtitleBitmap(width: width, height: height, rgba: rgba,
                                              x: Int.random(in: -20...spread, using: &generator), y: Int.random(in: -20...spread, using: &generator)))
            }
            guard let image = ImageSubtitlePreprocessor.ocrImage(for: imageCue(bitmaps)) else { continue }
            XCTAssertEqual(image.gray.count, image.width * image.height, "round \(round)")
            XCTAssertTrue(image.width >= 33 && image.width <= 2400 && image.height >= 33 && image.height <= 2400, "round \(round): \(image.width) x \(image.height)")
            XCTAssertTrue(image.gray.contains { $0 < 128 }, "round \(round): a picture without any ink")
            XCTAssertEqual(image.value(0, 0), 255, "round \(round)")
        }
    }

    func testAssemblerSurvivesArbitraryText() {
        var generator = SplitMix64(seed: 0x7E57)
        let alphabet = Array("l|I'’ -_~.,;:!?…\n\r\t\"()♪#aeT1é漢ع\u{00A0}\u{200F}")
        for _ in 0..<(3000 * Self.scale) {
            var lines: [RecognizedTextLine] = []
            for _ in 0..<Int.random(in: 0...5, using: &generator) {
                let text = String((0..<Int.random(in: 0...12, using: &generator)).map { _ in alphabet.randomElement(using: &generator)! })
                func coordinate() -> Double {
                    [Double.random(in: -0.2...1.2, using: &generator), 0, 1, .nan, .infinity].randomElement(using: &generator)!
                }
                lines.append(RecognizedTextLine(text: text, minX: coordinate(), minY: coordinate(), maxX: coordinate(), maxY: coordinate(),
                                                confidence: Double.random(in: 0...1, using: &generator)))
            }
            for language in [LanguageCode.english, .arabic, nil] {
                let text = OCRTextAssembler.text(from: lines, language: language)
                XCTAssertFalse(text.hasPrefix(" ") || text.hasSuffix(" ") || text.contains("  ") || text.contains("\n\n"), "\"\(text)\"")
                XCTAssertFalse(text.contains("|"))
                XCTAssertEqual(OCRTextAssembler.cleaned(text, language: language), text)
            }
            let document = OCRTextAssembler.document(from: lines.map { (start: $0.minX, end: $0.maxX, text: $0.text) })
            XCTAssertEqual(document.cues.map(\.index), Array(0..<document.cues.count))
            XCTAssertTrue(document.cues.allSatisfy { !$0.text.isEmpty && $0.end >= $0.start })
        }
    }
}
