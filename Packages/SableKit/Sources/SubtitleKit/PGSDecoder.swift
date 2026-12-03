import Foundation

// Blu-ray Presentation Graphic Stream (Matroska "S_HDMV/PGS") -> cues with RGBA pictures.
//
// A PGS stream is a sequence of display sets. Each is a run of segments: a presentation
// composition (PCS: canvas size, epoch state, which objects are shown where), window definitions
// (WDS, not needed here), palettes (PDS), objects (ODS: run-length coded palette indices, possibly
// split over several segments) and END. Objects and palettes stay valid until the next epoch
// start, so a display set can show an object that was sent earlier, or only change the palette
// (fades). Matroska stores a whole display set per block, or one segment per block (older
// muxers): both work, because the decoder is fed segment by segment.

final class PGSDecoder: ImageSubtitlePacketDecoder {
    private enum Segment {
        static let palette: UInt8 = 0x14
        static let object: UInt8 = 0x15
        static let presentation: UInt8 = 0x16
        static let window: UInt8 = 0x17
        static let end: UInt8 = 0x80
        static let all: Set<UInt8> = [palette, object, presentation, window, end]
    }

    private enum Limit {
        /// Run-length data of one object (a 4096 x 2160 picture needs far less).
        static let objectData = 8 << 20
        /// Objects and bytes kept for one epoch.
        static let epochObjects = 256
        static let epochData = 48 << 20
        /// Objects one display set may show (Blu-ray: 2).
        static let shownObjects = 16
        /// A cue whose end is never signalled is given this long.
        static let openEnd: TimeInterval = 5
    }

    private struct StoredObject {
        var width: Int
        var height: Int
        var rle: [UInt8]
        /// Changes whenever the object's picture changes; the same picture sent again keeps it.
        var generation: Int
    }

    private struct PendingObject {
        var id: Int
        var width: Int
        var height: Int
        var expectedLength: Int
        var data: [UInt8]
    }

    private struct ShownObject {
        var objectID: Int
        var forced: Bool
        var x: Int
        var y: Int
        var crop: (x: Int, y: Int, width: Int, height: Int)?
    }

    private struct Presentation {
        var time: TimeInterval
        var duration: TimeInterval?
        var canvasWidth: Int
        var canvasHeight: Int
        var paletteID: Int
        var shown: [ShownObject]
    }

    /// Which pictures a cue shows: equal keys = the same subtitle (a fade, a re-draw, a move).
    private struct PictureKey: Equatable {
        var objectID: Int
        var generation: Int
    }

    /// The part of an object that is shown.
    private struct Part {
        var x: Int
        var y: Int
        var width: Int
        var height: Int

        func contains(_ other: Part) -> Bool {
            other.x >= x && other.y >= y && other.x + other.width <= x + width && other.y + other.height <= y + height
        }
    }

    private struct OpenCue {
        var start: TimeInterval
        /// start + BlockDuration of the display set that last drew it, when the file gives one.
        var deadline: TimeInterval?
        var key: [PictureKey]
        var parts: [Part]
        var bitmaps: [SubtitleBitmap]
        var opacity: UInt64
        var canvasWidth: Int
        var canvasHeight: Int
        var isForced: Bool
    }

    private(set) var skippedPackets = 0

    private var objects: [Int: StoredObject] = [:]
    /// The objects of the open cue as they were before the last epoch start.
    private var onScreen: [Int: StoredObject] = [:]
    private var storedBytes = 0
    private var generations = 0
    /// Palette id -> 256 entries packed as Y << 24 | Cr << 16 | Cb << 8 | alpha.
    private var palettes: [Int: [UInt32]] = [:]
    private var pendingObject: PendingObject?
    private var presentation: Presentation?
    private var open: OpenCue?

    // MARK: Packets

    func decode(packet: [UInt8], start: TimeInterval, duration: TimeInterval?,
                emit: (DecodedImageCue) throws -> Void) throws {
        var p = 0
        var damaged = false
        while p < packet.count {
            // Segments copied from a .sup file keep its 10-byte "PG" + PTS + DTS prefix.
            if packet[p] == 0x50, p + 13 <= packet.count, packet[p + 1] == 0x47, Segment.all.contains(packet[p + 10]) {
                p += 10
            }
            guard p + 3 <= packet.count else {
                damaged = true
                break
            }
            let type = packet[p]
            let size = Int(packet[p + 1]) << 8 | Int(packet[p + 2])
            guard p + 3 + size <= packet.count else {
                damaged = true
                break
            }
            let body = packet[(p + 3)..<(p + 3 + size)]
            p += 3 + size
            switch type {
            case Segment.presentation:
                if presentation != nil { try present(emit: emit) } // the previous set never ended
                if !readPresentation(body, time: start, duration: duration) { damaged = true }
            case Segment.palette:
                if !readPalette(body) { damaged = true }
            case Segment.object:
                if !readObject(body) { damaged = true }
            case Segment.end:
                try present(emit: emit)
            case Segment.window:
                break
            default:
                damaged = true
            }
        }
        if damaged { skippedPackets += 1 }
    }

    func finish(streamEnd: TimeInterval?, emit: (DecodedImageCue) throws -> Void) throws {
        if presentation != nil { try present(emit: emit) }
        guard let cue = open else { return }
        var end = cue.start + Limit.openEnd
        if let streamEnd, streamEnd > cue.start { end = min(end, streamEnd) }
        try close(at: end, emit: emit)
    }

    // MARK: Segments

    private func readPresentation(_ body: ArraySlice<UInt8>, time: TimeInterval, duration: TimeInterval?) -> Bool {
        let b = Array(body)
        guard b.count >= 11 else {
            presentation = nil
            return false
        }
        let state = b[7] & 0xC0
        if state == 0x80 {
            // Epoch start: nothing sent before is valid any more. What is on screen is only
            // remembered to recognise the same picture when the new epoch sends it again.
            let shown = Set(open?.key.map(\.objectID) ?? [])
            onScreen = objects.filter { shown.contains($0.key) }
            objects.removeAll()
            storedBytes = 0
            palettes.removeAll()
            pendingObject = nil
        }
        var shown: [ShownObject] = []
        var complete = true
        var p = 11
        for _ in 0..<Int(b[10]) {
            guard p + 8 <= b.count else {
                complete = false
                break
            }
            let flags = b[p + 3]
            var object = ShownObject(objectID: Int(b[p]) << 8 | Int(b[p + 1]), forced: flags & 0x40 != 0,
                                     x: Int(b[p + 4]) << 8 | Int(b[p + 5]), y: Int(b[p + 6]) << 8 | Int(b[p + 7]), crop: nil)
            p += 8
            if flags & 0x80 != 0 {
                guard p + 8 <= b.count else {
                    complete = false
                    break
                }
                object.crop = (Int(b[p]) << 8 | Int(b[p + 1]), Int(b[p + 2]) << 8 | Int(b[p + 3]),
                               Int(b[p + 4]) << 8 | Int(b[p + 5]), Int(b[p + 6]) << 8 | Int(b[p + 7]))
                p += 8
            }
            if shown.count < Limit.shownObjects { shown.append(object) }
        }
        presentation = Presentation(time: time, duration: duration,
                                    canvasWidth: Int(b[0]) << 8 | Int(b[1]), canvasHeight: Int(b[2]) << 8 | Int(b[3]),
                                    paletteID: Int(b[9]), shown: shown)
        return complete
    }

    private func readPalette(_ body: ArraySlice<UInt8>) -> Bool {
        let b = Array(body)
        guard b.count >= 2 else { return false }
        var palette = palettes[Int(b[0])] ?? [UInt32](repeating: 0, count: 256)
        var p = 2
        while p + 5 <= b.count {
            palette[Int(b[p])] = UInt32(b[p + 1]) << 24 | UInt32(b[p + 2]) << 16 | UInt32(b[p + 3]) << 8 | UInt32(b[p + 4])
            p += 5
        }
        palettes[Int(b[0])] = palette
        return p == b.count
    }

    private func readObject(_ body: ArraySlice<UInt8>) -> Bool {
        let b = Array(body)
        guard b.count >= 4 else {
            pendingObject = nil
            return false
        }
        let id = Int(b[0]) << 8 | Int(b[1])
        let first = b[3] & 0x80 != 0, last = b[3] & 0x40 != 0
        if first {
            pendingObject = nil
            guard b.count >= 11 else { return false }
            let length = Int(b[4]) << 16 | Int(b[5]) << 8 | Int(b[6]) // counts the 4 size bytes too
            let width = Int(b[7]) << 8 | Int(b[8]), height = Int(b[9]) << 8 | Int(b[10])
            guard width > 0, height > 0, width <= ImageSubtitleLimits.maxWidth, height <= ImageSubtitleLimits.maxHeight,
                  length >= 4, length - 4 <= Limit.objectData else {
                remove(objectID: id)
                return false
            }
            pendingObject = PendingObject(id: id, width: width, height: height, expectedLength: length - 4,
                                          data: Array(b[11...]))
        } else {
            guard var pending = pendingObject, pending.id == id, pending.data.count + b.count - 4 <= Limit.objectData else {
                pendingObject = nil
                return false
            }
            pendingObject = nil // (avoids a copy of the buffer)
            pending.data.append(contentsOf: b[4...])
            pendingObject = pending
        }
        guard last, let pending = pendingObject else { return true }
        pendingObject = nil
        guard pending.data.count >= pending.expectedLength else {
            remove(objectID: id) // a truncated picture would show half a line of text
            return false
        }
        store(pending)
        return true
    }

    private func remove(objectID: Int) {
        if let old = objects.removeValue(forKey: objectID) { storedBytes -= old.rle.count }
    }

    private func store(_ pending: PendingObject) {
        if let old = objects[pending.id], old.width == pending.width, old.height == pending.height, old.rle == pending.data {
            return // the same picture again (acquisition point): still the same subtitle
        }
        remove(objectID: pending.id)
        if let old = onScreen[pending.id], old.width == pending.width, old.height == pending.height, old.rle == pending.data {
            objects[pending.id] = old // the same picture again in a new epoch
            storedBytes += old.rle.count
            return
        }
        if objects.count >= Limit.epochObjects || storedBytes + pending.data.count > Limit.epochData {
            // No real stream comes here; keep only what is on screen.
            let shown = Set(open?.key.map(\.objectID) ?? [])
            objects = objects.filter { shown.contains($0.key) }
            storedBytes = objects.values.reduce(0) { $0 + $1.rle.count }
            guard objects.count < Limit.epochObjects, storedBytes + pending.data.count <= Limit.epochData else { return }
        }
        generations += 1
        objects[pending.id] = StoredObject(width: pending.width, height: pending.height, rle: pending.data, generation: generations)
        storedBytes += pending.data.count
    }

    // MARK: Display sets

    /// The display set is complete: start, continue or end a cue.
    private func present(emit: (DecodedImageCue) throws -> Void) throws {
        guard let set = presentation else { return }
        presentation = nil
        pendingObject = nil
        if let cue = open, let deadline = cue.deadline, deadline <= set.time {
            try close(at: deadline, emit: emit)
        }
        guard !set.shown.isEmpty else {
            try close(at: set.time, emit: emit)
            return
        }
        guard let drawn = draw(set) else {
            // Shows something that cannot be drawn (missing or damaged object or palette).
            skippedPackets += 1
            try close(at: set.time, emit: emit)
            return
        }
        guard drawn.opacity > 0 else {
            try close(at: set.time, emit: emit) // fully transparent = nothing on screen
            return
        }
        let deadline = set.duration.map { set.time + $0 }
        // The same pictures again: a fade step, a re-draw, a move, or a wipe that uncovers more
        // of them. (Another part of the same object is another subtitle.)
        let sameParts = open.map { cue in
            zip(cue.parts, drawn.parts).allSatisfy { $0.contains($1) || $1.contains($0) }
        } ?? false
        if var cue = open, cue.key == drawn.key, sameParts {
            // Keep the most opaque version.
            open = nil
            if drawn.opacity > cue.opacity {
                cue.parts = drawn.parts
                cue.bitmaps = drawn.bitmaps
                cue.opacity = drawn.opacity
                cue.canvasWidth = set.canvasWidth
                cue.canvasHeight = set.canvasHeight
            }
            cue.isForced = cue.isForced || drawn.isForced
            cue.deadline = deadline
            open = cue
            return
        }
        try close(at: set.time, emit: emit)
        open = OpenCue(start: set.time, deadline: deadline, key: drawn.key, parts: drawn.parts, bitmaps: drawn.bitmaps, opacity: drawn.opacity,
                       canvasWidth: set.canvasWidth, canvasHeight: set.canvasHeight, isForced: drawn.isForced)
    }

    private func close(at time: TimeInterval, emit: (DecodedImageCue) throws -> Void) throws {
        guard let cue = open else { return }
        open = nil
        onScreen.removeAll()
        let end = min(time, cue.deadline ?? time)
        guard end > cue.start else { return }
        try emit(DecodedImageCue(start: cue.start, end: end, bitmaps: cue.bitmaps, canvasWidth: cue.canvasWidth,
                                 canvasHeight: cue.canvasHeight, isForced: cue.isForced))
    }

    private func draw(_ set: Presentation) -> (key: [PictureKey], parts: [Part], bitmaps: [SubtitleBitmap], opacity: UInt64, isForced: Bool)? {
        guard let palette = palettes[set.paletteID] ?? (palettes.count == 1 ? palettes.first?.value : nil) else { return nil }
        let colours = Self.rgbaTable(palette, bt709: set.canvasHeight >= 600)
        var key: [PictureKey] = []
        var parts: [Part] = []
        var pictures: [SubtitleBitmap] = []
        var opacity: UInt64 = 0
        var forced = false
        var budget = ImageSubtitleLimits.maxPixelsPerCue
        for shown in set.shown {
            guard let object = objects[shown.objectID] else { continue }
            var rect = (x: 0, y: 0, width: object.width, height: object.height)
            if let crop = shown.crop {
                let x0 = min(crop.x, object.width), y0 = min(crop.y, object.height)
                rect = (x0, y0, min(crop.width, object.width - x0), min(crop.height, object.height - y0))
            }
            guard rect.width > 0, rect.height > 0, rect.width * rect.height <= budget else { continue }
            budget -= rect.width * rect.height
            let indices = Self.decodeRLE(object.rle, width: object.width, height: object.height)
            var rgba = [UInt8](repeating: 0, count: rect.width * rect.height * 4)
            var alphaSum: UInt64 = 0
            rgba.withUnsafeMutableBufferPointer { out in
                indices.withUnsafeBufferPointer { source in
                    colours.withUnsafeBufferPointer { table in
                        var o = 0
                        for row in rect.y..<(rect.y + rect.height) {
                            var i = row * object.width + rect.x
                            for _ in 0..<rect.width {
                                let colour = table[Int(source[i])]
                                out[o] = UInt8(truncatingIfNeeded: colour >> 24)
                                out[o + 1] = UInt8(truncatingIfNeeded: colour >> 16)
                                out[o + 2] = UInt8(truncatingIfNeeded: colour >> 8)
                                out[o + 3] = UInt8(truncatingIfNeeded: colour)
                                alphaSum += UInt64(colour & 0xFF)
                                i += 1
                                o += 4
                            }
                        }
                    }
                }
            }
            key.append(PictureKey(objectID: shown.objectID, generation: object.generation))
            parts.append(Part(x: rect.x, y: rect.y, width: rect.width, height: rect.height))
            pictures.append(SubtitleBitmap(width: rect.width, height: rect.height, rgba: rgba, x: shown.x, y: shown.y))
            opacity += alphaSum
            forced = forced || shown.forced
        }
        guard !pictures.isEmpty else { return nil }
        // Top to bottom, then left to right (stable for equal positions).
        let order = pictures.indices.sorted { a, b in
            (pictures[a].y, pictures[a].x, a) < (pictures[b].y, pictures[b].x, b)
        }
        return (key, parts, order.map { pictures[$0] }, opacity, forced)
    }

    // MARK: Pixels

    /// Run-length data -> one palette index per pixel. Missing data leaves index 0 rows; extra
    /// pixels in a line and extra lines are dropped.
    static func decodeRLE(_ data: [UInt8], width: Int, height: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: width * height)
        guard width > 0, height > 0 else { return out }
        out.withUnsafeMutableBufferPointer { pixels in
            data.withUnsafeBufferPointer { input in
                let count = input.count
                var p = 0, x = 0, y = 0
                while p < count, y < height {
                    let first = input[p]
                    p += 1
                    var run = 1
                    var colour = first
                    if first == 0 {
                        guard p < count else { break }
                        let flags = input[p]
                        p += 1
                        run = Int(flags & 0x3F)
                        colour = 0
                        if flags & 0x40 != 0 {
                            guard p < count else { break }
                            run = run << 8 | Int(input[p])
                            p += 1
                        }
                        if flags & 0x80 != 0 {
                            guard p < count else { break }
                            colour = input[p]
                            p += 1
                        }
                        if run == 0 {
                            x = 0 // end of line
                            y += 1
                            continue
                        }
                    }
                    let n = min(run, width - x)
                    if n > 0, colour != 0 {
                        let base = y * width + x
                        for i in base..<(base + n) { pixels[i] = colour }
                    }
                    x += max(n, 0)
                }
            }
        }
        return out
    }

    /// Palette (Y, Cr, Cb, alpha; limited range) -> R << 24 | G << 16 | B << 8 | alpha.
    static func rgbaTable(_ palette: [UInt32], bt709: Bool) -> [UInt32] {
        palette.map { entry in
            guard entry & 0xFF != 0 else { return 0 } // fully transparent: the colour does not matter
            let rgb = rgb(y: UInt8(truncatingIfNeeded: entry >> 24), cr: UInt8(truncatingIfNeeded: entry >> 16),
                          cb: UInt8(truncatingIfNeeded: entry >> 8), bt709: bt709)
            return UInt32(rgb.r) << 24 | UInt32(rgb.g) << 16 | UInt32(rgb.b) << 8 | (entry & 0xFF)
        }
    }

    /// Limited-range Y'CbCr -> full-range R'G'B' (BT.709 for HD, BT.601 for SD).
    static func rgb(y: UInt8, cr: UInt8, cb: UInt8, bt709: Bool) -> (r: UInt8, g: UInt8, b: UInt8) {
        let luma = 1.164383 * (Double(y) - 16)
        let u = Double(cb) - 128, v = Double(cr) - 128
        let r, g, b: Double
        if bt709 {
            r = luma + 1.792741 * v
            g = luma - 0.213249 * u - 0.532909 * v
            b = luma + 2.112402 * u
        } else {
            r = luma + 1.596027 * v
            g = luma - 0.391762 * u - 0.812968 * v
            b = luma + 2.017232 * u
        }
        func byte(_ value: Double) -> UInt8 { UInt8(max(0, min(255, value.rounded()))) }
        return (byte(r), byte(g), byte(b))
    }
}
