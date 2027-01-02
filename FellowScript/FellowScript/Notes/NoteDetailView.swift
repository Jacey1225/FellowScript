// NoteDetailView.swift — the note-detail read sheet, design F "One Passage"
// (task 20261223-note-viewer-one-passage): large serif, one section per page,
// bottom Listen bar; plus the group-note-only replies section on the last page.
// The page model is NotePages.swift, the presentational pieces NotePageViews.swift.
// Split out of NotesListView.swift (readability #6, 20260904-frontend-arch-sweep).

import SwiftUI

// ── Note detail sheet ─────────────────────────────────────────────────────────
struct NoteDetailView: View {
    let note:   FSNote
    /// `live_notes` is on: a group note on this page follows edits as they happen.
    var liveEnabled: Bool               = false
    @StateObject private var reader = LiveNoteReader()
    /// The note as it is now (autosaved or live), else the copy it was opened with.
    private var shown: FSNote { reader.note ?? note }

    // ── Reply data-layer wiring (task 20260828-note-reply-continuation-ios) ──
    // Defaulted (not required) so every existing call site/test that only
    // supplies note+onSave keeps compiling unchanged — in particular
    // NoteDetailViewDirectionBTests, which hosts this view directly via
    // ViewHosting with no AppState in the environment. Deliberately plain
    // stored properties rather than @EnvironmentObject var appState: AppState
    // for the same reason, mirroring the existing
    // BlockedUsersView(userId:service:) pattern instead. The real call site
    // (NotesListView's `.sheet(item: $detailNote)`) passes all three from its
    // own `appState`. Declared before `onSave` below (not after) so that
    // trailing-closure call sites -- both the pre-existing
    // `NoteDetailView(note: note) { ... }` and the new
    // `NoteDetailView(note:userId:username:service:) { ... }` -- resolve the
    // trailing closure to `onSave` correctly: it stays the last
    // non-defaulted (required) stored property in the synthesized init.
    var userId:   String              = ""
    var username: String              = ""
    var service:  DataServiceProtocol = MockDataService.shared

    // Task 20261012-share-verses-notes-in-chat. `readOnly` is the view of a
    // note opened from a chat share: no Edit, no replies, no send-in-chat. The
    // banner names who shared it. `onSendInChat` (nil hides the button) is set
    // by the notes list for a note the viewer may share.
    var readOnly:     Bool          = false
    var sharedBanner: String?       = nil
    var onSendInChat: (() -> Void)? = nil
    /// iPad workspace: when set, Edit closes this sheet and hands the note to the
    /// Notes panel's inline editor instead of stacking a second sheet.
    var onEditInline: (() -> Void)? = nil
    /// iPad workspace: editing a reply closes this sheet and edits it inline in the Notes panel.
    var onEditReplyInline: ((FSNote) -> Void)? = nil
    /// iPad workspace: render inside the Notes panel (plain header with a Back
    /// button, no NavigationStack, no sheet chrome) instead of as a sheet.
    /// `onBack` returns to the list. iPhone/compact keep `inline == false`.
    var inline: Bool = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var onBack: (() -> Void)? = nil
    @AccessibilityFocusState private var backFocused: Bool

    // Returns nil on success, or an error message on failure (mirrors
    // NoteEditorView.onSave so a content-filter rejection keeps both sheets open).
    let onSave: (FSNote) async -> String?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // Task 20260914-dictation-tts: shared app-level TTS service (mirrors
    // AccountView's `@ObservedObject var store = StoreKitManager.shared`
    // singleton-consumption pattern). One shared instance across this screen
    // and BibleReaderView is what makes starting playback on one screen stop
    // the other's in-flight speech (architecture step 2). `shown.id` (not a
    // fixed constant like BibleReaderView's) so two different notes opened
    // in sequence are correctly treated as different dictation sources —
    // though in practice only one NoteDetailView is ever visible at a time.
    @ObservedObject private var speechController = SpeechController.shared
    private var dictationSource: String { "note-\(shown.id)" }
    private var isSpeakingNote: Bool { speechController.isSpeaking(for: dictationSource) }
    // Not `private` (unlike NoteEditorView's analogous @State vars) so
    // FellowScriptTests can assert on it directly after simulating an Edit
    // tap via ViewInspector — see NoteDetailViewDirectionBTests.swift. No
    // runtime behavior difference; access-control only.
    @State var showEditor = false

    // Toolbar button actions, extracted to named methods (task
    // 20260829-note-detail-toolbar-visual-fix) rather than inline closures.
    // Not `private`, for the same reason `showEditor` above isn't: this
    // toolbar's `ToolbarItem`s now carry `.suppressAutomaticGlassChrome()`
    // (task 20260902-ios-deployment-target-lower's iOS-26-only-gated wrapper
    // around what was `.sharedBackgroundVisibility(.hidden)` directly — the
    // fix for the doubled system/custom pill outline), and ViewInspector
    // 0.10.3 cannot traverse a `ToolbarItem` wrapped in that modifier down to
    // its `Button` (confirmed live — it reports an opaque
    // `ModifiedContent<ToolbarItem, PlatterVisibilityModifier>` it doesn't
    // know how to unwrap, for both `.toolbar().item(_)` and a plain
    // `find(button:)`). Exposing the exact same action closures the buttons
    // call lets tests still exercise the real dismiss()/showEditor wiring
    // without simulating a tap through that now-unreachable wrapper. No
    // runtime behavior difference from the previous inline closures.
    internal func closeAction() { if inline { onBack?() } else { dismiss() } }
    internal func editAction()  {
        if let onEditInline { onEditInline(); dismiss() } else { showEditor = true }
    }

    // Task 20260914-dictation-tts: reads the whole note body (HTML-stripped,
    // via FSNote.textForSpeech — mirrors FSNote.preview's stripping but
    // untruncated), not the parent note only when replies exist — replies
    // are explicitly out of scope per the intake spec ("one screen's own
    // content only"). Not gated by `canEdit`: per the intake spec's resolved
    // open question, reading aloud is available to any viewer regardless of
    // edit permission.
    internal func toggleDictation() {
        speechController.toggle(shown.textForSpeech, source: dictationSource)
    }

    // Gates the toolbar Edit pill (task 20260829-notes-edit-author-gate,
    // extended by 20260903-notes-public-repurpose step 5): this view
    // previously showed Edit unconditionally, despite already having both
    // `shown.username` (the author, used by NoteRow's showsAuthorChip) and
    // `username` (the viewer, passed in from the call site) available to
    // compare. A group note is editable by its author, OR by any group
    // member (mirroring the server's update_note non-owner branch) when the
    // note's own `public` flag grants group-edit permission; a personal note
    // (no group_id) needs no check — always self-authored already.
    // Deny-by-default: an empty/undecoded `shown.username` or `username` for
    // a group note hides Edit rather than assuming authorship, mirroring
    // NoteRow.showsAuthorChip's same fallback -- the public-flag branch below
    // is purely additive on top of that, never a way around it.
    internal var canEdit: Bool {
        if readOnly || reader.accessLost { return false }
        // Live: the server's answer, once there is one.
        if let session = reader.session, session.everSynced { return session.canEdit }
        guard !shown.group_id.isEmpty else { return true }
        if shown.public { return true }
        guard !shown.username.isEmpty, !username.isEmpty else { return false }
        return shown.username == username
    }

    // Task 20260905-profile-photo: mirrors NoteRow.showsAuthorChip's own
    // deny-by-default posture -- an author-less note (empty `username`, the
    // common case: only the single-note-fetch and reply paths ever resolve
    // it) or a note authored by the viewer themself shows no chip at all,
    // never a placeholder or a redundant "you" label.
    internal var showsParentAuthorChip: Bool {
        !shown.username.isEmpty && shown.username != username
    }

    // Per-reply Edit gate (task 20260904-reply-edit-button), corrected by the
    // security gate's 2026-09-04 review: a reply must always be private for
    // editing purposes, regardless of the parent note's/group's edit
    // permissions -- unlike `canEdit` above (which does have a legitimate
    // owner-or-group-edit-permission branch via `public`), a reply's own
    // `public`/`group_id` must never grant a non-author group member edit
    // access. This is now author-match-only: no group_id fail-open branch,
    // no public-flag exception. Deny-by-default/fail-closed: an
    // empty/undecoded username on either side hides Edit rather than
    // assuming authorship -- unlike the parent note's case, an unresolved
    // group_id/username here is never safe to read as "personal note,
    // always self-authored," since a reply only ever exists on a group note
    // in this app's model.
    private func canEdit(_ reply: FSNote) -> Bool {
        guard !reply.username.isEmpty, !username.isEmpty else { return false }
        return reply.username == username
    }

    // ── Reply section state ───────────────────────────────────────────────
    // Group notes only (mid-task product-intent correction, task
    // 20260828-note-reply-continuation-ios): replies are a group-note-only
    // feature, not a personal-notes one, despite backend step 1 having added
    // a personal-notes GET-replies route and NetworkService.fetchReplies
    // being able to call it -- NoteDetailView itself never invokes that
    // branch (isGroupNote guards both the fetch and the render below).
    private var isGroupNote: Bool { !shown.group_id.isEmpty }
    @State private var replies:            [FSNote] = []
    // True once a load attempt has actually completed (success or failure)
    // for a group note -- gates the whole section so it never flashes
    // "REPLIES · 0" or stale content before the fetch resolves. Stays false
    // forever for a personal note, which is fine: isGroupNote already gates
    // the section before repliesLoaded is even consulted.
    @State private var repliesLoaded       = false
    @State private var showAllReplies      = false
    @State private var showReplyComposer   = false
    // Inline reply composer (task 20260909-reply-inline-editor): VoiceOver
    // focus returns to the "Add a reply" trigger when the composer is cancelled.
    @AccessibilityFocusState private var replyTriggerFocused: Bool
    // Which reply (if any) is currently open in the shared NoteEditorView
    // (task 20260904-reply-edit-button). `.sheet(item:)` rather than a
    // second `showEditor`-style Bool + separately-tracked FSNote? pair --
    // this view already has exactly one thing being edited at a time
    // (either the parent note via `showEditor`, or one reply via this),
    // and `.sheet(item:)` gives that "one reply, or none" invariant for
    // free instead of needing a second bool kept in sync by hand.
    @State private var editingReply:       FSNote?  = nil

    // ── Paging state ("One Passage") ──────────────────────────────────────
    // Built on appear, not in body: the HTML importer must not run during a
    // view update. Starts as one empty page so title/replies always render.
    @State private var pages: [NotePage] = [NotePage()]
    @State private var pageID: Int? = 0

    /// Geist's own line height is 1.3 x size; this brings title lines to 35pt.
    @ScaledMetric(relativeTo: .title) private var titleLeading: CGFloat = 2.75

    private var currentPage: Int { min(max(pageID ?? 0, 0), pages.count - 1) }

    private func rebuildPages() {
        pages = NotePaging.pages(html: shown.text, title: shown.title)
        if (pageID ?? 0) >= pages.count { pageID = pages.count - 1 }
    }

    private func goToPage(_ index: Int) {
        guard pages.indices.contains(index) else { return }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { pageID = index }
    }

    private var displayedReplies: [FSNote] {
        showAllReplies ? replies : Array(replies.prefix(5))
    }

    // Test-only hook (ViewInspector's documented minimal-intrusion pattern
    // for inspecting @State after an interaction — never set outside
    // NoteDetailViewDirectionBTests.swift; inert in production since nothing
    // assigns it). No behavior change: `.onAppear` below is a no-op unless a
    // test supplies a closure.
    internal var didAppear: ((Self) -> Void)?

    // Test-only hook, ViewInspector's "Approach #2" (Inspection.swift) —
    // added for task 20260828-note-reply-continuation-ios, testing step,
    // since `didAppear` above only fires once at `.onAppear`, before the
    // async `.task(id:)` reply fetch below has had a chance to resolve.
    // `sut.inspection.inspect(after:)` lets tests observe the view after a
    // real time gap once `replies`/`repliesLoaded` have actually settled.
    // Inert in production: `.onReceive` below is a no-op unless a test
    // registers a callback via `inspection.inspect(...)`.
    // Gated to Debug (task 20260902-ios-deployment-target-lower), matching
    // Inspection.swift's own `#if DEBUG` — see that file for why (test-only
    // scaffolding that also happens to trigger a Release/WMO compiler crash
    // at the lowered 18.0 deployment target). Tests build against Debug, so
    // this is a no-op change for FellowScriptTests/FellowScriptUITests.
    #if DEBUG
    internal let inspection = Inspection<Self>()
    #endif

    var body: some View {
        Group {
            if inline { inlineBody } else { sheetBody }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            rebuildPages()
            didAppear?(self)
        }
        .onChange(of: shown.text) { _, _ in rebuildPages() }
        .onChange(of: shown.id) { _, _ in
            pageID = 0
            rebuildPages()
        }
        // Task 20260914-dictation-tts: stops playback when this sheet is
        // dismissed (Close, swipe-to-dismiss, or programmatic dismiss()) —
        // this view is always presented via `.sheet`, so onDisappear fires
        // reliably on every dismissal, unlike BibleReaderView's persistent
        // tab (see that screen's own onDisappear comment for why its case
        // needed separate reasoning).
        .onDisappear {
            speechController.stop()
            reader.stop()
        }
        .onAppear {
            reader.holds = { SpeechController.shared.isSpeaking(for: dictationSource) }
            reader.start(note, userId: userId, live: liveEnabled && !readOnly)
        }
        .onChange(of: liveEnabled) { _, on in
            if on { reader.start(note, userId: userId, live: !readOnly) } else { reader.turnOff() }
        }
        .onChange(of: isSpeakingNote) { _, speaking in if !speaking { reader.resume() } }
        .overlay {
            if reader.accessLost {
                ZStack {
                    Theme.bgPage.ignoresSafeArea()
                    NoteAccessLostView(recovery: nil, userId: userId, onRemoved: {}, onClose: closeAction)
                }
            }
        }
        // Group notes only -- see isGroupNote. `.task(id:)` re-fires if the
        // sheet is ever re-hosted for a different note (item-presented
        // sheets already tear down/rebuild per note, but id: is a cheap,
        // correct guard either way) and is a no-op for a personal note.
        .task(id: shown.id) {
            await loadReplies()
        }
        #if DEBUG
        .onReceive(inspection.notice) { self.inspection.visit(self, $0) }
        #endif
    }

    /// Sheet presentation (iPhone, compact width): NavigationStack with Close/Edit toolbar pills.
    @ViewBuilder private var sheetBody: some View {
        NavigationStack {
            detailScroll
            // Same ground as the group chat page.
            .warmBloomBackground()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // `.suppressAutomaticGlassChrome()` stops iOS 26 wrapping each
                // item in its own glass capsule over the button's own ring.
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(action: closeAction) {
                        NoteRoundIcon(symbol: "xmark")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close")
                }
                .suppressAutomaticGlassChrome()
                // Read aloud lives in the bottom bar (`listenButton`).
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    liveFaces
                    if let onSendInChat, !readOnly {
                        Button(action: onSendInChat) {
                            NoteRoundIcon(symbol: "paperplane")
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Send in chat")
                    }
                    if canEdit {
                        Button(action: editAction) {
                            NoteRoundIcon(symbol: "pencil", solid: true)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Edit")
                    }
                }
                .suppressAutomaticGlassChrome()
            }
            // No visible band behind the toolbar buttons (task
            // 20260830-note-detail-scroll-fade-toolbar-bg). Page text scrolls
            // below the progress bar and feathers out there (`.mask` in
            // `pageScroll`).
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            // Editor sheet lives here — note is a guaranteed let constant,
            // so NoteEditorView always receives the correct content.
            .sheet(isPresented: $showEditor) {
                NoteEditorView(
                    note:       shown,
                    noteId:     shown.id,
                    groupId:    shown.group_id,
                    isReadOnly: false
                ) { saved in
                    let msg = await onSave(saved)
                    if msg == nil { dismiss() }
                    return msg
                }
                // Root cause of the Save/Cancel overlap regression (task
                // 20260810-note-editor-save-cancel-overlap-v2), confirmed via
                // a screenshot captured mid-investigation: a sheet presented
                // from a view that is itself already inside a sheet (this
                // "sheet-on-a-sheet" path, as opposed to NotesListView's own
                // direct, single-level .sheet) can genuinely — at the real
                // UIKit level, not just a SwiftUI layout-proposal quirk —
                // adopt a small, centered "form sheet" compact-adaptation
                // presentation instead of the normal near-full-screen "page
                // sheet" style, racy across launches. .presentationDetents
                // alone (kept below) did not reliably prevent this — .large
                // only controls which DETENT a resizable sheet rests at, not
                // which ADAPTATION style is used when the presentation
                // context is compact/nested, which is the actual thing
                // going wrong here. .presentationCompactAdaptation(.fullScreenCover)
                // explicitly overrides that adaptation so the nested sheet
                // always renders full-screen, matching the direct
                // (non-nested) sheet's behavior instead of racily falling
                // back to a small form-sheet card.
                .presentationDetents([.large])
                .presentationCompactAdaptation(.fullScreenCover)
            }
            // Reply Edit sheet (task 20260904-reply-edit-button): same
            // NoteEditorView/flow the parent note's own Edit uses above --
            // `note`/`noteId` are the tapped reply's, not the parent note's,
            // so NoteEditorView.handleSave stamps `saved.id` with the
            // reply's real row id (surfaced by backend step 1) rather than
            // the parent note's. Deliberately calls `service.saveNote(...)`
            // directly instead of reusing this view's own `onSave` closure:
            // that closure ultimately forwards through
            // NotesViewModel.saveNote, which also writes the saved note into
            // `vm.notes[savedId]` -- correct for the parent-note case (that
            // dict backs the main Notes list this note already belongs to),
            // but wrong for a reply, which would then wrongly appear as a
            // top-level note in that list. Calling the same underlying
            // `PUT /notes/{userId}?note_id=` endpoint directly (no new
            // endpoint) and updating only this view's own `replies` array on
            // success keeps a reply edit confined to reply state, per the
            // "editing a reply never mutates the parent note's row" /
            // no-full-reload acceptance criteria -- and surfaces a
            // save failure as the same inline error NoteEditorView already
            // shows for the parent note's edit flow, per the
            // don't-silently-substitute convention.
            .sheet(item: $editingReply) { reply in
                NoteEditorView(
                    note:       reply,
                    noteId:     reply.id,
                    groupId:    shown.group_id,
                    isReadOnly: false
                ) { saved in
                    do {
                        _ = try await service.saveNote(saved, editingId: saved.id, userId: userId)
                        if let idx = replies.firstIndex(where: { $0.id == saved.id }) {
                            replies[idx] = saved
                        }
                        return nil
                    } catch {
                        return error.localizedDescription
                    }
                }
                .presentationDetents([.large])
                .presentationCompactAdaptation(.fullScreenCover)
            }
        }
    }

    /// Inline presentation (iPad Notes panel): header with Back + title + actions,
    /// then the same scrolling content. Theme tokens only, no raw hex backgrounds.
    private var inlineBody: some View {
        VStack(spacing: 0) {
            HStack(spacing: Theme.spacingSM) {
                Button(action: closeAction) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(Theme.gold)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back to notes")
                .accessibilityFocused($backFocused)

                // Page 1 already shows the title, so it is left out here; the
                // empty text keeps the header from moving between pages.
                Text(currentPage == 0 ? "" : (shown.title.isEmpty ? "Untitled" : shown.title))
                    .font(.inter(Theme.fontBody, weight: .semibold))
                    .foregroundColor(Theme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityHidden(currentPage == 0)

                liveFaces

                if let onSendInChat, !readOnly {
                    Button(action: onSendInChat) { NoteRoundIcon(symbol: "paperplane") }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Send in chat")
                }
                if canEdit {
                    Button(action: editAction) { NoteRoundIcon(symbol: "pencil", solid: true) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Edit")
                }
            }
            .padding(.horizontal, Theme.spacingSM)
            Rectangle().fill(Theme.borderGold).frame(height: 1)
            detailScroll
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The panel chrome (ultraThinMaterial + dockTint) shows through so the note
        // matches the other panels; the Notes list underneath is blurred by
        // NotesListView. Reduce Transparency / Low Power get the solid dock fill.
        // sheetBody draws the warm bloom ground.
        .background {
            if reduceTransparency || ProcessInfo.processInfo.isLowPowerModeEnabled {
                WorkspaceLayout.dockSolid
            }
        }
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { backFocused = true }
        }
    }

    /// Who else is on this note (option A), in the top bar of both layouts.
    @ViewBuilder private var liveFaces: some View {
        if let session = reader.session, !reader.accessLost {
            PresenceFaces(people: session.people, arrivedRef: session.arrivedRef,
                          maxFaces: inline ? 3 : (canEdit ? 1 : 2))
        }
    }

    /// "View only", with the connection state when it is not current.
    @ViewBuilder private var liveViewLine: some View {
        if let session = reader.session, !canEdit {
            let text: String = {
                switch session.status {
                case .offline: return "View only · Offline, may be out of date"
                case .reconnecting: return "Reconnecting…"
                default: return "View only"
                }
            }()
            NoteStatusLabel(info: NoteStatusInfo(text: text, icon: "eye"))
        }
    }

    /// Progress bar, pager and bottom bar, shared by the sheet and the inline
    /// (iPad panel) layouts.
    private var detailScroll: some View {
        VStack(spacing: 0) {
            if pages.count > 1 {
                NoteProgressBar(page: currentPage + 1, pageCount: pages.count)
                    .padding(.horizontal, 24)
                    .padding(.top, 8)
            }
            pager
                .overlay(alignment: .topTrailing) {
                    PresencePill(pill: reader.session?.pill).padding(.trailing, Theme.spacingMD)
                }
            // Hidden while replying: the keyboard needs the room.
            if !showReplyComposer {
                bottomBar
                    .padding(.horizontal, 24)
                    .padding(.vertical, 8)
            }
        }
        .frame(maxWidth: 640)
        .frame(maxWidth: .infinity)
    }

    /// Non-lazy on purpose: a typed reply draft survives paging away and back.
    private var pager: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 0) {
                ForEach(pages.indices, id: \.self) { index in
                    pageScroll(index)
                        .containerRelativeFrame(.horizontal)
                        .id(index)
                        .accessibilityHidden(index != currentPage)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $pageID)
        .scrollIndicators(.hidden)
        .scrollDisabled(pages.count == 1)
        .accessibilityIdentifier("notePager")
        .accessibilityScrollAction { edge in
            if edge == .trailing { goToPage(currentPage + 1) }
            if edge == .leading { goToPage(currentPage - 1) }
        }
        .onChange(of: currentPage) { _, page in
            AccessibilityNotification.Announcement("Page \(page + 1) of \(pages.count)").post()
        }
    }

    /// One page. Page 1 carries the note header; the last carries replies.
    private func pageScroll(_ index: Int) -> some View {
                ScrollView {
                    // ScrollViewReader scrolls the inline reply composer into
                    // view when it opens (task 20260909-reply-inline-editor).
                    ScrollViewReader { proxy in
                    VStack(alignment: .leading, spacing: Theme.spacingMD) {
                        // Title, verse row and body carry their own spacing.
                        VStack(alignment: .leading, spacing: 0) {
                            if index == 0 {
                                noteHeader
                            }

                            let verseTag = NotePaging.verseTag(shown.verses)
                            if verseTag != nil || pages.count > 1 {
                                NoteMetaRow(verseTag: verseTag, page: index + 1,
                                            pageCount: pages.count, wraps: index == 0)
                                    .padding(.top, index == 0 ? 10 : 0)
                            }

                            if pages.indices.contains(index) {
                                pageBody(pages[index])
                                    .padding(.top, 22)
                            }
                        }

                        if index == pages.count - 1 {
                            // Inline reply composer (task 20260909-reply-inline-editor):
                            // directly below the note body, replacing the former
                            // ReplyComposerSheet sheet. Same postReplyDraft path.
                            if isGroupNote && repliesLoaded && showReplyComposer {
                                ReplyComposerInline(onPost: postReplyDraft, onClose: closeReplyComposer)
                                    .id(Self.replyComposerScrollID)
                                    .transition(reduceMotion ? .identity : .opacity.combined(with: .move(edge: .top)))
                            }

                            // ── Replies (Option A "Continuation" — task
                            // 20260828-note-reply-continuation-ios). Group notes
                            // only, per mid-task product-intent correction: a
                            // personal note (group_id empty) renders exactly as
                            // it did before this task, no fetch, no section.
                            // Also gated on repliesLoaded so a still-in-flight
                            // fetch never flashes "REPLIES · 0" -- an
                            // unresolved/absent state behaves like the empty
                            // state, and neither branch below renders before
                            // repliesLoaded is true. Reply UI is earned by
                            // content, never rendered speculatively.
                            //
                            // Zero-replies empty state (task
                            // 20260829-notes-first-reply-empty-state): the prior
                            // task's own gating made a zero-reply group note
                            // render nothing at all below the note body -- no
                            // way to start the first reply, despite the backend
                            // write path already handling that case fine. The
                            // hairline/label/card-list/"See all" machinery below
                            // stays gated on !replies.isEmpty exactly as before
                            // (still correctly earned-by-content), but the
                            // composer entry point itself is no longer inside
                            // that same gate -- it now always renders once a
                            // group note's replies have loaded, with a minimal
                            // muted line standing in for the earned content when
                            // there isn't any yet. Per the UI/UX preference
                            // profile's empty-state guidance (minimal, not
                            // illustrated), this reuses ghostPill/
                            // showReplyComposer/postReplyDraft verbatim rather
                            // than introducing anything new.
                            if isGroupNote && repliesLoaded {
                                if !replies.isEmpty {
                                    Rectangle()
                                        .fill(Theme.goldGradient)
                                        .frame(height: 1)

                                    repliesSectionLabel(replies.count)

                                    VStack(alignment: .leading, spacing: Theme.spacingMD) {
                                        ForEach(displayedReplies) { reply in
                                            replyCard(reply)
                                        }
                                    }

                                    if replies.count > 5 && !showAllReplies {
                                        Button { showAllReplies = true } label: {
                                            ghostPill("See all \(replies.count)")
                                                .frame(minHeight: 44)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                } else {
                                    Text("No replies yet.")
                                        .font(.inter(Theme.fontSM))
                                        .foregroundColor(Theme.textMuted)
                                }

                                // Composer affordance is likewise group-notes-only
                                // -- POST /notes/reply/{note_id} technically
                                // already accepts replies to personal notes
                                // (pre-existing backend behavior, unrelated to
                                // this task), but this UI never newly exposes
                                // that path. Reachable in both the populated and
                                // zero-reply branches above.
                                if !showReplyComposer {
                                    Button {
                                        withMotionAwareAnimation(.spring(response: 0.35, dampingFraction: 0.85), reduceMotion: reduceMotion) {
                                            showReplyComposer = true
                                        }
                                    } label: {
                                        ghostPill("Add a reply")
                                            .frame(minHeight: 44)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Add a reply")
                                    .accessibilityFocused($replyTriggerFocused)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 12)
                    .padding(.bottom, 16)
                    .onChange(of: showReplyComposer) { _, open in
                        guard open, index == pages.count - 1 else { return }
                        // Wait for layout and the keyboard (editor focuses
                        // itself shortly after appearing), then centre it.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                            if reduceMotion {
                                proxy.scrollTo(Self.replyComposerScrollID, anchor: .center)
                            } else {
                                withAnimation(.easeInOut(duration: 0.3)) {
                                    proxy.scrollTo(Self.replyComposerScrollID, anchor: .center)
                                }
                            }
                        }
                    }
                    }
                }
                .dismissesKeyboardOnScrollAndTap()
                .accessibilityIdentifier("notePage-\(index)")
                // Short top feather so scrolled text does not hard-cut under
                // the progress bar. On the ScrollView, so it does not scroll.
                .mask(
                    VStack(spacing: 0) {
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black, location: 1)
                            ],
                            startPoint: .top, endPoint: .bottom
                        )
                        .frame(height: 16)
                        Color.black
                    }
                )
    }

    private func pageBody(_ page: NotePage) -> some View {
        NotePageBody(page: page)
    }

    private var noteHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(shown.title.isEmpty ? "Untitled" : shown.title)
                .font(.custom("Geist-Bold", size: 24.5, relativeTo: .title))
                .lineSpacing(titleLeading)
                .foregroundColor(Theme.parchment)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, titleLeading / 2)
                .accessibilityAddTraits(.isHeader)

            // Task 20260905-profile-photo: author indicator for a note the viewer
            // did not write; same "no chip for yourself" rule as NoteRow.
            if showsParentAuthorChip {
                HStack(spacing: 8) {
                    replyMonogram(shown.username, photoURL: shown.profile_photo_url)
                    Text(shown.username)
                        .font(.interScaled(Theme.fontSM, weight: .semibold))
                        .foregroundColor(Theme.textPrimary)
                }
            }

            if readOnly {
                readOnlyBanner
            }

            if !shown.formattedTimestamp.isEmpty {
                Text(shown.formattedTimestamp)
                    .font(.interScaled(12.5, weight: .semibold, relativeTo: .caption))
                    .tracking(1)
                    .textCase(.uppercase)
                    .foregroundColor(Color(hex: "#D9CCAF"))
                    .frame(minHeight: 18)
            }

            liveViewLine
        }
    }

    // ── Bottom bar: previous / Listen / next ───────────────────────────────
    private var bottomBar: some View {
        HStack(spacing: 8) {
            if pages.count > 1 {
                pageArrow("chevron.left", "Previous page", to: currentPage - 1)
            }
            listenButton
            if pages.count > 1 {
                pageArrow("chevron.right", "Next page", to: currentPage + 1)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 64)
        .background(Capsule().fill(Color(hex: "#2A2016")))
        .overlay(Capsule().stroke(Theme.gold.opacity(0.32), lineWidth: 1))
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    private func pageArrow(_ symbol: String, _ label: String, to index: Int) -> some View {
        let enabled = pages.indices.contains(index)
        return Button { goToPage(index) } label: {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .semibold))
                .foregroundColor(Theme.goldLight)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .accessibilityLabel(label)
    }

    /// Reads the whole note from any page; paging does not stop it.
    private var listenButton: some View {
        Button(action: toggleDictation) {
            HStack(spacing: 8) {
                Image(systemName: isSpeakingNote ? "speaker.wave.2.fill" : "speaker.wave.2")
                    .symbolEffect(.variableColor.iterative, isActive: isSpeakingNote && !reduceMotion)
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                    .foregroundColor(Theme.goldLight)
                Text(isSpeakingNote ? "Stop" : "Listen")
                    .foregroundColor(Theme.parchment)
            }
            .font(.interScaled(15, weight: .semibold))
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(Capsule().fill(Theme.gold.opacity(0.12)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isSpeakingNote ? "Stop reading" : "Read note aloud")
    }


    private static let replyComposerScrollID = "replyComposer"

    /// Collapses the inline composer (Cancel or post success) and returns
    /// VoiceOver focus to the "Add a reply" trigger.
    private func closeReplyComposer() {
        withMotionAwareAnimation(.easeInOut(duration: 0.25), reduceMotion: reduceMotion) {
            showReplyComposer = false
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { replyTriggerFocused = true }
    }

    // ── Replies: data ──────────────────────────────────────────────────────
    private func loadReplies() async {
        guard isGroupNote, !userId.isEmpty else { repliesLoaded = false; return }
        let fetched = (try? await service.fetchReplies(
            userId: userId, noteId: shown.id, groupId: shown.group_id)) ?? []
        replies = fetched
        repliesLoaded = true
    }

    /// Posts via the existing `POST /notes/reply/{note_id}` route (wired in
    /// step 2) and appends the returned id locally rather than refetching --
    /// the same optimistic id-swap pattern `NotesViewModel.saveNote` already
    /// uses for the main note save round-trip. Returns nil on success, or an
    /// error message the composer sheet shows inline (mirrors onSave above).
    private func postReplyDraft(_ text: String) async -> String? {
        guard isGroupNote, !userId.isEmpty else {
            return "Replies aren't available for this note."
        }
        var draft = FSNote()
        draft.user     = userId
        draft.username = username
        draft.text     = text
        draft.group_id = shown.group_id
        draft.is_reply = true
        do {
            let id = try await service.postReply(draft, noteId: shown.id)
            draft.id = id
            draft.timestamp = ISO8601DateFormatter().string(from: Date())
            replies.append(draft)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    // ── Replies: section label ─────────────────────────────────────────────
    // Distinct from the shared top-level `sectionLabel(_:)` (DashboardView.swift)
    // -- the design spec calls for a heavier
    // weight/larger size/brighter color for this one (SemiBold 12pt, tracking
    // ~1.2, full-opacity textGold) rather than reusing that helper's XXS/
    // tracking-5/textGoldMuted styling verbatim.
    private func repliesSectionLabel(_ count: Int) -> some View {
        Text("REPLIES · \(count)")
            .font(.inter(Theme.fontXS, weight: .semibold))
            .tracking(1.2)
            .textCase(.uppercase)
            .foregroundColor(Theme.textGold)
    }

    // ── Replies: card ───────────────────────────────────────────────────────
    private func replyCard(_ reply: FSNote) -> some View {
        VStack(alignment: .leading, spacing: Theme.spacingSM) {
            if !reply.username.isEmpty {
                HStack(alignment: .center, spacing: 12) {
                    replyMonogram(reply.username, photoURL: reply.profile_photo_url)
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(reply.username)
                            .font(.interScaled(Theme.fontSM, weight: .semibold))
                            .foregroundColor(Theme.textPrimary)
                        if !reply.formattedTimestamp.isEmpty {
                            Text("·")
                                .font(.interScaled(Theme.fontXS))
                                .foregroundColor(Theme.textGold.opacity(0.5))
                            Text(reply.formattedTimestamp)
                                .font(.interScaled(Theme.fontXS))
                                .foregroundColor(Theme.textGold)
                        }
                    }
                }
            } else if !reply.formattedTimestamp.isEmpty {
                // Author-less reply (username empty) -- a real, documented
                // state (Models.swift:183-189), not hypothetical: omit the
                // monogram + name entirely and show only the timestamp.
                Text(reply.formattedTimestamp)
                    .font(.interScaled(Theme.fontXS))
                    .foregroundColor(Theme.textGold)
            }

            // R3 (critique polish): real inter-paragraph spacing via
            // Theme.spacingSM between paragraph Text views (this VStack's
            // uniform spacing), rather than one dense block with zero gap
            // between paragraphs.
            ForEach(Array(replyParagraphs(reply.text).enumerated()), id: \.offset) { _, paragraph in
                Text(paragraph)
                    .font(.interScaled(Theme.fontBody))
                    .foregroundColor(Theme.textPrimary)
                    .lineSpacing(7)   // ~1.45 line-height at a 16pt base size
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .widgetCard(padding: Theme.spacingMD)
        // Per-reply Edit pill (task 20260904-reply-edit-button), top-right of
        // the card per spec, reusing the exact gradientPill/editAction idiom
        // already used for the parent note's own toolbar Edit pill above --
        // no new button style. `.overlay(alignment:)` rather than folding
        // this into the header HStack: the header's own layout already
        // branches on whether `reply.username` is empty, and this needs to
        // sit top-right regardless of which of those branches rendered.
        // Deny-by-default: hidden entirely (not shown disabled) when
        // `canEdit(reply)` is false, mirroring the parent toolbar's own
        // `if canEdit` gating just above.
        .overlay(alignment: .topTrailing) {
            if canEdit(reply) {
                Button {
                    if let onEditReplyInline { onEditReplyInline(reply); dismiss() } else { editingReply = reply }
                } label: {
                    gradientPill("Edit", compact: true)
                }
                .buttonStyle(.plain)
                .padding(Theme.spacingMD)
            }
        }
    }

    // Task 20260905-profile-photo: `photoURL` layers over the existing gold-
    // gradient monogram exactly like MessageGroupRow's/AccountView's own
    // avatar treatments -- a missing/loading/failed photo just shows the
    // monogram underneath, never a broken image. NetworkService.fetchReplies
    // resolves this via the same per-author `fetchUser` call it already
    // makes to resolve `username` (no extra network cost); a personal-notes/
    // group-notes-list author (which never carries a photo on the wire
    // today, unlike a single fetched note or a reply) simply renders nil
    // here and falls back to the monogram, same as it always has.
    private func replyMonogram(_ username: String, photoURL: String? = nil) -> some View {
        ZStack {
            Circle()
                .fill(Theme.goldGradient)
            Text(String(username.prefix(1)).uppercased())
                .font(.inter(Theme.fontSM, weight: .bold))
                .foregroundColor(Color(hex: "#24170A"))
            if let photoURL, !photoURL.isEmpty, let url = URL(string: photoURL) {
                AsyncImage(url: url, transaction: Transaction(animation: reduceMotion ? nil : .easeIn(duration: 0.25))) { phase in
                    if let image = phase.image {
                        image
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 28, height: 28)
                            .clipShape(Circle())
                            .transition(.opacity)
                    }
                }
            }
        }
        .frame(width: 28, height: 28)
    }

    /// Splits reply body text into paragraphs (critique R3). Reply cards use
    /// Inter sans-serif per the design spec, not NoteHTMLView (which forces
    /// serif Lora at 19px), so this does its own light HTML-paragraph-aware
    /// split rather than routing through that view: `</p>`/`<br>`-family tags
    /// (present if a reply was composed with rich formatting elsewhere in the
    /// app) become paragraph breaks, any remaining tags are stripped, and
    /// blank paragraphs are dropped. Plain text with no tags at all just
    /// falls through as a single paragraph, unchanged.
    private func replyParagraphs(_ text: String) -> [String] {
        var normalized = text
        for tag in ["</p>", "<br>", "<br/>", "<br />", "</div>"] {
            normalized = normalized.replacingOccurrences(of: tag, with: "\n\n", options: .caseInsensitive)
        }
        normalized = normalized.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        let paragraphs = normalized
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return paragraphs.isEmpty
            ? [text.trimmingCharacters(in: .whitespacesAndNewlines)]
            : paragraphs
    }

    // ── Pill controls (AccountView idiom — AccountView.swift —
    // reused as local view-scoped helpers here since those are `internal`
    // instance methods on AccountView itself, the same pattern NoteEditorView
    // already follows for its own cancelChip/doneChip icon-chip helpers) ────
    private func gradientPill(_ title: String, compact: Bool = false) -> some View {
        Text(title)
            .font(.inter(compact ? Theme.fontXS : Theme.fontSM, weight: .semibold))
            .foregroundColor(Color(hex: "#24170A"))
            // Same narrow-toolbar-slot wrap as ghostPill below (iOS 26 proposes
            // an icon-sized width, which wrapped "Edit" onto two lines). The
            // earlier fix (ghostPill only) was applied per pill variant, so
            // gradientPill kept the bug; keep BOTH variants fixed-size.
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, compact ? 14 : 20)
            .frame(height: compact ? 32 : 36)
            .background(
                LinearGradient(colors: [Color(hex: "#EDAB3C"), Color(hex: "#D4922A"), Color(hex: "#B8761D")],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            )
            .clipShape(Capsule())
    }

    private func ghostPill(_ title: String, compact: Bool = false,
                            labelColor: Color = Theme.textSecondary,
                            strokeColor: Color = Theme.parchment.opacity(0.14)) -> some View {
        Text(title)
            .font(.inter(compact ? Theme.fontXS : Theme.fontSM))
            .foregroundColor(labelColor)
            // The leading toolbar slot proposes a very narrow width on iOS
            // 26 (as if sizing for a single icon), which without this wraps
            // "Close" letter-by-letter and truncates it. fixedSize forces
            // the text to report/keep its natural single-line width instead
            // of accepting that narrow proposal.
            .fixedSize()
            .padding(.horizontal, compact ? 12 : 16)
            .frame(height: compact ? 32 : 36)
            // Explicit (near-invisible) fill, not just a stroke overlay —
            // AccountView's original ghostPill is stroke-only, which is fine
            // in normal body content but collapses to a circular icon slot
            // when used as toolbar item content on iOS 26: without an opaque
            // background shape, the toolbar's Liquid Glass layout has no
            // real width to size against and truncates the label.
            .background(Capsule().fill(Theme.parchment.opacity(0.04)))
            .overlay(Capsule().stroke(strokeColor, lineWidth: 1))
    }

    /// "Read only" capsule plus who shared it (shared-note view only).
    private var readOnlyBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "lock.fill").font(.system(size: 10, weight: .bold))
                Text("Read only").font(.system(size: 11, weight: .bold))
            }
            .foregroundColor(Theme.goldLight)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(Theme.gold.opacity(0.14))
            .overlay(Capsule().stroke(Theme.gold.opacity(0.32), lineWidth: 1))
            .clipShape(Capsule())
            if let sharedBanner, !sharedBanner.isEmpty {
                Text(sharedBanner)
                    .font(.inter(Theme.fontSM))
                    .foregroundColor(Theme.textMuted)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Read only. \(sharedBanner ?? "")")
    }
}
