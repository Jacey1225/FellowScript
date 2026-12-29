// SOURCE: frontend/src/theme.js, frontend/src/styles/global.css
// All design tokens for FellowScript iOS. Zero hardcoded values elsewhere.

import SwiftUI

enum Theme {

    // ── Brand colors ──────────────────────────────────────────────────────────
    static let gold        = Color(hex: "#D4922A")   // honey amber — warmer & brighter
    static let goldDim     = Color(hex: "#B07820")
    static let goldLight   = Color(hex: "#F0AE40")
    static let parchment   = Color(hex: "#F5EAD0")   // softer warm cream
    static let ink         = Color(hex: "#1A100A")

    // ── Background / surface hierarchy ────────────────────────────────────────
    static let bgPage      = Color(hex: "#1E1812")   // warm dark (replaces cold #1C1C1C)
    static let navBg       = Color(hex: "#120D08").opacity(0.97)
    static let islandBg    = Color(hex: "#180E06").opacity(0.93)
    static let widgetBg    = Color(hex: "#180E06").opacity(0.99)
    static let cardBg      = Color(hex: "#221508").opacity(0.90)
    static let bibleText   = Color(hex: "#EDE1C3")
    static let inputBg     = Color(hex: "#180D05").opacity(0.72)
    static let dangerBg    = Color(hex: "#280808").opacity(0.75)
    // Translucent panel glass (task 20260830-bible-nav-dropdown-blur): meant
    // to sit as an overlay in front of a `.ultraThinMaterial` backdrop-blur
    // layer (never as a background on its own), so a floating panel can show
    // real blurred content behind it instead of an opaque fill, while still
    // landing in this app's warm dark tone rather than the material's
    // default cool system-grey. Built from the same base hue as islandBg/
    // widgetBg above, just non-opaque. Mirrors the web app's Warm Vellum
    // Glass panel tint (task 20260826-glass-verse-selector-messages),
    // adapted to this token's own base hex rather than importing the web's.
    // Opacity corrected 0.35 -> 0.14 (task 20260830-bible-nav-dropdown-blur,
    // second pass): 0.35 live-measured as compounding with `.ultraThinMaterial`'s
    // own dark-mode opacity into a near-fully-opaque composite (backdrop
    // correlation -0.20, i.e. none) -- 0.14 verified live to keep a real,
    // clearly-blurred-not-opaque backdrop signal (correlation up to ~0.57
    // against the true backdrop in the panel's non-chrome areas). This token
    // no longer carries the AA-contrast floor for panel text on its own --
    // text that can't tolerate a variable/bright backdrop (e.g. the header
    // row) gets its own dedicated near-opaque background instead; see
    // BibleNavDropdown.header in BibleReaderView.swift.
    static let panelGlassTint = Color(hex: "#180E06").opacity(0.14)

    // ── Borders ───────────────────────────────────────────────────────────────
    static let borderGold      = Color(hex: "#D4922A").opacity(0.32)
    static let borderGoldDim   = Color(hex: "#D4922A").opacity(0.18)
    static let borderGoldFaint = Color(hex: "#D4922A").opacity(0.12)
    static let borderDanger    = Color(hex: "#DC3232").opacity(0.25)
    // Note card surface (see noteCardSurface): neutral translucent gray (no brown tint).
    static let cardGlassGray   = Color(hex: "#9A9A9A").opacity(0.16)
    static let borderGray      = Color.white.opacity(0.14)

    // ── Text ──────────────────────────────────────────────────────────────────
    static let textPrimary    = Color(hex: "#F5EAD0")
    static let textSecondary  = Color(hex: "#F5EAD0").opacity(0.55)
    static let textMuted      = Color(hex: "#F5EAD0").opacity(0.28)
    // Activity calendar (task 20261114-activity-calendar): 70% parchment, the
    // lightest value that holds 4.5:1 on the glass Home card and bloom ground.
    static let textCalendar   = Color(hex: "#F5EAD0").opacity(0.70)
    static let textGold       = Color(hex: "#D4922A")
    static let textGoldMuted  = Color(hex: "#D4922A").opacity(0.55)

    // ── Tab bar ───────────────────────────────────────────────────────────────
    static let accentColor  = Color(hex: "#D4922A")
    static let tabInactive  = Color(hex: "#F5EAD0").opacity(0.38)

    // ── Highlight swatch colors ───────────────────────────────────────────────
    static let hlYellow  = Color(hex: "#F5E642")
    static let hlRed     = Color(hex: "#E07070")
    static let hlGreen   = Color(hex: "#6DBF7E")
    static let hlBlue    = Color(hex: "#7EB8E0")
    static let hlPurple  = Color(hex: "#B07EE0")

    static let highlightColors: [Color] = [hlYellow, hlRed, hlGreen, hlBlue, hlPurple]
    static let highlightHex: [String]   = ["#F5E642", "#E07070", "#6DBF7E", "#7EB8E0", "#B07EE0"]

    // ── Status ────────────────────────────────────────────────────────────────
    static let success = Color(hex: "#4CAF78")
    static let error   = Color(hex: "#E06060")

    // ── Corner radii (rounder = friendlier) ──────────────────────────────────
    static let radiusSM: CGFloat = 8
    static let radius:   CGFloat = 12
    static let radiusLG: CGFloat = 16
    static let radiusXL: CGFloat = 24
    // Full-height bottom-sheet presentation chrome (e.g. SessionCreatorSheet)
    // needs a rounder corner than any existing card/tile radius above — no
    // existing token covers this larger "sheet" scale, so it's added here
    // rather than reusing radiusXL and losing the bottom-sheet's intended
    // roundness. Continues the SM/·/LG/XL naming ladder.
    static let radiusXXL: CGFloat = 36

    // ── Spacing ───────────────────────────────────────────────────────────────
    static let spacingXS: CGFloat = 4
    static let spacingSM: CGFloat = 8
    static let spacingMD: CGFloat = 16
    static let spacingLG: CGFloat = 24
    static let spacingXL: CGFloat = 32

    // ── Typography sizes ──────────────────────────────────────────────────────
    static let fontDisplayXL: CGFloat = 34
    static let fontDisplayLG: CGFloat = 28
    static let fontDisplayMD: CGFloat = 22
    static let fontHeading:   CGFloat = 18
    static let fontBody:      CGFloat = 16
    static let fontSM:        CGFloat = 14
    static let fontXS:        CGFloat = 12
    static let fontXXS:       CGFloat = 10

    // ── Bible reader font size steps ─────────────────────────────────────────
    static let bibleFontSizes: [CGFloat] = [14, 17, 20, 24]
    static let bibleFontLabels = ["Small", "Medium", "Large", "X-Large"]
}

// ── Font builders ─────────────────────────────────────────────────────────────
// Ember Glass typography (task 20260827-ember-glass-chat-rewrite, design gate
// §7): real bundled fonts, not system-font stand-ins. Font files live in
// FellowScript/Fonts/*.ttf (picked up automatically by the FellowScript
// target's file-system-synchronized group) and are registered in Info.plist's
// UIAppFonts. License check (SIL Open Font License 1.1, verified against the
// actual shipped font files) recorded in FellowScript/Fonts/NOTICE.md.
//
// playfair()→ real Playfair Display        — display-scale headings (18pt+);
//              name is kept because it is now literally accurate (previously
//              rendered SF Pro Rounded despite the name).
// inter()   → real Inter                   — everything else; replaces the
//              retired lora() (which rendered New York and would still have
//              lied under a name/font mismatch — Lora is itself a distinct
//              real Google-Fonts serif — so a correctly-named function was
//              introduced instead of repointing the old name).
// verseRef()→ real Playfair Display Italic — scripture verse references only
//              (previously New York Light); the sole reusable italic role.
extension Font {
    /// Only the weights actually bundled (Regular/SemiBold/Bold) are mapped;
    /// anything else falls back to its nearest bundled neighbor rather than
    /// silently resolving to no font at all.
    private static func playfairPostScriptName(for weight: Font.Weight) -> String {
        switch weight {
        case .regular, .light, .thin, .ultraLight:
            return "PlayfairDisplay-Regular"
        case .medium, .semibold:
            return "PlayfairDisplay-SemiBold"
        default: // .bold, .heavy, .black, and any future case
            return "PlayfairDisplay-Bold"
        }
    }

    private static func interPostScriptName(for weight: Font.Weight) -> String {
        switch weight {
        case .medium, .semibold:
            return "Inter-SemiBold"
        case .bold, .heavy, .black:
            return "Inter-Bold"
        default: // .regular, .light, .thin, .ultraLight, and any future case
            return "Inter-Regular"
        }
    }

    static func playfair(_ size: CGFloat, weight: Font.Weight = .bold) -> Font {
        .custom(playfairPostScriptName(for: weight), size: size)
    }
    static func inter(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .custom(interPostScriptName(for: weight), size: size)
    }
    /// Schibsted Grotesk SemiBold (the website homepage wordmark face), scaled
    /// with Dynamic Type. Static instance, PostScript name from the file's
    /// `name` table; only the one weight the wordmark needs is bundled.
    static func schibstedWordmark(_ size: CGFloat, relativeTo textStyle: Font.TextStyle = .largeTitle) -> Font {
        .custom("SchibstedGrotesk-SemiBold", size: size, relativeTo: textStyle)
    }
    static func verseRef(_ size: CGFloat) -> Font {
        .custom("PlayfairDisplay-Italic", size: size)
    }

    /// Dynamic-Type-responsive `.inter` (task 20260828-note-reply-continuation-ios,
    /// critique R7 partial): `.custom(_:size:)` above is a fixed point size that
    /// never grows with the user's text-size setting. NoteDetailView's new reply
    /// cards ("most text-dense new surface," per the source design critique) use
    /// this `relativeTo:` overload instead so that one new surface scales, without
    /// touching every other `.inter` call site's fixed sizing screen-wide.
    static func interScaled(_ size: CGFloat, weight: Font.Weight = .regular,
                             relativeTo textStyle: Font.TextStyle = .body) -> Font {
        .custom(interPostScriptName(for: weight), size: size, relativeTo: textStyle)
    }
}

/// Homepage wordmark: one run of "FellowScript", semibold, -0.01em tracking,
/// #FFF8EE, set in bundled Schibsted Grotesk SemiBold.
struct WordmarkText: View {
    var size: CGFloat = Theme.fontDisplayLG
    var relativeTo: Font.TextStyle = .largeTitle
    var body: some View {
        Text("FellowScript")
            .font(Font.schibstedWordmark(size, relativeTo: relativeTo))
            .tracking(-0.01 * size)
            .foregroundColor(Color(hex: "#FFF8EE"))
            .accessibilityLabel("FellowScript")
    }
}

// ── Color from hex string ─────────────────────────────────────────────────────
extension Color {
    init(hex: String) {
        var h = hex.trimmingCharacters(in: .init(charactersIn: "#"))
        if h.count == 6 { h += "FF" }
        let v = UInt64(h, radix: 16) ?? 0
        let r = Double((v >> 24) & 0xFF) / 255
        let g = Double((v >> 16) & 0xFF) / 255
        let b = Double((v >>  8) & 0xFF) / 255
        let a = Double( v        & 0xFF) / 255
        self.init(red: r, green: g, blue: b, opacity: a)
    }
}

// ── Elevation mechanism (Ember Glass) ──────────────────────────────────────────
// Design gate decision (task 20260827-ember-glass-chat-rewrite, §1): drop every
// drop shadow — Chat had zero native blur to begin with, so this is an
// explicit adoption of a flat/hairline elevation language, not a regression.
// A surface's existing full-perimeter border stroke is kept unchanged; this
// only adds a top-edge-only lit hairline (a 1px stroke with a light-to-clear
// vertical gradient) so the surface still reads as "raised" without a shadow.
// One reusable primitive here, applied identically everywhere a shadow used
// to live (WidgetCard below; PillButton/RoundIconButton, SessionBanner,
// SessionCreatorSheet, and message bubbles in the frontend step that follows)
// so there is exactly one elevation language across all five surfaces named
// in the acceptance criteria — no mixing.
extension View {
    func topEdgeHighlight<S: Shape>(_ shape: S, lineWidth: CGFloat = 1) -> some View {
        overlay(alignment: .top) {
            shape
                .stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.30), .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: lineWidth
                )
        }
    }
}

// ── Note card surface ─────────────────────────────────────────────────────────
// The Notes list card look (neutral grey glass, thin light edge), shared by the
// note cards, every text input and the chat bubbles. `border` carries state
// (focus, error, sent); `base` puts an opaque fill underneath for controls that
// float over scrolling content, so text never shows through them.
extension View {
    func noteCardSurface<S: InsettableShape>(_ shape: S, border: Color = Theme.borderGray,
                                             borderWidth: CGFloat = 1, base: Color = .clear) -> some View {
        background(shape.fill(Theme.cardGlassGray).background(shape.fill(base)))
            .overlay(shape.strokeBorder(border, lineWidth: borderWidth).allowsHitTesting(false))
    }
}

// ── Shared card modifier ──────────────────────────────────────────────────────
struct WidgetCard: ViewModifier {
    var padding: CGFloat = Theme.spacingMD

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(Theme.cardBg)
            .clipShape(RoundedRectangle(cornerRadius: Theme.radiusLG))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.radiusLG)
                    .stroke(Theme.borderGoldDim, lineWidth: 1)
            )
            .topEdgeHighlight(RoundedRectangle(cornerRadius: Theme.radiusLG))
    }
}

extension View {
    func widgetCard(padding: CGFloat = Theme.spacingMD) -> some View {
        modifier(WidgetCard(padding: padding))
    }
}

// ── Shared "warm bloom ground" background ─────────────────────────────────────
// Extracted (task 20260902-submenu-visual-redesign) from the identical
// two-RadialGradient wash duplicated across DashboardView.swift,
// AccountView.swift, NotesListView.swift, ChatRootView.swift, and
// BibleReaderView.swift (task 20260901-dashboard-background-consistency made
// those five uniform). This is the exact same hex/opacity/anchor/radius
// recipe, just reusable, so the four submenu sheets in this task (and any
// future screen) pick up one shared call rather than a 6th/7th/8th/9th hand
// copy. The five pre-existing call sites are intentionally left as their own
// inline copies for this task — not repointed at this modifier, to keep this
// change scoped to the four sheets that actually need it.
extension View {
    func warmBloomBackground() -> some View {
        background(
            ZStack {
                Theme.bgPage
                RadialGradient(colors: [Color(hex: "#D4922A").opacity(0.20), .clear],
                               center: UnitPoint(x: 0.12, y: 0.16), startRadius: 10, endRadius: 380)
                RadialGradient(colors: [Color(hex: "#B8761D").opacity(0.12), .clear],
                               center: UnitPoint(x: 0.92, y: 0.60), startRadius: 10, endRadius: 340)
            }
            .ignoresSafeArea()
        )
    }
}

// ── Warm brown canvas (iPad sign-in) ──────────────────────────────────────────
// Mirrors the web `body.page-warm` recipe in frontend global.css: a vertical
// brown gradient plus two amber blooms. Used only by the iPad auth card.
extension View {
    func warmCanvasBackground() -> some View {
        background(
            ZStack {
                LinearGradient(colors: [Color(hex: "#43301A"), Color(hex: "#2F2213"), Color(hex: "#1D150D")],
                               startPoint: .top, endPoint: .bottom)
                RadialGradient(colors: [Color(hex: "#D6A046").opacity(0.42), .clear],
                               center: UnitPoint(x: 0.0, y: 0.0), startRadius: 10, endRadius: 560)
                RadialGradient(colors: [Color(hex: "#D6A046").opacity(0.28), .clear],
                               center: UnitPoint(x: 1.0, y: 1.0), startRadius: 10, endRadius: 520)
            }
            .ignoresSafeArea()
        )
    }
}

// ── Scroll top-edge feather (List content fades under a custom header) ───────
// Adapts the ScrollView content-edge `.mask` technique from NoteDetailView
// (task 20260830-note-detail-scroll-fade-toolbar-bg) for `List`: masking the
// List itself (not its content, and not a separate overlay/background panel
// -- this only alters the List's own alpha compositing, so nothing new is
// drawn on top of or behind the screen) anchors the gradient to the List's
// own fixed on-screen frame, so it fades consistently regardless of scroll
// offset, rather than scrolling away with the content -- confirmed live to
// composite identically on `List` as it does on `ScrollView`, no adaptation
// needed for the mask mechanism itself (task
// 20260831-notes-messages-list-scroll-blur).
//
// IMPORTANT, learned mid-task from a live scrolled-state screenshot: this
// mask alone does NOT create breathing room -- `.contentMargins(.top:)` only
// offsets the AT-REST scroll position, not a persistent scrolled-state
// buffer, so a row can still scroll to within a hair of the List's own
// top-edge frame boundary, which sits flush against whatever custom
// header/toggle/chip row is directly above it in the enclosing VStack. Right
// up against that boundary, the row's own rounded card corner/shadow reads
// as visibly colliding with the header row above, not just "unblurred."
// Fixing that requires an actual structural gap between the header content
// and the List's own frame -- ordinary `.padding(.top:)` OUTSIDE this mask
// (call-site convention below), not more `.contentMargins`. This modifier
// only owns the edge-fade half of the fix; the persistent gap is the other,
// separate half every call site must also apply.
//
// One reusable modifier here rather than five hand-rolled copies, following
// this file's own topEdgeHighlight/widgetCard pattern above -- used by every
// custom-header list screen (NotesListView's notesTab/highlightsTab,
// ChatRootView's friendsList/groupsList/agentsList), all of which needed
// visually identical treatment.
extension View {
    func scrollTopEdgeFeather(height: CGFloat = 56) -> some View {
        mask(
            VStack(spacing: 0) {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black.opacity(0.55), location: 0.55),
                        .init(color: .black, location: 1)
                    ],
                    startPoint: .top, endPoint: .bottom
                )
                .frame(height: height)
                Color.black
            }
        )
    }
}

// ── Gold gradient (amber-gradient buttons/chips) ───────────────────────────
// Composed entirely from the existing goldLight/goldDim tokens above — no new
// hex literals. Several restyled Chat surfaces (PillButton, SegmentedDuration-
// Control's active segment, ChipToggle's "on" state, outgoing message
// avatars) need a reusable diagonal gold gradient rather than each call site
// hand-rolling its own `LinearGradient(colors: [...])`.
extension Theme {
    static let goldGradient = LinearGradient(
        colors: [goldLight, goldDim],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
}

// ── Shared interaction conventions (task 20260831-interaction-polish-conventions) ──
// Three app-wide gestures — pull-to-refresh, scroll/tap keyboard dismissal,
// tap-outside-to-dismiss for custom overlays — built once here (this file's
// existing topEdgeHighlight/widgetCard/scrollTopEdgeFeather pattern above:
// one reusable modifier, applied at every relevant call site) rather than as
// three-times-or-more bespoke per-screen logic, per this app's "abstract it
// by default when logic is actually shared" convention.
//
// Pull-to-refresh itself needs no new shared modifier — native `.refreshable`
// is already the one-line, one-mechanism primitive SwiftUI provides (its
// spinner motion is system-driven and already Reduce-Motion aware on its
// own), so each in-scope List/ScrollView call site below just wires
// `.refreshable { await <that screen's existing reload method> }` directly.
// What DOES need sharing is keyboard dismissal and tap-outside-dismiss,
// below.

// ── Keyboard dismiss on scroll or tap ─────────────────────────────────────
// Resolves the audit's open question on scroll-dismiss timing: NoteEditorView
// was the only screen with any keyboard-dismiss handling before this task
// (`.scrollDismissesKeyboard(.interactively)` on its writing ScrollView) —
// that interactive-drag precedent becomes the app-wide default here rather
// than staying a NoteEditorView-only special case, and NoteEditorView itself
// is reconciled to call this same shared modifier instead of carrying its
// own copy.
//
// Composes two independent pieces so every text-input screen gets identical
// behavior:
//   1. `.scrollDismissesKeyboard(.interactively)` is an environment value —
//      applying it once near a screen's root also covers any List/ScrollView
//      further down that screen's hierarchy, no per-scroll-container repeats
//      needed.
//   2. A `simultaneousGesture` tap recognizer resigns first responder
//      app-wide, rather than requiring every screen to plumb its own
//      `@FocusState` out to a background tap target. `simultaneous` (not a
//      plain `.onTapGesture`) so this never blocks or steals a tap meant for
//      a button, list row, or other control underneath it — it only *also*
//      dismisses the keyboard alongside whatever that tap already does,
//      matching this task's "tapping on the page should dismiss it" ask
//      without breaking any existing tap gesture on touched screens (the "no
//      regressions to existing scroll, focus, or gesture behavior"
//      requirement).
// Task 20260904-notes-keyboard-dismiss-fix: NoteEditorView's title TextField/
// body RichTextEditorView and ReplyComposerSheet's reply-body
// RichTextEditorView each render as ordinary inline descendants inside the
// same ScrollView/VStack this modifier wraps at their screen root — unlike
// the Chat composer (ChatThreadView/AgentChatView, task
// 20260903-message-composer-keyboard-dismiss), which sits OUTSIDE this
// gesture's attached subtree entirely because it's added via
// `.safeAreaInset`, a structural sibling boundary Notes' two screens don't
// have. So plain SwiftUI `TapGesture` — which fires on any tap anywhere in
// the attached subtree, with no visibility into which UIKit view actually
// received the touch — can't be reordered around the same seam here; taps
// meant to reposition the cursor inside an already-focused title/body/reply
// editor were racing this gesture's keyboard-resign action and losing.
//
// Fixed at the source instead of per-screen: `UIGestureRecognizerRepresentable`
// (iOS 18+, safely available at this app's 18.0 deployment floor) lets a
// SwiftUI view wrap a real `UITapGestureRecognizer` and give it a genuine
// `UIGestureRecognizerDelegate`, which SwiftUI's own `TapGesture` has no
// equivalent for. The delegate's `shouldReceive touch:` hook inspects
// `UITouch.view` (and its ancestors) directly, so it can simply decline to
// recognize a tap that landed on — or inside — an active
// UITextField/UITextView, regardless of where that control sits in the
// SwiftUI view tree. This generalizes to both Notes screens'
// inline-descendant structure and leaves every other call site's behavior
// unchanged: scroll-to-dismiss is untouched (still a separate
// `.scrollDismissesKeyboard` call), tap-elsewhere-to-dismiss still fires for
// taps that don't land on a text-input control (the recognizer's
// `cancelsTouchesInView = false` plus `shouldRecognizeSimultaneouslyWith`
// returning true reproduce the old `.simultaneousGesture`'s "never blocks or
// steals a tap meant for a button/list row underneath it" guarantee), and
// Chat's two already-fixed screens keep working exactly as before — their
// composer's TextField is already outside this gesture's attached subtree
// via `.safeAreaInset`, so the text-input exclusion is simply never invoked
// for it there; it's inert, not a behavior change.
// Extracted as a plain, non-private function (rather than inline in the
// delegate below) so it's directly testable with a bare `UIView`/
// `UITextField`/`UITextView` object graph, with no need to spin up a live
// `UITouch` or gesture recognizer instance — see
// NotesKeyboardDismissFixRegressionTests.swift. A real touch inside a
// UITextView usually lands on one of its private internal subviews (e.g. its
// selection/content view), not the UITextView instance itself, which is why
// this walks the full ancestor chain rather than checking only `view` alone.
func isOrIsNestedInTextInputControl(_ view: UIView?) -> Bool {
    var candidate = view
    while let v = candidate {
        if v is UITextField || v is UITextView { return true }
        candidate = v.superview
    }
    return false
}

private struct KeyboardResignTapGesture: UIGestureRecognizerRepresentable {
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        /// Declines to recognize (a no-op) when the tap landed on, or
        /// inside, an active text-input control — leaving that control's
        /// own native tap-to-reposition-cursor handling as the only thing
        /// that fires.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            !isOrIsNestedInTextInputControl(touch.view)
        }

        /// Matches the prior `.simultaneousGesture` semantics: this never
        /// blocks or steals a tap meant for a button, list row, or other
        /// control underneath it.
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator()
    }

    func makeUIGestureRecognizer(context: Context) -> UITapGestureRecognizer {
        let recognizer = UITapGestureRecognizer()
        recognizer.delegate = context.coordinator
        recognizer.cancelsTouchesInView = false
        return recognizer
    }

    func handleUIGestureRecognizerAction(_ recognizer: UITapGestureRecognizer, context: Context) {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil, from: nil, for: nil
        )
    }
}

extension View {
    func dismissesKeyboardOnScrollAndTap() -> some View {
        self
            .scrollDismissesKeyboard(.interactively)
            .gesture(KeyboardResignTapGesture())
    }
}

// ── Reduce Motion (ios-guidelines #1, 20260904-frontend-arch-sweep) ──────
// Shared, house-style way to make an implicit `.animation(value:)` respect
// the system Reduce Motion setting, matching this project's existing
// "implement the convention once in Theme.swift, apply everywhere" pattern
// (see dismissesKeyboardOnScrollAndTap/TapOutsideDismissCatcher above).
// Skips the motion effect outright when Reduce Motion is on (passing `nil`)
// rather than merely shortening the curve, mirroring the one place this
// project already modeled this correctly (MessageAttachments.swift's
// `gifContent`, AttachmentContentView).
extension View {
    func motionAwareAnimation<V: Equatable>(_ animation: Animation?, value: V, reduceMotion: Bool) -> some View {
        self.animation(reduceMotion ? nil : animation, value: value)
    }
}

/// Reduce-Motion-aware counterpart to `withAnimation` for imperative call
/// sites (button actions, etc.) -- runs `body` under `animation` normally,
/// or with no animation at all when the caller's `accessibilityReduceMotion`
/// environment value is true.
@discardableResult
func withMotionAwareAnimation<Result>(
    _ animation: Animation?,
    reduceMotion: Bool,
    _ body: () throws -> Result
) rethrows -> Result {
    if reduceMotion {
        return try body()
    }
    return try withAnimation(animation, body)
}

// ── Unread badge transition (task 20260913-chat-unread-badges) ───────────
// Shared appear/disappear curve for both the Chat tab's unread numeral and
// each chat row's unread dot: scale+fade in on a fuller spring, scale+fade
// out on a snappier one ("exit faster than enter" -- the disappearance
// should feel responsive to the user's own action, opening the thread, not
// linger). This is a `.transition`, not an `.animation(value:)`, so it can't
// route through motionAwareAnimation/withMotionAwareAnimation above the way
// this project's other motion does -- same reduce-motion intent (an instant
// swap, no eased curve, under Reduce Motion), applied the way AnyTransition
// requires instead.
extension AnyTransition {
    static func unreadBadge(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .identity }
        return .asymmetric(
            insertion: .scale(scale: 0).combined(with: .opacity)
                .animation(.spring(response: 0.32, dampingFraction: 0.8)),
            removal: .scale(scale: 0).combined(with: .opacity)
                .animation(.spring(response: 0.22, dampingFraction: 0.8))
        )
    }
}

// ── Tap-outside-to-dismiss for custom ZStack-based overlays ──────────────
// Native `.sheet`/`.popover` already dismiss on background tap by system
// default and need no help here — this is only for this app's own custom-
// built floating overlays (a `ZStack` layer drawn over the rest of the
// screen, e.g. BibleReaderView's BibleNavDropdown). The audit found exactly
// one such overlay in the app today (BibleReaderView's book/chapter
// dropdown) — the Notes filter/sort control is a native `Menu` (already
// system-dismissed) and NoteEditorView's inline color-swatch row is laid out
// in-flow inside its own horizontal toolbar, not floated over other content,
// so neither needed this. Resolves the audit's overlay-nesting open
// question: no overlay in the app today opens a second overlay on top of
// itself, so this is single-level only — a future nested case can layer a
// second catcher+content pair the same way this one does, without needing a
// new mechanism.
//
// Placed as a plain sibling immediately BEFORE the popup/menu content in the
// same ZStack (call sites below), so it sits behind that content in z-order:
// the popup's own opaque/blurred background already makes it fully
// hit-testable across its frame, so taps land on the popup itself there,
// and only fall through to this catcher for the rest of the screen — no
// extra `.contentShape` bookkeeping needed on the popup content itself.
// ── iOS-26-only toolbar chrome suppression (task
// 20260902-ios-deployment-target-lower) ──────────────────────────────────
// `.sharedBackgroundVisibility(.hidden)` is itself an iOS-26-only API: it
// suppresses an iOS-26-exclusive OS behavior (the system auto-wrapping each
// toolbar item's content in its own Liquid Glass capsule chrome, which is
// what produced the doubled-outline bug this call was originally added to
// fix at 12 call sites across BibleReaderView, ChatRootView, NotesListView,
// EventSetupSheet, and AccountView). That auto-wrap behavior does not exist
// pre-iOS-26, so omitting the call there is a true no-op, not a visual
// compromise — confirmed by the prior investigation (task
// 20260902-ios-min-deployment-target) as the one genuine blocker to lowering
// `IPHONEOS_DEPLOYMENT_TARGET` below 26.
//
// One reusable `ToolbarContent` modifier here (this file's established
// topEdgeHighlight/widgetCard/scrollTopEdgeFeather pattern: one shared
// definition rather than N inline branches) replaces what would otherwise be
// 12 separate `if #available(iOS 26, *) { ... } else { ... }` copies at
// each call site. `@ToolbarContentBuilder` (rather than marking this whole
// function `@available(iOS 26, *)`) is required so the function itself
// stays callable from an 18.0-floor build, branching internally at runtime
// instead.
extension ToolbarContent {
    @ToolbarContentBuilder
    func suppressAutomaticGlassChrome() -> some ToolbarContent {
        if #available(iOS 26, *) {
            self.sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
    }
}

struct TapOutsideDismissCatcher: View {
    let onDismiss: () -> Void

    var body: some View {
        // Fully `Color.clear` is NOT hit-testable in SwiftUI — a
        // near-zero-but-nonzero opacity is the standard workaround to keep
        // this catcher invisible while still receiving taps.
        Color.black.opacity(0.0001)
            .ignoresSafeArea()
            .contentShape(Rectangle())
            .onTapGesture(perform: onDismiss)
            .accessibilityHidden(true)
    }
}
