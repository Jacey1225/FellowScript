// VerseTour.swift -- task 20261228-verse-onboarding.
// Pure values for the walkthrough's verse steps: the two audience switches, the
// capability options, the cue copy per flag and presentation state, and the
// one-time offer's stored state. Views are in VerseTourViews.swift.

import Foundation

/// Who sees the verse steps. One constant each.
enum VerseTourSwitches {
    /// Existing users get a one-time offer on the Bible tab (besides Replay).
    static var existingUserVerseOffer = true
    /// Every new user gets the verse steps, whatever they pick on the survey
    /// (Jacey, 2026-12-28). "remember" already holds them; anyone else gets the
    /// `.verses` part.
    static var versesForAllNewUsers = true
}

/// What the verse sheet offers this user. Frozen when the flow starts and saved
/// with it; a missing key reads as off (fail closed).
struct VerseTourOptions: Codable, Equatable {
    var reactions = false
    var passages = false
    var friends = false
    var askAi = false
    var sharing = false

    static let none = VerseTourOptions()

    /// Both on, so a card never names or rings a control that is hidden now.
    func and(_ o: VerseTourOptions) -> VerseTourOptions {
        VerseTourOptions(reactions: reactions && o.reactions, passages: passages && o.passages,
                         friends: friends && o.friends, askAi: askAi && o.askAi, sharing: sharing && o.sharing)
    }

    var hasSubPage: Bool { friends || askAi }
}

extension VerseTourOptions {
    private enum CodingKeys: String, CodingKey { case reactions, passages, friends, askAi, sharing }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        reactions = try c.decodeIfPresent(Bool.self, forKey: .reactions) ?? false
        passages = try c.decodeIfPresent(Bool.self, forKey: .passages) ?? false
        friends = try c.decodeIfPresent(Bool.self, forKey: .friends) ?? false
        askAi = try c.decodeIfPresent(Bool.self, forKey: .askAi) ?? false
        sharing = try c.decodeIfPresent(Bool.self, forKey: .sharing) ?? false
    }
}

/// What the reader has up, as far as the verse cues care.
enum VersePresentation: Equatable {
    case closed, sheet, friendsPage, askPage, selection
}

/// Controls that get a static gold ring in the verse sheet.
enum VerseRing: Hashable {
    case emojiRow, selectRow, swatches, friendsTile, askTile
}

/// The words on a verse card.
struct VerseCoachContent: Equatable {
    var title: String
    var body: String
    var hint: String?
    var rings: Set<VerseRing> = []
}

enum VerseCueID {
    static let hold = "verse.hold"
    static let mark = "verse.mark"
    static let page = "verse.page"
    static let more = "verse.more"
    static func isVerse(_ id: String?) -> Bool { id?.hasPrefix("verse.") == true }
}

extension OnboardingCue {
    /// The four verse cues; `verse.page` is omitted when there is no sub-page to
    /// visit. Copy here is the default; `verseContent` adapts it to what is up.
    static func verseCues(options o: VerseTourOptions) -> [OnboardingCue] {
        func cue(_ id: String, _ anchor: OnboardingAnchorID?, _ event: OnboardingEvent,
                 action: String? = nil) -> OnboardingCue {
            let c = verseContent(id, options: o, presentation: id == VerseCueID.hold ? .closed : .sheet)
            return OnboardingCue(id: id, surface: .root, destination: .bible, anchor: anchor,
                                 title: c.title, body: c.body, hint: c.hint,
                                 advancesOn: event, actionTitle: action)
        }
        var cues = [cue(VerseCueID.hold, .bibleVerses, .verseSheetOpened),
                    cue(VerseCueID.mark, .bibleVerses, .highlightSaved)]
        if o.hasSubPage { cues.append(cue(VerseCueID.page, .bibleVerses, .verseSubPageReturned)) }
        cues.append(cue(VerseCueID.more, nil, .verseExtrasSeen, action: "Got it"))
        return cues
    }

    static func verseContent(_ id: String, options o: VerseTourOptions,
                             presentation p: VersePresentation,
                             inPassage: Bool = false) -> VerseCoachContent {
        let onSubPage = p == .friendsPage || p == .askPage
        if onSubPage {
            var line = "Tap Back to return to the verse menu."
            if p == .askPage { line += " No need to send a question." }
            return VerseCoachContent(title: line, body: "", hint: nil)
        }
        // Selecting verses, the menu's controls are gone: say only how to get back
        // to it. `verse.mark` is the exception; the colors are its step.
        if p == .selection && id != VerseCueID.mark {
            return VerseCoachContent(title: "Back to the verse menu", body: "",
                                     hint: "Tap Cancel, then hold a verse")
        }
        switch id {
        case VerseCueID.hold:
            return VerseCoachContent(title: "Press and hold a verse",
                                     body: "One menu holds everything you can do with a verse.",
                                     hint: "Touch and hold any verse")
        case VerseCueID.mark:
            if p == .selection {
                return VerseCoachContent(title: "Pick a color", body: "", hint: "Tap more verses first if you like")
            }
            let select = inPassage ? "Adjust Passage" : "Select Verses"
            var c: VerseCoachContent
            switch (o.reactions, o.passages) {
            case (true, true):
                c = .init(title: "Mark what stands out",
                          body: "React with an emoji, or choose \(select) to highlight one verse or several.",
                          hint: "Tap an emoji or \(select)", rings: [.emojiRow, .selectRow])
            case (false, true):
                c = .init(title: "Mark what stands out",
                          body: "Choose \(select) to highlight one verse or several.",
                          hint: "Tap \(select)", rings: [.selectRow])
            case (true, false):
                c = .init(title: "Mark what stands out",
                          body: "React with an emoji, or tap a color to highlight.",
                          hint: "Tap an emoji or a color", rings: [.emojiRow, .swatches])
            case (false, false):
                c = .init(title: "Mark what stands out",
                          body: "Tap a color to highlight this verse.",
                          hint: "Tap a color", rings: [.swatches])
            }
            if p == .closed {
                c.title = "Press and hold a verse"
                c.hint = "Hold a verse to open the menu"
                c.rings = []
            }
            return c
        case VerseCueID.page:
            var c: VerseCoachContent
            if o.friends && o.askAi {
                c = .init(title: "Look further",
                          body: "See friends\u{2019} highlights or ask about the verse. Open one, then come back.",
                          hint: "Open Friends\u{2019} Highlights or Ask AI", rings: [.friendsTile, .askTile])
            } else if o.friends {
                c = .init(title: "Look further",
                          body: "See what friends highlighted here. Open it, then come back.",
                          hint: "Open Friends\u{2019} Highlights", rings: [.friendsTile])
            } else {
                c = .init(title: "Look further",
                          body: "Ask about this verse. Open it, then come back. No need to send anything.",
                          hint: "Open Ask AI", rings: [.askTile])
            }
            if p == .closed {
                c.title = "Open the menu again"
                c.hint = "Touch and hold a verse"
                c.rings = []
            }
            return c
        default:
            var body = o.sharing ? "Add to Note, Copy, Share and Send in Chat." : "Add to Note, Copy and Share."
            body += " What you marked is saved; hold the verse again to change or remove it."
            if o.reactions { body += " The + beside the emojis has more." }
            return VerseCoachContent(title: "Also in this menu", body: body, hint: nil)
        }
    }
}

// MARK: - One-time offer for existing users

enum VerseTourOfferState: String {
    case eligible, notEligible, shown, dismissed, started, completed
}

struct VerseTourOfferStore {
    static let stateKey = "verseTourOfferState.v1"
    /// Opt-in launch argument; the offer is otherwise hidden under "UI-TESTING".
    static let uiTestEnableArgument = "UI-TESTING-VERSE-TOUR"

    var defaults: UserDefaults = .standard
    var arguments: [String] = ProcessInfo.processInfo.arguments

    /// nil until decided. An unrecognised value reads as dismissed (fail closed).
    var state: VerseTourOfferState? {
        guard defaults.object(forKey: Self.stateKey) != nil else { return nil }
        return defaults.string(forKey: Self.stateKey).flatMap(VerseTourOfferState.init(rawValue:)) ?? .dismissed
    }

    /// Once, at this build's first launch: only someone who had already finished
    /// onboarding is eligible. A new install is recorded as not eligible.
    func decideIfNeeded() {
        guard state == nil else { return }
        write(defaults.bool(forKey: "hasCompletedOnboarding") ? .eligible : .notEligible)
    }

    var isEligible: Bool {
        VerseTourSwitches.existingUserVerseOffer && state == .eligible
            && !(arguments.contains("UI-TESTING") && !arguments.contains(Self.uiTestEnableArgument))
    }

    func recordShown() { write(.shown) }
    func recordDismissed() {
        guard state == .eligible || state == .shown else { return }
        write(.dismissed)
    }
    /// Starting the verse steps any way resolves the offer.
    func recordStarted() {
        guard state != .completed, state != .started else { return }
        write(.started)
    }
    func recordCompleted() { write(.completed) }

    private func write(_ s: VerseTourOfferState) { defaults.set(s.rawValue, forKey: Self.stateKey) }
}
