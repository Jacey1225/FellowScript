// MockDataService+Paging.swift -- task 20261207-chat-pagination-cascade.
//
// UI-TESTING-PAGING (additive test-only launch argument): turns the
// chat_pagination_dm capability on and serves a 300-message DM history with
// Sarah in pages (newest 30 first, older pages of 30 behind a 1.2 s delay),
// so a simulator UI test can measure how many older pages one scroll to the
// top loads and where the reader ends up. Without the argument the
// pre-existing behaviour (legacy history, older pages throw) is unchanged.

import Foundation

extension MockDataService {
    static var isUITestingPaging: Bool {
        ProcessInfo.processInfo.arguments.contains("UI-TESTING-PAGING")
    }

    static let pagingTotal = 300

    /// Message n (0 = oldest). Sender switches every 3 messages so rows are
    /// separate groups, like a real conversation.
    static func pagingMessage(_ n: Int) -> FSMessage {
        let mine = (n / 3) % 2 == 0
        let minute = n % 60, hour = 8 + n / 60
        let ts = String(format: "2026-12-01T%02d:%02d:00Z", hour, minute)
        let filler = String(repeating: " and some more words", count: n % 4)
        return FSMessage(id: "pg-\(n)", text: "Paging message \(n)\(filler)", mine: mine,
                         sender: mine ? "" : "Sarah", timestamp: ts)
    }

    private static func pagingPage(before end: Int, limit: Int) -> FSMessagePage {
        let lo = max(0, end - limit)
        let msgs = (lo..<end).map(pagingMessage)
        let more = lo > 0
        let cursor = more ? FSMessageCursor(timestamp: msgs[0].timestamp, seq: nil, id: msgs[0].id) : nil
        return FSMessagePage(messages: msgs, hasMore: more, cursor: cursor)
    }

    func fetchMessageHistory(userId: String, contactId: String, isGroup: Bool, limit: Int?) async throws -> FSMessageHistory {
        if Self.isUITestingPaging, !isGroup, let limit {
            return .paged(Self.pagingPage(before: Self.pagingTotal, limit: limit))
        }
        return .legacy(isGroup
            ? try await fetchGroupMessages(userId: userId, groupId: contactId)
            : try await fetchFriendMessages(userId: userId, friendId: contactId))
    }

    func fetchOlderMessages(userId: String, contactId: String, isGroup: Bool, limit: Int, cursor: FSMessageCursor) async throws -> FSMessagePage {
        guard Self.isUITestingPaging, !isGroup,
              cursor.id.hasPrefix("pg-"), let end = Int(cursor.id.dropFirst(3)) else {
            throw AppError.networkError("Earlier messages unavailable.")
        }
        try await Task.sleep(nanoseconds: 1_200_000_000)
        return Self.pagingPage(before: end, limit: limit)
    }
}
