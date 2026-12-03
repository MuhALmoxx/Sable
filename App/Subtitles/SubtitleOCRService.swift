import Foundation
import CoreGraphics
import Vision
import SubtitleKit
import TranslationKit

// OWNER: translation agent (image subtitles, docs/IMAGE-SUBTITLES.md).
//
// Text recognition for image subtitle tracks (PGS / VobSub). Apple's Vision reads the text out
// of each subtitle picture on the iPhone: free, offline, nothing leaves the device.
// `SubtitleRepository` runs the reading (SubtitleOCRPipeline in TranslationKit) on a background
// task and calls the recogniser once per picture.

/// Reads the text lines of one subtitle picture. Tests and the DEBUG `-mockOCR` recogniser
/// (UITestSupport) replace Vision through this protocol.
protocol SubtitleTextRecognizing: Sendable {
    /// Names the recogniser and its settings. A reading that was stopped only continues with
    /// the recogniser that started it.
    var identifier: String { get }

    /// The lines of `image`, boxes normalised with the origin at the top-left. Synchronous and
    /// slow: call it off the main actor (the reading calls it on its background task).
    func recognizeText(in image: OCRImage, context: SubtitleOCRPipeline.CueContext) throws -> [RecognizedTextLine]
}

extension SubtitleTextRecognizing {
    /// `recognizeText` on a background task, for callers on the main actor.
    func recognizedLines(in image: OCRImage, context: SubtitleOCRPipeline.CueContext) async throws -> [RecognizedTextLine] {
        let recognizer = self
        return try await Task.detached(priority: .userInitiated) {
            try recognizer.recognizeText(in: image, context: context)
        }.value
    }
}

enum SubtitleOCRError: LocalizedError, Equatable {
    /// The picture could not be turned into an image Vision accepts.
    case invalidImage

    var errorDescription: String? {
        switch self {
        case .invalidImage: return "A subtitle picture could not be prepared for text recognition."
        }
    }
}

/// Vision's text recogniser: accurate level, language correction on. The recognition language
/// is the track's language (English when the track does not say) when Vision supports it;
/// otherwise Vision detects the language itself.
final class SubtitleOCRService: SubtitleTextRecognizing, @unchecked Sendable {
    let identifier = "vision-accurate-1"

    private let lock = NSLock()
    /// Vision's recognition languages for the accurate level, asked once.
    private var cachedLanguages: [String]?

    init() {}

    /// The recogniser the app reads image subtitles with: Vision, or the deterministic mock when
    /// a DEBUG build is launched with `-mockOCR`.
    static func makeDefault() -> any SubtitleTextRecognizing {
        #if DEBUG
        if UITestSupport.useMockOCR { return MockSubtitleRecognizer.fromLaunchArguments() }
        #endif
        return SubtitleOCRService()
    }

    func recognizeText(in image: OCRImage, context: SubtitleOCRPipeline.CueContext) throws -> [RecognizedTextLine] {
        // The reading calls this in a long loop on one thread: release Vision's temporary objects
        // after every picture.
        try autoreleasepool { () throws -> [RecognizedTextLine] in
            guard let picture = Self.makeImage(image) else { throw SubtitleOCRError.invalidImage }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            if let languages = recognitionLanguages(for: context.language) {
                request.recognitionLanguages = languages
            } else {
                request.automaticallyDetectsLanguage = true
            }
            let handler = VNImageRequestHandler(cgImage: picture, options: [:])
            try handler.perform([request])
            let observations = request.results ?? []
            var lines: [RecognizedTextLine] = []
            for observation in observations {
                guard let candidate = observation.topCandidates(1).first else { continue }
                let box = observation.boundingBox
                lines.append(RecognizedTextLine.fromBottomLeftBox(text: candidate.string,
                                                                  x: Double(box.origin.x), y: Double(box.origin.y),
                                                                  width: Double(box.size.width), height: Double(box.size.height),
                                                                  confidence: Double(candidate.confidence)))
            }
            return lines
        }
    }

    /// What `recognitionLanguages` is set to for a track in `language`; nil: automatic detection.
    func recognitionLanguages(for language: LanguageCode?) -> [String]? {
        SubtitleOCRLanguage.recognitionLanguages(for: language, supported: supportedLanguages())
    }

    /// The languages Vision recognises at the accurate level on this device ([] when it cannot say).
    func supportedLanguages() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        if let cachedLanguages { return cachedLanguages }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        let languages = (try? request.supportedRecognitionLanguages()) ?? []
        cachedLanguages = languages
        return languages
    }

    /// An 8-bit grayscale `CGImage` over the picture's pixels (top row first, 0 = black).
    static func makeImage(_ image: OCRImage) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0, image.gray.count == width * height else { return nil }
        guard let provider = CGDataProvider(data: Data(image.gray) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                       space: CGColorSpaceCreateDeviceGray(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
