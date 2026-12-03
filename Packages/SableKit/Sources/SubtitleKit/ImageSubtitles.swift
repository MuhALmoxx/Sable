import Foundation

// Image-based subtitle tracks (Blu-ray PGS, DVD VobSub) inside Matroska: the pictures and their
// time spans, decoded in pure Swift so they can be handed to a text recogniser.
// See docs/IMAGE-SUBTITLES.md. Decoders: PGSDecoder.swift, VobSubDecoder.swift.

/// One picture of an image subtitle. Straight (non-premultiplied) RGBA, 4 bytes per pixel,
/// row-major, top row first. `x`/`y` = top-left corner on the video canvas.
public struct SubtitleBitmap: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let rgba: [UInt8]
    public let x: Int
    public let y: Int

    public init(width: Int, height: Int, rgba: [UInt8], x: Int, y: Int) {
        self.width = width
        self.height = height
        self.rgba = rgba
        self.x = x
        self.y = y
    }

    /// False for a picture whose pixel buffer does not match its size or whose numbers are out
    /// of any video's range (only possible when it was built by hand); such pictures are ignored
    /// by the preprocessor.
    var isConsistent: Bool {
        width > 0 && height > 0 && width <= ImageSubtitleLimits.maxWidth * 4 && height <= ImageSubtitleLimits.maxHeight * 4
            && rgba.count == width * height * 4 && abs(x) <= 0xFFFF && abs(y) <= 0xFFFF
    }
}

/// One on-screen subtitle of an image track: its time span and its pictures (top to bottom).
public struct ImageSubtitleCue: Sendable {
    public let index: Int                 // 0-based, presentation order
    public let start: TimeInterval
    public let end: TimeInterval
    public let bitmaps: [SubtitleBitmap]
    public let canvasWidth: Int
    public let canvasHeight: Int
    /// PGS: at least one of the pictures carries the forced flag. VobSub: the picture was shown
    /// with the "forced start display" command.
    public let isForced: Bool

    public init(index: Int, start: TimeInterval, end: TimeInterval, bitmaps: [SubtitleBitmap],
                canvasWidth: Int, canvasHeight: Int, isForced: Bool = false) {
        self.index = index
        self.start = start
        self.end = end
        self.bitmaps = bitmaps
        self.canvasWidth = canvasWidth
        self.canvasHeight = canvasHeight
        self.isForced = isForced
    }
}

public enum ImageSubtitleCodec: String, Sendable, CaseIterable {
    case pgs, vobsub

    /// nil for codecs that cannot be decoded ("S_DVBSUB", text codecs, …). Case-insensitive.
    public init?(matroskaCodecID: String) {
        switch matroskaCodecID.trimmingCharacters(in: .whitespaces).uppercased() {
        case "S_HDMV/PGS": self = .pgs
        case "S_VOBSUB", "S_VOBSUB/ZLIB": self = .vobsub
        default: return nil
        }
    }

    public var displayName: String {
        switch self {
        case .pgs: return "PGS"
        case .vobsub: return "VobSub"
        }
    }
}

public struct ImageSubtitleSummary: Sendable, Equatable {
    public var cueCount: Int              // cues delivered to onCue
    public var skippedPackets: Int        // undecodable packets that were skipped

    public init(cueCount: Int = 0, skippedPackets: Int = 0) {
        self.cueCount = cueCount
        self.skippedPackets = skippedPackets
    }
}

/// Why an image subtitle track cannot be decoded at all (damaged packets inside a decodable
/// track are skipped and counted instead).
public enum ImageSubtitleError: Error, Equatable, Sendable, LocalizedError {
    /// The file has no track with this number.
    case trackNotFound(Int)
    /// The track is not PGS or VobSub (a text track, audio, DVB subtitles, …).
    case unsupportedCodec(String)
    /// The track's blocks are encrypted.
    case encrypted
    /// The track's blocks use a compression this reader does not undo (bzlib, lzo).
    case unsupportedCompression

    public var errorDescription: String? {
        switch self {
        case let .trackNotFound(number): return "The file has no track \(number)."
        case let .unsupportedCodec(codecID):
            return "This track (\(codecID.isEmpty ? "unknown codec" : codecID)) is not an image subtitle track that can be read."
        case .encrypted: return "This subtitle track is encrypted."
        case .unsupportedCompression: return "This subtitle track uses a compression that is not supported."
        }
    }
}

/// Hard limits that keep damaged or hostile streams from costing absurd memory or time.
enum ImageSubtitleLimits {
    static let maxWidth = 4096
    static let maxHeight = 2160
    /// Pixels of all pictures of one cue together.
    static let maxPixelsPerCue = maxWidth * maxHeight
    static let maxCues = 20_000
}

/// A cue as the codec decoders deliver it (the reader numbers it).
struct DecodedImageCue {
    var start: TimeInterval
    var end: TimeInterval
    var bitmaps: [SubtitleBitmap]
    var canvasWidth: Int
    var canvasHeight: Int
    var isForced: Bool
}

/// A streaming decoder for the packets of one image subtitle track.
protocol ImageSubtitlePacketDecoder: AnyObject {
    /// Undecodable packets (or parts of packets) met so far.
    var skippedPackets: Int { get }
    /// Feeds one packet (one Matroska frame). `emit` is called for every cue whose end is now known.
    func decode(packet: [UInt8], start: TimeInterval, duration: TimeInterval?,
                emit: (DecodedImageCue) throws -> Void) throws
    /// End of the track: delivers what is still open. `streamEnd` = the file's duration when known.
    func finish(streamEnd: TimeInterval?, emit: (DecodedImageCue) throws -> Void) throws
}

extension MatroskaReader {
    /// Decodes one PGS/VobSub track and calls `onCue` for every cue in presentation order, as
    /// soon as its end time is known (streaming: memory stays bounded by one cue).
    /// `progress` receives 0...1 (by file offset). Throws `SubtitleError.cancelled` when
    /// `isCancelled()` returns true, and an error when the track is missing, is not an image
    /// track this reader can decode, or is encrypted (`ImageSubtitleError`). Damaged packets are
    /// skipped and counted. Whatever `onCue` throws ends the decoding and is rethrown.
    ///
    /// The same file always yields the same cues with the same indices. Only this track's
    /// payloads are read; every other block is skipped with a seek.
    public func decodeImageSubtitles(trackNumber: Int,
                                     progress: ((Double) -> Void)? = nil,
                                     isCancelled: () -> Bool = { false },
                                     onCue: (ImageSubtitleCue) throws -> Void) throws -> ImageSubtitleSummary {
        guard let track = try readTracks().first(where: { $0.number == trackNumber }) else {
            throw ImageSubtitleError.trackNotFound(trackNumber)
        }
        guard let codec = ImageSubtitleCodec(matroskaCodecID: track.codecID) else {
            throw ImageSubtitleError.unsupportedCodec(track.codecID)
        }
        let encodings = contentEncodings(forTrack: trackNumber).filter { $0.scope & 1 != 0 }
        if encodings.contains(where: { $0.type != 0 }) { throw ImageSubtitleError.encrypted }
        if encodings.contains(where: { $0.compressionAlgorithm != 0 && $0.compressionAlgorithm != 3 }) {
            throw ImageSubtitleError.unsupportedCompression
        }
        if isCancelled() { throw SubtitleError.cancelled }

        let decoder: ImageSubtitlePacketDecoder
        switch codec {
        case .pgs: decoder = PGSDecoder()
        case .vobsub: decoder = VobSubDecoder(codecPrivate: track.codecPrivate.map { [UInt8]($0) })
        }
        // The obsolete "S_VOBSUB/ZLIB" id means zlib-compressed packets without a ContentEncoding.
        let implicitZlib = encodings.isEmpty && track.codecID.uppercased() == "S_VOBSUB/ZLIB"

        struct LimitReached: Error {}
        var delivered = 0
        var undecodable = 0
        func emit(_ cue: DecodedImageCue) throws {
            guard cue.end > cue.start, !cue.bitmaps.isEmpty else { return }
            guard delivered < ImageSubtitleLimits.maxCues else { throw LimitReached() }
            if isCancelled() { throw SubtitleError.cancelled }
            try onCue(ImageSubtitleCue(index: delivered, start: cue.start, end: cue.end, bitmaps: cue.bitmaps,
                                       canvasWidth: cue.canvasWidth, canvasHeight: cue.canvasHeight, isForced: cue.isForced))
            delivered += 1
        }
        do {
            try scanFrames(targets: [trackNumber: track], progress: progress, isCancelled: isCancelled) { _, frame in
                if isCancelled() { throw SubtitleError.cancelled }
                var data = frame.data
                if !encodings.isEmpty {
                    guard let decoded = try? Self.decodeContent(data, encodings: encodings, scopeBit: 1) else {
                        undecodable += 1
                        return
                    }
                    data = decoded
                } else if implicitZlib, Inflate.hasZlibHeader(data) {
                    guard let decoded = try? Inflate.zlibDecompress(data, maxOutputSize: Self.maxPayloadSize) else {
                        undecodable += 1
                        return
                    }
                    data = decoded
                }
                try decoder.decode(packet: data, start: frame.start, duration: frame.duration, emit: emit)
            }
            try decoder.finish(streamEnd: duration, emit: emit)
        } catch is LimitReached {
            // A track is limited to `maxCues` cues: the rest is not read.
        }
        progress?(1)
        return ImageSubtitleSummary(cueCount: delivered, skippedPackets: undecodable + decoder.skippedPackets)
    }
}
