// AgentChatsSheet.swift — list of every chat between the user and one agent
// (flag `agent_chats`), opened from the top-right Chats button in
// AgentChatView. Ember Glass tokens only; no new palette or type.
//
// Rows come most-recent-first from the server (not re-sorted here). Secondary
// text uses Theme.textSecondary (AA); textMuted/textGoldMuted are avoided for
// information-bearing text. Active chat is marked with a checkmark and the
// .isSelected trait, so it never relies on colour alone.

import SwiftUI

/// Short relative label for a chat's last activity ("Today", "Yesterday",
/// "Oct 4"). Tolerates the server's timezone-less ISO strings and fractional
/// seconds. Returns "" when the input is nil or unparseable.
enum AgentChatDateLabel {
    static func parse(_ s: String?) -> Date? {
        guard let s, !s.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: s) { return d }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: s) { return d }
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        for fmt in ["yyyy-MM-dd'T'HH:mm:ss.SSSSSS", "yyyy-MM-dd'T'HH:mm:ss"] {
            df.dateFormat = fmt
            if let d = df.date(from: s) { return d }
        }
        return nil
    }

    static func label(_ s: String?, now: Date = Date(), calendar: Calendar = .current) -> String {
        guard let d = parse(s) else { return "" }
        if calendar.isDate(d, inSameDayAs: now) { return "Today" }
        if let y = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(d, inSameDayAs: y) {
            return "Yesterday"
        }
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("MMM d")
        return f.string(from: d)
    }
}

struct AgentChatsSheet: View {
    let agentName: String
    let chats: [FSAgentChat]
    let activeChatId: String?
    let isLoading: Bool
    let loadError: String?
    var onSelect: (String) -> Void
    var onNewChat: () -> Void
    var onRetry: () -> Void
    /// Ask AI only: nil keeps legacy agent chats without rename/delete.
    var actions: AskAiChatActionModel? = nil
    var onRename: (String, String) async throws -> Void = { _, _ in }
    var onDelete: (String) async throws -> Void = { _ in }
    /// The open chat was deleted elsewhere while this sheet is in front.
    var unavailableNotice: Binding<String?> = .constant(nil)

    @StateObject private var noActions = AskAiChatActionModel()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Ember.panel.ignoresSafeArea()

            VStack(alignment: .leading, spacing: 0) {
                titleRow
                content
            }
        }
        .preferredColorScheme(.dark)
        // Attached inside the sheet, or the dialogs would not appear.
        .askAiChatActionsHost(actions ?? noActions, rename: onRename, delete: onDelete)
        .background(
            Color.clear.alert("Chat Unavailable", isPresented: Binding(
                get: { unavailableNotice.wrappedValue != nil },
                set: { if !$0 { unavailableNotice.wrappedValue = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(unavailableNotice.wrappedValue ?? "")
            }
        )
    }

    private var titleRow: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(actions != nil ? agentName : "Chats")
                    .font(.inter(22, weight: .semibold))
                    .foregroundColor(Ember.parchment)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done") { dismiss() }
                    .font(.inter(16, weight: .semibold))
                    .foregroundColor(Ember.amberLight)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            if actions == nil {
                Text(agentName)
                    .font(.inter(Theme.fontXS))
                    .foregroundColor(Ember.secondary)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, Theme.spacingMD)
        .padding(.bottom, Theme.spacingSM)
    }

    @ViewBuilder
    private var content: some View {
        if chats.isEmpty && isLoading {
            VStack(spacing: 8) {
                ForEach(0..<3, id: \.self) { _ in SkeletonRow(reduceMotion: reduceMotion) }
            }
            .padding(Theme.spacingMD)
            .accessibilityLabel("Loading chats")
            Spacer(minLength: 0)
        } else if chats.isEmpty, loadError != nil {
            VStack(spacing: Theme.spacingSM) {
                Text("Couldn't load chats")
                    .font(.inter(Theme.fontSM))
                    .foregroundColor(Ember.secondary)
                PillButton(title: "Try again", action: onRetry)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, Theme.spacingXL)
            Spacer(minLength: 0)
        } else if chats.isEmpty {
            VStack(spacing: Theme.spacingSM) {
                Text(actions == nil ? "No chats yet" : "No AI chats yet.")
                    .font(.inter(Theme.fontSM))
                    .foregroundColor(Ember.secondary)
                PillButton(title: "Start a chat", action: onNewChat)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, Theme.spacingXL)
            Spacer(minLength: 0)
        } else {
            // A List so rows support swipe actions.
            List(chats) { chat in
                ChatRow(chat: chat, isActive: chat.id == activeChatId, reduceMotion: reduceMotion) {
                    onSelect(chat.id)
                }
                .askAiChatRowActions(chat, model: actions ?? noActions, enabled: actions != nil)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 5, leading: 20, bottom: 5, trailing: 20))
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .contentMargins(.vertical, Theme.spacingSM, for: .scrollContent)
            .animation(reduceMotion ? nil : .default, value: chats.map(\.id))
            .frame(maxWidth: 560)  // keep rows from stretching in wide iPad sheets
            .frame(maxWidth: .infinity)
        }
    }
}

private struct ChatRow: View {
    let chat: FSAgentChat
    let isActive: Bool
    let reduceMotion: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(chat.displayTitle)
                        .font(.inter(17, weight: .semibold))
                        .foregroundColor(chat.title.isEmpty ? Ember.secondary : Ember.parchment)
                        .lineLimit(1)
                    Text(date)
                        .font(.inter(15))
                        .foregroundColor(Ember.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if isActive {
                    Image(systemName: "checkmark")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(Ember.amberLight)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .frame(minHeight: 56)
            .background(Ember.card)
            .overlay(
                RoundedRectangle(cornerRadius: 20)
                    .stroke(isActive ? Ember.amberLight : Ember.border, lineWidth: isActive ? 1.5 : 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 20))
        }
        .buttonStyle(ChatRowPressStyle(reduceMotion: reduceMotion))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(date.isEmpty ? chat.displayTitle : "\(chat.displayTitle), \(date)")
        .accessibilityHint("Opens this chat")
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private var date: String { AgentChatDateLabel.label(chat.lastMessageAt ?? chat.createdAt) }
}

private struct ChatRowPressStyle: ButtonStyle {
    let reduceMotion: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

private struct SkeletonRow: View {
    let reduceMotion: Bool
    @State private var dim = false

    var body: some View {
        RoundedRectangle(cornerRadius: Theme.radiusLG)
            .fill(Ember.card)
            .frame(height: 56)
            .opacity(dim ? 0.5 : 1)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) { dim = true }
            }
            .accessibilityHidden(true)
    }
}
