# Testing Sable

## Status

All automated tests run on **GitHub Actions**: the SableKit package tests on Linux (`swift:6.1.2`
container) and macOS, and the hosted unit tests and XCUITest journeys on an iOS simulator (on
`main`, or on a manual dispatch with `ui_tests`). The job summary lists every test with its result
and any skip reason. UI journeys share a 40-second sample clip and slow, shared simulators, so CI retries a failed
test once (`-retry-tests-on-failure -test-iterations 2`); a retried test shows both attempts in the log.

**No testing has been done on a physical iPhone.** Behaviour that only a device shows is
unverified: hardware decoding and performance, Picture in Picture, background behaviour, rotation
and gestures on real hardware, VLC's aspect/crop modes and native image subtitles, reading image
subtitles as text on a real film (see "Image subtitles"), Apple's
on-device translation (it does not run in the Simulator, so the UI tests use the mock provider),
installing the sideloaded IPA, and the optional CI signing path (no signing secrets exist). No live
Claude API call has been made; the Claude provider is tested against a fake HTTP client.

| Layer | Where | Runs on | What it covers |
|---|---|---|---|
| Core (SableKit) | `Packages/SableKit/Tests` | Linux + macOS, every push | parsing, Matroska extraction, timing/sync math, translation engine, library store |
| Hosted unit tests | `AppTests/` (`SableTests`) | iPhone simulator | app services with the real fixtures, design system, settings, test hooks |
| UI journeys | `UITests/` (`SableUITests`) | iPhone simulator | the user journeys below, with screenshots |

```sh
swift test --package-path Packages/SableKit                      # core, any platform
xcodegen generate && ./scripts/fetch-vlckit.sh
xcodebuild test -project Sable.xcodeproj -scheme Sable \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro'        # unit + UI tests
xcodebuild test ... -only-testing:SableUITests/GuidedSyncUITests  # one journey
```

## Launch arguments (DEBUG builds only, `App/Core/UITestSupport.swift`)

| Argument | Effect |
|---|---|
| `-uiTesting` | before services exist: deletes the library root, the app's UserDefaults domain, the app's Keychain items and files in Documents; disables UIKit animations |
| `-seedLibrary` | imports `night-roof.mkv` and `night-roof.mp4` (copies) as **"Night Roof (MKV)"** and **"Night Roof (MP4)"**, attaches `night-roof.late.en.srt` to the MP4, then generates durations and thumbnails in the background. Idempotent |
| `-seedFilesFolder` | (with `-uiTesting`, after the wipe and before the services start) copies fixtures into Documents the way a person drops files into *On My iPhone › Sable*: `Dropped Clip.mkv` (night-roof.mkv), `Dropped Clip.en.srt` (night-roof.late.en.srt) and `Season 1/Episode 02.mp4` (night-roof.mp4), modification dates set an hour back. Nothing is imported: the library has to find them, as **"Dropped Clip"** and **"Episode 02"** |
| `-mockTranslation` | the translation feature registers its offline mock provider ("Mock (UI tests)", free, preselected, 3 lines per chunk), which returns the reference Arabic from `reference-translations.ar.json` |
| `-mockTranslationDelay <s>` | seconds the mock waits per chunk, so tests can watch progress and cancel mid-way. `MockTranslationProvider` reads the argument itself and defaults to 0.4 s (`UITestSupport.mockTranslationDelay` reports 0.8 s, but the mock does not use it) |
| `-mockTranslationPaid` | marks the mock as paid, so the paid-confirmation step (`AX.Translation.confirmPaid`) appears |
| `-mockTranslationFail <text>` | the mock declines every request that contains `text` (an item-level failure), so one video of a batch can fail while the others go on. Without it, only a line containing `[[mock-fail]]` fails (`MockTranslationProvider.defaultFailureMarker`, used by the hosted unit tests) |
| `-seedImageSubtitles` | imports `night-roof.pgs.mkv` (a copy) as **"Night Roof (PGS)"**: the clip whose only subtitles are pictures. Works with or without `-seedLibrary` (it is then a third item; the journeys that count two items do not pass it). Idempotent |
| `-mockOCR` | image subtitles are read by `MockSubtitleRecognizer` instead of Apple's Vision: it looks at no picture and returns the line `night-roof.pgs.json` lists for the cue (a numbered placeholder line for any other video) |
| `-mockOCRDelay <s>` | seconds the mock recogniser takes per picture (default 0), so a journey can watch the reading stage and cancel it |

A relaunch **without** `-uiTesting` keeps everything, which is how persistence is tested.

## Fixtures (`Fixtures/UITestFixtures`, Debug bundle only)

| File | Content |
|---|---|
| `night-roof.mkv` | 40 s H.264 960×540; audio "Dialogue" + "Commentary" (AAC); subtitles TrackNumber 4 SRT en (default), 5 ASS en (styled, 10 lines incl. a sign), 6 SRT fr |
| `night-roof.mp4` | same video/audio; mov_text en (track ID 4) |
| `night-roof.late.en.srt` | the English dialogue **2.5 s late**: cue "2" ("I can't sleep. …") starts at 10.0 s, but its speech burst in the audio starts at 7.5 s |
| `reference-translations.ar.json` | human-written Arabic for every line, used only by the mock provider |
| `night-roof.pgs.mkv` | same video and "Dialogue" audio, **no text subtitle track**; the nine English lines as pictures: TrackNumber 3 PGS "English" (default) and TrackNumber 4 VobSub "English (DVD)". Generated by `Fixtures/make_image_subtitle_fixtures.py` from the same SRT with a system font; no third-party material |
| `night-roof.pgs.json` | the manifest of that file: per track, every cue's start, end and text. The tests compare with it, and the `-mockOCR` recogniser answers from it |

The audio "speech" bursts start exactly at each cue start of `Fixtures/src/sample.en.srt` (3.0, 7.5,
12.0, 16.5, 17.6, 21.0, 25.5, 30.0, 34.5 s).

## Journeys and screenshots

| Test | Verifies | Screenshots |
|---|---|---|
| `SmokeUITests` | app launches to the library | `00-launch` |
| `LibraryUITests` | empty state after `-uiTesting`; both seeded items listed; Settings opens and the licenses mention VLC | `01-library`, `09-settings` |
| `PlaybackUITests` | MP4 opens, playback time advances by ≥ 2 s, duration ≈ 40 s, landscape layout, pause stops the clock, MKV lists both audio tracks | `02-player-portrait`, `03-player-landscape` |
| `SubtitleTracksUITests` | track switches **during playback** (no pause, rewind or seek around a switch; a rewind happens only before opening the track list when too little of the clip is left). MKV: lists `emb:mkv:4/5/6` + Off, English (default) → French → Off → English; MP4: embedded `emb:mp4:4` → external SRT → Off → external; MKV: English ↔ Arabic translation (mock, `-mockTranslationDelay 0.1`). After each switch the old track's text must be gone (any overlay reading from the old track fails the test) and the new track's text must appear within 12 s; Off must clear the overlay within 2 s and keep it empty for 4 s | `04-tracks`, `04b-external-srt` |
| `TranslationUITests` | mock translation of the English track reaches 100 % and Arabic text is shown; cancel mid-way → Resume continues from the checkpoint (never below it, never from 0); export shows an `.srt` path | `05-translation-progress`, `05b-translation-cancelled`, `05c-translation-exported`, `06-arabic-subtitles` |
| `TimingUITests` | `0.000 s` → +0.1 → `+0.100 s` ("later") → −0.1 → `0.000 s`; typed `-2.5` → `−2.500 s` ("earlier"), +1 → `−1.500 s`, Reset → `0.000 s`, Undo, Undo | `07-timing` |
| `GuidedSyncUITests` | on the late SRT: park playback at the spoken line, Mark, pick cue "2", computed offset = marked − 10.000 s (negative), Apply; timing panel shows it; Undo → `0.000 s` | `08-sync-candidates` |
| `PersistenceUITests` | +0.1 s timing, external SRT selected, play past 12 s, close; terminate + relaunch without `-uiTesting`: position resumes (≥ saved − 3 s within 5 s), the external row is still selected, offset still `+0.100 s` | `10-relaunch-resumed` |
| `ParsingHelperUITests` | the label parsers used by the journeys (no app launch) | none |
| `ChatGPTSignInUITests` | Settings › Translation shows the signed-out ChatGPT plan block after `-uiTesting`: the "Sign in with ChatGPT" button (never tapped — no ChatGPT account or network login on CI, and no fake signed-in mode), the disclosure text (Plus or Pro, counts toward ChatGPT usage limits, not OpenAI API access) and the "OpenAI preview" tag; no sign-out/account controls | `11-settings-chatgpt` |
| `FilesFolderUITests` | with `-seedFilesFolder`: the two videos dropped into Documents are listed (one from a sub-folder), once each, also after pull-to-refresh and a relaunch; the subtitle file next to "Dropped Clip" is offered in the player and drawn; the empty library and Settings › Storage point to *On My iPhone › Sable*; best effort (may skip): the Files app shows the folder. Details in "The Sable folder in Files" | `12-files-folder-library`, `12b-files-folder-subtitle`, `12c-files-folder-settings`, `12d-files-app` |
| `BatchTranslationUITests` | select both seeded videos in the library, translate them together with the mock, both *Done*, the Arabic track is selectable in the player, a second batch skips both; one confirmation for a paid provider; the library strip while the sheet is closed. Details in "Batch translation" | `13-batch-review`, `13b-batch-done`, `13c-batch-skipped`, `14-batch-confirmation`, `15-batch-strip` |
| `ImageSubtitleUITests` | with `-seedImageSubtitles -mockOCR -mockTranslation`: "Night Roof (PGS)" → Translate: the reading stage runs with a percentage and a line count, then the PGS track is translated and Arabic is drawn; Cancel stops the reading and **Continue reading** finishes it; a batch with that video and a text-subtitle video translates both. Details in "Image subtitles" | `16-image-subtitles-reading`, `16b-image-subtitles-translated`, `16c-image-subtitles-arabic`, `16d-image-subtitles-stopped`, `17-batch-image-subtitles-review`, `17b-batch-image-subtitles-done` |

ChatGPT plan hosted unit tests (`AppTests/`): `ChatGPTKeychainStoreTests` (credential/account
round trip, sign-out keeps the account, `ext_agent_host_id` created once and persisted; one test
uses the real Keychain under a throwaway service and skips with a reason if the unsigned simulator
build has no Keychain access), `ChatGPTLoopbackServerTests` (real TCP on 127.0.0.1: callback
delivered once with a 200 page and the receiver stops; wrong paths 404, other methods 405, a
foreign `state` 400, busy preferred port falls back, timeout; request parsing) and
`ChatGPTPlanOptionTests` (settings keys, provider tags, plan error messages, model choice).

Subtitle switching hosted unit tests (`AppTests/SubtitleSwitchingTests`) drive `PlayerSession`
without an engine (clock at 0 s; each timing group offset so its first line shows at 0 s): embedded
English → French (the English text is gone while French loads) → Off → English; embedded MP4 →
external → Off → external; English ↔ Arabic translation (shared timing group, original text);
library changes leave a shown translation alone while a regenerated one is swapped in place; a
failed switch brings the previous track back with the error.

Batch translation has its own section below ("Batch translation").

CI exports the screenshots to the `logs-and-screens-<sha>` artifact (`screens/NN-name.png`), and the
job summary lists every test with its result and skip reason.

## The Sable folder in Files

The app's Documents folder is the library's media directory (*On My iPhone › Sable* in the Files
app). What the tests cover, and where:

| Where | Runs on | What |
|---|---|---|
| `LibraryKitTests/MediaFolderTests`, `SidecarSubtitleTests` | Linux + macOS (SableKit) | every folder rule, on real temporary folders: relative paths in sub-folders; the scan (hidden names, the top-level `Inbox`, symbolic links, other file types and folders deeper than 8 are skipped; files modified in the last seconds are left pending); new files added with title, size and the time of the scan (not a date of the file); a renamed or moved file keeps its entry through the unique size + extension pairing, the file name decides between videos of one size (a renamed folder of equal-sized episodes), and pairings that stay ambiguous are **not** relinked; a deleted file's entry is dropped when it was never played and has no translations or own subtitles, otherwise kept as missing, and revives when the file is back; a changed size clears duration, thumbnail and extractions; the move of an older library out of `Application Support/Sable/Media` (name collisions, a failed move, an interrupted run continued); an import and a rescan never make two entries, and an import never lands on the *Missing* entry of another video with the same file name; removing an entry never deletes a folder or anything outside the folder (damaged names: the video's, and those recorded for its subtitle, translation and thumbnail files, also when one of these is removed or replaced or a rescan drops the entry), and pruning deletes exactly the pruned entries' thumbnails; sidecar names (`Ep 01.en.srt`, `Ep 01_English.srt`, never `Movie 2.en.srt` for `Movie.mkv`), each sidecar attached once, an edited one refreshed in place; storage numbers; names with spaces, Arabic, accents and decomposed Unicode. The default configuration (`root/Media`, used by the Linux app) is checked to behave as before |
| `AppTests/FilesFolderServiceTests` | iPhone simulator (hosted) | `FilesFolderService` through `AppServices` on a temporary root + media folder (never the real Documents folder): rescan adds and announces ("Added 2 videos from the Sable folder."), concurrent rescans, pending files, sidecar attached once and not after removal or relaunch, rename keeps the entry, deleted files pruned or kept as missing, Remove deletes the file, the about file, the move of an older library at start, the folder monitor, opening a video in place (no copy, also while another scan runs: no "Added…" message), imports landing in the folder, an import of another video under the file name of a *Missing* entry getting its own entry, a file already in the folder not being copied, the `shareddocuments://` URL |
| `UITests/FilesFolderUITests` | iPhone simulator | with `-seedFilesFolder`: both dropped videos are listed (also the one in `Season 1/`), exactly once, also after pull-to-refresh and after a relaunch without `-uiTesting`; the sidecar subtitle is listed in the player and its lines are drawn; the empty library and Settings › Storage name the folder and offer **Show in Files**; best effort: the Files app shows the folder (see below). Screenshots `12-files-folder-library`, `12b-files-folder-subtitle`, `12c-files-folder-settings`, `12d-files-app` |

Limits, stated plainly:

- **Simulator only.** None of this ran on a physical iPhone. That the folder shows up under *On My
  iPhone* for a sideloaded build, how the Files app writes a large file while copying (the scan
  relies on modification dates and on the size check afterwards), tapping a video in Files to open
  it in place, and moving a real older library on update are unverified on a device.
- **The Files app check is best effort.** `testFilesAppListsTheSableFolder` taps Sable's own
  **Show in Files** and looks for the dropped files in the Files app (bundle id
  `com.apple.DocumentsApp`); failing that, it browses to *On My iPhone*. The Files app is another
  process whose interface the test does not control, so when it cannot be driven the test is
  **skipped** with the reason in the CI summary; it never fails the run. A skip means "not
  verified in that run", not "works".
- Opening a video in place is tested by calling `AppServices.handleOpenedURL` with a URL inside
  the media folder (hosted unit test), not by tapping the file in the Files app.

## Image subtitles (PGS / VobSub)

Reading the text of image subtitle tracks (docs/IMAGE-SUBTITLES.md). Everything is tested with the
generated fixture only. **Nothing here ran on a physical iPhone, and no subtitles from a commercial
disc were used**: how long a film's track takes, how much memory it needs and how well Vision reads
real discs' fonts are unknown.

| Tests | Runs on | What they cover |
|---|---|---|
| `SubtitleKitTests/PGSDecoderTests`, `VobSubDecoderTests`, `ImageSubtitleReaderTests`, `ImageSubtitleFixtureTests`, `ImageSubtitleFuzzTests`, `ImageSubtitlePreprocessorTests`, `OCRTextAssemblerTests` | Linux + macOS | the picture decoders against hand-built streams and the fixture, damaged data, the preparation of a picture for recognition, and the assembly of recognised lines into text |
| `SubtitleKitTests/ImageSubtitleOCRTests` | a developer machine with `tesseract` and its English data (skipped elsewhere, also in CI) | another text recogniser reads the prepared fixture pictures: the pictures are legible |
| `TranslationKitTests/SubtitleOCRTests` | Linux + macOS | which tracks can be read and the reasons for the others; the reading as a whole with a recogniser that knows the text: one document per track, each picture recognised once, progress, the cache file; cancel keeps what was read and the next reading continues without recognising a picture twice; progress of another file, track, language or recogniser is not used; a picture that fails is left out and three in a row end the reading; no text at all is an error; the choice of the recognition language; the conversion of Vision's boxes. One test reads both tracks of `night-roof.pgs.mkv` |
| `TranslationKitTests/BatchSourceChooserTests` | Linux + macOS | a readable image track is chosen only when the video has no text track to translate; unreadable ones keep their reason; labels such as "English · PGS · image" |
| `AppTests/ImageSubtitleReadingTests` | iPhone simulator (hosted) | `SubtitleRepository` with the fixture and a recogniser that knows its lines: the document, its cache next to the extracted text tracks, *Clear subtitle cache* removing it; a cancelled caller is released at once and the next reading continues; callers share one reading; no text is a plain failure; the Translate sheet's model reads, stops on Cancel or when the sheet closes, continues, and does not start a reading for a finished translation; a batch chooses, reads and translates the image track, also after its reading was cancelled, and reads it in the video's own turn when the cache was cleared; the manifest, the mock recogniser and the wording |
| `AppTests/SubtitleOCRServiceTests` | iPhone simulator (hosted) | **Vision itself** reads every picture of the PGS and the VobSub track; each subtitle must match the manifest with a similarity of at least 0.8 (case, punctuation and line breaks ignored). See the skip below |
| `UITests/ImageSubtitleUITests` | iPhone simulator | the three journeys in the table above, with the stand-in recogniser (`-mockOCR`): they check the app around the reading, not what Vision reads |

Limits, stated plainly:

- **The Vision test can skip.** A CI simulator may not be able to run Vision's text recogniser.
  `SubtitleOCRServiceTests` first lets Vision read one sharp line drawn with UIKit; when that
  fails the two reading tests are **skipped** with the reason in the CI summary. A skip means
  "Vision was not verified in that run"; the tests never pass without comparing what Vision read.
- The UI journeys use the stand-in recogniser, so they pass whether or not Vision works.
- With `-mockOCRDelay 3.0` the nine pictures take about 27 s, whatever the speed of the runner:
  long enough to find the reading stage on screen, and unrelated to the 40-second clip (the
  journey rewinds the clip before it looks for Arabic text).

What the journeys expect from the UI: while an image track is read the Translate sheet shows
`AX.ImageSubtitles.readingLabel` ("Reading the subtitles from images… 34 % · 212 lines"),
`AX.ImageSubtitles.onDeviceNote` and `AX.ImageSubtitles.cancelReading`; after Cancel,
`AX.ImageSubtitles.readingStopped` and `AX.ImageSubtitles.continueReading`; when the text is read,
`AX.Translation.start` as for a text track, with `AX.ImageSubtitles.note`. In the batch review,
`AX.Batch.source(title)` names the image track ("… PGS · image").

## Batch translation

Covered by simulator tests in CI only, always with the offline mock provider; nothing here ran on
a physical iPhone. No batch has been sent to Claude or ChatGPT, and Apple's on-device translation
does not run in the Simulator, so these are not covered by any test: real provider errors in a
batch (plan limit, sign-in ended, quota), an on-device batch (it needs the sheet on screen), iOS
suspending the app in the middle of a batch and the automatic continue afterwards, and the screen
staying awake.

| Tests | Runs on | What they cover |
|---|---|---|
| `TranslationKitTests/BatchQueueTests` | Linux + macOS | the batch state as a pure value: every transition, the limit of videos at a time, item-level failures (the others go on), account-level failures (the whole batch pauses, nothing fails), a second service failure in a row pausing instead of failing more videos, cancel / resume / retry failed never touching done or skipped videos, "translate again" consumed once per video, removed videos, a model change stopping a paid batch, a saved batch becoming *interrupted* on load and a paid one asking again, totals, Codable round trips, unknown ids, and 300 random transition sequences against the invariants |
| `TranslationKitTests/BatchSourceChooserTests` | Linux + macOS | the source-track rule shared with the Translate sheet (English default, else first English, else first translatable; an image track that can be read only when there is no text track), the reasons "No subtitles" / "Only image-based subtitles" / "Already Arabic", existing translations, track labels |
| `TranslationKitTests/BatchEstimateTests` | Linux + macOS | estimates add up to one (also their cost range); the estimate of "translate again" ignores a checkpoint |
| `AppTests/BatchTranslationCoordinatorTests` | iPhone simulator (hosted) | `BatchTranslationCoordinator` through the real services and the mock: two videos translated and saved like single translations (`batch.json` written, **Done** forgets it); a failing video does not stop the other and **Retry failed** runs only it; an unreadable track is listed as failed; cancel in the middle, then resume from the checkpoint without redoing the finished video; a second batch skips translated videos, "translate again" replaces them; a batch saved as running is found *interrupted* by a new `AppServices` on the same folder and resumes; a paid batch shows its confirmation again after such a relaunch and sends nothing before it; a confirmation covers only the videos it showed (after a relaunch every retry asks for its own, a video whose subtitles were unreadable when the totals were shown is not sent under them, a retry tapped under a confirmation withdraws it, a model change asks again also for a video that failed before it); Claude without a key: one confirmation with a combined estimate, then the whole batch pauses with the Translate sheet's message; the review picks each video's own track; a new selection asks before replacing an unfinished batch; a removed video leaves the batch; `TranslationService` jobs without a player report completed / stopped / failed; the progress and strip wording |
| `AppTests/BatchTranslationPlayerTests` | iPhone simulator (hosted) | a `PlayerSession` open on a video while a batch translates it: the Arabic track is listed after the library revision changes, the shown track and its document stay as they were, and the new track has the source's cue ids and timestamps |
| `UITests/BatchTranslationUITests` | iPhone simulator | Select → both seeded videos → **Translate…** → review → **Translate all (2)** with the free mock (no confirmation) → both rows *Done*, "2 of 2 videos" → **Done**; the `tr:ar:` track is selectable in the player and Arabic is drawn; a second batch lists both as *Skipped*. With `-mockTranslationPaid`: one confirmation for both videos ("2 videos …"), **Not now** starts nothing, confirming translates both. With a slow mock: closing the sheet keeps translating, the library strip is shown and reopens the batch, **Done** clears it. Screenshots `13-batch-review`, `13b-batch-done`, `13c-batch-skipped`, `14-batch-confirmation`, `15-batch-strip` |

What the batch journeys expect from the UI: `AX.LibrarySelection.toggle` enters select mode, where
a tap on `AX.Library.item(title)` toggles the video instead of playing it, and
`AX.LibrarySelection.count` reads "N selected". `AX.Batch.start` is enabled once every video's
tracks are listed and its label ends in the number of included videos. Each progress row
`AX.Batch.item(title)` has its state as accessibility value: `Waiting`, `Reading`, `Translating`,
`Paused`, `Done`, `Skipped` or `Failed`. `AX.Batch.progressLabel` reads "N of M videos · done /
total lines". `AX.Batch.done` closes a finished batch and removes the strip (`AX.Batch.strip`).
The confirmation reuses the Translate sheet's panel (`AX.Translation.confirmPaid`,
`AX.Translation.cancelConfirm`), with the batch totals in `AX.Batch.estimate`.

## What the journeys expect from the UI

The tests find everything through the identifiers in `App/Core/AccessibilityIDs.swift` and wait with
predicates, never fixed sleeps. They rely on these behaviours:

- **Library:** each item is tappable with identifier `AX.Library.item(title)`.
- **Player chrome** never auto-hides under `-uiTesting` (nor while VoiceOver or Switch Control
  runs). Otherwise it hides after 3 s of playback, and a single tap on `AX.Player.surface` shows it.
  Translate / Timing / Sync may sit directly in the chrome or behind `AX.Player.moreButton`.
  `AX.Player.playPause` is labelled "Pause" while playing and "Play" while paused.
  `AX.Player.currentTime` / `duration` labels are clock strings (`0:07`, `1:02:03`).
- **Sheets** close with their close button (accessibility label "Close") or a downward swipe.
  Selecting a track row may close the sheet itself.
- **Track rows** `AX.Tracks.subtitle(id)` use the track ids from the contracts. The selected row
  carries the `.isSelected` accessibility trait (or an accessibility value containing "selected").
- **Subtitle overlay:** `AX.Player.subtitleText` is present while a cue is visible, and its label is
  the cue text. Under `-uiTesting` (DEBUG) its accessibility value is the id of the track the drawn
  cues come from (the embedded MP4 track and the external SRT share their dialogue).
- **Translation:** `AX.Translation.progressLabel` contains a percentage or "n / total" (the
  progress bar's value "NN percent" also works). `cancel` stops the job, keeping every finished
  line in the checkpoint, and `resume` appears afterwards. `showArabic` (or the `tr:ar:` track row) activates the result.
  `exportedPath` shows the written file's path or name, ending in `.srt`. With `-mockTranslation`
  the free mock provider is preselected, so no paid confirmation appears. The mock must pace its
  chunks with `UITestSupport.mockTranslationDelay` and use chunks small enough (≤ 3 lines) that a
  9-line track takes several chunks.
- **Timing:** `AX.Timing.offsetValue` shows `TimecodeFormatter.signedOffset` (`+0.100 s`,
  `−2.500 s`, `0.000 s`). `offsetMeaning` contains "later" / "earlier". Submitting the entry field
  with Return or tapping Apply applies a typed value. Every change is undoable.
- **Sync:** `AX.Sync.mark` marks the current playback position. `markedTime` shows it as a clock
  string, ideally with milliseconds. Candidates are `AX.Sync.candidate(cueID)`. `computedOffset`
  uses the signed-offset format. `apply` (+ optional `confirm`) applies it and the flow closes.

## Skips

Hosted unit tests that exercise another component detect a missing implementation at run time
(`SubtitleError.notImplemented`, the placeholder probe result, an empty track list) and call
`XCTSkip`. They were written that way so the suite could run before the components were
integrated; in the integrated app these skips should no longer trigger, and any that does is listed
with its reason in the CI summary. `SubtitleOCRServiceTests` skips its two reading tests when the
simulator cannot run Vision's text recogniser (see "Image subtitles"). UI journeys are never
skipped, with one exception: the best-effort Files app check
(`FilesFolderUITests.testFilesAppListsTheSableFolder`, see "The Sable folder in Files").

## Running a subset on CI

Simulator tests run automatically on `main`. On another branch, dispatch the workflow:

```sh
gh workflow run ios.yml --ref <branch> -f ui_tests=true \
  -f only_testing="SableTests SableUITests/TimingUITests"
```
