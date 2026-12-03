import Foundation

// Turns the pictures of an image subtitle cue into what text recognisers read best: dark text on
// a white background, large enough, with a margin.
//
// Subtitle pictures are light text with a dark outline (or a shadow, or a box) on transparency,
// in whatever colours the disc uses. Recognisers stumble over the outline, so only the FILL of
// the letters is kept. Which colour is the fill is found from the picture's structure, not from
// fixed colours: the outline (or box) is the colour that touches transparency, the fill is the
// colour enclosed by it. Text without an outline has a single colour, which is then the fill.

/// 8-bit grayscale picture prepared for text recognition: dark text on a white background.
public struct OCRImage: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let gray: [UInt8]              // row-major, top row first; 0 = black, 255 = white

    public init(width: Int, height: Int, gray: [UInt8]) {
        self.width = width
        self.height = height
        self.gray = gray
    }
}

public enum ImageSubtitlePreprocessor {
    /// Stacks the cue's pictures top to bottom (in their on-screen order, keeping horizontal
    /// alignment), turns the text fill dark on white (the outline/shadow becomes background),
    /// upscales small text and adds a margin. nil when the cue has no visible pixels.
    public static func ocrImage(for cue: ImageSubtitleCue) -> OCRImage? {
        prepare(cue)?.image
    }

    // MARK: Tuning

    /// Capital letters smaller than this (in pixels) are scaled up to it.
    static let targetCapitalHeight = 36.0
    static let maximumScale = 4.0
    static let minimumMargin = 16
    /// Largest output width and height.
    static let maximumSide = 2400

    // MARK: Pipeline

    /// The result with the numbers that led to it (tests look at them).
    struct Prepared {
        var image: OCRImage
        /// Output pixels per source pixel.
        var scale: Double
        var margin: Int
        /// Estimated height of a capital letter in source pixels.
        var capitalHeight: Double
        /// How each picture was read (in stacking order).
        var styles: [Style]
    }

    /// What the colours of one picture were taken to be.
    struct Style: Equatable {
        /// False for text of a single colour (no outline, shadow or box).
        var hasOutline: Bool
        /// The fill colour (R, G, B).
        var fill: [UInt8]
        /// The outline / shadow / box colour; equal to `fill` when there is none.
        var outline: [UInt8]
    }

    /// One picture as "ink": 255 where the fill of a letter is, 0 elsewhere, cropped to the ink.
    struct InkLayer {
        var width: Int
        var height: Int
        var ink: [UInt8]
        /// Top-left corner on the video canvas.
        var x: Int
        var y: Int
        var style: Style
    }

    static func prepare(_ cue: ImageSubtitleCue) -> Prepared? {
        var layers: [InkLayer] = []
        for bitmap in cue.bitmaps where bitmap.isConsistent {
            if let layer = inkLayer(bitmap) { layers.append(layer) }
        }
        guard !layers.isEmpty else { return nil }
        let order = layers.indices.sorted { a, b in (layers[a].y, layers[a].x, a) < (layers[b].y, layers[b].x, b) }
        layers = order.map { layers[$0] }
        // Pictures further apart than any screen is wide: their horizontal places mean nothing.
        if let left = layers.map(\.x).min(), let right = layers.map({ $0.x + $0.width }).max(), right - left > 8192 {
            for i in layers.indices { layers[i].x = 0 }
        }

        let capital = capitalHeight(of: layers)
        let gapRange = max(2, Int((0.5 * capital).rounded()))...max(3, Int((1.2 * capital).rounded()))
        var stacked = stack(layers, gap: gapRange)
        squeezeBlankRows(&stacked, longerThan: gapRange.upperBound)

        var scale = capital < targetCapitalHeight ? min(maximumScale, targetCapitalHeight / capital) : 1
        if scale < 1.12 { scale = 1 }
        var margin = min(48, max(minimumMargin, Int((0.5 * capital * scale).rounded())))
        let room = Double(maximumSide - 2 * margin)
        let fit = min(room / Double(stacked.width), room / Double(stacked.height))
        if scale > fit {
            scale = fit
            margin = minimumMargin
        }
        let width = max(1, Int((Double(stacked.width) * scale).rounded()))
        let height = max(1, Int((Double(stacked.height) * scale).rounded()))
        let ink = scale == 1 ? stacked.ink : resample(stacked.ink, width: stacked.width, height: stacked.height,
                                                      toWidth: width, toHeight: height)
        let outWidth = width + 2 * margin, outHeight = height + 2 * margin
        var gray = [UInt8](repeating: 255, count: outWidth * outHeight)
        gray.withUnsafeMutableBufferPointer { out in
            ink.withUnsafeBufferPointer { source in
                for y in 0..<height {
                    let row = (y + margin) * outWidth + margin
                    for x in 0..<width { out[row + x] = 255 - source[y * width + x] }
                }
            }
        }
        return Prepared(image: OCRImage(width: outWidth, height: outHeight, gray: gray), scale: scale, margin: margin,
                        capitalHeight: capital, styles: layers.map(\.style))
    }

    // MARK: Fill and outline

    /// Pixels of similar colour (weighted by their alpha).
    private struct ColourGroup {
        var weight = 0.0
        var red = 0.0, green = 0.0, blue = 0.0
        var depth = 0.0
        var seed: (Double, Double, Double) = (0, 0, 0)

        var colour: (Double, Double, Double) { weight > 0 ? (red / weight, green / weight, blue / weight) : seed }
        var meanDepth: Double { weight > 0 ? depth / weight : 0 }
    }

    private static func distance(_ a: (Double, Double, Double), _ b: (Double, Double, Double)) -> Double {
        let dr = a.0 - b.0, dg = a.1 - b.1, db = a.2 - b.2
        return (dr * dr + dg * dg + db * db).squareRoot()
    }

    /// How far `c` is on the way from `from` (0) to `to` (1), unclamped.
    private static func position(of c: (Double, Double, Double), from: (Double, Double, Double), to: (Double, Double, Double)) -> Double {
        let ax = to.0 - from.0, ay = to.1 - from.1, az = to.2 - from.2
        let length = ax * ax + ay * ay + az * az
        guard length > 0 else { return 0 }
        return ((c.0 - from.0) * ax + (c.1 - from.1) * ay + (c.2 - from.2) * az) / length
    }

    static func inkLayer(_ bitmap: SubtitleBitmap) -> InkLayer? {
        let width = bitmap.width, height = bitmap.height, count = width * height
        var maxAlpha = 0
        bitmap.rgba.withUnsafeBufferPointer { p in
            for i in 0..<count where Int(p[i * 4 + 3]) > maxAlpha { maxAlpha = Int(p[i * 4 + 3]) }
        }
        guard maxAlpha > 0 else { return nil }
        // Faint pixels (the soft rim of an outline) count as transparent when looking at structure.
        let visibleFrom = max(1, maxAlpha / 4)

        // Depth: chessboard distance to the nearest transparent pixel (outside the picture counts).
        var depth = [UInt8](repeating: 0, count: count)
        depth.withUnsafeMutableBufferPointer { d in
            bitmap.rgba.withUnsafeBufferPointer { p in
                for y in 0..<height {
                    for x in 0..<width {
                        let i = y * width + x
                        guard Int(p[i * 4 + 3]) >= visibleFrom else { continue }
                        var least = 0
                        if x > 0, y > 0, x < width - 1 {
                            least = Int(min(min(d[i - 1], d[i - width - 1]), min(d[i - width], d[i - width + 1])))
                        }
                        d[i] = UInt8(min(254, least) + 1)
                    }
                }
                for y in stride(from: height - 1, through: 0, by: -1) {
                    for x in stride(from: width - 1, through: 0, by: -1) {
                        let i = y * width + x
                        guard d[i] > 1 else { continue }
                        var least = 0
                        if x > 0, y < height - 1, x < width - 1 {
                            least = Int(min(min(d[i + 1], d[i + width + 1]), min(d[i + width], d[i + width - 1])))
                        }
                        if least + 1 < Int(d[i]) { d[i] = UInt8(least + 1) }
                    }
                }
            }
        }

        // Colours of the visible pixels, in 4096 bins, then grouped.
        var bins = [ColourGroup](repeating: ColourGroup(), count: 4096)
        bins.withUnsafeMutableBufferPointer { b in
            bitmap.rgba.withUnsafeBufferPointer { p in
                depth.withUnsafeBufferPointer { d in
                    for i in 0..<count where d[i] > 0 {
                        let r = p[i * 4], g = p[i * 4 + 1], bl = p[i * 4 + 2]
                        let a = Double(p[i * 4 + 3])
                        let bin = Int(r >> 4) << 8 | Int(g >> 4) << 4 | Int(bl >> 4)
                        b[bin].weight += a
                        b[bin].red += a * Double(r)
                        b[bin].green += a * Double(g)
                        b[bin].blue += a * Double(bl)
                        b[bin].depth += a * Double(d[i])
                    }
                }
            }
        }
        var groups: [ColourGroup] = []
        var groupOfBin = [Int](repeating: 0, count: 4096)
        let used = (0..<4096).filter { bins[$0].weight > 0 }.sorted { a, b in
            bins[a].weight != bins[b].weight ? bins[a].weight > bins[b].weight : a < b
        }
        for index in used {
            let bin = bins[index]
            let colour = bin.colour
            var nearest = -1
            var nearestDistance = Double.infinity
            for (k, group) in groups.enumerated() {
                let d = distance(colour, group.seed)
                if d < nearestDistance {
                    nearest = k
                    nearestDistance = d
                }
            }
            if nearest >= 0, nearestDistance < 48 || groups.count >= 24 {
                groups[nearest].weight += bin.weight
                groups[nearest].red += bin.red
                groups[nearest].green += bin.green
                groups[nearest].blue += bin.blue
                groups[nearest].depth += bin.depth
                groupOfBin[index] = nearest
            } else {
                var group = bin
                group.seed = colour
                groupOfBin[index] = groups.count
                groups.append(group)
            }
        }

        // Only colours with some share of the picture take part; the others (anti-aliasing
        // steps, stray palette entries) count as the nearest of those.
        let total = groups.reduce(0) { $0 + $1.weight }
        let main = groups.indices.filter { groups[$0].weight >= 0.04 * total }
            .sorted { a, b in groups[a].weight != groups[b].weight ? groups[a].weight > groups[b].weight : a < b }
        func nearest(_ colour: (Double, Double, Double), among candidates: [(Double, Double, Double)]) -> Int {
            var best = 0
            var bestDistance = Double.infinity
            for (k, candidate) in candidates.enumerated() {
                let d = distance(colour, candidate)
                if d < bestDistance {
                    best = k
                    bestDistance = d
                }
            }
            return best
        }
        let mainColours = main.map { groups[$0].colour }
        var mainOfGroup = groups.indices.map { nearest(groups[$0].colour, among: mainColours) }
        for (k, g) in main.enumerated() { mainOfGroup[g] = k }

        // Who touches whom: pixel sides of colour a that face colour b (or transparency, last index).
        var member = [UInt8](repeating: 0, count: count) // main colour + 1; 0 = not visible
        var mainSides = [[Double]](repeating: [Double](repeating: 0, count: main.count + 1), count: main.count + 1)
        member.withUnsafeMutableBufferPointer { m in
            bitmap.rgba.withUnsafeBufferPointer { p in
                depth.withUnsafeBufferPointer { d in
                    for i in 0..<count where d[i] > 0 {
                        let bin = Int(p[i * 4] >> 4) << 8 | Int(p[i * 4 + 1] >> 4) << 4 | Int(p[i * 4 + 2] >> 4)
                        m[i] = UInt8(mainOfGroup[groupOfBin[bin]] + 1)
                    }
                }
            }
            for y in 0..<height {
                for x in 0..<width {
                    let i = y * width + x
                    guard m[i] > 0 else { continue }
                    let a = Int(m[i]) - 1
                    let neighbours = (x > 0 ? Int(m[i - 1]) : 0, x < width - 1 ? Int(m[i + 1]) : 0,
                                      y > 0 ? Int(m[i - width]) : 0, y < height - 1 ? Int(m[i + width]) : 0)
                    for n in [neighbours.0, neighbours.1, neighbours.2, neighbours.3] where n - 1 != a {
                        mainSides[a][n == 0 ? main.count : n - 1] += 1
                    }
                }
            }
        }

        // Blends are not colours of their own: a colour between two heavier ones that does not
        // touch transparency is anti-aliasing (the grey steps between a black outline and a
        // white fill) and counts as the nearer of the two. What is left are the picture's real
        // colours ("parts"): fill, outline, rim, shadow, box.
        var parts: [Int] = [] // indices into `main`
        for k in main.indices {
            let ownBorder = mainSides[k].reduce(0, +)
            let exposed = ownBorder > 0 && mainSides[k][main.count] >= 0.2 * ownBorder
            var blend = false
            if !exposed {
                search: for a in parts {
                    for b in parts where b != a {
                        let along = position(of: mainColours[k], from: mainColours[a], to: mainColours[b])
                        guard along > 0.08, along < 0.92 else { continue }
                        let foot = (mainColours[a].0 + along * (mainColours[b].0 - mainColours[a].0),
                                    mainColours[a].1 + along * (mainColours[b].1 - mainColours[a].1),
                                    mainColours[a].2 + along * (mainColours[b].2 - mainColours[a].2))
                        if distance(mainColours[k], foot) < 45 {
                            blend = true
                            break search
                        }
                    }
                }
            }
            if !blend { parts.append(k) }
        }
        let colours = parts.map { mainColours[$0] }
        let depths = parts.map { groups[main[$0]].meanDepth }
        let transparent = parts.count
        var partOfMain = main.indices.map { nearest(mainColours[$0], among: colours) }
        for (index, k) in parts.enumerated() { partOfMain[k] = index }
        partOfMain.append(transparent)
        var sides = [[Double]](repeating: [Double](repeating: 0, count: transparent + 1), count: transparent + 1)
        for a in 0..<main.count {
            for b in 0...main.count where partOfMain[a] != partOfMain[b] {
                sides[partOfMain[a]][partOfMain[b]] += mainSides[a][b]
            }
        }
        for a in 0..<transparent { sides[transparent][a] = sides[a][transparent] }
        let border = sides.map { $0.reduce(0, +) }
        func touching(_ a: Int, _ b: Int) -> Bool {
            sides[a][b] > 0 && sides[a][b] >= 0.25 * min(border[a], border[b])
        }

        // Layers: 1 = touches transparency (an outline, a box, plain text), 2 = enclosed by a
        // layer-1 colour (the fill of outlined text), 3 = enclosed by that (the fill when the
        // outline has a rim of its own), …
        var outline = (0..<transparent).max { sides[$0][transparent] < sides[$1][transparent] } ?? 0
        var layer = [Int](repeating: 0, count: transparent)
        for a in 0..<transparent where a == outline || touching(a, transparent) { layer[a] = 1 }
        var level = 1
        while true {
            let next = (0..<transparent).filter { a in layer[a] == 0 && (0..<transparent).contains { layer[$0] == level && touching(a, $0) } }
            guard !next.isEmpty else { break }
            for a in next { layer[a] = level + 1 }
            level += 1
        }
        for a in 0..<transparent where layer[a] == 0 { layer[a] = 1 }

        // The fill is the innermost colour that differs from the outline.
        func fillScore(_ a: Int) -> Double {
            let far = distance(colours[a], colours[outline])
            guard a != outline, layer[a] >= 2, far >= 80 else { return -1 }
            return Double(layer[a]) * (0.5 + 0.5 * min(1, far / 441.7))
        }
        var fill: Int?
        for a in 0..<transparent where fillScore(a) > 0 {
            if let current = fill, fillScore(current) >= fillScore(a) { continue }
            fill = a
        }
        if fill == nil, border[transparent] > 0, sides[outline][transparent] / border[transparent] < 0.6 {
            // No colour owns the edge: text with a drop shadow on one side. The text is the thicker colour.
            let others = (0..<transparent).filter { $0 != outline && distance(colours[$0], colours[outline]) >= 80 }
            if let other = others.max(by: { sides[$0][transparent] < sides[$1][transparent] }) {
                if depths[outline] >= depths[other] + 0.25 {
                    fill = outline
                    outline = other
                } else if depths[other] >= depths[outline] + 0.25 {
                    fill = other
                }
            }
        }

        var fills: [(Double, Double, Double)] = []
        var background = colours.isEmpty ? (0, 0, 0) : colours[outline]
        var muted = [Bool](repeating: false, count: transparent + 1)
        if let fill {
            let fillColour = colours[fill]
            if layer[fill] > 2 {
                // Several rings around the fill. The fill is measured against the ring directly
                // around it — unless that ring is a blend of its two neighbours (anti-aliasing
                // between outline and fill), then against the next one out. What lies outside
                // the chosen ring (a rim around the outline) is background whatever its colour.
                func ring(around a: Int) -> Int? {
                    (0..<transparent).filter { layer[$0] == layer[a] - 1 }.max { sides[a][$0] < sides[a][$1] }
                }
                var chosen = ring(around: fill) ?? outline
                while layer[chosen] > 1, let outer = ring(around: chosen) {
                    let along = position(of: colours[chosen], from: colours[outer], to: fillColour)
                    let foot = (colours[outer].0 + along * (fillColour.0 - colours[outer].0),
                                colours[outer].1 + along * (fillColour.1 - colours[outer].1),
                                colours[outer].2 + along * (fillColour.2 - colours[outer].2))
                    guard along > 0.15, along < 0.85, distance(colours[chosen], foot) < 60 else { break }
                    chosen = outer
                }
                outline = chosen
                background = colours[outline]
                for a in 0..<transparent where layer[a] < layer[outline] { muted[a] = true }
            }
            if layer[outline] == 1 {
                // A rim close to the fill colour (light grey around white) is anti-aliasing, not an
                // outline: measure such text against the opposite of the fill instead.
                let luma = 0.299 * fillColour.0 + 0.587 * fillColour.1 + 0.114 * fillColour.2
                let opposite: (Double, Double, Double) = luma >= 128 ? (0, 0, 0) : (255, 255, 255)
                if position(of: background, from: opposite, to: fillColour) >= 0.5 { background = opposite }
            }
            fills = [fillColour]
            // Further fill colours (a second speaker in another colour): inside the outline too
            // and not a blend of fill and outline.
            for a in 0..<transparent where fills.count < 3 && a != fill && a != outline && layer[a] > layer[outline] {
                let colour = colours[a]
                guard distance(colour, colours[outline]) >= 80, distance(colour, fillColour) >= 80 else { continue }
                let along = position(of: colour, from: background, to: fillColour)
                let foot = (background.0 + along * (fillColour.0 - background.0), background.1 + along * (fillColour.1 - background.1),
                            background.2 + along * (fillColour.2 - background.2))
                if distance(colour, foot) >= 70 { fills.append(colour) }
            }
        }

        // Ink = how much of a pixel is fill, times its coverage.
        var ink = [UInt8](repeating: 0, count: count)
        var strongest = 0
        ink.withUnsafeMutableBufferPointer { out in
            bitmap.rgba.withUnsafeBufferPointer { p in
                for i in 0..<count {
                    let alpha = Int(p[i * 4 + 3])
                    guard alpha > 0 else { continue }
                    var amount = 1.0
                    if !fills.isEmpty {
                        if member[i] > 0, muted[partOfMain[Int(member[i]) - 1]] { continue }
                        let colour = (Double(p[i * 4]), Double(p[i * 4 + 1]), Double(p[i * 4 + 2]))
                        amount = 0
                        for fillColour in fills {
                            amount = max(amount, position(of: colour, from: background, to: fillColour))
                        }
                        amount = min(1, amount)
                    }
                    let value = Int((255 * amount * Double(alpha) / Double(maxAlpha)).rounded())
                    out[i] = UInt8(max(0, min(255, value)))
                    if value > strongest { strongest = value }
                }
            }
        }
        guard strongest >= 48 else { return nil }
        if strongest < 250 {
            // A fill that is itself half transparent: stretch it to full black.
            for i in 0..<count { ink[i] = UInt8(min(255, Int(ink[i]) * 255 / strongest)) }
        }

        // Crop to the ink.
        var minX = width, maxX = -1, minY = height, maxY = -1
        for y in 0..<height {
            for x in 0..<width where ink[y * width + x] >= 32 {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        let cropWidth = maxX - minX + 1, cropHeight = maxY - minY + 1
        var cropped = [UInt8](repeating: 0, count: cropWidth * cropHeight)
        for y in 0..<cropHeight {
            let from = (y + minY) * width + minX
            cropped.replaceSubrange((y * cropWidth)..<((y + 1) * cropWidth), with: ink[from..<(from + cropWidth)])
        }
        func bytes(_ c: (Double, Double, Double)) -> [UInt8] { [c.0, c.1, c.2].map { UInt8(max(0, min(255, $0.rounded()))) } }
        let edge = colours.isEmpty ? (0, 0, 0) : colours[outline]
        let style = Style(hasOutline: !fills.isEmpty, fill: bytes(fills.first ?? edge), outline: bytes(edge))
        return InkLayer(width: cropWidth, height: cropHeight, ink: cropped, x: bitmap.x + minX, y: bitmap.y + minY, style: style)
    }

    // MARK: Text size

    /// Estimated height of a capital letter, from the heights of the connected ink shapes
    /// (letters; whole words when the letters touch).
    static func capitalHeight(of layers: [InkLayer]) -> Double {
        var heights: [Int] = []
        for layer in layers { heights.append(contentsOf: shapeHeights(layer.ink, width: layer.width, height: layer.height)) }
        heights.sort()
        guard let tallest = heights.last else { return Double(layers.map(\.height).max() ?? 1) }
        // The tall shapes are the capitals and ascenders. With enough shapes the tallest tenth
        // is left out, so a box, a rule or a bracket does not pass for a letter.
        return Double(max(1, heights.count >= 10 ? heights[(heights.count - 1) * 9 / 10] : tallest))
    }

    /// Heights of the 8-connected shapes of ink (at least half ink) with 3 or more pixels.
    static func shapeHeights(_ ink: [UInt8], width: Int, height: Int) -> [Int] {
        var heights: [Int] = []
        var seen = [Bool](repeating: false, count: width * height)
        var stack: [Int] = []
        ink.withUnsafeBufferPointer { source in
            seen.withUnsafeMutableBufferPointer { visited in
                for origin in 0..<(width * height) where source[origin] >= 128 && !visited[origin] {
                    var top = origin / width, bottom = top, area = 0
                    visited[origin] = true
                    stack.append(origin)
                    while let i = stack.popLast() {
                        area += 1
                        let x = i % width, y = i / width
                        if y < top { top = y }
                        if y > bottom { bottom = y }
                        for ny in max(0, y - 1)...min(height - 1, y + 1) {
                            for nx in max(0, x - 1)...min(width - 1, x + 1) {
                                let n = ny * width + nx
                                if source[n] >= 128, !visited[n] {
                                    visited[n] = true
                                    stack.append(n)
                                }
                            }
                        }
                    }
                    if area >= 3 { heights.append(bottom - top + 1) }
                }
            }
        }
        return heights
    }

    // MARK: Layout

    struct Sheet {
        var width: Int
        var height: Int
        var ink: [UInt8]
    }

    /// Pictures one under the other in the given order, each at its own horizontal position; the
    /// vertical gaps are the on-screen ones, kept inside `gap`.
    static func stack(_ layers: [InkLayer], gap: ClosedRange<Int>) -> Sheet {
        let left = layers.map(\.x).min() ?? 0
        let width = (layers.map { $0.x + $0.width }.max() ?? 1) - left
        var tops: [Int] = []
        var height = 0
        for (i, layer) in layers.enumerated() {
            if i > 0 {
                let previous = layers[i - 1]
                height += min(gap.upperBound, max(gap.lowerBound, layer.y - (previous.y + previous.height)))
            }
            tops.append(height)
            height += layer.height
        }
        var ink = [UInt8](repeating: 0, count: width * height)
        for (layer, top) in zip(layers, tops) {
            for y in 0..<layer.height {
                let to = (top + y) * width + (layer.x - left)
                ink.replaceSubrange(to..<(to + layer.width), with: layer.ink[(y * layer.width)..<((y + 1) * layer.width)])
            }
        }
        return Sheet(width: width, height: height, ink: ink)
    }

    /// Shortens runs of rows without ink that are longer than `limit` to `limit` (text at the top
    /// and at the bottom of the screen in one picture).
    static func squeezeBlankRows(_ sheet: inout Sheet, longerThan limit: Int) {
        let width = sheet.width
        var keep: [Int] = []
        var blank = 0
        for y in 0..<sheet.height {
            let row = sheet.ink[(y * width)..<((y + 1) * width)]
            if row.contains(where: { $0 >= 96 }) {
                blank = 0
            } else {
                blank += 1
                if blank > limit { continue }
            }
            keep.append(y)
        }
        guard keep.count < sheet.height else { return }
        var ink = [UInt8]()
        ink.reserveCapacity(keep.count * width)
        for y in keep { ink.append(contentsOf: sheet.ink[(y * width)..<((y + 1) * width)]) }
        sheet = Sheet(width: width, height: keep.count, ink: ink)
    }

    // MARK: Scaling

    /// Resizes with a cubic filter (Mitchell–Netravali), widened when shrinking so nothing aliases.
    static func resample(_ source: [UInt8], width: Int, height: Int, toWidth: Int, toHeight: Int) -> [UInt8] {
        let horizontal = taps(from: width, to: toWidth)
        let vertical = taps(from: height, to: toHeight)
        var rows = [Float](repeating: 0, count: toWidth * height)
        rows.withUnsafeMutableBufferPointer { out in
            source.withUnsafeBufferPointer { input in
                for y in 0..<height {
                    for x in 0..<toWidth {
                        var sum: Float = 0
                        for k in 0..<horizontal.count {
                            sum += horizontal.weights[x * horizontal.count + k] * Float(input[y * width + horizontal.indices[x * horizontal.count + k]])
                        }
                        out[y * toWidth + x] = sum
                    }
                }
            }
        }
        var result = [UInt8](repeating: 0, count: toWidth * toHeight)
        result.withUnsafeMutableBufferPointer { out in
            rows.withUnsafeBufferPointer { input in
                for y in 0..<toHeight {
                    for x in 0..<toWidth {
                        var sum: Float = 0
                        for k in 0..<vertical.count {
                            sum += vertical.weights[y * vertical.count + k] * input[vertical.indices[y * vertical.count + k] * toWidth + x]
                        }
                        out[y * toWidth + x] = UInt8(max(0, min(255, sum.rounded())))
                    }
                }
            }
        }
        return result
    }

    /// For every output position: `count` source positions and their weights (which sum to 1).
    private static func taps(from: Int, to: Int) -> (count: Int, indices: [Int], weights: [Float]) {
        let ratio = Double(to) / Double(from)
        let stretch = max(1, 1 / ratio)
        let support = 2 * stretch
        let count = Int((2 * support).rounded(.up)) + 1
        var indices = [Int](repeating: 0, count: to * count)
        var weights = [Float](repeating: 0, count: to * count)
        for o in 0..<to {
            let centre = (Double(o) + 0.5) / ratio - 0.5
            let first = Int((centre - support).rounded(.down)) + 1
            var sum = 0.0
            var row = [Double](repeating: 0, count: count)
            for k in 0..<count {
                row[k] = cubic((Double(first + k) - centre) / stretch)
                sum += row[k]
            }
            for k in 0..<count {
                indices[o * count + k] = min(from - 1, max(0, first + k))
                weights[o * count + k] = Float(sum != 0 ? row[k] / sum : (k == 0 ? 1 : 0))
            }
        }
        return (count, indices, weights)
    }

    /// Mitchell–Netravali filter (B = C = 1/3): smooth without visible ringing.
    private static func cubic(_ t: Double) -> Double {
        let x = abs(t)
        let b = 1.0 / 3, c = 1.0 / 3
        if x < 1 {
            return ((12 - 9 * b - 6 * c) * x * x * x + (-18 + 12 * b + 6 * c) * x * x + (6 - 2 * b)) / 6
        }
        if x < 2 {
            return ((-b - 6 * c) * x * x * x + (6 * b + 30 * c) * x * x + (-12 * b - 48 * c) * x + (8 * b + 24 * c)) / 6
        }
        return 0
    }
}
