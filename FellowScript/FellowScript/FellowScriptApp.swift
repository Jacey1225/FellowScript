// DEPENDENCY: AppState.swift, ContentView.swift

import SwiftUI
import UserNotifications

// ── AppDelegate — handles APNs token and foreground notification display ───────

class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        // Task 20260916-callkit-voip-ring: constructs VoipCallManager (and
        // with it, registers PKPushRegistry's desiredPushTypes) as early as
        // possible -- see that class's own doc comment for why this is
        // eager rather than deferred behind sign-in/the lazy push-
        // permission flow. Touching `.shared` is enough; nothing else here
        // depends on its return value.
        _ = VoipCallManager.shared
        return true
    }

    func application(_ application: UIApplication,
                     didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        NotificationCenter.default.post(name: .apnsTokenReceived, object: token)
    }

    func application(_ application: UIApplication,
                     didFailToRegisterForRemoteNotificationsWithError error: Error) {
        print("APNs registration failed: \(error.localizedDescription)")
    }

    // Show notification banner even when the app is in the foreground
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler handler: @escaping (UNNotificationPresentationOptions) -> Void) {
        handler([.banner, .sound, .badge])
    }

    // Handles a tap on a delivered push (app backgrounded/killed) or a tap on
    // the in-app banner (app foregrounded) — this project previously had no
    // tap-handling at all (only `willPresent` above, which just controls
    // whether a banner shows), so no push type navigated anywhere on tap.
    // Task 20260904-session-push-notifications adds the first case: the two
    // new session pushes (`_notify_session_created` /
    // `_fire_due_session_reminders` in api/routes/devotion.py and
    // scheduler.py) put `devotion_id`/`group_id` in the payload's `data`
    // (merged alongside, not inside, `aps` — see push.py's `send_push`
    // docstring), specifically so a tap can resolve back to that session's
    // chat thread.
    //
    // Task 20260916-call-ring-members adds the second case: a ring push
    // carries the same `devotion_id`/`group_id` pair PLUS an
    // `action: "ring"` discriminator (routes/devotion.py::ring_members) so
    // this handler can tell it apart from the plain session-created/reminder
    // push above and route the tap straight into *joining the live call*
    // rather than just opening the session's chat thread. Checked first
    // (more specific) so a ring push doesn't also fall through to the
    // `.sessionPushTapped` branch.
    //
    // Task 20260916-chat-push-deep-link adds the third case: a plain chat
    // message push (group or DM) carries `group_id` + `action: "message"`
    // (ConnectionManager.send_msg's offline-recipient branch in
    // api/backend/interactions/websockets.py). For a DM, the backend
    // synthesizes the same sorted `"uidA|uidB"` room-key string
    // `AppState.openSession(groupId:)` already knows how to split back into
    // the other participant — see that method's own doc comment — so this
    // case reuses `.sessionPushTapped`/`openSession(groupId:)` completely
    // unmodified rather than adding a second navigation path for a payload
    // shape it already understands. Checked ahead of the devotion_id-based
    // branch below (per architecture's explicit `action` discriminator
    // decision — Q26/Q27: don't rely on the mere absence of `devotion_id` to
    // imply "this is a chat message") so it can't collide with that branch
    // even though both end up posting the same notification. Any other push
    // shape (e.g. heartbeat's `heartbeat_id`/`agent_id`, or the plain
    // friend-activity/no-activity pushes with no `data` at all) still has no
    // matching case here and is left exactly as inert on tap as it already
    // was.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let data = response.notification.request.content.userInfo
        let groupId    = data["group_id"]    as? String
        let devotionId = data["devotion_id"] as? String
        let action     = data["action"]      as? String
        if action == "ring", let devotionId, let groupId, !groupId.isEmpty {
            NotificationCenter.default.post(name: .ringPushTapped,
                                            object: RingPushTarget(devotionId: devotionId, groupId: groupId))
        } else if action == "announcement", let groupId, !groupId.isEmpty {
            // Task 20260929-announcement-push-widget: identifiers only in the payload.
            NotificationCenter.default.post(name: .announcementPushTapped,
                                            object: AnnouncementPushTarget(groupId: groupId,
                                                                           announcementId: data["announcement_id"] as? String ?? ""))
        } else if action == "thread_message", let groupId, !groupId.isEmpty {
            // Task 20261001-message-threads: the push carries group_id +
            // thread_id (identifiers only). Opens the group chat first, then
            // the thread (AppState.openThread).
            NotificationCenter.default.post(name: .threadPushTapped,
                                            object: ThreadPushTarget(groupId: groupId,
                                                                     threadId: data["thread_id"] as? String ?? ""))
        } else if action == "message", let groupId, !groupId.isEmpty {
            NotificationCenter.default.post(name: .sessionPushTapped, object: groupId)
        } else if action == "message_reaction", let groupId, !groupId.isEmpty {
            // Task 20261010-reaction-highlight-push: same group_id shape as a
            // chat message push (group id or sorted DM room key), so it reuses
            // the chat open path; the chat thread has no message anchor yet.
            NotificationCenter.default.post(name: .sessionPushTapped, object: groupId)
        } else if action == "friend_highlight", let target = FriendHighlightPushTarget(userInfo: data) {
            // Identifiers only in the payload; opens the verse in the Bible tab.
            NotificationCenter.default.post(name: .friendHighlightPushTapped, object: target)
        } else if SocialPushRouting.route(userInfo: data) {
            // Task 20261016-push-notifications-and-ui: friend_request, join_request, member_joined.
        } else if data["devotion_id"] != nil, let groupId, !groupId.isEmpty {
            NotificationCenter.default.post(name: .sessionPushTapped, object: groupId)
        }
        completionHandler()
    }
}

// Payload carried by `.ringPushTapped` — both fields are required to resolve
// straight to the live session (see AppState.joinRingedCall(_:)), unlike the
// plain session-created push which only ever needs `group_id`.
struct AnnouncementPushTarget {
    let groupId: String
    let announcementId: String
}

/// Task 20261010-reaction-highlight-push: `action: "friend_highlight"` payload
/// (`book`, `chapter`, `verse`). Fails closed (nil) on anything malformed so a
/// bad payload is inert on tap rather than navigating somewhere arbitrary.
struct FriendHighlightPushTarget: Equatable {
    let book: String
    let chapter: Int
    let verse: Int

    init?(userInfo: [AnyHashable: Any]) {
        guard let book = userInfo["book"] as? String, !book.isEmpty, book.count <= 64,
              let chapter = userInfo["chapter"] as? Int, chapter > 0,
              let verse = userInfo["verse"] as? Int, verse > 0 else { return nil }
        self.book = book
        self.chapter = chapter
        self.verse = verse
    }
}

struct ThreadPushTarget {
    let groupId: String
    let threadId: String
}

struct RingPushTarget {
    let devotionId: String
    let groupId:    String
}

extension Notification.Name {
    static let apnsTokenReceived = Notification.Name("apnsTokenReceived")
    static let sessionPushTapped = Notification.Name("sessionPushTapped")
    static let ringPushTapped    = Notification.Name("ringPushTapped")
    static let announcementPushTapped = Notification.Name("announcementPushTapped")
    static let threadPushTapped = Notification.Name("threadPushTapped")
    static let friendHighlightPushTapped = Notification.Name("friendHighlightPushTapped")
    // Task 20260916-callkit-voip-ring: posted by VoipCallManager
    // (PKPushRegistryDelegate) whenever PushKit issues/refreshes this
    // device's VoIP token -- mirrors .apnsTokenReceived's role for the
    // plain remote-notification token, but registered against the
    // distinct backend endpoint/table AppState.registerVoipDeviceToken(_:)
    // calls (parallel to, not replacing, registerDeviceToken(_:)).
    static let voipTokenReceived = Notification.Name("voipTokenReceived")
}

// ── App ───────────────────────────────────────────────────────────────────────

@main
struct FellowScriptApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    // XCUITest launches with the "UI-TESTING" argument (see FellowScriptUITests)
    // so end-to-end tests run deterministically against MockDataService instead
    // of hitting the live backend — never set outside of test schemes, so normal
    // launches (including TestFlight/App Store) are unaffected.
    @StateObject private var appState = AppState(
        service: ProcessInfo.processInfo.arguments.contains("UI-TESTING")
            ? MockDataService.shared
            : NetworkService.shared
    )
    // Task 20260909-push-permission-late-enable: re-checks push authorization
    // every time the app returns to the foreground, not just at the five
    // auth-flow entry points (signIn/signUp/signInWithGoogle/signInWithApple/
    // completeMfaLogin) that already call requestPushNotifications(). Without
    // this, a user who declined at signup and later flips the permission on
    // in iOS Settings never re-triggers registerForRemoteNotifications() --
    // nothing else ever re-checks UNUserNotificationCenter's authorization
    // status after that first decision. Mirrors ChatThreadView.swift's
    // existing scenePhase-driven foreground/background idiom (see its own
    // doc comment on `scenePhase`) rather than adding a second, competing
    // lifecycle-detection mechanism (e.g. a raw
    // UIApplication.willEnterForegroundNotification observer) -- this app
    // already treats scenePhase as its one source of truth for
    // foreground/background transitions.
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Task 20261228-verse-onboarding: decided once, before onboarding can
        // run, so only people who had already finished it get the verse offer.
        VerseTourOfferStore().decideIfNeeded()
    }

    // Task 20261105-push-prompt-sheet: derives the push prompt sheet state from
    // UNUserNotificationCenter on every .active (never cached). Starts fully
    // suppressed (fail closed); ContentView installs the real suppression
    // inputs once it is on screen. Launch with UI-TESTING-PUSH-PROMPT for a
    // deterministic primer (add "push-prompt-denied" for the Settings variant).
    @StateObject private var pushPrompt = FellowScriptApp.makePushPromptCoordinator()

    private static func makePushPromptCoordinator() -> PushPromptCoordinator {
        let args = ProcessInfo.processInfo.arguments
        let startSuppressed: () -> PushPromptSuppression = { PushPromptSuppression(loadingScreen: true) }
        guard args.contains("UI-TESTING-PUSH-PROMPT"),
              let defaults = UserDefaults(suiteName: "UI-TESTING-PUSH-PROMPT") else {
            return PushPromptCoordinator(suppression: startSuppressed)
        }
        // Isolated, freshly reset defaults; post-tour store reports "deferred"
        // with nothing owed so the primer is eligible without touching real state.
        defaults.removePersistentDomain(forName: "UI-TESTING-PUSH-PROMPT")
        defaults.set(true, forKey: PostTourPromptsStore.pushDeferredKey)
        let status: UNAuthorizationStatus = args.contains("push-prompt-denied") ? .denied : .notDetermined
        return PushPromptCoordinator(
            store: PushPromptStore(defaults: defaults),
            postTourStore: PostTourPromptsStore(defaults: defaults, arguments: []),
            suppression: startSuppressed,
            statusProvider: { status }
        )
    }

    // Task 20261105-take-tour-prompt: "Take a quick tour" sheet for users who
    // skipped the walkthrough. Launch with UI-TESTING-TOUR-PROMPT for a
    // deterministic skipped-outcome state in isolated defaults.
    @StateObject private var tourPrompt = FellowScriptApp.makeTourPromptCoordinator()

    private static func makeTourPromptCoordinator() -> TourPromptCoordinator {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains(TourPromptStore.uiTestEnableArgument),
              let defaults = UserDefaults(suiteName: TourPromptStore.uiTestEnableArgument) else {
            return TourPromptCoordinator()
        }
        defaults.removePersistentDomain(forName: TourPromptStore.uiTestEnableArgument)
        defaults.set(TourPromptOutcome.skipped.rawValue, forKey: TourPromptStore.outcomeKey)
        return TourPromptCoordinator(store: TourPromptStore(defaults: defaults, arguments: args))
    }

    private func startNoteSync() {
        NoteSyncCenter.shared.start(userId: appState.currentUser?.user_id ?? "",
                                    autosave: appState.capabilities.isEnabled("note_autosave"),
                                    liveNotes: appState.capabilities.isEnabled("live_notes"))
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(appState)
                .environmentObject(pushPrompt)
                .environmentObject(tourPrompt)
                .environment(\.fsCapabilities, appState.capabilities)
                .preferredColorScheme(.dark)
                // Autosave drafts left on the device are sent for their own user only.
                .onAppear { startNoteSync() }
                .onChange(of: appState.currentUser?.user_id) { _, _ in startNoteSync() }
                .onChange(of: appState.capabilities) { _, _ in startNoteSync() }
                .onReceive(NotificationCenter.default.publisher(for: NoteSyncEnvironment.gateRechecked)) { _ in
                    appState.refreshCapabilities(force: true)
                }
                .onReceive(NotificationCenter.default.publisher(for: .apnsTokenReceived)) { note in
                    if let token = note.object as? String {
                        appState.registerDeviceToken(token)
                    }
                }
                // Task 20260916-callkit-voip-ring: a VoIP token
                // arriving/refreshing while the app is already signed in
                // and running -- the launch-time case (token already
                // cached before this `.onReceive` subscription existed) is
                // separately covered by AppState pulling
                // VoipCallManager.shared.latestVoipToken directly on
                // sign-in/restoreSession (see AppState.swift).
                .onReceive(NotificationCenter.default.publisher(for: .voipTokenReceived)) { note in
                    if let token = note.object as? String {
                        appState.registerVoipDeviceToken(token)
                    }
                }
                // Task 20260929-group-invite-links: Universal Links
                // (https://fellowscript.com/join/<token>) arrive as browsing
                // user activities; the custom scheme arrives via onOpenURL.
                // AppState validates strictly and ignores anything else.
                .onOpenURL { url in appState.handleIncomingURL(url) }
                .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                    if let url = activity.webpageURL { appState.handleIncomingURL(url) }
                }
                .onReceive(NotificationCenter.default.publisher(for: .sessionPushTapped)) { note in
                    if let groupId = note.object as? String {
                        appState.openSession(groupId: groupId)
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .announcementPushTapped)) { note in
                    if let target = note.object as? AnnouncementPushTarget {
                        appState.openAnnouncement(groupId: target.groupId, announcementId: target.announcementId)
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .friendHighlightPushTapped)) { note in
                    if let t = note.object as? FriendHighlightPushTarget {
                        appState.pendingBibleNav = BibleNavTarget(book: t.book, chapter: t.chapter, verse: t.verse)
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .friendRequestPushTapped)) { _ in
                    appState.pendingFriendRequestsOpen = true
                }
                .onReceive(NotificationCenter.default.publisher(for: .groupMembershipPushTapped)) { note in
                    if let t = note.object as? GroupMembershipPushTarget { appState.handleGroupMembershipPush(t) }
                }
                .onReceive(NotificationCenter.default.publisher(for: .threadPushTapped)) { note in
                    if let target = note.object as? ThreadPushTarget {
                        appState.openThread(groupId: target.groupId, threadId: target.threadId)
                    }
                }
                // Task 20260916-call-ring-members: a ring push's tap-through
                // jumps straight into joining the live call rather than just
                // opening the session's chat thread.
                .onReceive(NotificationCenter.default.publisher(for: .ringPushTapped)) { note in
                    if let target = note.object as? RingPushTarget {
                        appState.joinRingedCall(devotionId: target.devotionId, groupId: target.groupId)
                    }
                }
        }
        // Only reacts to .active, not .inactive -- same rationale as
        // ChatThreadView's own scenePhase gate: .inactive also fires for
        // transient states (Control Center, an incoming call/permission
        // overlay, the app-switcher gesture) that never actually left the
        // app, and re-checking on that transient dip would only add
        // redundant work, not new correctness. requestPushNotifications()'s
        // own switch already only ever prompts while genuinely
        // .notDetermined and no-ops on .denied, so repeated .active
        // transitions (locking/unlocking the device, switching apps and
        // back) don't spam a re-prompt -- and registerForRemoteNotifications()
        // is documented by Apple as safe/cheap to call repeatedly, so the
        // .authorized/.provisional/.ephemeral branch re-firing on every
        // foreground isn't observably wasteful either.
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                startNoteSync()
                appState.requestPushNotifications()
                // Task 20261105-push-prompt-sheet: re-derive the prompt state
                // from the live authorization status (never cached).
                Task { await pushPrompt.evaluate() }
                // Task 20261002-shared-foundation: re-read capabilities (throttled).
                appState.refreshCapabilities()
                // Task 20260916-call-background-persistence: resume local
                // video (if it was on and the call is still actually
                // connected) now that the app is foreground again. No-ops
                // when there's no active call.
                #if canImport(AmazonChimeSDK)
                CallController.shared.manager.handleAppForegrounded()
                #endif
                // Task 20261009-discussion-rooms: one immediate room heartbeat (no-op outside a room).
                CallController.shared.rooms.appForegrounded()
                // Task 20261016-notification-badges-logic: refresh unread and
                // friend / join request badges on every foreground (throttled).
                appState.refreshBadgesOnForeground()
            } else if phase == .background {
                // Task 20260914-dictation-tts: per the intake spec's resolved
                // open question, backgrounding stops dictation rather than
                // continuing to read (no Now Playing/remote-command-center
                // infrastructure is in scope). Lives here rather than in a
                // raw UIApplication.didEnterBackgroundNotification observer
                // inside SpeechController itself, matching this file's own
                // established stance (see AppDelegate section above) that
                // scenePhase is this app's one source of truth for
                // foreground/background transitions.
                SpeechController.shared.stop()

                // Task 20260916-call-background-persistence: deliberately does
                // NOT touch CallController.shared.session or
                // ChimeCallManager's audio session/meetingSession here. The
                // entire point of this task is that an active Chime call
                // (audio + mic) keeps running while backgrounded -- see
                // Info.plist's new `audio` UIBackgroundModes entry -- so this
                // branch must leave the call itself completely alone. Only
                // local video, which iOS forbids capturing while backgrounded
                // regardless, is explicitly paused here (and resumed in the
                // `.active` branch above).
                #if canImport(AmazonChimeSDK)
                CallController.shared.manager.handleAppBackgrounded()
                #endif
            }
        }
    }
}

/// DEBUG builds can swap in a local poll preview for screenshots; release always shows ContentView.
private struct RootView: View {
    var body: some View {
        #if DEBUG
        RootOrPollsPreview()
        #else
        ContentView()
        #endif
    }
}
