// SOURCE: reference "FellowScript Dashboard" mockup (DashboardRedesign.swift).
// The home screen: a warm hero header + real-data cards. Every widget is fed by
// existing backend endpoints or client-side derivation of already-fetched data —
// no placeholder content. Empty sources render empty/hidden states.
// DEPENDENCY: AppState.swift, Theme.swift, DashboardComponents.swift, Models.swift

import SwiftUI
import Combine

@MainActor
final class DashboardViewModel: ObservableObject {
    var service: DataServiceProtocol = MockDataService.shared

    @Published var notes:          [String: FSNote]        = [:]
    @Published var isLoading       = true
    // Editorial Hero's Friend Activity card + check-in nudge — GET
    // /friends/{userId}/activity, a new targeted endpoint alongside this
    // view's existing per-resource calls (see backend step 2 of this task:
    // consolidating the other 5 was out of scope, this is the read surface
    // that didn't exist at all before).
    @Published var friendActivity: FSFriendActivityFeed    = .empty
    // Task 20260902-dashboard-friend-randomization: the friend actually
    // surfaced in FriendActivityHeroCard/CheckInRow, picked at random from
    // `friendActivity`'s already-fetched lists. Stored here (not derived as
    // a computed property inside a View's `body`) and only ever reassigned
    // once, at the end of `load()` below -- so a re-render triggered by some
    // unrelated @Published change (`notes`, `isLoading`, ...) never reshuffles
    // who's shown; only an actual completed load does. `.randomElement()` on
    // an empty list is nil, so 0-candidate feeds fall back to the same "no
    // pick" behavior the old deterministic `.first`/single-candidate code
    // had -- no special-casing needed for the 0/1-friend empty states.
    @Published var heroFriendPick: FSFriendActivityEntry?
    @Published var checkInPick:    FSCheckInCandidate?
    // Task 20261029-home-pickup-past-note: random own past note for the
    // "Pick up from your past note" state. Re-rolled once per load() that
    // got fresh data; kept across fully failed refreshes.
    @Published var pickupNote:     FSNote?

    /// Own personal notes older than 48h with a parseable timestamp. Group
    /// notes, replies, other users' notes, and unparseable timestamps are
    /// ineligible (never treated as "old").
    static func pickupCandidates(notes: [String: FSNote], userId: String, now: Date = Date()) -> [FSNote] {
        notes.values.filter { n in
            guard n.group_id.isEmpty, !n.is_reply, n.user.isEmpty || n.user == userId,
                  let d = parseActivityDate(n.timestamp) else { return false }
            return now.timeIntervalSince(d) > FSFriendActivityFeed.inactivityWindow
        }
    }

    // Task 20260906-friend-nudges: UI state for CheckInRow's send action,
    // driven entirely by the shared `DataServiceProtocol.sendNudge` response
    // contract (see NudgeResult) rather than each surface re-deriving its
    // own success/rate-limited/failed mapping. Reset to `.idle` every time
    // `load()` rolls a new `checkInPick` below, so a stale sent/rate-limited
    // look from a previous candidate never carries over onto a different
    // friend.
    @Published var checkInNudgeState: NudgeUIState = .idle

    // Activity calendar (task 20261114-activity-calendar). Owned here so it dies
    // with this view model (StartupCoordinator.reset() builds a new one on
    // sign-out; DiskCache.clear() wipes the on-disk copy). Only the real
    // NetworkService can serve it; the mock service gets no calendar card.
    private var calendarStore: ActivityCalendarStore?
    private var calendarStoreUserId: String?
    func activityCalendarStore(service: DataServiceProtocol, userId: String?) -> ActivityCalendarStore? {
        guard let userId, let net = service as? NetworkService else { return nil }
        if calendarStore == nil || calendarStoreUserId != userId {
            calendarStore = ActivityCalendarStore(userId: userId, service: net)
            calendarStoreUserId = userId
        }
        return calendarStore
    }

    func load(service: DataServiceProtocol, userId: String) async {
        self.service = service
        isLoading = true
        defer { isLoading = false }

        // ── Cache-first: warm the cards from last-known data ─────────────────────
        // Root-cause fix (task 20260910-refresh-clobber-live-rootcause,
        // cache_ownership_rule: single-owner-per-key): the live capture
        // confirmed this view was the origin of the "notes:<uid>" cache-key
        // collision -- it wrote a personal-only page (GET /notes/{user_id},
        // group_id IS NULL server-side) into the exact same key
        // NotesViewModel.fetchAndCache owns and writes the full
        // personal+every-group merged set into, on every app launch,
        // unconditionally discarding every group note from that key before
        // the user ever navigated anywhere (confirmed live: count=31 → 15
        // within the same startup preload). Dashboard doesn't need group
        // notes at all (`recentNote` only ever needs its own personal page),
        // so per the single-owner rule it now owns its own namespaced key
        // instead of reading OR writing NotesViewModel's -- this is a
        // narrower, Dashboard-only cache with the same personal-only payload
        // shape it always fetched, just no longer sharing a key (and
        // therefore payload semantics) with a completely different screen.
        let notesCacheResult: [String: FSNote]? = await DiskCache.shared.load([String: FSNote].self, forKey: "dashboardNotes:\(userId)")
        RefreshDiagnostics.cacheRead(key: "dashboardNotes:\(userId)", count: notesCacheResult?.count)
        if let cached = notesCacheResult {
            notes = cached
            isLoading = false
        }
        let friendActivityCacheResult: FSFriendActivityFeed? = await DiskCache.shared.load(FSFriendActivityFeed.self, forKey: "friendActivity:\(userId)")
        RefreshDiagnostics.cacheRead(key: "friendActivity:\(userId)", count: friendActivityCacheResult == nil ? nil : 1)
        if let cached = friendActivityCacheResult {
            friendActivity = cached
        }

        // ── Fresh fetch (all via the injected service — the real backend) ────────
        // Notes here are only ever used for the most-recent-note card, which
        // reads fine off the first backend-capped page (15, newest first) --
        // this view doesn't need to page through the full collection like
        // NotesListView does.
        //
        // Diagnostics: wrapped in an explicit do/catch (instead of bare
        // `try?`) purely to log each fetch's outcome — the resulting optional
        // value and the "only overwrite on non-nil success" splice logic
        // right below are unchanged from before this task.
        var freshDataArrived = false
        async let notesTask: NotesPage? = {
            do {
                let page = try await service.fetchNotes(userId: userId, cursorCreatedAt: nil, cursorId: nil)
                RefreshDiagnostics.fetchOutcome(endpoint: "GET /notes/{user_id}", outcome: "success", count: page.notes.count)
                return page
            } catch {
                RefreshDiagnostics.fetchOutcome(endpoint: "GET /notes/{user_id}", outcome: "failure",
                                                 errorClass: RefreshDiagnostics.errorClass(error),
                                                 taskCancelled: Task.isCancelled)
                return nil
            }
        }()
        async let friendActivityTask: FSFriendActivityFeed? = {
            do {
                let feed = try await service.fetchFriendActivity(userId: userId)
                RefreshDiagnostics.fetchOutcome(endpoint: "GET /friends/{user_id}/activity", outcome: "success",
                                                 count: feed.friends_active.count + feed.check_in_candidates.count)
                return feed
            } catch {
                // Backend step 1 found repeated NSURLErrorCancelled (-999) on
                // this exact endpoint, called only from here, in two ~1/sec
                // bursts bracketing both recorded refresh events -- this is
                // the diagnostic meant to catch that same churn live and
                // confirm/deny it's this Task specifically being cancelled
                // and re-fired rather than a genuine transport failure.
                RefreshDiagnostics.fetchOutcome(endpoint: "GET /friends/{user_id}/activity", outcome: "failure",
                                                 errorClass: RefreshDiagnostics.errorClass(error),
                                                 taskCancelled: Task.isCancelled)
                return nil
            }
        }()

        // Bug fix (task 20260901-dashboard-stale-reload-ui): a failed/thrown
        // fetch used to unconditionally overwrite `notes`/`friendActivity`
        // with an empty fallback (`?? [:]` / `?? .empty`), discarding the
        // real, already-good cache-warmed (or previous-fetch) value that was
        // on screen a moment earlier -- so a reload that hit a transient
        // network failure could wipe good data down to nothing instead of
        // leaving the last-known-good snapshot visible. `try?` collapses any
        // thrown error to nil, and a *successful* fetch always yields a
        // non-nil result (even a genuinely empty one, e.g. no notes yet) --
        // so nil here always means "the fetch failed," never "the backend
        // said there's nothing." Only overwrite on an actual non-nil (i.e.
        // successful) result; on failure, simply leave whatever was already
        // there (cache-warmed or otherwise) in place -- it still always
        // converges to current data the next time a fetch succeeds.
        if let freshNotes = (await notesTask)?.notes {
            notes = freshNotes
            freshDataArrived = true
        }
        if let freshActivity = await friendActivityTask {
            friendActivity = freshActivity
            freshDataArrived = true
        }

        // Task 20260902-dashboard-friend-randomization: re-roll exactly once
        // per `load()` call, here, after `friendActivity` has fully settled
        // for this call (cache-warm, then possibly superseded by a
        // successful fresh fetch per the stale-reload fix above). Rolling
        // separately at the cache-warm assignment too would re-randomize the
        // pick a second time within the same call even when the underlying
        // data hasn't actually changed -- a visible thrash the acceptance
        // criteria specifically calls out, not the same thing as the
        // existing (accepted) cache-then-fresh data transition itself.
        heroFriendPick = friendActivity.friends_active.randomElement()
        checkInPick    = friendActivity.check_in_candidates.randomElement()
        // Pickup: re-roll only when something fresh arrived; a fully failed
        // refresh keeps the existing pick as long as it is still eligible.
        let candidates = Self.pickupCandidates(notes: notes, userId: userId)
        if freshDataArrived || pickupNote == nil {
            pickupNote = candidates.randomElement()
        } else if let current = pickupNote, !candidates.contains(where: { $0.id == current.id }) {
            pickupNote = nil
        }
        // A fresh candidate (even the same friend re-picked) starts tappable
        // again -- see checkInNudgeState's own doc comment above.
        checkInNudgeState = .idle

        // ── Write fresh data back to this view's OWN cache key ───────────────────
        // Single-owner rule: Dashboard is now the sole reader/writer of
        // "dashboardNotes:<uid>" -- it never touches NotesViewModel's
        // "notes:<uid>" key again, so this write can no longer shrink that
        // key's group-note coverage the way the confirmed live capture showed
        // it doing every app launch.
        await DiskCache.shared.save(notes, forKey: "dashboardNotes:\(userId)")
        RefreshDiagnostics.cacheWrite(key: "dashboardNotes:\(userId)", count: notes.count)
        await DiskCache.shared.save(friendActivity, forKey: "friendActivity:\(userId)")
        RefreshDiagnostics.cacheWrite(key: "friendActivity:\(userId)", count: friendActivity.friends_active.count + friendActivity.check_in_candidates.count)
    }

    // Task 20260906-friend-nudges: CheckInRow's send action. Guards against a
    // double-tap mid-flight the same way openFriendNote's isLoadingFriendNote
    // guard does -- `.sending` is itself the re-entrancy lock, no separate
    // Bool needed.
    func sendCheckInNudge(userId: String) async {
        guard let checkIn = checkInPick, checkInNudgeState != .sending else { return }
        checkInNudgeState = .sending
        // Task 20260922-chat-friend-nudge-button: the actual NudgeResult ->
        // NudgeUIState mapping now lives in NudgeUIState.from(_:)
        // (DashboardComponents.swift), shared with ChatViewModel.sendNudge's
        // identical lifecycle below.
        let result = await service.sendNudge(userId: userId, friendId: checkIn.friend_id)
        checkInNudgeState = NudgeUIState.from(result)
        if result == .failed {
            // Brief, transient pulse (mirrors the sibling /design task's
            // tile-control error state) then back to tappable -- a low-
            // stakes social action getting a quick "that didn't land, try
            // again" rather than a persistent error surface.
            try? await Task.sleep(nanoseconds: 300_000_000)
            checkInNudgeState = .idle
        }
    }

    /// Saves a note (new or edited) through the injected service, updates the
    /// local `notes` dict on success, and returns nil — mirrors
    /// NotesViewModel.saveNote's contract so NoteEditorView's `onSave`
    /// closure (nil error → dismiss, non-nil → stay open and show it) behaves
    /// identically from the Dashboard's quick-create and note-resume sheets.
    func saveNote(_ note: FSNote, editingId: String?, userId: String) async -> String? {
        do {
            let savedId = try await service.saveNote(note, editingId: editingId, userId: userId)
            var updated = note; updated.id = savedId
            notes[savedId] = updated
            if pickupNote?.id == savedId { pickupNote = updated }
            return nil
        } catch {
            // Free-plan block: shared upgrade prompt, editor stays open without an alert.
            if UpgradePromptCenter.shared.present(for: error) { return PlanBlock.handledMarker }
            return error.localizedDescription
        }
    }
}

// ── Dashboard root ────────────────────────────────────────────────────────────
struct DashboardView: View {
    @EnvironmentObject var appState: AppState
    @StateObject private var vm: DashboardViewModel
    // Shared ChatViewModel (injected by ContentView) for the Home create-group card.
    @EnvironmentObject var chatVM: ChatViewModel
    // Task 20261105-push-prompt-sheet: coordinator state drives the push prompt
    // sheet (primer / open-Settings). Evaluated on scenePhase .active by
    // FellowScriptApp; ContentView supplies the suppression inputs.
    @EnvironmentObject var pushPrompt: PushPromptCoordinator
    @Environment(\.openURL) private var openURL

    // Required (no default): task 20260901-dashboard-stale-reload-ui moved
    // DashboardViewModel to be a StartupCoordinator-owned shared instance
    // (mirroring BibleViewModel/NotesViewModel/ChatViewModel -- see
    // BibleReaderView's identical init(vm:) rationale). Previously this was
    // `@StateObject private var vm = DashboardViewModel()`, created locally
    // by this view alone -- unlike its three tab siblings, which are all
    // mounted with StartupCoordinator's shared instances. That made
    // DashboardView the one screen whose view model was NOT preserved
    // across ContentView's `if startup.isReady { mainTabView } else {
    // LoadingScreenView() }` structural swap: any isReady:false->true
    // transition (i.e. a real reset()/start() sign-out-then-sign-in cycle)
    // destroys and rebuilds the whole mainTabView subtree, which used to
    // hand this screen a brand-new DashboardViewModel() with no memory of
    // what was already on screen -- while Bible/Notes/Chat's shared
    // instances (owned above that swap, on StartupCoordinator itself)
    // survived it untouched. ContentView.mainTabView is the only call site
    // and always passes StartupCoordinator's shared `dashboardVM`.
    //
    // Deliberately NOT added to StartupCoordinator.start()'s own async load
    // race (unlike notesVM/bibleVM/chatVM): Dashboard doesn't need to gate
    // the startup loading screen, and doing so would need this view model to
    // grow the same hasLoadedOnce-guarded load()/refresh() split those three
    // have (to dedupe StartupCoordinator's own preload against this screen's
    // `.task`) -- which would in turn require `.refreshable` below to switch
    // from `vm.load()` to a new `vm.refresh()`, a real behavior change this
    // task doesn't need to make. `load()` stays exactly as re-callable as it
    // already was (`.task` and `.refreshable` both still call it directly);
    // only its *ownership* moved.
    init(vm: DashboardViewModel) {
        _vm = StateObject(wrappedValue: vm)
    }

    @StateObject private var groupActivityVM = GroupActivityViewModel()
    // Task 20260903-friend-activity-note-navigation: presented via
    // `.sheet(item:)` exactly like NotesListView's own `detailNote`, in
    // place on Dashboard -- no tab switch, no new cross-tab navigation
    // infrastructure (appState.pendingChatContact below is the one existing
    // exception to that, predating this task, for chat only).
    @State private var friendNote:          FSNote? = nil
    @State private var isLoadingFriendNote  = false
    @State private var friendNoteLoadError: String? = nil
    // Task 20261029-home-pickup-past-note: the user's OWN note opened from
    // the pickup row (separate from the friend-note sheet above).
    @State private var pickupSheetNote:     FSNote? = nil

    private func handlePushPromptPrimary(_ kind: PushPromptState) {
        switch kind {
        case .primer:
            // Lift the post-tour deferral, then let the unchanged
            // requestPushNotifications() show the system dialog.
            pushPrompt.postTourStore.clearPushDeferral()
            appState.requestPushNotifications()
        case .openSettings:
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        case .hidden:
            break
        }
        pushPrompt.dismiss()
    }

    private func openFriendChat(id: String, username: String) {
        appState.pendingChatContact = FSContact(id: id, name: username, type: .friend)
    }

    // Fetches the full note behind a Friend Activity note-preview tap.
    // Server-side permission-checked on every call (GET
    // /notes/{user_id}/note/{note_id} -- never trusts the preview data
    // already on screen as proof the note is still visible), so this
    // gracefully surfaces the "deleted/no-longer-visible between preview
    // load and tap time" case via `friendNoteLoadError` rather than
    // crashing or silently doing nothing.
    private func openFriendNote(_ preview: FSFriendNotePreview) {
        guard let uid = appState.currentUser?.user_id, !isLoadingFriendNote else { return }
        isLoadingFriendNote = true
        Task {
            do {
                friendNote = try await appState.service.fetchNote(userId: uid, noteId: preview.note_id)
            } catch {
                friendNoteLoadError = error.localizedDescription
            }
            isLoadingFriendNote = false
        }
    }

    @State private var showMonth = false

    // Home is wrapped in a NavigationStack (hidden bar) so the month screen can
    // push with a custom back row; the floating tab bar (owned by ContentView)
    // stays visible. Hidden via .toolbar(.hidden), not
    // navigationBarBackButtonHidden, so the edge-swipe back still works.
    var body: some View {
        NavigationStack {
            homeContent
                .toolbar(.hidden, for: .navigationBar)
                .navigationDestination(isPresented: $showMonth) {
                    if let store = vm.activityCalendarStore(service: appState.service,
                                                            userId: appState.currentUser?.user_id) {
                        ActivityCalendarMonthView(store: store,
                                                  timeZoneId: appState.currentUser?.timezone)
                    }
                }
        }
        // Tapping the Home tab while already on Home pops the month screen.
        .onChange(of: appState.homeReselectTick) { _ in showMonth = false }
    }

    private var homeContent: some View {
        ZStack(alignment: .top) {
            Theme.bgPage.ignoresSafeArea()

            // Warm bloom ground (shared visual language with Account/Notes/
            // Chat/Bible) — task 20260901-dashboard-background-consistency
            // replaced Dashboard's bespoke top-anchored linear "hero" gradient
            // (the one visible outlier) with the same two-RadialGradient
            // treatment every other screen already uses, so Dashboard's
            // background now reads as the same system as its tab siblings.
            // Identical hex/opacity/anchor/radius to AccountView.swift,
            // NotesListView.swift, ChatRootView.swift, BibleReaderView.swift.
            RadialGradient(colors: [Color(hex: "#D4922A").opacity(0.20), .clear],
                           center: UnitPoint(x: 0.12, y: 0.16), startRadius: 10, endRadius: 380)
                .ignoresSafeArea()
            RadialGradient(colors: [Color(hex: "#B8761D").opacity(0.12), .clear],
                           center: UnitPoint(x: 0.92, y: 0.60), startRadius: 10, endRadius: 340)
                .ignoresSafeArea()

            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 10) {
                    HomeWordmarkHeader()

                    // ── Editorial Hero: Friend Activity ───────────────────────────────
                    FriendActivityHeroCard(
                        feed: vm.friendActivity,
                        primary: vm.heroFriendPick,
                        onOpenFriend: { entry in
                            openFriendChat(id: entry.friend_id, username: entry.username)
                        },
                        onOpenNote: { preview in
                            openFriendNote(preview)
                        },
                        onOpenHighlight: { h in
                            // Same path a friend-highlight push uses: the Bible reader
                            // opens at the highlighted verse.
                            appState.pendingBibleNav = BibleNavTarget(book: h.book, chapter: h.chapter, verse: h.verse)
                        },
                        isLoadingNotePreview: isLoadingFriendNote,
                        pickupNote: vm.pickupNote,
                        onOpenPickup: { pickupSheetNote = $0 }
                    )

                    // Task 20261114-activity-calendar: the friend check-in row
                    // (`CheckInRow` driven by `vm.checkInPick`) used to sit here.
                    // Jacey removed it from Home; its code (CheckInRow,
                    // NudgeUIState, checkInPick, checkInNudgeState,
                    // sendCheckInNudge) is kept, just not shown on Home.
                    if let store = vm.activityCalendarStore(service: appState.service,
                                                            userId: appState.currentUser?.user_id) {
                        ActivityCalendarHomeCard(store: store,
                                                 timeZoneId: appState.currentUser?.timezone) {
                            showMonth = true
                        }
                    }

                    // Group activity (task 20261011-home-group-activity-announcements):
                    // replaces the latest-note resume card. Tap opens the group
                    // chat, whose announcement widget presents the announcement.
                    GroupActivitySection(vm: groupActivityVM) { item in
                        appState.openAnnouncement(groupId: item.groupId, announcementId: item.announcement.id)
                    }

                    WaysToExploreSection(chatVM: chatVM, userId: appState.currentUser?.user_id)
                        .id(appState.currentUser?.user_id ?? "")
                }
                .padding(.bottom, 150) // clears the floating tab bar
            }
            // Pull-to-refresh (task 20260831-interaction-polish-conventions):
            // wired directly to this screen's existing reload method.
            // `vm.isLoading` isn't read anywhere in this view's body (unlike
            // NotesListView/ChatRootView, which gate their whole list on it),
            // so re-running `load()` here can't blank the screen mid-refresh
            // the way it would there — no separate refresh()/showLoadingSpinner
            // split is needed for this screen.
            .refreshable {
                if let uid = appState.currentUser?.user_id {
                    await vm.load(service: appState.service, userId: uid)
                    await groupActivityVM.load(service: appState.service, userId: uid, groups: chatVM.groups)
                    if let store = vm.activityCalendarStore(service: appState.service, userId: uid) {
                        let t = ActivityCalendarMath.today(timeZoneId: appState.currentUser?.timezone)
                        try? await store.refresh(year: t.y, month: t.m)
                    }
                }
            }
        }
        .task {
            if let uid = appState.currentUser?.user_id {
                await vm.load(service: appState.service, userId: uid)
            }
        }
        // Reload group activity on first appearance and whenever the user's
        // group list changes (ChatViewModel loads it asynchronously).
        .task(id: chatVM.groups.map(\.id)) {
            if let uid = appState.currentUser?.user_id {
                await groupActivityVM.load(service: appState.service, userId: uid, groups: chatVM.groups)
            }
        }
        // Task 20260903-friend-activity-note-navigation: mirrors
        // NotesListView's `.sheet(item: $detailNote)` -- presented in place
        // on Dashboard, no tab switch. Saves go straight through
        // `appState.service` rather than `vm.saveNote` deliberately: this is
        // a friend's shared group note, not one of this screen's own
        // `notes` -- merging a friend's note into that dict would be wrong.
        .sheet(item: $friendNote) { note in
            NoteDetailView(
                note:     note,
                liveEnabled: appState.capabilities.isEnabled("live_notes"),
                userId:   appState.currentUser?.user_id ?? "",
                username: appState.currentUser?.username ?? "",
                service:  appState.service
            ) { saved in
                do {
                    _ = try await appState.service.saveNote(saved, editingId: note.id, userId: appState.currentUser?.user_id ?? "")
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }
        }
        .sheet(item: $pickupSheetNote) { note in
            NoteDetailView(
                note:     note,
                liveEnabled: appState.capabilities.isEnabled("live_notes"),
                userId:   appState.currentUser?.user_id ?? "",
                username: appState.currentUser?.username ?? "",
                service:  appState.service
            ) { saved in
                await vm.saveNote(saved, editingId: note.id, userId: appState.currentUser?.user_id ?? "")
            }
        }
        // Task 20261105-push-prompt-sheet: the ask is counted by the coordinator
        // at presentation, so any dismissal (swipe included) acts as "Not now".
        .sheet(item: Binding(
            get: { pushPrompt.state == .hidden ? nil : pushPrompt.state },
            set: { if $0 == nil { pushPrompt.dismiss() } }
        )) { kind in
            PushPromptSheet(
                kind: kind,
                onPrimary: { handlePushPromptPrimary(kind) },
                onSecondary: { pushPrompt.dismiss() }
            )
        }
        .alert("Could Not Open Note", isPresented: Binding(
            get: { friendNoteLoadError != nil },
            set: { if !$0 { friendNoteLoadError = nil } }
        )) {
            Button("OK") { friendNoteLoadError = nil }
        } message: {
            Text(friendNoteLoadError ?? "That note is no longer available.")
        }
    }
}

// ── Shared section label (also used by ChatThreadView / BibleReaderView) ───────
@ViewBuilder
func sectionLabel(_ text: String) -> some View {
    Text(text)
        .font(.inter(Theme.fontXXS))
        .tracking(5)
        .textCase(.uppercase)
        .foregroundColor(Theme.textGoldMuted)
}
