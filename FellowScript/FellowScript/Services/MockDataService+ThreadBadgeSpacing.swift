// MockDataService+ThreadBadgeSpacing.swift -- task 20261208-chat-thread-badge-spacing
// (testing step 6). Additive test-only launch arguments; without them the
// mock behaves exactly as before.
//
// UI-TESTING-LONG-GROUP: the mock group chat serves a history long enough to
// fill the screen, so the newest message sits right above the chip row (the
// 4-message default leaves it mid-screen, where the bottom gap is invisible).
// The newest message stays the default fixture's last one.
//
// UI-TESTING-THREAD-BADGE: adds a second group ("Sunday Prayer Circle") and
// gives the mock group's first thread an unread message from someone else, so
// the Groups list can show one group with unread threads and one without.
// The per-group server aggregate (thread_unread_count) is applied in
// MockDataService+ThreadBadgeCounts.swift.

import Foundation

extension MockDataService {
    static var isUITestingLongGroup: Bool {
        ProcessInfo.processInfo.arguments.contains("UI-TESTING-LONG-GROUP")
    }

    static var isUITestingThreadBadge: Bool {
        ProcessInfo.processInfo.arguments.contains("UI-TESTING-THREAD-BADGE")
    }

    static let threadBadgeQuietGroupId = "group-def"

    /// 24 older filler messages followed by the default fixture, oldest first.
    static var longGroupMessages: [FSMessage] {
        let filler = (0..<24).map { n -> FSMessage in
            let mine = (n / 2) % 2 == 0
            let ts = String(format: "2026-06-28T08:%02d:00", n * 2)
            let extra = String(repeating: " and a little more on that thought", count: n % 3)
            return FSMessage(id: "lg-\(n)", text: "Earlier study note \(n)\(extra)", mine: mine,
                             sender: mine ? "" : (n % 4 == 1 ? "Sarah" : "Marcus"), timestamp: ts)
        }
        return filler + mockMessages
    }

    /// Default contacts plus a second, quiet group; the aggregate is applied by
    /// `applyThreadBadgeCounts`.
    static func threadBadgeContacts(userId: String) -> ([FSContact], [String: FSGroup]) {
        var contacts = mockContacts
        contacts.append(FSContact(id: threadBadgeQuietGroupId, name: "Sunday Prayer Circle", type: .group,
                                  preview: "Praying for you all this week",
                                  toUsers: [userId, "friend-002"],
                                  memberNames: ["Marcus"],
                                  lastMessageSenderId: "friend-002"))
        applyThreadBadgeCounts(&contacts)
        let groups = [
            "group-abc": FSGroup(id: "group-abc", title: "Wednesday Night Study",
                                 users: [userId, "friend-001", "friend-002"], creatorId: userId),
            threadBadgeQuietGroupId: FSGroup(id: threadBadgeQuietGroupId, title: "Sunday Prayer Circle",
                                             users: [userId, "friend-002"], creatorId: "friend-002"),
        ]
        return (contacts, groups)
    }

    /// The mock group's first thread carries an unread message from someone else.
    static func threadBadgeRows(groupId: String, rows: [FSThreadSummary]) -> [FSThreadSummary] {
        guard groupId == "group-abc", var first = rows.first else { return rows }
        first.unreadCount = 1
        return [first] + rows.dropFirst()
    }
}
