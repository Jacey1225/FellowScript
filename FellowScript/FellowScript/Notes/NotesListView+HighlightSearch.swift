// Notes/NotesListView+HighlightSearch.swift — Highlights-tab search UI
// (task 20260909-highlight-search). Search-only: with an empty query the
// normal highlightsTab is shown untouched.

import SwiftUI

extension NotesListView {
    var highlightSearchField: some View {
        NotesSearchField(text: $hsm.searchText, isSearching: hsm.isSearching,
                         placeholder: friendPanelMode ? "Search highlights" : "Search notes")
    }

    /// iPad Highlights panel with the friends tabs (design D2).
    var friendPanelMode: Bool {
        embedded && fixedTab == .highlights && bibleVM != nil && appState.capabilities.friendHighlightsEnabled
    }

    @ViewBuilder
    var highlightsTabContent: some View {
        if hsm.isActive {
            highlightSearchResults
        } else if friendPanelMode, !showAllMyHighlights, let bibleVM {
            FriendHighlightsPanel(bibleVM: bibleVM, friends: bibleVM.friendHighlights,
                                  onShowAllMine: { showAllMyHighlights = true })
                .padding(.top, 8)
        } else if friendPanelMode {
            VStack(spacing: 0) {
                HStack {
                    Button { showAllMyHighlights = false } label: {
                        Label("All my highlights", systemImage: "chevron.left")
                            .font(.inter(Theme.fontSM, weight: .semibold))
                            .foregroundColor(Theme.goldLight)
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Back to chapter highlights")
                    Spacer()
                }
                .padding(.horizontal, 14)
                highlightsTab
            }
        } else {
            highlightsTab
        }
    }

    @ViewBuilder
    var highlightSearchResults: some View {
        if let msg = hsm.errorMessage {
            VStack(spacing: Theme.spacingMD) {
                Spacer()
                Text(msg)
                    .font(.system(size: Theme.fontSM))
                    .foregroundColor(Theme.error)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, Theme.spacingXL)
                Button("Try again") { hsm.retry() }
                    .font(.system(size: Theme.fontSM))
                    .foregroundColor(Theme.gold)
                Spacer()
            }
        } else if hsm.results.isEmpty {
            VStack(spacing: Theme.spacingMD) {
                Spacer()
                if hsm.isSearching {
                    ProgressView().tint(Theme.gold)
                } else {
                    Text("No highlights found for \u{201C}\(hsm.trimmedQuery)\u{201D}")
                        .font(.system(size: Theme.fontBody, weight: .heavy))
                        .foregroundColor(Theme.textSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, Theme.spacingXL)
                    Text("Try a book, a chapter like John 3, a verse like John 3:16, or a friend\u{2019}s username.")
                        .font(.system(size: Theme.fontSM))
                        .foregroundColor(Theme.textMuted)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, Theme.spacingXL)
                }
                Spacer()
            }
        } else {
            List(hsm.results) { r in
                HighlightSearchRow(result: r)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard r.chapter > 0, r.verse > 0 else { return }
                        appState.pendingBibleNav = BibleNavTarget(book: r.book, chapter: r.chapter, verse: r.verse)
                    }
                    .onAppear { hsm.loadMoreIfNeeded(current: r) }
                    .contextMenu {
                        if r.chapter > 0, r.verse > 0 {
                            Button("Share", systemImage: "square.and.arrow.up") {
                                shareHighlight(book: r.book, chapter: r.chapter, verse: r.verse,
                                               knownText: r.verse_text, verseEnd: r.endVerse)
                            }
                            .accessibilityLabel("Share \(r.reference)")
                        }
                    }
                    .accessibilityLabel("Highlight in \(r.book) chapter \(r.chapter) \(r.endVerse > r.verse ? "verses \(r.verse) to \(r.endVerse)" : "verse \(r.verse)")\(r.is_self ? "" : " by \(r.owner_username ?? "a friend")"). Tap to open in the Bible.")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityActions {
                        if r.chapter > 0, r.verse > 0 {
                            Button("Share \(r.reference)") {
                                shareHighlight(book: r.book, chapter: r.chapter, verse: r.verse,
                                               knownText: r.verse_text, verseEnd: r.endVerse)
                            }
                        }
                    }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .contentMargins(.top, Theme.spacingSM, for: .scrollContent)
            .contentMargins(.bottom, 100, for: .scrollContent)
            .scrollTopEdgeFeather()
            .padding(.top, Theme.spacingLG)
        }
    }
}

struct HighlightSearchRow: View {
    let result: FSHighlightSearchResult

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: Theme.spacingMD) {
                if result.color.uppercased() != VerseReactionEmoji.neutralColor || result.allEmoji.isEmpty {
                    Circle()
                        .fill(Color(hex: result.color))
                        .frame(width: 10, height: 10)
                        .shadow(color: .black.opacity(0.30), radius: 2)
                        .accessibilityHidden(true)
                }
                if !result.allEmoji.isEmpty {
                    Text(result.allEmoji.prefix(3).joined()
                         + (result.allEmoji.count > 3 ? " +\(result.allEmoji.count - 3)" : ""))
                        .font(.system(.body))
                        .accessibilityHidden(true)
                }
                Text(result.reference)
                    .font(.verseRef(Theme.fontBody))
                    .foregroundColor(Theme.gold)
                Spacer()
                if !result.is_self, let name = result.owner_username {
                    Text(name)
                        .font(.system(size: Theme.fontXXS))
                        .foregroundColor(Theme.gold.opacity(0.65))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Theme.gold.opacity(0.10))
                        .clipShape(Capsule())
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.gold.opacity(0.40))
                    .accessibilityHidden(true)
            }
            if let text = result.verse_text, !text.isEmpty {
                Text(text)
                    .font(.system(size: Theme.fontSM))
                    .foregroundColor(Theme.textSecondary)
                    .lineLimit(3)
            }
        }
        .padding(.vertical, Theme.spacingXS)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(reactionLabel)
    }

    /// Only set when a reaction is present; plain rows keep their default combined label.
    private var reactionLabel: String {
        let ref = result.endVerse > result.verse
            ? "\(result.book) \(result.chapter), verses \(result.verse) to \(result.endVerse)"
            : "\(result.book) \(result.chapter):\(result.verse)"
        var parts = [ref]
        if !result.is_self, let name = result.owner_username { parts.append(name) }
        for emoji in result.allEmoji {
            parts.append("reacted with \(VerseReactionEmoji.name(for: emoji))")
        }
        if let text = result.verse_text, !text.isEmpty { parts.append(text) }
        return parts.joined(separator: ", ")
    }
}
