import Foundation
import XCTest
@testable import SubtitleKit

// MARK: - Fixture manifest (Fixtures/night-roof.pgs.json, written by make_image_subtitle_fixtures.py)

struct ImageFixtureManifest: Decodable {
    struct Picture: Decodable {
        var width: Int
        var height: Int
    }

    struct Cue: Decodable {
        var start: Double
        var end: Double
        var text: String
        var pictures: [Picture]
    }

    struct Track: Decodable {
        var codec: String
        var trackNumber: Int
        var name: String
        var canvasWidth: Int
        var canvasHeight: Int
        var cues: [Cue]
    }

    var tracks: [Track]

    static func load() throws -> ImageFixtureManifest {
        try JSONDecoder().decode(ImageFixtureManifest.self, from: Fixtures.data("night-roof.pgs.json"))
    }

    func track(_ codec: ImageSubtitleCodec) throws -> Track {
        try XCTUnwrap(tracks.first { $0.codec == codec.rawValue })
    }
}

enum ImageFixture {
    static let unitFile = "night-roof.pgs-subs.mkv"
    /// One video frame of the fixture (24 fps): the timing tolerance.
    static let frame = 1.0 / 24.0

    /// Every cue of one track of the unit fixture.
    static func cues(_ codec: ImageSubtitleCodec, file: String = unitFile) throws -> [ImageSubtitleCue] {
        let manifest = try ImageFixtureManifest.load()
        let reader = try MatroskaReader(url: Fixtures.url(file))
        var cues: [ImageSubtitleCue] = []
        _ = try reader.decodeImageSubtitles(trackNumber: manifest.track(codec).trackNumber) { cues.append($0) }
        return cues
    }

    /// The fixture the iPhone app bundles (video + audio + the same two subtitle tracks), when the
    /// tests run inside the repository.
    static func appFixtureURL() throws -> URL {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Support
            .deletingLastPathComponent() // SubtitleKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // SableKit
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // the repository
            .appendingPathComponent("Fixtures/UITestFixtures/night-roof.pgs.mkv")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("the app fixture is not in reach of this checkout") }
        return url
    }
}

// MARK: - Pictures

extension SubtitleBitmap {
    /// R, G, B, A at (x, y).
    func pixel(_ x: Int, _ y: Int) -> [UInt8] {
        let i = (y * width + x) * 4
        return Array(rgba[i..<(i + 4)])
    }

    var visiblePixelCount: Int { stride(from: 3, to: rgba.count, by: 4).reduce(0) { $0 + (rgba[$1] > 0 ? 1 : 0) } }
    var maxAlpha: UInt8 { stride(from: 3, to: rgba.count, by: 4).reduce(0) { max($0, rgba[$1]) } }
}

extension OCRImage {
    func value(_ x: Int, _ y: Int) -> UInt8 { gray[y * width + x] }

    /// The picture as text ("#" dark, "+" grey, "." white), for failure messages.
    var sketch: String {
        (0..<height).map { y in String((0..<width).map { x in value(x, y) < 85 ? "#" : value(x, y) < 170 ? "+" : "." }) }.joined(separator: "\n")
    }

    /// Binary PGM ("P5"), readable by tesseract and any image viewer.
    var pgm: Data {
        var data = Data("P5\n\(width) \(height)\n255\n".utf8)
        data.append(contentsOf: gray)
        return data
    }
}

/// Builds test pictures from characters: `colours` maps each character of `rows` to R, G, B, A
/// (unknown characters and spaces are transparent). `scale` repeats every pixel.
func picture(_ rows: [String], colours: [Character: [UInt8]], scale: Int = 1, x: Int = 0, y: Int = 0) -> SubtitleBitmap {
    let width = (rows.map(\.count).max() ?? 0) * scale, height = rows.count * scale
    var rgba = [UInt8](repeating: 0, count: width * height * 4)
    for (r, row) in rows.enumerated() {
        for (c, character) in row.enumerated() {
            guard let colour = colours[character] else { continue }
            for dy in 0..<scale {
                for dx in 0..<scale {
                    let i = ((r * scale + dy) * width + c * scale + dx) * 4
                    rgba.replaceSubrange(i..<(i + 4), with: colour)
                }
            }
        }
    }
    return SubtitleBitmap(width: width, height: height, rgba: rgba, x: x, y: y)
}

func imageCue(_ bitmaps: [SubtitleBitmap], canvas: (Int, Int) = (1920, 1080)) -> ImageSubtitleCue {
    ImageSubtitleCue(index: 0, start: 1, end: 2, bitmaps: bitmaps, canvasWidth: canvas.0, canvasHeight: canvas.1)
}

// MARK: - Deterministic random numbers (fuzzing)

struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// MARK: - Text comparison

enum LooseText {
    /// Lowercased letters and digits, single spaces: what "the same words" means.
    static func normalized(_ text: String) -> String {
        var out = ""
        var pendingSpace = false
        for scalar in text.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                if pendingSpace, !out.isEmpty { out.append(" ") }
                pendingSpace = false
                out.unicodeScalars.append(scalar)
            } else if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                pendingSpace = true
            }
        }
        return out
    }

    /// 1 = equal, 0 = nothing in common (Levenshtein distance over the longer length).
    static func similarity(_ a: String, _ b: String) -> Double {
        let x = Array(normalized(a)), y = Array(normalized(b))
        guard !x.isEmpty || !y.isEmpty else { return 1 }
        guard !x.isEmpty, !y.isEmpty else { return 0 }
        var previous = Array(0...y.count)
        for i in 1...x.count {
            var current = [i] + [Int](repeating: 0, count: y.count)
            for j in 1...y.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
            }
            previous = current
        }
        return 1 - Double(previous[y.count]) / Double(max(x.count, y.count))
    }
}
