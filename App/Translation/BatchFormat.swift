import Foundation
import TranslationKit

// OWNER: translation agent (batch translation, docs/FILES-AND-BATCH.md Part 2).

/// Text of the batch sheet and the library strip.
enum BatchFormat {
    /// "4 100": thousands separated by a narrow no-break space.
    static func grouped(_ value: Int) -> String {
        var out = ""
        for (offset, character) in String(abs(value)).reversed().enumerated() {
            if offset > 0, offset % 3 == 0 { out.append("\u{202F}") }
            out.append(character)
        }
        return (value < 0 ? "-" : "") + String(out.reversed())
    }

    static func videos(_ count: Int) -> String { count == 1 ? "1 video" : "\(count) videos" }

    /// One word per state (the row's accessibility value, which the UI tests read).
    static func stateWord(_ state: BatchQueue.ItemState) -> String {
        switch state {
        case .waiting: return "Waiting"
        case .reading: return "Reading"
        case .translating: return "Translating"
        case .paused: return "Paused"
        case .done: return "Done"
        case .skipped: return "Skipped"
        case .failed: return "Failed"
        }
    }

    /// "Translating (120 / 412 lines)", "Skipped (already translated)", …
    static func stateText(_ item: BatchQueue.Item) -> String {
        let lines = "\(grouped(item.completedLines)) / \(grouped(item.totalLines)) lines"
        switch item.state {
        case .waiting: return "Waiting"
        case .reading: return "Reading"
        case .translating: return item.totalLines > 0 ? "Translating (\(lines))" : "Translating"
        case .paused: return item.totalLines > 0 && item.completedLines > 0 ? "Paused (\(lines))" : "Paused"
        case .done: return "Done"
        case .skipped: return "Skipped (already translated)"
        case .failed: return "Failed"
        }
    }

    /// "4 of 12 videos · 1 380 / 4 100 lines".
    static func progressLine(_ totals: BatchQueue.Totals) -> String {
        let finished = "\(totals.finished) of \(videos(totals.videos))"
        guard totals.totalLines > 0 else { return finished }
        return "\(finished) · \(grouped(totals.completedLines)) / \(grouped(totals.totalLines)) lines"
    }

    static func stateTitle(_ queue: BatchQueue) -> String {
        switch queue.state {
        case .running: return "Translating"
        case .paused: return "Paused"
        case .finished: return queue.hasFailures ? "Finished with errors" : "Finished"
        }
    }

    /// Why the batch is paused, in one or two sentences.
    static func pauseText(_ pause: BatchQueue.Pause) -> String {
        switch pause.reason {
        case .user:
            return "Cancelled. Finished lines are saved — Resume continues from there."
        case .system:
            return "Paused by iOS while Sable was in the background. It continues when Sable is active again."
        case .hostClosed:
            return "Paused: on-device translation only runs while this sheet is open. Tap Resume to continue."
        case .interrupted:
            return "This batch was interrupted. Finished videos keep their translations — Resume continues with the rest."
        case .modelChanged:
            return "The model was changed in Settings. Resume asks you to confirm the batch with the new model."
        case .account, .service:
            return pause.message ?? "The translation provider needs attention. Resume once it works again."
        }
    }

    /// The library strip: its text, its action word, and whether tapping it resumes the batch.
    static func strip(_ queue: BatchQueue) -> (text: String, action: String, resumes: Bool) {
        let totals = queue.totals
        switch queue.state {
        case .running:
            return ("Translating \(totals.position) of \(totals.videos)", "View", false)
        case .finished:
            if totals.failed > 0 { return ("Batch finished · \(totals.failed) failed", "View", false) }
            if totals.done == 0 { return ("Batch finished · nothing left to translate", "View", false) }
            return ("Batch finished · \(totals.done) translated", "View", false)
        case .paused:
            let left = "\(totals.remaining) left"
            switch queue.pause?.reason {
            case .account?, .service?:
                return ("Batch paused · needs attention · \(left)", "View", false)
            case .hostClosed?:
                return ("Batch paused · on-device translation needs the batch sheet open · \(left)", "Resume", true)
            case .system?:
                return ("Batch paused by iOS · \(left)", "Resume", true)
            case .modelChanged?:
                return ("Batch paused · model changed · \(left)", "View", false)
            case .user?, .interrupted?, nil:
                return ("Batch paused · \(left)", "Resume", true)
            }
        }
    }

    /// "3 videos · 1 240 lines · 34 requests." plus what is left out.
    static func summary(_ confirmation: BatchConfirmation) -> String {
        let lines = confirmation.estimate.cueCount == 1 ? "1 line" : "\(grouped(confirmation.estimate.cueCount)) lines"
        let requests = confirmation.estimate.requestCount == 1 ? "1 request" : "\(grouped(confirmation.estimate.requestCount)) requests"
        var text = "\(videos(confirmation.videos)) · \(lines) · \(requests)."
        if confirmation.skipped > 0 {
            text += confirmation.skipped == 1 ? " 1 video already has an Arabic translation and is skipped."
                : " \(confirmation.skipped) videos already have an Arabic translation and are skipped."
        }
        if confirmation.unreadable > 0 {
            text += confirmation.unreadable == 1 ? " The subtitles of 1 video could not be read; it is left out and listed as failed."
                : " The subtitles of \(confirmation.unreadable) videos could not be read; they are left out and listed as failed."
        }
        return text
    }
}
