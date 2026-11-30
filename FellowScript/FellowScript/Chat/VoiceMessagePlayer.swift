// VoiceMessagePlayer.swift -- task 20261128-chat-voice-messages. The one voice
// player, shared by message bubbles and the recorder preview, so only one
// message plays at a time and LazyVStack recycling never resets it. Playback
// downloads to a temporary cache and plays the local file; an expired URL is
// refreshed once, and the server's 404 shows the message as removed.

import Foundation
import AVFoundation
import Combine
import UIKit

@MainActor
final class VoiceMessagePlayer: NSObject, ObservableObject {
    static let shared = VoiceMessagePlayer()

    enum Status: Equatable {
        case idle, loading, playing, paused, removed
        case failed(String)
    }

    struct Item {
        /// Stable per bubble: the message id, or the preview take's own key.
        let key: String
        /// nil for a take or bubble the server has no id for yet.
        let messageId: String?
        let remoteURL: URL?
        let localURL: URL?
        let duration: Double?
    }

    @Published private(set) var statuses: [String: Status] = [:]
    @Published private(set) var positions: [String: Double] = [:]
    /// Durations measured from the file, only for messages without stored meta.
    @Published private(set) var measuredDurations: [String: Double] = [:]
    /// Shown above the composer ("You can't play voice messages during a call.").
    @Published var blockedNotice: String? = nil
    /// Set while a scrubber is dragged, so swipe-to-reply stays out of the way.
    var isScrubbing = false

    private var player: AVAudioPlayer?
    private(set) var currentKey: String?
    private var loadTask: Task<Void, Never>?
    private var tickTask: Task<Void, Never>?
    private var subscriptions: Set<AnyCancellable> = []

    private enum LoadFailure: Error { case removed, failed }

    private override init() {
        super.init()
        // The app has the audio background mode: stop explicitly.
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.pause() }
            .store(in: &subscriptions)
    }

    func status(_ key: String) -> Status { statuses[key] ?? .idle }

    func toggle(_ item: Item, userId: String, service: DataServiceProtocol) {
        if currentKey == item.key, status(item.key) == .playing || status(item.key) == .loading {
            pause()
        } else {
            play(item, userId: userId, service: service)
        }
    }

    private func play(_ item: Item, userId: String, service: DataServiceProtocol) {
        pause()
        blockedNotice = nil
        do {
            // Taking the session stops a recording in progress (it keeps its take).
            try VoiceAudioCoordinator.shared.acquire(self, for: .play)
        } catch VoiceAudioCoordinator.Failure.inCall {
            blockedNotice = FSVoice.Copy.inCallPlay
            UIAccessibility.post(notification: .announcement, argument: FSVoice.Copy.inCallPlay)
            return
        } catch {
            fail(item.key, FSVoice.Copy.playFailed)
            return
        }
        currentKey = item.key
        statuses[item.key] = .loading
        loadTask = Task { [weak self] in
            do {
                let file = try await Self.resolveFile(item, userId: userId, service: service)
                guard !Task.isCancelled, let self, self.currentKey == item.key else { return }
                self.start(file, item: item)
            } catch LoadFailure.removed {
                guard !Task.isCancelled, let self, self.currentKey == item.key else { return }
                self.statuses[item.key] = .removed
                self.currentKey = nil
                VoiceAudioCoordinator.shared.release(self)
            } catch {
                guard !Task.isCancelled, let self, self.currentKey == item.key else { return }
                let offline = (error as? URLError)?.code == .notConnectedToInternet
                self.fail(item.key, offline ? FSVoice.Copy.playOffline : FSVoice.Copy.playFailed)
            }
        }
    }

    private func start(_ file: URL, item: Item) {
        do {
            let p = try AVAudioPlayer(contentsOf: file)
            p.delegate = self
            if item.duration == nil { measuredDurations[item.key] = p.duration }
            let resume = positions[item.key] ?? 0
            if resume > 0, resume < p.duration { p.currentTime = resume }
            guard p.play() else { throw LoadFailure.failed }
            player = p
            statuses[item.key] = .playing
            startTicking(item.key)
        } catch {
            // A bad cached copy is dropped so the retry downloads it again.
            if file != item.localURL { VoiceFiles.remove(file) }
            fail(item.key, FSVoice.Copy.playFailed)
        }
    }

    private static func resolveFile(_ item: Item, userId: String, service: DataServiceProtocol) async throws -> URL {
        if let local = item.localURL, FileManager.default.fileExists(atPath: local.path) { return local }
        let cached = VoiceFiles.cacheURL(messageId: item.messageId ?? item.key)
        if let cached, FileManager.default.fileExists(atPath: cached.path) { return cached }
        guard let destination = cached else { throw LoadFailure.failed }
        if let remote = item.remoteURL {
            do {
                return try await download(remote, to: destination)
            } catch let error as URLError where error.code == .notConnectedToInternet {
                throw error
            } catch {
                if item.messageId == nil { throw error }
                // Most likely an expired signed URL: refresh once below.
            }
        }
        guard let messageId = item.messageId else { throw LoadFailure.failed }
        switch try await service.fetchVoiceURL(userId: userId, messageId: messageId) {
        case .removed: throw LoadFailure.removed
        case .url(let fresh): return try await download(fresh, to: destination)
        }
    }

    private static func download(_ url: URL, to destination: URL) async throws -> URL {
        let (data, response) = try await URLSession.shared.data(from: url)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              !data.isEmpty, data.count <= FSVoice.maxBytes else { throw LoadFailure.failed }
        try FileManager.default.createDirectory(at: VoiceFiles.cacheDirectory, withIntermediateDirectories: true)
        try data.write(to: destination, options: .atomic)
        return destination
    }

    private func startTicking(_ key: String) {
        tickTask?.cancel()
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled, let self, self.currentKey == key, let p = self.player else { return }
                if p.isPlaying, !self.isScrubbing { self.positions[key] = p.currentTime }
            }
        }
    }

    private func fail(_ key: String, _ message: String) {
        statuses[key] = .failed(message)
        currentKey = nil
        player = nil
        tickTask?.cancel()
        VoiceAudioCoordinator.shared.release(self)
        UIAccessibility.post(notification: .announcement, argument: message)
    }

    /// Pauses whatever is playing or loading, keeping its position.
    func pause() {
        loadTask?.cancel()
        tickTask?.cancel()
        if let key = currentKey {
            if let p = player {
                positions[key] = p.currentTime
                p.stop()
            }
            if status(key) == .playing || status(key) == .loading { statuses[key] = .paused }
        }
        player = nil
        currentKey = nil
        VoiceAudioCoordinator.shared.release(self)
    }

    func seek(_ key: String, to seconds: Double, total: Double) {
        let next = max(0, min(total, seconds))
        positions[key] = next
        if currentKey == key { player?.currentTime = next }
    }

    fileprivate func finished(_ id: ObjectIdentifier) {
        guard let p = player, ObjectIdentifier(p) == id, let key = currentKey else { return }
        tickTask?.cancel()
        positions[key] = 0
        statuses[key] = .idle
        player = nil
        currentKey = nil
        VoiceAudioCoordinator.shared.release(self)
    }

    /// An ack replaced a bubble's local id with the server id.
    func rekey(from old: String, to new: String) {
        guard old != new else { return }
        // Playback in flight under the old id is paused rather than orphaned.
        if currentKey == old { pause() }
        if let s = statuses.removeValue(forKey: old) { statuses[new] = s }
        if let p = positions.removeValue(forKey: old) { positions[new] = p }
    }

    /// A message (or preview take) is gone: stop it and drop its cached audio.
    func forget(_ key: String) {
        if currentKey == key { pause() }
        statuses.removeValue(forKey: key)
        positions.removeValue(forKey: key)
        measuredDurations.removeValue(forKey: key)
        VoiceFiles.remove(VoiceFiles.cacheURL(messageId: key))
    }

    /// Sign-out.
    func reset() {
        pause()
        statuses = [:]
        positions = [:]
        measuredDurations = [:]
        blockedNotice = nil
        VoiceFiles.clearAll()
    }
}

extension VoiceMessagePlayer: VoiceAudioOwner {
    func voiceAudioMustStop() { pause() }
}

extension VoiceMessagePlayer: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let id = ObjectIdentifier(player)
        Task { @MainActor in VoiceMessagePlayer.shared.finished(id) }
    }
}
