// Bible/VerseSelectionViews.swift -- task 20261227-joined-highlights-fellowship.
// Verse selection bar, the range outline and the friends' count badge.

import SwiftUI

/// Outline around a run of rows: each row draws its own edges, so the top is only
/// on the first row and the bottom only on the last.
struct RunOutline: Shape {
    let top: Bool
    let bottom: Bool
    var radius: CGFloat = 12

    func path(in rect: CGRect) -> Path {
        let r = min(radius, rect.height / 2)
        let box = rect.insetBy(dx: 0.75, dy: 0)
        let minY = top ? box.minY + 0.75 : box.minY
        let maxY = bottom ? box.maxY - 0.75 : box.maxY
        var p = Path()
        // Left side, top corners and right side.
        p.move(to: CGPoint(x: box.minX, y: maxY - (bottom ? r : 0)))
        p.addLine(to: CGPoint(x: box.minX, y: minY + (top ? r : 0)))
        if top {
            p.addQuadCurve(to: CGPoint(x: box.minX + r, y: minY), control: CGPoint(x: box.minX, y: minY))
            p.addLine(to: CGPoint(x: box.maxX - r, y: minY))
            p.addQuadCurve(to: CGPoint(x: box.maxX, y: minY + r), control: CGPoint(x: box.maxX, y: minY))
        } else {
            p.move(to: CGPoint(x: box.maxX, y: minY))
        }
        p.addLine(to: CGPoint(x: box.maxX, y: maxY - (bottom ? r : 0)))
        if bottom {
            p.addQuadCurve(to: CGPoint(x: box.maxX - r, y: maxY), control: CGPoint(x: box.maxX, y: maxY))
            p.addLine(to: CGPoint(x: box.minX + r, y: maxY))
            p.addQuadCurve(to: CGPoint(x: box.minX, y: maxY - r), control: CGPoint(x: box.minX, y: maxY))
        }
        return p
    }
}

struct FriendCountBadge: View {
    let count: Int
    let verse: Int
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false

    var body: some View {
        Button(action: action) {
            Text(count > 99 ? "99+" : "\(count)")
                .font(.inter(11, weight: .bold))
                .foregroundColor(Theme.goldLight)
                .padding(.horizontal, 5)
                .frame(minWidth: 20, minHeight: 20)
                .background(Capsule().fill(Theme.gold.opacity(0.16)))
                .overlay(Capsule().stroke(Theme.gold.opacity(0.5), lineWidth: 1))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(shown || reduceMotion ? 1 : 0)
        .onAppear { withAnimation(.easeOut(duration: 0.2)) { shown = true } }
        .accessibilityLabel("\(count) friend\(count == 1 ? "" : "s") highlighted verse \(verse). Opens highlights.")
        .accessibilityIdentifier("friendCount-\(verse)")
    }
}

struct VerseSelectionBar: View {
    let reference: String
    let count: Int
    let showHint: Bool
    /// The color the whole selection already has, if one.
    let currentColor: String?
    let canRemove: Bool
    var onCancel: () -> Void
    var onColor: (String) -> Void
    var onRemove: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            OnboardingInlineCoach(place: .selection)
            ZStack {
                VStack(spacing: 2) {
                    Text(reference)
                        .font(.custom("Geist-Bold", size: 17, relativeTo: .headline))
                        .foregroundColor(Theme.parchment)
                    Text("\(count) verse\(count == 1 ? "" : "s")")
                        .font(.custom("Geist-Regular", size: 12, relativeTo: .caption))
                        .foregroundColor(Theme.textSecondary)
                    if showHint {
                        Text("Tap another verse to extend.")
                            .font(.custom("Geist-Regular", size: 12, relativeTo: .caption))
                            .foregroundColor(Theme.goldLight)
                    }
                }
                HStack {
                    Button("Cancel", action: onCancel)
                        .font(.custom("Geist-SemiBold", size: 14, relativeTo: .body))
                        .foregroundColor(Theme.goldLight)
                        .frame(minWidth: 44, minHeight: 44)
                    Spacer()
                }
            }
            HStack(spacing: 8) {
                ForEach(Theme.highlightHex, id: \.self) { hex in
                    Button { onColor(hex) } label: {
                        ZStack {
                            Circle().fill(Color(hex: hex)).frame(width: 30, height: 30)
                            if currentColor == hex {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 14, weight: .heavy))
                                    .foregroundColor(Theme.ink)
                            }
                        }
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(HighlightColor.name(hex))
                    .accessibilityAddTraits(currentColor == hex ? .isSelected : [])
                }
            }
            if canRemove {
                Button("Remove highlight", action: onRemove)
                    .font(.custom("Geist-SemiBold", size: 14, relativeTo: .body))
                    .foregroundColor(Theme.error)
                    .frame(minHeight: 44)
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(
            UnevenRoundedRectangle(topLeadingRadius: Theme.radiusXL, topTrailingRadius: Theme.radiusXL)
                .fill(Theme.bgPage)
                .overlay(UnevenRoundedRectangle(topLeadingRadius: Theme.radiusXL, topTrailingRadius: Theme.radiusXL)
                    .stroke(Theme.borderGoldDim, lineWidth: 1))
                .ignoresSafeArea(edges: .bottom)
        )
        .accessibilityElement(children: .contain)
    }
}
