import Foundation
import XCTest
@testable import SubtitleKit

// Hand-built PGS and VobSub byte streams for the decoder tests.

// MARK: - PGS

enum PGS {
    static let epochStart: UInt8 = 0x80
    static let acquisitionPoint: UInt8 = 0x40
    static let normal: UInt8 = 0x00

    struct Shown {
        var id: Int
        var x: Int
        var y: Int
        var forced = false
        /// x, y, width, height inside the object.
        var crop: (Int, Int, Int, Int)? = nil
    }

    /// One palette entry: index, Y, Cr, Cb, alpha.
    typealias Entry = (index: Int, y: Int, cr: Int, cb: Int, alpha: Int)

    /// 1 = opaque white, 2 = opaque black, 3 = half-transparent white (index 0 stays transparent).
    static func greys(opacity: Double = 1) -> [Entry] {
        [(1, 235, 128, 128, Int((255 * opacity).rounded())), (2, 16, 128, 128, Int((255 * opacity).rounded())),
         (3, 235, 128, 128, Int((128 * opacity).rounded()))]
    }

    static func word(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }

    static func segment(_ type: UInt8, _ payload: [UInt8]) -> [UInt8] { [type] + word(payload.count) + payload }

    static func presentation(_ shown: [Shown], state: UInt8 = epochStart, width: Int = 1920, height: Int = 1080,
                             paletteUpdate: Bool = false, paletteID: Int = 0, number: Int = 0) -> [UInt8] {
        var payload: [UInt8] = word(width) + word(height)
        payload += [0x10] + word(number)
        payload += [state, paletteUpdate ? 0x80 : 0, UInt8(paletteID), UInt8(shown.count)]
        for s in shown {
            let flags: UInt8 = (s.forced ? 0x40 : 0) | (s.crop != nil ? 0x80 : 0)
            payload += word(s.id)
            payload += [0, flags]
            payload += word(s.x)
            payload += word(s.y)
            if let c = s.crop {
                for value in [c.0, c.1, c.2, c.3] { payload += word(value) }
            }
        }
        return segment(0x16, payload)
    }

    static func window(x: Int = 0, y: Int = 0, width: Int = 1920, height: Int = 1080) -> [UInt8] {
        var payload: [UInt8] = [1, 0]
        for value in [x, y, width, height] { payload += word(value) }
        return segment(0x17, payload)
    }

    static func palette(_ entries: [Entry], id: Int = 0, version: Int = 0) -> [UInt8] {
        var payload: [UInt8] = [UInt8(id), UInt8(version)]
        for entry in entries {
            payload += [UInt8(entry.index), UInt8(entry.y), UInt8(entry.cr), UInt8(entry.cb), UInt8(entry.alpha)]
        }
        return segment(0x14, payload)
    }

    /// The ODS segments of one object (`parts` > 1 splits the run-length data).
    static func object(_ id: Int, width: Int, height: Int, rle: [UInt8], parts: Int = 1, declaredLength: Int? = nil) -> [[UInt8]] {
        let chunk = max(1, (rle.count + parts - 1) / parts)
        var pieces: [[UInt8]] = []
        for from in stride(from: 0, to: max(rle.count, 1), by: chunk) {
            pieces.append(Array(rle[from..<min(rle.count, from + chunk)]))
        }
        var segments: [[UInt8]] = []
        for (i, piece) in pieces.enumerated() {
            let first: UInt8 = i == 0 ? 0x80 : 0, last: UInt8 = i == pieces.count - 1 ? 0x40 : 0
            var payload: [UInt8] = word(id)
            payload += [0, first | last]
            if i == 0 {
                let length = declaredLength ?? rle.count + 4
                payload += [UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)]
                payload += word(width)
                payload += word(height)
            }
            segments.append(segment(0x15, payload + piece))
        }
        return segments
    }

    static func object(_ id: Int, rows: [[UInt8]], parts: Int = 1) -> [[UInt8]] {
        object(id, width: rows.first?.count ?? 0, height: rows.count, rle: rle(rows), parts: parts)
    }

    static let end = segment(0x80, [])

    /// Run-length encoder (every form of the format is produced, depending on the run).
    static func rle(_ rows: [[UInt8]]) -> [UInt8] {
        var out: [UInt8] = []
        for row in rows {
            var x = 0
            while x < row.count {
                let colour = row[x]
                var run = 1
                while x + run < row.count, row[x + run] == colour, run < 16383 { run += 1 }
                if colour == 0, run < 64 {
                    out += [0, UInt8(run)]
                } else if colour == 0 {
                    out += [0, 0x40 | UInt8(run >> 8), UInt8(run & 0xFF)]
                } else if run < 3 {
                    out += [UInt8](repeating: colour, count: run)
                } else if run < 64 {
                    out += [0, 0x80 | UInt8(run), colour]
                } else {
                    out += [0, 0xC0 | UInt8(run >> 8), UInt8(run & 0xFF), colour]
                }
                x += run
            }
            out += [0, 0]
        }
        return out
    }

    /// A complete display set that shows `rows` as object 0 at (x, y).
    static func show(_ rows: [[UInt8]], x: Int = 100, y: Int = 900, state: UInt8 = epochStart,
                     palette entries: [Entry] = greys(), width: Int = 1920, height: Int = 1080) -> [UInt8] {
        var set: [UInt8] = presentation([Shown(id: 0, x: x, y: y)], state: state, width: width, height: height)
        set += window()
        set += palette(entries)
        for segment in object(0, rows: rows) { set += segment }
        return set + end
    }

    /// A display set that shows nothing.
    static func clear(width: Int = 1920, height: Int = 1080) -> [UInt8] {
        presentation([], state: normal, width: width, height: height) + window() + end
    }

    struct Packet {
        var time: TimeInterval
        var bytes: [UInt8]
        var duration: TimeInterval? = nil
    }

    static func decode(_ packets: [Packet], streamEnd: TimeInterval? = nil) throws -> (cues: [DecodedImageCue], skipped: Int) {
        let decoder = PGSDecoder()
        var cues: [DecodedImageCue] = []
        for packet in packets {
            try decoder.decode(packet: packet.bytes, start: packet.time, duration: packet.duration) { cues.append($0) }
        }
        try decoder.finish(streamEnd: streamEnd) { cues.append($0) }
        return (cues, decoder.skippedPackets)
    }
}

// MARK: - VobSub

enum SPU {
    /// A control sequence: its delay (in units of 1024/90000 s) and its commands.
    struct Sequence {
        var date: Int
        var commands: [UInt8]
    }

    static let start: [UInt8] = [0x01]
    static let forcedStart: [UInt8] = [0x00]
    static let stop: [UInt8] = [0x02]

    /// Which palette colours the pixel values 0, 1, 2, 3 are.
    static func colours(_ c: [UInt8]) -> [UInt8] { [0x03, c[3] << 4 | c[2], c[1] << 4 | c[0]] }
    /// The alphas (0...15) of the pixel values 0, 1, 2, 3.
    static func alpha(_ a: [UInt8]) -> [UInt8] { [0x04, a[3] << 4 | a[2], a[1] << 4 | a[0]] }

    static func area(x: Int, y: Int, width: Int, height: Int) -> [UInt8] {
        let x2 = x + width - 1, y2 = y + height - 1
        let xs: [UInt8] = [UInt8(x >> 4), UInt8((x & 0x0F) << 4 | x2 >> 8), UInt8(x2 & 0xFF)]
        let ys: [UInt8] = [UInt8(y >> 4), UInt8((y & 0x0F) << 4 | y2 >> 8), UInt8(y2 & 0xFF)]
        return [0x05] + xs + ys
    }

    /// 2-bit run-length data of the given lines (every line ends on a byte boundary).
    static func rle(_ lines: [[UInt8]], fillLineEnds: Bool = true) -> [UInt8] {
        var out: [UInt8] = []
        for line in lines {
            var nibbles: [UInt8] = []
            var x = 0
            while x < line.count {
                let value = line[x]
                var run = 1
                while x + run < line.count, line[x + run] == value, run < 255 { run += 1 }
                let code = run << 2 | Int(value)
                if fillLineEnds, x + run == line.count, run > 3 {
                    nibbles += [0, 0, 0, value] // 16 bits, count 0: to the end of the line
                } else if run < 4 {
                    nibbles += [UInt8(code)]
                } else if run < 16 {
                    nibbles += [UInt8(code >> 4), UInt8(code & 0x0F)]
                } else if run < 64 {
                    nibbles += [0, UInt8(code >> 4), UInt8(code & 0x0F)]
                } else {
                    nibbles += [0, UInt8(code >> 8), UInt8(code >> 4 & 0x0F), UInt8(code & 0x0F)]
                }
                x += run
            }
            if nibbles.count % 2 == 1 { nibbles.append(0) }
            for i in stride(from: 0, to: nibbles.count, by: 2) { out.append(nibbles[i] << 4 | nibbles[i + 1]) }
        }
        return out
    }

    /// A whole unit. `sequences` get the field offsets command added to the first one when
    /// `addOffsets` is set; their "next" pointers are filled in (the last one points at itself).
    static func packet(rows: [[UInt8]], sequences: [Sequence], addOffsets: Bool = true, fillLineEnds: Bool = true) -> [UInt8] {
        let top = rle(stride(from: 0, to: rows.count, by: 2).map { rows[$0] }, fillLineEnds: fillLineEnds)
        let bottom = rle(stride(from: 1, to: rows.count, by: 2).map { rows[$0] }, fillLineEnds: fillLineEnds)
        let pixels = top + bottom
        let controlStart = 4 + pixels.count
        var sequences = sequences
        if addOffsets, !sequences.isEmpty {
            let offsets: [UInt8] = [0x06] + PGS.word(4) + PGS.word(4 + top.count)
            sequences[0].commands = offsets + sequences[0].commands
        }
        var control: [UInt8] = []
        var offset = controlStart
        for (i, sequence) in sequences.enumerated() {
            let length = 4 + sequence.commands.count + 1
            let next = i == sequences.count - 1 ? offset : offset + length
            control += PGS.word(sequence.date)
            control += PGS.word(next)
            control += sequence.commands
            control.append(0xFF)
            offset += length
        }
        let size = controlStart + control.count
        let head: [UInt8] = PGS.word(size) + PGS.word(controlStart)
        return head + pixels + control
    }

    /// The usual unit: pixel values 0...3 use the palette colours `colours` with `alpha`, shown at
    /// once at (x, y) and, with `stopDate`, hidden again.
    static func picture(_ rows: [[UInt8]], x: Int = 100, y: Int = 400, colours c: [UInt8] = [0, 1, 2, 3],
                        alpha a: [UInt8] = [0, 15, 15, 15], startDate: Int = 0, stopDate: Int? = nil, forced: Bool = false) -> [UInt8] {
        var commands: [UInt8] = colours(c) + alpha(a)
        commands += area(x: x, y: y, width: rows[0].count, height: rows.count)
        commands += forced ? forcedStart : start
        var sequences = [Sequence(date: startDate, commands: commands)]
        if let stopDate { sequences.append(Sequence(date: stopDate, commands: stop)) }
        return packet(rows: rows, sequences: sequences)
    }

    /// A palette in idx form whose colour n is (n * 16, 255 - n * 16, n).
    static let header: String = {
        let colours: [String] = (0..<16).map { (n: Int) -> String in String(format: "%02x%02x%02x", n * 16, 255 - n * 16, n) }
        return "size: 720x480\npalette: " + colours.joined(separator: ", ") + "\n"
    }()

    static func colour(_ n: Int, alpha: Int = 15) -> [UInt8] { [UInt8(n * 16), UInt8(255 - n * 16), UInt8(n), UInt8(alpha * 17)] }

    struct Packet {
        var time: TimeInterval
        var bytes: [UInt8]
        var duration: TimeInterval? = nil
    }

    static func decode(_ packets: [Packet], header: String? = SPU.header, streamEnd: TimeInterval? = nil) throws -> (cues: [DecodedImageCue], skipped: Int) {
        let decoder = VobSubDecoder(codecPrivate: header.map { Array($0.utf8) })
        var cues: [DecodedImageCue] = []
        for packet in packets {
            try decoder.decode(packet: packet.bytes, start: packet.time, duration: packet.duration) { cues.append($0) }
        }
        try decoder.finish(streamEnd: streamEnd) { cues.append($0) }
        return (cues, decoder.skippedPackets)
    }
}
