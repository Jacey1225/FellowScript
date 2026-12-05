// VoiceMessageViews.swift -- task 20261128-chat-voice-messages, reworked for
// design F (task 20261204-voice-design-f). What is left here: the row-action
// plumbing, the mic button and composer notices, the thread wiring that
// presents the full-screen recorder, and the "not sent" banner. The orb is in
// VoiceOrbView.swift, the recorder in VoiceRecorderScreen.swift and the
// review in VoiceReviewScreen.swift.

import SwiftUI
import Combine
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
    /// A voice bubble keeps play and the seek element individually reachable.
    @ViewBuilder
    func fsBubbleAccessibility(isVoice: Bool, label: String) -> some View {
        if isVoice {
            accessibilityElement(children: .contain).accessibilityLabel(label)
        } else {
            accessibilityLabel(label)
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

// MARK: - Thread wiring

/// One voice message being reported.
struct VoiceReportTarget: Identifiable {
    let id: String
    let senderId: String
    let senderName: String
    let inThread: Bool
}

/// A voice message that was still uploading when the chat went away. The chat
/// view is gone by then, so its own toast would never be seen: this banner
/// lives at the app root (ContentView).
@MainActor
final class VoiceNoticeCenter: ObservableObject {
    static let shared = VoiceNoticeCenter()
    @Published private(set) var text: String? = nil
    private var dismissTask: Task<Void, Never>?

    private init() {}

    func show(_ message: String, seconds: Double = 4) {
        text = message
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.text = nil
        }
    }

    func clear() {
        dismissTask?.cancel()
        text = nil
    }
}

/// Top banner for `VoiceNoticeCenter`, styled like ContentView's other notices.
struct VoiceNoticeBanner: ViewModifier {
    @ObservedObject private var center = VoiceNoticeCenter.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let text = center.text {
                    HStack(spacing: 10) {
                        Image(systemName: "mic.slash").accessibilityHidden(true)
                        Text(text).font(.inter(Theme.fontSM)).fixedSize(horizontal: false, vertical: true)
                    }
                    .foregroundColor(Theme.parchment)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(Theme.bgPage.opacity(0.94))
                    .clipShape(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous)
                        .stroke(Theme.borderGoldDim, lineWidth: 1))
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .onTapGesture { center.clear() }
                    .accessibilityElement(children: .combine)
                }
            }
            .motionAwareAnimation(.spring(response: 0.30, dampingFraction: 0.85), value: center.text, reduceMotion: reduceMotion)
    }
}

extension View {
    /// The orb has no bubble: a voice row skips the chrome the others share.
    @ViewBuilder
    func fsTopEdgeHighlight<S: Shape>(_ shape: S, unless isVoice: Bool) -> some View {
        if isVoice { self } else { topEdgeHighlight(shape) }
    }
}

/// Conversation-level rules kept out of ChatThreadView's body: the full-screen
/// recorder is presented from here, leaving discards the take and stops
/// playback, typing clears a notice, and the report sheet.
struct VoiceThreadSupport: ViewModifier {
    @ObservedObject var recorder: VoiceRecorderModel
    @Binding var report: VoiceReportTarget?
    let text: String
    let conversationKey: String
    let service: DataServiceProtocol
    let onSend: () -> Void
    let toast: (String) -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: text) { _, _ in recorder.clearNotice() }
            .onChange(of: conversationKey) { _, _ in leave() }
            // Presenting the cover can fire this too, so it only stops playback.
            // The recorder itself is discarded when the cover goes away (below),
            // which also covers a chat that is dismissed underneath it.
            .onDisappear { VoiceMessagePlayer.shared.pause() }
            .fullScreenCover(isPresented: Binding(get: { recorder.isActive },
                                                  set: { if !$0 { recorder.discard() } })) {
                VoiceRecorderScreen(recorder: recorder, onSend: onSend)
                    .interactiveDismissDisabled(true)
                    .onDisappear { coverGone() }
            }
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

    /// Switching conversation while the cover is up (a deep link): the chat view
    /// is still alive, so its own toast works.
    private func leave() {
        VoiceMessagePlayer.shared.pause()
        VoiceMessagePlayer.shared.blockedNotice = nil
        if recorder.leave() {
            toast(FSVoice.Copy.notSent)
            UIAccessibility.post(notification: .announcement, argument: FSVoice.Copy.notSent)
        }
    }

    /// The cover went away. After a Send or a Discard the recorder is idle and
    /// this does nothing. If it is not, the chat was dismissed underneath the
    /// cover: discard the take, and say so when an upload was still running.
    /// The chat's toast is gone with the chat, so this uses the app-level banner.
    private func coverGone() {
        guard recorder.isActive else { return }
        VoiceMessagePlayer.shared.pause()
        if recorder.leave() {
            VoiceNoticeCenter.shared.show(FSVoice.Copy.notSent)
            UIAccessibility.post(notification: .announcement, argument: FSVoice.Copy.notSent)
        }
    }
}
