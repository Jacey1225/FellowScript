// NoteSyncViews.swift — status, banners, recovery card and presence (option A)
// for autosaved and live notes (design notes sections 3-5, 8, 9).

import SwiftUI

// ── Status ───────────────────────────────────────────────────────────────────

struct NoteStatusInfo: Equatable {
    var text: String
    var icon: String? = nil     // nil with text = spinner
    var tint: Color = Theme.textSecondary

    static let connecting = NoteStatusInfo(text: "Connecting…")
    static let saved = NoteStatusInfo(text: "Saved", icon: "checkmark.circle")
    static let saving = NoteStatusInfo(text: "Saving…")
    static let reconnecting = NoteStatusInfo(text: "Reconnecting…", icon: "arrow.triangle.2.circlepath", tint: Theme.gold)
    static let offline = NoteStatusInfo(text: "Offline", icon: "wifi.slash", tint: Theme.gold)
    static let notSaved = NoteStatusInfo(text: "Not saved", icon: "exclamationmark.octagon", tint: Theme.error)
    static let viewOnly = NoteStatusInfo(text: "View only", icon: "eye")

    init(text: String, icon: String? = nil, tint: Color = Theme.textSecondary) {
        self.text = text; self.icon = icon; self.tint = tint
    }

    init(_ status: LiveNoteSession.Status) {
        switch status {
        case .connecting: self = .connecting
        case .saved: self = .saved
        case .saving: self = .saving
        case .reconnecting: self = .reconnecting
        case .offline: self = .offline
        case .notSaved: self = .notSaved
        case .viewOnly: self = .viewOnly
        }
    }

    init?(_ status: NoteAutosaveSession.Status) {
        switch status {
        case .blank: return nil
        case .saved: self = .saved
        case .saving: self = .saving
        case .offline: self = .offline
        case .notSaved: self = .notSaved
        }
    }
}

struct NoteStatusLabel: View {
    let info: NoteStatusInfo?

    var body: some View {
        if let info {
            HStack(spacing: 5) {
                if let icon = info.icon { Image(systemName: icon) }
                else { ProgressView().controlSize(.mini).tint(info.tint) }
                Text(info.text).lineLimit(1).fixedSize()
            }
            .font(.inter(Theme.fontXS))
            .foregroundColor(info.tint)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(info.text)
        }
    }
}

struct NoteSyncBanner: View {
    let text: String
    var actionTitle: String? = nil
    var action: () -> Void = {}
    var onDismiss: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .center, spacing: Theme.spacingSM) {
            VStack(alignment: .leading, spacing: 4) {
                Text(text)
                    .font(.inter(Theme.fontXS))
                    .foregroundColor(Theme.parchment)
                    .fixedSize(horizontal: false, vertical: true)
                if let actionTitle {
                    Button(actionTitle, action: action)
                        .font(.inter(Theme.fontXS, weight: .semibold))
                        .foregroundColor(Theme.gold)
                        .frame(minHeight: 44)
                }
            }
            Spacer(minLength: 0)
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .bold))
                        .foregroundColor(Theme.textGoldMuted).frame(width: 44, height: 44)
                }
                .accessibilityLabel("Dismiss")
            }
        }
        .padding(.horizontal, Theme.spacingMD)
        .padding(.vertical, Theme.spacingSM)
        .background(RoundedRectangle(cornerRadius: Theme.radiusSM).fill(Theme.gold.opacity(0.12)))
        .overlay(RoundedRectangle(cornerRadius: Theme.radiusSM).stroke(Theme.borderGoldDim, lineWidth: 1))
        .padding(.horizontal, Theme.spacingMD)
        .padding(.top, Theme.spacingXS)
        .transition(.opacity)
        .onAppear { UIAccessibility.post(notification: .announcement, argument: text) }
    }
}

// ── Recovery card ────────────────────────────────────────────────────────────

struct NoteRecoveryCard: View {
    let recovery: NoteRecovery
    let userId: String
    var onRemoved: () -> Void

    @State private var copied = false
    @State private var saving = false
    @State private var error: String? = nil
    @State private var confirmDiscard = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spacingSM) {
            Text("Your unsaved text")
                .font(.inter(Theme.fontSM, weight: .semibold))
                .foregroundColor(Theme.parchment)
                .accessibilityAddTraits(.isHeader)
            ScrollView {
                Text(recovery.text)
                    .font(.inter(Theme.fontSM))
                    .foregroundColor(Theme.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 120)
            if let error {
                Text(error).font(.inter(Theme.fontXS)).foregroundColor(Theme.error)
            }
            HStack(spacing: Theme.spacingMD) {
                button(copied ? "Copied" : "Copy") {
                    UIPasteboard.general.string = recovery.text
                    copied = true
                }
                button(saving ? "Saving…" : "Save to my notes") { save() }
                    .disabled(saving)
                Spacer(minLength: 0)
                button("Dismiss") { confirmDiscard = true }
            }
        }
        .padding(Theme.spacingMD)
        .background(RoundedRectangle(cornerRadius: Theme.radius).fill(Theme.gold.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.borderGold, lineWidth: 1))
        .padding(.horizontal, Theme.spacingMD)
        .padding(.top, Theme.spacingSM)
        .confirmationDialog("Discard your unsaved text?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard", role: .destructive) { remove() }
            Button("Keep", role: .cancel) {}
        }
    }

    private func button(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.inter(Theme.fontXS, weight: .semibold))
            .foregroundColor(Theme.gold)
            .frame(minHeight: 44)
    }

    private func remove() {
        NoteDraftStore.shared.removeRecovery(recovery.id, userId: userId)
        onRemoved()
    }

    private func save() {
        saving = true
        error = nil
        let title = (recovery.title.isEmpty ? "Untitled" : recovery.title) + " (recovered)"
        let content = NoteContent(title: title, html: [NoteTextRun(text: recovery.text)].html)
        Task {
            do {
                // The recovery id is the client key, so a retry cannot make two.
                let made = try await NoteSyncEnvironment.api.create(
                    NoteWrite(content: content, groupId: "", isPublic: false, userId: userId),
                    clientKey: recovery.id.lowercased(), announceLater: false)
                NoteSyncEvent(noteId: made.id, content: content, revision: made.revision).post()
                remove()
            } catch NoteSyncError.weeklyLimit {
                error = "You've reached this week's free note limit."
            } catch {
                self.error = "Couldn't save. Try again."
            }
            saving = false
        }
    }
}

struct NoteAccessLostView: View {
    let recovery: NoteRecovery?
    let userId: String
    var onRemoved: () -> Void
    var onClose: () -> Void
    @AccessibilityFocusState private var focused: Bool

    var body: some View {
        VStack(spacing: Theme.spacingMD) {
            Spacer()
            Image(systemName: "lock").font(.system(size: 34)).foregroundColor(Theme.gold)
            Text("You no longer have access to this note.")
                .font(.inter(Theme.fontBody, weight: .semibold))
                .foregroundColor(Theme.parchment)
                .multilineTextAlignment(.center)
                .accessibilityFocused($focused)
            if let recovery, !recovery.text.isEmpty {
                NoteRecoveryCard(recovery: recovery, userId: userId, onRemoved: onRemoved)
            }
            Button("Close", action: onClose)
                .font(.inter(Theme.fontSM, weight: .semibold))
                .foregroundColor(Theme.gold)
                .frame(minWidth: 120, minHeight: 44)
            Spacer()
        }
        .padding(Theme.spacingMD)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { focused = true }
    }
}

/// Unsent text found on the Notes screen after access was lost.
struct NoteRecoverySheet: View {
    let userId: String
    @Environment(\.dismiss) private var dismiss
    @State private var items: [NoteRecovery] = []

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.spacingSM) {
                ForEach(items) { item in
                    NoteRecoveryCard(recovery: item, userId: userId) {
                        items = NoteDraftStore.shared.recoveries(userId: userId)
                        if items.isEmpty { dismiss() }
                    }
                }
                Button("Close") { dismiss() }
                    .font(.inter(Theme.fontSM, weight: .semibold))
                    .foregroundColor(Theme.gold)
                    .frame(minWidth: 120, minHeight: 44)
            }
            .padding(.vertical, Theme.spacingLG)
        }
        .warmBloomBackground()
        .preferredColorScheme(.dark)
        .onAppear { items = NoteDraftStore.shared.recoveries(userId: userId) }
    }
}

// ── Presence (option A: faces in the header) ─────────────────────────────────

private struct PresenceFace: View {
    let person: LivePerson
    var diameter: CGFloat = 30

    var body: some View {
        Group {
            if person.anonymous {
                ZStack {
                    Circle().fill(Color(hex: "#24170A"))
                    Image(systemName: "person.fill").font(.system(size: diameter * 0.45)).foregroundColor(Theme.goldLight)
                }
                .frame(width: diameter, height: diameter)
            } else {
                AvatarView(initial: String(person.username.prefix(1)).uppercased(),
                           photoURL: person.photoURL, diameter: diameter)
            }
        }
        .overlay(Circle().stroke(Theme.gold, lineWidth: 1.5))
    }
}

struct PresenceFaces: View {
    let people: [LivePerson]
    var arrivedRef: String? = nil
    /// Faces drawn before "+N": 2 on iPhone, 3 on iPad, 1 when tight.
    var maxFaces: Int = 2

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var showList = false
    @State private var ring = false

    private var shown: [LivePerson] { Array(people.prefix(maxFaces)) }

    static func summary(_ people: [LivePerson]) -> String {
        let count = people.count == 1 ? "1 other here" : "\(people.count) others here"
        return "\(count): \(people.map(\.username).joined(separator: ", "))"
    }

    var body: some View {
        if !people.isEmpty {
            Button { showList = true } label: {
                HStack(spacing: -8) {
                    ForEach(shown) { person in
                        face(person)
                    }
                    if people.count > maxFaces {
                        Text("+\(people.count - maxFaces)")
                            .font(.inter(Theme.fontXS, weight: .bold))
                            .foregroundColor(Theme.goldLight)
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(Color(hex: "#24170A")))
                            .overlay(Circle().stroke(Theme.gold, lineWidth: 1.5))
                    }
                }
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .animation(.easeOut(duration: 0.25), value: people.map(\.ref))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.summary(people))
            .accessibilityHint("Shows who is here")
            .accessibilityAddTraits(.isButton)
            .modifier(HereNowPresentation(isPresented: $showList, popover: sizeClass == .regular, people: people))
            .onChange(of: people.isEmpty) { _, empty in if empty { showList = false } }
            .onChange(of: arrivedRef) { _, ref in
                guard ref != nil else { return }
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                guard !reduceMotion else { return }
                ring = false
                withAnimation(.easeOut(duration: 0.8)) { ring = true }
            }
        }
    }

    private func face(_ person: LivePerson) -> some View {
        PresenceFace(person: person)
            .overlay(Circle().stroke(Theme.bgPage, lineWidth: 2).padding(-2))
            .overlay {
                if person.ref == arrivedRef && !reduceMotion {
                    Circle().stroke(Theme.gold, lineWidth: 2)
                        .scaleEffect(ring ? 1.7 : 1)
                        .opacity(ring ? 0 : 1)
                        .allowsHitTesting(false)
                }
            }
            .transition(reduceMotion ? .opacity : .scale(scale: 0.4).combined(with: .opacity))
    }
}

private struct HereNowPresentation: ViewModifier {
    @Binding var isPresented: Bool
    let popover: Bool
    let people: [LivePerson]

    func body(content: Content) -> some View {
        if popover {
            content.popover(isPresented: $isPresented) {
                HereNowList(people: people).frame(width: 300, height: 340).warmBloomBackground()
            }
        } else {
            content.sheet(isPresented: $isPresented) {
                HereNowList(people: people).warmBloomBackground().presentationDetents([.medium])
            }
        }
    }
}

struct HereNowList: View {
    let people: [LivePerson]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Here now")
                    .font(.verseRef(Theme.fontBody))
                    .foregroundColor(Theme.gold)
                    .padding(.bottom, Theme.spacingSM)
                    .accessibilityAddTraits(.isHeader)
                ForEach(people) { person in
                    HStack(spacing: Theme.spacingSM) {
                        PresenceFace(person: person)
                        Text(verbatim: person.username)
                            .font(.inter(Theme.fontSM, weight: .semibold))
                            .foregroundColor(Theme.parchment)
                        Spacer()
                        Text(person.canEdit ? "Can edit" : "View only")
                            .font(.inter(Theme.fontXS))
                            .foregroundColor(Theme.textSecondary)
                    }
                    .frame(minHeight: 48)
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(Theme.spacingLG)
        }
        .preferredColorScheme(.dark)
    }
}

/// "Priya joined" / "Joel left": over the content, never takes touches.
struct PresencePill: View {
    let pill: LiveNoteSession.Pill?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let pill {
                HStack(spacing: 8) {
                    PresenceFace(person: pill.person, diameter: 24)
                    Text(verbatim: pill.text)
                        .font(.inter(Theme.fontXS, weight: .semibold))
                        .foregroundColor(pill.joined ? Theme.parchment : Theme.textSecondary)
                }
                .padding(.leading, 6).padding(.trailing, 14).padding(.vertical, 5)
                .background(Capsule().fill(Color(hex: "#2A2016")))
                .overlay(Capsule().stroke(Theme.gold.opacity(pill.joined ? 0.6 : 0.25), lineWidth: 1))
                .shadow(color: .black.opacity(0.35), radius: 8, y: 4)
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: pill)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
