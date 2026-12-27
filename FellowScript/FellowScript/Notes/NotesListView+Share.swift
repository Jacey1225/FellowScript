// NotesListView+Share.swift — task 20261011-ios-share-notes-highlights.
// Share action for highlight rows (long-press menu + VoiceOver custom actions).
// The payload comes only from SharePayloads (AppLinks.swift): reference + verse text +
// verse link. Notes are deliberately not shareable.

import SwiftUI

extension NotesListView {

    /// Removes a whole passage from the list (confirmed by the caller).
    func removePassage(_ run: HighlightRun) {
        let uid = appState.currentUser?.user_id ?? ""
        Task {
            do {
                try await appState.service.removeHighlightPassage(userId: uid, book: run.book, chapter: run.chapter,
                                                                  verseStart: run.start, verseEnd: run.end)
                vm.mirrorHighlights(run.keys, colors: [:], passages: [:])
                for key in run.keys {
                    bibleVM?.highlights[key] = nil
                    bibleVM?.passageIds[key] = nil
                    bibleVM?.reactions[key] = nil
                }
            } catch {
                vm.saveError = error.localizedDescription
            }
        }
    }

    /// Resolves the verse text (the row's own, else the bundled Bible) and opens the share sheet.
    func shareHighlight(book: String, chapter: Int, verse: Int, knownText: String?, verseEnd: Int? = nil) {
        Task {
            var text = (knownText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let end = max(verse, verseEnd ?? verse)
            if text.isEmpty, let bibleVM {
                var parts: [String] = []
                for v in verse...end {
                    guard let t = await bibleVM.verseTextLoadingIfNeeded(book: book, chapter: chapter, verse: v) else {
                        parts = []
                        break
                    }
                    parts.append(t)
                }
                text = parts.joined(separator: " ")
            }
            if let p = SharePayloads.verse(book: book, chapter: chapter, verse: verse, text: text, verseEnd: end) {
                sharePayload = p
            } else {
                shareNotice = "That verse couldn't be loaded. Try again in a moment."
            }
        }
    }
}
