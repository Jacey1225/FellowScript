// Bible/VerseSheetPages.swift -- task 20261227-verse-action-sheet.
// The verse sheet's pages: the action grid, plus Friends' Highlights and Ask AI
// as sub-pages that swap the sheet's content (no second sheet or overlay).

import SwiftUI

enum VerseSheetPage: Equatable {
    case actions, friends, ask
}

/// Sub-page header: round Back (or Close) on the left, centered title, round
/// Close on the right when Back is shown.
struct VerseSheetPageHeader: View {
    let title: String
    let subtitle: String
    var onBack: (() -> Void)? = nil
    var closeLabel = "Close"
    let onClose: () -> Void

    var body: some View {
        HStack {
            if let onBack {
                circle("chevron.left", label: "Back to verse actions", action: onBack)
            } else {
                circle("xmark", label: closeLabel, action: onClose)
            }
            Spacer()
            VStack(spacing: 3) {
                Text(title).font(.custom("Geist-Bold", size: 20, relativeTo: .title3))
                    .foregroundColor(Theme.parchment)
                    .accessibilityAddTraits(.isHeader)
                Text(subtitle).font(.custom("Geist-SemiBold", size: 10, relativeTo: .body)).tracking(1.6)
                    .foregroundColor(Theme.textSecondary)
            }
            .multilineTextAlignment(.center)
            Spacer()
            if onBack != nil {
                circle("xmark", label: closeLabel, action: onClose)
            } else {
                Color.clear.frame(width: 44, height: 44)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 18).padding(.bottom, 12)
    }

    private func circle(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(Theme.goldLight)
                .frame(width: 44, height: 44)
                .background(Circle().fill(Theme.gold.opacity(0.12)))
                .overlay(Circle().stroke(Theme.borderGold, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// The presented sheet: picks the page and sizes itself to it.
struct VerseSheetHost: View {
    let reader: BibleReaderView
    let target: VerseTarget
    @Binding var page: VerseSheetPage
    /// The action grid was dragged to the large detent.
    @Binding var expanded: Bool
    @Binding var friendsDetent: PresentationDetent
    @EnvironmentObject private var appState: AppState

    private static let subPageHeight: CGFloat = 640

    /// The page actually shown: a flag turned off mid-session falls back.
    private var shown: VerseSheetPage {
        switch page {
        case .friends: return reader.friendsOn ? .friends : .actions
        case .ask:     return reader.verseAskAvailable && reader.verseAskVM != nil ? .ask : .actions
        case .actions: return .actions
        }
    }

    private var height: CGFloat { reader.verseSheetHeight }

    private var detents: Set<PresentationDetent> {
        switch shown {
        case .actions: return [.height(height), .large]
        // In the iPad form sheet a medium detent would halve the page.
        case .friends: return reader.embedded ? [.large] : [.medium, .large]
        case .ask:     return [.large]
        }
    }

    private var detent: Binding<PresentationDetent> {
        Binding(
            get: {
                switch shown {
                case .actions: return expanded ? .large : .height(height)
                case .friends: return reader.embedded ? .large : friendsDetent
                case .ask:     return .large
                }
            },
            set: { new in
                switch shown {
                case .actions: expanded = new == .large
                case .friends: friendsDetent = new
                case .ask:     break
                }
            })
    }

    var body: some View {
        content
            .frame(idealWidth: shown == .actions ? 420 : 500,
                   idealHeight: shown == .actions ? height : Self.subPageHeight)
            .presentationSizing(.fitted)
            .presentationDetents(detents, selection: detent)
            // Friends' cards outline and scroll the reader behind the sheet.
            .presentationBackgroundInteraction(shown == .friends ? .enabled(upThrough: .medium) : .automatic)
            .presentationDragIndicator(.visible)
            // The shared warm bloom the app's other sheets use, out to the
            // home-indicator area.
            .presentationBackground { Color.clear.warmBloomBackground() }
            .presentationCornerRadius(Theme.radiusXL)
            // The root prompt is underneath this sheet.
            .upgradePrompt(onSubscribe: { reader.verseSheet = nil })
            .preferredColorScheme(.dark)
            .onChange(of: page) { _, _ in AccessibilityNotification.ScreenChanged().post() }
    }

    @ViewBuilder private var content: some View {
        switch shown {
        case .actions:
            reader.verseActionSheet(target)
        case .friends:
            FriendHighlightsSheet(
                bibleVM: reader.readerVM, friends: reader.friends, detent: $friendsDetent,
                scrollToVerse: { reader.scrollToTopVerse = $0 },
                onBack: { reader.showVerseActions() },
                onClose: { reader.verseSheet = nil })
                .environmentObject(appState)
        case .ask:
            if let ask = reader.verseAskVM {
                VerseAskPage(vm: ask,
                             onBack: { reader.showVerseActions() },
                             onClose: { reader.verseSheet = nil })
            }
        }
    }
}
