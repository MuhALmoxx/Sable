import Foundation
import SubtitleKit
import LibraryKit
import TranslationKit

// OWNER: playback agent. Image subtitle reading (docs/IMAGE-SUBTITLES.md): translation agent.
@MainActor
final class SubtitleRepository {
    let library: LibraryStore
    let probe: MediaProbeService
    /// Reads the text of image subtitle pictures (Vision; tests and `-mockOCR` use another one).
    var recognizer: any SubtitleTextRecognizing

    private var probeCache: [UUID: MediaProbeResult] = [:]
    private var memoryCache: [String: SubtitleDocument] = [:]
    private var memoryOrder: [String] = []
    private let memoryLimit = 12
    private var matroskaJobs: [UUID: ExtractionJob] = [:]
    /// Readings of image tracks that are running, by "<item id>|<track id>".
    private var imageJobs: [String: ImageReadingJob] = [:]

    init(library: LibraryStore, probe: MediaProbeService, recognizer: (any SubtitleTextRecognizing)? = nil) {
        self.library = library
        self.probe = probe
        self.recognizer = recognizer ?? SubtitleOCRService.makeDefault()
    }

    // MARK: Probe cache

    /// The probe result for an item (probed once per launch; failed probes are not cached).
    func probeResult(for item: MediaItem) async -> MediaProbeResult {
        if let cached = probeCache[item.id] { return cached }
        let result = await probe.probe(url: library.mediaURL(for: item))
        if result.issue == nil { probeCache[item.id] = result }
        return result
    }

    /// Lets the player share the probe it already ran.
    func storeProbe(_ result: MediaProbeResult, for itemID: UUID) {
        if result.issue == nil { probeCache[itemID] = result }
    }

    func cachedProbe(for itemID: UUID) -> MediaProbeResult? { probeCache[itemID] }

    /// Drops everything cached in memory for an item (e.g. after it was removed).
    func forget(itemID: UUID) {
        probeCache[itemID] = nil
        let prefix = itemID.uuidString + "|"
        memoryOrder.removeAll { $0.hasPrefix(prefix) }
        memoryCache = memoryCache.filter { !$0.key.hasPrefix(prefix) }
    }

    // MARK: Tracks

    /// Embedded (probed; cached per item) + external + translated tracks, embedded first.
    func tracks(for item: MediaItem) async -> [SubtitleTrackDescriptor] {
        let embedded = await probeResult(for: item).subtitleTracks
        var tracks = embedded
        tracks += item.externalSubtitles.sorted { $0.addedAt < $1.addedAt }.map(Self.descriptor(for:))
        let sources = tracks
        let translations = item.translatedSubtitles.sorted { $0.createdAt < $1.createdAt }
        var perLanguage: [String: Int] = [:]
        for ref in translations { perLanguage[ref.language.primary, default: 0] += 1 }
        for ref in translations {
            let source = sources.first { $0.id == ref.sourceTrackID }
            var title = "\(ref.language.displayName) (translated)"
            if (perLanguage[ref.language.primary] ?? 0) > 1, let source { title += " · from \(source.title)" }
            tracks.append(SubtitleTrackDescriptor(
                id: ref.id,
                title: title,
                language: ref.language,
                format: source?.format ?? .srt,
                kind: .text,
                origin: .translated(sourceTrackID: ref.sourceTrackID, providerID: ref.providerID, modelID: ref.modelID)))
        }
        return tracks
    }

    nonisolated static func descriptor(for ref: ExternalSubtitleRef) -> SubtitleTrackDescriptor {
        SubtitleTrackDescriptor(id: ref.id, title: ref.displayName, language: ref.language, format: ref.format,
                                kind: .text, origin: .external(fileName: ref.fileName))
    }

    // MARK: Documents

    /// Loads a track's document. Embedded tracks are extracted once (progress 0...1) and cached
    /// under Extracted/<itemID>/. An image-based track (PGS / VobSub in Matroska) is read with
    /// text recognition, which takes a while the first time (see `imageDocument`); image tracks
    /// that cannot be read throw.
    func document(for track: SubtitleTrackDescriptor, item: MediaItem,
                  progress: ((Double) -> Void)? = nil) async throws -> SubtitleDocument {
        guard track.kind == .text else {
            return try await imageDocument(for: track, item: item) { reading in progress?(reading.fraction) }
        }
        switch track.origin {
        case let .external(fileName):
            return try await externalDocument(track: track, item: item, fileName: fileName)
        case let .translated(sourceTrackID, _, _):
            return try translatedDocument(track: track, item: item, sourceTrackID: sourceTrackID)
        case let .embedded(container, streamID, _):
            return try await embeddedDocument(track: track, item: item, container: container,
                                              streamID: streamID, progress: progress)
        }
    }

    nonisolated static func imageCodecLabel(_ track: SubtitleTrackDescriptor) -> String {
        if case let .embedded(_, _, codecID) = track.origin {
            return MediaProbeService.codecLabel(forCodecID: codecID)
        }
        return "bitmap"
    }

    private func externalDocument(track: SubtitleTrackDescriptor, item: MediaItem, fileName: String) async throws -> SubtitleDocument {
        let key = "\(item.id.uuidString)|\(track.id)|\(fileName)"
        if let cached = memoryCache[key] { return cached }
        let url = library.subtitlesDirectory.appendingPathComponent(fileName)
        let language = track.language
        let title = track.title
        let document = try await Task.detached(priority: .userInitiated) { () throws -> SubtitleDocument in
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch {
                throw PlayerError("The subtitle file “\(title)” can't be read. It may have been removed.")
            }
            var document = try SubtitleParser.parse(data: data, fileExtension: url.pathExtension)
            if document.language == nil { document.language = language }
            if document.title == nil { document.title = title }
            return document
        }.value
        remember(document, key: key)
        return document
    }

    private func translatedDocument(track: SubtitleTrackDescriptor, item: MediaItem, sourceTrackID: String) throws -> SubtitleDocument {
        let refs = item.translatedSubtitles + (library.item(id: item.id)?.translatedSubtitles ?? [])
        guard let ref = refs.first(where: { $0.id == track.id }) else {
            throw PlayerError("This translation is no longer available.")
        }
        let key = "\(item.id.uuidString)|\(track.id)|\(ref.fileName)|\(ref.createdAt.timeIntervalSince1970)"
        if let cached = memoryCache[key] { return cached }
        var document = try library.loadTranslation(ref)
        if document.language == nil { document.language = ref.language }
        remember(document, key: key)
        return document
    }

    private func embeddedDocument(track: SubtitleTrackDescriptor, item: MediaItem, container: ContainerKind,
                                  streamID: Int, progress: ((Double) -> Void)?) async throws -> SubtitleDocument {
        let key = "\(item.id.uuidString)|\(track.id)"
        if let cached = memoryCache[key] { return cached }
        let cacheURL = extractionDirectory(for: item.id).appendingPathComponent(Self.cacheFileName(for: track.id))
        if let cached = await Task.detached(priority: .userInitiated, operation: { Self.readCache(cacheURL) }).value {
            remember(cached, key: key)
            return cached
        }

        var document: SubtitleDocument
        switch container {
        case .matroska:
            document = try await extractMatroska(item: item, requested: streamID, progress: progress)
        case .mp4:
            document = try await extractMP4(item: item, track: track, streamID: streamID, cacheURL: cacheURL, progress: progress)
        case .other:
            throw PlayerError("Sable can't read embedded subtitles from this kind of file.")
        }
        if document.language == nil { document.language = track.language }
        if document.title == nil { document.title = track.title }
        remember(document, key: key)
        return document
    }

    // MARK: Extraction

    func extractionDirectory(for itemID: UUID) -> URL {
        library.extractedDirectory.appendingPathComponent(itemID.uuidString, isDirectory: true)
    }

    /// "emb:mkv:3" -> "emb_mkv_3.json".
    nonisolated static func cacheFileName(for trackID: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-")
        let sanitized = String(trackID.map { allowed.contains($0) ? $0 : "_" })
        return sanitized + ".json"
    }

    nonisolated static func readCache(_ url: URL) -> SubtitleDocument? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let document = try? JSONDecoder().decode(SubtitleDocument.self, from: data), !document.cues.isEmpty else {
            try? FileManager.default.removeItem(at: url) // corrupt or empty cache entry
            return nil
        }
        return document
    }

    nonisolated static func writeCache(_ document: SubtitleDocument, to url: URL) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(document)
            try data.write(to: url, options: .atomic)
        } catch {
            playbackLog.error("Couldn't cache extracted subtitles: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Extracts every text track of the file in one pass over its clusters (the expensive part)
    /// and caches all of them, so switching to another embedded track afterwards is instant.
    /// Concurrent requests for the same file share one extraction.
    private func extractMatroska(item: MediaItem, requested: Int, progress: ((Double) -> Void)?) async throws -> SubtitleDocument {
        let job: ExtractionJob
        // A job whose waiters all gave up is cancelled but stays registered until they return;
        // joining it would fail this request with a spurious cancellation, so start afresh.
        if let running = matroskaJobs[item.id], running.trackNumbers.contains(requested), running.task?.isCancelled == false {
            job = running
        } else {
            var numbers: Set<Int> = [requested]
            for descriptor in probeCache[item.id]?.subtitleTracks ?? [] where descriptor.kind == .text {
                if case let .embedded(.matroska, number, _) = descriptor.origin { numbers.insert(number) }
            }
            job = startMatroskaJob(url: library.mediaURL(for: item), directory: extractionDirectory(for: item.id),
                                   numbers: numbers)
            matroskaJobs[item.id] = job
        }

        let token = UUID()
        if let progress { job.listeners[token] = progress }
        job.waiters += 1
        defer {
            job.listeners[token] = nil
            job.waiters -= 1
            if job.waiters == 0, matroskaJobs[item.id] === job { matroskaJobs[item.id] = nil }
        }
        guard let task = job.task else { throw SubtitleError.cancelled }
        let documents = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            Task { @MainActor in job.waiterCancelled() }
        }
        guard let document = documents[requested], !document.cues.isEmpty else {
            throw PlayerError("This subtitle track contains no text lines.")
        }
        return document
    }

    /// Starts the one-pass extraction of every embedded Matroska text track of `item` in the
    /// background, so that switching to any of them later is instant (the pass reads the whole
    /// file, which takes a while for a big film). Does nothing when the file isn't Matroska, has no
    /// text tracks, a pass is already running, or an earlier pass cached the tracks. A selection
    /// made meanwhile joins this pass (see `extractMatroska`). Uses the probe the player stored.
    func prefetchEmbeddedText(for item: MediaItem) {
        guard matroskaJobs[item.id] == nil, let probe = probeCache[item.id], probe.container == .matroska else { return }
        let directory = extractionDirectory(for: item.id)
        var numbers: Set<Int> = []
        var alreadyExtracted = false
        for descriptor in probe.subtitleTracks where descriptor.kind == .text {
            guard case let .embedded(.matroska, number, _) = descriptor.origin else { continue }
            numbers.insert(number)
            let cacheURL = directory.appendingPathComponent(Self.cacheFileName(for: descriptor.id))
            if memoryCache["\(item.id.uuidString)|\(descriptor.id)"] != nil
                || FileManager.default.fileExists(atPath: cacheURL.path) {
                alreadyExtracted = true // every pass extracts all text tracks at once
            }
        }
        guard !numbers.isEmpty, !alreadyExtracted else { return }
        let job = startMatroskaJob(url: library.mediaURL(for: item), directory: directory, numbers: numbers)
        job.isPrefetch = true
        matroskaJobs[item.id] = job
        let itemID = item.id
        Task { [weak self] in
            _ = try? await job.task?.value
            // Nobody joined: forget the finished pass (a waiter's own cleanup handles the rest).
            guard let self, self.matroskaJobs[itemID] === job, job.waiters == 0 else { return }
            self.matroskaJobs[itemID] = nil
        }
    }

    /// Stops a background pass started by `prefetchEmbeddedText` when nobody waits for it (the
    /// player closed first). A pass that a selection or a translation joined keeps running.
    func cancelPrefetch(itemID: UUID) {
        guard let job = matroskaJobs[itemID], job.isPrefetch, job.waiters == 0 else { return }
        job.task?.cancel()
        matroskaJobs[itemID] = nil
    }

    private func startMatroskaJob(url: URL, directory: URL, numbers: Set<Int>) -> ExtractionJob {
        let job = ExtractionJob(trackNumbers: numbers)
        let relay: @Sendable (Double) -> Void = { fraction in
            Task { @MainActor in job.report(fraction) }
        }
        job.task = Task.detached(priority: .userInitiated) {
            let reader = try MatroskaReader(url: url)
            let documents = try reader.extractTextSubtitles(trackNumbers: numbers, progress: relay,
                                                            isCancelled: { Task.isCancelled })
            for (number, document) in documents where !document.cues.isEmpty {
                let trackID = SubtitleTrackDescriptor.embeddedID(container: .matroska, streamID: number)
                Self.writeCache(document, to: directory.appendingPathComponent(Self.cacheFileName(for: trackID)))
            }
            return documents
        }
        return job
    }

    private func extractMP4(item: MediaItem, track: SubtitleTrackDescriptor, streamID: Int, cacheURL: URL,
                            progress: ((Double) -> Void)?) async throws -> SubtitleDocument {
        let url = library.mediaURL(for: item)
        let format = track.format
        let language = track.language
        let title = track.title
        let job = ExtractionJob(trackNumbers: [streamID])
        if let progress { job.listeners[UUID()] = progress }
        let relay: @Sendable (Double) -> Void = { fraction in
            Task { @MainActor in job.report(fraction) }
        }
        let task = Task.detached(priority: .userInitiated) { () async throws -> SubtitleDocument in
            let document = try await MP4TextExtractor.extract(url: url, trackID: streamID, format: format,
                                                              language: language, title: title,
                                                              progress: relay, isCancelled: { Task.isCancelled })
            Self.writeCache(document, to: cacheURL)
            return document
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func remember(_ document: SubtitleDocument, key: String) {
        memoryCache[key] = document
        memoryOrder.removeAll { $0 == key }
        memoryOrder.append(key)
        while memoryOrder.count > memoryLimit {
            let evicted = memoryOrder.removeFirst()
            memoryCache[evicted] = nil
        }
    }

    // MARK: Image subtitles (docs/IMAGE-SUBTITLES.md)

    /// True for an image track whose text can be read from its pictures: PGS and VobSub tracks
    /// of a Matroska file.
    nonisolated static func canReadImageTrack(_ track: SubtitleTrackDescriptor) -> Bool {
        SubtitleOCRSupport.canRead(track)
    }

    /// Why an image track cannot be read ("Image-based subtitles can only be read from MKV
    /// files", "This image subtitle format (DVB) can't be read"); nil when it can be read, and
    /// for text tracks.
    nonisolated static func imageTrackUnreadableReason(_ track: SubtitleTrackDescriptor) -> String? {
        SubtitleOCRSupport.unreadableReason(track)
    }

    /// "emb:mkv:7" -> "emb_mkv_7.ocr-partial.json": what a reading that was stopped has read.
    nonisolated static func partialReadingFileName(for trackID: String) -> String {
        String(cacheFileName(for: trackID).dropLast(".json".count)) + ".ocr-partial.json"
    }

    /// The document of an embedded track when an earlier extraction or reading left it in the
    /// cache; nil otherwise. Never starts an extraction or a reading.
    func cachedEmbeddedDocument(for track: SubtitleTrackDescriptor, item: MediaItem) async -> SubtitleDocument? {
        guard case .embedded = track.origin else { return nil }
        let key = "\(item.id.uuidString)|\(track.id)"
        if let cached = memoryCache[key] { return cached }
        let cacheURL = extractionDirectory(for: item.id).appendingPathComponent(Self.cacheFileName(for: track.id))
        guard let cached = await Task.detached(priority: .userInitiated, operation: { Self.readCache(cacheURL) }).value else {
            return nil
        }
        remember(cached, key: key)
        return cached
    }

    /// The text of a readable image track (see `canReadImageTrack`): its pictures are decoded and
    /// handed to the text recogniser one by one on a background task. The result is cached next
    /// to the extracted text tracks, so this happens once per video and track; what a stopped
    /// reading has read is kept in a partial-progress file and not recognised again. Callers
    /// asking for the same track share one reading. A caller that is cancelled stops waiting at
    /// once; the reading itself stops when nobody waits for it any more.
    func imageDocument(for track: SubtitleTrackDescriptor, item: MediaItem,
                       progress: ((SubtitleOCRProgress) -> Void)? = nil) async throws -> SubtitleDocument {
        guard track.kind == .image, Self.canReadImageTrack(track), case let .embedded(_, streamID, _) = track.origin else {
            let reason = Self.imageTrackUnreadableReason(track) ?? "Sable can't read it as text"
            throw PlayerError("“\(track.title)” is an image-based subtitle track (\(Self.imageCodecLabel(track))). \(reason). The VLC engine can still display it.")
        }
        let key = "\(item.id.uuidString)|\(track.id)"
        if let cached = memoryCache[key] { return cached }
        let directory = extractionDirectory(for: item.id)
        let cacheURL = directory.appendingPathComponent(Self.cacheFileName(for: track.id))
        // A reading that is running has not written the cache yet.
        if runningImageJob(key) == nil,
           let cached = await Task.detached(priority: .userInitiated, operation: { Self.readCache(cacheURL) }).value {
            remember(cached, key: key)
            return cached
        }
        try Task.checkCancellation()

        let job: ImageReadingJob
        if let running = runningImageJob(key) {
            job = running
        } else {
            job = startImageJob(key: key, track: track, streamID: streamID, mediaURL: library.mediaURL(for: item), cacheURL: cacheURL,
                                partialURL: directory.appendingPathComponent(Self.partialReadingFileName(for: track.id)))
            imageJobs[key] = job
        }
        let token = UUID()
        if let progress { job.addListener(token, progress) }
        defer { job.removeListener(token) }
        let document = try await withTaskCancellationHandler {
            try await job.wait(token)
        } onCancel: {
            Task { @MainActor in job.abandon(token) }
        }
        remember(document, key: key)
        return document
    }

    /// The reading of `key` that callers can still join (not one that every caller gave up on:
    /// it is stopping, and joining it would fail the new request with a spurious cancellation).
    private func runningImageJob(_ key: String) -> ImageReadingJob? {
        guard let job = imageJobs[key], !job.isAbandoned, !job.isFinished else { return nil }
        return job
    }

    private func startImageJob(key: String, track: SubtitleTrackDescriptor, streamID: Int, mediaURL: URL, cacheURL: URL,
                               partialURL: URL) -> ImageReadingJob {
        let job = ImageReadingJob()
        // One reading per video and track at a time: a reading that was given up on first
        // finishes saving what it read, then this one continues from there.
        let previous = imageJobs[key]?.task
        let recognizer = self.recognizer
        let request = SubtitleOCRPipeline.Request(mediaURL: mediaURL, trackNumber: streamID, language: track.language,
                                                  title: track.title, recognizerID: recognizer.identifier,
                                                  cacheURL: cacheURL, checkpointURL: partialURL)
        let latest = ReadingProgressBox()
        let relay: @Sendable (SubtitleOCRProgress) -> Void = { progress in
            latest.set(progress)
            Task { @MainActor in job.report(progress) }
        }
        job.task = Task.detached(priority: .userInitiated) { [weak self] in
            _ = await previous?.value
            let result: Result<SubtitleDocument, Error>
            do {
                // Decoding and recognising are synchronous: the whole reading runs on this
                // background task, never on the main actor.
                let document = try SubtitleOCRPipeline.read(request, recognize: { image, context in
                    try recognizer.recognizeText(in: image, context: context)
                }, progress: relay, isCancelled: { Task.isCancelled })
                result = .success(document)
            } catch {
                result = .failure(error)
            }
            // The last progress step may still be on its way to the main actor: hand it over with
            // the result, so every caller hears the end before it gets its document.
            await job.finish(result, lastProgress: latest.value)
            await self?.imageJobEnded(job, key: key)
        }
        return job
    }

    private func imageJobEnded(_ job: ImageReadingJob, key: String) {
        if imageJobs[key] === job { imageJobs[key] = nil }
    }
}

/// One background extraction shared by every caller waiting for it.
@MainActor
private final class ExtractionJob {
    let trackNumbers: Set<Int>
    var task: Task<[Int: SubtitleDocument], Error>?
    var listeners: [UUID: (Double) -> Void] = [:]
    var waiters = 0
    /// Started by `prefetchEmbeddedText` (no caller of its own).
    var isPrefetch = false
    private var cancelledWaiters = 0
    private var lastReported = -1.0

    init(trackNumbers: Set<Int>) {
        self.trackNumbers = trackNumbers
    }

    func report(_ fraction: Double) {
        guard fraction >= 1 || fraction - lastReported >= 0.01 else { return }
        lastReported = fraction
        for listener in listeners.values { listener(fraction) }
    }

    /// Cancels the extraction once every waiter has given up on it.
    func waiterCancelled() {
        cancelledWaiters += 1
        if cancelledWaiters >= waiters { task?.cancel() }
    }
}

/// One reading of an image subtitle track, shared by every caller waiting for it. Like
/// `ExtractionJob`, but a caller that is cancelled is released at once (a reading can take
/// minutes), while the reading goes on for the callers that are left.
@MainActor
private final class ImageReadingJob {
    /// The background task that reads the track; it ends by calling `finish`.
    var task: Task<Void, Never>?
    /// Every caller gave up on this reading; it is stopping.
    private(set) var isAbandoned = false
    private var waiters: [UUID: CheckedContinuation<SubtitleDocument, Error>] = [:]
    private var abandonedTokens: Set<UUID> = []
    private var listeners: [UUID: (SubtitleOCRProgress) -> Void] = [:]
    private var latest: SubtitleOCRProgress?
    private var result: Result<SubtitleDocument, Error>?

    var isFinished: Bool { result != nil }

    /// `listener` hears every step from now on, starting with the latest one.
    func addListener(_ token: UUID, _ listener: @escaping (SubtitleOCRProgress) -> Void) {
        listeners[token] = listener
        if let latest { listener(latest) }
    }

    func removeListener(_ token: UUID) {
        listeners[token] = nil
    }

    /// Progress from the reading (steps that arrive out of order are dropped).
    func report(_ progress: SubtitleOCRProgress) {
        guard result == nil else { return }
        if let latest, progress.lines < latest.lines || progress.fraction < latest.fraction { return }
        latest = progress
        for listener in listeners.values { listener(progress) }
    }

    /// Waits for the reading to end. Throws `CancellationError` when `abandon(token)` is called.
    func wait(_ token: UUID) async throws -> SubtitleDocument {
        if let result { return try result.get() }
        if abandonedTokens.contains(token) { throw CancellationError() }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<SubtitleDocument, Error>) in
            waiters[token] = continuation
        }
    }

    /// The caller behind `token` was cancelled: it stops waiting now. The reading is cancelled
    /// when no caller is left (what it has read stays in the partial-progress file).
    func abandon(_ token: UUID) {
        abandonedTokens.insert(token)
        listeners[token] = nil
        if let continuation = waiters.removeValue(forKey: token) {
            continuation.resume(throwing: CancellationError())
        }
        if waiters.isEmpty, result == nil {
            isAbandoned = true
            task?.cancel()
        }
    }

    func finish(_ result: Result<SubtitleDocument, Error>, lastProgress: SubtitleOCRProgress?) {
        guard self.result == nil else { return }
        if let lastProgress { report(lastProgress) }
        self.result = result
        let waiting = waiters
        waiters.removeAll()
        listeners.removeAll()
        for continuation in waiting.values { continuation.resume(with: result) }
    }
}

/// The latest progress step of a reading, written on its background task.
private final class ReadingProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: SubtitleOCRProgress?

    var value: SubtitleOCRProgress? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func set(_ progress: SubtitleOCRProgress) {
        lock.lock()
        stored = progress
        lock.unlock()
    }
}
