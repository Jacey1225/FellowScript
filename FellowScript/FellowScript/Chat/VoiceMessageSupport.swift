// VoiceMessageSupport.swift -- task 20261128-chat-voice-messages.
// Pure rules, copy and file locations for voice messages (chat attachment kind
// "voice"). Mirrors api/backend/interactions/voice_messages.py and the web
// client's lib/voice.js; the limits here are advisory, the server enforces them.

import Foundation

nonisolated enum FSVoice {
    /// FSAttachmentKind.voice's wire value, usable off the main actor.
    static let kind = "voice"
    static let featureFlag = "voice_messages"
    static let label = "Voice message"
    /// The server stores exactly this as `text` (for clients that predate the
    /// kind). It is set on the optimistic bubble too and is never rendered.
    static let fallbackText = "Voice message (update FellowScript to play it)"
    static let contentType = "audio/mp4"
    static let minDurationMs = 1000
    static let maxDurationMs = 300_000
    static let warningMs = 30_000
    static let maxBytes = 10 * 1024 * 1024
    static let bitRate = 64_000
    static let sampleRate = 44_100.0

    nonisolated enum Copy {
        static let denied = "Microphone access is off. Turn it on in Settings to record voice messages."
        static let micFailed = "Couldn't start the microphone. Close other apps using it and try again."
        static let inCallRecord = "You can't record during a call."
        static let inCallPlay = "You can't play voice messages during a call."
        static let tooShort = "That recording was too short."
        static let reachedLimit = "Reached the 5 minute limit."
        static let interrupted = "Recording stopped. You can send or discard it."
        static let notSent = "Voice message not sent."
        static let errorNetwork = "Couldn't send. Check your connection and try again."
        static let errorRate = "Too many uploads. Wait a moment, then try again."
        static let errorUnavailable = "Voice messages aren't available right now."
        static let errorTooLarge = "That recording is too large to send."
        static let playFailed = "Couldn't play. Tap to retry."
        static let playOffline = "You're offline. Tap to retry."
        static let removed = "Voice message removed"
    }

    /// The failed-state line for an upload-url or storage failure.
    @MainActor static func uploadErrorCopy(for error: Error) -> String {
        switch error as? AppError {
        case .rateLimited?:
            return Copy.errorRate
        case .networkError(let message)? where message.localizedCaseInsensitiveContains("not available"):
            return Copy.errorUnavailable
        default:
            return Copy.errorNetwork
        }
    }

    /// Whole milliseconds of a finished take, clamped to the maximum; nil when
    /// it is too short to send.
    static func takeDurationMs(seconds: Double) -> Int? {
        guard seconds.isFinite else { return nil }
        let ms = min(Int((seconds * 1000).rounded()), maxDurationMs)
        return ms >= minDurationMs ? ms : nil
    }

    /// The chat's onDisappear closes the socket. While the recorder cover is up
    /// the chat is still on screen underneath, and a Send needs the socket, so
    /// it stays open. A chat that really leaves has no cover (it is dismissed
    /// with it), so the socket is closed as before.
    static func shouldDisconnectOnDisappear(recorderActive: Bool) -> Bool { !recorderActive }

    /// Total seconds from stored meta, or nil when missing or unusable.
    static func seconds(fromMs ms: Int?) -> Double? {
        guard let ms, ms > 0 else { return nil }
        return Double(ms) / 1000
    }

    static func clock(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "--:--" }
        let s = Int(seconds)
        return "\(s / 60):" + String(format: "%02d", s % 60)
    }

    static func spokenDuration(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.isFinite ? seconds : 0))
        func unit(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
        let m = s / 60, rest = s % 60
        if m == 0 { return unit(rest, "second") }
        return rest == 0 ? unit(m, "minute") : "\(unit(m, "minute")) \(unit(rest, "second"))"
    }

    static func accessibilityLabel(sender: String, durationMs: Int?) -> String {
        guard let total = seconds(fromMs: durationMs) else { return "\(sender): voice message" }
        return "\(sender): voice message, \(spokenDuration(total))"
    }

    /// Contact-row preview of a last message: never the old-client fallback line.
    static func contactPreview(text: String?, attachmentKind: String?) -> String {
        attachmentKind == kind ? label : (text ?? "")
    }
}

/// Local audio: finished takes (until sent or discarded) and downloaded
/// playback copies. Both are removed on sign-out.
enum VoiceFiles {
    static var recordingsDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("voice-recordings", isDirectory: true)
    }

    static var cacheDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("voice-messages", isDirectory: true)
    }

    static func newRecordingURL() throws -> URL {
        try FileManager.default.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
        return recordingsDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
    }

    /// nil for an id that is not safe to use as a file name.
    static func cacheURL(messageId: String) -> URL? {
        guard !messageId.isEmpty,
              messageId.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return nil }
        return cacheDirectory.appendingPathComponent("\(messageId).m4a")
    }

    static func remove(_ url: URL?) {
        guard let url else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Takes whose app was killed before Send or Discard never reach `remove`.
    /// Deletes recordings older than `age` seconds (a take being recorded or
    /// waiting to send is minutes old, never a day). Returns the number removed.
    @discardableResult
    static func sweepStaleRecordings(in directory: URL = recordingsDirectory,
                                     olderThan age: TimeInterval = 24 * 3600,
                                     now: Date = Date()) -> Int {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory,
                                                       includingPropertiesForKeys: [.contentModificationDateKey],
                                                       options: [.skipsHiddenFiles]) else { return 0 }
        var removed = 0
        for file in files where file.pathExtension == "m4a" {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? now
            if now.timeIntervalSince(modified) > age, (try? fm.removeItem(at: file)) != nil { removed += 1 }
        }
        return removed
    }

    static func clearAll() {
        remove(recordingsDirectory)
        remove(cacheDirectory)
    }
}
