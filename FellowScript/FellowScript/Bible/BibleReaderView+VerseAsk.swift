// BibleReaderView+VerseAsk.swift -- task 20261112-verse-ask-ai (step 5).
// Glue between the reader and per-verse Ask AI, which is a sub-page of the
// verse action sheet (VerseAskPage.swift).

import SwiftUI

extension BibleReaderView {

    /// Entry is hidden (not disabled) unless the server flag is on and a user is
    /// signed in. Fail closed: capabilities default to all-off.
    var verseAskAvailable: Bool {
        appState.capabilities.askAiEnabled && appState.currentUser != nil
    }

    func makeVerseAskViewModel(verse: Int, text: String) -> VerseAskViewModel? {
        guard verseAskAvailable, let userId = appState.currentUser?.user_id else { return nil }
        let ctx = VerseAskContext(reference: "\(verseRefPrefix):\(verse)",
                                  translation: "WEB", text: text)
        var transport: VerseAskTransport = NetworkService.shared
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("UI-TESTING-VERSE-SHEET") {
            transport = UITestVerseAskTransport()
        }
        #endif
        return VerseAskViewModel(userId: userId, verseNumber: verse, context: ctx, transport: transport)
    }
}

#if DEBUG
/// Canned answer for UI tests and screenshots: no network.
private struct UITestVerseAskTransport: VerseAskTransport {
    func askVerse(userId: String, question: String, context: VerseAskContext) async throws -> String {
        try await Task.sleep(nanoseconds: 800_000_000)
        return "Moses is keeping his father-in-law\u{2019}s flock when God calls to him from a bush that burns without being consumed. The passage shows God taking the first step, meeting Moses in ordinary work, and asking for his attention before giving him a task.\n\nRead on to verses 4 to 6: God speaks only once Moses turns aside to look."
    }
}
#endif
