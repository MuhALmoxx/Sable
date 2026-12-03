# Translating image-based subtitles (PGS / VobSub) — engineering contract

Image-based subtitle tracks are pictures of text. Sable could show them (VLC draws them) but not
translate them: the Translate sheet listed them disabled with “Image-based (PGS/VobSub) — needs
OCR, not supported”. This update reads the text out of the pictures **on the iPhone** (Apple's
Vision text recognition: free, offline, nothing leaves the device) and then translates it with the
existing providers, exactly like a text track.

iPhone app only. `Packages/SableKit` is shared with the Linux desktop app: changes there are
additive and source-compatible. No Mac is available: `App/**`, `AppTests/**`, `UITests/**` compile
only on CI, so app code copies existing patterns and everything that does not need UIKit, Vision or
SwiftUI lives in SableKit (compiled and tested on Linux).

## Behaviour

- **Which tracks**: embedded image subtitle tracks in **Matroska (MKV/WebM)** files with codec
  `S_HDMV/PGS` (Blu-ray PGS) or `S_VOBSUB` (DVD VobSub; zlib-compressed blocks included). Other
  image codecs (DVB, …) and image tracks in other containers stay unavailable, with a reason that
  says so (“Image-based subtitles can only be read from MKV files” / “This image subtitle format
  (DVB) can't be read”).
- **Translate sheet**: PGS/VobSub tracks are selectable. Tags stay “Embedded” + “Image”. Choosing
  one starts *reading*: “Reading the subtitles from images… 34 % · 212 lines” with a short note
  (“Text recognition runs on this iPhone. Nothing is sent.”) and a Cancel button. When it finishes
  the sheet continues like for a text track (estimate, one confirmation for paid/plan providers,
  progress, result, export) and shows a one-line note “Read from images — a few characters may be
  misread.” The result of the reading is cached per video and track, so it happens once; partial
  progress survives closing the sheet (re-opening continues where it stopped without recognising
  the same pictures again).
- **Batch translation**: a video's text tracks are still preferred (same rule as before). A video
  whose only usable English/translatable subtitles are PGS/VobSub in an MKV now gets that track
  chosen (“English · PGS · image”) instead of being left out as “Only image-based subtitles”; its
  *Reading* step does the recognition, with the batch's reading progress showing the per-video
  percentage. Image tracks can also be picked by hand in a batch row.
- **Result**: the Arabic translation is a normal Sable text track (`tr:ar:<image track id>`), drawn
  by Sable, with the image track's timestamps. It shares the image track's timing group as usual.
  “Show original under translation” uses the recognised text. The image track itself is still
  drawn by VLC when selected. Original files are never modified.
- **Language of the pictures**: the track's language (default English) is passed to Vision when
  Vision supports it; otherwise Vision's automatic language detection is used. A track already in
  the target language stays unavailable as today (“Already Arabic”).
- **Empty result**: if no text could be read at all → a plain failure (“No text could be read from
  this image subtitle track.”) with Retry.
- **Player timing/sync features** keep treating image tracks as images (no change).

## SubtitleKit API (pure Swift; owner: kit builder; names are fixed — the app builder codes against them)

```swift
/// One picture of an image subtitle. Straight (non-premultiplied) RGBA, 4 bytes per pixel,
/// row-major, top row first. `x`/`y` = top-left corner on the video canvas.
public struct SubtitleBitmap: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let rgba: [UInt8]
    public let x: Int
    public let y: Int
    public init(width: Int, height: Int, rgba: [UInt8], x: Int, y: Int)
}

/// One on-screen subtitle of an image track: its time span and its pictures (top to bottom).
public struct ImageSubtitleCue: Sendable {
    public let index: Int                 // 0-based, presentation order
    public let start: TimeInterval
    public let end: TimeInterval
    public let bitmaps: [SubtitleBitmap]
    public let canvasWidth: Int
    public let canvasHeight: Int
    public let isForced: Bool
}

public enum ImageSubtitleCodec: String, Sendable, CaseIterable {
    case pgs, vobsub
    /// nil for codecs that cannot be decoded ("S_DVBSUB", text codecs, …). Case-insensitive.
    public init?(matroskaCodecID: String)
    public var displayName: String        // "PGS", "VobSub"
}

public struct ImageSubtitleSummary: Sendable, Equatable {
    public var cueCount: Int              // cues delivered to onCue
    public var skippedPackets: Int        // undecodable packets that were skipped
}

extension MatroskaReader {
    /// Decodes one PGS/VobSub track and calls `onCue` for every cue in presentation order, as
    /// soon as its end time is known (streaming: memory stays bounded by one cue).
    /// `progress` receives 0...1 (by file offset). Throws `SubtitleError.cancelled` when
    /// `isCancelled()` returns true, and an error when the track is missing, is not an image
    /// track this reader can decode, or is encrypted. Damaged packets are skipped and counted.
    public func decodeImageSubtitles(trackNumber: Int,
                                     progress: ((Double) -> Void)? = nil,
                                     isCancelled: () -> Bool = { false },
                                     onCue: (ImageSubtitleCue) throws -> Void) throws -> ImageSubtitleSummary
}

/// 8-bit grayscale picture prepared for text recognition: dark text on a white background.
public struct OCRImage: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let gray: [UInt8]              // row-major, top row first; 0 = black, 255 = white
}

public enum ImageSubtitlePreprocessor {
    /// Stacks the cue's pictures top to bottom (in their on-screen order, keeping horizontal
    /// alignment), turns the text fill dark on white (the outline/shadow becomes background),
    /// upscales small text and adds a margin. nil when the cue has no visible pixels.
    public static func ocrImage(for cue: ImageSubtitleCue) -> OCRImage?

    /// The same cue prepared another way, for the recogniser's second look (see below): the
    /// pictures at their on-screen places over a mid-grey screen, as grey levels, cropped, with
    /// a margin; DVD-sized pictures enlarged. No guess about fill and outline is made.
    public static func plainImage(for cue: ImageSubtitleCue) -> OCRImage?
}

/// One line returned by a text recogniser. The box is normalised 0...1 with the origin at the
/// TOP-left of the picture (callers convert from Vision's bottom-left origin).
public struct RecognizedTextLine: Sendable, Equatable {
    public var text: String
    public var minX: Double, minY: Double, maxX: Double, maxY: Double
    public var confidence: Double
    public init(text: String, minX: Double, minY: Double, maxX: Double, maxY: Double, confidence: Double)
}

public enum OCRTextAssembler {
    /// Lines of one cue → its text: rows ordered top to bottom, pieces of one row left to right
    /// and joined by a space, rows joined by "\n"; then `cleaned`.
    public static func text(from lines: [RecognizedTextLine]) -> String
    /// Conservative fixes for subtitle OCR: trims, collapses spaces, "|" → "I", stray
    /// leading/trailing punctuation debris, "l" standing alone as a word → "I" (English only),
    /// music-note look-alikes left as they are. Never invents text.
    public static func cleaned(_ text: String, language: LanguageCode?) -> String
    /// Recognised cues → a document: cues with empty text dropped; a cue directly following
    /// (gap ≤ 0.1 s) another with identical text is merged into it (PGS fades and re-draws);
    /// ids "o1", "o2", … in order; `format` = .srt.
    public static func document(from cues: [(start: TimeInterval, end: TimeInterval, text: String)]) -> SubtitleDocument
}
```

Decoding rules the kit must implement and test:
- Matroska: the track's blocks in cluster order, SimpleBlock and BlockGroup(+BlockDuration),
  TimestampScale, ContentEncoding (zlib, header stripping), laced blocks; reads only that track's
  payloads (every other block is skipped with a seek, like `extractTextSubtitles`).
- PGS: segments PCS/WDS/PDS/ODS/END (one or several per block; an ODS split over several
  segments); epoch state (objects and palettes persist until the next epoch start); composition
  objects with cropping; several objects per display set (each is one `SubtitleBitmap`, ordered by
  `y`); YCbCr(+alpha) palette → RGBA (BT.709 for canvas height ≥ 600, BT.601 below); RLE with
  line ends. A cue starts at a display set that shows objects and ends at the next display set
  (empty or not) — or at start + BlockDuration when that comes first. Palette-only updates and
  re-draws of the same objects (fades) do not create new cues: the cue keeps the most opaque
  version of its pictures. Fully transparent results are not cues.
- VobSub: `CodecPrivate` idx header (`size:`, `palette:`; missing palette → a grey ramp); one SPU
  per block (already reassembled by Matroska); control sequences with their delays (start/stop
  display, forced start, palette + alpha (also mid-display changes: use the most opaque), display
  area, RLE offsets for the two interlaced fields); 2-bit RLE; duration from the stop command,
  else BlockDuration, else until the next packet (capped at 10 s).
- Robustness: truncated or nonsensical packets never crash or allocate absurd sizes (bitmaps are
  limited to 4096 × 2160 and a track to 20 000 cues); they are skipped and counted.

## Fixtures (owner: kit builder)

`Fixtures/make_image_subtitle_fixtures.py` (+ a call from `make_fixtures.sh`), no third-party
material: renders the lines of `Fixtures/src/sample.en.srt` with a system font (white fill, black
outline, like real discs; italic line included; one cue with two separate pictures; one cue that
fades in over three palette updates), writes a PGS stream with its own small encoder, and uses
ffmpeg to mux `Fixtures/UITestFixtures/night-roof.pgs.mkv`: the video and first audio track of
`night-roof.mkv`, **no text subtitle tracks**, track “English” `S_HDMV/PGS` (default) and track
“English (DVD)” `S_VOBSUB` (ffmpeg's `dvdsub` encoder converts the PGS pictures). A small copy
without video for the unit tests goes to `Packages/SableKit/Tests/SubtitleKitTests/Fixtures/`.
The generated files are committed (CI has no fonts/ffmpeg step for this); they must stay small
(target < 400 KB each). A JSON manifest next to the unit fixture lists every cue's start, end and
text for the tests.

## App (owner: app builder)

- `SubtitleOCRService` (`App/Subtitles/SubtitleOCRService.swift`): Vision `VNRecognizeTextRequest`
  (`.accurate`, language correction on) over an `OCRImage` → `[RecognizedTextLine]`; off the main
  actor; maps the track language to a supported recognition language or automatic detection.
  DEBUG-only `-mockOCR` launch argument (UITestSupport): a deterministic recogniser that returns
  the fixture's known line for each cue index, so UI journeys do not depend on Vision being
  available in the CI simulator.
- **Second look.** When the recogniser reads nothing from a cue's `ocrImage`, or is unsure of
  what it read (mean confidence under 0.45), the reading (`SubtitleOCRPipeline` in TranslationKit)
  shows it the cue's `plainImage` and keeps whichever answer holds more confidently read letters.
  A second look that fails changes nothing. This covers subtitle styles the fill-and-outline
  analysis does not understand.
- `SubtitleRepository.document(for:item:progress:)` accepts readable image tracks: decode with
  `MatroskaReader.decodeImageSubtitles` → `ImageSubtitlePreprocessor` → OCR → `OCRTextAssembler`
  → `SubtitleDocument`, cached under the item's extraction folder next to the embedded-text
  caches (cleared by the same "clear caches" paths), with a partial-progress file so a cancelled
  reading continues. One job per video+track at a time (reuse the ExtractionJob pattern);
  cancellation stops promptly. `nonisolated static func canReadImageTrack(_:) -> Bool` and a
  reason string for the unreadable cases, used by both sheets.
- `TranslationSheetModel` / `TranslationSheet`: image tracks selectable when readable; the reading
  stage with progress, line count, note and Cancel; the "read from images" note afterwards.
- Batch: `BatchSourceChooser` (TranslationKit, app builder may edit it and its tests) takes
  readable image tracks as a fallback when no text track is usable; `BatchTranslationSheetModel`
  / coordinator show them and their reading progress.
- Version: `MARKETING_VERSION` 1.1.0, `CURRENT_PROJECT_VERSION` 2 (project.yml).
- UITestSupport: `-seedImageSubtitles` adds `night-roof.pgs.mkv` to the library as
  “Night Roof (PGS)” (a third item; existing journeys that count two fixtures do not pass it).

## Tests

- SableKit (Linux): Matroska image packet extraction on the unit fixture; PGS and VobSub decoders
  against the manifest (cue count, start/end within one frame, bitmap sizes, non-empty pixels) and
  against hand-built byte streams for each rule above (cropping, split ODS, epoch continuation,
  fades, forced flag, interlaced fields, damaged data); preprocessor (polarity: dark-on-white
  whatever the source colours; outline removed; stacking order; scaling; empty → nil); assembler
  (ordering, joining, cleaning, merging). A local-only test (skipped when `tesseract` is not
  installed) runs real OCR over the preprocessed fixture pictures and compares with the manifest,
  to prove the pictures are legible before CI.
- AppTests (simulator): Vision reads the fixture's lines (compared loosely: case/punctuation-
  insensitive similarity ≥ 0.8 per line; `XCTSkip` when Vision cannot run in the simulator, never
  a fake pass); repository caching, cancellation and resume with the mock recogniser.
- UITests: with `-seedImageSubtitles -mockOCR -mockTranslation`: open “Night Roof (PGS)”, Translate:
  the PGS track is selectable, reading runs, translation finishes, the Arabic track shows in the
  player; and a batch with the PGS video is not left out.
- Docs: README + docs/TRANSLATION.md + docs/TESTING.md say what is supported (MKV PGS/VobSub),
  that recognition is on-device, and that it was verified on the simulator in CI with generated
  fixtures only — not on a physical iPhone and not with commercial discs.
