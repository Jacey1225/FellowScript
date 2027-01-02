import logging
import os
from datetime import datetime, timezone as tzmod
from schemas.users import User
from db import DBManager
from backend import content_store
from backend.errors import SaveFailedError
from backend.interactions.attachments import KEYED_KINDS, generate_download_url
from backend.interactions.blocks import BlockManager
from backend.interactions.friend_peer import dm_peer, friend_view
from backend.interactions.html_text import clean_shared_note_meta
from backend.interactions import paging
from backend.interactions.message_pins import attach_pins
from backend.interactions.message_sender_id import dm_sender_id_entry
from backend.interactions.message_reactions import attach_reactions
from backend.interactions.message_mentions import attach_mentions
from backend.interactions.message_replies import attach_replies
from backend.interactions.bible_text import parse_highlight_key, verse_text
from backend.interactions.highlight_visibility import shared_with_sql
from backend.interactions.activity import NOTE_CREATED, NOTE_EDITED, NOTE_REPLIED, VERSE_HIGHLIGHTED

NOTE_ACTIVITY_TYPES = (NOTE_CREATED, NOTE_EDITED, NOTE_REPLIED)

logger = logging.getLogger(__name__)

# ── Nudge feature config (task 20260906-friend-nudges) ──────────────────────
#
# Both env vars are treated as new *required* config, not optional knobs with
# a silently-guessed fallback (Configuration Philosophy Q4/Q1/Q8): the raw
# strings are only read here, at import time; validate_nudge_config() must be
# called eagerly at process startup (main.py's lifespan, alongside
# push.py's validate_apns_config()) to parse and populate the typed globals
# below -- a deploy that hasn't set them explicitly fails loudly at boot
# instead of the endpoint silently running with a guessed rate-limit window
# or an implicitly-on/off feature flag. NUDGE_FEATURE_ENABLED is expected to
# be deployed as "false" initially (off-by-default proactive-flagging
# stance) and flipped to "true" for rollout -- that's a deploy-time value
# choice, not a code-level fallback.
_NUDGE_FEATURE_ENABLED_RAW = os.getenv("NUDGE_FEATURE_ENABLED")
_NUDGE_RATE_LIMIT_HOURS_RAW = os.getenv("NUDGE_RATE_LIMIT_HOURS")

# Populated by validate_nudge_config(); read via is_nudge_enabled() rather
# than importing this name by value elsewhere, since `from module import
# NAME` binds the value at import time and would never observe the update
# validate_nudge_config() makes after that import runs.
NUDGE_FEATURE_ENABLED = False
NUDGE_RATE_LIMIT_HOURS = 0


class NudgeConfigError(RuntimeError):
    """NUDGE_FEATURE_ENABLED/NUDGE_RATE_LIMIT_HOURS are unset or invalid.

    Deliberately never swallowed -- mirrors push.py's APNsConfigError
    precedent exactly (see that class's docstring): a misconfigured nudge
    rollout must fail loudly at boot rather than the endpoint silently
    running with a guessed or nonsensical rate-limit window.
    """


def validate_nudge_config() -> None:
    """Eagerly validate and parse NUDGE_FEATURE_ENABLED/NUDGE_RATE_LIMIT_HOURS.

    Call once, at process startup (main.py's lifespan), before serving
    traffic -- same placement/reasoning as push.py's validate_apns_config()
    and attachments.py's validate_attachment_config().

    Raises:
        NudgeConfigError: If either var is unset, or NUDGE_FEATURE_ENABLED
            isn't exactly "true"/"false" (case-insensitive), or
            NUDGE_RATE_LIMIT_HOURS isn't a positive integer.
    """
    global NUDGE_FEATURE_ENABLED, NUDGE_RATE_LIMIT_HOURS

    if _NUDGE_FEATURE_ENABLED_RAW is None:
        raise NudgeConfigError(
            "NUDGE_FEATURE_ENABLED is not set. There is no implicit "
            "default -- set it explicitly to \"false\" (off) or \"true\" "
            "before this process can start."
        )
    normalized = _NUDGE_FEATURE_ENABLED_RAW.strip().lower()
    if normalized not in ("true", "false"):
        raise NudgeConfigError(
            f"NUDGE_FEATURE_ENABLED ({_NUDGE_FEATURE_ENABLED_RAW!r}) must be "
            "exactly \"true\" or \"false\"."
        )
    NUDGE_FEATURE_ENABLED = normalized == "true"

    if _NUDGE_RATE_LIMIT_HOURS_RAW is None or not _NUDGE_RATE_LIMIT_HOURS_RAW.strip():
        raise NudgeConfigError(
            "NUDGE_RATE_LIMIT_HOURS is not set. There is no implicit "
            "default for the nudge rate-limit window -- set it explicitly "
            "(e.g. 24)."
        )
    try:
        hours = int(_NUDGE_RATE_LIMIT_HOURS_RAW)
    except ValueError:
        raise NudgeConfigError(
            f"NUDGE_RATE_LIMIT_HOURS ({_NUDGE_RATE_LIMIT_HOURS_RAW!r}) is "
            "not a valid integer."
        )
    if hours <= 0:
        raise NudgeConfigError(
            f"NUDGE_RATE_LIMIT_HOURS ({hours}) must be a positive number of hours."
        )
    NUDGE_RATE_LIMIT_HOURS = hours


def is_nudge_enabled() -> bool:
    """Current NUDGE_FEATURE_ENABLED value -- always looked up fresh (see the
    module-global comment above) so callers see validate_nudge_config()'s
    result regardless of import order."""
    return NUDGE_FEATURE_ENABLED


class FriendsManager(DBManager):
    """Handles friend request, acceptance, removal, and DM retrieval."""

    def __init__(self, user_id: str) -> None:
        super().__init__()
        self.user_id = user_id
        self.new_request_recipient_id: str | None = None
        result = self.lookup("users", {"_id": user_id})
        if result:
            uid, data = list(result.items())[0]
            self.user = User(user_id=uid, **data)
        else:
            self.user = User()

    def send_add_request(self, friend_username: str) -> dict | None:
        """Send a friend request to the user with ``friend_username``.

        Unknown, suspended, blocked and already-friends targets are a silent
        no-op (``None``), identical to a real send, so the response cannot be
        used to enumerate usernames or detect a block (security D5).

        Returns:
            dict | None: ``{"error": str, "status": int}`` only for a refusal
                the caller already knows about (self-request 400, outstanding
                cap 429); ``None`` otherwise. For a NEW request
                ``self.new_request_recipient_id`` is the recipient's id.
        """
        self.new_request_recipient_id = None
        result = self.lookup("users", {"username": friend_username})
        if not result:
            return None
        return self.send_add_request_by_id(str(list(result.keys())[0]))

    def send_add_request_by_id(self, friend_id: str) -> dict | None:
        """Id-keyed twin of ``send_add_request`` (same uniform semantics)."""
        self.new_request_recipient_id = None
        if friend_id == self.user_id:
            return {"error": "Cannot add yourself", "status": 400}
        from backend.interactions.friend_request_policy import request_allowed, outstanding_cap_hit
        if outstanding_cap_hit(self.cur, self.user_id):
            self.conn.rollback()
            return {"error": "Too many pending requests", "status": 429}
        allowed = request_allowed(self.cur, self.user_id, friend_id)
        self.conn.rollback()
        if not allowed:
            return None
        self.cur.execute(
            "SELECT 1 FROM friend_requests WHERE to_user_id = %s AND from_user_id = %s",
            (friend_id, self.user_id),
        )
        already_requested = self.cur.fetchone() is not None
        self.conn.rollback()
        if not self.insertion("friend_requests", {
            "to_user_id":   friend_id,
            "from_user_id": self.user_id,
        }):
            raise SaveFailedError()
        # Set only for a NEW request, so a repeated tap never re-pushes the
        # recipient. Routes read it to queue the (essential) friend-request push.
        if not already_requested:
            self.new_request_recipient_id = str(friend_id)
        return None

    def add_friend(self, friend_username: str) -> dict | None:
        """Accept a pending friend request from ``friend_username``.

        Requires a pending request from that user (security D1); one atomic
        transaction, one uniform refusal.

        Returns:
            dict | None: ``{"error": str}`` on any refusal; ``None`` on success.
        """
        from backend.interactions.friend_accept import REFUSED_DETAIL
        result = self.lookup("users", {"username": friend_username})
        if not result:
            return {"error": REFUSED_DETAIL}
        return self.add_friend_by_id(str(list(result.keys())[0]))

    def add_friend_by_id(self, friend_id: str) -> dict | None:
        """Id-keyed twin of ``add_friend``."""
        from backend.interactions.friend_accept import REFUSED_DETAIL, accept_pending_request
        if not accept_pending_request(self.conn, self.cur, self.user_id, friend_id):
            return {"error": REFUSED_DETAIL}
        return None

    def decline_request_by_id(self, sender_id: str) -> None:
        """Recipient-only decline; see ``friend_decline`` (no existence signal)."""
        from backend.interactions.friend_decline import decline_pending_request
        decline_pending_request(self.conn, self.cur, self.user_id, sender_id)

    def get_requests(self) -> list[dict]:
        """Return pending *incoming* friend requests for the acting user.

        Each entry is the sender's public identity, so the account page can show
        who wants to connect.

        Returns:
            list[dict]: ``[{"user_id": str, "username": str,
                "profile_photo_url": str | None}, ...]``.
        """
        self.cur.execute(
            "SELECT u._id, u.username, u.profile_photo_key FROM users u "
            "JOIN friend_requests fr ON u._id = fr.from_user_id "
            "WHERE fr.to_user_id = %s",
            (self.user_id,)
        )
        return [
            {"user_id": r[0], "username": r[1], "profile_photo_url": generate_download_url(r[2])}
            for r in self.cur.fetchall()
        ]

    def get_friends(self) -> list[dict]:
        """Return the full friend list for the acting user.

        Returns:
            list[dict]: ``[{"user_id", "username", "profile_photo_url"}, ...]``
                (never email or any other private column).
        """
        self.cur.execute(
            "SELECT u._id, u.username, u.profile_photo_key FROM users u "
            "JOIN user_friends uf ON u._id = uf.friend_id "
            "WHERE uf.user_id = %s",
            (self.user_id,)
        )
        # No email (security D4): a friend's address is private and no client reads it.
        return [
            {"user_id": r[0], "username": r[1], "profile_photo_url": generate_download_url(r[2])}
            for r in self.cur.fetchall()
        ]

    @staticmethod
    def _note_preview(note_id, title, text, ts) -> dict | None:
        """Friend-feed note preview with title/text opened. A note that cannot be
        decrypted is omitted (preview None), never shown as ciphertext or blank."""
        if not note_id:
            return None
        try:
            return {
                "note_id": str(note_id),
                "title": content_store.open_(note_id, content_store.F_NOTE_TITLE, title),
                "text": content_store.open_(note_id, content_store.F_NOTE_TEXT, text),
                "timestamp": str(ts),
            }
        except content_store.ContentDecryptError as e:
            logger.warning("note preview skipped: field=%s row=%s key_id=%s", e.field, e.row_id, e.key_id)
            return None

    @staticmethod
    def _format_dm_row(from_username: str, row: tuple) -> dict:
        """Shape one ``messages`` row (as selected in ``read_friend``) into
        the dict the client expects, resolving ``attachment_key`` to a
        fresh presigned GET (never handing back the stored key itself --
        see backend/interactions/attachments.py)."""
        _id, text, timestamp, attachment_kind, attachment_key, attachment_meta = row
        return {
            "from_user": from_username,
            "text": content_store.open_(_id, content_store.F_MESSAGE_TEXT, text),
            "timestamp": str(timestamp),
            "attachment_kind": attachment_kind,
            "attachment_meta": clean_shared_note_meta(attachment_kind, attachment_meta or {}),
            "attachment_url": (generate_download_url(attachment_key)
                               if attachment_key and attachment_kind in KEYED_KINDS else None),
            # Additive stable id (string UUID); every other key is unchanged.
            "id": str(_id),
        }

    def fetch_dm_page(self, friend_id: str, limit: int, cursor: "paging.Cursor | None" = None,
                      friend_username: str | None = None) -> dict:
        """One keyset page of the DM history between the caller and ``friend_id``.

        Same semantics as the legacy two queries (``group_id IS NULL``,
        ``message_recipients`` join, not soft-deleted, both directions) but as
        two index-friendly branches (one per direction, each bounded by the
        keyset predicate and ``LIMIT limit + 1``) merged and re-limited, so a
        page is exact and ``has_more`` is exact. Rows are OLDEST-first;
        ``next_cursor`` is the oldest row, set only when ``has_more``.

        ``limit`` must already be clamped; ``cursor`` comes from
        ``paging.decode_cursor`` (bound as typed parameters). The caller has
        already checked that the friend exists and is not blocked.

        Returns:
            dict: ``{"messages", "has_more", "next_cursor"}``; row shape
                ``{id, from_user (username), mine, text, timestamp (ISO Z),
                attachment_kind, attachment_meta, attachment_url}``.
        """
        cols = (
            "m._id, m.from_user, m.text, m.timestamp, m.attachment_kind, "
            "m.attachment_key, m.attachment_meta, COALESCE(m.seq, 0) AS seq"
        )
        keyset = ""
        keyset_params: tuple = ()
        if cursor is not None:
            keyset = (
                f"AND (m.timestamp, COALESCE(m.seq, 0), m._id) < "
                f"({paging.TS_SQL}, {paging.SEQ_SQL}, {cursor.id_sql}) "
            )
            keyset_params = cursor.params()
        branch = (
            f"(SELECT {cols} FROM messages m "
            "JOIN message_recipients mr ON m._id = mr.message_id "
            "WHERE m.from_user = %s::uuid AND mr.user_id = %s::uuid "
            "AND m.group_id IS NULL AND m.deleted_at IS NULL "
            f"{keyset}"
            "ORDER BY m.timestamp DESC, COALESCE(m.seq, 0) DESC, m._id DESC LIMIT %s)"
        )
        sql_text = (
            f"SELECT * FROM ({branch} UNION ALL {branch}) t "
            "ORDER BY timestamp DESC, seq DESC, _id DESC LIMIT %s"
        )
        params = (
            (self.user_id, friend_id) + keyset_params + (limit + 1,)
            + (friend_id, self.user_id) + keyset_params + (limit + 1,)
            + (limit + 1,)
        )
        self.cur.execute(sql_text, params)
        rows = self.cur.fetchall()
        self.conn.rollback()  # read-only; release the snapshot

        has_more = len(rows) > limit
        rows = rows[:limit]
        next_cursor = None
        if has_more and rows:
            oldest = rows[-1]
            next_cursor = paging.encode_cursor(oldest[3], oldest[7], oldest[0])

        if friend_username is None:
            found = self.lookup("users", {"_id": friend_id})
            friend_username = list(found.values())[0].get("username", "") if found else ""
        me = str(self.user_id).lower()
        messages = []
        for _id, from_user, text, ts, kind, key, meta, _seq in reversed(rows):
            mine = str(from_user).lower() == me
            messages.append({
                "id": str(_id),
                "from_user": self.user.username if mine else friend_username,
                **dm_sender_id_entry(mine, self.user_id, friend_id),
                "mine": mine,
                "text": content_store.open_(_id, content_store.F_MESSAGE_TEXT, text),
                "timestamp": paging.format_timestamp(ts),
                "attachment_kind": kind,
                "attachment_meta": clean_shared_note_meta(kind, meta),
                "attachment_url": generate_download_url(key) if key and kind in KEYED_KINDS else None,
            })
        attach_reactions(self, messages, self.user_id)
        attach_pins(self, messages, self.user_id)
        attach_replies(self, messages, self.user_id)
        attach_mentions(self, messages, self.user_id)
        return {"messages": messages, "has_more": has_more, "next_cursor": next_cursor}

    def dm_page_for_route(self, friend_id: str, limit: int, cursor: "paging.Cursor | None" = None) -> dict:
        """Existence + block gate then ``fetch_dm_page`` (the older-pages route).

        Returns ``{"error": str}`` exactly as ``read_friend`` does for an
        unknown or blocked friend.
        """
        friend_data = dm_peer(self, friend_id)
        if friend_data is None:
            return {"error": "Friend not found"}
        return self.fetch_dm_page(friend_id, limit, cursor, friend_data.get("username", ""))

    def read_friend(self, friend_id: str, page_limit: int | None = None) -> dict:
        """Fetch a friend's profile and the shared DM history.

        Args:
            friend_id: UUID of the friend to retrieve.
            page_limit: when set (flag on, already clamped), the newest page is
                returned as ``messages`` + ``page`` instead of ``host_msgs`` /
                ``other_msgs``; None keeps the exact legacy shape.

        Returns:
            dict: Contains ``friend`` (allow-listed: user_id, username,
                profile_photo_url, bio -- no email), ``host_msgs``,
                and ``other_msgs``. Returns ``{"error": str}`` if not found.
        """
        friend_data = dm_peer(self, friend_id)
        if friend_data is None:
            return {"error": "Friend not found"}
        if page_limit is not None:
            page = self.fetch_dm_page(friend_id, page_limit, None, friend_data.get("username", ""))
            out = {"friend": friend_view(friend_id, friend_data)}
            out.update(paging.envelope(
                "messages", page["messages"], page_limit, page["has_more"], page["next_cursor"],
            ))
            return out
        # Task 20260904-messaging-attachments: attachment_kind/attachment_meta
        # ride along with text/timestamp; attachment_key itself is never
        # handed to the client -- it's resolved to a fresh, short-lived
        # presigned GET at read time instead (see _format_dm_row below).
        self.cur.execute(
            "SELECT m._id, m.text, m.timestamp, m.attachment_kind, m.attachment_key, m.attachment_meta "
            "FROM messages m "
            "JOIN message_recipients mr ON m._id = mr.message_id "
            "WHERE m.from_user = %s AND mr.user_id = %s AND m.group_id IS NULL AND m.deleted_at IS NULL",
            (self.user_id, friend_id)
        )
        host_msgs = [
            self._format_dm_row(self.user.username, r) for r in self.cur.fetchall()
        ]
        self.cur.execute(
            "SELECT m._id, m.text, m.timestamp, m.attachment_kind, m.attachment_key, m.attachment_meta "
            "FROM messages m "
            "JOIN message_recipients mr ON m._id = mr.message_id "
            "WHERE m.from_user = %s AND mr.user_id = %s AND m.group_id IS NULL AND m.deleted_at IS NULL",
            (friend_id, self.user_id)
        )
        other_msgs = [
            self._format_dm_row(friend_data.get("username", ""), r) for r in self.cur.fetchall()
        ]
        attach_reactions(self, host_msgs, self.user_id)
        attach_reactions(self, other_msgs, self.user_id)
        attach_pins(self, host_msgs, self.user_id)
        attach_pins(self, other_msgs, self.user_id)
        attach_replies(self, host_msgs, self.user_id)
        attach_replies(self, other_msgs, self.user_id)
        attach_mentions(self, host_msgs, self.user_id)
        attach_mentions(self, other_msgs, self.user_id)
        # friend_data is a raw `lookup()` row: project it through an allow-list
        # (never email, hash_pass, the raw photo key or any other column).
        return {
            "friend":     friend_view(friend_id, friend_data),
            "host_msgs":  host_msgs,
            "other_msgs": other_msgs,
        }

    def remove_friend(self, friend_id: str) -> None:
        """Remove a friend from both users' friend lists.

        Args:
            friend_id: UUID of the friend to remove.
        """
        # Best-effort/idempotent: either direction may already be gone (a
        # partial prior removal, a race with block_user's own cleanup), so
        # a zero-rows False here is not treated as failure -- a real DB
        # error is still visible via db.py's DB_WRITE_FAILURE log line.
        self.delete("user_friends", {"user_id": self.user_id, "friend_id": friend_id})
        self.delete("user_friends", {"user_id": friend_id, "friend_id": self.user_id})

    # Size of the "check in" nudge candidate pool (see get_friend_activity).
    # Bounded rather than unbounded so the nudge keeps its stated purpose --
    # surfacing a genuinely-neglected friend -- instead of degrading into a
    # pick from the user's entire friend list regardless of recency.
    CHECK_IN_POOL_SIZE = 5

    def get_friend_activity(self, limit: int = 20) -> dict:
        """Friend-activity read surface for the dashboard's Friend Activity
        hero card: each friend's most recent note preview drawn from a
        group note the *viewer* (`self.user_id`) can also see -- plus their
        last-activity timestamp, ordered most-recently-active first, and a
        bounded "check in" nudge candidate pool -- the friends the acting
        user has gone longest without directly messaging.

        Note-preview data source (post `notes.public` repurposing, task
        20260903-notes-public-repurpose): `notes.public` no longer means
        visibility, and a friend's personal notes (`group_id IS NULL`) are
        now unconditionally private to their owner, so they are no longer a
        valid preview source at all -- a friendship alone never implies
        note visibility. Instead this pulls the friend's most recent
        *group* note (`group_id IS NOT NULL`, `is_reply = false`) whose
        group the viewer also currently belongs to (shared membership,
        checked against `groups.users`) -- i.e. only a note the viewer
        could already see for themselves via the group notes feed, never a
        friend's private content. A friend with no such shared-group note
        (including one with only personal notes, or group notes in groups
        the viewer isn't in) simply gets `note_preview: None`.

        The check-in pool is intentionally bounded (`CHECK_IN_POOL_SIZE`,
        capped at the user's actual friend count via `LIMIT`) rather than
        covering the whole friend list: the nudge's purpose is surfacing a
        genuinely-neglected friend, so the client is expected to pick
        (e.g. randomly) from within this "longest since contact" pool, not
        from friends who were recently contacted.

        Block-respecting in both directions via the same defense-in-depth
        `NOT EXISTS` pattern as `ActivityManager.friend_device_tokens`
        (this subsystem's prior IDOR history means block state is
        re-checked here rather than trusted to have fully unwound
        `user_friends` already).

        Highlights (task 20260904-friend-activity-push-triggers, Round 2):
        friendship plus the friend's "Share my highlights" setting
        (highlight_visibility) grants the preview, including its real verse
        content -- a deliberate widening of the
        prior rule (highlights had zero visibility to anyone, friend or
        not), since unlike notes a highlight never had any group/ownership
        scoping to preserve. This does NOT reopen note/reply visibility --
        the group-membership-gated `note_preview` above is untouched. Each
        friend's most recent highlight (by `highlights.timestamp`) is
        resolved to `highlight_preview`, still subject to the same
        block-respecting `NOT EXISTS` predicate as everything else in this
        query (defense-in-depth, same reasoning as
        `ActivityManager.friend_device_tokens`). Verse text is resolved via
        `bible_text.verse_text`; a lookup miss just leaves `verse_text: None`
        in the preview (client decides how to degrade) rather than dropping
        the whole entry.

        Args:
            limit: Max number of friends to return in `friends_active`
                (bounds the avatar-stack list; the mockup shows one primary
                + a handful of others).

        Returns:
            dict: ``{"friends_active": [{"friend_id", "username",
                "profile_photo_url": str | None, "last_active_at",
                "activity_type": str | None, "note_preview": {"note_id",
                "title", "text", "timestamp"} | None, "note_is_private": bool
                (true when the friend's latest activity is a note the viewer cannot
                open: ``note_preview`` is then None and no note id or text is
                exposed; the client shows "wrote a private note" and opens the DM),
                "highlight_preview":
                {"book", "chapter", "verse", "color", "verse_text": str |
                None, "timestamp"} | None}, ...], "check_in_candidates":
                [{"friend_id", "username", "profile_photo_url": str | None,
                "days_since_contact": int | None}, ...]}``. `friends_active`
                is ordered by `last_active_at` descending (friends with no
                tracked activity sort last). `activity_type` is the friend's
                `last_activity_type` (one of activity.py's NOTE_CREATED/
                NOTE_EDITED/NOTE_REPLIED/VERSE_HIGHLIGHTED, or None) so the
                client can pick per-type title wording without a second
                round trip. `check_in_candidates` is ordered
                longest-since-contact first, capped at `CHECK_IN_POOL_SIZE`
                entries (or the friend count, whichever is smaller), and is
                an empty list only when the user has no friends; a
                candidate's `days_since_contact` is None when that pair has
                never messaged directly (still a valid, arguably stronger,
                nudge candidate -- it sorts as if "longest ago").
        """
        self.cur.execute(
            "SELECT uf.friend_id, u.username, u.profile_photo_key, ua.last_activity_at, ua.last_activity_type, "
            "n._id, n.title, n.text, n.timestamp, "
            "h.key, h.color, h.timestamp, pn.timestamp, "
            + shared_with_sql("uf.user_id", "uf.friend_id") + " "
            "FROM user_friends uf "
            "JOIN users u ON u._id = uf.friend_id "
            "LEFT JOIN user_activity ua ON ua.user_id = uf.friend_id "
            "LEFT JOIN LATERAL ("
            "  SELECT _id, title, text, timestamp FROM notes "
            "  WHERE user_id = uf.friend_id AND is_reply = FALSE "
            "    AND unannounced_at IS NULL "  # a new note still being typed
            "    AND NOT conflict_copy "
            "    AND group_id IS NOT NULL "
            "    AND EXISTS ("
            "      SELECT 1 FROM groups g "
            "      WHERE g._id = notes.group_id AND uf.user_id::text = ANY(g.users)"
            "    ) "
            "  ORDER BY timestamp DESC LIMIT 1"
            ") n ON TRUE "
            "LEFT JOIN LATERAL ("
            "  SELECT key, color, timestamp FROM highlights "
            "  WHERE user_id = uf.friend_id "
            # Sharing off (or blocked / suspended): no highlight row at all.
            "    AND " + shared_with_sql("uf.user_id", "uf.friend_id") + " "
            # A passage write stamps every verse alike: take its first verse.
            "  ORDER BY timestamp DESC, length(key), key LIMIT 1"
            ") h ON TRUE "
            # The friend's newest note of ANY visibility (timestamp only, never an id or text):
            # lets the card tell "their latest note is private to the viewer" from "shared".
            "LEFT JOIN LATERAL ("
            "  SELECT timestamp FROM notes "
            "  WHERE user_id = uf.friend_id AND is_reply = FALSE AND unannounced_at IS NULL "
            "  AND NOT conflict_copy "
            "  ORDER BY timestamp DESC LIMIT 1"
            ") pn ON TRUE "
            "WHERE uf.user_id = %s "
            "AND NOT EXISTS ("
            "  SELECT 1 FROM blocked_users b "
            "  WHERE (b.blocker_id = uf.friend_id AND b.blocked_id = uf.user_id) "
            "     OR (b.blocker_id = uf.user_id AND b.blocked_id = uf.friend_id)"
            ") "
            "ORDER BY ua.last_activity_at DESC NULLS LAST "
            "LIMIT %s",
            (self.user_id, limit),
        )
        friends_active = []
        for r in self.cur.fetchall():
            (friend_id, username, profile_photo_key, last_active_at, last_activity_type,
             note_id, note_title, note_text, note_ts,
             h_key, h_color, h_ts, newest_note_ts, highlights_visible) = r
            # A non-sharer's highlighting is not reported as activity either.
            if last_activity_type == VERSE_HIGHLIGHTED and not highlights_visible:
                last_activity_type = None
            highlight_preview = None
            if h_key:
                parsed = parse_highlight_key(h_key)
                if parsed:
                    book, chapter, verse = parsed
                    highlight_preview = {
                        "book": book,
                        "chapter": chapter,
                        "verse": verse,
                        "color": h_color,
                        "verse_text": verse_text(book, chapter, verse),
                        "timestamp": str(h_ts) if h_ts else None,
                    }
            note_preview = self._note_preview(note_id, note_title, note_text, note_ts)
            # A note activity whose note the viewer cannot open is "private": there is no visible
            # note to show, or the friend's newest note is newer than the newest shared one (a
            # personal note, or a note in a group the viewer is not in). Then NOTHING of any
            # note is exposed (no preview, no id), so ids cannot be probed and an older shared
            # note is not mislabelled as the latest activity.
            note_is_private = (
                last_activity_type in NOTE_ACTIVITY_TYPES
                and (note_preview is None or (newest_note_ts is not None and note_ts is not None
                                              and newest_note_ts > note_ts))
            )
            if note_is_private:
                note_preview = None
            friends_active.append({
                "friend_id": str(friend_id),
                "username": username,
                "profile_photo_url": generate_download_url(profile_photo_key),
                "last_active_at": str(last_active_at) if last_active_at else None,
                "activity_type": last_activity_type,
                "note_preview": note_preview,
                "note_is_private": note_is_private,
                "highlight_preview": highlight_preview,
            })

        self.cur.execute(
            "SELECT uf.friend_id, u.username, u.profile_photo_key, "
            "  (SELECT MAX(m.timestamp) FROM messages m "
            "   JOIN message_recipients mr ON mr.message_id = m._id "
            "   WHERE m.group_id IS NULL AND m.deleted_at IS NULL "
            "     AND ((m.from_user = uf.user_id AND mr.user_id = uf.friend_id) "
            "       OR (m.from_user = uf.friend_id AND mr.user_id = uf.user_id))"
            "  ) AS last_contact "
            "FROM user_friends uf "
            "JOIN users u ON u._id = uf.friend_id "
            "WHERE uf.user_id = %s "
            "AND NOT EXISTS ("
            "  SELECT 1 FROM blocked_users b "
            "  WHERE (b.blocker_id = uf.friend_id AND b.blocked_id = uf.user_id) "
            "     OR (b.blocker_id = uf.user_id AND b.blocked_id = uf.friend_id)"
            ") "
            "ORDER BY last_contact ASC NULLS FIRST "
            "LIMIT %s",
            (self.user_id, self.CHECK_IN_POOL_SIZE),
        )
        check_in_candidates = []
        for friend_id, username, profile_photo_key, last_contact in self.cur.fetchall():
            days_since_contact = None
            if last_contact:
                if last_contact.tzinfo is None:
                    last_contact = last_contact.replace(tzinfo=tzmod.utc)
                days_since_contact = (datetime.now(tzmod.utc) - last_contact).days
            check_in_candidates.append({
                "friend_id": str(friend_id),
                "username": username,
                "profile_photo_url": generate_download_url(profile_photo_key),
                "days_since_contact": days_since_contact,
            })

        return {"friends_active": friends_active, "check_in_candidates": check_in_candidates}

    def check_nudge_allowed(self, friend_id: str) -> dict:
        """Authorize a "nudge" push against ``friend_id`` and resolve their
        device token -- the read-only friendship/block/reachability half
        of ``POST /friends/{user_id}/{friend_id}/nudge``. The rate-limit
        window is deliberately NOT checked here anymore (see
        ``claim_nudge_slot`` below) -- call ``claim_nudge_slot`` next, and
        only proceed to send if it returns ``True``.

        Deny-by-default / fail-closed (Security Posture Q5/Q7/Q14): every
        branch below is a check that must actively pass, not a check that
        must actively fail, to allow the nudge -- an unresolved case (not
        found, blocked, no token, no query rows) always denies.

        Friendship + block state is re-checked here directly against
        ``user_friends``/``blocked_users`` (the same defense-in-depth
        ``NOT EXISTS`` predicate as ``ActivityManager.friend_device_tokens``
        and ``get_friend_activity`` above) rather than trusted from
        whatever candidate list the client is calling from -- this
        subsystem has prior IDOR history.

        "Not a friend" and "blocked" are deliberately merged into one
        ``not_friends`` reason (never distinguished) -- same
        enumeration-avoidance reasoning as ``read_friend``'s merged 404 for
        "not found" vs. "blocked": a caller probing arbitrary ``friend_id``
        values must not be able to learn which case applies, or that the
        id even resolves to a real user.

        Args:
            friend_id: UUID of the intended nudge recipient.

        Returns:
            dict: ``{"token": str}`` on success. On denial:
                ``{"error": str, "reason": "not_friends" | "unreachable"}``
                -- ``"not_friends"`` covers not-a-friend and blocked
                (either direction); ``"unreachable"`` means the friendship
                is valid but the recipient has no registered device token.
                Rate-limit denial ("rate_limited") is now signalled by
                ``claim_nudge_slot`` returning ``False``, not by this
                method.
        """
        self.cur.execute(
            "SELECT dt.token FROM user_friends uf "
            "JOIN device_tokens dt ON dt.user_id = uf.friend_id "
            "WHERE uf.user_id = %s AND uf.friend_id = %s "
            "AND NOT EXISTS ("
            "  SELECT 1 FROM blocked_users b "
            "  WHERE (b.blocker_id = uf.friend_id AND b.blocked_id = uf.user_id) "
            "     OR (b.blocker_id = uf.user_id AND b.blocked_id = uf.friend_id)"
            ")",
            (self.user_id, friend_id),
        )
        row = self.cur.fetchone()
        if row is None:
            # Distinguish "not a valid, unblocked friendship" from "valid
            # friendship but no device token" -- same block-respecting
            # predicate, minus the device_tokens join.
            self.cur.execute(
                "SELECT 1 FROM user_friends uf "
                "WHERE uf.user_id = %s AND uf.friend_id = %s "
                "AND NOT EXISTS ("
                "  SELECT 1 FROM blocked_users b "
                "  WHERE (b.blocker_id = uf.friend_id AND b.blocked_id = uf.user_id) "
                "     OR (b.blocker_id = uf.user_id AND b.blocked_id = uf.friend_id)"
                ")",
                (self.user_id, friend_id),
            )
            if self.cur.fetchone() is None:
                return {"error": "Cannot nudge this user", "reason": "not_friends"}
            return {"error": "This friend can't be reached right now", "reason": "unreachable"}
        token = row[0]

        return {"token": token}

    def claim_nudge_slot(self, friend_id: str) -> bool:
        """Atomically check-and-claim the (sender, recipient) rate-limit
        window in a single round trip -- security bounce on task
        20260906-friend-nudges: the original shape (a separate
        ``SELECT ... friend_nudges`` read here, followed by a later
        ``mark_nudge_sent`` upsert only after the push sent) was two
        unsynchronized DB round trips, so concurrent requests for the
        same pair could each read the window as open before either one
        recorded a claim, bypassing the "exactly 1 per
        (sender, recipient) per NUDGE_RATE_LIMIT_HOURS" limit entirely.

        Must be called -- and must return ``True`` -- BEFORE the push is
        sent, never after: the single ``INSERT ... ON CONFLICT ... WHERE
        ... RETURNING`` below takes Postgres's own row lock on the
        conflicting ``(sender_id, recipient_id)`` row while evaluating
        the window guard, so two concurrent callers for the same pair
        serialize on that lock instead of both observing "window open" --
        the second one to actually run the check (after the first
        commits) re-evaluates the guard against the now-fresh
        ``last_nudged_at`` and correctly loses the claim. Call
        ``release_nudge_claim`` afterward if the send itself then fails,
        so a failed send doesn't consume the sender's window for nothing
        -- same "don't burn the window on a failure" guarantee the prior
        ``mark_nudge_sent`` documented, now implemented as an explicit
        claim/release pair instead of a call ordered after the send
        (mirrors ``AgentManager._claim_last_fired`` /
        ``_unset_last_fired``'s claim-then-external-call-then-conditional
        -unwind shape for the same "atomic claim, external call, unwind
        the claim only on failure" pattern).

        Returns:
            bool: ``True`` if this call claimed the slot (no prior claim
                for this pair, or the prior claim's ``last_nudged_at`` is
                already older than ``NUDGE_RATE_LIMIT_HOURS``) -- the
                caller may proceed to send. ``False`` if an existing
                claim is still within the window -- the caller must deny
                with reason ``"rate_limited"`` and must NOT send.
        """
        self.cur.execute(
            "INSERT INTO friend_nudges (sender_id, recipient_id, last_nudged_at) "
            "VALUES (%s, %s, NOW()) "
            "ON CONFLICT (sender_id, recipient_id) DO UPDATE "
            "SET last_nudged_at = NOW() "
            "WHERE friend_nudges.last_nudged_at < NOW() - (%s * INTERVAL '1 hour') "
            "RETURNING sender_id",
            (self.user_id, friend_id, NUDGE_RATE_LIMIT_HOURS),
        )
        claimed = self.cur.fetchone() is not None
        self.conn.commit()
        return claimed

    def release_nudge_claim(self, friend_id: str) -> None:
        """Undo a winning ``claim_nudge_slot`` call after the push send
        itself failed (raised, or returned a non-delivery result), so the
        sender's rate-limit window isn't consumed for a nudge that never
        actually reached the recipient.

        Only ever safe to call on behalf of a request that already knows
        IT won the claim (``claim_nudge_slot`` returned ``True``) --
        unconditional here for the same reason
        ``AgentManager._unset_last_fired`` is: a caller reaching this
        point necessarily won its own claim first, so there is no other
        legitimate claim on this exact ``(sender_id, recipient_id)`` pair
        to accidentally erase. Deletes the row outright rather than
        restoring some prior timestamp -- a claimed row's prior value, by
        construction, was already outside the rate-limit window (or
        didn't exist), so "gone entirely" is equivalent to "not recently
        nudged" for the next attempt.

        Best-effort/non-fatal on failure -- the push already failed by
        the time this is called, so a further error here must not mask
        that original failure. Mirrors ``_unset_last_fired``'s own
        try/except-and-log shape; a real DB error is still visible via
        this log line.
        """
        try:
            self.cur.execute(
                "DELETE FROM friend_nudges WHERE sender_id = %s AND recipient_id = %s",
                (self.user_id, friend_id),
            )
            self.conn.commit()
        except Exception as e:
            logger.error(
                "Failed to release nudge claim sender=%s recipient=%s: %s",
                self.user_id, friend_id, e,
            )
            self.conn.rollback()
