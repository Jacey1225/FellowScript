// SOURCE: components/NotesSidebar.jsx (NoteEditor component), global.css (.note-editor-*)
// KEY STATE: titleVal, bodyText, isPublic, verseList, showColors, showVersePicker
// INTERACTIONS: title → body focus transfer, Bold/Italic/Underline/Highlight/Color toolbar,
//               add/remove verse tags, public toggle, save on dismiss
// DEPENDENCY: Theme.swift, Models.swift
//
// VISUAL: warm-dark-bloom / glass-card redesign matching Dashboard/Chat/Notes
// (glassCard() from DashboardComponents.swift, bloom RadialGradients from
// ChatRootView.swift, Option C header controls — ghost-chip Cancel, icon-badge
// Public toggle, bottom-right gradient Save FAB). Reference:
// .claude/pipeline/20260806-note-editor-redesign/design-notes.md and
// .claude/pipeline/20260806-note-editor-header-controls/design-notes.md
// (Option C). Presentation-only — same state, same async save flow, same
// RichTextEditorView/Text ZStack structure; no new interactions.

import SwiftUI

// Per-note length helpers. The server caps `text` by Python len() (Unicode code
// points) of the string exactly as sent (the rich-text HTML). Swift's
// `String.count` counts grapheme clusters, so count unicodeScalars for parity.
// The limit itself comes from the usage endpoint (note_chars.limit); nothing
// here hardcodes it.
enum NoteLength {
    enum LimitState { case ok, warn, over }
    static let warnRatio = 0.9

    static func count(_ s: String) -> Int { s.unicodeScalars.count }

    static func approxWords(_ html: String) -> Int {
        stripHTMLTags(html).split(whereSeparator: { $0.isWhitespace }).count
    }

    static func state(count: Int, limit: Int?) -> LimitState {
        guard let limit, limit > 0 else { return .ok }
        if count > limit { return .over }
        if Double(count) >= Double(limit) * warnRatio { return .warn }
        return .ok
    }

    /// Mirrors the server's grandfather rule: blocked iff new > limit AND
    /// (create OR new > stored length).
    static func isSaveBlocked(count: Int, limit: Int?, originalCount: Int, isEdit: Bool) -> Bool {
        guard let limit, limit > 0, count > limit else { return false }
        return !isEdit || count > originalCount
    }

    static func format(_ n: Int) -> String {
        let f = NumberFormatter(); f.numberStyle = .decimal
        return f.string(from: NSNumber(value: n)) ?? "\(n)"
    }
}

/// Builds the prefilled body for a note started from a single verse.
/// The verse text is HTML-escaped; a missing/blank text yields "" (never a
/// fabricated body).
enum VerseNotePrefill {
    static func html(book: String, chapter: Int, verse: Int, text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !book.isEmpty, chapter > 0, verse > 0, !trimmed.isEmpty else { return "" }
        return "<p>\(escape("\(book) \(chapter):\(verse)")) \u{2014} \(escape(trimmed))</p>"
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
         .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

struct NoteEditorView: View {
    let note:       FSNote?
    let noteId:     String?
    var groupId:    String = ""
    let isReadOnly: Bool
    // Returns nil on success (the editor dismisses), or an error message to
    // display inline (the editor stays open so the user can fix and retry —
    // e.g. a content-filter rejection needs the flagged text still visible).
    // Optional prefill for a brand-new note (e.g. Bible reader "Add to Note").
    // Ignored when editing an existing `note`.
    var initialVerse:    VerseRef? = nil
    var initialBodyHTML: String = ""
    var onSave:     ((FSNote) async -> String?)? = nil
    /// iPad workspace: when set, the editor is hosted inline inside the Notes
    /// panel (no sheet). Cancel/close/save-success call this instead of dismiss().
    var onClose:    (() -> Void)? = nil
    /// Inline draft preservation (NoteDraftStash): content to restore after a re-mount,
    /// and a report of the live draft (nil when clean).
    var restoredDraft: NoteDraftContent? = nil
    var onDraftChange: ((NoteDraftContent?) -> Void)? = nil

    @Environment(\.dismiss) private var envDismiss
    private var isInline: Bool { onClose != nil }
    private func dismiss() { if let onClose { onClose() } else { envDismiss() } }
    /// User-initiated close (X button): prompts first when the draft has unsaved content.
    private func requestClose() {
        switch NoteDraftGuard.decision(dirty: isDirty) {
        case .proceed: dismiss()
        case .confirm: confirmDiscard = true
        }
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject var appState: AppState

    @State private var titleVal    = ""
    @State private var bodyTouched = false
    // Task 20260903-notes-public-repurpose: repurposed from a visibility
    // flag to a group-edit-permission flag -- whether other members of this
    // note's group may edit it, not whether it's visible to them (visibility
    // is now group_id-only). Only meaningful, and only surfaced in the UI,
    // once the note actually has a group (see isGroupNote/editPermissionBadge
    // below).
    @State private var isPublic    = false
    @State private var verseList:  [VerseRef] = []
    @State private var showVersePicker = false
    @State private var showColorPicker = false
    // Unsaved-draft gate (task 20261115-ipad-askai-notegate): Keep editing / Discard.
    @State private var confirmDiscard = false
    @State private var showAccountOverEditor = false
    @State private var isSaving    = false
    @State private var saveErrorMessage: String? = nil
    // Per-note length limit for the caller's plan, read from the server's
    // usage endpoint on appear. nil = unknown (no counter; server still
    // enforces). isSubscribed gates the "Upgrade" line: paid users are
    // already on the top plan.
    @State private var noteCharLimit: Int? = nil
    @State private var isSubscribedPlan: Bool? = nil
    // True full-screen size, measured via a GeometryReader composed with
    // Theme.bgPage.ignoresSafeArea() (see body) — NOT UIScreen.main.bounds.
    // UIScreen.main is deprecated and, confirmed via repeated real-Simulator
    // runs while diagnosing task 20260810-note-editor-save-cancel-overlap-v2,
    // reports the WRONG size in this editor's nested sheet-on-a-sheet
    // presentation context (editing an existing note via NoteDetailView's
    // own .sheet) — it doesn't reliably reflect the actual presenting
    // window/scene's bounds one sheet-nesting level deep. A GeometryReader
    // anchored to Theme.bgPage.ignoresSafeArea(), which visually/verifiably
    // always fills the true device screen in every screenshot captured
    // during that investigation regardless of the nested sheet's own
    // (sometimes ambiguous) size negotiation, gives a size we can trust.
    @State private var measuredScreenSize: CGSize = .zero

    @StateObject private var rtc = RichTextEditorController()
    // Autosave and live group notes (task 20270101-collab-note-editing). In
    // `.legacy` mode nothing here changes the editor.
    @StateObject private var sync = NoteSyncController()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var closing = false
    @State private var notSavedDialog: (title: String, message: String)? = nil
    @State private var confirmDeleteNew = false
    @State private var showOtherVersion = false
    /// A draft kept from when autosave was on, opened with the flag off.
    @State private var leftoverDraft: NoteDraft? = nil
    /// Live editing is off and the editor holds this group note's text from the
    /// device or the live session: Save writes it to that note.
    @State private var heldTarget: NoteDraft? = nil

    @FocusState private var titleFocused: Bool

    var body: some View {
        Group {
            if isInline {
                // Inline in the iPad Notes panel: no NavigationStack. Its opaque
                // system background painted the panel solid black and its size
                // negotiation collapsed the editor to a sliver for notes with
                // real content (task 20261014 bounce 1). Fill the panel and let
                // the dock glass show through.
                editorStack.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // No NavigationStack here either (task 20261207-note-editor-header-overlap).
                // The editor uses no navigation features, and the stack zeroed the top
                // safe area in NoteDetailView's nested full-screen-cover edit: the
                // chrome was laid out at y=0 under the Dynamic Island (measured on an
                // iPhone 17 Pro simulator; without the stack SwiftUI reports the real
                // 62pt inset and lays the screen out in one pass).
                editorStack
            }
        }
        .preferredColorScheme(.dark)
        // Reconciled onto the app-wide shared keyboard-dismiss convention
        // (task 20260831-interaction-polish-conventions) — this was
        // previously a one-off `.scrollDismissesKeyboard(.interactively)` on
        // just the writing ScrollView; that same interactive-drag behavior
        // now comes from the shared modifier (applied here, at the screen
        // root, so it also covers the title TextField) and gains
        // tap-outside-to-dismiss for free, with no change to the existing
        // scroll-to-dismiss feel.
        .dismissesKeyboardOnScrollAndTap()
        .onboardingCoach(surfaces: [.noteEditor])
        .onAppear { populate(); startSync(); OnboardingEngine.shared.report(.noteEditorOpened) }
        .onDisappear {
            appState.unsavedNoteEditorActive = false
            OnboardingEngine.shared.surfaceDismissed(.noteEditor)
            // Inline (iPad), leaving the screen may be a rotation: finalize only on Done.
            sync.close(finalize: !isInline)
        }
        .task { await loadNoteCharLimit() }
        .modifier(NoteSyncLifecycle(
            scenePhase: scenePhase,
            onForeground: { sync.foreground() },
            onBackground: { sync.background() }))
        .onChange(of: titleVal) { _, _ in if sync.mode != .legacy { userChanged() } }
        .onChange(of: sync.autosave?.replacedContent) { _, content in if let content { show(content) } }
        .onChange(of: sync.fellBack) { _, fell in if fell { keepTextAfterFallback() } }
        .onChange(of: sync.isUnsent) { _, unsent in
            if sync.mode != .legacy { appState.unsavedNoteEditorActive = unsent; reportDraft() }
        }
        .confirmationDialog(notSavedDialog?.title ?? "", isPresented: Binding(
            get: { notSavedDialog != nil }, set: { if !$0 { notSavedDialog = nil } }
        ), titleVisibility: .visible) {
            if notSavedDialog?.title == "Not synced yet" {
                Button("Close") { dismiss(finalizing: true) }
                Button("Keep editing", role: .cancel) {}
            } else {
                Button("Keep editing", role: .cancel) {}
                Button("Close") { dismiss(finalizing: true) }
            }
        } message: {
            Text(notSavedDialog?.message ?? "")
        }
        .confirmationDialog(deleteTitle, isPresented: $confirmDeleteNew, titleVisibility: .visible) {
            Button(sync.newDraft?.noteId == nil ? "Discard" : "Delete", role: .destructive) {
                Task { if await sync.discard() { dismiss() } }
            }
            Button("Keep", role: .cancel) {}
        } message: {
            Text(deleteMessage)
        }
        .sheet(isPresented: $showOtherVersion) { otherVersionSheet }
        // Free-plan note cap: shared upgrade prompt above the editor; Subscribe closes the editor.
        // Inline (iPad): the Account sheet shows over the workspace, so the draft stays put.
        // Sheet: closing goes through the same unsaved-draft gate.
        .upgradePrompt(onSubscribe: { if !isInline && !isDirty { dismiss() } })
        // Sheet editor with a draft: the Subscribe notification must not drop it. Hosts skip
        // closing the editor (appState.unsavedNoteEditorActive); the Account opens over it.
        .onReceive(NotificationCenter.default.publisher(for: .fsOpenSubscriptionPlans)) { _ in
            if !isInline && isDirty { showAccountOverEditor = true }
        }
        .sheet(isPresented: $showAccountOverEditor) {
            AccountView().environmentObject(appState)
        }
        .onChange(of: isDirty) { _, dirty in
            appState.unsavedNoteEditorActive = dirty
            reportDraft()
        }
        .onChange(of: draftContent) { _, _ in reportDraft() }
        .interactiveDismissDisabled(isDirty || sync.autosave?.status == .notSaved || sync.live?.status == .notSaved)
        .preference(key: NoteDraftDirtyKey.self, value: isInline && isDirty)
        .confirmationDialog("Discard changes?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard", role: .destructive) { dismiss() }
            Button("Keep editing", role: .cancel) {}
        } message: {
            Text("Your unsaved note will be lost.")
        }
        .alert("Couldn't Save Note", isPresented: Binding(
            get: { saveErrorMessage != nil },
            set: { if !$0 { saveErrorMessage = nil } }
        )) {
            Button("OK") { saveErrorMessage = nil }
        } message: {
            Text(saveErrorMessage ?? "")
        }
    }

    private var editorStack: some View {
            ZStack {
                if isInline {
                    // Inline in the dock panel: no opaque ground, so the panel glass shows.
                    Color.clear
                    .overlay(
                        GeometryReader { geo in
                            Color.clear
                                .onAppear { measuredScreenSize = geo.size }
                                .onChange(of: geo.size) { _, newSize in
                                    measuredScreenSize = newSize
                                }
                        }
                    )

                } else {
                Theme.bgPage.ignoresSafeArea()
                    // Measures the TRUE full-screen size — see
                    // measuredScreenSize's declaration for why this, and not
                    // UIScreen.main.bounds, is the reliable source of truth
                    // here. Theme.bgPage.ignoresSafeArea() is confirmed (via
                    // screenshots taken during this bug's investigation) to
                    // always render edge-to-edge at the real device size,
                    // even in render passes where this editor's own ZStack/
                    // NavigationStack negotiates an ambiguous, smaller size
                    // from the nested sheet presentation — so a
                    // GeometryReader riding along with it sees the correct
                    // size when everything else might not.
                    .overlay(
                        GeometryReader { geo in
                            Color.clear
                                .onAppear { measuredScreenSize = geo.size }
                                .onChange(of: geo.size) { _, newSize in
                                    measuredScreenSize = newSize
                                }
                        }
                    )

                }

                // Warm bloom ground (shared visual language with Dashboard/Chat/Notes).
                if !isInline { RadialGradient(colors: [Color(hex: "#D4922A").opacity(0.20), .clear],
                               center: UnitPoint(x: 0.12, y: 0.16), startRadius: 10, endRadius: 380)
                    .ignoresSafeArea()
                RadialGradient(colors: [Color(hex: "#B8761D").opacity(0.12), .clear],
                               center: UnitPoint(x: 0.92, y: 0.60), startRadius: 10, endRadius: 340)
                    .ignoresSafeArea() }

                VStack(spacing: 0) {
                    // ── Header bar (Option C: ghost-chip Cancel, icon-badge Public;
                    // Save relocated to the bottom-right FAB below) ───────────
                    if sync.mode != .legacy {
                        syncHeader
                    } else {
                    HStack {
                        cancelChip

                        Spacer()

                        if !isReadOnly {
                            // Group_id attachment is decoupled from this
                            // toggle (mirrors the web NoteEditor's
                            // handleSave -- see below): a note opened in a
                            // group context always gets tagged into that
                            // group regardless of this flag, so the control
                            // is hidden (not shown disabled) for a note with
                            // no group, where it would have no one else to
                            // grant edit access to.
                            if isGroupNote {
                                editPermissionBadge
                            }
                        } else {
                            doneChip
                        }
                    }
                    .padding(.horizontal, Theme.spacingMD)
                    .padding(.top, Theme.spacingSM)
                    .padding(.bottom, Theme.spacingXS)
                    }
                    syncBanners
                    // Top clearance comes from the real safe area (see body: no
                    // NavigationStack). Do not pad this row from a measured
                    // preference: the 20261206 self-measuring padding relaid only
                    // this row on a second pass, and the rows below kept their old
                    // frames, so the cancel chip ended up under the format toolbar.

                    // ── Verse bar (mirrors note-editor-verse-bar) ─────────────
                    if !shownVerses.isEmpty || canType {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: Theme.spacingXS) {
                                ForEach(Array(shownVerses.enumerated()), id: \.offset) { _, v in
                                    VerseTag(label: v.label) {
                                        removeVerse(v)
                                    }
                                    .accessibilityLabel("Verse reference: \(v.label). Tap to remove.")
                                }
                                if canType {
                                    Button(action: { openVersePicker() }) {
                                        Text("+ Verse")
                                            .font(.system(size: Theme.fontXS))
                                            .foregroundColor(Theme.gold.opacity(0.70))
                                            .padding(.horizontal, Theme.spacingMD)
                                            .padding(.vertical, 4)
                                            .background(
                                                RoundedRectangle(cornerRadius: 100)
                                                    .fill(Theme.gold.opacity(0.12))
                                            )
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 100)
                                                    .stroke(Theme.gold.opacity(0.35), lineWidth: 1)
                                            )
                                    }
                                    .accessibilityLabel("Attach a Bible verse")
                                }
                            }
                            .padding(.horizontal, Theme.spacingMD)
                            .padding(.vertical, 6)
                        }
                    }

                    // ── Format toolbar ────────────────────────────────────────
                    if canType {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                FormatButton(label: "Bold",      bold: true,           isActive: rtc.isBold)         { rtc.toggleBold() }
                                FormatButton(label: "Italic",    italic: true,         isActive: rtc.isItalic)       { rtc.toggleItalic() }
                                FormatButton(label: "Underline", underline: true,      isActive: rtc.isUnderline)    { rtc.toggleUnderline() }
                                FormatButton(label: "Highlight", highlightStyle: true, isActive: rtc.isHighlight)    { rtc.toggleHighlight() }

                                // Color button: lights up when cursor is in custom-colored text.
                                // Clicking while active resets the color; otherwise opens the picker.
                                FormatButton(label: "Text color", colorBar: true, isActive: rtc.hasCustomColor) {
                                    if rtc.hasCustomColor { rtc.resetColor() }
                                    else { showColorPicker.toggle() }
                                }

                                if showColorPicker {
                                    // Reset to default
                                    Button {
                                        showColorPicker = false
                                        rtc.resetColor()
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundColor(Theme.parchment.opacity(0.50))
                                            .font(.system(size: 24))
                                    }
                                    ForEach(Array(zip(Theme.highlightColors, Theme.highlightHex)), id: \.1) { color, hex in
                                        Button {
                                            showColorPicker = false
                                            rtc.applyTextColor(UIColor(color))
                                        } label: {
                                            Circle()
                                                .fill(color)
                                                .frame(width: 28, height: 28)
                                                .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 1.5))
                                                .shadow(color: color.opacity(0.45), radius: 4, x: 0, y: 2)
                                        }
                                        .transition(.scale.combined(with: .opacity))
                                        .accessibilityLabel("Apply \(hex) color")
                                    }
                                }
                            }
                            .padding(.horizontal, Theme.spacingMD)
                            .padding(.vertical, 10)
                        }
                        .motionAwareAnimation(.spring(response: 0.25), value: showColorPicker, reduceMotion: reduceMotion)
                        .glassCard(cornerRadius: 16)
                        .padding(.horizontal, Theme.spacingMD)
                        .padding(.top, Theme.spacingSM)
                    }

                    if !isReadOnly, let limit = noteCharLimit {
                        charCounter(limit: limit)
                    }

                    // ── Writing area ──────────────────────────────────────────
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: Theme.spacingSM) {
                            // Title
                            if sync.mode == .live {
                                ZStack(alignment: .topLeading) {
                                    Text("Title")
                                        .font(.system(size: Theme.fontDisplayMD, weight: .heavy))
                                        .foregroundColor(Theme.textMuted)
                                        .allowsHitTesting(false)
                                        .accessibilityHidden(true)
                                        .opacity(sync.binding.title.isEmpty ? 1 : 0)
                                    LiveTitleField(binding: sync.binding, isEditable: canType,
                                                   focusOnAppear: note == nil,
                                                   onChange: { titleVal = sync.binding.titleView?.text ?? "" },
                                                   onReturn: { rtc.textView?.becomeFirstResponder() })
                                }
                            } else {
                                TextField("Title", text: $titleVal, axis: .vertical)
                                    .font(.system(size: Theme.fontDisplayMD, weight: .heavy))
                                    .foregroundColor(Theme.parchment)
                                    .focused($titleFocused)
                                    .submitLabel(.next)
                                    .onSubmit { rtc.textView?.becomeFirstResponder() }
                                    .disabled(isReadOnly)
                                    .accessibilityLabel("Note title")
                            }

                            // Body — rich text editor / HTML renderer
                            if isReadOnly {
                                NoteHTMLView(html: note?.text ?? "")
                                    .accessibilityLabel("Note body")
                            } else {
                                ZStack(alignment: .topLeading) {
                                    // Keep Text always in the ZStack so the structure
                                    // never changes — a structural conditional (if/else)
                                    // shifts RichTextEditorView's ZStack position and
                                    // can cause SwiftUI to recreate the UIViewRepresentable,
                                    // calling makeUIView a second time and resetting htmlOutput.
                                    Text("Start writing…")
                                        .font(.system(size: Theme.fontBody))
                                        .foregroundColor(Theme.textMuted)
                                        .padding(.top, 2)
                                        .allowsHitTesting(false)
                                        .opacity(rtc.htmlOutput.isEmpty ? 1 : 0)
                                    RichTextEditorView(
                                        controller:  rtc,
                                        initialHTML: initialEditorHTML,
                                        placeholder: "Start writing…",
                                        isEditable:  sync.editingEnabled
                                    )
                                    .frame(maxWidth: .infinity, minHeight: 220)
                                    .accessibilityLabel("Note body text")
                                }
                            }
                        }
                        // Outer container only — the Text/RichTextEditorView ZStack
                        // above is untouched (same sibling order, no conditional
                        // wrapping it) so SwiftUI never recreates the UIViewRepresentable.
                        .padding(Theme.spacingMD)
                        .noteCardSurface(RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .padding(.horizontal, Theme.spacingMD)
                        .padding(.top, Theme.spacingSM)
                        // Extra bottom space (outside the card) so the last line can
                        // always be scrolled to the top of the visible area — cursor
                        // is never stuck behind the keyboard or at the very bottom.
                        .padding(.bottom, UIScreen.main.bounds.height * 0.55)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                // Save FAB — floats above the writing card, bottom-right,
                // thumb-reachable while scrolling/writing (Option C
                // header-controls doc).
                //
                // Root cause (confirmed via repeated real-Simulator runs,
                // task 20260810-note-editor-save-cancel-overlap-v2): both the
                // original VStack/Spacer + .frame(maxWidth: .infinity, ...)
                // trick AND a follow-up `.overlay(alignment: .bottomTrailing)`
                // on the outer ZStack turned out to be equally unreliable —
                // an overlay still aligns within its BASE view's own resolved
                // size, and when this editor is presented via NoteDetailView's
                // nested sheet-on-a-sheet path (editing an *existing* note),
                // the outer ZStack's size negotiation with the nested sheet
                // is genuinely racy: verified via repeated back-to-back test
                // runs with zero code changes between them, it sometimes
                // resolves to the full screen and sometimes doesn't, so
                // whichever size the ZStack happens to land on that render
                // pass is what any Spacer- or alignment-based technique
                // inherits. A follow-up attempt forcing an explicit
                // `.frame(width: UIScreen.main.bounds.width, height: ...)`
                // was ALSO unreliable — UIScreen.main is deprecated and
                // (confirmed live) doesn't reliably reflect this nested
                // sheet's actual presenting window/scene bounds either.
                // Positioning saveFAB directly with `.position()`, driven by
                // measuredScreenSize (a GeometryReader riding along with
                // Theme.bgPage.ignoresSafeArea() above, which — confirmed via
                // screenshots throughout this investigation — always renders
                // at the true full device size regardless of what the
                // nested sheet negotiates for everything else), sidesteps
                // the whole ambient container-size propagation chain rather
                // than depending on it.
                if !isReadOnly, sync.mode == .legacy, measuredScreenSize != .zero {
                    saveFAB
                        .position(
                            x: measuredScreenSize.width  - saveFABRadius - saveFABMargin,
                            y: measuredScreenSize.height - saveFABRadius - saveFABMargin
                        )
                }

                // ── Verse picker submenu overlay (task 20260921-verse-picker-submenu-style)
                // Floating ZStack layer, same convention as ChatThreadView.swift's
                // `if showSessionsMenu { sessionsMenuOverlay.zIndex(1) }`.
                if sync.accessLost {
                    ZStack {
                        Theme.bgPage.ignoresSafeArea()
                        NoteAccessLostView(recovery: sync.live?.recovery ?? sync.autosave?.recovery, userId: sync.userId,
                                           onRemoved: { sync.live?.discardRecovery() },
                                           onClose: { dismiss() })
                    }
                    .zIndex(2)
                }

                if showVersePicker {
                    versePickerOverlay
                        .zIndex(1)
                }
            }
    }

    // ── Verse picker submenu (task 20260921-verse-picker-submenu-style) ───────
    // Mirrors ChatThreadView.swift's openSessionsMenu/closeSessionsMenu exactly
    // -- same spring-in/ease-out curve, same withMotionAwareAnimation wrapping
    // so reduced-motion users get an immediate, unanimated state flip (and
    // VersePicker's own `.transition` degrades to a plain opacity swap).
    private func openVersePicker() {
        withMotionAwareAnimation(.spring(response: 0.35, dampingFraction: 0.82), reduceMotion: reduceMotion) {
            showVersePicker = true
        }
    }

    private func closeVersePicker() {
        withMotionAwareAnimation(.easeOut(duration: 0.18), reduceMotion: reduceMotion) {
            showVersePicker = false
        }
    }

    private var versePickerOverlay: some View {
        VersePicker(
            onSelect: { book, chapter, verse in
                let ref = VerseRef(book: book, chapter: chapter, verse: verse)
                addVerse(ref)
                closeVersePicker()
            },
            onCancel: { closeVersePicker() },
            reduceMotion: reduceMotion
        )
    }

    // ── Autosave and live notes ─────────────────────────────────────────────

    private var canType: Bool { !isReadOnly && sync.editingEnabled }

    private var shownVerses: [VerseRef] {
        sync.mode == .live
            ? sync.binding.verses.map { VerseRef(book: $0.book, chapter: $0.chapter, verse: $0.verse) }
            : verseList
    }

    private func addVerse(_ v: VerseRef) {
        let verse = CollabVerse(book: v.book, chapter: v.chapter, verse: v.verse)
        if sync.mode == .live {
            guard !sync.binding.verses.contains(verse) else { return }
            sync.binding.verses.append(verse)
            sync.live?.addVerse(verse)
        } else {
            guard !verseList.contains(where: { $0.label == v.label }) else { return }
            verseList.append(v)
        }
        userChanged()
    }

    private func removeVerse(_ v: VerseRef) {
        guard canType else { return }
        if sync.mode == .live {
            let verse = CollabVerse(book: v.book, chapter: v.chapter, verse: v.verse)
            sync.binding.verses.removeAll { $0 == verse }
            sync.live?.removeVerse(verse)
        } else {
            verseList.removeAll { $0.label == v.label }
        }
        userChanged()
    }

    /// The editor's content as it would be sent now.
    private var syncContent: NoteContent {
        let text = rtc.textView?.attributedText
        // Untouched content keeps its stored HTML byte for byte.
        let html = bodyTouched ? (text.map { attributedStringToHTML($0) } ?? rtc.htmlOutput) : initialSyncHTML
        let title = titleVal == "Untitled" && note?.title == "Untitled" ? "" : titleVal
        return NoteContent(title: title, html: html,
                           verses: shownVerses.map { CollabVerse(book: $0.book, chapter: $0.chapter, verse: $0.verse) })
    }

    private var initialSyncHTML: String { sync.autosave?.content.html ?? sync.newDraft?.content.html ?? baselineHTML }

    private func userChanged() {
        sync.changed()
        reportDraft()
    }

    private func startSync() {
        let userId = appState.currentUser?.user_id ?? ""
        let group = note?.group_id ?? groupId
        var mode = NoteSyncMode.decide(
            isReply: note?.is_reply ?? false, isReadOnly: isReadOnly, groupId: group, isNew: note == nil,
            hasRevision: note?.revision != nil,
            liveNotes: appState.capabilities.isEnabled("live_notes"),
            autosave: appState.capabilities.isEnabled("note_autosave"))
        if userId.isEmpty { mode = .legacy }
        let restored = restoredDraft?.syncDraft
        if mode == .legacy {
            // Flag off with a draft left over: shown as unsaved changes, sent only on Save.
            if !isReadOnly, group.isEmpty, let id = noteId,
               let draft = NoteDraftStore.shared.draft(forNote: id, userId: userId), draft.unsent, leftoverDraft == nil {
                leftoverDraft = draft
                titleVal = draft.content.title
                verseList = draft.content.verses.map { VerseRef(book: $0.book, chapter: $0.chapter, verse: $0.verse) }
                DispatchQueue.main.async { rtc.setHTML(draft.content.html) }
            }
            if !isReadOnly, !group.isEmpty, note?.is_reply != true { showHeldText(group: group, userId: userId) }
            return
        }
        sync.current = { syncContent }
        let shown = sync.start(.init(
            note: note, noteId: noteId, groupId: groupId, userId: userId, mode: mode, restored: restored,
            content: NoteContent(title: note?.title == "Untitled" ? "" : (note?.title ?? ""), html: baselineHTML,
                                 verses: verseList.map { CollabVerse(book: $0.book, chapter: $0.chapter, verse: $0.verse) })))
        if titleVal == "Untitled" { titleVal = "" }
        sync.binding.controller = rtc
        if mode == .live {
            sync.undo.disableUndoRegistration()
            rtc.liveUndo = sync.undo
        }
        rtc.onUserEdit = {
            bodyTouched = true
            if mode == .live { sync.binding.bodyChanged() }
            userChanged()
        }
        if let shown, !shown.content.isEmpty { show(shown.content) }
    }

    /// Live editing is off: group text still only on this device is shown as
    /// unsaved changes, so it is never stranded. Sent only on Save.
    private func showHeldText(group: String, userId: String) {
        guard heldTarget == nil else { return }
        if let restored = restoredDraft?.syncDraft {
            if restored.noteId != nil { heldTarget = restored }
            return
        }
        guard note != nil, let id = noteId else { return }
        let store = NoteDraftStore.shared
        let draft = store.draft(forNote: id, userId: userId)
        var content = draft.flatMap { $0.unsent && !$0.content.isEmpty ? $0.content : nil }
        if let pending = store.pending(id, userId: userId),
           let document = try? CollabDocument(bundle: NoteSyncEnvironment.bundleSource, clientID: pending.clientId),
           (try? document.apply(pending.state)) != nil {
            content = NoteContent(title: document.title, html: document.body.html, verses: document.verses)
        }
        guard let content else { return }
        heldTarget = NoteDraft(key: draft?.key ?? id, noteId: id, groupId: group)
        show(content)
        bodyTouched = true
    }

    /// The text view already holds the text; only the other fields move over.
    private func keepTextAfterFallback() {
        titleVal = sync.binding.titleView?.text ?? titleVal
        verseList = sync.binding.verses.map { VerseRef(book: $0.book, chapter: $0.chapter, verse: $0.verse) }
        isPublic = sync.fallbackPublic ?? sync.newDraft?.isPublic ?? note?.public ?? isPublic
        bodyTouched = true
        rtc.liveUndo = nil
        rtc.onUserEdit = nil
        if rtc.textView != nil { rtc.htmlOutput = rtc.currentHTML() }
        if let id = sync.fallbackNoteId {
            heldTarget = NoteDraft(key: sync.newDraft?.key ?? id, noteId: id,
                                   groupId: note?.group_id ?? groupId, isPublic: isPublic)
        }
        reportDraft()
    }

    /// Saves to the note the text belongs to (the parent only knows the note it
    /// opened, and a new live note already exists on the server).
    private func saveHeld(_ saved: FSNote, to target: NoteDraft) {
        guard let id = target.noteId else { return }
        let userId = appState.currentUser?.user_id ?? ""
        Task {
            do {
                _ = try await appState.service.saveNote(saved, editingId: id, userId: userId)
                let store = NoteDraftStore.shared
                store.removePending(id, userId: userId)
                store.removeDraft(target.key, userId: userId)
                NoteSyncEvent(noteId: id,
                              content: NoteContent(title: saved.title, html: saved.text,
                                                   verses: verseList.map { CollabVerse(book: $0.book, chapter: $0.chapter, verse: $0.verse) }),
                              groupId: saved.group_id, isPublic: saved.public,
                              authorUsername: appState.currentUser?.username ?? "").post()
                isSaving = false
                dismiss()
            } catch {
                isSaving = false
                if !UpgradePromptCenter.shared.present(for: error) { saveErrorMessage = error.localizedDescription }
            }
        }
    }

    /// Puts stored or newer content into the fields without counting it as an edit.
    private func show(_ content: NoteContent) {
        titleVal = content.title
        verseList = content.verses.map { VerseRef(book: $0.book, chapter: $0.chapter, verse: $0.verse) }
        bodyTouched = false
        DispatchQueue.main.async {
            // A conflict copy or refresh must not move the caret.
            let selection = rtc.textView?.selectedRange
            rtc.setHTML(content.html)
            if let view = rtc.textView, let selection {
                let length = view.textStorage.length
                let start = min(selection.location, length)
                view.selectedRange = NSRange(location: start, length: min(selection.length, length - start))
            }
            sync.binding.titleView?.text = content.title
        }
    }

    private func dismiss(finalizing: Bool) {
        sync.close(finalize: finalizing)
        dismiss()
    }

    private func finish() {
        guard !closing else { return }
        closing = true
        Task {
            let question = await sync.done()
            closing = false
            if let question {
                if let counts = sync.autosave?.weeklyLimited == true ? sync.autosave?.weeklyCounts : sync.weeklyCounts {
                    UpgradePromptCenter.shared.present(for: AppError.limitReached(resource: "notes", used: counts.used, limit: counts.limit))
                }
                notSavedDialog = question
            } else {
                OnboardingEngine.shared.report(.noteSaved)
                dismiss(finalizing: true)
            }
        }
    }

    private var statusInfo: NoteStatusInfo? {
        switch sync.mode {
        case .legacy: return nil
        case .autosave: return sync.autosave.flatMap { NoteStatusInfo($0.status) }
        case .live:
            if let status = sync.createStatus { return NoteStatusInfo(status) }
            // A new note shows "Saving…" until the live session has everything.
            if sync.createdHere, sync.live?.everSynced != true {
                return sync.newDraft?.unsent == true ? .saving : nil
            }
            return sync.live.map { NoteStatusInfo($0.status) }
        }
    }

    private var maxFaces: Int { sizeClass == .regular ? 3 : 2 }

    private var showsDiscard: Bool {
        sync.mode == .live && sync.createdHere && sync.newDraft != nil
            && !(syncContent.title.isEmpty && syncContent.html.isEmpty && syncContent.verses.isEmpty
                 && sync.live?.document.body.isEmpty != false)
    }

    private var syncHeader: some View {
        VStack(spacing: 2) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Theme.spacingSM) {
                    NoteStatusLabel(info: statusInfo)
                    Spacer(minLength: 4)
                    headerControls
                }
                // Large type: the status takes its own line before a target shrinks.
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: Theme.spacingSM) { Spacer(minLength: 0); headerControls }
                    NoteStatusLabel(info: statusInfo)
                }
            }
        }
        .padding(.horizontal, Theme.spacingMD)
        .padding(.top, Theme.spacingSM)
        .padding(.bottom, Theme.spacingXS)
        .overlay(alignment: .bottomTrailing) {
            PresencePill(pill: sync.live?.pill)
                .padding(.trailing, Theme.spacingMD)
                .offset(y: 34)
        }
        .zIndex(1)
    }

    @ViewBuilder private var headerControls: some View {
        if let live = sync.live {
            PresenceFaces(people: live.people, arrivedRef: live.arrivedRef, maxFaces: maxFaces)
        }
        if sync.mode == .live && sync.isOwner {
            ownerToggle
        }
        if showsDiscard {
            Button { confirmDeleteNew = true } label: {
                Image(systemName: "trash")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Theme.textSecondary)
                    .frame(width: 44, height: 44)
            }
            .disabled(sync.newDraft?.noteId != nil && (statusInfo == .offline || statusInfo == .reconnecting))
            .accessibilityLabel("Discard note")
            .accessibilityHint(statusInfo == .offline ? "Needs a connection" : "")
        }
        Button(action: finish) {
            ZStack {
                if closing { ProgressView().tint(Theme.gold) }
                else {
                    Image(systemName: "checkmark").font(.system(size: 14, weight: .semibold)).foregroundColor(Theme.gold)
                }
            }
            .frame(width: 48, height: 36)
            .background(Capsule().fill(Theme.parchment.opacity(0.06)))
            .overlay(Capsule().stroke(Theme.parchment.opacity(0.12), lineWidth: 1))
            .frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel("Done")
    }

    /// Owner only, takes effect at once. Icon only on iPhone while others are here.
    private var ownerToggle: some View {
        let isOn = sync.isPublic
        let compact = sizeClass != .regular && sync.live?.people.isEmpty == false
        let offline = statusInfo == .offline || statusInfo == .reconnecting
        // Before the note exists this is a local choice.
        let needsConnection = sync.newDraft?.noteId != nil || !sync.createdHere
        return Button { sync.setPublic(!isOn) } label: {
            HStack(spacing: 6) {
                if sync.live?.settingPublic == true { ProgressView().controlSize(.mini).tint(Theme.gold) }
                else { Image(systemName: isOn ? "pencil" : "lock").font(.system(size: 12, weight: .semibold)) }
                if !compact { Text(isOn ? "Group Can Edit" : "Owner Only").font(.system(size: Theme.fontXS)).lineLimit(1).fixedSize() }
            }
            .foregroundColor(Theme.textGoldMuted)
            .padding(.horizontal, compact ? 0 : Theme.spacingMD)
            .frame(minWidth: compact ? 36 : nil, minHeight: 36)
            .background(Capsule().fill(Theme.parchment.opacity(0.06)))
            .overlay(Capsule().stroke(Theme.parchment.opacity(0.12), lineWidth: 1))
            .frame(minWidth: 44, minHeight: 44)
        }
        .disabled(sync.live?.settingPublic == true || (needsConnection && (offline || sync.live?.everSynced != true)))
        .accessibilityLabel(isOn
            ? "Other members of this group can edit this note. Tap to make it owner-only."
            : "Only you can edit this note. Tap to allow other group members to edit it.")
        .accessibilityHint(needsConnection && offline ? "Needs a connection" : "")
    }

    @ViewBuilder private var syncBanners: some View {
        if heldTarget != nil, sync.mode == .legacy {
            NoteSyncBanner(text: "Live editing is off. Your changes are not synced yet. Tap Save to keep them.")
        }
        if let autosave = sync.autosave {
            if autosave.conflictNotice {
                NoteSyncBanner(text: "This note changed on another device. Your version is saved as a copy.",
                               actionTitle: "View other version", action: { showOtherVersion = true },
                               onDismiss: { autosave.dismissConflict() })
            }
            if let banner = autosave.banner {
                NoteSyncBanner(text: banner, actionTitle: autosave.weeklyLimited ? "See plans" : nil,
                               action: { NotificationCenter.default.post(name: .fsOpenSubscriptionPlans, object: nil) })
            }
            if let recovery = autosave.recovery, !autosave.accessLost, !recovery.text.isEmpty {
                NoteRecoveryCard(recovery: recovery, userId: sync.userId) { dismiss() }
            }
        }
        if sync.mode == .live {
            if let banner = liveBanner {
                NoteSyncBanner(text: banner, actionTitle: sync.weeklyCounts != nil ? "See plans" : nil,
                               action: { NotificationCenter.default.post(name: .fsOpenSubscriptionPlans, object: nil) })
            }
            if let recovery = sync.live?.recovery, sync.live?.ended != .accessLost {
                NoteRecoveryCard(recovery: recovery, userId: sync.userId) { sync.live?.discardRecovery() }
            }
        }
    }

    private var liveBanner: String? {
        if let banner = sync.createBanner { return banner }
        guard let live = sync.live else { return nil }
        if live.ended == .outdated { return "Update FellowScript to edit this shared note. Your changes are kept on this device." }
        if live.ended == .signedOut { return "Sign in again to keep editing. Your changes are kept on this device." }
        if let refusal = live.refusal { return refusal }
        if let error = live.publicError { return error }
        if live.everSynced, !live.canEdit { return "The owner turned off group editing." }
        if live.status == .offline {
            if !live.everSynced { return "You can read this note. Editing starts when you reconnect." }
            return live.isUnacked
                ? "You're offline. Changes are kept on this device and will sync when you reconnect."
                : "You're offline. This note may be out of date."
        }
        return live.notice
    }

    private var deleteTitle: String { sync.newDraft?.noteId == nil ? "Discard this draft?" : "Delete this note?" }
    private var deleteMessage: String {
        guard sync.newDraft?.noteId != nil else { return "Your text will be lost." }
        if let person = sync.live?.people.first {
            return "\(person.username) is here now. Deleting removes it for everyone."
        }
        return "It will be removed for everyone in your group."
    }

    private var otherVersionSheet: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.spacingMD) {
                Text("Other version")
                    .font(.inter(Theme.fontXS)).foregroundColor(Theme.textSecondary)
                Text(sync.autosave?.otherVersion?.title ?? "")
                    .font(.system(size: Theme.fontDisplayMD, weight: .heavy)).foregroundColor(Theme.parchment)
                NoteHTMLView(html: sync.autosave?.otherVersion?.html ?? "")
                Button("Close") { showOtherVersion = false }
                    .font(.inter(Theme.fontSM, weight: .semibold)).foregroundColor(Theme.gold)
                    .frame(minHeight: 44)
            }
            .padding(Theme.spacingLG)
        }
        .warmBloomBackground()
        .preferredColorScheme(.dark)
    }

    // ── Header controls (Option C — ghost-chip Cancel, icon-badge Public,
    // top-trailing Done chip in read-only mode; Save FAB defined below) ────────
    private var cancelChip: some View {
        Button(action: { requestClose() }) {
            Image(systemName: "xmark")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(Theme.textSecondary)
                .frame(width: 36, height: 36)
                .background(Capsule().fill(Theme.parchment.opacity(0.06)))
                .overlay(Capsule().stroke(Theme.parchment.opacity(0.12), lineWidth: 1))
        }
        .accessibilityLabel("Cancel and discard changes")
    }

    // Whether this note has (or, for a new note, will have -- see handleSave)
    // a group attached. Drives whether the edit-permission control below is
    // shown at all: a personal note has no other group member who could
    // edit it, regardless of `isPublic`.
    private var isGroupNote: Bool { !(note?.group_id ?? groupId).isEmpty }

    // Relabeled from the old visibility "Public"/"Private" badge (task
    // 20260903-notes-public-repurpose): `isPublic` now means "other group
    // members may edit this note," not "visible to them" -- visibility is
    // group_id-only. Mirrors the web NoteEditor's "Allow group to edit" Switch.
    private var editPermissionBadge: some View {
        Button(action: { isPublic.toggle() }) {
            HStack(spacing: 6) {
                Image(systemName: isPublic ? "pencil" : "lock")
                    .font(.system(size: 12, weight: .semibold))
                Text(isPublic ? "Group Can Edit" : "Owner Only")
                    .font(.system(size: Theme.fontXS))
            }
            .foregroundColor(Theme.textGoldMuted)
            .padding(.horizontal, Theme.spacingMD)
            .padding(.vertical, 8)
            .background(Capsule().fill(Theme.parchment.opacity(0.06)))
            .overlay(Capsule().stroke(Theme.parchment.opacity(0.12), lineWidth: 1))
        }
        .accessibilityLabel(isPublic
            ? "Other members of this group can edit this note. Tap to make it owner-only."
            : "Only you can edit this note. Tap to allow other group members to edit it.")
    }

    private var doneChip: some View {
        Button(action: { dismiss() }) {
            Image(systemName: "checkmark")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(Theme.gold)
                .frame(width: 36, height: 36)
                .background(Capsule().fill(Theme.parchment.opacity(0.06)))
                .overlay(Capsule().stroke(Theme.parchment.opacity(0.12), lineWidth: 1))
        }
        .accessibilityLabel("Done")
    }

    // Circle diameter is 48pt (radius 24) and its intended margin from the
    // screen's trailing/bottom edge is 18pt — used both by saveFAB's own
    // .frame(width:height:) below and by body's explicit
    // .position(x:y:) call, which replaced the .padding(.trailing/.bottom)
    // this view used to carry (padding doesn't compose with an absolute
    // .position() the same way, so the margin now lives here as shared
    // constants instead).
    private let saveFABRadius: CGFloat = 24
    private let saveFABMargin: CGFloat = 18

    private var saveFAB: some View {
        Button(action: handleSave) {
            ZStack {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [Color(hex: "#EDAB3C"), Color(hex: "#D4922A"), Color(hex: "#B8761D")],
                            startPoint: .topLeading, endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: saveFABRadius * 2, height: saveFABRadius * 2)
                    .shadow(color: .black.opacity(0.4), radius: 10, x: 0, y: 6)
                if isSaving {
                    ProgressView().tint(.white)
                } else {
                    Image(systemName: "checkmark")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundColor(Color(hex: "#24170A"))
                }
            }
        }
        .disabled(isSaving || saveBlocked)
        .opacity(saveBlocked ? 0.45 : 1)
        .accessibilityLabel("Save note")
        .accessibilityHint(saveBlocked ? "Disabled: the note is over the character limit" : "")
    }

    // ── Helpers ───────────────────────────────────────────────────────────────
    private static func verseRefs(of n: FSNote) -> [VerseRef] {
        n.verses.compactMap { components -> VerseRef? in
            guard components.count >= 3 else { return nil }
            let book = components[0].asString
            let ch   = components[1].asInt ?? 0
            let vs   = components[2].asInt ?? 0
            return VerseRef(book: book, chapter: ch, verse: vs)
        }
    }

    // ── Unsaved-draft tracking ────────────────────────────────────────────────
    // Baseline is derived from the init inputs (never from @State), so it is the
    // saved note, or for a new note the empty state / untouched verse prefill.
    private var baselineHTML: String { note?.text ?? initialBodyHTML }
    /// What the rich-text view is seeded with: the restored draft, else the baseline.
    private var initialEditorHTML: String { restoredDraft?.bodyHTML ?? baselineHTML }
    private var baselineSnapshot: NoteDraftSnapshot {
        let verses: [VerseRef] = note.map { Self.verseRefs(of: $0) } ?? (initialVerse.map { [$0] } ?? [])
        return NoteDraftGuard.snapshot(title: note?.title ?? "", bodyHTML: baselineHTML,
                                       verses: verses.map(\.label), isPublic: note?.public ?? false)
    }
    private var currentSnapshot: NoteDraftSnapshot {
        // Tracked HTML is empty until the rich-text view publishes. Non-empty text
        // view with nothing published yet means untouched initial content.
        let live = rtc.htmlOutput
        let html = !live.isEmpty ? live : ((rtc.textView?.text ?? "").isEmpty ? "" : initialEditorHTML)
        return NoteDraftGuard.snapshot(title: titleVal, bodyHTML: html,
                                       verses: verseList.map(\.label), isPublic: isPublic)
    }
    /// Exactly what the user has typed (raw title/HTML), for NoteDraftStash.
    private var draftContent: NoteDraftContent {
        let live = rtc.htmlOutput
        let html = !live.isEmpty ? live : ((rtc.textView?.text ?? "").isEmpty ? "" : initialEditorHTML)
        return NoteDraftContent(title: titleVal, bodyHTML: html,
                                verses: verseList.map { NoteDraftVerse(book: $0.book, chapter: $0.chapter, verse: $0.verse) },
                                isPublic: isPublic)
    }
    private func reportDraft() {
        guard isInline else { return }
        if sync.mode != .legacy {
            // Carried across a rotation even when saved, so the same note stays open.
            guard let stash = sync.stash, !stash.content.isEmpty || stash.noteId != nil else { onDraftChange?(nil); return }
            var content = draftContent
            content.syncDraft = stash
            onDraftChange?(content)
            return
        }
        var content = draftContent
        content.syncDraft = heldTarget
        onDraftChange?(isDirty ? content : nil)
    }
    /// Read-only views and a save in flight never prompt.
    private var isDirty: Bool {
        // Autosaved and live notes are already on the device: never a discard prompt.
        !isReadOnly && !isSaving && sync.mode == .legacy
            && NoteDraftGuard.isDirty(baseline: baselineSnapshot, current: currentSnapshot)
    }

    private func populate() {
        if let n = note {
            titleVal  = n.title
            isPublic  = n.public
            verseList = Self.verseRefs(of: n)
            // Body text is loaded by RichTextEditorView(initialHTML:) in makeUIView —
            // no async dispatch needed.
        } else {
            if let v = initialVerse { verseList = [v] }
            titleFocused = true
        }
        // Re-mount after a rotation: put back exactly what the user had typed.
        if let r = restoredDraft {
            bodyTouched = true
            titleVal  = r.title
            isPublic  = r.isPublic
            verseList = r.verses.map { VerseRef(book: $0.book, chapter: $0.chapter, verse: $0.verse) }
        }
    }

    // ── Length counter ────────────────────────────────────────────────────────
    private var originalCharCount: Int { NoteLength.count(note?.text ?? "") }

    /// Length of the body as it will be sent. Empty tracked HTML with a
    /// non-empty text view means "not published yet", so fall back to the
    /// stored text; a truly emptied editor counts as 0.
    private var currentHTMLForCount: String {
        let live = rtc.htmlOutput
        if !live.isEmpty { return live }
        return (rtc.textView?.text ?? "").isEmpty ? "" : (note?.text ?? "")
    }
    private var currentCharCount: Int { NoteLength.count(currentHTMLForCount) }

    private var saveBlocked: Bool {
        NoteLength.isSaveBlocked(count: currentCharCount, limit: noteCharLimit,
                                 originalCount: originalCharCount, isEdit: noteId != nil && note != nil)
    }

    @ViewBuilder
    private func charCounter(limit: Int) -> some View {
        let count = currentCharCount
        let state = NoteLength.state(count: count, limit: limit)
        let words = NoteLength.approxWords(currentHTMLForCount)
        let blocked = saveBlocked
        let summary = "\(NoteLength.format(count)) / \(NoteLength.format(limit)) characters (~\(NoteLength.format(words)) words)"
        let detail: String = {
            switch state {
            case .ok:   return ""
            case .warn: return "Approaching the limit."
            case .over:
                let over = NoteLength.format(count - limit)
                let base = blocked || sync.mode != .legacy ? "\(over) characters over. Shorten your note to save. Your text is kept."
                                   : "\(over) characters over. Saving is allowed only if you shorten it."
                return isSubscribedPlan == false ? base + " Upgrade for a higher limit." : base
            }
        }()
        let tint: Color = state == .over ? Theme.error : (state == .warn ? Theme.gold : Theme.textSecondary)
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if state != .ok {
                Image(systemName: state == .over ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(summary)
                if !detail.isEmpty { Text(detail) }
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 12))
        .foregroundColor(tint)
        .padding(.horizontal, Theme.spacingMD)
        .padding(.top, Theme.spacingSM)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(detail.isEmpty ? summary : "\(summary). \(detail)")
        .onChange(of: state) { _, newState in
            // Announce only when the state changes, not on every keystroke.
            if newState != .ok, UIAccessibility.isVoiceOverRunning {
                UIAccessibility.post(notification: .announcement, argument: detail)
            }
        }
    }

    private func loadNoteCharLimit() async {
        guard !isReadOnly, let uid = appState.currentUser?.user_id else { return }
        do {
            if let usage = try await appState.service.fetchUsage(userId: uid),
               let nc = usage.note_chars, nc.limit > 0 {
                noteCharLimit = nc.limit
                sync.autosave?.charLimit = nc.limit
                isSubscribedPlan = usage.subscribed
            }
        } catch {
            // Best effort: without the limit there is simply no counter; the
            // server still enforces and a 403 surfaces in the save alert.
            print("[NoteEditor] could not load note length limit: \(error)")
        }
    }

    private func handleSave() {
        guard !saveBlocked else { return }
        isSaving = true
        // Prefer live UITextView content; fall back to tracked @Published value,
        // then original note text — defense against transient empty-string conditions.
        let liveHTML    = rtc.currentHTML()
        let trackedHTML = rtc.htmlOutput
        let tvText      = rtc.textView?.text ?? ""
        let html: String
        if !liveHTML.isEmpty {
            html = liveHTML
        } else if !trackedHTML.isEmpty {
            html = trackedHTML
        } else if !tvText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Plain-text fallback when HTML conversion fails entirely
            html = tvText
                .replacingOccurrences(of: "\u{2029}", with: "<br>")
                .replacingOccurrences(of: "\u{2028}", with: "<br>")
                .replacingOccurrences(of: "\r\n", with: "<br>")
                .replacingOccurrences(of: "\r", with: "<br>")
                .replacingOccurrences(of: "\n", with: "<br>")
        } else {
            html = note?.text ?? ""
        }
        print("[Save] liveHTML.count=\(liveHTML.count) trackedHTML.count=\(trackedHTML.count) tvText.count=\(tvText.count) → html.count=\(html.count) html.prefix=\(html.prefix(80))")
        // Preserve the original note's immutable metadata so a server-side ownership
        // or type check on is_reply / user / replies doesn't silently discard the edit.
        let originalUser = note?.user ?? ""
        let saved = FSNote(
            id:        noteId ?? UUID().uuidString,
            user:      originalUser.isEmpty ? (appState.currentUser?.user_id ?? "") : originalUser,
            title:     titleVal.isEmpty ? "Untitled" : titleVal,
            text:      html,
            public:    isPublic,
            // Already decoupled from `isPublic` (task 20260903-notes-public-
            // repurpose): group attachment is its own decision -- a note
            // opened in a group context (`groupId`) always gets tagged into
            // that group, or keeps its own existing group_id when editing,
            // regardless of the edit-permission toggle above. Mirrors the
            // web NoteEditor's equivalent handleSave decoupling.
            group_id:  note?.group_id ?? groupId,
            is_reply:  note?.is_reply ?? false,
            timestamp: ISO8601DateFormatter().string(from: Date()),
            verses:    verseList.map { [.string($0.book), .int($0.chapter), .int($0.verse)] },
            replies:   note?.replies ?? []
        )
        if var draft = leftoverDraft {
            // The draft has its own base revision: a newer server copy is kept too.
            draft.content = NoteContent(title: titleVal, html: html,
                                        verses: verseList.map { CollabVerse(book: $0.book, chapter: $0.chapter, verse: $0.verse) })
            draft.unsent = true
            let userId = appState.currentUser?.user_id ?? ""
            NoteDraftStore.shared.save(draft, userId: userId)
            Task {
                await NoteAutosaveSession.flushStored(draft, userId: userId, api: NoteSyncEnvironment.api, store: .shared)
                isSaving = false
                if NoteDraftStore.shared.draft(forNote: noteId ?? "", userId: userId)?.unsent == true {
                    saveErrorMessage = "Couldn't save. Your draft is kept on this device."
                } else {
                    dismiss()
                }
            }
            return
        }
        if let target = heldTarget {
            saveHeld(saved, to: target)
            return
        }
        Task {
            let errorMessage = await onSave?(saved)
            isSaving = false
            if errorMessage == PlanBlock.handledMarker {
                // Upgrade prompt already shown (Free-plan block); keep the draft open.
            } else if let errorMessage {
                saveErrorMessage = errorMessage
            } else {
                // A kept draft opened with autosave off is now saved.
                if let draft = restoredDraft?.syncDraft {
                    NoteDraftStore.shared.removeDraft(draft.key, userId: appState.currentUser?.user_id ?? "")
                }
                dismiss()
            }
        }
    }
}

/// Foreground, background and network return for an open editor.
private struct NoteSyncLifecycle: ViewModifier {
    let scenePhase: ScenePhase
    let onForeground: () -> Void
    let onBackground: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { onForeground() }
                if phase == .background { onBackground() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NoteSyncCenter.networkReturned)) { _ in onForeground() }
    }
}

// ── Verse tag (mirrors .note-verse-tag) ───────────────────────────────────────
struct VerseTag: View {
    let label:    String
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.verseRef(Theme.fontXS))
                .foregroundColor(Theme.gold)
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(Theme.gold.opacity(0.55))
            }
        }
        .padding(.horizontal, Theme.spacingMD)
        .padding(.vertical, 4)
        .background(Theme.gold.opacity(0.10))
        .clipShape(Capsule())
        .overlay(
            Capsule().strokeBorder(
                LinearGradient(
                    colors: [Color.white.opacity(0.20), Theme.gold.opacity(0.12)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                ),
                lineWidth: 1
            )
        )
    }
}

// ── Format button (mirrors FmtBtn) ────────────────────────────────────────────
struct FormatButton: View {
    let label:          String
    var bold:           Bool = false
    var italic:         Bool = false
    var underline:      Bool = false
    var highlightStyle: Bool = false
    var colorBar:       Bool = false
    var isActive:       Bool = false
    let action:         () -> Void

    private var symbol: String {
        if bold           { return "bold" }
        if italic         { return "italic" }
        if underline      { return "underline" }
        if highlightStyle { return "highlighter" }
        if colorBar       { return "paintpalette" }
        return "textformat"
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: isActive ? .semibold : .medium))
                .frame(width: 46, height: 42)
                .foregroundColor(isActive ? Theme.gold : Theme.parchment.opacity(0.82))
                .background(isActive ? Theme.gold.opacity(0.22) : Theme.gold.opacity(0.10))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(
                            isActive ? Theme.gold.opacity(0.65) : Theme.borderGoldDim,
                            lineWidth: 1
                        )
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

// ── Verse picker submenu (inline book/chapter/verse selection) ────────────────
// Ember Glass restyle (task 20260921-verse-picker-submenu-style): matches
// ChatThreadView.swift's sessionsMenuOverlay/sessionsMenuCard treatment --
// a Color.clear tap-to-dismiss scrim (mirrors the CURRENT shipped
// sessionsMenuOverlay backdrop from task 20260920-sessions-menu-background-blur,
// not the full-bleed .ultraThinMaterial fill that pattern started with) behind
// a floating .regularMaterial card with topEdgeHighlight, gold accents, and a
// capsule "Add" action -- in place of the old NavigationStack + Form + opaque
// system Picker rows presented via `.sheet`.
//
// Presentation moved from `.sheet(isPresented:)` to an inline conditional
// overlay in NoteEditorView's own ZStack (see `showVersePicker`/
// `openVersePicker()`/`closeVersePicker()`/`versePickerOverlay` below) because
// only that structure lets open/close use the same `withMotionAwareAnimation`
// + reduced-motion-aware `.transition` pattern sessionsMenuOverlay uses -- a
// `.sheet`'s own present/dismiss animation is UIKit-driven and can't be
// customized to match. `@Environment(\.dismiss)` no longer applies (this is
// no longer a genuine presentation), so cancel/close/add all go through the
// `onCancel`/`onSelect` closures instead.
//
// The three system Picker wheels are kept as-is (fastest, lowest-risk per the
// intake spec's own open question) -- they render fine on the translucent
// card and aren't visually incompatible with the glass treatment.
struct VersePicker: View {
    let onSelect: (String, Int, Int) -> Void
    let onCancel: () -> Void
    let reduceMotion: Bool

    @State private var selectedBook    = "John"
    @State private var selectedChapter = 1
    @State private var selectedVerse   = 1

    var body: some View {
        ZStack {
            Color.clear
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { onCancel() }
                .accessibilityLabel("Close verse picker")
                .accessibilityAddTraits(.isButton)

            VStack {
                Spacer()
                card
                    .padding(.horizontal, Theme.spacingMD)
                Spacer()
            }
        }
        .transition(
            reduceMotion
                ? .opacity
                : .asymmetric(
                    insertion: .scale(scale: 0.9, anchor: .center).combined(with: .opacity),
                    removal: .opacity
                )
        )
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: Theme.spacingSM) {
            HStack {
                Text("Attach Verse")
                    .font(.system(size: Theme.fontSM, weight: .bold))
                    .foregroundColor(Theme.parchment)
                Spacer()
                Button(action: onCancel) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(Theme.textGoldMuted)
                        .frame(width: 24, height: 24)
                        .background(Color.white.opacity(0.05))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cancel")
            }

            Rectangle().fill(Theme.borderGoldFaint).frame(height: 1)

            Picker("Book", selection: $selectedBook) {
                ForEach(BibleData.bookNames, id: \.self) { Text($0).tag($0) }
            }
            .pickerStyle(.wheel)

            HStack(spacing: Theme.spacingSM) {
                Picker("Chapter", selection: $selectedChapter) {
                    ForEach(1...max(1, BibleData.sampleChapterCounts[selectedBook] ?? 1), id: \.self) {
                        Text("\($0)").tag($0)
                    }
                }
                .pickerStyle(.wheel)

                Picker("Verse", selection: $selectedVerse) {
                    ForEach(1...50, id: \.self) { Text("\($0)").tag($0) }
                }
                .pickerStyle(.wheel)
            }

            Button {
                onSelect(selectedBook, selectedChapter, selectedVerse)
            } label: {
                Text("Add")
                    .font(.system(size: Theme.fontSM, weight: .bold))
                    .foregroundColor(Theme.ink)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Theme.goldGradient)
                    .clipShape(Capsule())
                    .topEdgeHighlight(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Add verse")
        }
        .padding(Theme.spacingMD)
        .frame(maxWidth: 340)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusXL))
        .overlay(RoundedRectangle(cornerRadius: Theme.radiusXL).stroke(Theme.borderGoldDim, lineWidth: 1))
        .topEdgeHighlight(RoundedRectangle(cornerRadius: Theme.radiusXL))
        .accessibilityElement(children: .contain)
    }
}
