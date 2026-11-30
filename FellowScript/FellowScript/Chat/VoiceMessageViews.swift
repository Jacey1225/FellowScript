// VoiceMessageViews.swift -- task 20261128-chat-voice-messages. The player
// (bubble and preview share it), the recorder bar that replaces the input row,
// the mic button and the composer notices.

import SwiftUI
import UIKit

// MARK: - Message row actions inside the player

private struct VoiceRowActionsKey: EnvironmentKey {
    static let defaultValue: [MessageRowAction] = []
}

extension EnvironmentValues {
    /// The bubble's menu actions, repeated as VoiceOver actions on the play
    /// button (a voice bubble exposes its children, not one combined element).
    var fsVoiceRowActions: [MessageRowAction] {
        get { self[VoiceRowActionsKey.self] }
        set { self[VoiceRowActionsKey.self] = newValue }
    }
}

extension View {
    /// A voice bubble keeps play and the scrubber individually reachable.
    @ViewBuilder
    func fsBubbleAccessibility(isVoice: Bool, label: String) -> some View {
        if isVoice {
            accessibilityElement(children: .contain).accessibilityLabel(label)
        } else {
            accessibilityLabel(label)
        }
    }
}

// MARK: - Player

struct VoicePlayerView: View {
    let item: VoiceMessagePlayer.Item
    @ObservedObject private var player = VoiceMessagePlayer.shared
    @EnvironmentObject private var appState: AppState
    @Environment(\.fsVoiceRowActions) private var rowActions

    private var status: VoiceMessagePlayer.Status { player.status(item.key) }
    private var total: Double? { item.duration ?? player.measuredDurations[item.key] }
    private var position: Double { player.positions[item.key] ?? 0 }

    var body: some View {
        Group {
            if status == .removed {
                HStack(spacing: 6) {
                    Image(systemName: "mic.slash").accessibilityHidden(true)
                    Text(FSVoice.Copy.removed).italic()
                }
                .font(.inter(Theme.fontSM))
                .foregroundColor(Theme.textSecondary)
                .accessibilityElement(children: .combine)
            } else {
                HStack(alignment: .top, spacing: 6) {
                    playButton
                    VStack(alignment: .leading, spacing: 0) {
                        VoiceScrubber(position: position, total: total) { seconds in
                            if let total { player.seek(item.key, to: seconds, total: total) }
                        }
                        timeLine
                        if case .failed(let message) = status {
                            Text(message)
                                .font(.inter(Theme.fontXS))
                                .foregroundColor(Theme.error)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
        .frame(width: 235, alignment: .leading)
    }

    private var playButton: some View {
        Button {
            player.toggle(item, userId: appState.currentUser?.user_id ?? "", service: appState.service)
        } label: {
            ZStack {
                Circle().fill(Theme.gold).frame(width: 36, height: 36)
                if status == .loading {
                    ProgressView().tint(Theme.ink)
                } else {
                    Image(systemName: iconName)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(Theme.ink)
                }
            }
            .frame(width: 44, height: 44)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(playLabel)
        .accessibilityActions {
            ForEach(rowActions) { action in
                Button(action.kind.title, action: action.perform)
            }
        }
    }

    private var iconName: String {
        switch status {
        case .playing: return "pause.fill"
        case .failed:  return "arrow.clockwise"
        default:       return "play.fill"
        }
    }

    private var playLabel: String {
        switch status {
        case .loading: return "Loading voice message"
        case .playing: return "Pause voice message"
        case .failed:  return "Retry voice message"
        default:
            guard let total else { return "Play voice message" }
            return "Play voice message, \(FSVoice.spokenDuration(total))"
        }
    }

    private var timeLine: some View {
        let started = status != .idle || position > 0
        let time = started && total != nil
            ? "\(FSVoice.clock(position)) / \(FSVoice.clock(total))"
            : FSVoice.clock(total)
        return HStack(alignment: .firstTextBaseline, spacing: 4) {
            Image(systemName: "mic.fill").accessibilityHidden(true)
            Text(time).monospacedDigit().fixedSize(horizontal: false, vertical: true)
        }
        .font(.inter(Theme.fontXS))
        .foregroundColor(Theme.textSecondary)
    }
}

/// 4pt track, 12pt thumb, 32pt hit height. Dragging takes priority over
/// swipe-to-reply; VoiceOver adjusts by 5 seconds.
private struct VoiceScrubber: View {
    let position: Double
    let total: Double?
    let onSeek: (Double) -> Void
    @GestureState private var dragging = false

    private var fraction: Double {
        guard let total, total > 0 else { return 0 }
        return max(0, min(1, position / total))
    }

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width - 12, 1)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.22)).frame(height: 4)
                Capsule().fill(Theme.gold).frame(width: width * fraction + 6, height: 4)
                Circle().fill(Theme.gold).frame(width: 12, height: 12).offset(x: width * fraction)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 8)
                    .updating($dragging) { _, state, _ in state = true }
                    .onChanged { value in
                        guard let total else { return }
                        VoiceMessagePlayer.shared.isScrubbing = true
                        onSeek(Double((value.location.x - 6) / width) * total)
                    }
            )
        }
        .frame(minWidth: 72)
        .frame(height: 32)
        .opacity(total == nil ? 0.6 : 1)
        // Also covers a cancelled gesture, which never reports an end.
        .onChange(of: dragging) { _, now in
            if !now { VoiceMessagePlayer.shared.isScrubbing = false }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Seek")
        .accessibilityValue(total.map { "\(FSVoice.spokenDuration(position)) of \(FSVoice.spokenDuration($0))" }
                            ?? "Duration unknown")
        .accessibilityAdjustableAction { direction in
            guard total != nil else { return }
            switch direction {
            case .increment: onSeek(position + 5)
            case .decrement: onSeek(position - 5)
            @unknown default: break
            }
        }
    }
}

// MARK: - Composer

struct VoiceMicButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "mic.fill")
                .font(.system(size: 36 * 0.4, weight: .semibold))
                .foregroundColor(Theme.gold)
                .frame(width: 36, height: 36)
                .background(Color.white.opacity(0.05))
                .overlay(Circle().stroke(Theme.borderGoldDim, lineWidth: 1))
                .clipShape(Circle())
                .topEdgeHighlight(Circle())
        }
        .buttonStyle(.plain)
        .frame(width: 44, height: 44)
        .contentShape(Circle())
        .accessibilityLabel("Record voice message")
    }
}

/// Idle notices above the input row (recorder, or playback refused in a call).
struct VoiceComposerNotices: View {
    @ObservedObject var recorder: VoiceRecorderModel
    @ObservedObject private var player = VoiceMessagePlayer.shared
    @Environment(\.openURL) private var openURL

    var body: some View {
        if let notice = recorder.notice {
            row(notice.text, offersSettings: notice.offersSettings) { recorder.clearNotice() }
        }
        if let text = player.blockedNotice {
            row(text, offersSettings: false) { player.blockedNotice = nil }
        }
    }

    private func row(_ text: String, offersSettings: Bool, dismiss: @escaping () -> Void) -> some View {
        HStack(spacing: Theme.spacingSM) {
            VStack(alignment: .leading, spacing: 0) {
                Text(text)
                    .font(.inter(Theme.fontSM))
                    .foregroundColor(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if offersSettings {
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                    .font(.inter(Theme.fontSM, weight: .bold))
                    .foregroundColor(Theme.gold)
                    .frame(minHeight: 44)
                }
            }
            Spacer(minLength: 0)
            Button(action: dismiss) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(Theme.textSecondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(.leading, Theme.spacingMD)
        .padding(.trailing, Theme.spacingSM)
    }
}

/// Replaces the whole input row while a take exists.
struct VoiceRecorderBar: View {
    @ObservedObject var recorder: VoiceRecorderModel
    let onSend: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dimmed = false

    private var capturing: Bool { recorder.phase == .requesting || recorder.phase == .recording }

    var body: some View {
        HStack(spacing: 8) {
            Button { recorder.discard() } label: {
                Image(systemName: "trash")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(Theme.parchment.opacity(0.7))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(capturing ? "Cancel recording" : "Discard recording")

            middle.frame(maxWidth: .infinity, alignment: .leading)

            trailing
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Voice message recorder")
    }

    @ViewBuilder
    private var middle: some View {
        switch recorder.phase {
        case .idle:
            EmptyView()
        case .requesting:
            status("Waiting for microphone access")
        case .recording:
            recording
        case .preview, .sending, .failed:
            if let take = recorder.take {
                VStack(alignment: .leading, spacing: 2) {
                    VoicePlayerView(item: .init(key: take.previewKey, messageId: nil, remoteURL: nil,
                                                localURL: take.url, duration: Double(take.durationMs) / 1000))
                    if recorder.phase == .sending { status("Sending") }
                    if let note = recorder.note { status(note) }
                    if let error = recorder.errorText {
                        Text(error)
                            .font(.inter(Theme.fontXS))
                            .foregroundColor(Theme.error)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private var recording: some View {
        let maxSeconds = Double(FSVoice.maxDurationMs) / 1000
        let remaining = max(0, maxSeconds - recorder.elapsed)
        let warning = remaining <= Double(FSVoice.warningMs) / 1000
        let time = warning
            ? "\(FSVoice.clock(recorder.elapsed)) \u{00B7} \(FSVoice.clock(remaining.rounded(.up))) left"
            : FSVoice.clock(recorder.elapsed)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(Theme.error)
                    .frame(width: 10, height: 10)
                    .opacity(dimmed ? 0.35 : 1)
                    .onAppear {
                        guard !reduceMotion else { return }
                        withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { dimmed = true }
                    }
                    .onDisappear { dimmed = false }
                    .accessibilityHidden(true)
                Text(time)
                    .font(.inter(Theme.fontBody))
                    .monospacedDigit()
                    .foregroundColor(warning ? Theme.gold : Theme.parchment)
                    .accessibilityLabel("Recording, \(FSVoice.spokenDuration(recorder.elapsed))")
            }
            ProgressView(value: min(recorder.elapsed, maxSeconds), total: maxSeconds)
                .tint(Theme.gold)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var trailing: some View {
        switch recorder.phase {
        case .recording:
            circleButton("Stop recording", action: { recorder.stop() }) {
                RoundedRectangle(cornerRadius: 2).fill(Theme.ink).frame(width: 13, height: 13)
            }
        case .preview:
            circleButton("Send voice message", action: onSend) { glyph("arrow.up") }
        case .sending:
            ProgressView().tint(Theme.gold).frame(width: 44, height: 44)
                .accessibilityLabel("Sending voice message")
        case .failed where recorder.canRetry:
            circleButton("Retry sending voice message", action: onSend) { glyph("arrow.clockwise") }
        case .idle, .requesting, .failed:
            EmptyView()
        }
    }

    private func status(_ text: String) -> some View {
        Text(text)
            .font(.inter(Theme.fontXS))
            .foregroundColor(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func glyph(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 16, weight: .bold))
            .foregroundColor(Theme.ink)
    }

    private func circleButton<Content: View>(_ label: String, action: @escaping () -> Void,
                                             @ViewBuilder content: () -> Content) -> some View {
        Button(action: action) {
            ZStack {
                Circle().fill(Theme.goldGradient).frame(width: 38, height: 38)
                content()
            }
            .frame(width: 44, height: 44)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

// MARK: - Thread wiring

/// One voice message being reported.
struct VoiceReportTarget: Identifiable {
    let id: String
    let senderId: String
    let senderName: String
    let inThread: Bool
}

/// Conversation-level rules kept out of ChatThreadView's body: leaving discards
/// the take and stops playback, typing clears a notice, and the report sheet.
struct VoiceThreadSupport: ViewModifier {
    @ObservedObject var recorder: VoiceRecorderModel
    @Binding var report: VoiceReportTarget?
    let text: String
    let conversationKey: String
    let service: DataServiceProtocol
    let toast: (String) -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: text) { _, _ in recorder.clearNotice() }
            .onChange(of: conversationKey) { _, _ in leave() }
            .onDisappear { leave() }
            .sheet(item: $report) { target in
                ReportUserSheet(contact: FSContact(id: target.senderId, name: target.senderName, type: .friend),
                                titleOverride: "Report voice message") { reason, detail in
                    Task {
                        do {
                            try await service.reportMessage(
                                contentType: target.inThread ? "thread_message" : "message",
                                contentId: target.id, reportedUserId: target.senderId,
                                reason: reason, detail: detail)
                            toast("Report sent. Thank you.")
                        } catch {
                            toast((error as? LocalizedError)?.errorDescription ?? "Could not send report. Please try again.")
                        }
                    }
                    report = nil
                }
            }
    }

    private func leave() {
        VoiceMessagePlayer.shared.pause()
        VoiceMessagePlayer.shared.blockedNotice = nil
        if recorder.leave() {
            toast(FSVoice.Copy.notSent)
            UIAccessibility.post(notification: .announcement, argument: FSVoice.Copy.notSent)
        }
    }
}
