// VerseTourViews.swift -- task 20261228-verse-onboarding.
// The verse cues' inline coach (verse sheet, sub-pages, selection bar), the gold
// ring on the pointed-at controls, the existing-user offer card and its wiring.
// The inline coach is laid out in the flow: it pushes controls, never covers them.

import SwiftUI
import Combine

// MARK: - Inline coach

struct OnboardingInlineCoach: View {
    enum Place { case sheet, subPage, selection }
    let place: Place

    @ObservedObject private var engine = OnboardingEngine.shared
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if let cue = engine.currentCue, VerseCueID.isVerse(cue.id), let content = engine.verseContent(at: place) {
            card(cue, content)
        }
    }

    private var presentation: VersePresentation {
        switch place {
        case .sheet: return .sheet
        case .selection: return .selection
        case .subPage: return engine.versePresentation == .askPage ? .askPage : .friendsPage
        }
    }

    private func card(_ cue: OnboardingCue, _ content: VerseCoachContent) -> some View {
        // Little room beside the colors and on sub-pages at accessibility sizes.
        let tight = typeSize.isAccessibilitySize && place != .sheet
        let cues = engine.currentPart.map { engine.state?.cues(for: $0) ?? [] } ?? []
        let number = (cues.firstIndex { $0.id == cue.id } ?? 0) + 1
        return VStack(alignment: .leading, spacing: 6) {
            if !tight {
                HStack(alignment: .firstTextBaseline) {
                    Text(engine.partLine.uppercased())
                        // Fixed, like the root card: room goes to the words.
                        .font(.custom("Geist-SemiBold", fixedSize: 11)).tracking(1)
                        .foregroundColor(Theme.gold.opacity(0.85))
                    Spacer(minLength: 8)
                    Text("\(number) of \(cues.count)")
                        .font(.fsHelper).foregroundColor(Theme.textSecondary)
                }
                .accessibilityElement(children: .combine)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(content.title)
                    .font(.custom("Geist-Bold", size: 15, relativeTo: .headline))
                    .foregroundColor(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                if !content.body.isEmpty && !tight {
                    Text(content.body)
                        .font(.custom("Geist-Regular", size: 13, relativeTo: .footnote))
                        .foregroundColor(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let hint = content.hint {
                    Label(hint, systemImage: "hand.tap")
                        .font(.custom("Geist-SemiBold", size: 13, relativeTo: .footnote))
                        .foregroundColor(Theme.gold)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel([content.title, content.body, content.hint ?? ""]
                .filter { !$0.isEmpty }.joined(separator: ". "))
            if let message = engine.errorMessage {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.custom("Geist-SemiBold", size: 13, relativeTo: .footnote))
                    .foregroundColor(Theme.error)
                    .accessibilityLabel("Problem: \(message)")
            }
            HStack {
                Spacer()
                button(cue)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .coachCardBackground()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("verseTour.inline")
        .onAppear { announce(cue, content, number: number, of: cues.count) }
        .onChange(of: cue.id) { _, _ in announce(cue, content, number: number, of: cues.count) }
    }

    @ViewBuilder private func button(_ cue: OnboardingCue) -> some View {
        if let action = cue.actionTitle {
            Button {
                if cue.id == VerseCueID.more { engine.finishVerseExtras() } else { engine.report(cue.advancesOn) }
            } label: {
                Text(action)
                    .font(.custom("Geist-Bold", size: 14, relativeTo: .body))
                    .foregroundColor(Theme.ink)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 44)
                    .background(Capsule().fill(Theme.goldGradient))
            }
            .buttonStyle(.plain)
            .accessibilityHint("Goes to the next step")
        } else {
            Button { engine.skipPart() } label: {
                Text("Skip this step")
                    .font(.custom("Geist-SemiBold", size: 14, relativeTo: .body))
                    .foregroundColor(Theme.textPrimary)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .background(Capsule().fill(Theme.fieldFill))
                    .overlay(Capsule().strokeBorder(Theme.fieldBorder, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .accessibilityHint("Moves on to the next step")
        }
    }

    private func announce(_ cue: OnboardingCue, _ content: VerseCoachContent, number: Int, of total: Int) {
        let text = "\(engine.partLine), step \(number) of \(total). \(content.title). \(content.hint ?? "")"
        // After the sheet's own screen-changed announcement.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            guard OnboardingEngine.shared.currentCue?.id == cue.id else { return }
            UIAccessibility.post(notification: .announcement, argument: text)
        }
    }
}

// MARK: - Gold ring

private struct VerseCoachRing: ViewModifier {
    let ring: VerseRing
    @ObservedObject private var engine = OnboardingEngine.shared

    func body(content: Content) -> some View {
        content.overlay {
            if engine.verseRings.contains(ring) {
                RoundedRectangle(cornerRadius: Theme.radiusLG)
                    .strokeBorder(Theme.gold, lineWidth: 2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

extension View {
    @ViewBuilder
    func verseCoachRing(_ ring: VerseRing?) -> some View {
        if let ring { modifier(VerseCoachRing(ring: ring)) } else { self }
    }
}

// MARK: - Existing-user offer

@MainActor
final class VerseTourOfferCoordinator: ObservableObject {
    static let shared = VerseTourOfferCoordinator()

    /// Same priority inputs as the chat tour offer; `onChatTab` is not used.
    @Published var suppression = ChatTourOfferSuppression()
    @Published private(set) var isPresented = false
    var store = VerseTourOfferStore()
    private var offeredThisSession = false

    var isVisible: Bool {
        isPresented && OnboardingEngine.shared.state == nil && suppression.blockingReason == nil
    }

    /// Counted at presentation, so leaving the tab or a relaunch never brings it back.
    func evaluate() {
        guard !offeredThisSession, OnboardingEngine.shared.state == nil, OnboardingEngine.shared.liveVerseOptions != nil,
              suppression.blockingReason == nil, store.isEligible else { return }
        store.recordShown()
        offeredThisSession = true
        isPresented = true
    }

    /// The reader left the screen.
    func leave() { isPresented = false }

    func start() {
        isPresented = false
        OnboardingEngine.shared.startVerseTour()
    }

    func dismiss() {
        isPresented = false
        store.recordDismissed()
    }
}

struct VerseTourOfferCard: View {
    @ObservedObject private var coordinator = VerseTourOfferCoordinator.shared
    @ObservedObject private var engine = OnboardingEngine.shared
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // Always in the hierarchy so the .task runs while the card is hidden.
        ZStack {
            Color.clear
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .task(id: "\(coordinator.suppression.blockingReason?.rawValue ?? -1)|\(engine.liveVerseOptions != nil)") {
                    // Let the reader settle first.
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    if !Task.isCancelled { coordinator.evaluate() }
                }
            if coordinator.isVisible { card.transition(.opacity) }
        }
        .onDisappear { coordinator.leave() }
    }

    /// At accessibility sizes the card is title and buttons only, with capped text,
    /// so the first verses stay readable behind it. VoiceOver still reads the body.
    private var card: some View {
        let compact = typeSize.isAccessibilitySize
        let title = "Verses have a new menu"
        let verbs = engine.liveVerseOptions?.reactions == true ? "react, highlight" : "highlight"
        let message = "Press and hold a verse to \(verbs), add a note and more. It takes about a minute."
        return VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.custom("Geist-Bold", size: 17, relativeTo: .headline))
                .foregroundColor(Theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .accessibilityLabel(compact ? "\(title). \(message)" : title)
            if !compact {
                Text(message)
                    .font(.custom("Geist-Regular", size: 14, relativeTo: .body))
                    .foregroundColor(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // Stacked only when the two do not fit side by side.
            ViewThatFits(in: .horizontal) {
                HStack {
                    notNowButton
                    Spacer()
                    showMeButton
                }
                VStack(alignment: .leading, spacing: 4) {
                    showMeButton
                    notNowButton
                }
            }
        }
        .padding(compact ? 12 : 16)
        .coachCardBackground()
        .frame(maxWidth: 420)
        .padding(.horizontal, 16)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .accessibilityElement(children: .contain)
    }

    private var notNowButton: some View {
        Button { coordinator.dismiss() } label: {
            Text("Not now")
                .font(.custom("Geist-SemiBold", size: 15, relativeTo: .body))
                .foregroundColor(Theme.textPrimary)
                .lineLimit(1)
                .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("verseTour.offer.dismiss")
    }

    private var showMeButton: some View {
        Button { coordinator.start() } label: {
            Text("Show me")
                .font(.custom("Geist-Bold", size: 14, relativeTo: .body))
                .foregroundColor(Theme.ink)
                .lineLimit(1)
                .padding(.horizontal, 18)
                .frame(minHeight: 44)
                .background(Capsule().fill(Theme.goldGradient))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("verseTour.offer.start")
    }
}

// MARK: - Wiring

/// Docks the offer at the bottom of the reader, clear of the floating tab bar.
struct VerseTourOfferDock: ViewModifier {
    let embedded: Bool
    let hidden: Bool
    @Environment(\.floatingTabBarReserve) private var tabBarReserve

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if !hidden {
                VerseTourOfferCard().padding(.bottom, embedded ? 12 : tabBarReserve + 8)
            }
        }
    }
}

/// Feeds the engine the live verse options (nil until capabilities have loaded)
/// and the offer its suppression inputs.
struct VerseTourWiring: ViewModifier {
    let options: VerseTourOptions?
    let suppression: ChatTourOfferSuppression

    func body(content: Content) -> some View {
        content
            .task(id: options) { OnboardingEngine.shared.updateLiveVerseOptions(options) }
            .task(id: suppression) {
                var inputs = suppression
                inputs.onChatTab = true
                VerseTourOfferCoordinator.shared.suppression = inputs
            }
    }
}
