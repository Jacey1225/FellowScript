// AskAiChatActions.swift — rename and delete for Ask AI chats, shared by the
// Messages "Ask AI" segment, the iPad Ask AI panel and the in-chat Chats sheet
// so all three behave the same. Nothing changes locally until the server
// confirms: the operations are injected `async throws` closures and the view
// models update their lists only on success.

import SwiftUI
import Combine

// ── Title rules (must match the server's normalize_title) ────────────────────
enum AskAiChatTitle {
    static let maxLength = 80
    static let counterFrom = 64

    /// Whitespace becomes a space, other control code points are removed,
    /// spaces are collapsed and trimmed. Never truncates.
    static func normalize(_ raw: String) -> String {
        var kept = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            if scalar.properties.isWhitespace || (0x1C...0x1F).contains(scalar.value) {
                kept.append(" ")
            } else if scalar.properties.generalCategory != .control {
                kept.append(scalar)
            }
        }
        var out = String.UnicodeScalarView()
        for (index, word) in kept.split(separator: " ").enumerated() {
            if index > 0 { out.append(" ") }
            out.append(contentsOf: word)
        }
        return String(out)
    }

    /// Nothing left, or only spaces and invisible format characters.
    static func isEmpty(_ normalized: String) -> Bool {
        normalized.unicodeScalars.allSatisfy { $0 == " " || $0.properties.generalCategory == .format }
    }

    /// Length in code points, as the server counts it.
    static func length(_ normalized: String) -> Int { normalized.unicodeScalars.count }
}

// ── Errors and copy ──────────────────────────────────────────────────────────
enum AgentChatMutationError: LocalizedError, Equatable {
    /// 404: unknown or already deleted.
    case notFound
    /// 422 with the server's stable code.
    case invalidTitle(code: String, maxLength: Int)
    /// A change to this chat is already running.
    case busy

    var errorDescription: String? {
        switch self {
        case .notFound: return AskAiChatCopy.gone
        case .invalidTitle(let code, let max): return AskAiChatCopy.titleError(code: code, maxLength: max)
        case .busy: return nil
        }
    }
}

enum AskAiChatCopy {
    static let gone = "That chat is no longer available."
    static let alreadyDeleted = "That chat was already deleted."
    static let renameFailed = "Couldn't rename this chat. Check your connection and try again."
    static let deleteFailed = "Couldn't delete this chat. Check your connection and try again."
    static let chatLimit = "You've reached the chat limit for Ask AI. Delete a chat to start a new one."

    static func titleError(code: String, maxLength: Int = AskAiChatTitle.maxLength) -> String {
        switch code {
        case "title_empty":    return "Enter a name for this chat."
        case "title_too_long": return "Names can be up to \(maxLength) characters."
        default:               return "That name can't be used."
        }
    }

    static func deleteMessage(_ chat: FSAgentChat) -> String {
        "\"\(chat.displayTitle)\" and all its messages will be permanently deleted. This can't be undone."
    }
}

// ── Per-surface presentation state ───────────────────────────────────────────
@MainActor
final class AskAiChatActionModel: ObservableObject {
    @Published var renameTarget: FSAgentChat?
    @Published var deleteTarget: FSAgentChat?
    /// "Couldn't Delete Chat" alert.
    @Published var failure: String?
    /// "Chat Unavailable" alert.
    @Published var notice: String?
    @Published private(set) var deletingIds: Set<String> = []
    /// A notice held until the rename sheet has finished dismissing.
    var noticeAfterRename: String?

    func performDelete(_ chat: FSAgentChat, delete: (String) async throws -> Void) async {
        guard !deletingIds.contains(chat.id) else { return }
        deletingIds.insert(chat.id)
        defer { deletingIds.remove(chat.id) }
        do {
            try await delete(chat.id)
            AccessibilityNotification.Announcement("Chat deleted").post()
        } catch AgentChatMutationError.notFound {
            notice = AskAiChatCopy.alreadyDeleted
        } catch AgentChatMutationError.busy {
            return
        } catch {
            failure = AskAiChatCopy.deleteFailed
        }
    }

    func flushNoticeAfterRename() {
        guard let held = noticeAfterRename else { return }
        noticeAfterRename = nil
        notice = held
    }
}

// ── Row actions: swipe, context menu, VoiceOver ──────────────────────────────
private struct AskAiChatRowActions: ViewModifier {
    let chat: FSAgentChat
    @ObservedObject var model: AskAiChatActionModel

    private var deleting: Bool { model.deletingIds.contains(chat.id) }

    func body(content: Content) -> some View {
        content
            .opacity(deleting ? 0.5 : 1)
            .overlay(alignment: .trailing) {
                if deleting {
                    ProgressView().tint(Theme.gold).padding(.trailing, 16).accessibilityHidden(true)
                }
            }
            .allowsHitTesting(!deleting)
            // No destructive role on the swipe button: the row must not animate
            // away before the delete is confirmed.
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if !deleting {
                    Button { model.deleteTarget = chat } label: { Label("Delete", systemImage: "trash") }
                        .tint(.red)
                    Button { model.renameTarget = chat } label: { Label("Rename", systemImage: "pencil") }
                        .tint(Theme.gold)
                }
            }
            .contextMenu {
                if !deleting {
                    Button { model.renameTarget = chat } label: { Label("Rename", systemImage: "pencil") }
                    Button(role: .destructive) { model.deleteTarget = chat } label: { Label("Delete", systemImage: "trash") }
                }
            }
            .accessibilityActions {
                if !deleting {
                    Button("Rename chat") { model.renameTarget = chat }
                    Button("Delete chat") { model.deleteTarget = chat }
                }
            }
            .accessibilityValue(deleting ? "Deleting" : "")
    }
}

// ── Host: rename sheet, delete confirmation, failure and notice alerts ───────
private struct AskAiChatActionsHost: ViewModifier {
    @ObservedObject var model: AskAiChatActionModel
    let rename: (String, String) async throws -> Void
    let delete: (String) async throws -> Void

    private func presented<T>(_ value: Binding<T?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }

    func body(content: Content) -> some View {
        content
            // Redesign: opaque dialogs over a 90% scrim (no blur, no glass).
            .overlay {
                if let chat = model.renameTarget {
                    EmberDialogScrim {
                        EmberRenameDialog(chat: chat, rename: rename) { gone in
                            if gone { model.noticeAfterRename = AskAiChatCopy.gone }
                            model.renameTarget = nil
                            model.flushNoticeAfterRename()
                        }
                    }
                    .transition(.opacity)
                } else if let chat = model.deleteTarget {
                    EmberDialogScrim {
                        EmberDeleteDialog(chat: chat,
                                          onCancel: { model.deleteTarget = nil },
                                          onDelete: {
                                              model.deleteTarget = nil
                                              Task { await model.performDelete(chat, delete: delete) }
                                          })
                    }
                    .transition(.opacity)
                }
            }
            .background(
                Color.clear.alert("Couldn't Delete Chat", isPresented: presented($model.failure)) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(model.failure ?? "")
                }
            )
            .background(
                Color.clear.alert("Chat Unavailable", isPresented: presented($model.notice)) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(model.notice ?? "")
                }
            )
    }
}

extension View {
    /// Rename/delete actions for one chat row. `enabled` false = unchanged row.
    @ViewBuilder
    func askAiChatRowActions(_ chat: FSAgentChat, model: AskAiChatActionModel, enabled: Bool = true) -> some View {
        if enabled {
            modifier(AskAiChatRowActions(chat: chat, model: model))
        } else {
            self
        }
    }

    /// Attach to the surface that owns the rows.
    func askAiChatActionsHost(_ model: AskAiChatActionModel,
                              rename: @escaping (String, String) async throws -> Void,
                              delete: @escaping (String) async throws -> Void) -> some View {
        modifier(AskAiChatActionsHost(model: model, rename: rename, delete: delete))
    }
}

// ── Rename sheet ─────────────────────────────────────────────────────────────
struct RenameChatSheet: View {
    let chat: FSAgentChat
    let rename: (String, String) async throws -> Void
    /// `gone` true when the server no longer has the chat.
    let onClose: (_ gone: Bool) -> Void

    @State private var text: String
    @State private var edited = false
    @State private var saving = false
    @State private var serverError: String?

    init(chat: FSAgentChat, rename: @escaping (String, String) async throws -> Void,
         onClose: @escaping (_ gone: Bool) -> Void) {
        self.chat = chat
        self.rename = rename
        self.onClose = onClose
        _text = State(initialValue: chat.title)
    }

    private var normalized: String { AskAiChatTitle.normalize(text) }
    private var length: Int { AskAiChatTitle.length(normalized) }
    private var isEmpty: Bool { AskAiChatTitle.isEmpty(normalized) }
    private var tooLong: Bool { length > AskAiChatTitle.maxLength }
    private var counter: String { "\(length)/\(AskAiChatTitle.maxLength)" }

    private var fieldState: FSFieldState {
        if let serverError { return .error(serverError) }
        if tooLong { return .error("\(AskAiChatCopy.titleError(code: "title_too_long")) (\(counter))") }
        if edited && isEmpty { return .error(AskAiChatCopy.titleError(code: "title_empty")) }
        return saving ? .disabled(nil) : .normal
    }

    var body: some View {
        FSFormScaffold(
            title: "Rename chat",
            dirty: text != chat.title,
            onClose: { if !saving { onClose(false) } },
            content: {
                FSField(label: "Chat name",
                        text: Binding(get: { text }, set: { new in
                            guard new != text else { return }
                            text = new
                            edited = true
                            serverError = nil
                        }),
                        placeholder: "New chat",
                        helper: length >= AskAiChatTitle.counterFrom ? counter : nil,
                        state: fieldState,
                        submitLabel: .done,
                        onSubmit: save)
            },
            bar: {
                FSPinnedActionBar(secondaryTitle: "Cancel", onSecondary: { onClose(false) },
                                  primaryTitle: "Save", primaryDimmed: isEmpty || tooLong,
                                  saving: saving, onPrimary: save)
            }
        )
    }

    private func save() {
        guard !saving else { return }
        guard !isEmpty, !tooLong else { edited = true; return }
        let title = normalized
        guard title != chat.title else { onClose(false); return }
        saving = true
        serverError = nil
        Task { @MainActor in
            defer { saving = false }
            do {
                try await rename(chat.id, title)
                onClose(false)
            } catch AgentChatMutationError.notFound {
                onClose(true)
            } catch AgentChatMutationError.busy {
                return
            } catch let error as AgentChatMutationError {
                show(error.errorDescription ?? AskAiChatCopy.renameFailed)
            } catch {
                show(AskAiChatCopy.renameFailed)
            }
        }
    }

    private func show(_ message: String) {
        serverError = message
        AccessibilityNotification.Announcement(message).post()
    }
}


// ── Ember dialogs (spec section 7.4) ─────────────────────────────────────────
struct EmberDialogScrim<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        ZStack {
            Ember.scrim.ignoresSafeArea()
            content
                .padding(24)
                .frame(maxWidth: 360)
                .background(Ember.card)
                .clipShape(RoundedRectangle(cornerRadius: 24))
                .overlay(RoundedRectangle(cornerRadius: 24).stroke(Ember.borderStrong, lineWidth: 1))
                .padding(.horizontal, 24)
                .accessibilityAddTraits(.isModal)
        }
    }
}

struct EmberDeleteDialog: View {
    let chat: FSAgentChat
    let onCancel: () -> Void
    let onDelete: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Delete this chat?").font(.inter(22, weight: .semibold)).foregroundColor(Ember.parchment)
                .accessibilityAddTraits(.isHeader)
            Text(AskAiChatCopy.deleteMessage(chat)).font(.inter(16)).foregroundColor(Ember.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button("Cancel", action: onCancel)
                    .buttonStyle(EmberSecondaryButtonStyle(fill: true))
                Button(action: onDelete) {
                    Text("Delete").foregroundColor(.white)
                }
                .font(.inter(16, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(Capsule().fill(Ember.destructive))
                .accessibilityIdentifier("ask-ai-delete-confirm")
            }
            .padding(.top, 8)
        }
    }
}

struct EmberRenameDialog: View {
    let chat: FSAgentChat
    let rename: (String, String) async throws -> Void
    let onClose: (_ gone: Bool) -> Void

    @State private var text: String
    @State private var edited = false
    @State private var saving = false
    @State private var serverError: String?
    @FocusState private var focused: Bool

    init(chat: FSAgentChat, rename: @escaping (String, String) async throws -> Void,
         onClose: @escaping (_ gone: Bool) -> Void) {
        self.chat = chat; self.rename = rename; self.onClose = onClose
        _text = State(initialValue: chat.title)
    }

    private var normalized: String { AskAiChatTitle.normalize(text) }
    private var length: Int { AskAiChatTitle.length(normalized) }
    private var isEmpty: Bool { AskAiChatTitle.isEmpty(normalized) }
    private var tooLong: Bool { length > AskAiChatTitle.maxLength }
    private var error: String? {
        if let serverError { return serverError }
        if tooLong { return AskAiChatCopy.titleError(code: "title_too_long") }
        if edited && isEmpty { return AskAiChatCopy.titleError(code: "title_empty") }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("CHAT TITLE").font(.inter(12, weight: .semibold)).tracking(1.7).foregroundColor(Ember.secondary)
            TextField("", text: $text, prompt: Text("New chat").foregroundColor(Ember.secondary))
                .font(.inter(17)).foregroundColor(Ember.parchment).tint(Ember.amberLight)
                .focused($focused)
                .padding(.horizontal, 14).frame(height: 48)
                .background(Ember.strip)
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14)
                    .stroke(error != nil ? Ember.errorRule : (focused ? Ember.amberLight : Ember.border), lineWidth: 1))
                .submitLabel(.done)
                .onSubmit(save)
                .disabled(saving)
                .onChange(of: text) { _, _ in edited = true; serverError = nil }
                .accessibilityLabel("Chat title")
            HStack {
                if let error { Text(error).font(.inter(13)).foregroundColor(Ember.errorText) }
                Spacer()
                Text("\(length) / \(AskAiChatTitle.maxLength)").font(.inter(13)).foregroundColor(Ember.secondary)
            }
            HStack(spacing: 12) {
                Button("Cancel") { if !saving { onClose(false) } }
                    .buttonStyle(EmberSecondaryButtonStyle(fill: true))
                Button(action: save) {
                    if saving { ProgressView().tint(Ember.ink) } else { Text("Save") }
                }
                .buttonStyle(EmberPrimaryButtonStyle(fill: true))
                .opacity(isEmpty || tooLong ? 0.5 : 1)
                .accessibilityIdentifier("ask-ai-rename-save")
            }
            .padding(.top, 4)
        }
        .onAppear { focused = true }
    }

    private func save() {
        guard !saving else { return }
        guard !isEmpty, !tooLong else { edited = true; return }
        let title = normalized
        guard title != chat.title else { onClose(false); return }
        saving = true; serverError = nil
        Task { @MainActor in
            defer { saving = false }
            do {
                try await rename(chat.id, title)
                onClose(false)
            } catch AgentChatMutationError.notFound {
                onClose(true)
            } catch AgentChatMutationError.busy {
                return
            } catch let e as AgentChatMutationError {
                show(e.errorDescription ?? AskAiChatCopy.renameFailed)
            } catch {
                show(AskAiChatCopy.renameFailed)
            }
        }
    }

    private func show(_ message: String) {
        serverError = message
        AccessibilityNotification.Announcement(message).post()
    }
}
