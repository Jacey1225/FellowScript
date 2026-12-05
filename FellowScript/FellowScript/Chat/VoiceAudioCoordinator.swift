// VoiceAudioCoordinator.swift -- task 20261128-chat-voice-messages. The one
// place voice messages touch the audio session. It refuses record and playback
// during a Chime or CallKit call, stops read-aloud first, hands the session
// from one owner (recorder or player) to the next, and gives it back with
// notifyOthersOnDeactivation. It never deactivates a session someone else (a
// call, SpeechController) has taken over.

import Foundation
import AVFoundation
import CallKit
import Combine

@MainActor
protocol VoiceAudioOwner: AnyObject {
    /// Stop using the microphone or speaker now (the recorder keeps its take).
    func voiceAudioMustStop()
}

@MainActor
final class VoiceAudioCoordinator: NSObject {
    static let shared = VoiceAudioCoordinator()

    enum Use { case record, play }
    enum Failure: Error { case inCall, session }

    private weak var owner: VoiceAudioOwner?
    private let systemCalls = CXCallObserver()
    private var subscriptions: Set<AnyCancellable> = []

    private override init() {
        super.init()
        systemCalls.setDelegate(self, queue: .main)
        let center = NotificationCenter.default
        center.publisher(for: AVAudioSession.interruptionNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                if raw == AVAudioSession.InterruptionType.began.rawValue { self?.interrupt() }
            }
            .store(in: &subscriptions)
        center.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                // Headphones or a mic went away. Other reasons include our own
                // category changes and are ignored.
                let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                if raw == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue { self?.interrupt() }
            }
            .store(in: &subscriptions)
        // A call or read-aloud takes the session over: stop, don't deactivate.
        CallController.shared.$session
            .sink { [weak self] session in if session != nil { self?.handOver() } }
            .store(in: &subscriptions)
        SpeechController.shared.$activeSource
            .sink { [weak self] source in if source != nil { self?.handOver() } }
            .store(in: &subscriptions)
    }

    var isCallActive: Bool {
        CallController.shared.inCall || systemCalls.calls.contains { !$0.hasEnded }
    }

    func acquire(_ newOwner: VoiceAudioOwner, for use: Use) throws {
        guard !isCallActive else { throw Failure.inCall }
        if let previous = owner, previous !== newOwner {
            owner = nil
            previous.voiceAudioMustStop()
        }
        SpeechController.shared.stop()
        let session = AVAudioSession.sharedInstance()
        do {
            switch use {
            case .record:
                try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
            case .play:
                try session.setCategory(.playback, mode: .spokenAudio)
            }
            try session.setActive(true)
        } catch {
            print("[VoiceAudioCoordinator] audio session failed: \(error.localizedDescription)")
            throw Failure.session
        }
        owner = newOwner
    }

    func release(_ oldOwner: VoiceAudioOwner) {
        guard owner === oldOwner else { return }
        owner = nil
        guard !isCallActive, !SpeechController.shared.isSpeaking else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    private func interrupt() { owner?.voiceAudioMustStop() }

    private func handOver() {
        let current = owner
        owner = nil
        current?.voiceAudioMustStop()
    }
}

extension VoiceAudioCoordinator: CXCallObserverDelegate {
    nonisolated func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        let ended = call.hasEnded
        Task { @MainActor in
            if !ended { VoiceAudioCoordinator.shared.handOver() }
        }
    }
}
