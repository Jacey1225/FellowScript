// VoiceRecorderModel.swift -- task 20261128-chat-voice-messages. The composer's
// voice recorder: permission, recording (AAC mono .m4a), preview, upload and
// hand-off to the ordinary send path.
//
// idle -> requesting -> recording -> preview -> sending -> idle
//                                            \-> failed (retry or discard)
//
// Permission is asked only on the first tap; nothing is uploaded before Send;
// leaving the conversation discards. `session` is bumped on every discard so a
// late permission answer or upload result is ignored.

import Foundation
import AVFoundation
import Combine
import UIKit

/// The smoothed input level (0...1) that drives the recorder rings. Kept out of
/// the recorder model so only the rings redraw about 30 times a second.
@MainActor
final class VoiceLevelMeter: ObservableObject {
    @Published private(set) var level: Double = 0
    private var smoother = VoiceLevelSmoother()

    func feed(_ target: Double, dt: Double) { level = smoother.next(target, dt: dt) }
    func reset() { smoother.reset(); level = 0 }
    nonisolated deinit {}
}

@MainActor
final class VoiceRecorderModel: ObservableObject {
    enum Phase: Equatable { case idle, requesting, recording, preview, sending, failed }

    struct Take {
        let url: URL
        let durationMs: Int
        let byteCount: Int
        var objectKey: String? = nil
        /// 48 peaks (0...255) for the radial ring, nil when unavailable.
        var waveform: [Int]? = nil
        var previewKey: String { "voice-take-\(url.deletingPathExtension().lastPathComponent)" }
    }

    struct Notice: Equatable {
        let text: String
        var offersSettings = false
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var elapsed: Double = 0
    @Published private(set) var take: Take? = nil
    @Published private(set) var note: String? = nil
    @Published private(set) var errorText: String? = nil
    @Published private(set) var notice: Notice? = nil

    let meter = VoiceLevelMeter()

    var isActive: Bool { phase != .idle }
    var canRetry: Bool { errorText != FSVoice.Copy.errorTooLarge }

    private var recorder: AVAudioRecorder?
    private var recordingURL: URL?
    private var session = 0
    private var tickTask: Task<Void, Never>?
    private var meterTask: Task<Void, Never>?
    private var peakSamples: [Double] = []
    private var subscriptions: Set<AnyCancellable> = []

    private var maxSeconds: Double { Double(FSVoice.maxDurationMs) / 1000 }

    init() {
        // The app has the audio background mode, so recording would carry on:
        // stop it explicitly and keep the take.
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.stop(note: FSVoice.Copy.interrupted) }
            .store(in: &subscriptions)
    }

    // Same back-deployment deinit workaround as StagedAttachment.
    nonisolated deinit {}

    func clearNotice() {
        if notice != nil { notice = nil }
    }

    func start() {
        guard phase == .idle else { return }
        notice = nil
        VoiceMessagePlayer.shared.blockedNotice = nil
        VoiceMessagePlayer.shared.pause()
        VoiceFiles.sweepStaleRecordings()
        guard !VoiceAudioCoordinator.shared.isCallActive else {
            show(Notice(text: FSVoice.Copy.inCallRecord))
            return
        }
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            beginRecording()
        case .denied:
            show(Notice(text: FSVoice.Copy.denied, offersSettings: true))
        default:
            phase = .requesting
            session += 1
            let asked = session
            Task { [weak self] in
                let granted = await AVAudioApplication.requestRecordPermission()
                // Cancelled, or the conversation was left, while asking.
                guard let self, self.session == asked, self.phase == .requesting else { return }
                self.phase = .idle
                if !granted {
                    self.show(Notice(text: FSVoice.Copy.denied, offersSettings: true))
                } else if UIApplication.shared.applicationState != .background {
                    self.beginRecording()
                }
            }
        }
    }

    private func beginRecording() {
        do {
            try VoiceAudioCoordinator.shared.acquire(self, for: .record)
            let url = try VoiceFiles.newRecordingURL()
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: FSVoice.sampleRate,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: FSVoice.bitRate,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            ]
            let r = try AVAudioRecorder(url: url, settings: settings)
            r.isMeteringEnabled = true
            recordingURL = url
            guard r.record(forDuration: maxSeconds) else { throw VoiceAudioCoordinator.Failure.session }
            recorder = r
        } catch {
            VoiceFiles.remove(recordingURL)
            recordingURL = nil
            VoiceAudioCoordinator.shared.release(self)
            phase = .idle
            let inCall = (error as? VoiceAudioCoordinator.Failure) == .inCall
            show(Notice(text: inCall ? FSVoice.Copy.inCallRecord : FSVoice.Copy.micFailed))
            return
        }
        session += 1
        elapsed = 0
        note = nil
        errorText = nil
        phase = .recording
        UIAccessibility.post(notification: .announcement, argument: "Recording started")
        startTicking()
        startMetering()
    }

    /// About 30 Hz level for the rings, and a peak sample about every 100 ms for
    /// the take's waveform. Metering never gates recording: if it yields
    /// nothing the rings just stay in their calm resting state.
    private func startMetering() {
        meterTask?.cancel()
        peakSamples = []
        meter.reset()
        meterTask = Task { [weak self] in
            var frame = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 33_000_000)
                guard !Task.isCancelled, let self, self.phase == .recording, let r = self.recorder else { return }
                r.updateMeters()
                self.meter.feed(FSVoiceWave.level(fromPower: r.averagePower(forChannel: 0)), dt: 0.033)
                frame += 1
                if frame % 3 == 0, self.peakSamples.count < 3_300 {
                    self.peakSamples.append(FSVoiceWave.level(fromPower: r.peakPower(forChannel: 0)))
                }
            }
        }
    }

    private func stopMetering() {
        meterTask?.cancel()
        meterTask = nil
        meter.reset()
    }

    private func startTicking() {
        tickTask?.cancel()
        tickTask = Task { [weak self] in
            var warned = false
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled, let self, self.phase == .recording, let r = self.recorder else { return }
                guard r.isRecording else {
                    // The recorder stopped itself: the limit, or the system.
                    let atLimit = self.elapsed >= self.maxSeconds - 1
                    self.stop(note: atLimit ? FSVoice.Copy.reachedLimit : FSVoice.Copy.interrupted)
                    return
                }
                self.elapsed = r.currentTime
                if !warned, self.elapsed >= self.maxSeconds - Double(FSVoice.warningMs) / 1000 {
                    warned = true
                    UIAccessibility.post(notification: .announcement, argument: "30 seconds left")
                }
            }
        }
    }

    /// Stop and keep the take. `note` explains an automatic stop.
    func stop(note stopNote: String? = nil) {
        guard phase == .recording, let r = recorder, let url = recordingURL else { return }
        tickTask?.cancel()
        stopMetering()
        // currentTime reads 0 once the recorder has stopped.
        let measured = max(r.currentTime, elapsed)
        r.stop()
        recorder = nil
        recordingURL = nil
        VoiceAudioCoordinator.shared.release(self)
        let fileSeconds = (try? AVAudioPlayer(contentsOf: url))?.duration
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard bytes > 0, let ms = FSVoice.takeDurationMs(seconds: fileSeconds ?? measured) else {
            VoiceFiles.remove(url)
            phase = .idle
            show(Notice(text: FSVoice.Copy.tooShort))
            return
        }
        take = Take(url: url, durationMs: ms, byteCount: bytes, waveform: FSVoiceWave.bins(from: peakSamples))
        peakSamples = []
        elapsed = Double(ms) / 1000
        note = stopNote
        if bytes > FSVoice.maxBytes {
            errorText = FSVoice.Copy.errorTooLarge
            phase = .failed
        } else {
            phase = .preview
        }
        UIAccessibility.post(notification: .announcement,
                             argument: "Recording stopped, \(FSVoice.spokenDuration(elapsed))")
    }

    /// Cancel / discard from any state. Nothing already uploaded is sent.
    func discard() {
        session += 1
        tickTask?.cancel()
        stopMetering()
        peakSamples = []
        recorder?.stop()
        recorder = nil
        VoiceFiles.remove(recordingURL)
        recordingURL = nil
        VoiceAudioCoordinator.shared.release(self)
        if let take {
            VoiceMessagePlayer.shared.forget(take.previewKey)
            VoiceFiles.remove(take.url)
        }
        take = nil
        note = nil
        errorText = nil
        notice = nil
        elapsed = 0
        phase = .idle
    }

    /// Leaving the conversation. True when a send was still uploading.
    @discardableResult
    func leave() -> Bool {
        let wasSending = phase == .sending
        discard()
        return wasSending
    }

    /// Upload (once), then hand to the normal send path. Also the retry.
    /// `deliver` returns false when the message cannot be sent right now.
    func send(userId: String, service: DataServiceProtocol,
              deliver: @escaping @MainActor (StagedAttachment) -> Bool) {
        guard let current = take, phase == .preview || phase == .failed, canRetry else { return }
        let sending = session
        phase = .sending
        note = nil
        errorText = nil
        Task { [weak self] in
            var objectKey = current.objectKey
            do {
                if objectKey == nil {
                    let data = try Data(contentsOf: current.url)
                    let info = try await service.requestAttachmentUploadURL(
                        userId: userId, attachmentKind: FSAttachmentKind.voice.rawValue,
                        contentType: FSVoice.contentType, sizeBytes: data.count)
                    guard self?.session == sending else { return }
                    try await service.uploadAttachment(fileData: data, contentType: FSVoice.contentType, uploadInfo: info)
                    objectKey = info.object_key
                }
            } catch {
                guard let self, self.session == sending else { return }
                self.fail(FSVoice.uploadErrorCopy(for: error))
                return
            }
            guard let self, self.session == sending, let key = objectKey else { return }
            self.take?.objectKey = key
            let attachment = StagedAttachment(kind: .voice, contentType: FSVoice.contentType,
                                              durationMs: current.durationMs, audioURL: current.url,
                                              waveform: current.waveform)
            attachment.uploadState = .uploaded(objectKey: key)
            VoiceMessagePlayer.shared.forget(current.previewKey)
            guard deliver(attachment) else {
                self.fail(FSVoice.Copy.errorNetwork)
                return
            }
            // The pending bubble now owns the local audio.
            self.session += 1
            self.take = nil
            self.elapsed = 0
            self.phase = .idle
        }
    }

    private func fail(_ message: String) {
        errorText = message
        phase = .failed
        UIAccessibility.post(notification: .announcement, argument: message)
    }

    private func show(_ newNotice: Notice) {
        notice = newNotice
        UIAccessibility.post(notification: .announcement, argument: newNotice.text)
    }
}

extension VoiceRecorderModel: VoiceAudioOwner {
    func voiceAudioMustStop() { stop(note: FSVoice.Copy.interrupted) }
}
