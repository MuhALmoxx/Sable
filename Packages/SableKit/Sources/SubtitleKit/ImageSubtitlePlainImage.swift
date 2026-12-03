import Foundation

// A second way to prepare an image subtitle cue for a text recogniser, for pictures whose style
// the fill-and-outline analysis of `ocrImage(for:)` does not understand (glows, gradients, several
// rims): the recogniser then reads little or nothing from the first picture and is shown this one.
// No guess is made here. The pictures are drawn as they look over a video, on a mid-grey screen,
// where a light fill with a dark outline — or the other way round — both stand out.

extension ImageSubtitlePreprocessor {
    /// Grey level of the screen the pictures are drawn on.
    static let plainBackground: UInt8 = 128
    /// Pixels fainter than this do not count as visible when the picture is cropped.
    private static let plainVisibleAlpha: UInt8 = 24
    private static let plainMargin = 24
    /// Largest area (in source pixels) that is drawn; cues that spread further give nil.
    private static let plainMaximumArea = 4096 * 2160

    /// The cue's pictures at their on-screen places over mid-grey, as grey levels, cropped to
    /// what is visible, with a margin. DVD-sized pictures are enlarged. nil when the cue has no
    /// visible pixels.
    public static func plainImage(for cue: ImageSubtitleCue) -> OCRImage? {
        struct Visible {
            var bitmap: SubtitleBitmap
            /// Bounds of the visible pixels inside the bitmap (inclusive).
            var minX: Int, minY: Int, maxX: Int, maxY: Int
        }
        var pictures: [Visible] = []
        for bitmap in cue.bitmaps where bitmap.isConsistent {
            var minX = bitmap.width, maxX = -1, minY = bitmap.height, maxY = -1
            bitmap.rgba.withUnsafeBufferPointer { p in
                for y in 0..<bitmap.height {
                    let row = y * bitmap.width
                    for x in 0..<bitmap.width where p[(row + x) * 4 + 3] >= plainVisibleAlpha {
                        if x < minX { minX = x }
                        if x > maxX { maxX = x }
                        if y < minY { minY = y }
                        if y > maxY { maxY = y }
                    }
                }
            }
            if maxX >= minX, maxY >= minY {
                pictures.append(Visible(bitmap: bitmap, minX: minX, minY: minY, maxX: maxX, maxY: maxY))
            }
        }
        guard !pictures.isEmpty else { return nil }

        let left = pictures.map { $0.bitmap.x + $0.minX }.min() ?? 0
        let top = pictures.map { $0.bitmap.y + $0.minY }.min() ?? 0
        let right = pictures.map { $0.bitmap.x + $0.maxX }.max() ?? 0
        let bottom = pictures.map { $0.bitmap.y + $0.maxY }.max() ?? 0
        let width = right - left + 1, height = bottom - top + 1
        guard width > 0, height > 0, width <= 16384, height <= 16384, width * height <= plainMaximumArea else { return nil }

        var canvas = [UInt8](repeating: plainBackground, count: width * height)
        for picture in pictures {
            let bitmap = picture.bitmap
            let rgba = bitmap.rgba
            for y in picture.minY...picture.maxY {
                let to: Int = (bitmap.y + y - top) * width + (bitmap.x - left)
                let from: Int = y * bitmap.width
                for x in picture.minX...picture.maxX {
                    let i: Int = (from + x) * 4
                    let alpha = Int(rgba[i + 3])
                    guard alpha > 0 else { continue }
                    let red = Int(rgba[i]), green = Int(rgba[i + 1]), blue = Int(rgba[i + 2])
                    let luma: Int = (299 * red + 587 * green + 114 * blue + 500) / 1000
                    let under = Int(canvas[to + x])
                    let mixed: Int = (luma * alpha + under * (255 - alpha) + 127) / 255
                    canvas[to + x] = UInt8(mixed)
                }
            }
        }

        // DVD pictures are small for a recogniser; HD ones are fine as they are.
        var scale = cue.canvasHeight > 0 && cue.canvasHeight <= 576 ? 2.0 : (cue.canvasHeight > 0 && cue.canvasHeight <= 720 ? 1.5 : 1.0)
        let room = Double(maximumSide - 2 * plainMargin)
        scale = min(scale, room / Double(width), room / Double(height))
        let scaledWidth = max(1, Int((Double(width) * scale).rounded()))
        let scaledHeight = max(1, Int((Double(height) * scale).rounded()))
        let drawn = scaledWidth == width && scaledHeight == height
            ? canvas
            : resample(canvas, width: width, height: height, toWidth: scaledWidth, toHeight: scaledHeight)

        let outWidth = scaledWidth + 2 * plainMargin, outHeight = scaledHeight + 2 * plainMargin
        var gray = [UInt8](repeating: plainBackground, count: outWidth * outHeight)
        for y in 0..<scaledHeight {
            let to = (y + plainMargin) * outWidth + plainMargin
            gray.replaceSubrange(to..<(to + scaledWidth), with: drawn[(y * scaledWidth)..<((y + 1) * scaledWidth)])
        }
        return OCRImage(width: outWidth, height: outHeight, gray: gray)
    }
}
