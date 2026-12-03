#if DEBUG
import XCTest
import SubtitleKit
import LibraryKit
import TranslationKit
@testable import Sable

/// Image subtitle tracks (docs/IMAGE-SUBTITLES.md) through the app's services, with the bundled
/// fixture night-roof.pgs.mkv: no text track, its English subtitles are pictures, once as PGS
/// (the default track) and once as VobSub. A recogniser that knows the fixture's lines (from the
/// manifest next to it) stands in for Vision, so these tests are about the reading itself:
/// caching, sharing, cancelling, continuing, and what the Translate and batch sheets do with it.
/// Where a test needs a reading that is still under way, the recogniser holds after a number of
/// pictures until the test lets it go on, so nothing here depends on how fast the machine is.
/// What Vision really reads from the pictures is tested in SubtitleOCRServiceTests.
final class ImageSubtitleReadingTests: XCTestCase {
    private let mock = MockTranslationProvider.providerID

    // MARK: Fixture and DEBUG hooks

    func testTheFixtureAndItsManifestAreBundled() throws {
        let directory = try XCTUnwrap(UITestSupport.fixturesDirectory, "UITestFixtures folder missing from the Debug bundle")
        for name in [UITestSupport.ImageSubtitleSeed.fileName, UITestSupport.ImageSubtitleSeed.manifestName] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path),
                          "\(name) is missing from UITestFixtures")
        }
        let manifest = try XCTUnwrap(UITestSupport.imageSubtitleManifest())
        XCTAssertEqual(manifest.tracks.map(\.codec), ["pgs", "vobsub"])
        XCTAssertEqual(Set(manifest.tracks.map(\.trackNumber)).count, 2)
        for track in manifest.tracks {
            XCTAssertFalse(track.cues.isEmpty, "\(track.codec) lists no cues")
            XCTAssertEqual(track.cues.first?.text, "Mara, are you still awake?")
            XCTAssertEqual(track.cues.map(\.start), track.cues.map(\.start).sorted())
            XCTAssertTrue(track.cues.allSatisfy { $0.end > $0.start && !$0.text.isEmpty })
        }
        // The mock translation provider knows every line (screenshots then show real Arabic).
        let reference = UITestSupport.referenceTranslations()
        for cue in manifest.tracks.flatMap(\.cues) {
            XCTAssertNotNil(reference[cue.text], "No reference Arabic for '\(cue.text)'")
        }
    }

    func testTheHooksAreInactiveInUnitTestRuns() {
        XCTAssertFalse(UITestSupport.shouldSeedImageSubtitles)
        XCTAssertFalse(UITestSupport.useMockOCR)
        XCTAssertEqual(UITestSupport.mockOCRDelay, 0, accuracy: 0.0001)
        XCTAssertTrue(SubtitleOCRService.makeDefault() is SubtitleOCRService, "Without -mockOCR the app reads with Vision")
        XCTAssertEqual(UITestSupport.ImageSubtitleSeed.title, "Night Roof (PGS)")
        XCTAssertEqual(AX.Library.item(UITestSupport.ImageSubtitleSeed.title), "library.item.Night Roof (PGS)")
    }

    func testManifestParsing() throws {
        let json = #"{"tracks":[{"codec":"pgs","trackNumber":3,"name":"English","extra":1,"cues":[{"start":3,"end":5.2,"text":"One","pictures":[]},{"start":7.5,"end":9,"text":"Two\nlines"}]}]}"#
        let manifest = try XCTUnwrap(ImageSubtitleManifest(data: Data(json.utf8)))
        XCTAssertEqual(manifest.tracks.count, 1)
        XCTAssertEqual(manifest.track(number: 3)?.name, "English")
        XCTAssertEqual(manifest.track(number: 3)?.cues.map(\.text), ["One", "Two\nlines"])
        XCTAssertEqual(manifest.track(number: 3)?.cues.first?.start ?? -1, 3, accuracy: 0.0001)
        XCTAssertNil(manifest.track(number: 4))
        XCTAssertNil(ImageSubtitleManifest(data: Data("[]".utf8)))
        XCTAssertNil(ImageSubtitleManifest(data: Data(#"{"tracks":[{"codec":"pgs"}]}"#.utf8)))

        // The cue at the index when its time fits; else the cue that starts closest.
        XCTAssertEqual(manifest.text(trackNumber: 3, cueIndex: 0, start: 3.01), "One")
        XCTAssertEqual(manifest.text(trackNumber: 3, cueIndex: 1, start: 7.5), "Two\nlines")
        XCTAssertEqual(manifest.text(trackNumber: 3, cueIndex: 5, start: 7.4), "Two\nlines", "A shifted index still finds the cue by its time")
        XCTAssertEqual(manifest.text(trackNumber: 3, cueIndex: 0, start: 7.6), "Two\nlines")
        XCTAssertNil(manifest.text(trackNumber: 3, cueIndex: 0, start: 60))
        XCTAssertNil(manifest.text(trackNumber: 9, cueIndex: 0, start: 3))
    }

    func testTheMockRecogniserReturnsTheManifestLines() throws {
        let manifest = try XCTUnwrap(UITestSupport.imageSubtitleManifest())
        let recognizer = MockSubtitleRecognizer(delay: 0, manifest: manifest)
        XCTAssertEqual(recognizer.identifier, "mock-ocr-1")
        let blank = OCRImage(width: 2, height: 1, gray: [255, 255])
        for track in manifest.tracks {
            for (index, cue) in track.cues.enumerated() {
                let context = SubtitleOCRPipeline.CueContext(index: index, start: cue.start, end: cue.end,
                                                             trackNumber: track.trackNumber, language: .english)
                let lines = try recognizer.recognizeText(in: blank, context: context)
                XCTAssertEqual(lines.count, cue.text.components(separatedBy: "\n").count)
                XCTAssertEqual(OCRTextAssembler.cleaned(OCRTextAssembler.text(from: lines), language: .english), cue.text)
            }
        }
        // Another video: numbered placeholder lines, so a reading still gives a document.
        let other = SubtitleOCRPipeline.CueContext(index: 4, start: 500, end: 502, trackNumber: 12, language: nil)
        XCTAssertEqual(OCRTextAssembler.text(from: try recognizer.recognizeText(in: blank, context: other)), "Line 5")
        XCTAssertEqual(OCRTextAssembler.text(from: try MockSubtitleRecognizer().recognizeText(in: blank, context: other)), "Line 5")
    }

    @MainActor
    func testSeedingAddsTheImageSubtitleVideoOnce() throws {
        let services = try makeServices()
        UITestSupport.seedImageSubtitles(services)
        UITestSupport.seedImageSubtitles(services)
        XCTAssertEqual(services.library.items.map(\.title), [UITestSupport.ImageSubtitleSeed.title])
        XCTAssertEqual(services.library.items.first?.fileName.hasSuffix(".mkv"), true)
    }

    // MARK: Wording

    func testWording() {
        XCTAssertEqual(ImageSubtitleWording.readingLine(SubtitleOCRProgress(fraction: 0.34, lines: 212)),
                       "Reading the subtitles from images… 34 % · 212 lines")
        XCTAssertEqual(ImageSubtitleWording.readingLine(nil), "Reading the subtitles from images… 0 % · 0 lines")
        XCTAssertEqual(ImageSubtitleWording.readingLine(SubtitleOCRProgress(fraction: 1.7, lines: 1)),
                       "Reading the subtitles from images… 100 % · 1 line")
        XCTAssertEqual(ImageSubtitleWording.percent(.nan), "0 %")
        XCTAssertEqual(ImageSubtitleWording.batchRowLine(SubtitleOCRProgress(fraction: 0.5, lines: 40)),
                       "Reading from images · 50 % · 40 lines")
        XCTAssertEqual(ImageSubtitleWording.onDeviceNote, "Text recognition runs on this iPhone. Nothing is sent.")
        XCTAssertEqual(ImageSubtitleWording.readFromImagesNote, "Read from images — a few characters may be misread.")
        XCTAssertTrue(ImageSubtitleWording.stoppedLine(SubtitleOCRProgress(fraction: 0.2, lines: 3)).contains("3 lines read so far are kept"))
        XCTAssertTrue(ImageSubtitleWording.stoppedLine(SubtitleOCRProgress(fraction: 0.2, lines: 1)).contains("1 line read so far is kept"))
        XCTAssertFalse(ImageSubtitleWording.stoppedLine(nil).contains("kept"))
    }

    // MARK: Which tracks

    @MainActor
    func testTheImageTracksAreListedAndCanBeRead() async throws {
        let (services, item, manifest) = try makeLibrary()
        let tracks = await services.subtitles.tracks(for: item)
        XCTAssertEqual(tracks.count, 2, "\(tracks.map(\.id))")
        XCTAssertTrue(tracks.allSatisfy { $0.kind == .image }, "The fixture has no text subtitle track")
        let pgs = try fixtureTrack("pgs", in: tracks, manifest: manifest)
        let vobsub = try fixtureTrack("vobsub", in: tracks, manifest: manifest)
        XCTAssertTrue(pgs.isDefault)
        XCTAssertEqual(pgs.language?.primary, "en")
        XCTAssertEqual(SubtitleRepository.imageCodecLabel(pgs), "PGS")
        XCTAssertEqual(SubtitleRepository.imageCodecLabel(vobsub), "VobSub")
        for track in [pgs, vobsub] {
            XCTAssertTrue(SubtitleRepository.canReadImageTrack(track))
            XCTAssertNil(SubtitleRepository.imageTrackUnreadableReason(track))
            XCTAssertNil(TranslationSheetModel.unavailableReason(track), "A readable image track can be chosen in the Translate sheet")
            XCTAssertTrue(BatchTranslationCoordinator.isUsableSource(track))
        }
        XCTAssertEqual(BatchSourceChooser.label(for: pgs), "English · PGS · image")
        XCTAssertEqual(BatchSourceChooser.label(for: vobsub), "English · VobSub · image · English (DVD)")
        XCTAssertEqual(SubtitleRepository.partialReadingFileName(for: pgs.id),
                       SubtitleRepository.cacheFileName(for: pgs.id).replacingOccurrences(of: ".json", with: ".ocr-partial.json"))
    }

    @MainActor
    func testImageTracksThatCannotBeReadSayWhy() async throws {
        let (services, item, _) = try makeLibrary()
        let dvb = SubtitleTrackDescriptor(id: "emb:mkv:9", title: "Deutsch", language: LanguageCode("de"), format: .unknown, kind: .image,
                                          origin: .embedded(container: .matroska, streamID: 9, codecID: "S_DVBSUB"))
        let inMP4 = SubtitleTrackDescriptor(id: "emb:mp4:5", title: "English", language: .english, format: .unknown, kind: .image,
                                            origin: .embedded(container: .mp4, streamID: 5, codecID: "S_HDMV/PGS"))
        XCTAssertFalse(SubtitleRepository.canReadImageTrack(dvb))
        XCTAssertEqual(SubtitleRepository.imageTrackUnreadableReason(dvb), "This image subtitle format (DVB) can't be read")
        XCTAssertEqual(TranslationSheetModel.unavailableReason(dvb), "This image subtitle format (DVB) can't be read")
        XCTAssertEqual(TranslationSheetModel.unavailableReason(inMP4), "Image-based subtitles can only be read from MKV files")
        XCTAssertFalse(BatchTranslationCoordinator.isUsableSource(dvb))
        XCTAssertEqual(BatchTranslationSheetModel.unreadableImageDetail(in: [dvb]),
                       "Only image-based subtitles. This image subtitle format (DVB) can't be read.")
        XCTAssertNil(BatchTranslationSheetModel.unreadableImageDetail(in: [dvb, inMP4]), "Two different reasons: the general text is shown")

        let arabicPictures = SubtitleTrackDescriptor(id: "emb:mkv:8", title: "Arabic", language: .arabic, format: .unknown, kind: .image,
                                                     origin: .embedded(container: .matroska, streamID: 8, codecID: "S_HDMV/PGS"))
        XCTAssertEqual(TranslationSheetModel.unavailableReason(arabicPictures), "Already Arabic")

        do {
            _ = try await services.subtitles.document(for: dvb, item: item)
            XCTFail("A DVB track cannot be read")
        } catch {
            let message = readableMessage(for: error)
            XCTAssertTrue(message.contains("This image subtitle format (DVB) can't be read"), message)
            XCTAssertTrue(message.contains("Deutsch"), message)
        }
    }

    // MARK: Reading, caching

    @MainActor
    func testReadingAnImageTrackGivesItsTextOnceAndCachesIt() async throws {
        let (services, item, manifest) = try makeLibrary()
        let recognizer = ScriptedRecognizer(manifest: manifest)
        services.subtitles.recognizer = recognizer
        let tracks = await services.subtitles.tracks(for: item)

        for codec in ["pgs", "vobsub"] {
            let track = try fixtureTrack(codec, in: tracks, manifest: manifest)
            let expected = try XCTUnwrap(manifest.track(number: try streamID(of: track)))
            recognizer.reset()
            var fractions: [Double] = []
            let document = try await services.subtitles.document(for: track, item: item) { fractions.append($0) }

            XCTAssertEqual(document.cues.map(\.text), expected.cues.map(\.text), codec)
            XCTAssertEqual(document.cues.count, expected.cues.count)
            for (cue, line) in zip(document.cues, expected.cues) {
                XCTAssertEqual(cue.start, line.start, accuracy: 0.05, "\(codec): \(line.text)")
                XCTAssertEqual(cue.end, line.end, accuracy: 0.05, "\(codec): \(line.text)")
            }
            XCTAssertEqual(document.cues.map(\.index), Array(0..<document.cues.count))
            XCTAssertEqual(Set(document.cues.map(\.id)).count, document.cues.count)
            XCTAssertEqual(document.language?.primary, "en")
            XCTAssertEqual(recognizer.recognised, Array(0..<expected.cues.count), "\(codec): every picture is recognised once, in order")
            XCTAssertEqual(fractions.last ?? 0, 1, accuracy: 0.0001, "The reading reports its progress up to the end")
            XCTAssertEqual(fractions, fractions.sorted())

            // Cached next to the extracted text tracks; no partial-progress file is left.
            let directory = services.subtitles.extractionDirectory(for: item.id)
            let cacheURL = directory.appendingPathComponent(SubtitleRepository.cacheFileName(for: track.id))
            XCTAssertEqual(SubtitleRepository.readCache(cacheURL), document)
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: directory.appendingPathComponent(SubtitleRepository.partialReadingFileName(for: track.id)).path))

            // From memory, then from the file: nothing is recognised again.
            let again = try await services.subtitles.document(for: track, item: item)
            XCTAssertEqual(again, document)
            services.subtitles.forget(itemID: item.id)
            let fromDisk = try await services.subtitles.imageDocument(for: track, item: item)
            XCTAssertEqual(fromDisk, document)
            let cached = await services.subtitles.cachedEmbeddedDocument(for: track, item: item)
            XCTAssertEqual(cached, document)
            XCTAssertEqual(recognizer.recognised.count, expected.cues.count, "\(codec): the cache was not used")
        }

        // "Clear subtitle cache" (Settings) removes the readings too.
        let pgs = try fixtureTrack("pgs", in: tracks, manifest: manifest)
        try services.library.clearExtractionCache()
        services.subtitles.forget(itemID: item.id)
        let cleared = await services.subtitles.cachedEmbeddedDocument(for: pgs, item: item)
        XCTAssertNil(cleared, "A cleared cache holds no reading")
        recognizer.reset()
        _ = try await services.subtitles.document(for: pgs, item: item)
        XCTAssertFalse(recognizer.recognised.isEmpty, "After clearing the cache the track is read again")
    }

    @MainActor
    func testACancelledReadingKeepsWhatItReadAndContinuesFromThere() async throws {
        let (services, item, manifest) = try makeLibrary()
        let recognizer = ScriptedRecognizer(manifest: manifest, holdAfter: 3)
        addTeardownBlock { recognizer.release() }
        services.subtitles.recognizer = recognizer
        let tracks = await services.subtitles.tracks(for: item)
        let track = try fixtureTrack("pgs", in: tracks, manifest: manifest)
        let expected = try XCTUnwrap(manifest.track(number: try streamID(of: track)))
        let subtitles = services.subtitles

        let heard = Heard()
        let reading = Task { @MainActor in
            try await subtitles.imageDocument(for: track, item: item) { heard.lines.append($0.lines) }
        }
        // Three pictures are read; the recogniser is busy with the fourth.
        await wait("three lines are read") { recognizer.recognised.count == 4 && heard.lines.last == 3 }
        reading.cancel()
        do {
            _ = try await reading.value
            XCTFail("The cancelled caller got a document")
        } catch {
            XCTAssertTrue(error is CancellationError, "The caller is released at once, while a picture is still being recognised: \(error)")
        }
        XCTAssertEqual(recognizer.recognised, [0, 1, 2, 3])
        let directory = subtitles.extractionDirectory(for: item.id)
        let partialURL = directory.appendingPathComponent(SubtitleRepository.partialReadingFileName(for: track.id))
        let cacheURL = directory.appendingPathComponent(SubtitleRepository.cacheFileName(for: track.id))

        // The picture in hand is finished, then the reading stops and saves what it read.
        recognizer.release()
        await wait("the reading has stopped") { FileManager.default.fileExists(atPath: partialURL.path) }
        XCTAssertEqual(recognizer.recognised, [0, 1, 2, 3], "Nobody waits any more: the reading goes no further")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path), "No document is cached before the reading has finished")

        // Asking again continues: no picture is recognised a second time.
        let document = try await subtitles.imageDocument(for: track, item: item)
        XCTAssertEqual(document.cues.map(\.text), expected.cues.map(\.text))
        XCTAssertEqual(recognizer.recognised, Array(0..<expected.cues.count),
                       "Every picture was recognised exactly once over both attempts")
        XCTAssertEqual(SubtitleRepository.readCache(cacheURL), document)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partialURL.path),
                       "The partial-progress file goes when the reading is complete")
    }

    @MainActor
    func testAskingAgainRightAfterCancellingWaitsForTheStoppedReading() async throws {
        let (services, item, manifest) = try makeLibrary()
        let recognizer = ScriptedRecognizer(manifest: manifest, holdAfter: 2)
        addTeardownBlock { recognizer.release() }
        services.subtitles.recognizer = recognizer
        let tracks = await services.subtitles.tracks(for: item)
        let track = try fixtureTrack("pgs", in: tracks, manifest: manifest)
        let expected = try XCTUnwrap(manifest.track(number: try streamID(of: track)))
        let subtitles = services.subtitles

        let first = Task { @MainActor in try await subtitles.imageDocument(for: track, item: item) }
        await wait("the reading is under way") { recognizer.recognised.count == 3 }
        first.cancel()
        _ = try? await first.value
        // The first reading is still finishing its picture when the track is asked for again:
        // the new reading starts after it and continues from what it saved.
        let second = Task { @MainActor in try await subtitles.imageDocument(for: track, item: item) }
        await Task.yield()
        recognizer.release()
        let document = try await second.value
        XCTAssertEqual(document.cues.map(\.text), expected.cues.map(\.text))
        XCTAssertEqual(recognizer.recognised, Array(0..<expected.cues.count), "One reading at a time, and no picture twice")
    }

    @MainActor
    func testCallersShareOneReadingAndOneOfThemCanGiveUp() async throws {
        let (services, item, manifest) = try makeLibrary()
        let recognizer = ScriptedRecognizer(manifest: manifest, holdAfter: 2)
        addTeardownBlock { recognizer.release() }
        services.subtitles.recognizer = recognizer
        let tracks = await services.subtitles.tracks(for: item)
        let track = try fixtureTrack("pgs", in: tracks, manifest: manifest)
        let expected = try XCTUnwrap(manifest.track(number: try streamID(of: track)))
        let subtitles = services.subtitles

        let patientHeard = Heard()
        let impatient = Task { @MainActor in try await subtitles.imageDocument(for: track, item: item) }
        let patient = Task { @MainActor in
            try await subtitles.imageDocument(for: track, item: item) { patientHeard.lines.append($0.lines) }
        }
        // Both wait for the same reading (the second caller hears its progress as well).
        await wait("both callers wait for the reading") { recognizer.recognised.count == 3 && patientHeard.lines.last == 2 }
        impatient.cancel()
        do {
            _ = try await impatient.value
            XCTFail("The cancelled caller got a document")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(recognizer.recognised, [0, 1, 2], "The cancelled caller did not wait for the end")

        recognizer.release()
        let document = try await patient.value
        XCTAssertEqual(document.cues.map(\.text), expected.cues.map(\.text))
        XCTAssertEqual(recognizer.recognised, Array(0..<expected.cues.count), "One reading for both callers, not stopped by the one who left")
        XCTAssertEqual(patientHeard.lines.last, expected.cues.count)
    }

    @MainActor
    func testNoTextIsAPlainFailureAndRetryReadsAgain() async throws {
        let (services, item, manifest) = try makeLibrary()
        let silent = ScriptedRecognizer(manifest: manifest, silent: true)
        services.subtitles.recognizer = silent
        let tracks = await services.subtitles.tracks(for: item)
        let track = try fixtureTrack("pgs", in: tracks, manifest: manifest)
        let expected = try XCTUnwrap(manifest.track(number: try streamID(of: track)))

        for attempt in 1...2 {
            do {
                _ = try await services.subtitles.document(for: track, item: item)
                XCTFail("A track without readable text has no document")
            } catch {
                XCTAssertEqual(readableMessage(for: error), "No text could be read from this image subtitle track.")
            }
            // A picture nothing was read from gets a second look (its plain rendering), so the
            // recogniser is asked twice per subtitle.
            XCTAssertEqual(silent.recognised.count, expected.cues.count * 2 * attempt, "Retry looks at the pictures again")
        }
        let cacheURL = services.subtitles.extractionDirectory(for: item.id)
            .appendingPathComponent(SubtitleRepository.cacheFileName(for: track.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path))

        services.subtitles.recognizer = ScriptedRecognizer(manifest: manifest)
        let document = try await services.subtitles.document(for: track, item: item)
        XCTAssertEqual(document.cues.count, expected.cues.count)
    }

    // MARK: Translate sheet

    @MainActor
    func testTheTranslateSheetReadsTheImageTrackStopsAndContinues() async throws {
        let (services, item, manifest) = try makeLibrary()
        let recognizer = ScriptedRecognizer(manifest: manifest, holdAfter: 3)
        addTeardownBlock { recognizer.release() }
        services.subtitles.recognizer = recognizer
        let session = PlayerSession(item: item, services: services)
        defer { session.tearDown() }
        await session.reloadSubtitleTracks()
        let pgs = try fixtureTrack("pgs", in: session.subtitleTracks, manifest: manifest)
        let expected = try XCTUnwrap(manifest.track(number: try streamID(of: pgs)))
        let partialURL = services.subtitles.extractionDirectory(for: item.id)
            .appendingPathComponent(SubtitleRepository.partialReadingFileName(for: pgs.id))

        let model = TranslationSheetModel(session: session)
        XCTAssertEqual(model.sourceTracks.count, 2)
        await model.onAppear()
        XCTAssertEqual(model.selectedTrackID, pgs.id, "No text track: the English image track flagged default is the source")
        XCTAssertTrue(model.isImageSource)
        // Reading starts with the sheet, like loading a text track.
        await wait("three lines are read") { recognizer.recognised.count == 4 && model.readingProgress?.lines == 3 }
        XCTAssertEqual(model.stage, .readingImages)
        XCTAssertNil(model.spec, "Nothing can be translated before the text is read")
        let fraction = try XCTUnwrap(model.readingProgress?.fraction)
        XCTAssertTrue(fraction > 0 && fraction < 1, "\(fraction)")

        // Cancel: the sheet says so at once; the reading stops and what was read is kept.
        model.cancelReading()
        XCTAssertEqual(model.stage, .readingStopped)
        XCTAssertEqual(model.readingProgress?.lines, 3)
        recognizer.release()
        await wait("the reading has stopped") { FileManager.default.fileExists(atPath: partialURL.path) }
        XCTAssertEqual(model.stage, .readingStopped, "A stopped reading stays stopped until the person continues")
        XCTAssertEqual(recognizer.recognised, [0, 1, 2, 3])

        // Continue reading: goes on from there, then the sheet is ready like for a text track.
        model.reload()
        await wait("the reading finishes") { model.stage == .ready }
        XCTAssertEqual(model.sourceDocument?.cues.map(\.text), expected.cues.map(\.text))
        XCTAssertEqual(recognizer.recognised, Array(0..<expected.cues.count), "No picture was recognised twice")
        XCTAssertEqual(model.readingProgress, SubtitleOCRProgress(fraction: 1, lines: expected.cues.count))
        let spec = try XCTUnwrap(model.spec)
        XCTAssertEqual(spec.source.cues.count, expected.cues.count)
        XCTAssertEqual(model.jobKey, TranslationJobKey(itemID: item.id, sourceTrackID: pgs.id))

        // The other image track can be chosen too; choosing it reads it.
        let vobsub = try fixtureTrack("vobsub", in: session.subtitleTracks, manifest: manifest)
        let vobsubLines = try XCTUnwrap(manifest.track(number: try streamID(of: vobsub))).cues.count
        recognizer.reset()
        model.selectTrack(vobsub.id)
        XCTAssertEqual(model.stage, .readingImages)
        await wait("the VobSub track is read") { model.stage == .ready }
        XCTAssertEqual(model.sourceDocument?.cues.count, vobsubLines)
        XCTAssertEqual(recognizer.recognised.count, vobsubLines)
    }

    @MainActor
    func testClosingTheSheetStopsTheReadingAndAFinishedTranslationNeverStartsOne() async throws {
        let (services, item, manifest) = try makeLibrary()
        let recognizer = ScriptedRecognizer(manifest: manifest, holdAfter: 2)
        addTeardownBlock { recognizer.release() }
        services.subtitles.recognizer = recognizer
        let session = PlayerSession(item: item, services: services)
        defer { session.tearDown() }
        await session.reloadSubtitleTracks()
        let pgs = try fixtureTrack("pgs", in: session.subtitleTracks, manifest: manifest)
        let expected = try XCTUnwrap(manifest.track(number: try streamID(of: pgs)))
        let partialURL = services.subtitles.extractionDirectory(for: item.id)
            .appendingPathComponent(SubtitleRepository.partialReadingFileName(for: pgs.id))

        let model = TranslationSheetModel(session: session)
        await model.onAppear()
        await wait("the reading is under way") { recognizer.recognised.count == 3 && model.readingProgress?.lines == 2 }
        model.sheetClosed()
        XCTAssertEqual(model.stage, .readingStopped)
        recognizer.release()
        await wait("the reading has stopped") { FileManager.default.fileExists(atPath: partialURL.path) }
        XCTAssertEqual(recognizer.recognised, [0, 1, 2], "Closing the sheet stops the reading")

        // Opening the sheet again continues where it stopped.
        let reopened = TranslationSheetModel(session: session)
        await reopened.onAppear()
        await wait("the reading finishes") { reopened.stage == .ready }
        XCTAssertEqual(recognizer.recognised, Array(0..<expected.cues.count))
        let document = try XCTUnwrap(reopened.sourceDocument)

        // Once an Arabic translation exists the sheet shows it; with the reading cache cleared it
        // still does not start to read the pictures again by itself.
        var translated = document
        translated.language = .arabic
        _ = try services.library.saveTranslation(translated, sourceTrackID: pgs.id, providerID: mock, modelID: "test", to: item.id)
        await session.reloadSubtitleTracks()
        try services.library.clearExtractionCache()
        services.subtitles.forget(itemID: item.id)
        recognizer.reset()
        let later = TranslationSheetModel(session: session)
        await later.onAppear()
        XCTAssertEqual(later.selectedTrackID, pgs.id)
        guard case .done = later.stage else { return XCTFail("Expected the finished translation, got \(later.stage)") }
        // Give the sheet's loading task time to do whatever it is going to do.
        for _ in 0..<20 { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(later.sourceState, .idle)
        XCTAssertNil(later.sourceDocument)
        XCTAssertEqual(recognizer.recognised, [], "Looking at a finished translation starts no reading")

        // "Translate again" needs the text: now it is read.
        later.translateAgain()
        await wait("the pictures are read again") { later.stage == .ready }
        XCTAssertEqual(recognizer.recognised, Array(0..<expected.cues.count))
    }

    // MARK: Batch

    @MainActor
    func testABatchChoosesReadsAndTranslatesTheImageTrack() async throws {
        let (services, pictures, manifest) = try makeLibrary()
        services.batch.attach(services)
        var text = try services.library.importVideo(from: try fixtureURL("night-roof.mkv"), copy: true)
        text.title = "Text"
        try services.library.update(text)
        let recognizer = ScriptedRecognizer(manifest: manifest, holdAfter: 2)
        addTeardownBlock { recognizer.release() }
        services.subtitles.recognizer = recognizer
        let tracks = await services.subtitles.tracks(for: pictures)
        let pgs = try fixtureTrack("pgs", in: tracks, manifest: manifest)
        let expected = try XCTUnwrap(manifest.track(number: try streamID(of: pgs)))

        // The review: the video with pictures only is not left out; a text track is still preferred.
        let model = BatchTranslationSheetModel(services: services, request: BatchSheetRequest(videoIDs: [pictures.id, text.id]))
        await model.onAppear()
        XCTAssertFalse(model.isLoadingEntries)
        let pictureEntry = try XCTUnwrap(model.entries.first { $0.id == pictures.id })
        XCTAssertEqual(pictureEntry.sourceTrackID, pgs.id)
        XCTAssertNil(pictureEntry.unavailable)
        XCTAssertTrue(pictureEntry.isIncluded)
        XCTAssertEqual(pictureEntry.candidates.count, 2, "The VobSub track can be picked by hand")
        XCTAssertEqual(pictureEntry.source.map { BatchSourceChooser.label(for: $0) }, "English · PGS · image")
        XCTAssertEqual(model.entries.first { $0.id == text.id }?.sourceTrackID, "emb:mkv:4")
        XCTAssertEqual(model.includedCount, 2)
        XCTAssertEqual(model.selection, [BatchSelection(videoID: pictures.id, sourceTrackID: pgs.id),
                                         BatchSelection(videoID: text.id, sourceTrackID: "emb:mkv:4")])
        XCTAssertEqual(recognizer.recognised, [], "Listing the tracks reads nothing")

        // Translate all: the pictures are read in the reading step, which shows how far they are.
        let batch = services.batch
        batch.prepare(model.selection, providerID: mock, retranslate: false)
        XCTAssertNotNil(batch.readingProgress)
        await wait("two lines of the pictures are read") { recognizer.recognised.count == 3 && batch.readingDetail?.lines == 2 }
        XCTAssertEqual(batch.readingProgress?.done, 0)
        XCTAssertEqual(batch.readingProgress?.total, 2)
        XCTAssertNil(batch.queue, "Nothing is translated before the reading is done")
        recognizer.release()
        await wait("the batch finishes") { batch.queue?.state == .finished }
        XCTAssertNil(batch.readingDetail)
        XCTAssertTrue(batch.imageReading.isEmpty)
        let queue = try XCTUnwrap(batch.queue)
        XCTAssertEqual(queue.items.map(\.state), [.done, .done])
        XCTAssertEqual(queue.item(pictures.id)?.sourceLabel, "English · PGS · image")
        XCTAssertEqual(queue.item(pictures.id)?.totalLines, expected.cues.count)
        XCTAssertEqual(recognizer.recognised, Array(0..<expected.cues.count), "The pictures are read once")

        // Saved like any translation: an Arabic text track of the image track, with its timestamps.
        let saved = try XCTUnwrap(services.library.item(id: pictures.id))
        let ref = try XCTUnwrap(saved.translatedSubtitles.first)
        XCTAssertEqual(ref.sourceTrackID, pgs.id)
        XCTAssertEqual(ref.id, SubtitleTrackDescriptor.translatedID(target: .arabic, sourceTrackID: pgs.id))
        let translation = try services.library.loadTranslation(ref)
        XCTAssertEqual(translation.cues.count, expected.cues.count)
        for (cue, line) in zip(translation.cues, expected.cues) {
            XCTAssertEqual(cue.start, line.start, accuracy: 0.05)
            XCTAssertNotEqual(cue.text, line.text, "The saved track holds the translation, not the English line")
        }
        let listed = await services.subtitles.tracks(for: saved)
        let arabic = try XCTUnwrap(listed.first { $0.id == ref.id })
        XCTAssertEqual(arabic.kind, .text, "The translation is a text track drawn by Sable")
        XCTAssertEqual(arabic.timingGroupID, pgs.id, "It shares the image track's timing group")

        // A second batch skips it; nothing is read or translated again.
        batch.discard()
        recognizer.reset()
        batch.prepare([BatchSelection(videoID: pictures.id, sourceTrackID: pgs.id)], providerID: mock, retranslate: false)
        await wait("the second batch finishes") { batch.queue?.state == .finished }
        XCTAssertEqual(batch.queue?.items.map(\.state), [.skipped])
        XCTAssertEqual(recognizer.recognised, [])
        batch.discard()
    }

    @MainActor
    func testCancellingABatchWhileItReadsPicturesStopsTheReading() async throws {
        let (services, pictures, manifest) = try makeLibrary()
        services.batch.attach(services)
        let recognizer = ScriptedRecognizer(manifest: manifest, holdAfter: 2)
        addTeardownBlock { recognizer.release() }
        services.subtitles.recognizer = recognizer
        let tracks = await services.subtitles.tracks(for: pictures)
        let pgs = try fixtureTrack("pgs", in: tracks, manifest: manifest)
        let expected = try XCTUnwrap(manifest.track(number: try streamID(of: pgs)))
        let partialURL = services.subtitles.extractionDirectory(for: pictures.id)
            .appendingPathComponent(SubtitleRepository.partialReadingFileName(for: pgs.id))
        let batch = services.batch

        batch.prepare([BatchSelection(videoID: pictures.id, sourceTrackID: pgs.id)], providerID: mock, retranslate: false)
        await wait("the pictures are being read") { recognizer.recognised.count == 3 && batch.readingDetail?.lines == 2 }
        batch.cancelPreparation()
        XCTAssertNil(batch.preparation)
        XCTAssertNil(batch.readingDetail)
        XCTAssertNil(batch.queue, "Nothing started")
        recognizer.release()
        await wait("the reading has stopped") { FileManager.default.fileExists(atPath: partialURL.path) }
        XCTAssertEqual(recognizer.recognised, [0, 1, 2])

        // Translate all again: the reading continues, then the video is translated.
        batch.prepare([BatchSelection(videoID: pictures.id, sourceTrackID: pgs.id)], providerID: mock, retranslate: false)
        await wait("the batch finishes") { batch.queue?.state == .finished }
        XCTAssertEqual(batch.queue?.items.map(\.state), [.done])
        XCTAssertEqual(recognizer.recognised, Array(0..<expected.cues.count))
        batch.discard()
    }

    @MainActor
    func testAVideoOfABatchReadsItsPicturesInItsOwnTurnWhenTheyAreNotCachedAnyMore() async throws {
        let root = temporaryRoot()
        let (services, pictures, manifest) = try makeLibrary(root: root)
        let tracks = await services.subtitles.tracks(for: pictures)
        let pgs = try fixtureTrack("pgs", in: tracks, manifest: manifest)
        let expected = try XCTUnwrap(manifest.track(number: try streamID(of: pgs)))

        // A batch that needs a confirmation was saved; after a relaunch Resume reads the
        // pictures to show the totals again.
        let settings = BatchQueue.Settings(providerID: mock, modelID: services.translation.modelID(for: mock), targetLanguage: "ar",
                                           concurrency: 1, retranslate: false, requiresConfirmation: true)
        let saved = BatchQueue(settings: settings, items: [
            BatchQueue.NewItem(videoID: pictures.id, title: pictures.title, sourceTrackID: pgs.id, sourceLabel: "English · PGS · image"),
        ])
        BatchTranslationCoordinator.write(saved, to: services.batch.storeURL)

        let relaunched = try makeServices(root: root)
        relaunched.batch.attach(relaunched)
        let recognizer = ScriptedRecognizer(manifest: manifest)
        addTeardownBlock { recognizer.release() }
        relaunched.subtitles.recognizer = recognizer
        let batch = relaunched.batch
        XCTAssertEqual(batch.queue?.state, .paused)
        batch.resume()
        await wait("the confirmation is shown") { batch.pendingConfirmation != nil }
        XCTAssertEqual(batch.pendingConfirmation?.estimate.cueCount, expected.cues.count)
        XCTAssertEqual(recognizer.recognised, Array(0..<expected.cues.count), "The totals need the text: the pictures were read")

        // The reading cache is cleared before the confirmation is given: the video's own Reading
        // step reads the pictures, and its row shows how far that is.
        try relaunched.library.clearExtractionCache()
        relaunched.subtitles.forget(itemID: pictures.id)
        recognizer.reset()
        recognizer.hold(after: 2)
        batch.confirm()
        await wait("the video's turn reads the pictures") {
            recognizer.recognised.count == 3 && batch.imageReading[pictures.id]?.lines == 2
        }
        XCTAssertEqual(batch.queue?.item(pictures.id)?.state, .reading)
        recognizer.release()
        await wait("the batch finishes") { batch.queue?.state == .finished }
        XCTAssertEqual(batch.queue?.items.map(\.state), [.done])
        XCTAssertTrue(batch.imageReading.isEmpty)
        XCTAssertEqual(recognizer.recognised, Array(0..<expected.cues.count))
        XCTAssertEqual(relaunched.library.item(id: pictures.id)?.translatedSubtitles.map(\.sourceTrackID), [pgs.id])
        batch.discard()
        await batch.flush()
    }

    // MARK: Helpers

    /// What a caller heard through its progress closure (only touched on the main actor).
    private final class Heard: @unchecked Sendable {
        var lines: [Int] = []
    }

    /// Answers with the manifest's line for each picture and notes which pictures it was asked
    /// about. With `holdAfter: n` the first n pictures are answered at once and the next one
    /// waits until `release()`: a reading that is "under way" for as long as the test needs.
    /// `silent` finds no text at all.
    private final class ScriptedRecognizer: SubtitleTextRecognizing, @unchecked Sendable {
        let identifier: String
        private let manifest: ImageSubtitleManifest
        private let silent: Bool
        private let condition = NSCondition()
        private var indices: [Int] = []
        private var holdAfter: Int?

        init(manifest: ImageSubtitleManifest, holdAfter: Int? = nil, silent: Bool = false) {
            self.manifest = manifest
            self.holdAfter = holdAfter
            self.silent = silent
            self.identifier = silent ? "test-silent" : "test-scripted"
        }

        /// The cue indices handed to the recogniser so far, in order (the last one may be held).
        var recognised: [Int] {
            condition.lock()
            defer { condition.unlock() }
            return indices
        }

        /// Forgets what was asked so far.
        func reset() {
            condition.lock()
            indices = []
            condition.unlock()
        }

        /// From now on: `count` more pictures are answered at once, the next one waits.
        func hold(after count: Int) {
            condition.lock()
            holdAfter = indices.count + count
            condition.unlock()
        }

        /// Lets a held picture (and every later one) through.
        func release() {
            condition.lock()
            holdAfter = nil
            condition.broadcast()
            condition.unlock()
        }

        func recognizeText(in image: OCRImage, context: SubtitleOCRPipeline.CueContext) throws -> [RecognizedTextLine] {
            condition.lock()
            indices.append(context.index)
            while let limit = holdAfter, indices.count > limit { condition.wait() }
            condition.unlock()
            guard !silent, image.width > 0, image.height > 0,
                  let text = manifest.text(trackNumber: context.trackNumber, cueIndex: context.index, start: context.start) else { return [] }
            return SubtitleOCRPipeline.lines(forText: text)
        }
    }

    private func fixtureURL(_ name: String) throws -> URL {
        let directory = try XCTUnwrap(Bundle.main.url(forResource: "UITestFixtures", withExtension: nil),
                                      "UITestFixtures is missing from the Debug app bundle")
        let url = directory.appendingPathComponent(name)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "Fixture \(name) missing")
        return url
    }

    private func temporaryRoot() -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SableImageSubtitleTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }
        return root
    }

    /// Services on `root` (a new temporary library when nil).
    @MainActor
    private func makeServices(root: URL? = nil) throws -> AppServices {
        try AppServices(root: root ?? temporaryRoot())
    }

    /// A temporary library that holds the image subtitle fixture, and the fixture's manifest.
    @MainActor
    private func makeLibrary(root: URL? = nil) throws -> (AppServices, MediaItem, ImageSubtitleManifest) {
        let services = try makeServices(root: root)
        var item = try services.library.importVideo(from: try fixtureURL(UITestSupport.ImageSubtitleSeed.fileName), copy: true)
        item.title = "Pictures"
        try services.library.update(item)
        let manifest = try XCTUnwrap(UITestSupport.imageSubtitleManifest(), "The fixture's manifest is missing or unreadable")
        return (services, services.library.item(id: item.id) ?? item, manifest)
    }

    /// The fixture's track with the manifest's `codec` ("pgs" / "vobsub").
    private func fixtureTrack(_ codec: String, in tracks: [SubtitleTrackDescriptor], manifest: ImageSubtitleManifest,
                              file: StaticString = #filePath, line: UInt = #line) throws -> SubtitleTrackDescriptor {
        let number = try XCTUnwrap(manifest.tracks.first { $0.codec == codec }?.trackNumber, "The manifest lists no \(codec) track",
                                   file: file, line: line)
        let id = SubtitleTrackDescriptor.embeddedID(container: .matroska, streamID: number)
        return try XCTUnwrap(tracks.first { $0.id == id }, "\(id) missing from \(tracks.map(\.id))", file: file, line: line)
    }

    private func streamID(of track: SubtitleTrackDescriptor) throws -> Int {
        guard case let .embedded(_, streamID, _) = track.origin else {
            XCTFail("\(track.id) is not an embedded track")
            throw CancellationError()
        }
        return streamID
    }

    /// Polls `condition` on the main actor until it holds (readings run in tasks of their own).
    @MainActor
    private func wait(_ what: String, timeout: TimeInterval = 60, file: StaticString = #filePath, line: UInt = #line,
                      until condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("Timed out waiting until \(what)", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}
#endif
