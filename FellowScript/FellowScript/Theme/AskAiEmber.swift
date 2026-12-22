// AskAiEmber.swift -- Ask AI chat redesign (task 20261221-askai-chat-redesign),
// Ember look, iPhone half. Tokens come from build-spec-felix.md section 1; the
// app's own Theme names are reused where they exist (parchment, goldLight, gold,
// ink, borderGoldDim = border, borderGold = borderStrong). Only the values the
// spec adds live here, so Ask AI never hard-codes a colour in a view.
//
// Scripture text and references use Source Serif 4 (bundled, OFL). Playfair is
// not used inside Ask AI; Font.verseRef() stays for the Bible tab.

import SwiftUI
import UIKit

enum Ember {
    // Surfaces (opaque: no blur, no glass)
    static let card        = Color(hex: "#2A2016")
    static let card2       = Color(hex: "#33271A")
    static let panel       = Color(hex: "#241A10")
    static let strip       = Color(hex: "#1E1812")
    static let scrim       = Color(red: 8 / 255, green: 6 / 255, blue: 4 / 255).opacity(0.9)
    static let amber       = Color(hex: "#D4922A")
    static let amberLight  = Color(hex: "#F0AE40")
    static let border      = amber.opacity(0.18)
    static let borderStrong = amber.opacity(0.32)
    static let divider     = amber.opacity(0.12)

    // Text
    static let parchment   = Color(hex: "#F5EAD0")
    static let secondary   = Color(hex: "#C9BBA0")   // replaces the 55% / 28% opacity text
    static let ink         = Color(hex: "#1A100A")
    static let errorText   = Color(hex: "#F08A8A")
    static let errorRule   = Color(hex: "#E06060")
    static let destructive = Color(hex: "#B83A3A")

    /// Screen ground: radial 140% x 70% at 10% 0%, #4A3516 -> #2A1F12 (50%) -> #1A130D.
    static var ground: some View {
        ZStack {
            Color(hex: "#1A130D")
            RadialGradient(stops: [.init(color: Color(hex: "#4A3516"), location: 0),
                                   .init(color: Color(hex: "#2A1F12"), location: 0.5),
                                   .init(color: Color(hex: "#1A130D").opacity(0), location: 1)],
                           center: UnitPoint(x: 0.1, y: 0), startRadius: 0, endRadius: 520)
        }
        .ignoresSafeArea()
    }

    /// Gold primary-button gradient (135deg #E8A83A -> #C0831F).
    static let primaryGradient = LinearGradient(
        colors: [Color(hex: "#E8A83A"), Color(hex: "#C0831F")],
        startPoint: .topLeading, endPoint: .bottomTrailing)
}

// ── Scripture fonts (Source Serif 4) ─────────────────────────────────────────
enum ScriptureFont {
    static let regularName = "SourceSerif4-Regular"
    static let italicName  = "SourceSerif4-It"      // PostScript name from the file's name table

    /// True when the bundled font registered (checked by the unit tests and used
    /// to pick the .serif fallback, never Playfair).
    static func isAvailable(_ postScriptName: String) -> Bool {
        UIFont(name: postScriptName, size: 12) != nil
    }
}

extension Font {
    /// Scripture verse text. Falls back to the system serif if the font is missing.
    static func scripture(_ size: CGFloat) -> Font {
        ScriptureFont.isAvailable(ScriptureFont.regularName)
            ? .custom(ScriptureFont.regularName, size: size)
            : .system(size: size, design: .serif)
    }
    /// Scripture reference (italic).
    static func scriptureRef(_ size: CGFloat) -> Font {
        ScriptureFont.isAvailable(ScriptureFont.italicName)
            ? .custom(ScriptureFont.italicName, size: size)
            : .system(size: size, design: .serif).italic()
    }
}

// ── Gold four-point star (avatar mark) ───────────────────────────────────────
struct EmberStar: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let c = CGPoint(x: r.midX, y: r.midY)
        let rx = r.width / 2, ry = r.height / 2
        let k: CGFloat = 0.16          // inner pinch
        p.move(to: CGPoint(x: c.x, y: c.y - ry))
        p.addQuadCurve(to: CGPoint(x: c.x + rx, y: c.y), control: CGPoint(x: c.x + rx * k, y: c.y - ry * k))
        p.addQuadCurve(to: CGPoint(x: c.x, y: c.y + ry), control: CGPoint(x: c.x + rx * k, y: c.y + ry * k))
        p.addQuadCurve(to: CGPoint(x: c.x - rx, y: c.y), control: CGPoint(x: c.x - rx * k, y: c.y + ry * k))
        p.addQuadCurve(to: CGPoint(x: c.x, y: c.y - ry), control: CGPoint(x: c.x - rx * k, y: c.y - ry * k))
        p.closeSubpath()
        return p
    }
}

/// Star-in-ring avatar (replaces the brain and the letter "A").
struct AskAiAvatar: View {
    var size: CGFloat = 28
    var body: some View {
        ZStack {
            Circle().fill(Ember.amber.opacity(0.14))
            Circle().stroke(Ember.borderStrong, lineWidth: 1)
            EmberStar().fill(Ember.amberLight).frame(width: size * 0.5, height: size * 0.5)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

// ── Buttons ──────────────────────────────────────────────────────────────────
struct EmberPrimaryButtonStyle: ButtonStyle {
    var height: CGFloat = 44
    var fill = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.inter(16, weight: .semibold))
            .foregroundColor(Ember.ink)
            .padding(.horizontal, 22)
            .frame(maxWidth: fill ? .infinity : nil, minHeight: height)
            .background(Capsule().fill(Ember.primaryGradient))
            .opacity(configuration.isPressed ? 0.85 : 1)
    }
}

struct EmberSecondaryButtonStyle: ButtonStyle {
    var height: CGFloat = 44
    var fill = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.inter(16, weight: .semibold))
            .foregroundColor(Ember.parchment)
            .padding(.horizontal, 22)
            .frame(maxWidth: fill ? .infinity : nil, minHeight: height)
            .background(Capsule().fill(Ember.amber.opacity(configuration.isPressed ? 0.22 : 0.08)))
            .overlay(Capsule().stroke(Ember.borderStrong, lineWidth: 1))
    }
}

/// 44 pt ring button (fill .10, border strong, goldLight 20 pt icon).
struct EmberRingButton: View {
    let systemIcon: String
    var diameter: CGFloat = 44
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: systemIcon)
                .font(.system(size: 18, weight: .semibold))
                .foregroundColor(Ember.amberLight)
                .frame(width: diameter, height: diameter)
                .background(Circle().fill(Ember.amber.opacity(0.10)))
                .overlay(Circle().stroke(Ember.borderStrong, lineWidth: 1))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }
}

// ── Banner: one component for every notice ───────────────────────────────────
struct EmberBanner: View {
    enum Kind { case info, error }
    let text: String
    var kind: Kind = .info
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil
    var showsSpinner = false

    var body: some View {
        HStack(spacing: 12) {
            if showsSpinner { ProgressView().tint(Ember.amberLight).scaleEffect(0.8) }
            Text(text)
                .font(.inter(15))
                .foregroundColor(Ember.parchment)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .font(.inter(15, weight: .semibold))
                    .foregroundColor(kind == .error ? Ember.parchment : Ember.amberLight)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 52)
        .background(Ember.card)
        .overlay(alignment: .leading) {
            Rectangle().fill(kind == .error ? Ember.errorRule : Ember.amber).frame(width: 3)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .contain)
    }
}

// Lets a Sources list ask the thread's ScrollView to bring a row into view.
private struct AskAiScrollToKey: EnvironmentKey { static let defaultValue: (String) -> Void = { _ in } }
extension EnvironmentValues {
    var askAiScrollTo: (String) -> Void {
        get { self[AskAiScrollToKey.self] }
        set { self[AskAiScrollToKey.self] = newValue }
    }
}
