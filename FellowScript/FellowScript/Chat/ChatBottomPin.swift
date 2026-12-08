// ChatBottomPin.swift
// Task 20261013-ios-chat-initial-scroll-bottom.
//
// Pure (SwiftUI-free) state machine behind a chat list's "stay on the newest
// message" behavior. It replaces the one-shot `proxy.scrollTo(lastId)` that
// ChatThreadView/AgentChatView used to fire once after load.
//
// Root cause that motivated it: a single scrollTo against a LazyVStack lands
// where the *estimated* row heights say the bottom is. Rows then realize at
// their real heights (images, shared verse/note cards, reactions, quotes),
// the content grows, and nothing re-pinned, so the list rested short of the
// bottom. The cache-first render, fresh-fetch swap and the older-page
// auto-load (which prepended and re-anchored to the top of the old first
// row) all raced that single scroll.
//
// Model:
//   * `pinned`   - the reader is on the newest message. Any content or
//                  container height change re-pins (non-animated) until the
//                  reader drags away.
//   * `released` - the reader scrolled away on purpose. Never re-pinned by
//                  size changes; reattaches only when they come back to the
//                  bottom (by hand, jump-to-latest, or a new-message scroll).
//   * Older-page loading is gated until the bottom is established (or the
//     reader has taken over by scrolling).

import CoreGraphics

/// Snapshot of the scroll view's geometry that the pin cares about.
struct ChatScrollMetrics: Equatable {
    var contentHeight: CGFloat = 0
    var containerHeight: CGFloat = 0
    /// Points between the viewport bottom and the content bottom (>= 0 when
    /// content extends below the viewport).
    var distanceFromBottom: CGFloat = 0
    /// Points between the content top (incl. top inset) and the viewport top.
    /// Task 20261207-chat-pagination-cascade: drives the older-page trigger.
    var distanceFromTop: CGFloat = 0
}

struct ChatBottomPin: Equatable {
    enum Phase: Equatable { case pinned, released }
    enum Action: Equatable { case none, repin }

    /// Past this distance a user-driven scroll releases the pin.
    static let releaseDistance: CGFloat = 80
    /// Within this distance the reader counts as back at the bottom.
    static let reattachDistance: CGFloat = 24
    /// Distance below which a pinned list is considered exactly at the bottom.
    static let settledTolerance: CGFloat = 2

    private(set) var phase: Phase = .pinned
    /// The initial load (cache + fresh fetch) has finished.
    private(set) var loadFinished = false
    /// The bottom position has been reached and held once after (re)load.
    private(set) var bottomEstablished = false

    /// Older pages may auto-load only after the bottom is established, or once
    /// the reader has taken over by scrolling away themselves.
    var allowsOlderPageLoad: Bool {
        loadFinished && (bottomEstablished || phase == .released)
    }

    var isPinned: Bool { phase == .pinned }

    /// Task 20261206-chat-scrollback-jumps. Whether a newly appended tail
    /// message should scroll the list to the bottom. The reader's own message
    /// always follows; anyone else's follows only while the reader is on the
    /// newest message (pinned). A reader who scrolled back (released) must not
    /// be pulled away from the history they are reading by an incoming or
    /// refreshed-in message.
    func shouldFollowNewTail(tailIsMine: Bool) -> Bool {
        tailIsMine || phase == .pinned
    }

    mutating func loadDidFinish() {
        loadFinished = true
    }

    /// The whole list was swapped (thread enter/exit): pin again and require
    /// the bottom to be re-established before older pages may load.
    mutating func beginReposition() {
        phase = .pinned
        bottomEstablished = false
    }

    /// Called once the view has verified the list rests at the bottom with a
    /// stable content height.
    mutating func markBottomEstablished() {
        guard loadFinished, phase == .pinned else { return }
        bottomEstablished = true
    }

    /// Feeds one geometry change. `userDriven` is true while the reader's
    /// finger is tracking/dragging/decelerating the scroll view.
    mutating func scrollGeometryChanged(old: ChatScrollMetrics,
                                        new: ChatScrollMetrics,
                                        userDriven: Bool) -> Action {
        if userDriven {
            switch phase {
            case .pinned where new.distanceFromBottom > Self.releaseDistance:
                phase = .released
            case .released where new.distanceFromBottom <= Self.reattachDistance:
                phase = .pinned
                bottomEstablished = bottomEstablished || loadFinished
            default:
                break
            }
            return .none
        }

        switch phase {
        case .released:
            // Arrived back at the bottom by a programmatic scroll
            // (jump-to-latest, new-message scroll).
            if new.distanceFromBottom <= Self.reattachDistance {
                phase = .pinned
                bottomEstablished = bottomEstablished || loadFinished
            }
            return .none
        case .pinned:
            let sizeChanged = old.contentHeight != new.contentHeight
                || old.containerHeight != new.containerHeight
            return sizeChanged && new.distanceFromBottom > Self.settledTolerance ? .repin : .none
        }
    }
}

// MARK: - Older-page trigger (task 20261207-chat-pagination-cascade)
//
// Root cause it fixes: prepending an older page inserts rows BELOW the
// "Earlier messages" header without moving the scroll offset, so the header
// stays on screen and SwiftUI never reports it hidden. The scroll-geometry
// action then saw `olderHeaderVisible == true` with `isLoadingOlder` already
// false and requested again, capturing the new very-first message as the
// anchor; each merge re-anchored to the top of the page just loaded, so the
// loads chained until `hasMore` was false and the reader ended at the start of
// the conversation.
//
// A second defect fed it: the header lives in a LazyVStack, and once it is
// scrolled far away its view is evicted without ever reporting "hidden", so a
// visibility callback can leave the flag stale-true (measured in the
// simulator: an older page loaded on open with the reader at the bottom).
// The trigger is therefore fed from scroll geometry (`atTop(_:)`), which
// cannot go stale.
//
// Model: one request per arrival at the top. A request disarms the trigger;
// it re-arms only when the reader is out of the top zone (they, or the
// post-merge re-anchor, moved away from the top), or when the content still
// fits the viewport (nothing to scroll, so auto-fill is the only way up).

struct OlderPageTrigger: Equatable {
    /// Distance from the content top within which the older-history header
    /// (first row, ~32 pt plus padding) counts as on screen.
    static let topZone: CGFloat = 48

    static func atTop(_ m: ChatScrollMetrics) -> Bool { m.distanceFromTop <= topZone }

    private(set) var armed = true
    /// Last viewport visibility SwiftUI reported for the older-history header.
    private(set) var headerVisible = false

    mutating func headerVisibilityChanged(_ visible: Bool) {
        headerVisible = visible
        if !visible { armed = true }
    }

    /// Whether an older page should be requested now. `canLoad` covers the
    /// pin gate, paging, more history, nothing in flight and no failure.
    /// `contentFits` is true when the content does not fill the viewport.
    /// Returns true at most once per arrival at the top (disarms).
    mutating func shouldRequest(canLoad: Bool, contentFits: Bool) -> Bool {
        guard canLoad, headerVisible else { return false }
        if contentFits { armed = true }
        guard armed else { return false }
        armed = false
        return true
    }

    /// An explicit Retry tap: always sends, and leaves the trigger disarmed.
    mutating func retryTapped() { armed = false }

    /// The whole list was swapped (thread enter/exit): start armed.
    mutating func rearm() { armed = true }
}

/// Ids of the chat rows currently on screen. A class so the per-row visibility
/// callbacks update it without invalidating the view (read only when an older
/// page merges).
final class VisibleRowTracker {
    private(set) var ids: Set<String> = []
    func set(_ id: String, visible: Bool) {
        if visible { ids.insert(id) } else { ids.remove(id) }
    }
    func retain(_ live: Set<String>) { ids.formIntersection(live) }
}
