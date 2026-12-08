// MockDataService+ThreadBadgeCounts.swift -- task 20261208-chat-thread-badge-spacing
// (testing step 6). Under UI-TESTING-THREAD-BADGE, the server aggregate
// thread_unread_count as fetch_group would return it: 1 for the group whose
// first thread is unread, 0 for the quiet group.

import Foundation

extension MockDataService {
    static func applyThreadBadgeCounts(_ contacts: inout [FSContact]) {
        for i in contacts.indices where contacts[i].type == .group {
            contacts[i].threadUnreadCount = contacts[i].id == "group-abc" ? 1 : 0
        }
    }
}
