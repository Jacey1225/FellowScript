// Account/HighlightSharingViews.swift -- task 20261227-joined-highlights-fellowship.
// The "Share my highlights" row and the one-time prompt for existing accounts.

import SwiftUI

enum HighlightSharingCopy {
    static let title = "Share my highlights"
    static let onCaption = "Friends you've added can see the verses you highlight, their colors and reactions. Blocked users never can."
    static let offCaption = "Only you can see your highlights. Past and new highlights stay private."
}

struct HighlightSharingRow: View {
    @ObservedObject var model: HighlightSharingModel
    @EnvironmentObject private var appState: AppState

    private var userId: String { appState.currentUser?.user_id ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(
                get: { model.share == true },
                set: { v in Task { await model.set(v, service: appState.service, userId: userId) } }
            )) {
                Text(HighlightSharingCopy.title)
                    .font(.system(size: Theme.fontBody))
                    .foregroundColor(Theme.parchment)
            }
            .tint(Theme.gold)
            .disabled(model.share == nil || model.saving)
            .frame(minHeight: 44)
            .accessibilityIdentifier("shareHighlightsToggle")
            if model.loadFailed {
                Text("Couldn't load this setting.")
                    .font(.system(size: Theme.fontXS)).foregroundColor(Theme.error)
            } else if let share = model.share {
                Text(share ? HighlightSharingCopy.onCaption : HighlightSharingCopy.offCaption)
                    .font(.system(size: Theme.fontXS)).foregroundColor(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let err = model.saveError {
                Text(err).font(.system(size: Theme.fontXS)).foregroundColor(Theme.error)
            }
        }
        .task(id: userId) { await model.load(service: appState.service, userId: userId) }
    }
}

/// Shown once to an existing account (server `asked` = false). Both answers are
/// recorded; "Not now" appears only after a failed save and records nothing.
struct HighlightSharingPrompt: View {
    @ObservedObject var model: HighlightSharingModel
    let onClose: () -> Void
    @EnvironmentObject private var appState: AppState

    private func answer(_ share: Bool) {
        Task {
            if await model.set(share, service: appState.service, userId: appState.currentUser?.user_id ?? "") {
                onClose()
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.spacingMD) {
                Image(systemName: "person.2")
                    .font(.system(size: 36, weight: .light))
                    .foregroundColor(Theme.goldLight)
                    .accessibilityHidden(true)
                Text("Share your highlights with friends?")
                    .font(.custom("Geist-Bold", size: 22, relativeTo: .title2))
                    .foregroundColor(Theme.parchment)
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                Text("\(HighlightSharingCopy.onCaption)\n\nRight now your highlights are private. You can change this any time in Account, under Privacy & Safety.")
                    .font(.custom("Geist-Regular", size: 15, relativeTo: .body))
                    .foregroundColor(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if let err = model.saveError {
                    Text(err).font(.system(size: Theme.fontSM)).foregroundColor(Theme.error)
                }
                Button { answer(true) } label: {
                    Text("Share my highlights")
                        .font(.custom("Geist-SemiBold", size: 16, relativeTo: .body))
                        .foregroundColor(Color(hex: "#24170A"))
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .background(Capsule().fill(Theme.goldGradient))
                }
                .buttonStyle(.plain)
                Button { answer(false) } label: {
                    Text("Keep private")
                        .font(.custom("Geist-SemiBold", size: 16, relativeTo: .body))
                        .foregroundColor(Theme.goldLight)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .overlay(Capsule().stroke(Theme.borderGold, lineWidth: 1))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                if model.saveError != nil {
                    Button("Not now", action: onClose)
                        .font(.system(size: Theme.fontSM)).foregroundColor(Theme.textSecondary)
                        .frame(minHeight: 44)
                }
            }
            .disabled(model.saving)
            .padding(Theme.spacingLG)
            .frame(maxWidth: 480)
            .frame(maxWidth: .infinity)
        }
        .warmBloomBackground()
        .preferredColorScheme(.dark)
    }
}
