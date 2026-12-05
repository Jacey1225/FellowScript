// VoiceReviewScreen.swift -- task 20261204-voice-design-f. The review half of
// design F: a radial waveform around a flat gold play/pause button, a clock-hand
// sweep while it plays, tap or drag on the ring to scrub by angle, the time
// below, and Discard (outline) and Send (flat gold). It reuses the recorder's
// upload and retry, and the one shared player.

import SwiftUI
import Foundation

/// Two (or one) buttons side by side with Discard : Send at 1 : 1.4.
struct VoiceActionRow: Layout {
    var spacing: CGFloat = 12
    static let ratios: [CGFloat] = [1, 1.4]

    /// Column widths for `count` buttons: one fills the row, two split 1 : 1.4.
    static func widths(total: CGFloat, count: Int, spacing: CGFloat) -> [CGFloat] {
        guard count > 1 else { return [max(0, total)] }
        let usable = max(0, total - spacing * CGFloat(count - 1))
        let weights = Array(ratios.suffix(count))
        let sum = weights.reduce(0, +)
        return weights.map { usable * $0 / sum }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 320
        let columns = Self.widths(total: width, count: subviews.count, spacing: spacing)
        let height = zip(subviews, columns)
            .map { $0.sizeThatFits(ProposedViewSize(width: $1, height: nil)).height }
            .max() ?? 0
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let columns = Self.widths(total: bounds.width, count: subviews.count, spacing: spacing)
        var x = bounds.minX
        for (view, width) in zip(subviews, columns) {
            view.place(at: CGPoint(x: x, y: bounds.minY), anchor: .topLeading,
                       proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width + spacing
        }
    }
}

struct VoiceReviewScreen: View {
    @ObservedObject var recorder: VoiceRecorderModel
    let onSend: () -> Void

    @ObservedObject private var player = VoiceMessagePlayer.shared
    @EnvironmentObject private var appState: AppState
    @GestureState private var dragging = false
    @AccessibilityFocusState private var playFocused: Bool

    private var sending: Bool { recorder.phase == .sending }

    var body: some View {
        if let take = recorder.take {
            content(take)
        }
    }

    private func content(_ take: VoiceRecorderModel.Take) -> some View {
        let key = take.previewKey
        let total = Double(take.durationMs) / 1000
        let status = player.status(key)
        let position = player.positions[key] ?? 0
        let item = VoiceMessagePlayer.Item(key: key, messageId: nil, remoteURL: nil, localURL: take.url, duration: total)
        let bars = FSVoiceWave.valid(take.waveform) ?? FSVoiceWave.fallback(seed: key)

        return VStack(spacing: 0) {
            HStack {
                VoiceCloseButton(label: "Discard recording") { recorder.discard() }
                    .disabled(sending)
                Spacer()
            }
            .padding(.horizontal, 8)

            Spacer(minLength: 12)

            ring(item: item, bars: bars, total: total, position: position, status: status)

            timeLabel(position: position, total: total, status: status)
                .padding(.top, 12)

            notes
                .padding(.top, 10)

            Spacer(minLength: 12)

            actions
                .padding(.horizontal, 20)
                .padding(.bottom, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            // Start focus on Play, never on Send.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { playFocused = true }
        }
    }

    // MARK: Ring

    private func ring(item: VoiceMessagePlayer.Item, bars: [Int], total: Double,
                      position: Double, status: VoiceMessagePlayer.Status) -> some View {
        let size = VoiceFSize.reviewRing
        let center = CGPoint(x: size / 2, y: size / 2)
        return ZStack {
            VoiceRingView(values: bars,
                          progress: FSVoiceWave.progress(position: position, total: total),
                          innerRadius: VoiceFSize.reviewInnerRadius,
                          minLength: VoiceFSize.reviewBarMin,
                          maxLength: VoiceFSize.reviewBarMax,
                          barWidth: VoiceFSize.reviewBarWidth)

            // Scrub zone: the ring plus a generous margin, centre button excluded.
            Color.clear
                .frame(width: size, height: size)
                .contentShape(VoiceAnnulus(inner: VoiceFSize.scrubInner, outer: VoiceFSize.scrubOuter), eoFill: true)
                .highPriorityGesture(
                    DragGesture(minimumDistance: 0)
                        .updating($dragging) { _, state, _ in state = true }
                        .onChanged { value in
                            player.isScrubbing = true
                            let fraction = FSVoiceWave.fraction(for: value.location, center: center)
                            player.seek(item.key, to: fraction * total, total: total)
                        }
                )
                .onChange(of: dragging) { _, now in
                    // Also covers a cancelled gesture, which never reports an end.
                    if !now { player.isScrubbing = false }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Seek")
                .accessibilityValue(VoicePlayUI.seekValue(position: position, total: total))
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment:
                        player.seek(item.key, to: FSVoiceWave.stepped(position: position, by: VoiceFSize.seekStep, total: total), total: total)
                    case .decrement:
                        player.seek(item.key, to: FSVoiceWave.stepped(position: position, by: -VoiceFSize.seekStep, total: total), total: total)
                    @unknown default: break
                    }
                }

            Button {
                player.toggle(item, userId: appState.currentUser?.user_id ?? "", service: appState.service)
            } label: {
                ZStack {
                    Circle().fill(Color.voiceGold)
                    if status == .loading {
                        ProgressView().tint(Theme.ink)
                    } else {
                        Image(systemName: VoicePlayUI.icon(status))
                            .font(.system(size: 26, weight: .bold))
                            .foregroundColor(Theme.ink)
                    }
                }
                .frame(width: VoiceFSize.reviewPlay, height: VoiceFSize.reviewPlay)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(VoicePlayUI.label(status, total: total))
            .accessibilityFocused($playFocused)
        }
        .frame(width: size, height: size)
    }

    private func timeLabel(position: Double, total: Double, status: VoiceMessagePlayer.Status) -> some View {
        let started = status != .idle || position > 0
        return Text(VoicePlayUI.timeText(position: position, total: total, status: status))
            .font(Font.interScaled(started ? 22 : 34, relativeTo: .largeTitle))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .foregroundColor(Theme.parchment)
            .accessibilityHidden(true)   // the Seek element speaks the position
    }

    // MARK: Notes and errors

    @ViewBuilder
    private var notes: some View {
        VStack(spacing: 4) {
            if let note = recorder.note { line(note, color: Theme.parchment.opacity(0.8)) }
            if sending { line("Sending", color: Theme.parchment.opacity(0.8)) }
            if let error = recorder.errorText { line(error, color: Theme.error) }
        }
        .frame(maxWidth: 280)
    }

    private func line(_ text: String, color: Color) -> some View {
        Text(text)
            .font(Font.interScaled(13, relativeTo: .footnote))
            .foregroundColor(color)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Actions

    private var actions: some View {
        VoiceActionRow() {
            discardButton
            if recorder.canRetry { sendButton }
        }
    }

    private var discardButton: some View {
        Button { recorder.discard() } label: {
            Text("Discard")
                .font(Font.interScaled(16, weight: .semibold, relativeTo: .body))
                .foregroundColor(Theme.parchment)
                .frame(maxWidth: .infinity, minHeight: VoiceFSize.buttonHeight, maxHeight: .infinity)
                .overlay(Capsule().stroke(Theme.parchment.opacity(0.35), lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(sending)
        .opacity(sending ? 0.4 : 1)
        .accessibilityLabel("Discard recording")
    }

    private var retrying: Bool { recorder.phase == .failed }

    private var sendButton: some View {
        Button(action: onSend) {
            HStack(spacing: 8) {
                if sending {
                    ProgressView().tint(Theme.ink)
                } else if retrying {
                    Image(systemName: "arrow.clockwise").font(.system(size: 15, weight: .bold))
                }
                Text(sending ? "Sending" : (retrying ? "Retry" : "Send"))
                    .font(Font.interScaled(16, weight: .bold, relativeTo: .body))
            }
            .foregroundColor(Theme.ink)
            .frame(maxWidth: .infinity, minHeight: VoiceFSize.buttonHeight, maxHeight: .infinity)
            .background(Capsule().fill(Color.voiceGold))   // flat: no gradient, shadow or glow
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(sending)
        .accessibilityLabel(sending ? "Sending voice message" : (retrying ? "Retry sending voice message" : "Send voice message"))
    }
}
