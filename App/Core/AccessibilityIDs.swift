import Foundation

// SHARED with the UI test target (compiled into both). Add identifiers; never rename existing ones.
enum AX {
    enum Library {
        static let screen = "library.screen"
        static let importVideo = "library.importVideo"
        static let search = "library.search"
        static let sort = "library.sort"
        static let settings = "library.settings"
        static let emptyState = "library.empty"
        static func item(_ title: String) -> String { "library.item.\(title)" }
        static let itemPrefix = "library.item."
        static let remove = "library.remove"
        // Added by the library agent:
        static let layoutToggle = "library.layoutToggle"
        static let importJob = "library.importJob"
        static let noResults = "library.noResults"
        static let clearSearch = "library.clearSearch"
        static let banner = "library.banner"
        static let rename = "library.rename"
        static let renameField = "library.renameField"
        static let addSubtitle = "library.addSubtitle"
        static let markUnwatched = "library.markUnwatched"
        static let subtitleTargetSheet = "library.subtitleTarget"
        static func subtitleTarget(_ title: String) -> String { "library.subtitleTarget.\(title)" }
    }
    enum Player {
        static let screen = "player.screen"
        static let surface = "player.surface"
        static let playPause = "player.playPause"
        static let close = "player.close"
        static let scrubber = "player.scrubber"
        static let currentTime = "player.currentTime"
        static let duration = "player.duration"
        static let skipBack = "player.skipBack"
        static let skipForward = "player.skipForward"
        static let subtitlesButton = "player.subtitles"
        static let audioButton = "player.audio"
        static let speedButton = "player.speed"
        static let aspectButton = "player.aspect"
        static let pipButton = "player.pip"
        static let moreButton = "player.more"
        static let translateButton = "player.translate"
        static let timingButton = "player.timing"
        static let syncButton = "player.sync"
        static let subtitleText = "player.subtitleText"
        static let errorMessage = "player.error"
        static let loading = "player.loading"
        // Added by the playback agent.
        static let title = "player.title"
        static let lock = "player.lock"
        static let unlock = "player.unlock"
        static let rotate = "player.rotate"
        static let retry = "player.retry"
        static let tryVLC = "player.tryVLC"
        static let subtitleStatus = "player.subtitleStatus"
        static let notice = "player.notice"
        static let seekBadge = "player.seekBadge"
        static let engineTag = "player.engine"
        static func speedOption(_ label: String) -> String { "player.speed.\(label)" }
        static func aspectOption(_ rawValue: String) -> String { "player.aspect.\(rawValue)" }
    }
    enum Tracks {
        static let sheet = "tracks.sheet"
        static func subtitle(_ id: String) -> String { "tracks.subtitle.\(id)" }
        static let subtitleOff = "tracks.subtitle.off"
        static func audio(_ id: String) -> String { "tracks.audio.\(id)" }
        static let importSubtitle = "tracks.importSubtitle"
        // Added by the playback agent.
        static let audioSheet = "tracks.audioSheet"
        static let styleSmaller = "tracks.style.smaller"
        static let styleLarger = "tracks.style.larger"
        static func styleBackground(_ rawValue: String) -> String { "tracks.style.background.\(rawValue)" }
        static func styleFont(_ rawValue: String) -> String { "tracks.style.font.\(rawValue)" }
        static let showOriginal = "tracks.style.showOriginal"
        static let styleDefault = "tracks.style.useDefault"
    }
    enum Translation {
        static let sheet = "translation.sheet"
        static let sourcePicker = "translation.source"
        static let providerPicker = "translation.provider"
        static let start = "translation.start"
        static let cancel = "translation.cancel"
        static let resume = "translation.resume"
        static let progress = "translation.progress"
        static let progressLabel = "translation.progressLabel"
        static let done = "translation.done"
        static let showArabic = "translation.showArabic"
        static let export = "translation.export"
        static let exportedPath = "translation.exportedPath"
        static let confirmPaid = "translation.confirmPaid"
        // Added by the translation agent.
        static func sourceTrack(_ id: String) -> String { "translation.sourceTrack.\(id)" }
        static func provider(_ id: String) -> String { "translation.provider.\(id)" }
        static let claudeModel = "translation.claudeModel"
        static let addAPIKey = "translation.addAPIKey"
        static let estimate = "translation.estimate"
        static let cancelConfirm = "translation.cancelConfirm"
        static let useCached = "translation.useCached"
        static let translateAgain = "translation.translateAgain"
        static let discard = "translation.discard"
        static let error = "translation.error"
        static let retry = "translation.retry"
        static let showEnglish = "translation.showEnglish"
        static let preview = "translation.preview"
        static let exportApplyOffset = "translation.exportApplyOffset"
        static let exportRTLMarks = "translation.exportRTLMarks"
        static let share = "translation.share"
    }
    enum Timing {
        static let panel = "timing.panel"
        static let offsetValue = "timing.offsetValue"
        static let offsetMeaning = "timing.offsetMeaning"
        static let minusOne = "timing.minus1"
        static let minusTenth = "timing.minus0.1"
        static let plusTenth = "timing.plus0.1"
        static let plusOne = "timing.plus1"
        static let entry = "timing.entry"
        static let apply = "timing.apply"
        static let reset = "timing.reset"
        static let undo = "timing.undo"
        // Added by the sync agent.
        static let driftNote = "timing.driftNote"
        static let signToggle = "timing.signToggle"
        static let colon = "timing.colon"
        static let entryMessage = "timing.entryMessage"
        static let trackInfo = "timing.trackInfo"
        static let noTrack = "timing.noTrack"
        static let chooseTrack = "timing.chooseTrack"
    }
    enum Sync {
        static let flow = "sync.flow"
        static let replay = "sync.replay"
        static let mark = "sync.mark"
        static let markedTime = "sync.markedTime"
        static let nudgeBack = "sync.nudgeBack"
        static let nudgeForward = "sync.nudgeForward"
        static let next = "sync.next"
        static let question = "sync.question"
        static func candidate(_ cueID: String) -> String { "sync.candidate.\(cueID)" }
        static let widen = "sync.widen"
        static let search = "sync.search"
        static let computedOffset = "sync.computedOffset"
        static let apply = "sync.apply"
        static let preview = "sync.preview"
        static let confirm = "sync.confirm"
        static let undo = "sync.undo"
        // Added by the sync agent.
        static let stepIndicator = "sync.stepIndicator"
        static let notice = "sync.notice"
        static let timeline = "sync.timeline"
        static let playPause = "sync.playPause"
        static let stepBack = "sync.stepBack"
        static let stepForward = "sync.stepForward"
        static let fineBack = "sync.fineBack"
        static let fineForward = "sync.fineForward"
        static let hearAgain = "sync.hearAgain"
        static let suggestion = "sync.suggestion"
        static let useSuggestion = "sync.useSuggestion"
        static let narrow = "sync.narrow"
        static let back = "sync.back"
        static let emptyCandidates = "sync.emptyCandidates"
        static let problem = "sync.problem"
        static let status = "sync.status"
        static let fineTuneEarlier = "sync.fineTuneEarlier"
        static let fineTuneLater = "sync.fineTuneLater"
        static let drift = "sync.drift"
        static let secondPoint = "sync.secondPoint"
        static let cancelSecondPoint = "sync.cancelSecondPoint"
        static let noTrack = "sync.noTrack"
        static let chooseTrack = "sync.chooseTrack"
    }
    enum Settings {
        static let screen = "settings.screen"
        static let doubleTap = "settings.doubleTap"
        static let apiKeyField = "settings.apiKey"
        static let licenses = "settings.licenses"
        // Added by the library agent:
        static let back = "settings.back"
        static let defaultSpeed = "settings.defaultSpeed"
        static let resume = "settings.resume"
        static let vlcForAll = "settings.vlcForAll"
        static let subtitlePreview = "settings.subtitlePreview"
        static let subtitleSize = "settings.subtitleSize"
        static let subtitleBackground = "settings.subtitleBackground"
        static let subtitleFont = "settings.subtitleFont"
        static let showOriginal = "settings.showOriginal"
        static let storageTotal = "settings.storageTotal"
        static let clearThumbnails = "settings.clearThumbnails"
        static let clearSubtitleCache = "settings.clearSubtitleCache"
        static let version = "settings.version"
        static let licensesScreen = "settings.licensesScreen"
        static func license(_ id: String) -> String { "settings.license.\(id)" }
        // Added by the translation agent.
        static let apiKeySave = "settings.apiKey.save"
        static let apiKeyTest = "settings.apiKey.test"
        static let apiKeyRemove = "settings.apiKey.remove"
        static let apiKeyStatus = "settings.apiKey.status"
        static func defaultProvider(_ id: String) -> String { "settings.translationProvider.\(id)" }
        static func claudeModel(_ id: String) -> String { "settings.claudeModel.\(id)" }
    }
    // Added by the ChatGPT app agent ("Sign in with ChatGPT": Settings block + Translate sheet).
    enum ChatGPT {
        static let block = "chatgpt.block"
        static let previewTag = "chatgpt.previewTag"
        static let disclosure = "chatgpt.disclosure"
        static let signIn = "chatgpt.signIn"
        static let cancelSignIn = "chatgpt.cancelSignIn"
        static let error = "chatgpt.error"
        static let status = "chatgpt.status"
        static let modelPicker = "chatgpt.model"
        static let modelsRetry = "chatgpt.modelsRetry"
        static let usageIndicator = "chatgpt.usage"
        static let manageUsage = "chatgpt.manageUsage"
        static let signOut = "chatgpt.signOut"
        static let unavailableReason = "chatgpt.unavailableReason"
        static let confirmation = "chatgpt.confirmation"
        static let notice = "chatgpt.notice"
        static let noticeDismiss = "chatgpt.notice.gotIt"
        static let limitReached = "chatgpt.limitReached"
    }
}

// MARK: - Batch translation (docs/FILES-AND-BATCH.md, Part 2): library selection, strip, batch sheet.
extension AX {
    enum LibrarySelection {
        /// Enters select mode ("Select") and leaves it ("Done") from the search row.
        static let toggle = "library.selection.toggle"
        /// "Select" in an item's context menu.
        static let menuSelect = "library.selection.menuSelect"
        static let bar = "library.selection.bar"
        static let count = "library.selection.count"
        static let selectAll = "library.selection.selectAll"
        static let translate = "library.selection.translate"
        static let done = "library.selection.done"
    }
    enum Batch {
        static let strip = "batch.strip"
        static let stripDismiss = "batch.strip.dismiss"
        static let sheet = "batch.sheet"
        // Review
        static func reviewItem(_ title: String) -> String { "batch.review.\(title)" }
        static func include(_ title: String) -> String { "batch.include.\(title)" }
        static func source(_ title: String) -> String { "batch.source.\(title)" }
        static let skipExisting = "batch.skipExisting"
        static let start = "batch.start"
        static let replace = "batch.replace"
        static let keepCurrent = "batch.keepCurrent"
        // Reading and confirmation
        static let reading = "batch.reading"
        static let cancelReading = "batch.cancelReading"
        static let estimate = "batch.estimate"
        // Progress
        static let status = "batch.status"
        static let progress = "batch.progress"
        static let progressLabel = "batch.progressLabel"
        static let pauseMessage = "batch.pauseMessage"
        static func item(_ title: String) -> String { "batch.item.\(title)" }
        static func retry(_ title: String) -> String { "batch.retry.\(title)" }
        static let cancel = "batch.cancel"
        static let resume = "batch.resume"
        static let retryFailed = "batch.retryFailed"
        static let done = "batch.done"
    }
}

// MARK: - The Sable folder in Files (docs/FILES-AND-BATCH.md, Part 1).
extension AX {
    enum FilesFolder {
        /// The line in the library's empty state that names the folder as a way to add videos.
        static let emptyStateHint = "filesFolder.emptyStateHint"
        /// Settings › Storage: the row that says where the videos are.
        static let settingsRow = "filesFolder.settingsRow"
        /// Settings › Storage: opens the Files app at the folder.
        static let showInFiles = "filesFolder.showInFiles"
    }
}

// MARK: - Image subtitles read as text on the device (docs/IMAGE-SUBTITLES.md): Translate and batch sheets.
extension AX {
    enum ImageSubtitles {
        /// The reading stage: its progress bar (value "34 percent").
        static let readingProgress = "imageSubtitles.readingProgress"
        /// "Reading the subtitles from images… 34 % · 212 lines".
        static let readingLabel = "imageSubtitles.readingLabel"
        /// "Text recognition runs on this iPhone. Nothing is sent."
        static let onDeviceNote = "imageSubtitles.onDeviceNote"
        /// Cancel while the Translate sheet reads an image track.
        static let cancelReading = "imageSubtitles.cancelReading"
        /// The message after Cancel, and the button that goes on from what was read.
        static let readingStopped = "imageSubtitles.readingStopped"
        static let continueReading = "imageSubtitles.continueReading"
        /// "Read from images — a few characters may be misread."
        static let note = "imageSubtitles.note"
    }
}
