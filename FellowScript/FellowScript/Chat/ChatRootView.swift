// SOURCE: components/MessagingSidebar.jsx (Friends section, Groups section, ChatView),
//         hooks/useMessaging.js, hooks/useAgentChat.js, hooks/useSessions.js,
//         components/SessionCreator.jsx
// KEY STATE: selectedSegment (Friends/Groups/Agents), contacts, groups, agents,
//            activeContact, messages, sessions
// INTERACTIONS: segment switch, tap thread → ChatThreadView, + add friend/group/agent,
//               unread badge on Chat tab
// DEPENDENCY: Theme.swift, Models.swift, AppState.swift
//
// VISUAL: warm-dark-bloom / glass-card redesign matching the Dashboard and Notes
// screens (glassCard() from DashboardComponents.swift, custom header + pill
// toggle pattern from NotesListView.swift). Reference:
// .claude/pipeline/_shared/ChatRedesign.swift. Presentation-only — same
// ChatViewModel, same three segments, same sheets, same swipe actions; no new
// navigation and no new data fetching.

import SwiftUI
import Combine

// ── Root chat view with three segments ────────────────────────────────────────
struct ChatRootView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var exploreDestination: ExploreDestination?
    @StateObject private var vm: ChatViewModel
    @StateObject private var askAiChatActions = AskAiChatActionModel()
    /// iPad workspace: hosted in the right panel (no big header/segments/own
    /// background, compact friends/groups list, thread opens inline).
    private let embedded: Bool

    // Required (no default): a bare `ChatViewModel()` default expression is
    // evaluated as MainActor-isolated under this project's default actor
    // isolation, but this init itself must stay usable from a nonisolated
    // context, so it can't carry that default safely. ContentView.mainTabView
    // is the only call site and always passes StartupCoordinator's shared
    // instance so this screen's `.task` sees already-loaded (or in-flight)
    // data instead of firing a second fetch (see ChatViewModel.hasLoadedOnce).
    init(vm: ChatViewModel, embedded: Bool = false) {
        _vm = StateObject(wrappedValue: vm)
        self.embedded = embedded
    }

    @State private var selectedSegment = 0
    @State private var searchQuery     = ""
    @State private var showAddFriend   = false
    /// iPad embedded list: collapsed FRIENDS/GROUPS sections (per user, device-local).
    @State private var collapsedSections: Set<ContactSectionCollapse.Section> = []
    @State private var showAddGroup    = false
    @State private var showNewAgent    = false
    @State private var newAgentRole    = ""
    @State private var activeContact:  FSContact? = nil
    @State private var activeAgent:    FSAgent?   = nil
    // Task 20261030-user-profiles: friend whose profile sheet is open
    @State private var profileContact: FSContact? = nil
    // Guideline 1.2 report/block
    @State private var reportTarget:      FSContact? = nil
    @State private var blockConfirmTarget: FSContact? = nil
    // Surfaced on a failed report/block instead of the previous silent
    // `try?` no-op (compile-errors #2).
    @State private var reportError: String? = nil
    @State private var blockError:  String? = nil
    // Task 20260916-group-leave-deletes-group: "Delete Group" is a distinct,
    // owner-gated, whole-group-destroying action -- unlike "Leave" (a direct
    // swipe button with no extra friction, since it only ever affects the
    // caller themselves), this gets the same confirmationDialog pattern as
    // Block above, since it's destructive for every other member too.
    @State private var deleteGroupConfirmTarget: FSContact? = nil

    var body: some View {
        ZStack(alignment: .top) {
            if !embedded {
            Theme.bgPage.ignoresSafeArea()

            // Warm bloom ground (shared visual language with Dashboard/Notes).
            RadialGradient(colors: [Color(hex: "#D4922A").opacity(0.20), .clear],
                           center: UnitPoint(x: 0.12, y: 0.16), startRadius: 10, endRadius: 380)
                .ignoresSafeArea()
            RadialGradient(colors: [Color(hex: "#B8761D").opacity(0.12), .clear],
                           center: UnitPoint(x: 0.92, y: 0.60), startRadius: 10, endRadius: 340)
                .ignoresSafeArea()
            }

            if embedded {
                embeddedContent
            } else {
            VStack(spacing: 0) {
                header

                scopeToggle
                    .padding(.horizontal, 20)
                    .padding(.top, 18)

                // Task 20261106-chat-tour: one-time dismissible offer (Friends/Groups only).
                if selectedSegment < 2 {
                    ChatTourOfferCard()
                        .padding(.horizontal, 20)
                        .padding(.top, 12)
                }

                // Task 20261001-ios-explorer-entry: Groups segment only, and
                // only when /app/capabilities enables explorer_browse with a
                // valid link (hidden on any failure).
                if selectedSegment == 1, let exploreURL = ExploreEntry.browseURL(from: appState.capabilities) {
                    ExploreEntryRow { exploreDestination = ExploreDestination(url: exploreURL) }
                        .padding(.horizontal, 20)
                        .padding(.top, 8)
                }

                ChatSearchField(text: $searchQuery)
                    .padding(.horizontal, 20)
                    .padding(.top, selectedSegment == 1 && ExploreEntry.browseURL(from: appState.capabilities) != nil ? 10 : 12)

                if vm.isLoading {
                    loadingView
                } else {
                    Group {
                        switch selectedSegment {
                        case 0: friendsList
                        case 1: groupsList
                        default: aiSegment
                        }
                    }
                }
            }
            }
        }
        // Shared keyboard-dismiss convention (task
        // 20260831-interaction-polish-conventions) — covers this screen's
        // search field.
        .dismissesKeyboardOnScrollAndTap()
        .task {
            vm.capabilities = appState.capabilities
            if appState.pendingAskAiOpen {
                if appState.capabilities.askAiEnabled { selectedSegment = 2 }
                appState.pendingAskAiOpen = false
            }
            await vm.load(service: appState.service, userId: appState.currentUser?.user_id ?? "")
        }
        // Task 20261001-chat-pagination: keep the preview gate current; the
        // next load/refresh uses it.
        .onChange(of: appState.capabilities) { _, caps in vm.capabilities = caps }
        .modifier(AskAiChatLifecycle(selectedSegment: $selectedSegment, activeAgent: activeAgent, vm: vm))
        // Task 20261016-notification-badges-logic: the unread aggregate is now
        // recomputed app-wide by BadgeCountsStore (attached to this shared
        // view model at startup), so it no longer depends on this tab.
        .onChange(of: appState.pendingChatContact) { _, target in
            // Opened from the dashboard community widget, or from a tap on a
            // session-created/session-reminder push (AppState.openSession) —
            // jump to that conversation.
            if let t = target {
                selectedSegment = (t.type == .group) ? 1 : 0
                // AppState.openSession only knows the target's raw id/type
                // (a push payload carries no name/member list) — prefer the
                // matching already-loaded contact from vm.friends/vm.groups
                // when one exists, so a group opened this way still has its
                // real `toUsers` for message routing (see
                // ChatThreadViewModel.sendMessage) instead of an empty list.
                let resolved = (t.type == .group ? vm.groups : vm.friends).first { $0.id == t.id }
                appState.pendingChatContact = nil
                if resolved == nil, t.type == .group {
                    // Task 20260929-group-invite-links: a group joined via link
                    // isn't in the loaded list yet -- refresh, then open the
                    // real contact (fall back to the bare target on failure).
                    Task {
                        await vm.refresh(service: appState.service, userId: appState.currentUser?.user_id ?? "")
                        activeContact = vm.groups.first { $0.id == t.id } ?? t
                    }
                } else {
                    activeContact = resolved ?? t
                }
            }
        }
        .exploreSafariSheet($exploreDestination)
        .sheet(item: embedded ? .constant(nil) : $activeContact) { contact in
            ChatThreadView(contact: contact, user: appState.currentUser)
                .upgradePrompt(onSubscribe: { activeContact = nil })
        }
        // A shared-verse tap inside the thread sheet switches to the Bible tab
        // (ContentView); the sheet would otherwise stay up over the Chat tab and
        // hide the result, so close it when a Bible navigation is requested.
        .onChange(of: appState.pendingBibleNav) { _, target in
            if target != nil { activeContact = nil }
        }
        .sheet(item: $activeAgent) { agent in
            AgentChatView(agent: agent)
                // Ask AI's free allowance prompt (ask_ai_limit) must show above this sheet.
                .upgradePrompt(onSubscribe: { activeAgent = nil })
                .onboardingCoach(surfaces: [.agentChatSheet])
                .onDisappear { OnboardingEngine.shared.surfaceDismissed(.agentChatSheet) }
        }
        .sheet(isPresented: $showAddFriend) {
            AddFriendSheet { username in
                let uid = appState.currentUser?.user_id ?? ""
                Task {
                    do {
                        try await appState.service.sendFriendRequest(userId: uid, username: username)
                        // Onboarding: the request was really sent (server accepted it).
                        OnboardingEngine.shared.report(.friendRequestSent)
                    } catch {
                        // Previously swallowed; outside onboarding this stays silent.
                        OnboardingEngine.shared.reportFailure(.friendRequestSent, message: "We couldn't send that request. Try again.")
                    }
                }
            }
            .onboardingCoach(surfaces: [.addFriendSheet])
            .onAppear { OnboardingEngine.shared.report(.addFriendSheetOpened) }
            .onDisappear { OnboardingEngine.shared.surfaceDismissed(.addFriendSheet) }
        }
        // Task 20261105-onboarding-redo: coach signals and cue-driven segment.
        .modifier(ChatOnboardingRouting(selectedSegment: $selectedSegment, activeContact: $activeContact))
        .sheet(item: $profileContact) { contact in
            ProfileView(viewerId: appState.currentUser?.user_id ?? "", targetId: contact.id,
                        service: appState.service)
        }
        .sheet(isPresented: $showAddGroup) {
            AddGroupSheet(friends: vm.friends) { title, memberIds in
                let uid = appState.currentUser?.user_id ?? ""
                Task { await vm.createGroup(title: title, memberIds: memberIds, userId: uid, service: appState.service) }
            }
            // Task 20261106-chat-tour: coach card on the sheet, opened/dismissed signals.
            .onboardingCoach(surfaces: [.addGroupSheet])
            .onAppear { OnboardingEngine.shared.report(.addGroupSheetOpened) }
            .onDisappear { OnboardingEngine.shared.surfaceDismissed(.addGroupSheet) }
        }
        .sheet(isPresented: $showNewAgent) {
            NewAgentSheet(role: $newAgentRole) {
                let role = newAgentRole
                newAgentRole = ""
                let uid = appState.currentUser?.user_id ?? ""
                Task { await vm.createAgent(role: role, userId: uid) }
            }
        }
        .alert("Couldn't Create Group", isPresented: Binding(
            get: { vm.showsGroupError(onHome: false) },
            set: { if !$0 { vm.groupError = nil } }
        )) {
            Button("OK", role: .cancel) { vm.groupError = nil }
        } message: {
            Text(vm.groupError ?? "")
        }
        .alert(agentErrorTitle, isPresented: Binding(
            get: { vm.agentError != nil },
            set: { if !$0 { vm.agentError = nil } }
        )) {
            Button("OK", role: .cancel) { vm.agentError = nil }
        } message: {
            Text(vm.agentError ?? "")
        }
        .alert("Couldn't Send Report", isPresented: Binding(
            get: { reportError != nil },
            set: { if !$0 { reportError = nil } }
        )) {
            Button("OK", role: .cancel) { reportError = nil }
        } message: {
            Text(reportError ?? "")
        }
        .alert("Couldn't Block User", isPresented: Binding(
            get: { blockError != nil },
            set: { if !$0 { blockError = nil } }
        )) {
            Button("OK", role: .cancel) { blockError = nil }
        } message: {
            Text(blockError ?? "")
        }
        .alert("Couldn't Remove Friend", isPresented: Binding(
            get: { vm.friendActionError != nil },
            set: { if !$0 { vm.friendActionError = nil } }
        )) {
            Button("OK", role: .cancel) { vm.friendActionError = nil }
        } message: {
            Text(vm.friendActionError ?? "")
        }
        .alert("Couldn't Leave Group", isPresented: Binding(
            get: { vm.groupActionError != nil },
            set: { if !$0 { vm.groupActionError = nil } }
        )) {
            Button("OK", role: .cancel) { vm.groupActionError = nil }
        } message: {
            Text(vm.groupActionError ?? "")
        }
    }

    // ── iPad workspace (embedded) ───────────────────────────────────────────────
    // Compact FRIENDS / GROUPS list (screenshot 3); a tapped row opens the
    // thread inline in the same panel (screenshots 4, 9) instead of a sheet.
    @ViewBuilder
    private var embeddedContent: some View {
        if let contact = activeContact {
            ChatThreadView(contact: contact, user: appState.currentUser, embedded: true,
                           onClose: { activeContact = nil })
                .id(contact.id)
                .upgradePrompt(onSubscribe: { activeContact = nil })
        } else if vm.isLoading {
            loadingView
        } else {
            embeddedList
        }
    }

    private func sectionLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: Theme.fontXXS, weight: .bold)).tracking(3)
            .foregroundColor(Theme.goldLight)
            .accessibilityAddTraits(.isHeader)
    }

    private func sectionIconButton(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(Theme.goldLight)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func collapsibleHeader<Trailing: View>(
        _ section: ContactSectionCollapse.Section, title: String,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        let userId = appState.currentUser?.user_id
        return HStack {
            CollapsibleSectionHeader(title: title, isCollapsed: collapsedSections.contains(section)) {
                withMotionAwareAnimation(.easeInOut(duration: 0.25), reduceMotion: reduceMotion) {
                    let now = !collapsedSections.contains(section)
                    if now { collapsedSections.insert(section) } else { collapsedSections.remove(section) }
                    ContactSectionCollapse.setCollapsed(section, now, userId: userId)
                }
            }
            Spacer()
            trailing()
        }
    }

    private var embeddedList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                ChatTourOfferCard().padding(.bottom, 8)   // task 20261106-chat-tour
                collapsibleHeader(.friends, title: "FRIENDS") {
                    sectionIconButton("person.badge.plus", label: "Add friend") { showAddFriend = true }
                        .onboardingAnchor(.friendsPlusButton)
                }
                if !collapsedSections.contains(.friends) {
                    if vm.friends.isEmpty {
                        Text("No friends yet.")
                            .font(.system(size: Theme.fontSM)).foregroundColor(Theme.textSecondary)
                            .padding(.vertical, 8)
                    }
                    ForEach(vm.friends) { contact in
                        embeddedRow(contact)
                            .onboardingFrameAnchor(contact.id == vm.friends.first?.id ? .firstFriendRow : nil)
                    }
                }

                collapsibleHeader(.groups, title: "GROUPS") {
                    sectionIconButton("plus", label: "New group") { showAddGroup = true }
                        .onboardingAnchor(.groupsPlusButton)
                }
                .padding(.top, 14)
                if !collapsedSections.contains(.groups) {
                    if let exploreURL = ExploreEntry.browseURL(from: appState.capabilities) {
                        ExploreEntryRow { exploreDestination = ExploreDestination(url: exploreURL) }
                            .padding(.bottom, 6)
                    }
                    if vm.groups.isEmpty {
                        Text("No groups yet.")
                            .font(.system(size: Theme.fontSM)).foregroundColor(Theme.textSecondary)
                            .padding(.vertical, 8)
                    }
                    ForEach(vm.groups) { contact in
                        embeddedRow(contact)
                            .onboardingFrameAnchor(contact.id == vm.groups.first?.id ? .firstGroupRow : nil)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 20)
        }
        .refreshable {
            await vm.refresh(service: appState.service, userId: appState.currentUser?.user_id ?? "")
        }
        .task(id: appState.currentUser?.user_id) {
            collapsedSections = ContactSectionCollapse.collapsedSections(userId: appState.currentUser?.user_id)
        }
        // Same report / block / delete-group flows as the phone lists (those
        // modifiers live on friendsList/groupsList, which this variant replaces).
        .sheet(item: $reportTarget) { contact in
            ReportUserSheet(contact: contact) { reason, detail in
                Task {
                    do {
                        try await appState.service.reportUser(reportedUserId: contact.id, reason: reason, detail: detail)
                    } catch {
                        reportError = (error as? LocalizedError)?.errorDescription
                            ?? "Could not send report. Please try again."
                    }
                }
                reportTarget = nil
            }
        }
        .confirmationDialog(
            "Block \(blockConfirmTarget?.name ?? "this user")?",
            isPresented: Binding(get: { blockConfirmTarget != nil }, set: { if !$0 { blockConfirmTarget = nil } }),
            titleVisibility: .visible
        ) {
            Button("Block", role: .destructive) {
                guard let contact = blockConfirmTarget else { return }
                let uid = appState.currentUser?.user_id ?? ""
                vm.friends.removeAll { $0.id == contact.id }
                Task {
                    do {
                        try await appState.service.blockUser(userId: uid, blockedId: contact.id)
                    } catch {
                        if !vm.friends.contains(where: { $0.id == contact.id }) { vm.friends.append(contact) }
                        blockError = (error as? LocalizedError)?.errorDescription
                            ?? "Could not block this user. Please try again."
                    }
                }
                blockConfirmTarget = nil
            }
            Button("Cancel", role: .cancel) { blockConfirmTarget = nil }
        } message: {
            Text("They won't be able to contact you or add you as a friend, and their existing content will be removed from your view. We'll be notified so we can review the situation.")
        }
        .confirmationDialog(
            "Delete \(deleteGroupConfirmTarget?.name ?? "this group")?",
            isPresented: Binding(get: { deleteGroupConfirmTarget != nil }, set: { if !$0 { deleteGroupConfirmTarget = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete Group", role: .destructive) {
                guard let contact = deleteGroupConfirmTarget else { return }
                vm.deleteGroup(id: contact.id, userId: appState.currentUser?.user_id ?? "")
                deleteGroupConfirmTarget = nil
            }
            Button("Cancel", role: .cancel) { deleteGroupConfirmTarget = nil }
        } message: {
            Text("This permanently deletes the group for everyone in it, including its notes, messages, devotions, and sessions. This can't be undone.")
        }
        .alert("Couldn't Delete Group", isPresented: Binding(
            get: { vm.deleteGroupActionError != nil },
            set: { if !$0 { vm.deleteGroupActionError = nil } }
        )) {
            Button("OK", role: .cancel) { vm.deleteGroupActionError = nil }
        } message: {
            Text(vm.deleteGroupActionError ?? "")
        }
    }

    private func embeddedRow(_ contact: FSContact) -> some View {
        HStack(spacing: 0) {
            Button { activeContact = contact } label: {
                ContactRow(contact: contact, compact: true, onViewProfile: { profileContact = contact })
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(appState.rowAccessibilityLabel("Chat with \(contact.name)", contact: contact))
            Menu {
                if contact.type == .friend {
                    Button("View profile", systemImage: "person.crop.circle") { profileContact = contact }
                    Button("Remove", systemImage: "person.badge.minus", role: .destructive) {
                        vm.removeFriend(id: contact.id, userId: appState.currentUser?.user_id ?? "")
                    }
                    Button("Block", systemImage: "hand.raised.fill") { blockConfirmTarget = contact }
                    Button("Report", systemImage: "flag.fill") { reportTarget = contact }
                } else {
                    Button("Leave", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                        vm.leaveGroup(id: contact.id, userId: appState.currentUser?.user_id ?? "")
                    }
                    if isGroupDeletable(contact) {
                        Button("Delete Group", systemImage: "trash.fill", role: .destructive) {
                            deleteGroupConfirmTarget = contact
                        }
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Theme.textSecondary)
                    .rotationEffect(.degrees(90))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("More actions for \(contact.name)")
        }
    }

    // ── Header: title · new (+) ─────────────────────────────────────────────
    // Task 20260921-remove-dead-chat-hamburger: this used to lead with a
    // decorative `line.3.horizontal` circle — the reference's hamburger has
    // no real destination in this app (unlike Notes, which repurposes its
    // hamburger for its existing filter/sort menu) — kept non-interactive
    // rather than a dead tap target. It still read as a dead/non-functional
    // button, so it was removed outright rather than kept as inert decoration.
    // Task 20260921-center-chat-title: the title is now visually centered in
    // the row, not merely leading-aligned. A naive single-Spacer swap (Text
    // then Spacer then button) only centers the title between the two screen
    // edges — the fixed-width 44x44 "+" button on the trailing edge, with
    // nothing balancing it on the leading edge, would still pull the title's
    // optical center to the left. Instead this mirrors the fixed-width
    // trailing button with an identically-sized invisible leading placeholder,
    // then centers the title between two Spacers flanking it symmetrically —
    // the same "equal-width flanking elements + symmetric Spacers" centering
    // technique already used by SessionCreatorSheet.sheetHeader in
    // ChatThreadView.swift. This intentionally departs from HeroHeader's
    // leading-title convention in DashboardComponents.swift — see the intake
    // spec's Scope section for why the two headers are no longer required to
    // stay in sync.
    private var header: some View {
        HStack {
            Circle()
                .fill(Color.clear)
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)
            Spacer()
            Text("Chat")
                .font(.system(size: 27, weight: .heavy))
                .foregroundColor(Theme.parchment)
            Spacer()
            Button(action: addAction) {
                Circle()
                    .fill(LinearGradient(colors: [Color(hex: "#EDAB3C"), Color(hex: "#D4922A"), Color(hex: "#B8761D")],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 44, height: 44)
                    .overlay(Image(systemName: "plus").font(.system(size: 16, weight: .bold)).foregroundColor(Color(hex: "#24170A")))
                    .shadow(color: .black.opacity(0.4), radius: 10, x: 0, y: 6)
            }
            .onboardingAnchor(selectedSegment == 0 ? .friendsPlusButton : selectedSegment == 1 ? .groupsPlusButton : nil)
            .accessibilityLabel(selectedSegment == 0 ? "Add friend" : selectedSegment == 1 ? "New group" : (askAiOn ? "New AI chat" : "New agent"))
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    // ── Friends / Groups / Agents pill toggle (replaces the native segmented Picker) ──
    private var scopeToggle: some View {
        HStack(spacing: 4) {
            segmentButton(0, "Friends")
            segmentButton(1, "Groups")
            segmentButton(2, askAiOn ? "Ask AI" : "Agents")
        }
        .padding(5)
        .background(
            Capsule().fill(Theme.parchment.opacity(0.07))
                .overlay(Capsule().stroke(Theme.parchment.opacity(0.13), lineWidth: 1))
        )
    }

    private func segmentButton(_ index: Int, _ label: String) -> some View {
        let isActive = selectedSegment == index
        return Button(action: { withMotionAwareAnimation(.spring(response: 0.28, dampingFraction: 0.85), reduceMotion: reduceMotion) { selectedSegment = index } }) {
            Text(label)
                .font(.system(size: 14.5, weight: .heavy))
                .foregroundColor(isActive ? Color(hex: "#24170A") : Theme.textSecondary)
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(
                    isActive
                        ? LinearGradient(colors: [Color(hex: "#D4922A"), Color(hex: "#EDAB3C")], startPoint: .leading, endPoint: .trailing)
                        : LinearGradient(colors: [.clear, .clear], startPoint: .leading, endPoint: .trailing)
                )
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .onboardingAnchor(index == 2 ? .agentsSegment : nil)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    // ── Friends list (mirrors MessagingSidebar friends section) ────────────────
    // `searchQuery` filters the already-loaded array client-side — no new
    // network calls or fields (see intake spec Open Questions: Search field).
    private var filteredFriends: [FSContact] {
        guard !searchQuery.isEmpty else { return vm.friends }
        return vm.friends.filter {
            $0.name.localizedCaseInsensitiveContains(searchQuery)
                || $0.preview.localizedCaseInsensitiveContains(searchQuery)
        }
    }

    private var friendsList: some View {
        Group {
            if vm.friends.isEmpty {
                emptyState(
                    icon:    "person.badge.plus",
                    message: "No friends yet.",
                    hint:    "Tap + to add a friend by username."
                )
            } else if filteredFriends.isEmpty {
                noMatchesState
            } else {
                List(filteredFriends) { contact in
                    // Task 20260922-chat-friend-nudge-button: nudgeState/
                    // onNudge are keyed off this specific contact.id, so each
                    // row reflects only its own friend's state -- see
                    // ChatViewModel.nudgeStates' doc comment.
                    ContactRow(
                        contact: contact,
                        nudgeState: vm.nudgeState(for: contact.id),
                        onNudge: {
                            Task {
                                await vm.sendNudge(userId: appState.currentUser?.user_id ?? "", friendId: contact.id)
                            }
                        },
                        onViewProfile: { profileContact = contact }
                    )
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 5, leading: 20, bottom: 5, trailing: 20))
                        .onTapGesture { activeContact = contact }
                        .onboardingFrameAnchor(contact.id == filteredFriends.first?.id ? .firstFriendRow : nil)
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                vm.removeFriend(id: contact.id, userId: appState.currentUser?.user_id ?? "")
                            } label: {
                                Label("Remove", systemImage: "person.badge.minus")
                            }
                        }
                        .swipeActions(edge: .leading) {
                            Button { profileContact = contact } label: {
                                Label("Profile", systemImage: "person.crop.circle")
                            }
                            .tint(Theme.gold)
                            Button { blockConfirmTarget = contact } label: {
                                Label("Block", systemImage: "hand.raised.fill")
                            }
                            .tint(.red)
                            Button { reportTarget = contact } label: {
                                Label("Report", systemImage: "flag.fill")
                            }
                            .tint(.orange)
                        }
                        // Task 20260913-chat-unread-badges: folded into this
                        // row's existing label rather than a separate
                        // accessible element for the dot glyph itself.
                        .accessibilityLabel(appState.rowAccessibilityLabel("Chat with \(contact.name)", contact: contact))
                }
                .listStyle(.plain)
                // Pull-to-refresh (task 20260831-interaction-polish-conventions)
                // — see ChatViewModel.refresh's comment. Friends/groups/agents
                // share the same fetch, so each of this file's three lists
                // wires the identical call.
                .refreshable {
                    await vm.refresh(service: appState.service, userId: appState.currentUser?.user_id ?? "")
                }
                .scrollContentBackground(.hidden)
                // Breathing room + top-edge feather (task
                // 20260831-notes-messages-list-scroll-blur): the search field
                // sits directly above this List with no gap, so rows
                // scrolling up used to hit a hard clip flush against it -- a
                // live scrolled-state screenshot of the equivalent Notes list
                // showed a card visibly colliding with/reading as
                // overlapping the row above, not just "unblurred."
                // `.contentMargins(.top:)` alone only offsets the AT-REST
                // position (scrollOffset 0); it does not create a persistent
                // gap once scrolled, since content still travels all the way
                // to the List's own top-edge frame boundary while scrolling.
                // The real fix needs both halves: the `.padding(.top:)`
                // below (OUTSIDE the List, after the mask) moves the List's
                // own clipping frame a genuine, scroll-independent
                // Theme.spacingLG away from the search field, so even a
                // fully-scrolled row's top edge stays clear of it -- no
                // overlap, ever, regardless of scroll offset.
                // `.contentMargins(.top:)` keeps a smaller matching inset so
                // the first row also isn't flush against the List's own
                // (now further-away) top edge at rest. scrollTopEdgeFeather
                // (Theme.swift) adapts NoteDetailView's ScrollView `.mask`
                // precedent for List so rows fade out smoothly as they
                // approach that inner top edge while scrolling, instead of
                // hard-clipping there. Neither of these is a background
                // overlay/panel -- both operate on the List's own frame/
                // alpha, nothing new is drawn behind or in front of it.
                .contentMargins(.top, Theme.spacingSM, for: .scrollContent)
                .contentMargins(.bottom, 110, for: .scrollContent)
                .scrollTopEdgeFeather()
                .padding(.top, Theme.spacingLG)
            }
        }
        .sheet(item: $reportTarget) { contact in
            ReportUserSheet(contact: contact) { reason, detail in
                Task {
                    do {
                        try await appState.service.reportUser(reportedUserId: contact.id, reason: reason, detail: detail)
                    } catch {
                        // A failed report previously gave the user no
                        // indication their abuse report never reached
                        // moderation (compile-errors #2).
                        reportError = (error as? LocalizedError)?.errorDescription
                            ?? "Could not send report. Please try again."
                    }
                }
                reportTarget = nil
            }
        }
        .confirmationDialog(
            "Block \(blockConfirmTarget?.name ?? "this user")?",
            isPresented: Binding(get: { blockConfirmTarget != nil }, set: { if !$0 { blockConfirmTarget = nil } }),
            titleVisibility: .visible
        ) {
            Button("Block", role: .destructive) {
                guard let contact = blockConfirmTarget else { return }
                let uid = appState.currentUser?.user_id ?? ""
                let wasActive = activeContact?.id == contact.id
                vm.friends.removeAll { $0.id == contact.id }
                if wasActive { activeContact = nil }
                Task {
                    do {
                        try await appState.service.blockUser(userId: uid, blockedId: contact.id)
                    } catch {
                        // Revert: the confirmation dialog tells the user
                        // they're now protected from this contact -- a
                        // failed block must not leave that claim false with
                        // no signal (compile-errors #2).
                        if !vm.friends.contains(where: { $0.id == contact.id }) {
                            vm.friends.append(contact)
                        }
                        blockError = (error as? LocalizedError)?.errorDescription
                            ?? "Could not block this user. Please try again."
                    }
                }
                blockConfirmTarget = nil
            }
            Button("Cancel", role: .cancel) { blockConfirmTarget = nil }
        } message: {
            Text("They won't be able to contact you or add you as a friend, and their existing content will be removed from your view. We'll be notified so we can review the situation.")
        }
    }

    // ── Groups list ────────────────────────────────────────────────────────────
    private var filteredGroups: [FSContact] {
        guard !searchQuery.isEmpty else { return vm.groups }
        return vm.groups.filter {
            $0.name.localizedCaseInsensitiveContains(searchQuery)
                || $0.preview.localizedCaseInsensitiveContains(searchQuery)
        }
    }

    private var groupsList: some View {
        Group {
            if vm.groups.isEmpty {
                emptyState(
                    icon:    "person.3",
                    message: "No groups yet.",
                    hint:    "Tap + to create a study group."
                )
            } else if filteredGroups.isEmpty {
                noMatchesState
            } else {
                List(filteredGroups) { contact in
                    // Task 20261008-group-row-thread-dropdown: the row now
                    // hosts an expandable "Threads" folder row beneath the
                    // card (20261022-ios-group-threads-folder). Row-open tap + a11y label live
                    // inside GroupRowWithThreads on the card only, so a thread
                    // tap never opens the group chat; swipe actions stay here.
                    GroupRowWithThreads(
                        contact: contact,
                        service: appState.service,
                        userId: appState.currentUser?.user_id ?? "",
                        accessibilityText: appState.rowAccessibilityLabel("Open group: \(contact.name)", contact: contact),
                        threadBadge: vm.threadBadge(forGroup: contact.id),
                        onOpenChat: { activeContact = contact },
                        onOpenThread: { thread in
                            // ChatThreadView consumes pendingThreadOpen once
                            // it has loaded (initial load + onChange).
                            appState.pendingThreadOpen = PendingThreadOpen(groupId: contact.id, threadId: thread.id)
                            activeContact = contact
                        }
                    )
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 5, leading: 20, bottom: 5, trailing: 20))
                        .onboardingFrameAnchor(contact.id == filteredGroups.first?.id ? .firstGroupRow : nil)
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                vm.leaveGroup(id: contact.id, userId: appState.currentUser?.user_id ?? "")
                            } label: {
                                Label("Leave", systemImage: "rectangle.portrait.and.arrow.right")
                            }
                        }
                        // "Delete Group" (task 20260916-group-leave-deletes-
                        // group): a visibly distinct action from "Leave"
                        // above -- separate edge, separate confirmation, and
                        // gated so it only appears where the caller would
                        // actually be authorized (mirrors
                        // GroupsManager.can_delete()'s own rule: a recorded
                        // creator must match the current user, or there's no
                        // recorded creator at all, in which case any current
                        // member -- which the viewer always is here -- is
                        // permitted). The backend re-checks this
                        // independently on DELETE /groups/{userId}/{groupId}
                        // regardless of what this client-side gate shows.
                        .swipeActions(edge: .leading) {
                            if isGroupDeletable(contact) {
                                Button(role: .destructive) {
                                    deleteGroupConfirmTarget = contact
                                } label: {
                                    Label("Delete Group", systemImage: "trash.fill")
                                }
                            }
                        }
                }
                .listStyle(.plain)
                // See friendsList's identical treatment above (task
                // 20260831-interaction-polish-conventions).
                .refreshable {
                    await vm.refresh(service: appState.service, userId: appState.currentUser?.user_id ?? "")
                }
                .scrollContentBackground(.hidden)
                // See friendsList's identical treatment above (task
                // 20260831-notes-messages-list-scroll-blur) -- same header,
                // same seam, same fix.
                .contentMargins(.top, Theme.spacingSM, for: .scrollContent)
                .contentMargins(.bottom, 110, for: .scrollContent)
                .scrollTopEdgeFeather()
                .padding(.top, Theme.spacingLG)
            }
        }
        .confirmationDialog(
            "Delete \(deleteGroupConfirmTarget?.name ?? "this group")?",
            isPresented: Binding(get: { deleteGroupConfirmTarget != nil }, set: { if !$0 { deleteGroupConfirmTarget = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete Group", role: .destructive) {
                guard let contact = deleteGroupConfirmTarget else { return }
                vm.deleteGroup(id: contact.id, userId: appState.currentUser?.user_id ?? "")
                if activeContact?.id == contact.id { activeContact = nil }
                deleteGroupConfirmTarget = nil
            }
            Button("Cancel", role: .cancel) { deleteGroupConfirmTarget = nil }
        } message: {
            Text("This permanently deletes the group for everyone in it, including its notes, messages, devotions, and sessions. This can't be undone.")
        }
        .alert("Couldn't Delete Group", isPresented: Binding(
            get: { vm.deleteGroupActionError != nil },
            set: { if !$0 { vm.deleteGroupActionError = nil } }
        )) {
            Button("OK", role: .cancel) { vm.deleteGroupActionError = nil }
        } message: {
            Text(vm.deleteGroupActionError ?? "")
        }
    }

    // True iff the current user is authorized to delete `contact` outright
    // (client-side mirror of GroupsManager.can_delete() -- see
    // FSContact.creatorId's doc comment). Only meaningful for a `.group`
    // contact; always false for a `.friend`.
    private func isGroupDeletable(_ contact: FSContact) -> Bool {
        guard contact.type == .group else { return false }
        guard let creatorId = contact.creatorId else { return true }
        return creatorId == (appState.currentUser?.user_id ?? "")
    }

    // ── AI agents list ─────────────────────────────────────────────────────────
    private var filteredAgents: [FSAgent] {
        guard !searchQuery.isEmpty else { return vm.agents }
        return vm.agents.filter { $0.displayLabel.localizedCaseInsensitiveContains(searchQuery) }
    }

    private var agentsList: some View {
        Group {
            if vm.agents.isEmpty {
                emptyState(
                    icon:    "brain",
                    message: "No agents yet.",
                    hint:    "Create an agent in Account settings."
                )
            } else if filteredAgents.isEmpty {
                noMatchesState
            } else {
                List(filteredAgents) { agent in
                    AgentRow(agent: agent)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 5, leading: 20, bottom: 5, trailing: 20))
                        .onTapGesture { activeAgent = agent }
                        .onboardingAnchor(agent.id == filteredAgents.first?.id ? .studyPartnerRow : nil)
                        .accessibilityLabel("Chat with agent: \(agent.displayLabel)")
                }
                .listStyle(.plain)
                // See friendsList's identical treatment above (task
                // 20260831-interaction-polish-conventions).
                .refreshable {
                    await vm.refresh(service: appState.service, userId: appState.currentUser?.user_id ?? "")
                }
                .scrollContentBackground(.hidden)
                // See friendsList's identical treatment above (task
                // 20260831-notes-messages-list-scroll-blur) -- same header,
                // same seam, same fix.
                .contentMargins(.top, Theme.spacingSM, for: .scrollContent)
                .contentMargins(.bottom, 110, for: .scrollContent)
                .scrollTopEdgeFeather()
                .padding(.top, Theme.spacingLG)
            }
        }
    }

    private var loadingView: some View {
        VStack { Spacer(); ProgressView().tint(Theme.gold); Spacer() }
    }

    private func addAction() {
        switch selectedSegment {
        case 0: showAddFriend = true
        case 1: showAddGroup  = true
        default:
            if askAiOn { startNewAskAiChat() } else { showNewAgent = true }
        }
    }

    // ── Ask AI (flag ask_ai_default_agent) ─────────────────────────────────────
    // Task 20261106-remove-agents-ask-ai. Flag off = the agents list above,
    // unchanged. Flag on: the third segment lists the user's chats with the one
    // built-in AI; rows open that chat (via the last-visited store) and "+"
    // starts a new one. The list is cached; a failed refresh keeps it.
    @ViewBuilder private var aiSegment: some View {
        if askAiOn { askAiList } else { agentsList }
    }
    private var askAiOn: Bool { appState.capabilities.askAiEnabled }
    private var agentErrorTitle: String { askAiOn ? "Couldn't Start Chat" : "Couldn't Create Agent" }

    private func openAskAi(chatId: String?) {
        let uid = appState.currentUser?.user_id ?? ""
        if let chatId {
            AgentLastVisitedChatStore().set(chatId, userId: uid, agentId: FSAgent.askAiId)
        }
        activeAgent = FSAgent.askAi
    }

    private func startNewAskAiChat() {
        let uid = appState.currentUser?.user_id ?? ""
        Task {
            if let chat = await vm.createAskAiChat(userId: uid) { openAskAi(chatId: chat.id) }
        }
    }

    private var filteredAskAiChats: [FSAgentChat] {
        guard !searchQuery.isEmpty else { return vm.askAiChats }
        return vm.askAiChats.filter { $0.displayTitle.localizedCaseInsensitiveContains(searchQuery) }
    }

    private var askAiList: some View {
        VStack(spacing: 0) {
            if vm.askAiRefreshFailed {
                HStack {
                    Text(vm.askAiChats.isEmpty ? "Couldn't load your chats." : "Couldn't refresh. Showing saved chats.")
                        .font(.inter(Theme.fontSM))
                        .foregroundColor(Theme.textSecondary)
                    Spacer()
                    Button("Retry") {
                        Task { await vm.refresh(service: appState.service, userId: appState.currentUser?.user_id ?? "") }
                    }
                    .font(.inter(Theme.fontSM))
                    .foregroundColor(Theme.gold)
                    .frame(minWidth: 44, minHeight: 44)
                }
                .padding(.horizontal, 20)
                .padding(.top, Theme.spacingSM)
            }
            if vm.askAiChats.isEmpty {
                if vm.askAiRefreshFailed {
                    Spacer()
                } else {
                    VStack(spacing: Theme.spacingMD) {
                        emptyState(icon: "brain", message: "No AI chats yet.", hint: "")
                        Button("Start a chat") { startNewAskAiChat() }
                            .font(.inter(Theme.fontBody, weight: .bold))
                            .foregroundColor(Theme.gold)
                            .frame(minHeight: 44)
                    }
                }
            } else if filteredAskAiChats.isEmpty {
                noMatchesState
            } else {
                List(filteredAskAiChats) { chat in
                    AskAiChatRow(chat: chat)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 5, leading: 20, bottom: 5, trailing: 20))
                        .onTapGesture { openAskAi(chatId: chat.id) }
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.isButton)
                        .accessibilityLabel("AI chat: \(chat.displayTitle)")
                        .askAiChatRowActions(chat, model: askAiChatActions)
                }
                .listStyle(.plain)
                .refreshable {
                    await vm.refresh(service: appState.service, userId: appState.currentUser?.user_id ?? "")
                }
                .scrollContentBackground(.hidden)
                .contentMargins(.top, Theme.spacingSM, for: .scrollContent)
                .contentMargins(.bottom, 110, for: .scrollContent)
                .scrollTopEdgeFeather()
                .animation(reduceMotion ? nil : .default, value: filteredAskAiChats.map(\.id))
                .padding(.top, Theme.spacingLG)
            }
        }
        // On the container, so it survives the list emptying.
        .askAiChatActionsHost(askAiChatActions,
            rename: { id, title in
                try await vm.renameAskAiChat(id, title: title, userId: appState.currentUser?.user_id ?? "")
            },
            delete: { id in
                try await vm.deleteAskAiChat(id, userId: appState.currentUser?.user_id ?? "")
            })
    }

    @ViewBuilder
    private func emptyState(icon: String, message: String, hint: String) -> some View {
        VStack(spacing: Theme.spacingMD) {
            Spacer()
            Image(systemName: icon)
                .font(.system(size: 40, weight: .light))
                .foregroundColor(Theme.gold.opacity(0.30))
            Text(message)
                .font(.system(size: Theme.fontBody))
                .foregroundColor(Theme.textSecondary)
            Text(hint)
                .font(.system(size: Theme.fontSM))
                .foregroundColor(Theme.textMuted)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .padding()
        .accessibilityLabel("\(message) \(hint)")
    }

    private var noMatchesState: some View {
        VStack(spacing: Theme.spacingMD) {
            Spacer()
            Image(systemName: "magnifyingglass")
                .font(.system(size: 34, weight: .light))
                .foregroundColor(Theme.gold.opacity(0.30))
            Text("No matches for \u{201C}\(searchQuery)\u{201D}")
                .font(.system(size: Theme.fontBody))
                .foregroundColor(Theme.textSecondary)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .padding()
        .accessibilityLabel("No matches for \(searchQuery)")
    }
}

// ── ViewModel ─────────────────────────────────────────────────────────────────
@MainActor
final class ChatViewModel: ObservableObject {
    var service: DataServiceProtocol = MockDataService.shared
    // Task 20261001-chat-pagination: SF capabilities snapshot (set by
    // ChatRootView). false/missing = legacy full-history previews; on =
    // limit=1 previews. Starts fail-closed (.allOff).
    var capabilities: FSCapabilities = .allOff

    @Published var friends:   [FSContact] = []
    @Published var groups:    [FSContact] = []
    @Published var agents:    [FSAgent]   = []
    /// Task 20261106-remove-agents-ask-ai: the user's chats with the one
    /// built-in AI (flag ask_ai_default_agent). Cached under askAiChats:<uid>.
    @Published var askAiChats: [FSAgentChat] = []
    /// True when the last Ask AI chat-list refresh threw; the cached list (if
    /// any) stays on screen and the UI shows a non-blocking retry banner.
    @Published var askAiRefreshFailed = false
    // Bumped by a successful create/rename/delete so older list reads are dropped.
    private var askAiGeneration = 0
    private var mutatingAskAiChatIds = Set<String>()
    var lastVisitedChats = AgentLastVisitedChatStore()
    @Published var isLoading  = true
    /// Bumped only when a contacts fetch succeeds (never for the cache-first
    /// render or a failed fetch). BadgeCountsStore seeds the unread baseline on it.
    @Published private(set) var contactsSyncVersion = 0
    /// Task 20261208-chat-thread-badge-spacing: per-group state behind the red
    /// dot on each Groups-list "Threads" folder row, keyed by lowercased group
    /// id. Seeded from each group's `threadUnreadCount` and kept live by
    /// FSThreadChange (.read / .unreadIncrement / .deleted) so it works before
    /// a dropdown is ever expanded. Rules live in FSGroupThreadBadge.
    @Published private(set) var threadBadges: [String: FSGroupThreadBadge] = [:]
    private var threadChangeObserver: NSObjectProtocol?

    init() {
        threadChangeObserver = NotificationCenter.default.addObserver(
            forName: FSThreadChange.notification, object: nil, queue: .main) { [weak self] note in
            guard let change = FSThreadChange.from(note) else { return }
            Task { @MainActor in self?.applyThreadChange(change) }
        }
    }

    deinit {
        if let threadChangeObserver { NotificationCenter.default.removeObserver(threadChangeObserver) }
    }

    func threadBadge(forGroup id: String) -> FSGroupThreadBadge {
        threadBadges[id.lowercased()] ?? FSGroupThreadBadge()
    }

    func applyThreadChange(_ change: FSThreadChange) {
        let key = change.groupId.lowercased()
        let current = threadBadges[key] ?? FSGroupThreadBadge()
        let next = current.applying(change)
        if next != current { threadBadges[key] = next }
    }
    // Surfaces createGroup rejections (see ChatRootView's showAddGroup sheet)
    // instead of the previous silent `try?` no-op — backend step 8 finding #1.
    @Published var groupError: String? = nil
    /// True when `groupError` came from the Home "Ways to explore" card, so only
    /// Home's alert presents it (both tabs stay mounted in the TabView and
    /// would otherwise both bind to the same error).
    @Published var groupErrorFromHome = false

    /// Alert gating: each surface only presents errors that it initiated.
    func showsGroupError(onHome: Bool) -> Bool {
        groupError != nil && groupErrorFromHome == onHome
    }

    /// Shared create-group path (Chat tab and the Home "Ways to explore" card).
    /// A rejected create (e.g. the group_router content-filter 422 on a
    /// disallowed title) surfaces via `groupError` instead of silently no-opping.
    func createGroup(title: String, memberIds: [String], userId: String,
                     service: DataServiceProtocol, fromHome: Bool = false) async {
        do {
            try await service.createGroup(
                userId: userId,
                groupId: UUID().uuidString,
                title: title,
                users: [userId] + memberIds
            )
            await load(service: service, userId: userId)
            OnboardingEngine.shared.report(.groupCreated)   // chat tour: the server accepted it
        } catch {
            groupErrorFromHome = fromHome
            groupError = (error as? LocalizedError)?.errorDescription ?? "Could not create group."
            OnboardingEngine.shared.reportFailure(.groupCreated, message: "We couldn't create that group. Try again.")
        }
    }
    // Same pattern for createAgent — NetworkService.createAgent now uses
    // checkedRequestRaw and throws instead of fabricating a fake FSAgent with
    // a client-generated id on failure (backend step 11 finding #2).
    @Published var agentError: String? = nil
    // Surfaced by removeFriend/leaveGroup below on a failed mutating call —
    // both used to be a bare optimistic-remove-then-`try?` no-op with no
    // revert and no signal to the user (compile-errors #2).
    @Published var friendActionError: String? = nil
    @Published var groupActionError:  String? = nil
    // Distinct from groupActionError (leave) so a failed owner-gated delete
    // surfaces its own message rather than one worded for "leaving" (task
    // 20260916-group-leave-deletes-group).
    @Published var deleteGroupActionError: String? = nil

    // Task 20260922-chat-friend-nudge-button: per-friend nudge UI state,
    // keyed by contact.id (a friend contact's id doubles as its friend_id --
    // see FSContact.id's usage in removeFriend below) rather than one shared
    // value like DashboardViewModel.checkInNudgeState -- this list can show
    // many friends at once, so nudging one must never move another row's
    // displayed state. Same NudgeUIState/NudgeResult contract as
    // DashboardViewModel.sendCheckInNudge, via the shared NudgeUIState.from(_:)
    // mapping (DashboardComponents.swift). Never reset on load/refresh -- an
    // in-flight or already-resolved nudge for a friend still on screen has no
    // reason to forget its state just because the list re-fetched.
    @Published private var nudgeStates: [String: NudgeUIState] = [:]

    /// The display state for a given friend's nudge control -- `.idle` for
    /// any friend never nudged this session.
    func nudgeState(for friendId: String) -> NudgeUIState {
        nudgeStates[friendId] ?? .idle
    }

    // Mirrors DashboardViewModel.sendCheckInNudge's idle -> sending ->
    // {sent, rateLimited, failed -> idle} lifecycle exactly, scoped to one
    // friend's own dictionary entry instead of a single shared property.
    // `.sending` on that entry is itself the re-entrancy guard, same as
    // Dashboard's.
    func sendNudge(userId: String, friendId: String) async {
        guard nudgeState(for: friendId) != .sending else { return }
        nudgeStates[friendId] = .sending
        let result = await service.sendNudge(userId: userId, friendId: friendId)
        nudgeStates[friendId] = NudgeUIState.from(result)
        if result == .failed {
            // Brief, transient pulse then back to tappable -- see
            // DashboardViewModel.sendCheckInNudge's identical comment.
            try? await Task.sleep(nanoseconds: 300_000_000)
            // Only revert if this friend's entry is still the same failed
            // pulse just set -- the `.sending` guard above already prevents
            // an overlapping second send for the same friend, but this keeps
            // the revert scoped to its own entry regardless.
            if nudgeStates[friendId] == .failed {
                nudgeStates[friendId] = .idle
            }
        }
    }

    // Guards against a duplicate fetch when this instance is shared between
    // StartupCoordinator (which calls load() once up front to gate the
    // startup loading screen) and this screen's own `.task` (which also
    // calls load() the first time ChatRootView is lazily mounted).
    private var hasLoadedOnce = false

    func load(service: DataServiceProtocol, userId: String) async {
        guard !hasLoadedOnce else { return }
        hasLoadedOnce = true
        await fetchAndCache(service: service, userId: userId, showLoadingSpinner: true)
    }

    /// Pull-to-refresh entry point (task 20260831-interaction-polish-conventions)
    /// — see NotesViewModel.refresh's identical rationale: re-runs `load()`'s
    /// fetch+cache-write flow bypassing the StartupCoordinator dedup guard,
    /// without flipping `isLoading` (which ChatRootView's body uses to swap
    /// its whole content for a loading state) so an already-populated
    /// friends/groups/agents list isn't replaced mid-refresh.
    func refresh(service: DataServiceProtocol, userId: String) async {
        await fetchAndCache(service: service, userId: userId, showLoadingSpinner: false)
    }

    private func fetchAndCache(service: DataServiceProtocol, userId: String, showLoadingSpinner: Bool) async {
        self.service = service
        if showLoadingSpinner { isLoading = true }
        defer { if showLoadingSpinner { isLoading = false } }

        // ── Cache-first: show last-known contacts/agents instantly ───────────────
        if let cached: [FSContact] = await DiskCache.shared.load([FSContact].self, forKey: "friends:\(userId)") {
            friends = cached
            if showLoadingSpinner { isLoading = false }
        }
        if let cached: [FSContact] = await DiskCache.shared.load([FSContact].self, forKey: "groupContacts:\(userId)") {
            groups = cached
            // Last known badge for groups with no state yet; never overwrites
            // live state with the older cached aggregate.
            threadBadges = FSGroupThreadBadge.seeding(threadBadges, from: cached, at: .distantPast, onlyMissing: true)
        }
        if let cached: [FSAgent] = await DiskCache.shared.load([FSAgent].self, forKey: "agents:\(userId)") {
            agents = cached
        }

        let askAi = capabilities.askAiEnabled
        let askAiStart = askAiGeneration
        if askAi, let cached: [FSAgentChat] = await DiskCache.shared.load([FSAgentChat].self, forKey: "askAiChats:\(userId)"),
           askAiStart == askAiGeneration {
            askAiChats = cached
        }

        async let contactsTask = try? service.fetchContacts(userId: userId, capabilities: capabilities)
        // Flag on: no agents are fetched or cached (agents:<uid> is left
        // untouched); the AI chat list is fetched instead.
        async let agentsTask: [FSAgent]? = askAi ? nil : (try? service.fetchAgents(userId: userId))
        async let askAiTask: [FSAgentChat]? = askAi ? (try? service.fetchAgentChats(userId: userId, agentId: FSAgent.askAiId)) : nil

        // Bug fix (cache-clobber sweep, task
        // 20260905-pull-to-refresh-cache-clobber): `try?` collapsed a failed
        // fetchContacts/fetchAgents to `([], [:])`/`[]`, which then got
        // written unconditionally over the cache-loaded friends/groups/
        // agents above -- a transient failure wiped all three lists to
        // empty instead of just leaving stale-but-real data on screen.
        // Mirrors DashboardViewModel.load()/NotesViewModel.fetchAndCache:
        // only splice a fetch's result in on its own proven (non-nil)
        // success; each of the two independent fetches keeps whatever was
        // already there if it alone fails.
        if let (contacts, _) = await contactsTask {
            // Sort each list so the conversation with the most recent message is first.
            friends = contacts.filter { $0.type == .friend }.sorted { $0.lastMessageAt > $1.lastMessageAt }
            groups  = contacts.filter { $0.type == .group  }.sorted { $0.lastMessageAt > $1.lastMessageAt }
            // A nil aggregate (missing field, failed group fetch) keeps the
            // last known badge for that group (preserve-cache).
            threadBadges = FSGroupThreadBadge.seeding(threadBadges, from: groups, at: Date())
            contactsSyncVersion += 1
        }
        if let fetchedAgents = await agentsTask {
            agents = fetchedAgents
        }
        // Throw-not-fabricate / preserve-cache: only a proven success replaces
        // the Ask AI list; a failure keeps what is shown and flags the banner.
        if askAi {
            let result = await askAiTask
            // Older than a local change: it must not bring a deleted chat back.
            if askAiStart == askAiGeneration {
                if let fetchedChats = result {
                    askAiChats = fetchedChats
                    askAiRefreshFailed = false
                    await DiskCache.shared.save(fetchedChats, forKey: "askAiChats:\(userId)")
                } else {
                    askAiRefreshFailed = true
                }
            }
        }

        // ── Write fresh data back to the cache ───────────────────────────────────
        // agents:<uid> multi-writer audit (task 20260910-refresh-clobber-
        // live-rootcause, cache_ownership_rule): AccountViewModel.load() also
        // writes this exact key. Confirmed identical in scope/shape to that
        // write -- both source the full per-user agent list from the same
        // `service.fetchAgents(userId:)` call with no filtering difference
        // (unlike DashboardView's now-fixed personal-only notes write, which
        // read from a DIFFERENT, narrower endpoint than NotesViewModel's own
        // "notes:<uid>" writer). Either writer landing last still writes the
        // same authoritative shape, so this key is left shared rather than
        // split -- see AccountViewModel.swift's matching comment.
        await DiskCache.shared.save(friends, forKey: "friends:\(userId)")
        await DiskCache.shared.save(groups,  forKey: "groupContacts:\(userId)")
        if !askAi { await DiskCache.shared.save(agents, forKey: "agents:\(userId)") }
    }

    /// Starts a new Ask AI chat; on success it is prepended to the list and
    /// cache. On failure (including the chat cap) `agentError` carries the
    /// message and nothing is fabricated.
    func createAskAiChat(userId: String) async -> FSAgentChat? {
        do {
            let chat = try await service.createAgentChat(userId: userId, agentId: FSAgent.askAiId)
            askAiGeneration += 1
            askAiChats.insert(chat, at: 0)
            await DiskCache.shared.save(askAiChats, forKey: "askAiChats:\(userId)")
            return chat
        } catch {
            agentError = (error as? LocalizedError)?.errorDescription ?? "Could not start a new chat."
            return nil
        }
    }

    // Rename / delete: the list, cache and last-visited chat change only after
    // server success. Errors are thrown to the surface that asked.

    func renameAskAiChat(_ chatId: String, title: String, userId: String) async throws {
        guard !mutatingAskAiChatIds.contains(chatId) else { throw AgentChatMutationError.busy }
        mutatingAskAiChatIds.insert(chatId)
        defer { mutatingAskAiChatIds.remove(chatId) }
        let renamed: FSAgentChat
        do {
            renamed = try await service.renameAgentChat(userId: userId, chatId: chatId, title: title)
        } catch AgentChatMutationError.notFound {
            await refreshAskAiChats(userId: userId)
            throw AgentChatMutationError.notFound
        }
        askAiGeneration += 1
        // Only a list holding this chat is written (never an unloaded one).
        guard askAiChats.contains(where: { $0.id == chatId }) else { return }
        askAiChats = askAiChats.map { $0.id == chatId ? $0.retitled(renamed.title) : $0 }
        await DiskCache.shared.save(askAiChats, forKey: "askAiChats:\(userId)")
    }

    func deleteAskAiChat(_ chatId: String, userId: String) async throws {
        guard !mutatingAskAiChatIds.contains(chatId) else { throw AgentChatMutationError.busy }
        mutatingAskAiChatIds.insert(chatId)
        defer { mutatingAskAiChatIds.remove(chatId) }
        do {
            try await service.deleteAgentChat(userId: userId, chatId: chatId)
        } catch AgentChatMutationError.notFound {
            await refreshAskAiChats(userId: userId)
            throw AgentChatMutationError.notFound
        }
        askAiGeneration += 1
        agentError = nil   // a slot is free
        lastVisitedChats.remove(chatId, userId: userId, agentId: FSAgent.askAiId)
        guard askAiChats.contains(where: { $0.id == chatId }) else { return }
        askAiChats.removeAll { $0.id == chatId }
        await DiskCache.shared.save(askAiChats, forKey: "askAiChats:\(userId)")
    }

    private func refreshAskAiChats(userId: String) async {
        let generation = askAiGeneration
        let fetched = try? await service.fetchAgentChats(userId: userId, agentId: FSAgent.askAiId)
        guard generation == askAiGeneration else { return }
        guard let fetched else {
            askAiRefreshFailed = true
            return
        }
        askAiChats = fetched
        askAiRefreshFailed = false
        await DiskCache.shared.save(fetched, forKey: "askAiChats:\(userId)")
    }

    func createAgent(role: String, userId: String) async {
        do {
            let agent = try await service.createAgent(userId: userId, role: role)
            agents.append(agent)
        } catch {
            agentError = (error as? LocalizedError)?.errorDescription ?? "Could not create agent."
        }
    }

    func removeFriend(id: String, userId: String) {
        let previous = friends
        friends.removeAll { $0.id == id }
        Task {
            do {
                try await service.removeFriend(userId: userId, friendId: id)
            } catch {
                friends = previous
                friendActionError = (error as? LocalizedError)?.errorDescription ?? "Could not remove friend."
            }
        }
    }

    func leaveGroup(id: String, userId: String) {
        let previous = groups
        groups.removeAll { $0.id == id }
        Task {
            do {
                try await service.leaveGroup(userId: userId, groupId: id)
            } catch {
                groups = previous
                groupActionError = (error as? LocalizedError)?.errorDescription ?? "Could not leave group."
            }
        }
    }

    // Task 20260916-group-leave-deletes-group: the deliberate, owner-gated
    // whole-group deletion, distinct from leaveGroup above. Same optimistic-
    // remove-then-revert-on-failure shape as leaveGroup/removeFriend -- a
    // server-side 403 (caller not authorized, e.g. the client-side
    // affordance gate in ChatRootView was stale) reverts the removal and
    // surfaces deleteGroupActionError rather than silently no-opping.
    func deleteGroup(id: String, userId: String) {
        let previous = groups
        groups.removeAll { $0.id == id }
        Task {
            do {
                try await service.deleteGroup(userId: userId, groupId: id)
            } catch {
                groups = previous
                deleteGroupActionError = (error as? LocalizedError)?.errorDescription ?? "Could not delete group."
            }
        }
    }
}

// ── Relative-time helper (pure; derives only from the existing
//    FSContact.lastMessageAt ISO string — no new field, no fabricated data) ────
private func chatRelativeTime(_ iso: String) -> String {
    guard !iso.isEmpty else { return "" }
    let withFraction = ISO8601DateFormatter()
    withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let plain = ISO8601DateFormatter()
    plain.formatOptions = [.withInternetDateTime]
    guard let date = withFraction.date(from: iso) ?? plain.date(from: iso) else { return "" }

    let diff = Date().timeIntervalSince(date)
    if diff < 60      { return "now" }
    if diff < 3_600   { return "\(Int(diff / 60))m" }
    if diff < 86_400  { return "\(Int(diff / 3_600))h" }
    if diff < 604_800 { return "\(Int(diff / 86_400))d" }
    return "\(Int(diff / 604_800))w"
}

// ── Search field ────────────────────────────────────────────────────────────
// Wired to filter the already-loaded friends/groups/agents arrays client-side
// (see ChatRootView.filteredFriends/filteredGroups/filteredAgents) — no new
// network calls or data surface (see intake spec Open Questions: Search field).
struct ChatSearchField: View {
    @Binding var text: String

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(Theme.parchment.opacity(0.4))
            TextField("", text: $text, prompt: Text("Search conversations")
                .foregroundColor(Theme.parchment.opacity(0.4)))
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(Theme.parchment)
                .textInputAutocapitalization(.never)
                .accessibilityLabel("Search conversations")
            if !text.isEmpty {
                Button(action: { text = "" }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundColor(Theme.parchment.opacity(0.35))
                }
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 42)
        .background(Capsule().fill(Theme.parchment.opacity(0.06)))
        .overlay(Capsule().stroke(Theme.parchment.opacity(0.12), lineWidth: 1))
    }
}

// ── Contact row (mirrors ChatThreadRow in ChatRedesign.swift) ─────────────────
// Task 20260913-chat-unread-badges: the unread dot below replaces this
// comment's prior "intentionally omitted, no unread-tracking system exists
// yet" note -- that deferral is resolved now via AppState.hasUnread(_:), a
// real per-conversation last-read marker compared against FSContact's own
// existing lastMessageAt, not fabricated data. Online-status stays omitted
// (a separate, still-deferred feature -- see file header). The relative
// timestamp still derives purely from lastMessageAt via chatRelativeTime(_:).
struct ContactRow: View {
    let contact: FSContact
    // Task 20260922-chat-friend-nudge-button: both default to a no-op state
    // so this same struct keeps rendering unchanged for groupsList's call
    // site below. Even when a caller does pass a real onNudge, the button
    // only ever renders for a `.friend` contact (see body) -- groups/agents
    // never get one, per the intake spec's scope.
    var nudgeState: NudgeUIState = .idle
    var onNudge: (() -> Void)? = nil
    /// iPad workspace list row: 32pt avatar + name only, no card (screenshot 3).
    var compact: Bool = false
    /// Task 20261030-user-profiles: tapping a friend's avatar opens their
    /// profile (the row body still opens the chat). nil for groups/agents.
    var onViewProfile: (() -> Void)? = nil
    @EnvironmentObject var appState: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if compact { compactBody } else { fullBody }
    }

    /// Avatar tap target; a no-op unless this is a friend row with a handler.
    private func profileTap<V: View>(_ avatar: V) -> some View {
        avatar.onTapGesture { if contact.type == .friend { onViewProfile?() } }
    }

    private var compactBody: some View {
        HStack(spacing: 10) {
            profileTap(AvatarView(
                initial: String(contact.name.prefix(1)).uppercased(),
                photoURL: contact.photoUrl,
                diameter: WorkspaceLayout.compactRowAvatar,
                fillColor: Theme.gold.opacity(0.2),
                textColor: Theme.goldLight
            ))
            .overlay(alignment: .topLeading) {
                if appState.hasUnread(contact) {
                    Circle().fill(Theme.error).frame(width: 10, height: 10)
                        .overlay(Circle().stroke(Theme.bgPage, lineWidth: 2))
                }
            }
            .overlay(alignment: .topTrailing) { JoinRequestRowDot(contact: contact, size: 10) }
            .accessibilityHidden(true)
            Text(contact.name)
                .font(.system(size: Theme.fontSM, weight: .semibold))
                .foregroundColor(Theme.parchment)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .frame(minHeight: 44)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.clear))
    }

    private var fullBody: some View {
        HStack(spacing: 13) {
            // Task 20260905-profile-photo-avatar-gaps: `contact.photoUrl` is
            // already populated for a friend contact (nil for a group,
            // correctly falling back to initials there) -- it was simply
            // unused by this row before this fix.
            // fillColor: .clear -- AvatarView only takes a flat Color, so the
            // original gradient backdrop lives in `.background` below instead
            // and shows through underneath the initial/photo exactly as before.
            profileTap(AvatarView(
                initial: String(contact.name.prefix(1)).uppercased(),
                photoURL: contact.photoUrl,
                diameter: 48,
                fillColor: .clear,
                textColor: Theme.goldLight
            ))
            .background(
                Circle().fill(LinearGradient(colors: [Color(hex: "#EDAB3C").opacity(0.32), Color(hex: "#B8761D").opacity(0.2)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
            )
            .overlay(Circle().stroke(Theme.gold.opacity(0.5), lineWidth: 1))
            // Task 20260913-chat-unread-badges: design-notes.md's row
            // treatment -- a plain dot (no number; FSContact carries no
            // per-conversation message count to show honestly), anchored to
            // the avatar's own top-left corner since that's the stable
            // visual anchor shared by both the friends and groups rows (this
            // same ContactRow reused for both, per contact.type). Only
            // inserted when unread -- not merely hidden/opacity 0 -- so a
            // read row shows no badge at all.
            .overlay(alignment: .topLeading) {
                if appState.hasUnread(contact) {
                    Circle()
                        .fill(Theme.error)
                        .frame(width: 12, height: 12)
                        .overlay(Circle().stroke(Theme.bgPage, lineWidth: 2))
                        .offset(x: -2, y: -2)
                        .transition(.unreadBadge(reduceMotion: reduceMotion))
                }
            }
            .overlay(alignment: .topTrailing) { JoinRequestRowDot(contact: contact) }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(contact.name)
                        .font(.system(size: 15.5, weight: .heavy))
                        .foregroundColor(Theme.parchment)
                        .lineLimit(1)
                    if contact.type == .group {
                        Image(systemName: "person.3.fill")
                            .font(.system(size: 10))
                            .foregroundColor(Theme.gold.opacity(0.55))
                    }
                    Spacer(minLength: 0)
                    let timeLabel = chatRelativeTime(contact.lastMessageAt)
                    if !timeLabel.isEmpty {
                        Text(timeLabel)
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(Theme.textMuted)
                    }
                }

                if !contact.preview.isEmpty {
                    Text(contact.preview)
                        .font(.system(size: 13))
                        .foregroundColor(Theme.parchment.opacity(0.6))
                        .lineLimit(1)
                }
            }

            // Task 20260922-chat-friend-nudge-button: friend-only, and only
            // when the caller actually wired a handler -- groupsList's call
            // site never passes one, so a `.group` row never shows this even
            // though it's the same ContactRow struct.
            if contact.type == .friend, let onNudge {
                ChatNudgeButton(friendName: contact.name, nudgeState: nudgeState, onTap: onNudge)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .glassCard(cornerRadius: 20)
    }
}

// ── Chat friend nudge control ────────────────────────────────────────────────
// Task 20260922-chat-friend-nudge-button: a chat-list-scaled sibling of
// Dashboard's CheckInRow nudge button (DashboardComponents.swift) -- same
// bell/checkmark/spinner/failed-pulse visual language, driven by the same
// NudgeUIState, and the same `.buttonStyle(.plain)`-inside-an-HStack trick
// that keeps this tap from also triggering ContactRow's ancestor
// `.onTapGesture` (opens the chat thread) in ChatRootView.friendsList. Sized
// down (36pt vs. CheckInRow's 56pt) to fit this denser list row rather than
// reusing CheckInRow's exact view code -- per the intake spec's Preference
// profile (Q12), a similar-but-not-identical control is an acceptable,
// even preferred, starting point until a second identical reuse case
// actually appears; the two share only the underlying NudgeUIState/
// NudgeResult contract (NudgeUIState.from(_:)), not this view.
struct ChatNudgeButton: View {
    let friendName:  String
    let nudgeState:  NudgeUIState
    let onTap:       () -> Void

    private var iconName: String {
        switch nudgeState {
        case .sent, .rateLimited: return "checkmark"
        default:                  return "checkmark"
        }
    }

    // Same disabled rule as CheckInRow: locked once a send has actually
    // landed somewhere (sending/sent/rateLimited); `.failed` stays tappable
    // since that's the one outcome meant to invite an immediate retry.
    private var isDisabled: Bool {
        switch nudgeState {
        case .sending, .sent, .rateLimited: return true
        case .idle, .failed:                return false
        }
    }

    private var accessibilityText: String {
        switch nudgeState {
        case .sent, .rateLimited: return "Nudge sent to \(friendName)"
        default:                  return "Nudge \(friendName)"
        }
    }

    // Task 20260923-chat-nudge-button-circle-removal: the two-layer gold-
    // gradient/dark-fill Circle backdrop is gone -- only the bare glyph
    // renders now. The failed-state signal that used to be a red Circle
    // overlay (Theme.error.opacity pulse) is re-expressed as a tint directly
    // on the glyph itself, still driven by the same `.easeOut(duration: 0.3)`
    // transition so the "that didn't land, try again" flash reads exactly as
    // eased/non-linear as before (Preference profile Q9) and stays a color-
    // only change, not a heavier new affordance (Q10.1). Icon bumped
    // 12pt -> 14pt since it's now the control's sole visible element rather
    // than content sitting inside a 31pt plate (Q12.3) -- contrast against
    // this row's actual glassCard/bgPage backdrop was re-verified (~9:1,
    // comfortably above the WCAG AA 3:1 non-text floor) so Theme.goldLight
    // carries forward unchanged for idle/sent/sending.
    var body: some View {
        Button(action: onTap) {
            Group {
                if nudgeState == .sending {
                    ProgressView().tint(Theme.goldLight).scaleEffect(0.65)
                } else if nudgeState == .sent || nudgeState == .rateLimited {
                    Image(systemName: iconName)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(Theme.goldLight)
                } else {
                    // Flat "Knock" glyph (SQUIDWARD, revision-knock-gold);
                    // flatColor carries the failed-state tint like the old
                    // SF Symbol's foregroundColor did.
                    KnockGlyph(size: 22, flat: true,
                               flatColor: nudgeState == .failed ? Theme.error : Theme.goldLight)
                        .accessibilityHidden(true)
                }
            }
            // Circle removal must not silently shrink the tappable region
            // down to the glyph's own tiny intrinsic size -- this invisible
            // frame + contentShape keeps the same 36x36pt hit area the old
            // outer Circle used to define, just without drawing it.
            .frame(width: 36, height: 36)
            .contentShape(Rectangle())
            .animation(.easeOut(duration: 0.3), value: nudgeState)
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .accessibilityLabel(accessibilityText)
    }
}

// ── Agent row ─────────────────────────────────────────────────────────────────
struct AgentRow: View {
    let agent: FSAgent

    var body: some View {
        HStack(spacing: 13) {
            Circle()
                .fill(LinearGradient(colors: [Color(hex: "#EDAB3C").opacity(0.28), Color(hex: "#B8761D").opacity(0.16)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: 48, height: 48)
                .overlay(Circle().stroke(Theme.gold.opacity(0.5), lineWidth: 1))
                .overlay(Image(systemName: "brain").foregroundColor(Theme.goldLight))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(agent.displayLabel)
                    .font(.system(size: 15.5, weight: .heavy))
                    .foregroundColor(Theme.parchment)
                    .lineLimit(1)
                Text(agent.enabled ? "Active" : "Disabled")
                    .font(.system(size: 12))
                    .foregroundColor(agent.enabled ? Theme.success.opacity(0.85) : Theme.textMuted)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .glassCard(cornerRadius: 20)
    }
}

// Ask AI navigation/refresh hooks, kept out of ChatRootView.body so that
// already-large expression stays type-checkable.
private struct AskAiChatLifecycle: ViewModifier {
    @EnvironmentObject var appState: AppState
    @Binding var selectedSegment: Int
    let activeAgent: FSAgent?
    let vm: ChatViewModel

    func body(content: Content) -> some View {
        content
            // Account -> "Open Ask AI" (flag ask_ai_default_agent): land on the Ask AI segment.
            .onChange(of: appState.pendingAskAiOpen) { _, open in
                if open, appState.capabilities.askAiEnabled { selectedSegment = 2 }
                if open { appState.pendingAskAiOpen = false }
            }
            // A chat just closed, so titles/activity may have changed.
            .onChange(of: activeAgent?.id) { _, id in
                if id == nil, appState.capabilities.askAiEnabled {
                    Task { await vm.refresh(service: appState.service, userId: appState.currentUser?.user_id ?? "") }
                }
            }
    }
}

// ── Ask AI chat row (flag ask_ai_default_agent) ───────────────────────────────
struct AskAiChatRow: View {
    let chat: FSAgentChat

    var body: some View {
        HStack(spacing: 13) {
            Circle()
                .fill(LinearGradient(colors: [Color(hex: "#EDAB3C").opacity(0.28), Color(hex: "#B8761D").opacity(0.16)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: 48, height: 48)
                .overlay(Circle().stroke(Theme.gold.opacity(0.5), lineWidth: 1))
                .overlay(Image(systemName: "brain").foregroundColor(Theme.goldLight))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(chat.displayTitle)
                    .font(.system(size: 15.5, weight: .heavy))
                    .foregroundColor(Theme.parchment)
                    .lineLimit(1)
                let when = AgentChatDateLabel.label(chat.lastMessageAt ?? chat.createdAt)
                if !when.isEmpty {
                    Text(when)
                        .font(.system(size: 12))
                        .foregroundColor(Theme.textSecondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .frame(minHeight: 44)
        .glassCard(cornerRadius: 20)
    }
}

// ── Add friend sheet ──────────────────────────────────────────────────────────
// Visual redesign (task 20260902-submenu-visual-redesign): moved off native
// Form/Section onto the shared warm-bloom-ground background + widgetCard()
// layout used across the app's primary screens (this sheet's own before-shot
// was flagged as the literal "huge wasted space below one field" complaint
// this task fixes — hence the added .medium detent below). Logic/callback
// wiring and the existing accessibility label are unchanged.
struct AddFriendSheet: View {
    let onSend: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var username = ""

    var body: some View {
        FSFormScaffold(
            title: "Add Friend",
            dirty: !username.isEmpty,
            onClose: { dismiss() },
            content: {
                FSFormCard(title: "Search by username") {
                    FSField(label: "Username", required: true, text: $username,
                            // Task 20261030-user-profiles: the server answers identically for any
                            // username, so the sheet never claims the person exists.
                            helper: "If that username exists, a friend request is sent.",
                            accessibilityName: "Enter username to add as friend",
                            contentType: .username, capitalization: .never, autocorrect: false,
                            submitLabel: .send,
                            onSubmit: { if !username.isEmpty { onSend(username); dismiss() } })
                }
            },
            bar: {
                FSPinnedActionBar(secondaryTitle: "Cancel", onSecondary: { dismiss() },
                                  primaryTitle: "Send Request", primaryDimmed: username.isEmpty,
                                  onPrimary: { if !username.isEmpty { onSend(username); dismiss() } })
            }
        )
        .dismissesKeyboardOnScrollAndTap()
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
        .preferredColorScheme(.dark)
    }
}

struct AddGroupSheet: View {
    let friends:  [FSContact]
    let onCreate: (String, [String]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var groupName   = ""
    @State private var selectedIds = Set<String>()

    var body: some View {
        FSFormScaffold(
            title: "New Group",
            dirty: !groupName.isEmpty || !selectedIds.isEmpty,
            onClose: { dismiss() },
            content: {
                FSFormCard(title: "Group") {
                    FSField(label: "Group name", required: true, text: $groupName, placeholder: "Study Group",
                            maxLength: 255, accessibilityName: "Group name field")
                }
                FSFormCard(title: "Members") {
                    VStack(spacing: 0) {
                        ForEach(Array(friends.enumerated()), id: \.element.id) { index, f in
                            HStack {
                                Text(f.name)
                                    .font(.fsBody)
                                    .foregroundColor(Theme.textPrimary)
                                Spacer()
                                ZStack {
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(selectedIds.contains(f.id) ? Theme.gold : Theme.fieldBorder, lineWidth: 2)
                                        .frame(width: 22, height: 22)
                                    if selectedIds.contains(f.id) {
                                        Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundColor(Theme.gold)
                                    }
                                }
                            }
                            .frame(minHeight: 48)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if selectedIds.contains(f.id) { selectedIds.remove(f.id) }
                                else                           { selectedIds.insert(f.id) }
                            }
                            .accessibilityLabel("\(f.name). \(selectedIds.contains(f.id) ? "Selected" : "Not selected")")
                            .accessibilityAddTraits(selectedIds.contains(f.id) ? .isSelected : [])

                            if index < friends.count - 1 {
                                Divider().overlay(Theme.borderGray)
                            }
                        }
                    }
                }
            },
            bar: {
                FSPinnedActionBar(secondaryTitle: "Cancel", onSecondary: { dismiss() },
                                  primaryTitle: "Create", primaryDimmed: groupName.isEmpty,
                                  onPrimary: { if !groupName.isEmpty { onCreate(groupName, Array(selectedIds)); dismiss() } })
            }
        )
        .dismissesKeyboardOnScrollAndTap()
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .preferredColorScheme(.dark)
    }
}


/// Walkthrough hooks for the Chat tab: report the Agents segment being shown and
/// show the segment each cue is about (an already-satisfied cue advances).
private struct ChatOnboardingRouting: ViewModifier {
    @Binding var selectedSegment: Int
    /// Chat tour: closing the open conversation when a cue is about the lists again.
    @Binding var activeContact: FSContact?
    @ObservedObject private var onboarding = OnboardingEngine.shared

    func body(content: Content) -> some View {
        content
            .onChange(of: selectedSegment) { _, seg in
                if seg == 2 { OnboardingEngine.shared.report(.agentsSegmentShown) }
            }
            .onChange(of: onboarding.currentCue?.id) { _, id in route(id) }
            .onAppear { route(onboarding.currentCue?.id) }
    }

    private func route(_ cueID: String?) {
        switch cueID {
        case "friend.open", "chat.openDM", "chat.needFriend": if selectedSegment != 0 { selectedSegment = 0 }
        case "chat.groupPlus":
            if selectedSegment != 1 { selectedSegment = 1 }
            if activeContact != nil { activeContact = nil }   // leave the DM from step 5
        case "chat.groupOpen": if selectedSegment != 1 { selectedSegment = 1 }
        case "learn.agents": if selectedSegment == 2 { OnboardingEngine.shared.report(.agentsSegmentShown) }
        case "learn.open": if selectedSegment != 2 { selectedSegment = 2 }
        default: break
        }
    }
}
