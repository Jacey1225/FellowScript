// VoiceRecorderScreen.swift -- task 20261204-voice-design-f. Design F
// "Stillness": the full-screen cover that replaces the composer while a voice
// message is recorded and reviewed. This file is the shell and the recording
// half (X, prompt, rings that swell with the voice, one flat gold stop button,
// calm timer, swipe down to discard). The review half is VoiceReviewScreen.
//
// X, swipe-down, the VoiceOver escape gesture and a failed start all end in
// `recorder.discard()`, so nothing is ever uploaded before Send.

import SwiftUI
import Foundation

struct VoiceRecorderScreen: View {
    @ObservedObject var recorder: VoiceRecorderModel
    let onSend: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    var body: some View {
        ZStack {
            Theme.bgPage.ignoresSafeArea()
            switch recorder.phase {
            case .idle:
                EmptyView()
            case .requesting, .recording:
                VoiceRecordingBody(recorder: recorder)
            case .preview, .sending, .failed:
                VoiceReviewScreen(recorder: recorder, onSend: onSend)
            }
        }
        // 200 ms fade and 8 pt rise on entry; none under Reduce Motion.
        .opacity(appeared || reduceMotion ? 1 : 0)
        .offset(y: appeared || reduceMotion ? 0 : 8)
        .onAppear {
            guard !reduceMotion else { appeared = true; return }
            withAnimation(.easeOut(duration: 0.2)) { appeared = true }
        }
        .accessibilityAction(.escape) { if recorder.phase != .sending { recorder.discard() } }
    }
}

/// X: top-left, 44x44. Discards (recording) or discards the take (review).
struct VoiceCloseButton: View {
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 20, weight: .regular))
                .foregroundColor(Theme.parchment.opacity(0.8))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

// MARK: - Recording

private struct VoiceRecordingBody: View {
    @ObservedObject var recorder: VoiceRecorderModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drag: CGFloat = 0
    @AccessibilityFocusState private var stopFocused: Bool

    private var requesting: Bool { recorder.phase == .requesting }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VoiceCloseButton(label: "Close recorder") { recorder.discard() }
                Spacer()
            }
            .padding(.horizontal, 8)

            Text("Say what's on your heart")
                .font(Font.interScaled(15, relativeTo: .subheadline))
                .foregroundColor(Theme.parchment.opacity(0.6))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
                .padding(.top, 4)

            Spacer(minLength: 16)
            ringsAndButton
            Spacer().frame(height: 28)
            timer
            Spacer(minLength: 16)

            Text("Swipe down to discard")
                .font(Font.interScaled(13, relativeTo: .footnote))
                .foregroundColor(Theme.parchment.opacity(0.55))
                .padding(.bottom, 20)
                .accessibilityHidden(true)   // VoiceOver users have the X and the escape gesture
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .offset(y: drag)
        .opacity(1 - Double(min(1, drag / 300)))
        .contentShape(Rectangle())
        .gesture(swipeDown)
        .onAppear {
            // Start focus on Stop (never on a destructive control).
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { stopFocused = true }
        }
    }

    private var ringsAndButton: some View {
        ZStack {
            VoiceRingsView(meter: recorder.meter, active: !requesting)
            if requesting {
                Circle().fill(Color.voiceGold)
                    .frame(width: VoiceFSize.stopButton, height: VoiceFSize.stopButton)
                    .overlay(ProgressView().tint(Theme.ink))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Waiting for microphone access")
            } else {
                Button { recorder.stop() } label: {
                    ZStack {
                        Circle().fill(Color.voiceGold)
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Theme.ink)
                            .frame(width: VoiceFSize.stopGlyph, height: VoiceFSize.stopGlyph)
                    }
                    .frame(width: VoiceFSize.stopButton, height: VoiceFSize.stopButton)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Stop recording")
                .accessibilityFocused($stopFocused)
            }
        }
        .frame(height: VoiceFSize.stopButton * 2.15)
    }

    @ViewBuilder
    private var timer: some View {
        if requesting {
            Text("Waiting for microphone access")
                .font(Font.interScaled(15, relativeTo: .subheadline))
                .foregroundColor(Theme.parchment.opacity(0.8))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
        } else {
            let left = FSVoiceWave.secondsLeft(elapsed: recorder.elapsed)
            VStack(spacing: 2) {
                HStack(spacing: 10) {
                    VoiceRecordingDot()
                    Text(FSVoiceWave.timerText(elapsed: recorder.elapsed))
                        .font(Font.interScaled(34, relativeTo: .largeTitle))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .foregroundColor(left == nil ? Theme.parchment : Color.voiceGold)
                        .accessibilityLabel("Recording, \(FSVoice.spokenDuration(recorder.elapsed))")
                        .accessibilityAddTraits(.updatesFrequently)
                }
                if let left {
                    Text("\(FSVoice.clock(Double(left))) left")
                        .font(Font.interScaled(13, relativeTo: .footnote))
                        .monospacedDigit()
                        .foregroundColor(Color.voiceGold)
                        .accessibilityHidden(true)   // "30 seconds left" is announced once by the model
                }
            }
        }
    }

    /// Vertical drag on the background. Content follows the finger and fades;
    /// below the threshold it springs back (instantly under Reduce Motion).
    private var swipeDown: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                guard value.translation.height > 0,
                      abs(value.translation.height) > abs(value.translation.width) else { return }
                drag = value.translation.height
            }
            .onEnded { value in
                if FSVoiceWave.shouldDiscardSwipe(translation: value.translation.height,
                                                  predictedEnd: value.predictedEndTranslation.height) {
                    recorder.discard()
                } else if reduceMotion {
                    drag = 0
                } else {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { drag = 0 }
                }
            }
    }
}

private struct VoiceRecordingDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dimmed = false

    var body: some View {
        Circle()
            .fill(Theme.error)
            .frame(width: 8, height: 8)
            .opacity(dimmed ? 0.5 : 1)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 1.6).repeatForever(autoreverses: true)) { dimmed = true }
            }
            .accessibilityHidden(true)
    }
}

/// Three concentric 1 pt rings around the stop button. Outer rings swell less,
/// so the motion stays calm. Static under Reduce Motion, and while the
/// microphone is not open yet.
struct VoiceRingsView: View {
    @ObservedObject var meter: VoiceLevelMeter
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var breathe = false

    private let diameters: [CGFloat] = [1.35, 1.75, 2.15].map { $0 * VoiceFSize.stopButton }
    private let opacities: [Double] = [0.18, 0.14, 0.10]

    var body: some View {
        let live = active && !reduceMotion
        let level = live ? meter.level : 0
        ZStack {
            ForEach(0..<3, id: \.self) { i in
                Circle()
                    .stroke(Theme.parchment.opacity(opacities[i] + FSVoiceWave.ringOpacityBoost(level: level)), lineWidth: 1)
                    .frame(width: diameters[i], height: diameters[i])
                    .scaleEffect(FSVoiceWave.ringScale(index: i, level: level))
            }
        }
        .scaleEffect(live && level < 0.05 && breathe ? 1.02 : 1)
        .animation(live ? .easeInOut(duration: 3).repeatForever(autoreverses: true) : nil, value: breathe)
        .onAppear { if live { breathe = true } }
        .accessibilityHidden(true)   // the level is never announced
    }
}
