# iPhone update: the Sable folder in Files + batch translation — engineering contract

Two additions to the iPhone app. Both must keep every existing behaviour (player, single-video
Translate sheet, timing, guided sync, imports) working, and must not lose user data on update.
There is **no Mac**: `App/**` only compiles on CI, so app code must copy existing patterns in this
repository closely, and every piece of logic that can live in `Packages/SableKit` (compiled and
tested on Linux) goes there. SableKit is shared with the Linux desktop app: changes to it are
**additive and source-compatible** (existing initialisers and call sites keep compiling and keep
their behaviour).

## Part 1 — The Sable folder in Files ("On My iPhone › Sable")

### Why it is not visible today
`UIFileSharingEnabled` and `LSSupportsOpeningDocumentsInPlace` are already set (project.yml), but
the app keeps everything in `Application Support/Sable/…` and its `Documents` folder is empty; iOS
only lists an app folder under "On My iPhone" when Documents contains something.

### Behaviour
- The app's **Documents folder is the video folder**: what the user sees as *On My iPhone › Sable*.
  Videos put there (also inside sub-folders the user creates) appear in Sable's library **in
  place** — they are not copied or moved, and stay visible in Files. Videos imported with the
  picker or "Open in Sable" are placed in the same folder, so everything Sable plays is there.
- Internal data (library.json, thumbnails, attached subtitles, translations, caches) stays in
  `Application Support/Sable/` and is not visible in Files.
- A small text file `About this folder.txt` is written when the folder has no visible content, so
  the folder always shows up in Files. It explains in 3–4 plain sentences: put video files (and
  matching subtitle files, e.g. `Episode 01.mkv` + `Episode 01.en.srt`) here; they appear in Sable
  when you open it; deleting a video here removes it from Sable. It is recreated only when the
  folder would otherwise be empty.
- **Existing libraries**: videos imported by earlier versions live in
  `Application Support/Sable/Media/`. At first launch they are moved into Documents (same volume:
  a rename, no copying), one by one; a failure leaves that video where it is and it keeps playing.
  Nothing is ever deleted by the migration, and it is safe to interrupt and re-run.
- **Rescan** runs at launch, every time the app becomes active, on pull-to-refresh in the library,
  and (debounced ~1 s) when the Documents folder itself changes while Sable is open.
  - New video files → added (title from the file name, `addedAt` = the time of the scan that
    found them, so newly dropped files sort first under "Recently added"; entries of the migrated
    library keep their `addedAt`), then the usual duration/thumbnail work. Banner: “Added 3 videos
    from the Sable folder.” (singular form for one). No banner for the very first migration.
  - Files still being copied (modified in the last 3 s) are left for the next pass; while any are
    pending the service schedules another pass in ~3 s.
  - A file that was renamed or moved inside the folder keeps its library entry (same id, playback
    position, subtitles, translations, timing): a missing entry and a new file with the same byte
    size and extension, when that pairing is unique, are the same video; when several share a
    size, the one with the same file name (if that is unique on both sides). If the entry still had
    its automatic title (derived from the old file name) the title follows the new name.
  - A file that is gone: entries with nothing worth keeping (never played, no attached subtitles,
    no translations) are dropped silently; other entries stay in the library marked **Missing**
    (dimmed row/card, tag “Missing”, play shows the existing “file is missing” banner; Remove still
    works). If the file comes back (same path, or the size pairing above) the entry revives.
  - A known file whose size changed (copy finished after a partial adoption, or replaced): update
    `fileSize`, clear its duration/thumbnail so they are rebuilt.
  - Skipped: hidden names (leading “.”, e.g. `.Trash`, `.partial-*`), the top-level `Inbox` folder
    (system-managed "Open in" copies), symbolic links, non-video files, folders deeper than 8.
- **Sidecar subtitles**: when a video is added from the folder (and on later rescans for files not
  seen before), subtitle files in the same folder whose name is the video's base name, optionally
  followed by language/flag components, are attached to that video automatically (copied into the
  internal Subtitles store — the user's file is never modified or moved): `Ep 01.srt`,
  `Ep 01.en.srt`, `Ep 01.eng.forced.srt`, `Ep 01.ar.ass`, `Ep 01_English.srt`. Numbers are never
  stripped (`Movie 2.en.srt` is not a subtitle of `Movie.mkv`). Each sidecar file is processed
  once (remembered by relative path + size), so removing an attached subtitle inside Sable does
  not bring it back on the next scan.
- **Opening in place**: tapping a video inside the Sable folder in Files opens Sable with a URL
  inside Documents. That must not import a copy: rescan, then play that entry.
- **Removing** a video in Sable deletes the file from the Sable folder (confirmation text says so).
- Settings › Storage gains one explanatory row (“Videos are in Files › On My iPhone › Sable”) and a
  **Show in Files** button (`shareddocuments://` + the Documents path via `UIApplication.open`;
  best effort — if it cannot open, show a banner telling where the folder is). Storage numbers
  count the Documents videos as "Videos".
- The library's empty state mentions the folder as a second way to add videos.

### LibraryKit (SableKit; additive; all logic here, tested on Linux)
- `LibraryStore.init(root:mediaDirectory:fileManager:now:)` — `mediaDirectory: URL? = nil` keeps
  today's `root/Media`. With a custom media directory, `root/Media` is the *legacy* directory.
  The existing `init(root:)` / `init(root:fileManager:now:)` keep working unchanged.
- `MediaItem.fileName` may be a relative path with sub-folders (`Show/Ep 01.mkv`).
- `mediaURL(for:)` → the media directory; falls back to the legacy directory while a file has not
  been migrated. `isMediaMissing(_:)`.
- `migrateLegacyMedia() -> (moved: Int, failed: Int)`; idempotent.
- A two-step rescan so the file-system walk can run off the main actor:
  `static func scanMediaDirectory(_ directory: URL, now: Date, minimumAge: TimeInterval) -> MediaDirectorySnapshot`
  (Sendable value: relative path, size, creation date, modification date per video; relative
  paths of subtitle files; count of files skipped as too recent) and
  `func reconcile(with snapshot: MediaDirectorySnapshot) -> MediaReconcileResult`
  (`added`, `relinked`, `removed` (pruned entries, already deleted from the store with their
  thumbnails/extractions), `missing: Set<UUID>`, `resized: [UUID]`, `pendingCount`).
  The constructor's orphan adoption becomes this same code path (flat or recursive as today for
  the default directory, so Linux behaviour is unchanged).
- `registerImportedVideo` is idempotent for a file name that is already an entry (returns the
  existing entry) so an import and a rescan can never produce two entries for one file.
- `LibraryFileNaming.sidecarSubtitles(forVideo:among:)` (pure) implements the matching rule above.
- Storage: `measureStorage` counts the custom media directory as `media`.
- Also built (additive): `registerExistingVideo(relativePath:)` (an entry for a file already in the
  folder; never copies or deletes it), `MediaScanOptions` and the defaulted `options:` / `keeping:`
  parameters of the scan and reconcile, `MediaReconcileResult.isComplete`, the sidecar helpers
  (`sidecarAssignments`, `SidecarLedger`, `SidecarMatch`, `attachSidecar`, the optional
  `ExternalSubtitleRef.sidecarPath`), `writeNoteIfDirectoryIsEmpty`,
  `LibraryFileNaming.relativePath(ofPath:insideDirectoryPath:)`, and `transferFile(…reservedNames:)`
  (an import never lands on the file name of another video's entry whose file is gone).
- `remove(itemID:)` only ever deletes one file (or link) inside the media folder.

### App
- `AppServices.init(root:mediaDirectory:)`; `defaultMediaDirectory` = Documents.
  `let filesFolder = FilesFolderService()` (owned by Part 1) and
  `let batch: BatchTranslationCoordinator` (owned by Part 2) are **already declared in
  AppServices.swift** by the integrator — do not change those two declarations.
- `FilesFolderService` (`@Observable @MainActor`, `App/Library/FilesFolderService.swift`):
  `func start(services:)` (seed the about file, migrate, first scan, start the folder monitor),
  `func rescan(services:reason:) async` (coalesces concurrent calls; waits while imports are
  running, at most 30 s, and not at all while a video opened in place is waiting),
  `private(set) var missingItemIDs: Set<UUID>`, `private(set) var isScanning: Bool`,
  `func openInFiles(services:)`. Reasons (`FilesFolderService.RescanReason`): `.launch,
  .becameActive, .manual, .folderChanged, .openedInPlace`.
- UI-test hooks (`UITestSupport`, DEBUG only): the file-system reset also empties Documents;
  `-seedFilesFolder` copies fixtures into Documents before the services start:
  `Dropped Clip.mkv` (night-roof.mkv), `Dropped Clip.en.srt` (night-roof.late.en.srt) and
  `Season 1/Episode 02.mp4` (night-roof.mp4): two videos and one sidecar subtitle.

## Part 2 — Batch translation

### Behaviour
- The library gets a **Select** mode (button in the search row next to Sort, where it turns into
  Done: a fourth control does not fit the header row; also “Select” in an item's context menu).
  Tapping rows/cards toggles a check; a bottom bar shows “N selected”, **Select all**,
  **Translate…** and **Done**. Missing videos cannot be selected.
- **Translate…** opens the batch sheet for the selected videos:
  1. *Review*: one row per video with the subtitle track Sable will translate — chosen with the
     same rule as the single-video sheet (English text track flagged default, else the first
     English text track, else the first translatable text track) — shown like the Tracks sheet
     (“English · SRT · embedded”). Tapping the row picks another of that video's translatable
     tracks. Videos without usable subtitles are listed with the reason (“No subtitles”, “Only
     image-based subtitles”, “Already Arabic”) and left out. A switch per row leaves a video out.
     Each video always uses its own subtitles.
  2. *Method*: the same provider picker, model choice and account state as the existing Translate
     sheet (Apple on-device, Claude with the user's key, ChatGPT plan; the mock in UI tests),
     starting from the same default (`preferredProviderID`). Unavailable providers show the same
     reasons and the same way to fix them (key entry / sign-in / Settings).
  3. Option “Skip videos that already have an Arabic translation” (on by default); off = translate
     again (the cached result and checkpoint of each video are discarded when its turn starts).
  4. **Translate all (N)** → Sable reads the chosen subtitles of every video (progress “Reading
     subtitles 3 of 12”), then shows **one** confirmation with the totals — lines, requests, and
     for Claude the cost range; for ChatGPT the plan-usage notice — exactly the wording rules of
     the single sheet. Nothing is sent before the confirmation. Free on-device translation needs
     no cost confirmation.
- *Progress*: overall bar (“4 of 12 videos · 1 380 / 4 100 lines”), per-video state: Waiting,
  Reading, Translating (n / m lines), Done, Skipped (already translated), Failed (message +
  **Retry**), Paused. **Cancel** stops after saving checkpoints; **Resume** continues without
  redoing finished videos; **Retry failed** re-queues only failed ones. A failure in one video
  never stops the others. Account-level problems (plan limit reached, sign-in required, missing or
  invalid key, quota) pause the whole batch with the same message and action the single sheet
  shows, instead of failing every remaining video. So does the second service failure in a row
  (network, rate limit, 5xx, provider unavailable): the first one only fails its own video.
- One video at a time for Apple on-device and ChatGPT plan, two for Claude and the mock.
- Results are saved exactly like single translations (`library.saveTranslation`), so each video's
  Arabic track is ready in the player; original subtitle files and timestamps are untouched.
  A batch never switches the subtitle track of a video that is playing.
- The sheet can be closed while cloud providers work: the library shows a one-line strip
  (“Translating 3 of 12 — View”). Apple on-device translation needs the sheet on screen (as today);
  closing it pauses the batch and the strip says so.
- iOS suspends apps in the background: when that interrupts a batch it is marked *paused by iOS*
  and continues automatically when Sable is active again. While a batch runs the screen stays
  awake. The sheet says “Keep Sable open while translating.”
- The batch is saved (`batch.json` next to library.json) after every state change. After a
  relaunch an unfinished batch is offered in the strip (“Batch paused · 5 left — Resume”); paid /
  plan providers ask for confirmation again before sending anything. A confirmation covers the
  videos whose totals it showed, in this launch and with the current model: Resume and Retry ask
  again for any other video, and nothing is sent for a video that was in no confirmation.
- Starting a second batch while one is unfinished asks to replace it (finished videos keep their
  translations).

### TranslationKit (SableKit; additive; tested on Linux)
- `BatchSourceChooser` (pure): from `[SubtitleTrackDescriptor]` and the target language → the
  default source track id, or the reason there is none, plus the id of an existing translation.
  `TranslationSheetModel` should call the same rule for its non-session part so both stay equal.
- `BatchQueue` (pure, `Codable`, `Sendable` value type): items (video id, title, source track id,
  state, progress, message, attempts), settings (provider, model, target, concurrency,
  retranslate), batch state; `nextRunnable`, start/progress/done/skipped/failed transitions,
  item-level vs account-level failure (`pause(reason)`), `cancel`, `resume`, `retryFailed`,
  totals, "interrupted on load" normalisation. All transitions are total functions (unknown ids
  are ignored) and never move a Done/Skipped item backwards.

### App
- `BatchTranslationCoordinator` (`@Observable @MainActor`, `App/Translation/`): drives a
  `BatchQueue` through `TranslationService` (same engine, checkpoints, cache, providers).
  `TranslationService` gains a way to start a job without a `PlayerSession` and to await its
  outcome; the existing session-based entry points keep their behaviour.
- UI: `BatchTranslationSheet` (review → confirm → progress) and the library strip, built from the
  existing design system (docs/DESIGN.md: black, pixel type for chrome, Plex for reading text,
  amber accent, `PixelButtonStyle`, `PixelSheet`, `PixelListRow`, pixel glyphs). Dynamic Type and
  VoiceOver labels like the rest of the app; accessibility identifiers in `AccessibilityIDs`.

## Ownership while building
| Area | Owner |
|---|---|
| `Packages/SableKit/Sources/LibraryKit/**`, `Tests/LibraryKitTests/**` | Part 1 |
| `App/Library/FilesFolderService.swift` (new), `ImportCoordinator.swift`, `ImportPaths.swift`, `LibraryEmptyState.swift`, `App/Core/AppServices.swift`, `App/SableApp.swift`, `App/Core/RootView.swift`, `App/Settings/StorageSettingsSection.swift` | Part 1 |
| `Packages/SableKit/Sources/TranslationKit/Batch*.swift` (new files), their tests | Part 2 |
| `App/Translation/**`, `App/Library/LibraryScreen.swift`, `App/Library/LibraryRows.swift`, new `App/Library/LibrarySelection*.swift` | Part 2 |
| `App/Core/AccessibilityIDs.swift`, `App/Core/UITestSupport.swift`, `UITests/Support/**`, `README.md`, `docs/TESTING.md` | shared — append only, each part in its own clearly named section |

Part 2 implements these library-screen hooks for Part 1 (it owns the files): pull-to-refresh on
the list and the grid → `await services.filesFolder.rescan(services: services, reason: .manual)`;
entries in `services.filesFolder.missingItemIDs` are dimmed with a “Missing” tag; the removal
confirmation says the file is deleted from the Sable folder in Files.

## Tests
- SableKit (Linux, `swift test --package-path Packages/SableKit`): every LibraryKit rule above
  with real temporary folders; `BatchQueue` and `BatchSourceChooser` exhaustively.
- `AppTests` (simulator): FilesFolderService on a temporary root/media pair; the batch coordinator
  with the mock provider (two videos done; one failing video does not stop the other; cancel then
  resume; skip existing).
- `UITests`: `FilesFolderUITests` (seeded folder → two entries incl. the sub-folder one; the
  sidecar English subtitle is offered in the player; pull-to-refresh keeps them; a best-effort
  check that the Files app lists “Sable” under On My iPhone, skipped — not failed — when the Files
  UI cannot be driven) and `BatchTranslationUITests` (select two seeded videos → Translate all
  with the mock → both Done → the Arabic track is selectable in the player; a second batch skips
  both).
- Never claim device testing: the docs say these are covered by simulator tests in CI only (and
  only where a test exists), and that nothing was tested on a physical iPhone.
