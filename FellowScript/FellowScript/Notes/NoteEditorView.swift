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

    // Extra top padding when the presented editor's reported safe area is
    // smaller than the status bar / Dynamic Island (see NoteEditorChrome.swift).
    @State private var topInsetShortfall: CGFloat = 0

    @StateObject private var rtc = RichTextEditorController()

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
                NavigationStack { editorStack }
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
        .onAppear { populate(); OnboardingEngine.shared.report(.noteEditorOpened) }
        .onDisappear {
            appState.unsavedNoteEditorActive = false
            OnboardingEngine.shared.surfaceDismissed(.noteEditor)
        }
        .task { await loadNoteCharLimit() }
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
        .interactiveDismissDisabled(isDirty)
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
                    .padding(.top, Theme.spacingSM + topInsetShortfall)
                    .padding(.bottom, Theme.spacingSM)

                    // ── Verse bar (mirrors note-editor-verse-bar) ─────────────
                    if !verseList.isEmpty || !isReadOnly {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: Theme.spacingXS) {
                                ForEach(Array(verseList.enumerated()), id: \.offset) { i, v in
                                    VerseTag(label: v.label) {
                                        if !isReadOnly { verseList.remove(at: i) }
                                    }
                                    .accessibilityLabel("Verse reference: \(v.label). Tap to remove.")
                                }
                                if !isReadOnly {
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
                                            .noteEditorTapTarget()
                                    }
                                    .accessibilityLabel("Attach a Bible verse")
                                }
                            }
                            .padding(.horizontal, Theme.spacingMD)
                            .padding(.vertical, Theme.spacingSM + 2)
                        }
                    }

                    // ── Format toolbar ────────────────────────────────────────
                    if !isReadOnly {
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
                                            .noteEditorTapTarget()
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
                                                .noteEditorTapTarget()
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
                            TextField("Title", text: $titleVal, axis: .vertical)
                                .font(.system(size: Theme.fontDisplayMD, weight: .heavy))
                                .foregroundColor(Theme.parchment)
                                .focused($titleFocused)
                                .submitLabel(.next)
                                .onSubmit { rtc.textView?.becomeFirstResponder() }
                                .disabled(isReadOnly)
                                .accessibilityLabel("Note title")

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
                                        placeholder: "Start writing…"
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
                        .glassCard(cornerRadius: 20)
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
                if !isReadOnly, measuredScreenSize != .zero {
                    saveFAB
                        .position(
                            x: measuredScreenSize.width  - saveFABRadius - saveFABMargin,
                            y: measuredScreenSize.height - saveFABRadius - saveFABMargin
                        )
                }

                // ── Verse picker submenu overlay (task 20260921-verse-picker-submenu-style)
                // Floating ZStack layer, same convention as ChatThreadView.swift's
                // `if showSessionsMenu { sessionsMenuOverlay.zIndex(1) }`.
                if showVersePicker {
                    versePickerOverlay
                        .zIndex(1)
                }
            }
            .noteEditorTopInsetShortfall($topInsetShortfall)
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
                if !verseList.contains(where: { $0.book == book && $0.chapter == chapter && $0.verse == verse }) {
                    verseList.append(ref)
                }
                closeVersePicker()
            },
            onCancel: { closeVersePicker() },
            reduceMotion: reduceMotion
        )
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
                .noteEditorTapTarget()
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
            .noteEditorTapTarget()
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
                .noteEditorTapTarget()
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
        onDraftChange?(isDirty ? draftContent : nil)
    }
    /// Read-only views and a save in flight never prompt.
    private var isDirty: Bool {
        !isReadOnly && !isSaving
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
                let base = blocked ? "\(over) characters over. Shorten your note to save. Your text is kept."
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
        Task {
            let errorMessage = await onSave?(saved)
            isSaving = false
            if errorMessage == PlanBlock.handledMarker {
                // Upgrade prompt already shown (Free-plan block); keep the draft open.
            } else if let errorMessage {
                saveErrorMessage = errorMessage
            } else {
                dismiss()
            }
        }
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
                    // 44pt hit area; negative padding keeps the chip's
                    // visual size. No clipShape on the chip (it would clip
                    // hit-testing), so the fill is a Capsule background.
                    .frame(width: 32, height: noteEditorMinTapTarget)
                    .contentShape(Rectangle())
                    .padding(.vertical, -((noteEditorMinTapTarget - 16) / 2))
                    .padding(.trailing, -10)
            }
        }
        .padding(.leading, Theme.spacingMD)
        .padding(.trailing, Theme.spacingMD)
        .padding(.vertical, 4)
        .background(Capsule().fill(Theme.gold.opacity(0.10)))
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
                .frame(width: 46, height: noteEditorMinTapTarget)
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
