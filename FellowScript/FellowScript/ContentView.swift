// SOURCE: frontend/src/App.jsx, global.css mobile-tab-bar
// KEY STATE: isAuthenticated, hasCompletedOnboarding
// INTERACTIONS: tab selection, onboarding dismiss, auth routing
// DEPENDENCY: AppState.swift, Theme.swift, all tab views

import SwiftUI

struct ContentView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject private var call = CallController.shared
    @StateObject private var startup = StartupCoordinator()
    // Task 20261008-post-tour-prompts: first-run notifications + subscribe prompts.
    @StateObject private var postTour = PostTourPromptsCoordinator()
    // Task 20261105-push-prompt-sheet: shared coordinator (owned by FellowScriptApp,
    // evaluated on .active); this view supplies its suppression inputs.
    @EnvironmentObject private var pushPrompt: PushPromptCoordinator
    @State private var postTourSeenThisSession = false
    // Task 20261105-take-tour-prompt: sheet for users who skipped the walkthrough.
    @EnvironmentObject private var tourPrompt: TourPromptCoordinator
    @State private var tourFlowSeenThisSession = false
    @State private var pushPromptShownThisSession = false
    @State private var tourStartRequested = false
    @State private var showTourSurvey = false
    // Task 20261105-onboarding-redo: the hands-on walkthrough runs over this view.
    @ObservedObject private var onboarding = OnboardingEngine.shared
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selectedTab: Tab = .home
    // iPad workspace (task 20261013-ipad-adaptive-desktop-mirror): regular width
    // gets the desktop-style shell, compact width keeps the tab UI. State lives
    // here so it survives size-class / rotation flips.
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @StateObject private var workspace = WorkspaceState()

    enum Tab: Int {
        case home, bible, notes, chat, account
    }

    var body: some View {
        // Split in two: one modifier chain this long exceeds the type-checker budget.
        baseBody
        .modifier(VerseTourWiring(options: liveVerseOptions, suppression: chatTourSuppression))
        // Task 20261204-voice-design-f: "Voice message not sent." after the chat went away mid-upload.
        .modifier(VoiceNoticeBanner())
        // Task 20261105-take-tour-prompt: lowest priority. The push sheet gets
        // first claim (evaluated here too) so the two can never race; this
        // prompt only shows when nothing above it is up or owed.
        .onChange(of: pushPrompt.state) { _, state in
            if state != .hidden { pushPromptShownThisSession = true }
        }
        .onChange(of: onboarding.blocksPostTourPrompts) { _, blocks in
            if blocks { tourFlowSeenThisSession = true }
        }
        .onAppear { if onboarding.blocksPostTourPrompts { tourFlowSeenThisSession = true } }
        .task(id: tourPromptSuppression) {
            guard !tourPromptSuppression.isSuppressed else { return }
            await pushPrompt.evaluate()
            tourPrompt.evaluate(suppression: tourPromptSuppression)
        }
        // Task 20261106-chat-tour: lowest priority. The Chat tab offer card reads
        // these inputs; the coordinator never shows it over anything above it.
        .task(id: chatTourSuppression) {
            ChatTourOfferCoordinator.shared.suppression = chatTourSuppression
        }
        .onAppear {
            let chatVM = startup.chatVM
            let state = appState
            ChatTourOfferCoordinator.shared.optionsProvider = {
                ChatTourOptions.make(friendCount: chatVM.friends.count, capabilities: state.capabilities)
            }
        }
        .sheet(isPresented: Binding(
            get: { tourPrompt.isPresented },
            set: { if !$0 { tourPrompt.dismiss() } }
        ), onDismiss: {
            // Present the survey only after the sheet is fully gone.
            if tourStartRequested { tourStartRequested = false; showTourSurvey = true }
        }) {
            TourPromptSheet(
                onPrimary: { tourStartRequested = true; tourPrompt.accept() },
                onSecondary: { tourPrompt.dismiss() }
            )
        }
        // Replay path: survey, then the existing engine. Never touches the
        // PostTourPromptsStore keys.
        .fullScreenCover(isPresented: $showTourSurvey) {
            OnboardingSurveyView(onFinish: { picks in
                showTourSurvey = false
                OnboardingEngine.shared.startReplay(picks: picks)
            }, onCancel: { showTourSurvey = false })
        }
    }

    private var baseBody: some View {
        ZStack {
            Theme.bgPage.ignoresSafeArea()

            if appState.isAuthenticated {
                // Startup loading screen: shown only post-auth (onboarding/
                // sign-in already own the pre-auth period — nothing to fetch
                // yet), and only once per session, until StartupCoordinator
                // reports every startup-critical data source ready (or its
                // timeout fires). Both branches live in this same ZStack
                // over Theme.bgPage so the transition below can crossfade
                // rather than hard-cut.
                if startup.isReady {
                    mainTabView
                        .transition(.opacity)
                } else {
                    LoadingScreenView()
                        .transition(.opacity)
                }
            } else if hasCompletedOnboarding {
                // Signed out AFTER onboarding was already completed once
                // (e.g. a session expiring) — this is the real, reachable
                // sign-in screen for that case.
                AuthView()
                    .transition(.opacity)
            }
            // Bug fix (task: 20260810-note-editor-tests-signin-not-hittable):
            // while onboarding hasn't completed yet, this branch used to
            // unconditionally render AuthView() here too — a SECOND, fully
            // laid-out AuthView instance sitting underneath OnboardingView's
            // .fullScreenCover the entire time onboarding runs (not just once
            // the CTA is reached). Confirmed live via app.debugDescription on
            // a real Simulator (iPhone 17 Pro, iOS 26.5, freshly erased): this
            // buried-but-still-existing instance shares IDENTICAL accessibility
            // labels with the CTA-triggered AuthView (both are the same
            // AuthView struct) — "Username field", "Password field", "Sign In
            // button", even the CTA's own "Sign In" button text collides with
            // this instance's Sign-In/Create-Account tab toggle. Both
            // NoteEditorUITests.swift and AccountUITests.swift query by those
            // same labels; when the query happened to resolve to THIS buried
            // instance instead of the real, topmost, cover-presented one, it
            // correctly reported "exists but never hittable" forever (it's
            // legitimately covered and non-interactive — that part was never
            // a bug). Simply not mounting this competing instance until
            // onboarding has actually completed removes the ambiguity: only
            // one AuthView instance exists at a time now during onboarding.
            // Verified on a freshly-erased Simulator (iPhone 17 Pro, iOS
            // 26.5): onboarding's Sign In CTA now reaches a single,
            // genuinely-hittable AuthView, and NoteEditorUITests.swift /
            // AccountUITests.swift both get past sign-in reliably (combined
            // with those files' own accessibility-label query fixes for
            // .textCase(.uppercase)-styled onboarding buttons — see their
            // signInAndReachDashboard()/signInAndReachAccount() comments).
        }
        // Minimized call bar — floats above the tab bar while a call is running
        // but not expanded, so the user can browse the app during the call.
        // Task 20260916-call-bar-nav-overlap: bottom inset now reads from
        // MinimizedCallBar.bottomInset (a single source of truth also used by
        // FloatingTabBar's in-call clearance math below) instead of an
        // independent literal, so the two can't drift apart again.
        .overlay(alignment: .bottom) {
            if call.inCall && !call.isExpanded {
                MinimizedCallBar()
                    .padding(.horizontal, 10)
                    .padding(.bottom, MinimizedCallBar.bottomInset)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        // Task 20260907-session-summary-wireup: a session-summary failure
        // fires after the call screen/minimized bar are already gone (the
        // call itself already ended), so it surfaces here instead — a warm,
        // self-dismissing top banner, mirroring AccountView's eventFireMsg
        // toast rather than a blocking alert (UI/UX Q17.3).
        .overlay(alignment: .top) {
            // Task 20260916-callkit-voip-ring: summarizeNotice takes
            // precedence if somehow both are set (shouldn't overlap in
            // practice -- one's post-call, the other's about a ring that
            // never got its CallKit UI shown at all) rather than stacking
            // two banners.
            if let notice = call.summarizeNotice {
                noticeBanner(notice, icon: "sparkles", tint: Theme.gold, border: Theme.borderGold)
            } else if let notice = call.ringDeliveryNotice {
                noticeBanner(notice, icon: "exclamationmark.triangle", tint: Theme.error, border: Theme.error.opacity(0.32))
            }
        }
        .motionAwareAnimation(.spring(response: 0.30, dampingFraction: 0.85), value: call.summarizeNotice, reduceMotion: reduceMotion)
        .motionAwareAnimation(.spring(response: 0.30, dampingFraction: 0.85), value: call.ringDeliveryNotice, reduceMotion: reduceMotion)
        .motionAwareAnimation(.spring(response: 0.30, dampingFraction: 0.85), value: call.inCall, reduceMotion: reduceMotion)
        .motionAwareAnimation(.spring(response: 0.30, dampingFraction: 0.85), value: call.isExpanded, reduceMotion: reduceMotion)
        // Expanded full-screen call
        .fullScreenCover(isPresented: $call.isExpanded) {
            ChimeCallView().environmentObject(appState)
                // Free-plan summary block surfaces over the call screen.
                .upgradePrompt()
        }
        // Shared "Not available on the Free plan" prompt (task 20261002-free-plan-limits-ui).
        .upgradePrompt()
        // Task 20260929-group-invite-links: join-by-link confirmation. Shown
        // for a pending invite once onboarding is done and (if signed in) the
        // startup screen has resolved; signed-out users see it too (preview
        // is public) until they choose to sign in, which defers it.
        .fullScreenCover(isPresented: Binding(
            get: {
                appState.pendingInviteToken != nil && hasCompletedOnboarding && !appState.inviteDeferredForAuth
                    && (appState.isAuthenticated ? startup.isReady : true)
                    && !appState.termsReacceptRequired && !appState.needsProfileCompletion
            },
            // No-op on purpose: the cover can't be swipe-dismissed, and every
            // exit (Cancel, join, terminal error) clears the pending invite
            // explicitly. Clearing here would also wrongly discard the token
            // when "Sign in to join" merely defers the screen.
            set: { _ in }
        )) {
            JoinInviteView().environmentObject(appState)
        }
        .fullScreenCover(isPresented: .constant(!hasCompletedOnboarding)) {
            OnboardingView(onComplete: { hasCompletedOnboarding = true })
        }
        // Task 20261011-ios-share-notes-highlights: friend-request (/u) and
        // request-to-join (/g) links open a confirm screen; nothing is sent until
        // the person taps. Held back until the main screen is ready.
        .sheet(item: Binding(
            get: { shareLinkReady ? appState.pendingFriendLink : nil },
            set: { if $0 == nil { appState.pendingFriendLink = nil } }
        )) { link in
            FriendLinkConfirmView(username: link.username, onClose: { appState.pendingFriendLink = nil })
                .environmentObject(appState)
        }
        .sheet(item: Binding(
            get: { shareLinkReady ? appState.pendingGroupLink : nil },
            set: { if $0 == nil { appState.pendingGroupLink = nil } }
        )) { link in
            GroupLinkRequestView(publicId: link.publicId, onClose: { appState.pendingGroupLink = nil })
                .environmentObject(appState)
        }
        // Verse links (/v): open the Bible at that verse via the existing
        // pendingBibleNav path, once the main screen is ready.
        .onChange(of: shareLinkReady) { _, _ in consumeVerseLink() }
        .onChange(of: appState.pendingVerseLink) { _, _ in consumeVerseLink() }
        // Task 20261227: one-time sharing question for existing accounts.
        .modifier(HighlightSharingPromptPresenter(
            model: appState.highlightSharing, ready: canPresentSharingPrompt,
            userId: appState.currentUser?.user_id ?? ""))
        // Task 20261008-post-tour-prompts: shown once after a new install's
        // tour AND sign-in, when the main screen is ready (purchase needs a
        // user id). Held back while any other cover could be up.
        .fullScreenCover(item: $postTour.current) { prompt in
            PostTourPromptHost(prompt: prompt, coordinator: postTour)
                .environmentObject(appState)
                .interactiveDismissDisabled()
        }
        .onAppear {
            PostTourPromptsStore().armIfNeeded(onboardingCompleted: hasCompletedOnboarding)
        }
        .task(id: canPresentPostTourPrompts) {
            if canPresentPostTourPrompts { await postTour.evaluate() }
        }
        // Guideline 1.2: accounts that predate a material Terms change (e.g.
        // the zero-tolerance policy rewrite) must re-consent before continuing.
        .fullScreenCover(isPresented: $appState.termsReacceptRequired) {
            TermsReacceptView()
        }
        // Apple sign-in created this account without a name/email (only ever
        // supplied on the first-ever authorization) — ask the user to set them.
        .fullScreenCover(isPresented: $appState.needsProfileCompletion) {
            CompleteProfileView()
        }
        .onChange(of: appState.pendingBibleNav) { _, target in
            if target != nil { selectedTab = .bible }
        }
        .onChange(of: appState.pendingFriendRequestsOpen) { _, wanted in
            if wanted { selectedTab = .account }
        }
        // Cold start: the tap may have set the flag before this view existed.
        // AccountView consumes and clears it when it appears.
        .onAppear { if appState.pendingFriendRequestsOpen { selectedTab = .account } }
        .onChange(of: appState.pendingChatContact) { _, target in
            if target != nil { selectedTab = .chat }
        }
        .modifier(AskAiOpensChatTab(pending: appState.pendingAskAiOpen, selectedTab: $selectedTab))
        // Announcements free-limit card ("See plans") -> Account tab.
        .onReceive(NotificationCenter.default.publisher(for: .fsOpenSubscriptionPlans)) { _ in
            selectedTab = .account
        }
        // Update-nudge popup (task 20260909-ios-version-gate-popup): only
        // ever surfaced once the readiness race has already resolved
        // (`startup.isReady`), so it can never overlap/compete with
        // LoadingScreenView — `updateAvailable` itself may already be set
        // earlier (VersionGateService.checkForUpdate() runs independently
        // of the readiness race, see StartupCoordinator.start()), but
        // presentation waits for mainTabView. Dismissible, not a blocking
        // gate — see UpdateNudgeView.
        .sheet(item: Binding(
            get: { startup.isReady ? startup.updateAvailable : nil },
            set: { newValue in if newValue == nil { startup.dismissUpdateNudge() } }
        )) { update in
            UpdateNudgeView(update: update, onDismiss: startup.dismissUpdateNudge)
        }
        // Startup-readiness gate: begin the race the moment we're
        // authenticated (cold launch already-signed-in via
        // AppState.restoreSession, or a fresh sign-in from AuthView), and
        // reset it on sign-out so a later sign-in starts fresh rather than
        // reusing the previous account's already-loaded view models.
        .task {
            if appState.isAuthenticated, let uid = appState.currentUser?.user_id {
                startup.start(service: appState.service, userId: uid, badges: appState)
            }
        }
        .onChange(of: appState.isAuthenticated) { _, authenticated in
            // A pending invite resumes at the join screen once auth completes.
            if authenticated { appState.inviteDeferredForAuth = false }
            if authenticated { appState.releaseDeferredShareLink() }
            if authenticated, let uid = appState.currentUser?.user_id {
                startup.start(service: appState.service, userId: uid, badges: appState)
            } else {
                startup.reset()
            }
        }
        .motionAwareAnimation(.easeInOut(duration: 0.25), value: appState.isAuthenticated, reduceMotion: reduceMotion)
        // Task 20261105-push-prompt-sheet: install the suppression inputs and
        // re-evaluate whenever they change (so a sheet held back by the loading
        // screen or a call appears once the screen is clear, not only on the
        // next .active). The authorization status is still read fresh each time.
        .onChange(of: postTour.current) { _, current in
            if current != nil { postTourSeenThisSession = true }
        }
        .task(id: pushPromptSuppression) {
            let inputs = pushPromptSuppression
            pushPrompt.suppression = { inputs }
            await pushPrompt.evaluate()
        }
        // Loading screen → mainTabView crossfade — a single ~350ms dissolve
        // at whatever point the video happened to be in its loop, not a
        // hard cut and not a wait for the loop to finish (see
        // LoadingScreenView / StartupCoordinator).
        .motionAwareAnimation(.easeOut(duration: 0.35), value: startup.isReady, reduceMotion: reduceMotion)
        .tint(Theme.gold)
        // Task 20261105-onboarding-redo: coach card + spotlight over the live app
        // (sheets host their own), then the recap. The recap sits BEFORE the
        // existing push and subscribe prompts (they wait on `blocksPostTourPrompts`).
        .onboardingCoach(surfaces: WorkspaceLayoutMode.resolve(sizeClass: horizontalSizeClass,
                                                               flagEnabled: WorkspaceLayout.isFeatureEnabled()) == .workspace
                         ? [.root] : [.root, .accountScreen])
        .overlay {
            if onboarding.isRecap && walkthroughReady {
                OnboardingRecapView().transition(.opacity)
            }
        }
        .motionAwareAnimation(.easeInOut(duration: 0.25), value: onboarding.isRecap, reduceMotion: reduceMotion)
        .task(id: walkthroughReady) {
            guard walkthroughReady else { return }
            onboarding.configure(service: appState.service, userId: appState.currentUser?.user_id ?? "")
            // Signed in and ready: start a saved first-run flow (no-op otherwise).
            onboarding.startIfPending()
            routeOnboarding()
        }
        .onChange(of: onboarding.currentCue?.id) { _, _ in routeOnboarding() }
    }

    /// Main screen ready, signed in, no blocking cover: the walkthrough may run.
    private var walkthroughReady: Bool {
        hasCompletedOnboarding && appState.isAuthenticated && startup.isReady
            && !appState.termsReacceptRequired && !appState.needsProfileCompletion
    }

    /// Phone: show the tab the current cue is about. (iPad routes in WorkspaceView.)
    private func routeOnboarding() {
        guard walkthroughReady, let dest = onboarding.currentCue?.destination else { return }
        guard WorkspaceLayoutMode.resolve(sizeClass: horizontalSizeClass,
                                          flagEnabled: WorkspaceLayout.isFeatureEnabled()) == .phoneTabs else { return }
        switch dest {
        case .account: selectedTab = .account
        case .chat:    selectedTab = .chat
        case .notes:   selectedTab = .notes
        case .bible:   selectedTab = .bible
        }
    }

    /// Friend / group / verse links present only on a ready, signed-in main screen
    /// with no other blocking cover up.
    private var shareLinkReady: Bool {
        hasCompletedOnboarding && appState.isAuthenticated && startup.isReady
            && !appState.termsReacceptRequired && !appState.needsProfileCompletion
            && appState.pendingInviteToken == nil && postTour.current == nil
    }

    private func consumeVerseLink() {
        guard shareLinkReady, let target = appState.pendingVerseLink else { return }
        appState.pendingVerseLink = nil
        selectedTab = .bible
        // Give the Bible tab a moment to mount so its pendingBibleNav observer sees the change.
        Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            appState.pendingBibleNav = target
        }
    }

    /// Everything that must keep the push prompt away. The sheet is mounted by
    /// DashboardView, so anything but a signed-in, ready, phone-layout Home tab
    /// with no call, other cover, or sheet counts as suppression. Leaving Home
    /// (Bible reader, Notes, Chat, Account) counts as an active session.
    private var pushPromptSuppression: PushPromptSuppression {
        PushPromptSuppression(
            postTourPromptOwed: postTour.current != nil,
            postTourAnsweredThisSession: postTourSeenThisSession,
            inCall: call.inCall || call.isExpanded,
            readingSession: selectedTab != .home,
            loadingScreen: !startup.isReady,
            otherPresentationActive: !appState.isAuthenticated
                || !hasCompletedOnboarding
                || onboarding.isActive
                || onboarding.blocksPostTourPrompts
                || tourPrompt.isPresented
                || showTourSurvey
                || appState.termsReacceptRequired
                || appState.needsProfileCompletion
                || appState.pendingInviteToken != nil
                || startup.updateAvailable != nil
                || WorkspaceLayoutMode.resolve(sizeClass: horizontalSizeClass,
                                               flagEnabled: WorkspaceLayout.isFeatureEnabled()) == .workspace
        )
    }

    /// Inputs for the tour prompt. Unlike the push sheet it is hosted here, so it
    /// works in both phone and workspace layouts; only the phone layout has a
    /// Home-tab "reading session" rule.
    private var tourPromptSuppression: TourPromptSuppression {
        let phone = WorkspaceLayoutMode.resolve(sizeClass: horizontalSizeClass,
                                                flagEnabled: WorkspaceLayout.isFeatureEnabled()) == .phoneTabs
        return TourPromptSuppression(
            walkthroughActive: onboarding.isActive || onboarding.blocksPostTourPrompts || tourFlowSeenThisSession,
            replayActive: onboarding.state != nil || showTourSurvey,
            postTourOwed: postTour.current != nil || PostTourPromptsStore().nextPrompt() != nil,
            postTourSeenThisSession: postTourSeenThisSession,
            pushPromptActive: pushPrompt.state != .hidden,
            pushPromptShownThisSession: pushPromptShownThisSession,
            inCall: call.inCall || call.isExpanded,
            readingSession: phone && selectedTab != .home,
            loadingScreen: !startup.isReady,
            otherPresentationActive: !appState.isAuthenticated
                || !hasCompletedOnboarding
                || appState.termsReacceptRequired
                || appState.needsProfileCompletion
                || appState.pendingInviteToken != nil
                || startup.updateAvailable != nil
        )
    }

    /// What the verse sheet offers, for the walkthrough (nil until loaded).
    private var liveVerseOptions: VerseTourOptions? {
        guard appState.capabilitiesLoaded else { return nil }
        let c = appState.capabilities
        return VerseTourOptions(reactions: c.isEnabled(VerseReactionEmoji.flagName),
                                passages: c.highlightPassagesEnabled,
                                friends: c.friendHighlightsEnabled,
                                askAi: c.askAiEnabled && appState.currentUser != nil,
                                sharing: c.sharedObjectsEnabled)
    }

    /// Inputs for the chat tour offer, in strict priority order (see ChatTourOfferSuppression).
    private var chatTourSuppression: ChatTourOfferSuppression {
        let phone = WorkspaceLayoutMode.resolve(sizeClass: horizontalSizeClass,
                                                flagEnabled: WorkspaceLayout.isFeatureEnabled()) == .phoneTabs
        return ChatTourOfferSuppression(
            walkthroughActive: onboarding.state != nil || showTourSurvey,
            firstRunBlocking: onboarding.blocksPostTourPrompts || tourFlowSeenThisSession,
            postTourOwed: postTour.current != nil || PostTourPromptsStore().nextPrompt() != nil,
            postTourSeenThisSession: postTourSeenThisSession,
            pushPromptActive: pushPrompt.state != .hidden,
            pushPromptShownThisSession: pushPromptShownThisSession,
            tourPromptPresented: tourPrompt.isPresented,
            tourPromptEligible: TourPromptStore().isEligible(),
            inCall: call.inCall || call.isExpanded,
            loadingScreen: !startup.isReady,
            otherPresentationActive: !appState.isAuthenticated
                || !hasCompletedOnboarding
                || appState.termsReacceptRequired
                || appState.needsProfileCompletion
                || appState.pendingInviteToken != nil
                || startup.updateAvailable != nil,
            onChatTab: phone ? selectedTab == .chat : true
        )
    }

    /// Lowest priority: only over a clear, signed-in main screen.
    private var canPresentSharingPrompt: Bool {
        walkthroughReady && appState.pendingInviteToken == nil && postTour.current == nil
            && !onboarding.isActive && !onboarding.blocksPostTourPrompts
            && !tourPrompt.isPresented && !showTourSurvey && pushPrompt.state == .hidden
            && startup.updateAvailable == nil && !call.inCall
    }

    private var canPresentPostTourPrompts: Bool {
        // Walkthrough, add-a-friend and recap finish first (task 20261105-onboarding-redo).
        !onboarding.blocksPostTourPrompts
        && hasCompletedOnboarding && appState.isAuthenticated && startup.isReady
            && !appState.termsReacceptRequired && !appState.needsProfileCompletion
            && appState.pendingInviteToken == nil
    }

    // ── Five destinations behind a floating pill tab bar ─────────────────────
    // Keeps TabView (so each screen retains its state and lazy-mounts, and its
    // .task runs once — the same behavior the native bar gave) but hides the
    // native chrome and overlays FloatingTabBar. The custom bar floats over the
    // content on purpose (mini-player style); DashboardView adds bottom padding
    // to clear it.
    @ViewBuilder
    private var mainTabView: some View {
        switch WorkspaceLayoutMode.resolve(sizeClass: horizontalSizeClass,
                                           flagEnabled: WorkspaceLayout.isFeatureEnabled()) {
        case .workspace:
            WorkspaceView(state: workspace, startup: startup)
        case .phoneTabs:
            phoneTabView
        }
    }

    private var phoneTabView: some View {
        ZStack(alignment: .bottom) {
            TabView(selection: $selectedTab) {
                // Task 20260901-dashboard-stale-reload-ui: now passes
                // StartupCoordinator's shared `dashboardVM` (mirroring the
                // other three tabs below) instead of DashboardView owning a
                // brand-new `DashboardViewModel()` locally -- so this
                // instance (and whatever it already has loaded) survives
                // ContentView's `if startup.isReady { mainTabView } else {
                // LoadingScreenView() }` structural swap tearing this whole
                // subtree down and rebuilding it, same as its siblings.
                DashboardView(vm: startup.dashboardVM)
                    .environmentObject(startup.chatVM)
                    .tag(Tab.home)
                    .toolbar(.hidden, for: .tabBar)
                // Pass StartupCoordinator's shared view-model instances —
                // already loaded (or still resolving in the background if
                // the readiness gate hit its timeout) — so mounting these
                // screens for the first time doesn't fire a second,
                // duplicate fetch (see NotesViewModel/BibleViewModel/
                // ChatViewModel's hasLoadedOnce guard).
                BibleReaderView(vm: startup.bibleVM, notesVM: startup.notesVM)
                    .tag(Tab.bible)
                    .toolbar(.hidden, for: .tabBar)
                NotesListView(vm: startup.notesVM, bibleVM: startup.bibleVM)
                    .tag(Tab.notes)
                    .toolbar(.hidden, for: .tabBar)
                ChatRootView(vm: startup.chatVM)
                    .tag(Tab.chat)
                    .toolbar(.hidden, for: .tabBar)
                AccountView()
                    .tag(Tab.account)
                    .toolbar(.hidden, for: .tabBar)
            }
            .accentColor(Theme.accentColor)
            .environment(\.floatingTabBarReserve,
                         FloatingTabBar.reservedHeight(inCallBarVisible: call.inCall && !call.isExpanded))

            // Verse selection has its own bottom bar (task 20261227), so the
            // tab bar leaves. A condition, not opacity/hit-testing modifiers:
            // those changed which taps the bar takes in normal reading.
            if !(appState.verseSelectionActive && selectedTab == .bible) {
                FloatingTabBar(selection: $selectedTab,
                               inCallBarVisible: call.inCall && !call.isExpanded)
                    // The bar is a ZStack sibling of the TabView, and the ZStack's
                    // frame shrinks to sit above the keyboard, so the bar used to
                    // ride up on top of the keyboard and cover whatever the screen
                    // shows there (Ask AI pill/panel). A bare .ignoresSafeArea on
                    // the small bar does not move it (it keeps its size inside the
                    // already-shrunk frame), so give it a full-height frame first
                    // and let THAT ignore the keyboard region: the bar stays pinned
                    // to the bottom and the keyboard simply covers it. Transparent
                    // frame area is not hit-testable, and only the tab content
                    // (not the TabView) is left keyboard-avoiding, so Chat's
                    // composer still rises normally.
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .ignoresSafeArea(.keyboard, edges: .bottom)
            }
        }
    }

    // Extracted from the pre-existing summarizeNotice banner (task
    // 20260916-callkit-voip-ring) so ringDeliveryNotice can reuse the exact
    // same warm-toast recipe with a different icon/tint, instead of a
    // second, copy-pasted banner literal.
    @ViewBuilder
    private func noticeBanner(_ text: String, icon: String, tint: Color, border: Color) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
            Text(text).font(.inter(Theme.fontSM)).fixedSize(horizontal: false, vertical: true)
        }
        .foregroundColor(tint)
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(tint.opacity(0.14))
        .clipShape(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).stroke(border, lineWidth: 1))
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}

/// Loads the sharing setting and presents the one-time prompt. A separate
/// modifier keeps ContentView.body within the type-checker's budget.
private struct HighlightSharingPromptPresenter: ViewModifier {
    @ObservedObject var model: HighlightSharingModel
    let ready: Bool
    let userId: String
    @EnvironmentObject private var appState: AppState
    @State private var presented = false
    @State private var closedForUser = ""

    func body(content: Content) -> some View {
        content
            .task(id: "\(userId)|\(ready)") {
                guard ready else { return }
                await model.load(service: appState.service, userId: userId)
                // Let the screen settle before covering it.
                try? await Task.sleep(nanoseconds: 800_000_000)
                if !Task.isCancelled, ready, model.needsPrompt, closedForUser != userId { presented = true }
            }
            .sheet(isPresented: $presented) {
                HighlightSharingPrompt(model: model) {
                    closedForUser = userId
                    presented = false
                }
                .environmentObject(appState)
                .presentationDetents([.medium, .large])
                .interactiveDismissDisabled()
            }
    }
}

/// Ask AI deep link: jump to the Chat tab. A separate modifier keeps
/// ContentView.body within the type-checker's budget.
private struct AskAiOpensChatTab: ViewModifier {
    let pending: Bool
    @Binding var selectedTab: ContentView.Tab

    func body(content: Content) -> some View {
        content.onChange(of: pending) { _, open in
            if open { selectedTab = .chat }
        }
    }
}
