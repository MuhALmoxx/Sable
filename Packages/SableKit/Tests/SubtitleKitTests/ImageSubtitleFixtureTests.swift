import XCTest
@testable import SubtitleKit

/// The PGS and VobSub tracks ffmpeg muxed for Fixtures/make_image_subtitle_fixtures.py, against
/// the manifest that script wrote (night-roof.pgs.json).
final class ImageSubtitleFixtureTests: XCTestCase {
    func testTracks() throws {
        let manifest = try ImageFixtureManifest.load()
        XCTAssertEqual(manifest.tracks.map(\.codec), ["pgs", "vobsub"])
        XCTAssertEqual(manifest.tracks.map(\.trackNumber), [3, 4])
        XCTAssertEqual(manifest.tracks.map(\.name), ["English", "English (DVD)"])
        XCTAssertEqual(manifest.tracks.map(\.cues.count), [9, 9])

        let reader = try MatroskaReader(url: Fixtures.url(ImageFixture.unitFile))
        let tracks = try reader.readTracks()
        XCTAssertEqual(tracks.map(\.number), [3, 4])
        XCTAssertEqual(tracks.map(\.codecID), ["S_HDMV/PGS", "S_VOBSUB"])
        XCTAssertEqual(tracks.map(\.name), ["English", "English (DVD)"])
        XCTAssertEqual(tracks.map(\.language), [.english, .english])
        XCTAssertEqual(tracks.map(\.isDefault), [true, false])
        XCTAssertEqual(tracks.map(\.subtitleKind), [.image, .image])
        XCTAssertEqual(tracks.map { ImageSubtitleCodec(matroskaCodecID: $0.codecID) }, [.pgs, .vobsub])
        XCTAssertEqual(tracks.compactMap(\.subtitleTrackDescriptor).map(\.id), ["emb:mkv:3", "emb:mkv:4"])
        XCTAssertNil(tracks[0].codecPrivate)
        let header = String(decoding: try XCTUnwrap(tracks[1].codecPrivate), as: UTF8.self)
        XCTAssertTrue(header.contains("size: 720x480"), header)
        XCTAssertTrue(header.contains("palette:"), header)
        // Image tracks are still no text tracks.
        XCTAssertTrue(try reader.extractTextSubtitles(trackNumbers: [3, 4]).isEmpty)
    }

    func testPGSTrackMatchesTheManifest() throws {
        let truth = try ImageFixtureManifest.load().track(.pgs)
        let reader = try MatroskaReader(url: Fixtures.url(ImageFixture.unitFile))
        var cues: [ImageSubtitleCue] = []
        let summary = try reader.decodeImageSubtitles(trackNumber: truth.trackNumber) { cues.append($0) }
        XCTAssertEqual(summary, ImageSubtitleSummary(cueCount: truth.cues.count, skippedPackets: 0))
        XCTAssertEqual(cues.count, truth.cues.count)
        XCTAssertEqual(cues.map(\.index), Array(0..<truth.cues.count))
        for (cue, expected) in zip(cues, truth.cues) {
            let name = "cue \(cue.index) \"\(expected.text)\""
            XCTAssertEqual(cue.start, expected.start, accuracy: ImageFixture.frame, name)
            XCTAssertEqual(cue.end, expected.end, accuracy: ImageFixture.frame, name)
            XCTAssertEqual(cue.canvasWidth, truth.canvasWidth, name)
            XCTAssertEqual(cue.canvasHeight, truth.canvasHeight, name)
            XCTAssertFalse(cue.isForced, name)
            XCTAssertEqual(cue.bitmaps.map(\.width), expected.pictures.map(\.width), name)
            XCTAssertEqual(cue.bitmaps.map(\.height), expected.pictures.map(\.height), name)
            for bitmap in cue.bitmaps {
                XCTAssertEqual(bitmap.rgba.count, bitmap.width * bitmap.height * 4, name)
                // Text covers a good part of its picture, but never all of it.
                XCTAssertGreaterThan(bitmap.visiblePixelCount, bitmap.width * bitmap.height / 10, name)
                XCTAssertLessThan(bitmap.visiblePixelCount, bitmap.width * bitmap.height * 9 / 10, name)
                // Bottom-centred on the canvas.
                XCTAssertEqual(Double(bitmap.x) + Double(bitmap.width) / 2, Double(truth.canvasWidth) / 2, accuracy: 2, name)
                XCTAssertGreaterThan(bitmap.y, truth.canvasHeight * 3 / 4, name)
                XCTAssertLessThanOrEqual(bitmap.y + bitmap.height, truth.canvasHeight, name)
                // White fill and black outline, fully opaque somewhere.
                XCTAssertEqual(bitmap.maxAlpha, 255, name)
                let opaque = stride(from: 0, to: bitmap.rgba.count, by: 4).filter { bitmap.rgba[$0 + 3] == 255 }
                XCTAssertTrue(opaque.contains { bitmap.rgba[$0] == 255 && bitmap.rgba[$0 + 1] == 255 && bitmap.rgba[$0 + 2] == 255 }, name)
                XCTAssertTrue(opaque.contains { bitmap.rgba[$0] == 0 && bitmap.rgba[$0 + 1] == 0 && bitmap.rgba[$0 + 2] == 0 }, name)
            }
        }
        // Cue 3 (index 2) fades in over three palette updates: one cue, from the first step on,
        // with the fully opaque pictures. Cue 6 (index 5) has two pictures, listed bottom first in
        // the stream. Cue 5 (index 4) replaces cue 4 without a clearing display set and is
        // re-drawn after a second; cue 7's object is sent before it is shown.
        XCTAssertEqual(cues[2].start, 12.0, accuracy: 0.0005)
        XCTAssertEqual(cues[3].end, cues[4].start)
        XCTAssertEqual(cues[4].end, 19.4, accuracy: 0.0005)
        XCTAssertEqual(cues[5].bitmaps.count, 2)
        XCTAssertLessThan(cues[5].bitmaps[0].y, cues[5].bitmaps[1].y)
        XCTAssertEqual(cues[6].start, 25.5, accuracy: 0.0005)
        XCTAssertEqual(cues.filter { $0.bitmaps.count != 1 }.map(\.index), [5])
        // Presentation order, no overlaps.
        for (a, b) in zip(cues, cues.dropFirst()) { XCTAssertLessThanOrEqual(a.end, b.start) }
    }

    func testVobSubTrackMatchesTheManifest() throws {
        let truth = try ImageFixtureManifest.load().track(.vobsub)
        let reader = try MatroskaReader(url: Fixtures.url(ImageFixture.unitFile))
        var cues: [ImageSubtitleCue] = []
        let summary = try reader.decodeImageSubtitles(trackNumber: truth.trackNumber) { cues.append($0) }
        XCTAssertEqual(summary, ImageSubtitleSummary(cueCount: truth.cues.count, skippedPackets: 0))
        XCTAssertEqual(cues.map(\.index), Array(0..<truth.cues.count))
        for (cue, expected) in zip(cues, truth.cues) {
            let name = "cue \(cue.index) \"\(expected.text)\""
            XCTAssertEqual(cue.start, expected.start, accuracy: ImageFixture.frame, name)
            XCTAssertEqual(cue.end, expected.end, accuracy: ImageFixture.frame, name)
            XCTAssertEqual(cue.canvasWidth, truth.canvasWidth, name)
            XCTAssertEqual(cue.canvasHeight, truth.canvasHeight, name)
            XCTAssertFalse(cue.isForced, name)
            XCTAssertEqual(cue.bitmaps.count, 1, name)
            XCTAssertEqual(cue.bitmaps.map(\.width), expected.pictures.map(\.width), name)
            XCTAssertEqual(cue.bitmaps.map(\.height), expected.pictures.map(\.height), name)
            let bitmap = cue.bitmaps[0]
            XCTAssertEqual(bitmap.rgba.count, bitmap.width * bitmap.height * 4, name)
            // One row of this text is 22 to 30 pixels high (without or with descenders), two rows about 60.
            let rows = expected.text.split(separator: "\n").count
            XCTAssertTrue((20 * rows...36 * rows).contains(bitmap.height), "\(name): \(bitmap.width) x \(bitmap.height)")
            XCTAssertTrue((60...700).contains(bitmap.width), "\(name): \(bitmap.width) x \(bitmap.height)")
            XCTAssertEqual(Double(bitmap.x) + Double(bitmap.width) / 2, Double(truth.canvasWidth) / 2, accuracy: 3, name)
            XCTAssertGreaterThan(bitmap.y, truth.canvasHeight * 3 / 4, name)
            XCTAssertLessThanOrEqual(bitmap.y + bitmap.height, truth.canvasHeight, name)
            XCTAssertGreaterThan(bitmap.visiblePixelCount, bitmap.width * bitmap.height / 10, name)
            XCTAssertLessThan(bitmap.visiblePixelCount, bitmap.width * bitmap.height * 9 / 10, name)
            // A DVD picture has at most four colours; white and black are among them here.
            var colours = Set<[UInt8]>()
            for i in stride(from: 0, to: bitmap.rgba.count, by: 4) { colours.insert(Array(bitmap.rgba[i..<(i + 4)])) }
            XCTAssertLessThanOrEqual(colours.count, 4, name)
            XCTAssertTrue(colours.contains([255, 255, 255, 255]), "\(name): \(colours)")
            XCTAssertTrue(colours.contains([0, 0, 0, 255]), "\(name): \(colours)")
        }
        for (a, b) in zip(cues, cues.dropFirst()) { XCTAssertLessThanOrEqual(a.end, b.start) }
    }

    func testBothTracksShowTheSameLinesAtTheSameTimes() throws {
        let pgs = try ImageFixture.cues(.pgs), vobsub = try ImageFixture.cues(.vobsub)
        XCTAssertEqual(pgs.count, vobsub.count)
        for (a, b) in zip(pgs, vobsub) {
            XCTAssertEqual(a.start, b.start, accuracy: ImageFixture.frame)
            XCTAssertEqual(a.end, b.end, accuracy: ImageFixture.frame)
        }
    }

    func testTheAppFixtureDecodesToTheSameCues() throws {
        // The file the iPhone app bundles has the video and an audio track in front of the same
        // two subtitle tracks: the same cues must come out.
        let url = try ImageFixture.appFixtureURL()
        let manifest = try ImageFixtureManifest.load()
        XCTAssertEqual(try Data(contentsOf: url.deletingPathExtension().appendingPathExtension("json")),
                       try Fixtures.data("night-roof.pgs.json"), "both manifests must be the same file")
        let reader = try MatroskaReader(url: url)
        let tracks = try reader.readTracks()
        XCTAssertEqual(tracks.map(\.type), [.video, .audio, .subtitle, .subtitle])
        XCTAssertEqual(tracks.map(\.number), [1, 2, 3, 4])
        XCTAssertEqual(tracks.suffix(2).map(\.codecID), ["S_HDMV/PGS", "S_VOBSUB"])
        XCTAssertEqual(tracks.suffix(2).map(\.name), ["English", "English (DVD)"])
        XCTAssertEqual(tracks.suffix(2).map(\.isDefault), [true, false])
        XCTAssertFalse(tracks.contains { $0.subtitleKind == .text })
        XCTAssertEqual(reader.title, "Night Roof (PGS)")
        XCTAssertEqual(try XCTUnwrap(reader.duration), 40, accuracy: 0.1)
        for codec in ImageSubtitleCodec.allCases {
            let expected = try ImageFixture.cues(codec)
            var cues: [ImageSubtitleCue] = []
            let summary = try reader.decodeImageSubtitles(trackNumber: manifest.track(codec).trackNumber) { cues.append($0) }
            XCTAssertEqual(summary, ImageSubtitleSummary(cueCount: expected.count, skippedPackets: 0))
            XCTAssertEqual(cues.map(\.start), expected.map(\.start))
            XCTAssertEqual(cues.map(\.end), expected.map(\.end))
            XCTAssertEqual(cues.map(\.bitmaps), expected.map(\.bitmaps))
        }
    }

    // MARK: Preprocessed pictures

    func testPreprocessedPicturesAreDarkTextOnWhiteWithAMargin() throws {
        for codec in ImageSubtitleCodec.allCases {
            for cue in try ImageFixture.cues(codec) {
                let name = "\(codec) cue \(cue.index)"
                let prepared = try XCTUnwrap(ImageSubtitlePreprocessor.prepare(cue), name)
                let image = prepared.image
                XCTAssertEqual(ImageSubtitlePreprocessor.ocrImage(for: cue), image, name)
                XCTAssertEqual(image.gray.count, image.width * image.height, name)
                XCTAssertLessThanOrEqual(image.width, 2400, name)
                XCTAssertLessThanOrEqual(image.height, 2400, name)
                // White around the text: the margin is untouched.
                XCTAssertGreaterThanOrEqual(prepared.margin, 16, name)
                for y in 0..<image.height {
                    for x in 0..<image.width where x < 16 || y < 16 || x >= image.width - 16 || y >= image.height - 16 {
                        if image.value(x, y) != 255 { return XCTFail("\(name): margin pixel \(x), \(y) is \(image.value(x, y))") }
                    }
                }
                // Mostly white, with a solid share of really dark pixels (the letters).
                let white = image.gray.filter { $0 > 200 }.count, dark = image.gray.filter { $0 < 60 }.count
                XCTAssertGreaterThan(white, image.gray.count / 2, name)
                XCTAssertGreaterThan(dark, image.gray.count / 20, name)
                XCTAssertLessThan(dark, image.gray.count / 2, name)
                XCTAssertTrue(prepared.styles.allSatisfy { $0.hasOutline }, name)
                for style in prepared.styles {
                    XCTAssertTrue(style.fill.allSatisfy { $0 >= 235 }, "\(name): fill \(style.fill)")
                    XCTAssertTrue(style.outline.allSatisfy { $0 <= 20 }, "\(name): outline \(style.outline)")
                }
                // Blu-ray text is large enough as it is; the small DVD text is scaled up.
                if codec == .pgs {
                    XCTAssertEqual(prepared.scale, 1, name)
                    XCTAssertTrue((36...48).contains(prepared.capitalHeight), "\(name): \(prepared.capitalHeight)")
                } else {
                    XCTAssertTrue((1.6...2.4).contains(prepared.scale), "\(name): \(prepared.scale)")
                    XCTAssertTrue((15...22).contains(prepared.capitalHeight), "\(name): \(prepared.capitalHeight)")
                }
                XCTAssertGreaterThanOrEqual(prepared.capitalHeight * prepared.scale, 28, name)
            }
        }
    }

    func testTwoPicturesAreStackedInScreenOrder() throws {
        // PGS cue 6: "Look — every light down there" above "is someone's story." (the stream lists
        // the lower picture first). The upper row is the wider one.
        let cue = try ImageFixture.cues(.pgs)[5]
        let prepared = try XCTUnwrap(ImageSubtitlePreprocessor.prepare(cue))
        let image = prepared.image
        func inkRange(rows: Range<Int>) -> ClosedRange<Int>? {
            var lowest: Int?, highest: Int?
            for y in rows {
                for x in 0..<image.width where image.value(x, y) < 128 {
                    lowest = min(lowest ?? x, x)
                    highest = max(highest ?? x, x)
                }
            }
            return lowest.flatMap { low in highest.map { low...$0 } }
        }
        let upper = try XCTUnwrap(inkRange(rows: 0..<(image.height / 2)))
        let lower = try XCTUnwrap(inkRange(rows: (image.height / 2)..<image.height))
        XCTAssertGreaterThan(upper.count, lower.count + 100)
        // Both rows keep their centring.
        XCTAssertEqual(Double(upper.lowerBound + upper.upperBound) / 2, Double(lower.lowerBound + lower.upperBound) / 2, accuracy: 4)
        // The gap between the pictures is the on-screen one, not the distance of two far-apart objects.
        XCTAssertLessThan(image.height, cue.bitmaps[0].height + cue.bitmaps[1].height + 2 * prepared.margin + 30)
    }
}
