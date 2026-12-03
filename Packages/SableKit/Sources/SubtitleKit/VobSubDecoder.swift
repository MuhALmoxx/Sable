import Foundation

// DVD subpictures (Matroska "S_VOBSUB") -> cues with RGBA pictures.
//
// The track's CodecPrivate is the text header of a VobSub .idx file (frame size and the 16-colour
// palette). Every block is one complete subpicture unit (SPU): a size, the offset of its control
// sequences, 2-bit run-length coded pixels in two interlaced fields, and the control sequences.
// Each control sequence has a delay and commands: start / stop display, which 4 of the 16 colours
// the pixel values 0...3 mean, their 4 alpha values, the display area and where the two fields'
// pixel data start.

final class VobSubDecoder: ImageSubtitlePacketDecoder {
    private enum Limit {
        /// A picture without a stop command or block duration ends at the next one, at most this late.
        static let openEnd: TimeInterval = 10
        /// …and this late when no further picture follows.
        static let lastOpenEnd: TimeInterval = 5
        static let controlSequences = 256
    }

    /// One decoded subpicture unit.
    struct Picture {
        /// Seconds after the packet's timestamp: when the picture appears (without a picture:
        /// when the screen is cleared) and when it goes away.
        var startDelay: TimeInterval
        var stopDelay: TimeInterval?
        var isForced: Bool
        /// nil when the unit shows nothing (no start command, or only transparent pixels).
        var bitmap: SubtitleBitmap?
    }

    private struct Pending {
        var start: TimeInterval
        var end: TimeInterval?
        var bitmap: SubtitleBitmap
        var isForced: Bool
    }

    private(set) var skippedPackets = 0
    let canvasWidth: Int
    let canvasHeight: Int
    /// 16 colours, R << 16 | G << 8 | B.
    let palette: [UInt32]
    private var pending: Pending?

    init(codecPrivate: [UInt8]?) {
        let header = Self.parseHeader(String(decoding: codecPrivate ?? [], as: UTF8.self))
        canvasWidth = header.width
        canvasHeight = header.height
        palette = header.palette
    }

    // MARK: Header

    /// The idx header: "size: 720x480" and "palette: 000000, 828282, …" (16 RGB values). A missing
    /// size gives 720 x 576, a missing or broken palette a grey ramp.
    static func parseHeader(_ text: String) -> (width: Int, height: Int, palette: [UInt32]) {
        var width = 720, height = 576
        var palette = (0..<16).map { UInt32($0 * 17) * 0x010101 }
        for rawLine in text.split(whereSeparator: { $0.isNewline || $0 == "\0" }) { // ("\r\n" is one Character)
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "size":
                let parts = value.lowercased().split(separator: "x").map { Int($0.trimmingCharacters(in: .whitespaces)) }
                if parts.count == 2, let w = parts[0], let h = parts[1],
                   w > 0, h > 0, w <= ImageSubtitleLimits.maxWidth, h <= ImageSubtitleLimits.maxHeight {
                    width = w
                    height = h
                }
            case "palette":
                let colours = value.split(whereSeparator: { $0 == "," || $0 == " " || $0 == "\t" })
                    .map { UInt32($0, radix: 16) }
                if colours.count >= 16, !colours.prefix(16).contains(where: { $0 == nil }) {
                    palette = colours.prefix(16).map { ($0 ?? 0) & 0xFFFFFF }
                }
            default:
                break
            }
        }
        return (width, height, palette)
    }

    // MARK: Packets

    func decode(packet: [UInt8], start: TimeInterval, duration: TimeInterval?,
                emit: (DecodedImageCue) throws -> Void) throws {
        guard let picture = Self.decodePicture(packet, palette: palette) else {
            skippedPackets += 1
            return
        }
        let shownAt = start + picture.startDelay
        guard let bitmap = picture.bitmap else {
            // Nothing to show: such a unit only ends what is on screen.
            let clearAt = shownAt
            if var previous = pending, clearAt > previous.start {
                previous.end = min(previous.end ?? clearAt, clearAt)
                pending = previous
            }
            return
        }
        try flush(nextStart: shownAt, emit: emit)
        var end = picture.stopDelay.map { start + $0 }
        if end == nil || end! <= shownAt { end = duration.map { start + $0 } }
        if let known = end, known <= shownAt { end = nil }
        pending = Pending(start: shownAt, end: end, bitmap: bitmap, isForced: picture.isForced)
    }

    func finish(streamEnd: TimeInterval?, emit: (DecodedImageCue) throws -> Void) throws {
        guard var last = pending else { return }
        if last.end == nil {
            var end = last.start + Limit.lastOpenEnd
            if let streamEnd, streamEnd > last.start { end = min(last.start + Limit.openEnd, streamEnd) }
            last.end = end
            pending = last
        }
        try flush(nextStart: nil, emit: emit)
    }

    /// Delivers the waiting picture: it ends at its own end, and at the latest when the next one starts.
    private func flush(nextStart: TimeInterval?, emit: (DecodedImageCue) throws -> Void) throws {
        guard let cue = pending else { return }
        pending = nil
        var end = cue.end ?? min(nextStart ?? cue.start, cue.start + Limit.openEnd)
        if let nextStart, nextStart > cue.start { end = min(end, nextStart) }
        guard end > cue.start else { return }
        try emit(DecodedImageCue(start: cue.start, end: end, bitmaps: [cue.bitmap],
                                 canvasWidth: max(canvasWidth, cue.bitmap.x + cue.bitmap.width),
                                 canvasHeight: max(canvasHeight, cue.bitmap.y + cue.bitmap.height),
                                 isForced: cue.isForced))
    }

    // MARK: Subpicture units

    /// Decodes one SPU. nil = damaged (no usable control sequence, impossible sizes or offsets).
    static func decodePicture(_ data: [UInt8], palette: [UInt32]) -> Picture? {
        guard data.count >= 4 else { return nil }
        func word(_ p: Int) -> Int { Int(data[p]) << 8 | Int(data[p + 1]) }
        // (A zero size would mean an HD DVD unit with 4-byte offsets: not supported.)
        guard word(0) != 0 else { return nil }
        let limit = data.count
        let controlStart = word(2)
        guard controlStart >= 4, controlStart + 4 <= limit else { return nil }

        var colourMap: [UInt8] = [0, 1, 2, 3]
        var alpha: [UInt8] = [0, 15, 15, 15]
        var area: (x1: Int, x2: Int, y1: Int, y2: Int)?
        var fields: (top: Int, bottom: Int)?
        var startDate: Int?
        var stopDate: Int?
        var forced = false
        /// Colours and alphas in force while the picture is shown (one entry per change).
        var looks: [(colours: [UInt8], alpha: [UInt8])] = []

        var position = controlStart
        var sequences = 0
        while position + 4 <= limit, sequences < Limit.controlSequences {
            sequences += 1
            let date = word(position)
            let next = word(position + 2)
            var p = position + 4
            var changed = false
            commands: while p < limit {
                let command = data[p]
                p += 1
                switch command {
                case 0x00, 0x01: // (forced) start display
                    if command == 0x00 { forced = true }
                    if startDate == nil { startDate = date }
                    changed = true
                case 0x02: // stop display
                    if stopDate == nil { stopDate = date }
                case 0x03: // palette: which of the 16 colours the pixel values 3, 2, 1, 0 are
                    guard p + 2 <= limit else { break commands }
                    colourMap = [data[p + 1] & 0x0F, data[p + 1] >> 4, data[p] & 0x0F, data[p] >> 4]
                    p += 2
                    changed = true
                case 0x04: // alpha of the pixel values 3, 2, 1, 0 (0 = transparent, 15 = opaque)
                    guard p + 2 <= limit else { break commands }
                    alpha = [data[p + 1] & 0x0F, data[p + 1] >> 4, data[p] & 0x0F, data[p] >> 4]
                    p += 2
                    changed = true
                case 0x05: // display area: x1, x2, y1, y2 (12 bits each, inclusive)
                    guard p + 6 <= limit else { break commands }
                    area = (Int(data[p]) << 4 | Int(data[p + 1]) >> 4, Int(data[p + 1] & 0x0F) << 8 | Int(data[p + 2]),
                            Int(data[p + 3]) << 4 | Int(data[p + 4]) >> 4, Int(data[p + 4] & 0x0F) << 8 | Int(data[p + 5]))
                    p += 6
                case 0x06: // where the pixel data of the top and bottom field start
                    guard p + 4 <= limit else { break commands }
                    fields = (word(p), word(p + 2))
                    p += 4
                case 0x07: // colour / contrast changes inside the picture (karaoke): skipped
                    guard p + 2 <= limit else { break commands }
                    p += max(2, word(p))
                default: // 0xFF = end of this sequence; anything else is unknown
                    break commands
                }
            }
            // Only looks that are on screen count: from the start command to the stop command.
            if changed, startDate != nil, stopDate == nil || date < stopDate! {
                looks.append((colourMap, alpha))
            }
            guard next > position, next + 4 <= limit else { break } // the last sequence points at itself
            position = next
        }

        let stopDelay = stopDate.map { Double($0) * 1024 / 90000 }
        guard let startDate else {
            // A unit that only stops the display is valid (it clears the screen at that moment);
            // one without any command is damage.
            guard let stopDelay else { return nil }
            return Picture(startDelay: stopDelay, stopDelay: nil, isForced: false, bitmap: nil)
        }
        let startDelay = Double(startDate) * 1024 / 90000
        guard let area, let fields else { return nil }
        let width = area.x2 - area.x1 + 1, height = area.y2 - area.y1 + 1
        guard width > 0, height > 0, width <= ImageSubtitleLimits.maxWidth, height <= ImageSubtitleLimits.maxHeight,
              fields.top >= 4, fields.bottom >= 4, fields.top < limit, fields.bottom < limit else { return nil }

        var values = [UInt8](repeating: 0, count: width * height)
        decodeField(data, offset: fields.top, into: &values, width: width, height: height, firstLine: 0)
        decodeField(data, offset: fields.bottom, into: &values, width: width, height: height, firstLine: 1)
        var histogram = [Int](repeating: 0, count: 4)
        for value in values { histogram[Int(value)] += 1 }

        // Fades change the alphas while the picture is shown: take the most opaque look.
        func opacity(_ look: (colours: [UInt8], alpha: [UInt8])) -> Int {
            (0..<4).reduce(0) { $0 + histogram[$1] * Int(look.alpha[$1]) }
        }
        var best = looks.first ?? (colourMap, alpha)
        for look in looks.dropFirst() where opacity(look) > opacity(best) { best = look }
        guard opacity(best) > 0 else {
            return Picture(startDelay: startDelay, stopDelay: stopDelay, isForced: forced, bitmap: nil)
        }

        var table = [UInt32](repeating: 0, count: 4)
        for value in 0..<4 where best.alpha[value] > 0 { // (fully transparent stays 0, 0, 0, 0)
            let rgb = palette[Int(best.colours[value]) & 0x0F]
            table[value] = rgb << 8 | UInt32(best.alpha[value]) * 17
        }
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        rgba.withUnsafeMutableBufferPointer { out in
            values.withUnsafeBufferPointer { source in
                for i in 0..<source.count {
                    let colour = table[Int(source[i])]
                    out[i * 4] = UInt8(truncatingIfNeeded: colour >> 24)
                    out[i * 4 + 1] = UInt8(truncatingIfNeeded: colour >> 16)
                    out[i * 4 + 2] = UInt8(truncatingIfNeeded: colour >> 8)
                    out[i * 4 + 3] = UInt8(truncatingIfNeeded: colour)
                }
            }
        }
        return Picture(startDelay: startDelay, stopDelay: stopDelay, isForced: forced,
                       bitmap: SubtitleBitmap(width: width, height: height, rgba: rgba, x: area.x1, y: area.y1))
    }

    /// One interlaced field: every second line starting at `firstLine`. Runs are 4, 8, 12 or 16
    /// bits: a count and a 2-bit pixel value; a 16-bit run with count 0 fills the rest of the
    /// line; every line starts on a byte boundary. Missing data leaves value 0.
    static func decodeField(_ data: [UInt8], offset: Int, into values: inout [UInt8], width: Int, height: Int, firstLine: Int) {
        let nibbleCount = data.count * 2
        var nibble = offset * 2
        values.withUnsafeMutableBufferPointer { out in
            data.withUnsafeBufferPointer { input in
                var y = firstLine
                while y < height, nibble < nibbleCount {
                    var x = 0
                    while x < width, nibble < nibbleCount {
                        var code = 0
                        var threshold = 1
                        while code < threshold, threshold <= 0x40, nibble < nibbleCount {
                            let byte = input[nibble >> 1]
                            code = code << 4 | Int(nibble & 1 == 0 ? byte >> 4 : byte & 0x0F)
                            nibble += 1
                            threshold <<= 2
                        }
                        let value = UInt8(code & 3)
                        let run = code < 4 ? width - x : min(code >> 2, width - x)
                        if value != 0 {
                            let base = y * width + x
                            for i in base..<(base + run) { out[i] = value }
                        }
                        x += run
                    }
                    nibble = (nibble + 1) & ~1
                    y += 2
                }
            }
        }
    }
}
