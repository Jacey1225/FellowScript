// OnboardingEngine.swift -- task 20261105-onboarding-redo.
// The single walkthrough engine. Screens call `OnboardingEngine.shared.report(_:)`
// after a real action succeeded; the engine is a no-op unless a walkthrough is
// running and the event matters to the current cue. Views stay thin: they read
// `currentCue`, `gate`, `anchorFrames` and call `skipPart()` / `finishRecap()`.
//
//   report(.devotionSaved)      // in AccountViewModel.createEvent, after the server accepted
//   report(.friendRequestSent)  // in ChatRootView, after sendFriendRequest returned
//
// First run: the survey calls `savePicks` (phase .pending). Once the user is
// signed in and the main screen is ready, ContentView calls `startIfPending()`.
// Replay: Account calls `startReplay(picks:)`; replay never touches the
// PostTourPromptsStore keys, so it cannot re-arm or lift the push deferral.

import SwiftUI
import Combine

@MainActor
final class OnboardingEngine: ObservableObject {
    static let shared = OnboardingEngine()

    /// Free-tier gate for parts that need a subscription. Fails closed.
    enum Gate: Equatable { case open, checking, needsSubscription }

    @Published private(set) var state: OnboardingFlowState?
    @Published private(set) var gate: Gate = .open
    /// Warm, user-facing failure for the current cue (cleared on the next event).
    @Published var errorMessage: String?
    /// Global frames of spotlight targets, reported by `.onboardingAnchor(_:)`.
    @Published private(set) var anchorFrames: [OnboardingAnchorID: CGRect] = [:]

    /// Verse steps (task 20261228): what the sheet offers right now (nil until
    /// capabilities load), what the reader has up, and the iPad drawer state.
    @Published private(set) var liveVerseOptions: VerseTourOptions?
    @Published private(set) var versePresentation: VersePresentation = .closed
    @Published private(set) var verseInPassage = false
    /// An unsaved note keeps the portrait Notes drawer over the verse.
    @Published var drawerBlocksVerse = false
    private var verseStore: OnboardingProgressStore
    private let verseOfferStore: VerseTourOfferStore

    static let uiTestEnableArgument = "UI-TESTING-WALKTHROUGH"
    private var store: OnboardingProgressStore
    /// Chat tour progress slot (task 20261106-chat-tour); separate from `store`.
    private var chatStore: OnboardingProgressStore
    /// Offer lifecycle for the chat tour. The only prompt-ish store the chat tour writes.
    private let chatTourStore: ChatTourStore
    /// Records the first-run outcome for the "Take a quick tour" prompt (task
    /// 20261105-take-tour-prompt). Written only when a FIRST-RUN flow ends.
    private let tourPromptStore: TourPromptStore
    private let arguments: [String]
    private var subscriptionCheck: (() async -> Bool)?
    private var gatedPart: OnboardingPart?
    private var gateTask: Task<Void, Never>?

    init(store: OnboardingProgressStore = OnboardingProgressStore(),
         tourPromptStore: TourPromptStore = TourPromptStore(),
         chatTourStore: ChatTourStore = ChatTourStore(),
         arguments: [String] = ProcessInfo.processInfo.arguments) {
        self.store = store
        self.tourPromptStore = tourPromptStore
        self.arguments = arguments
        self.chatTourStore = chatTourStore
        var chat = store
        chat.slot = OnboardingProgressStore.chatTourKey
        self.chatStore = chat
        var verse = store
        verse.slot = OnboardingProgressStore.verseTourKey
        self.verseStore = verse
        self.verseOfferStore = VerseTourOfferStore(defaults: store.defaults, arguments: arguments)
        // First-run data wins; a chat-tour slot is only read when nothing else is live.
        if let first = store.load() {
            self.state = first
        } else if let saved = chat.load() {
            var normalized = saved
            normalized.normalizeChatResume()
            self.state = normalized
            // Re-save only when the resume normalization actually changed something.
            if normalized != saved { chat.save(normalized) }
        } else if let saved = verse.load() {
            self.state = saved
        } else {
            self.state = nil
        }
    }

    // MARK: Derived

    /// True while a walkthrough or recap owns the screen.
    var isActive: Bool { state?.phase == .walking || state?.phase == .recap }
    /// True from "survey done" until the flow ends. Post-tour prompts wait on this.
    var blocksPostTourPrompts: Bool { state != nil && state?.mode == .firstRun }
    var currentCue: OnboardingCue? { state?.currentCue }
    var currentPart: OnboardingPart? { state?.currentPart }
    var isRecap: Bool { state?.phase == .recap }
    var isReplay: Bool { state?.mode == .replay }
    var isChatTour: Bool { state?.mode == .chatTour }

    var partLine: String {
        guard let s = state, let part = s.currentPart else { return "" }
        switch s.mode {
        case .chatTour: return "Chat tour"
        case .verseTour: return part.label
        case .firstRun, .replay: return "\(part.label) · Part \(s.partNumber) of \(s.totalParts)"
        }
    }

    /// Frozen options AND the live flags.
    var verseOptions: VerseTourOptions {
        let frozen = state?.verseOptions ?? .none
        return liveVerseOptions.map { frozen.and($0) } ?? frozen
    }

    private func content(_ presentation: VersePresentation) -> VerseCoachContent? {
        guard let id = currentCue?.id, VerseCueID.isVerse(id) else { return nil }
        return OnboardingCue.verseContent(id, options: verseOptions, presentation: presentation,
                                          inPassage: verseInPassage)
    }

    /// Words for the inline coach at `place`.
    func verseContent(at place: OnboardingInlineCoach.Place) -> VerseCoachContent? {
        switch place {
        case .sheet: return content(.sheet)
        case .selection: return content(.selection)
        case .subPage: return content(versePresentation == .askPage ? .askPage : .friendsPage)
        }
    }

    /// Words for the card on the reader, shown only with nothing up over it.
    var closedVerseContent: VerseCoachContent? {
        guard var c = content(.closed) else { return nil }
        if drawerBlocksVerse { c.hint = "Save or close your note to reach the verse" }
        return c
    }

    var verseRings: Set<VerseRing> { content(.sheet)?.rings ?? [] }

    /// The reader closes the verse menu (and any selection) when this fires.
    let verseMenuClose = PassthroughSubject<Void, Never>()

    /// "Got it" on the last verse card: advance, then clear the menu out of the
    /// way of whatever comes next (on iPad the reader stays up, so nothing else would).
    func finishVerseExtras() {
        report(.verseExtrasSeen)
        verseMenuClose.send()
    }

    func updateLiveVerseOptions(_ options: VerseTourOptions?) {
        guard liveVerseOptions != options else { return }
        liveVerseOptions = options
        if let s = state, normalized(s) != s { commit(s) }
    }

    func updateVersePresentation(_ presentation: VersePresentation, inPassage: Bool) {
        if versePresentation != presentation { versePresentation = presentation }
        if verseInPassage != inPassage { verseInPassage = inPassage }
    }

    /// The offer's "Show me". No-ops while any flow exists.
    func startVerseTour() {
        guard state == nil else { return }
        var s = OnboardingFlowState(verseTour: .pending)
        s.begin()
        commit(s)
    }

    /// Prefilled prompt for the devotion form while that part is running.
    var starterPromptIfActive: String? {
        currentPart == .devotion && gate == .open
            ? "A short morning devotion on a passage I can read in five minutes, with one question to pray over."
            : nil
    }

    // MARK: Setup

    /// Provides the entitlement lookup (read-only; entitlement logic is unchanged).
    func configure(service: DataServiceProtocol, userId: String) {
        subscriptionCheck = {
            guard !userId.isEmpty else { return false }
            if (try? await service.fetchUsage(userId: userId))?.subscribed == true { return true }
            return !(await StoreKitManager.shared.activeEntitlementProductIDs()).isEmpty
        }
        refreshGate()
    }

    // MARK: Lifecycle

    /// Survey finished (pre-auth). Persist picks; the walkthrough starts after sign-in.
    func savePicks(_ picks: Set<OnboardingTopic>) {
        commit(OnboardingFlowState(mode: .firstRun, picks: picks))
    }

    /// Sign-in finished: start the saved first-run flow. Safe to call repeatedly.
    func startIfPending() {
        guard var s = state, s.phase == .pending, s.mode == .firstRun else { return }
        // Existing UI tests sign in through onboarding and must not meet a coach
        // card or recap; "UI-TESTING-WALKTHROUGH" opts a test back in.
        if arguments.contains("UI-TESTING"), !arguments.contains(Self.uiTestEnableArgument) {
            commit(nil)
            return
        }
        s.begin()
        commit(s)
    }

    /// Replay from Account (user already signed in).
    func startReplay(picks: Set<OnboardingTopic>) {
        guard state == nil else { return }  // never clobber a running first-run flow
        var s = OnboardingFlowState(mode: .replay, picks: picks)
        s.begin()
        commit(s)
    }

    /// Chat tour from the Chat tab offer or Account. `options` describes this
    /// user's real friends and capabilities (build it fail-closed). Never touches
    /// TourPromptStore or PostTourPromptsStore. No-ops while any flow exists.
    func startChatTour(options: ChatTourOptions) {
        guard state == nil else { return }
        var s = OnboardingFlowState(chatTour: options)
        s.begin()
        commit(s)
        chatTourStore.recordStarted()
    }

    /// Recap "Continue": ends the flow. First run: ContentView then runs the
    /// existing push and subscribe prompts (the engine never arms or clears them).
    func finishRecap() {
        guard let s = state, s.phase == .recap else { return }
        // First run only: remember whether anything was finished so a skipper can
        // be offered the tour later. Replay never writes the marker.
        if s.mode == .firstRun { tourPromptStore.recordFirstRunOutcome(completedParts: s.completed.count) }
        if s.mode == .chatTour, s.completed.contains(.chat) { chatTourStore.recordCompleted() }
        commit(nil)
    }

    // MARK: Events

    func report(_ event: OnboardingEvent) {
        guard var s = state, s.phase == .walking, gate == .open else { return }
        // Opening the menu or going Back is cheap: it counts only on its own
        // step, so it never jumps over the note or highlight steps.
        if event == .verseSheetOpened, s.currentCue?.id != VerseCueID.hold { return }
        if event == .verseSubPageReturned, s.currentCue?.id != VerseCueID.page { return }
        errorMessage = nil
        guard s.apply(event) != .ignored else { return }
        commit(s)
    }

    /// A step's real action failed: keep the step open and show why.
    func reportFailure(_ event: OnboardingEvent, message: String) {
        guard let s = state, s.phase == .walking, let part = s.currentPart,
              s.cues(for: part).contains(where: { $0.advancesOn == event }) else { return }
        errorMessage = message
    }

    /// A surface (sheet or pushed screen) went away. If the current cue lived
    /// there, rewind to the part's first cue. A late success event still lands
    /// because `apply` accepts any cue at or after the current one.
    func surfaceDismissed(cueIDs: Set<String>) {
        guard var s = state, let cue = s.currentCue, cueIDs.contains(cue.id), s.cueIndex > 0 else { return }
        s.rewindToFirstCue()
        commit(s)
    }

    func surfaceDismissed(_ surface: OnboardingSurface) {
        guard let cue = state?.currentCue, cue.surface == surface else { return }
        surfaceDismissed(cueIDs: [cue.id])
    }

    /// Escape hatch for a chat tour the user cannot continue: ends it without a
    /// recap and keeps the offer state as-is. Never touches a first-run flow.
    func endChatTour() {
        guard state?.mode == .chatTour else { return }
        commit(nil)
    }

    func skipPart() {
        guard var s = state, s.phase == .walking else { return }
        errorMessage = nil
        s.skipCurrentPart()
        commit(s)
    }

    // MARK: Anchors

    func updateAnchor(_ id: OnboardingAnchorID, frame: CGRect?) {
        guard isActive else { return }
        if let frame, frame.width > 1, frame.height > 1 {
            if anchorFrames[id] != frame { anchorFrames[id] = frame }
        } else if anchorFrames[id] != nil {
            anchorFrames[id] = nil
        }
    }

    // MARK: Internals

    /// Captures the verse options once they are known, and passes over
    /// `verse.page` when neither sub-page is available any more.
    private func normalized(_ state: OnboardingFlowState) -> OnboardingFlowState {
        var s = state
        guard s.mode != .chatTour, s.phase != .pending, let live = liveVerseOptions else { return s }
        if s.verseOptions == nil { s.setVerseOptions(live) }
        if !live.hasSubPage { s.passVersePage() }
        return s
    }

    private func commit(_ proposed: OnboardingFlowState?) {
        var new = proposed.map(normalized)
        if VerseCueID.isVerse(new?.currentCue?.id) { verseOfferStore.recordStarted() }
        // The offer's tour has no recap: it ends on "Got it".
        if new?.mode == .verseTour, new?.phase == .recap {
            verseOfferStore.recordCompleted()
            new = nil
        }
        let previousMode = state?.mode
        state = new
        switch new?.mode ?? previousMode {
        case .chatTour: chatStore.save(new)   // ending one never touches the first-run slot
        case .verseTour: verseStore.save(new)
        default: store.save(new)
        }
        if new == nil { anchorFrames = [:]; errorMessage = nil; drawerBlocksVerse = false }
        refreshGate()
    }

    /// Re-evaluates the subscription gate when the current part changes.
    /// Unknown, offline or erroring lookups stay closed (needsSubscription).
    private func refreshGate() {
        guard let part = currentPart, part.requiresSubscription else {
            gateTask?.cancel(); gatedPart = nil; gate = .open
            return
        }
        guard gatedPart != part else { return }
        gatedPart = part
        gateTask?.cancel()
        guard let check = subscriptionCheck else {
            gate = .needsSubscription  // fail closed until configured
            gatedPart = nil
            return
        }
        gate = .checking
        gateTask = Task { [weak self] in
            let subscribed = await check()
            guard !Task.isCancelled, let self, self.gatedPart == part else { return }
            self.gate = subscribed ? .open : .needsSubscription
        }
    }
}
