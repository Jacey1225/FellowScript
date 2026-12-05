// MessageGroupRow.swift
// Ported from the standalone ChatSchedule prototype
// (Sources/ChatSchedule/Components/MessageGroupRow.swift), re-expressed on
// Theme.swift tokens. The prototype's `MessageGroupRow` rendered a mock
// `MessageGroup` model (Models/ChatModels.swift) that was never ported —
// `MessageDisplayGroup` below is a presentation-only grouping of the real
// `FSMessage` array (same pattern as Dashboard/DashboardComponents.swift's
// `GroupSummary`/`QuickAction`: a view-model struct, not a domain model).
// No new persisted/network data — purely a client-side grouping of messages
// that are already loaded by ChatThreadViewModel.
//
// VISUAL: Ember Glass restyle (task 20260827-ember-glass-chat-rewrite, design
// gate §1/§5/§10/§13) — bubbles snap to Theme.radiusLG (rounder), sent/
// received fill opacity is turned up for stronger differentiation, bubbles
// share the top-edge-hairline elevation language (no shadow), and real
// day-boundary detection (Added item 5) is added below via
// `ChatThreadRow`/`DayDividerRow` so ChatThreadView can interleave labeled
// day dividers between MessageDisplayGroups — not merely a cosmetic divider
// restyle.
//
// DEPENDENCY: Theme.swift, Models.swift (FSMessage)

import SwiftUI

/// One Slack-style grouped row in the thread: avatar + sender name/time
/// meta, then one or more stacked message bubbles from the same sender.
/// Mirrors chat.html's `.group`/`.group.out`.
struct MessageDisplayGroup: Identifiable {
    let id:            String   // first message's id — stable across re-renders
    let senderInitial: String
    let senderName:    String
    let timeLabel:     String
    let isOutgoing:    Bool
    // Parsed send time of the group's first message, used purely for
    // day-boundary detection (§13) — not displayed directly (timeLabel is
    // the user-facing short time string already shown next to the name).
    let date:          Date?
    let messages:      [FSMessage]
    // Task 20260905-profile-photo: FSMessage carries no sender id/photo of
    // its own (`sender` is a plain display-name string) -- ChatThreadView
    // resolves this from data it already has (the outgoing case uses `me`;
    // a DM's incoming case uses the contact's own already-fetched photo; a
    // group's incoming case uses ChatThreadViewModel's per-member
    // GET /user/{id} resolution, keyed by username) and threads it in here.
    // nil falls back to the existing initial-circle treatment in `avatar`
    // below, exactly like every other surface's fallback.
    var senderPhotoURL: String? = nil
    // Task 20261012-message-pins: a server-generated system line ("X pinned a
    // message"). Always a group of its own so it never merges with bubbles.
    var isSystem: Bool = false
}

extension MessageDisplayGroup {
    /// Groups consecutive messages from the same sender (same `mine` value
    /// and, for received messages, the same `sender` id) into display groups,
    /// preserving order. Pure transformation of already-loaded real data —
    /// no fabrication.
    /// `photoByUsername` (task 20260905-profile-photo): a username → photo
    /// URL lookup for every *received* message's sender (a DM's single
    /// contact, or a group's other members) -- defaulted empty so every
    /// pre-existing call site/preview/test that doesn't supply one keeps
    /// compiling and rendering the initials-only avatar exactly as before.
    static func grouped(from messages: [FSMessage], me: FSUser?, photoByUsername: [String: String] = [:]) -> [MessageDisplayGroup] {
        var groups: [MessageDisplayGroup] = []
        for message in messages {
            if let lastIndex = groups.indices.last,
               !groups[lastIndex].isSystem, message.systemKind == nil,
               groups[lastIndex].isOutgoing == message.mine,
               (message.mine || groups[lastIndex].messages.last?.sender == message.sender) {
                groups[lastIndex] = MessageDisplayGroup(
                    id:            groups[lastIndex].id,
                    senderInitial: groups[lastIndex].senderInitial,
                    senderName:    groups[lastIndex].senderName,
                    timeLabel:     groups[lastIndex].timeLabel,
                    isOutgoing:    groups[lastIndex].isOutgoing,
                    date:          groups[lastIndex].date,
                    messages:      groups[lastIndex].messages + [message],
                    senderPhotoURL: groups[lastIndex].senderPhotoURL
                )
            } else {
                let name = message.mine ? "You" : (message.sender.isEmpty ? "Them" : message.sender)
                groups.append(MessageDisplayGroup(
                    id:            message.id,
                    senderInitial: message.mine ? (me?.initials ?? "Y") : String(name.prefix(1)).uppercased(),
                    senderName:    name,
                    timeLabel:     message.formattedTime,
                    isOutgoing:    message.mine,
                    date:          parseTimestamp(message.timestamp),
                    messages:      [message],
                    senderPhotoURL: message.mine ? me?.profile_photo_url : photoByUsername[name],
                    isSystem:      message.systemKind != nil
                ))
            }
        }
        return groups
    }

    /// Parses `FSMessage.timestamp` (ISO8601) into a `Date`, tolerating both
    /// forms actually produced app-wide: the server's fractional-seconds
    /// format and the client's own `sendMessage` stamp (no fractional
    /// seconds). `FSMessage.formattedTime` only handles the fractional form,
    /// which would silently drop the client's own just-sent messages from
    /// day-boundary detection — this tries both rather than assuming one.
    static func parseTimestamp(_ iso: String) -> Date? {
        guard !iso.isEmpty else { return nil }
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: iso) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: iso)
    }

    /// Day-divider label contract (design gate §13): "Today"/"Yesterday" for
    /// the two nearest days, else a short date ("Aug 25") — not all-caps,
    /// matching `render-2-conversation-thread.png` literally.
    static func dayLabel(for date: Date, calendar: Calendar = .current) -> String {
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d"
        return formatter.string(from: date)
    }
}

// ── Thread row kind (message group vs. day divider) ────────────────────────
/// `ChatThreadView`'s message list interleaves two distinct row kinds — a
/// grouped set of bubbles, or a labeled day-boundary divider — in one
/// ordered list so a single `ForEach` can render both (design gate §13).
enum ChatThreadRow: Identifiable {
    case group(MessageDisplayGroup)
    case dayDivider(id: String, label: String)

    var id: String {
        switch self {
        case .group(let group):        return group.id
        case .dayDivider(let id, _):   return id
        }
    }
}

extension Array where Element == MessageDisplayGroup {
    /// Interleaves a labeled day-divider row before the first group of each
    /// new calendar day (real `Calendar.isDate(_:inSameDayAs:)` detection —
    /// not a cosmetic restyle of the existing plain sender-group hairline,
    /// which stays as-is for consecutive groups within the same day).
    func withDayDividers(calendar: Calendar = .current) -> [ChatThreadRow] {
        var rows: [ChatThreadRow] = []
        var lastDay: Date? = nil
        for group in self {
            if let date = group.date {
                if lastDay == nil || !calendar.isDate(date, inSameDayAs: lastDay!) {
                    rows.append(.dayDivider(id: "day-\(group.id)",
                                             label: MessageDisplayGroup.dayLabel(for: date, calendar: calendar)))
                    lastDay = date
                }
            }
            rows.append(.group(group))
        }
        return rows
    }
}

/// Centered label flanked by hairlines, mirroring
/// `render-2-conversation-thread.png` (design gate §13): normal case (not
/// the uppercase-tracked `SectionEyebrow` style used elsewhere), distinct
/// from — and rendered alongside — the existing plain unlabeled hairline
/// between same-day sender groups.
struct DayDividerRow: View {
    let label: String

    var body: some View {
        HStack(spacing: Theme.spacingSM) {
            Rectangle().fill(Theme.borderGoldFaint).frame(height: 1)
            Text(label)
                .font(.inter(Theme.fontXS))
                .foregroundColor(Theme.textSecondary)
                .fixedSize()
            Rectangle().fill(Theme.borderGoldFaint).frame(height: 1)
        }
        .padding(.horizontal, Theme.spacingMD)
        .padding(.vertical, Theme.spacingXS)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }
}

struct MessageGroupRow: View {
    let group: MessageDisplayGroup
    // Task 20260904-messaging-attachments: keyed by FSMessage.id — see
    // MessageAttachments.swift's LocalAttachmentPreview doc comment. Empty
    // for every screen except this one's own thread, so every other
    // (nonexistent) caller of MessageGroupRow is unaffected; there is none
    // today besides ChatThreadView.
    var localAttachmentPreviews: [String: LocalAttachmentPreview] = [:]
    // Task 20260910-chat-message-disappear-reentry: ids (FSMessage.id) whose
    // send the backend explicitly rejected/failed to save — see
    // ChatThreadViewModel.failedMessageIds. Defaulted empty/nil so this stays
    // source-compatible with any pre-existing call site.
    var failedMessageIds: Set<String> = []
    // Task 20261204-voice-design-f: ids still waiting for the server, so the
    // orb can say "Sending". Defaulted empty.
    var pendingMessageIds: Set<String> = []
    var onRetry: ((String) -> Void)? = nil
    // Task 20261001-message-threads: long-press menu + VoiceOver custom
    // actions for one message. nil / an empty result adds nothing, so every
    // other caller and a flags-off chat behave exactly as before.
    var actionsFor: ((FSMessage) -> [MessageRowAction])? = nil
    // Task 20261010-chat-reactions: nil (flag off, thread open, unsettled
    // message) hides the reaction row and chips entirely.
    var reactionsFor: ((FSMessage) -> MessageReactionConfig?)? = nil
    // Task 20261010-announcement-location-chat-replies: returns the Reply action
    // for a message that can be replied to (nil = swipe disabled), the viewer's
    // user id (so a quote of their own message reads "You"), and a tap handler
    // for the quoted label (a no-op in the caller when the original isn't loaded).
    var replyFor: ((FSMessage) -> (() -> Void)?)? = nil
    var currentUserId: String? = nil
    var onJumpToReply: ((String) -> Void)? = nil
    // Task 20261012-message-pins: message briefly highlighted after a jump
    // from the Pinned list (nil = none).
    var highlightedMessageId: String? = nil
    // Task 20261030-profile-everywhere: ids the sender avatar/name need to open a
    // profile (see ChatProfileHookins.swift). Default = nothing tappable.
    var profileLookup: ChatProfileLookup = .none
    /// Chat tour: the viewer's last message, spotlighted by the "press and hold" step.
    @Environment(\.chatTourAnchorMessageId) private var tourAnchorMessageId

    /// Scroll anchor id for one message. Prefixed so it can never collide with
    /// a MessageDisplayGroup row id (a group's id IS its first message's id).
    static func anchorId(for messageId: String) -> String { "msg-anchor:\(messageId)" }

    var body: some View {
        if group.isSystem, let line = group.messages.first {
            if line.systemKind == "announcement", let card = line.announcement {
                AnnouncementTimelineRow(message: line, card: card, posterName: line.mine ? "You" : group.senderName)
            } else {
                systemLine(line)
            }
        } else {
            groupBody
        }
    }

    /// Task 20261012-message-pins: centered, muted, non-interactive line. The
    /// text is built here ("NAME pinned a message") from the sender, never from
    /// server text, so a line can only ever read as a pin notice.
    @ViewBuilder
    private func systemLine(_ message: FSMessage) -> some View {
        let text = Self.systemLineText(for: message, senderName: group.senderName)
        HStack(spacing: 6) {
            if let icon = Self.systemLineIcon(for: message.systemKind) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
            }
            Text(text)
                .font(.inter(Theme.fontXXS))
                .multilineTextAlignment(.center)
        }
        .foregroundColor(Theme.textSecondary)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, Theme.spacingMD)
        .padding(.vertical, Theme.spacingXS)
        .id(Self.anchorId(for: message.id))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }

    /// "You pinned a message" for the viewer's own line, else "NAME pinned a
    /// message". Unknown kinds fall back to the sender plus the server text.
    static func systemLineText(for message: FSMessage, senderName: String) -> String {
        let who = message.mine ? "You" : (senderName.isEmpty ? "Someone" : senderName)
        if message.systemKind == "pin" { return "\(who) pinned a message" }
        // Text is built client-side (never from server text), as for pins.
        if message.systemKind == "member_joined" { return "\(who) joined the group" }
        if message.systemKind == "announcement" { return "\(who) posted an announcement" }
        return message.text.isEmpty ? who : "\(who) \(message.text)"
    }

    private var groupBody: some View {
        HStack(alignment: .top, spacing: 12) {
            if group.isOutgoing { Spacer(minLength: 40) }

            if !group.isOutgoing {
                avatar
            }

            VStack(alignment: group.isOutgoing ? .trailing : .leading, spacing: 5) {
                HStack(spacing: 8) {
                    if group.isOutgoing { Spacer(minLength: 0) }
                    Text(group.senderName)
                        .font(.inter(Theme.fontSM, weight: .bold))
                        .foregroundColor(Theme.parchment)
                        .senderProfileTap(group: group, lookup: profileLookup, expandHitArea: false)
                    if !group.timeLabel.isEmpty {
                        Text(group.timeLabel)
                            .font(.inter(Theme.fontXXS))
                            .foregroundColor(Theme.textSecondary)
                    }
                    if !group.isOutgoing { Spacer(minLength: 0) }
                }

                ForEach(group.messages) { message in
                    VStack(alignment: group.isOutgoing ? .trailing : .leading, spacing: 4) {
                        bubble(for: message)
                            .modifier(SwipeToReply(onReply: replyFor?(message)))
                        if message.pinned == true {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(Theme.gold.opacity(0.55))
                                .accessibilityHidden(true)
                        }
                        if let cfg = reactionsFor?(message), let list = message.reactions, !list.isEmpty {
                            ReactionChipRow(reactions: list, alignment: group.isOutgoing ? .trailing : .leading) { r in
                                cfg.onPick(r.emoji)
                            }
                        }
                        // Task 20260910-chat-message-disappear-reentry: reuses
                        // StagedAttachmentChipView's exact failed-upload
                        // pattern (MessageAttachments.swift) verbatim, per
                        // design-notes.md's resolution of UI/UX Q17's open
                        // inline-retry-vs-explanation question — the bubble
                        // itself stays completely unchanged, only this line
                        // appears beneath it. No raw error detail is shown
                        // here (Q17 pet peeve); ChatThreadViewModel logs
                        // reason/detail to console for debugging only.
                        if failedMessageIds.contains(message.id) {
                            Button(action: { onRetry?(message.id) }) {
                                Text("Couldn't send — tap to retry")
                                    .font(.inter(Theme.fontXXS))
                                    .foregroundColor(Theme.error)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Failed to send message, tap to retry")
                        }
                    }
                    // Task 20261001-chat-pagination: stable per-message scroll
                    // anchor (see anchorId(for:)). Group ids change when an
                    // older page merges into the first group; this does not.
                    .id(Self.anchorId(for: message.id))
                }
            }

            if group.isOutgoing {
                avatar
            } else {
                Spacer(minLength: 40)
            }
        }
        .padding(.horizontal, Theme.spacingMD)
        .padding(.vertical, Theme.spacingSM)
    }

    /// One message bubble. Reuses the exact same container (background/
    /// stroke/clipShape/topEdgeHighlight chain) for every message regardless
    /// of `attachment_kind` (design gate §4) — only the content inside
    /// changes, and only image/video/gif drop the container's inner text
    /// padding (edge-to-edge media); `file` and plain text keep it.
    @ViewBuilder
    private func bubble(for message: FSMessage) -> some View {
        let isShared = message.attachmentKindEnum?.isShared == true
        let isMedia = isShared || ["image", "video", "gif"].contains(message.attachmentKind ?? "")
        // Design F: a voice message is an orb with no bubble, fill or edge.
        let isVoice = message.attachmentKindEnum == .voice
        VStack(alignment: .leading, spacing: 0) {
            if let reply = message.reply { quotedLabel(reply) }
        Group {
            if let kind = message.attachmentKind, !kind.isEmpty {
                // A caption riding alongside an attachment (`text` and
                // `attachment_kind` can both be set — design gate's wire
                // contract note) renders below the attachment content,
                // inside the same bubble.
                VStack(alignment: .leading, spacing: 0) {
                    AttachmentContentView(message: message, localPreview: localAttachmentPreviews[message.id])
                        .padding(isMedia || isVoice ? 0 : 14)
                        .padding(.vertical, isMedia ? 0 : (isVoice ? 2 : 10))
                    // A shared verse/note's `text` is only the old-client
                    // fallback line; the widget/card already shows everything.
                    if !message.text.isEmpty && !isShared && message.attachmentKindEnum != .voice {
                        MentionText(text: message.text, mentions: message.mentions)
                            .font(.inter(Theme.fontBody))
                            .foregroundColor(Theme.parchment)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 14)
                            .padding(.bottom, 10)
                            .padding(.top, isMedia ? 6 : 0)
                    }
                }
            } else {
                MentionText(text: message.text, mentions: message.mentions)
                    .font(.inter(Theme.fontBody))
                    .foregroundColor(Theme.parchment)
                    .multilineTextAlignment(.leading)
                    // Reply body must never clip: claim full wrapped height
                    // (the quote's fixedSize row otherwise squeezes it to one
                    // line with a tail ellipsis).
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
            }
        }
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(
            isVoice
                ? Color.clear
                : (group.isOutgoing
                    ? Theme.gold.opacity(0.18)
                    : Color.white.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.radiusLG)
                .stroke(isVoice ? Color.clear : (group.isOutgoing ? Theme.borderGoldDim : Theme.borderGoldFaint), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusLG))
        .fsTopEdgeHighlight(RoundedRectangle(cornerRadius: Theme.radiusLG), unless: isVoice)
        .overlay(
            RoundedRectangle(cornerRadius: Theme.radiusLG)
                .stroke(Theme.gold, lineWidth: 2)
                .opacity(highlightedMessageId == message.id ? 1 : 0)
        )
        .fsBubbleAccessibility(isVoice: message.attachmentKindEnum == .voice, label: accessibilityLabel(for: message))
        .environment(\.fsVoiceRowActions, message.attachmentKindEnum == .voice ? (actionsFor?(message) ?? []) : [])
        .environment(\.fsVoiceSendState, failedMessageIds.contains(message.id) ? .failed
                     : (pendingMessageIds.contains(message.id) ? .pending : .sent))
        .messageActions(actionsFor?(message) ?? [], reactions: reactionsFor?(message))
        .onboardingFrameAnchor(message.id == tourAnchorMessageId ? .ownMessage : nil)
    }

    /// Extends the pre-existing `"{sender}: {text}"` pattern with a
    /// per-kind label (design gate §4) — never both at once (an attachment
    /// message with `text` empty has nothing to append).
    private func accessibilityLabel(for message: FSMessage) -> String {
        var base = baseAccessibilityLabel(for: message)
        if message.pinned == true { base += ". Pinned" }
        guard let reply = message.reply else { return base }
        if reply.deleted { return "\(base). Reply to a message that is no longer available" }
        return "\(base). Reply to \(reply.authorLabel(viewerId: currentUserId)): \(reply.snippet())"
    }

    /// Quoted original above a replied message's body. Deleted/hidden originals
    /// show a neutral line with no text or author.
    @ViewBuilder
    private func quotedLabel(_ reply: FSReplyRef) -> some View {
        let content = HStack(alignment: .top, spacing: 8) {
            RoundedRectangle(cornerRadius: 1.5).fill(Theme.gold.opacity(0.7)).frame(width: 3)
            VStack(alignment: .leading, spacing: 1) {
                if reply.deleted {
                    Text(FSReplyRef.unavailableLabel)
                        .font(.inter(Theme.fontXS)).italic()
                        .foregroundColor(Theme.textSecondary)
                } else {
                    Text(reply.authorLabel(viewerId: currentUserId))
                        .font(.inter(Theme.fontXS, weight: .bold))
                        .foregroundColor(Theme.gold)
                        .lineLimit(1)
                    Text(reply.snippet())
                        .font(.inter(Theme.fontXS))
                        .foregroundColor(Theme.textSecondary)
                        .lineLimit(2)
                }
            }
            .multilineTextAlignment(.leading)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 14)
        .padding(.top, 10)
        if reply.deleted || onJumpToReply == nil {
            content.accessibilityHidden(true)
        } else {
            Button { onJumpToReply?(reply.id) } label: { content }
                .buttonStyle(.plain)
                .accessibilityHidden(true)   // VoiceOver uses the "Go to original message" action instead
        }
    }

    private func baseAccessibilityLabel(for message: FSMessage) -> String {
        // compile-errors #3 (20260904-frontend-arch-sweep): switches on the
        // actual FSAttachmentKind enum (exhaustive, no default:) instead of
        // the raw wire string -- see FSMessage.attachmentKindEnum. An
        // unrecognized/nil kind falls into the same "plain text" branch a
        // stringly-typed `default:` used to catch.
        guard let kind = message.attachmentKindEnum else {
            return "\(group.senderName): \(message.text)"
        }
        switch kind {
        case .image: return "\(group.senderName): photo attachment"
        case .video: return "\(group.senderName): video attachment, tap to play"
        case .gif:   return "\(group.senderName): GIF attachment"
        case .file:  return "\(group.senderName): file attachment, \(message.attachmentMeta?.filename ?? "file"), double tap to download"
        case .sharedVerse: return SharedObjectText.verseAccessibilityLabel(message, sender: group.senderName)
        case .sharedNote:  return SharedObjectText.noteAccessibilityLabel(message, sender: group.senderName)
        case .voice: return FSVoice.accessibilityLabel(sender: group.senderName, durationMs: message.attachmentMeta?.durationMs)
        }
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var avatar: some View {
        ZStack {
            Circle()
                .fill(group.isOutgoing ? AnyShapeStyle(Theme.goldGradient) : AnyShapeStyle(Theme.gold.opacity(0.18)))
            Circle()
                .stroke(Theme.borderGoldDim, lineWidth: 1)
            Text(group.senderInitial)
                .font(.inter(Theme.fontXS, weight: .bold))
                .foregroundColor(group.isOutgoing ? Theme.ink : Theme.gold)
            // Task 20260905-profile-photo: layered over the existing
            // gradient/initial circle above rather than replacing it, so a
            // missing/loading/failed photo just shows that same initials
            // treatment underneath -- never a broken image.
            if let photoURL = group.senderPhotoURL, !photoURL.isEmpty, let url = URL(string: photoURL) {
                AsyncImage(
                    url: url,
                    transaction: Transaction(animation: reduceMotion ? nil : .easeIn(duration: 0.25))
                ) { phase in
                    if let image = phase.image {
                        image
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 32, height: 32)
                            .clipShape(Circle())
                            .transition(.opacity)
                    }
                }
            }
        }
        .frame(width: 32, height: 32)
        // Decorative unless tappable; SenderProfileTap hides it when it is not.
        .senderProfileTap(group: group, lookup: profileLookup)
    }
}

// ── Swipe to reply (task 20261010-announcement-location-chat-replies) ────────

/// Leftward swipe on a bubble triggers Reply. Vertical scrolling and the
/// long-press menu are unaffected (horizontal-dominant drags only). Under
/// Reduce Motion the bubble does not move; the action still fires on release.
enum SwipeToReplyLogic {
    static let threshold: CGFloat = 56
    /// A drag counts only when leftward and clearly horizontal-dominant.
    static func isReplyDrag(width w: CGFloat, height h: CGFloat) -> Bool { w < 0 && abs(w) > abs(h) * 1.5 }
    static func offset(forWidth w: CGFloat) -> CGFloat { max(w, -threshold * 1.3) }
    static func isArmed(width w: CGFloat) -> Bool { -w >= threshold }
    static func shouldFire(armed: Bool, width w: CGFloat, height h: CGFloat) -> Bool { armed && abs(w) > abs(h) * 1.5 }
}

private struct SwipeToReply: ViewModifier {
    let onReply: (() -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dx: CGFloat = 0
    @State private var armed = false
    private let threshold = SwipeToReplyLogic.threshold

    @ViewBuilder
    func body(content: Content) -> some View {
        if let onReply {
            content
                .offset(x: reduceMotion ? 0 : dx)
                .background(alignment: .trailing) {
                    Image(systemName: "arrowshape.turn.up.left")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(Theme.gold)
                        .opacity(reduceMotion ? 0 : min(1, Double(-dx / threshold)))
                        .padding(.trailing, 4)
                        .accessibilityHidden(true)
                }
                .simultaneousGesture(
                    DragGesture(minimumDistance: 20)
                        .onChanged { v in
                            let w = v.translation.width
                            // A voice scrubber drag is not a swipe to reply.
                            guard !VoiceMessagePlayer.shared.isScrubbing else { return }
                            guard SwipeToReplyLogic.isReplyDrag(width: w, height: v.translation.height) else { return }
                            dx = SwipeToReplyLogic.offset(forWidth: w)
                            if !armed, SwipeToReplyLogic.isArmed(width: w) { armed = true; UIImpactFeedbackGenerator(style: .light).impactOccurred() }
                        }
                        .onEnded { v in
                            let fire = SwipeToReplyLogic.shouldFire(armed: armed, width: v.translation.width, height: v.translation.height)
                            armed = false
                            withMotionAwareAnimation(.easeOut(duration: 0.18), reduceMotion: reduceMotion) { dx = 0 }
                            if fire { onReply() }
                        }
                )
        } else {
            content
        }
    }
}

// ── Message actions (task 20261001-message-threads) ───────────────────────────

/// One entry of a message's action menu. The same list drives the native
/// long-press `.contextMenu` and the VoiceOver custom actions (the accessible
/// alternative to a long press).
struct MessageRowAction: Identifiable {
    let kind: FSMessageActionKind
    let perform: () -> Void
    var id: String { kind.rawValue }
}

/// Task 20261010-chat-reactions: what the long-press menu needs to show the
/// reaction row for one message. Built by ChatThreadView; no network here.
struct MessageReactionConfig {
    let quick: [String]
    let selected: Set<String>
    let onPick: (String) -> Void
    let onMore: () -> Void
}

private struct MessageActionsModifier: ViewModifier {
    let actions: [MessageRowAction]
    var reactions: MessageReactionConfig? = nil

    @ViewBuilder
    func body(content: Content) -> some View {
        if actions.isEmpty && reactions == nil {
            content
        } else {
            // System context menu: free preview, platform dismissal, and no
            // custom gesture, so link / image / video / GIF taps keep working.
            content
                .contextMenu {
                    // Reaction row sits above the existing actions.
                    if let r = reactions {
                        ReactionMenuSection(emojis: r.quick, selected: r.selected, onPick: r.onPick, onMore: r.onMore)
                    }
                    ForEach(actions) { action in
                        Button(role: action.kind.isDestructive ? .destructive : nil, action: action.perform) {
                            Label(action.kind.title, systemImage: action.kind.systemImage)
                        }
                    }
                }
                .accessibilityActions {
                    if let r = reactions {
                        reactionAccessibilityActions(emojis: r.quick, selected: r.selected, onPick: r.onPick, onMore: r.onMore)
                    }
                    ForEach(actions) { action in
                        Button(action.kind.title, action: action.perform)
                    }
                }
        }
    }
}

extension View {
    func messageActions(_ actions: [MessageRowAction], reactions: MessageReactionConfig? = nil) -> some View {
        modifier(MessageActionsModifier(actions: actions, reactions: reactions))
    }
}
