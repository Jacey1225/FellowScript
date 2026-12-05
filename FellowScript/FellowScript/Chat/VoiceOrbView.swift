// VoiceOrbView.swift -- task 20261204-voice-design-f. The sent voice bubble as
// a round orb: a flat gold play/pause button inside 48 radial bars that fill
// gold like a clock hand as the message plays, with the duration below. No
// bubble, pill, fill or glow. Tap toggles play and pause; scrubbing is
// review-only, so the orb never fights the long-press menu, swipe-to-reply or
// scrolling. VoiceOver gets an adjustable "Seek" element (5 seconds a step).

import SwiftUI

/// Whether the message has reached the server. Set by the message row.
enum VoiceSendState: Equatable {
    case sent, pending, failed
}

private struct VoiceSendStateKey: EnvironmentKey {
    static let defaultValue: VoiceSendState = .sent
}

extension EnvironmentValues {
    var fsVoiceSendState: VoiceSendState {
        get { self[VoiceSendStateKey.self] }
        set { self[VoiceSendStateKey.self] = newValue }
    }
}

/// Glyph and label rules shared by the orb and the review screen's play button.
enum VoicePlayUI {
    static func icon(_ status: VoiceMessagePlayer.Status) -> String {
        switch status {
        case .playing: return "pause.fill"
        case .failed:  return "arrow.clockwise"
        default:       return "play.fill"
        }
    }

    static func label(_ status: VoiceMessagePlayer.Status, total: Double?) -> String {
        switch status {
        case .loading: return "Loading voice message"
        case .playing: return "Pause voice message"
        case .failed:  return "Retry voice message"
        default:
            guard let total else { return "Play voice message" }
            return "Play voice message, \(FSVoice.spokenDuration(total))"
        }
    }

    /// "0:14" at rest, "0:05 / 0:14" once started.
    static func timeText(position: Double, total: Double?, status: VoiceMessagePlayer.Status) -> String {
        let started = status != .idle || position > 0
        guard started, total != nil else { return FSVoice.clock(total) }
        return "\(FSVoice.clock(position)) / \(FSVoice.clock(total))"
    }

    static func seekValue(position: Double, total: Double?) -> String {
        guard let total else { return "Duration unknown" }
        return "\(FSVoice.spokenDuration(position)) of \(FSVoice.spokenDuration(total))"
    }
}

struct VoiceOrbView: View {
    let item: VoiceMessagePlayer.Item
    /// The wire waveform when valid; nil draws the seeded fallback ring.
    let waveform: [Int]?

    @ObservedObject private var player = VoiceMessagePlayer.shared
    @EnvironmentObject private var appState: AppState
    @Environment(\.fsVoiceRowActions) private var rowActions
    @Environment(\.fsVoiceSendState) private var sendState
    @ScaledMetric(relativeTo: .body) private var textScale: CGFloat = 1

    private var status: VoiceMessagePlayer.Status { player.status(item.key) }
    private var total: Double? { item.duration ?? player.measuredDurations[item.key] }
    private var position: Double { player.positions[item.key] ?? 0 }
    /// Ring geometry stays put; only the orb grows, to 1.3x at most.
    private var scale: CGFloat { min(max(textScale, 1), VoiceFSize.orbMaxScale) }
    private var bars: [Int] { waveform ?? FSVoiceWave.fallback(seed: item.messageId ?? item.key) }

    var body: some View {
        if status == .removed {
            removed
        } else {
            VStack(spacing: 4) {
                orb
                caption
            }
            .frame(minWidth: 96)
        }
    }

    // MARK: Orb

    private var orb: some View {
        let size = VoiceFSize.orb * scale
        return ZStack {
            Circle().stroke(Theme.parchment.opacity(0.12), lineWidth: 1)
            VoiceRingView(values: bars,
                          progress: FSVoiceWave.progress(position: position, total: total),
                          innerRadius: VoiceFSize.orbInnerRadius * scale,
                          minLength: VoiceFSize.orbBarMin * scale,
                          maxLength: VoiceFSize.orbBarMax * scale,
                          barWidth: VoiceFSize.orbBarWidth * scale)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Seek")
                .accessibilityValue(VoicePlayUI.seekValue(position: position, total: total))
                .accessibilityAdjustableAction { direction in
                    guard let total else { return }
                    switch direction {
                    case .increment: player.seek(item.key, to: FSVoiceWave.stepped(position: position, by: VoiceFSize.seekStep, total: total), total: total)
                    case .decrement: player.seek(item.key, to: FSVoiceWave.stepped(position: position, by: -VoiceFSize.seekStep, total: total), total: total)
                    @unknown default: break
                    }
                }
            playButton(size: size)
        }
        .frame(width: size, height: size)
    }

    /// The whole orb is the tap target (76pt or more).
    private func playButton(size: CGFloat) -> some View {
        Button {
            player.toggle(item, userId: appState.currentUser?.user_id ?? "", service: appState.service)
        } label: {
            ZStack {
                Color.clear
                Circle().fill(Color.voiceGold).frame(width: VoiceFSize.orbPlay * scale, height: VoiceFSize.orbPlay * scale)
                if status == .loading {
                    ProgressView().tint(Theme.ink)
                } else {
                    Image(systemName: VoicePlayUI.icon(status))
                        .font(.system(size: 14 * scale, weight: .bold))
                        .foregroundColor(Theme.ink)
                }
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(VoicePlayUI.label(status, total: total))
        .accessibilityActions {
            ForEach(rowActions) { action in
                Button(action.kind.title, action: action.perform)
            }
        }
    }

    // MARK: Caption

    private var caption: some View {
        VStack(spacing: 2) {
            timeLine
            if case .failed(let message) = status {
                Text(message)
                    .font(Font.interScaled(Theme.fontXS, relativeTo: .caption))
                    .foregroundColor(Theme.error)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var timeLine: some View {
        let base = VoicePlayUI.timeText(position: position, total: total, status: status)
        let font = Font.interScaled(Theme.fontXS, relativeTo: .caption)
        return Group {
            switch sendState {
            case .sent:
                Text(base).monospacedDigit().foregroundColor(Theme.parchment.opacity(0.7))
            case .pending:
                Text("\(base) \u{00B7} Sending").monospacedDigit().foregroundColor(Theme.parchment.opacity(0.7))
            case .failed:
                Text(base).monospacedDigit().foregroundColor(Theme.parchment.opacity(0.7))
                    + Text(" \u{00B7} Not sent").foregroundColor(Theme.error)
            }
        }
        .font(font)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Removed

    private var removed: some View {
        VStack(spacing: 4) {
            ZStack {
                Circle().stroke(Theme.parchment.opacity(0.12), lineWidth: 1)
                Image(systemName: "mic.slash")
                    .font(.system(size: 18 * scale))
                    .foregroundColor(Theme.textSecondary)
                    .accessibilityHidden(true)
            }
            .frame(width: VoiceFSize.orb * scale, height: VoiceFSize.orb * scale)
            Text(FSVoice.Copy.removed)
                .italic()
                .font(Font.interScaled(Theme.fontXS, relativeTo: .caption))
                .foregroundColor(Theme.textSecondary)
        }
        .frame(minWidth: 96)
        .accessibilityElement(children: .combine)
    }
}
