"""Voice messages: the ``voice`` attachment kind in DMs, group chats and group
threads (flag ``voice_messages``).

Wire contract (shared by web and iOS):

- ``attachment_kind`` ``voice``; the object is uploaded through the ordinary
  presigned upload with content type exactly ``audio/mp4`` (key suffix ``.m4a``).
- ``attachment_meta`` is ``{"duration_ms": int}`` and nothing else. The server
  rebuilds it (``prepare_send``).
- ``text`` is always the constant ``FALLBACK_TEXT``, written by the server, so
  clients that predate the kind show a readable line. New clients never render
  it, but set the same constant on their optimistic bubble.
- No caption, no mentions. Replies are allowed.

The flag gates the upload URL and both send paths (sender's state). It does not
gate playback, deletion, reporting or retention.

This module owns the send-time sanitising, the label, playback-URL resolution
and the retention rules. Rules for the stored object:

- A key is queued for deletion only when it is provably app-generated (the
  author's own prefix; for a row whose author account is gone, the same shape
  under any user prefix) and no other row still references it.
- An open report on a message keeps its object.
- Account deletion removes the departed user's recordings
  (``release_deleted_user_voice``); rows with an open report are hidden and kept
  until the report is closed (``queue_orphaned_voice``, run by the message
  purge job).

``send_guard`` and ``message_delete`` import this module, and ``groups`` is
reached through ``send_guard``, so its imports of those are function-level.

Logs carry ids and counts only, never keys or URLs.
"""
from __future__ import annotations

import logging
import uuid

from db import DBManager
from backend.interactions import flags
from backend.interactions.attachments import (
    ATTACHMENT_KEY_PREFIX, DOWNLOAD_URL_TTL_SECONDS, generate_download_url,
)
from backend.interactions.lifecycle import enqueue_s3_deletes
from backend.interactions.voice_messages_config import get_voice_messages_config

logger = logging.getLogger(__name__)

KIND = "voice"
FLAG = "voice_messages"
LABEL = "Voice message"
FALLBACK_TEXT = "Voice message (update FellowScript to play it)"
CONTENT_TYPE = "audio/mp4"
KEY_SUFFIX = ".m4a"

# Playback link printed by the moderation CLI: long enough to open and listen.
MODERATOR_URL_TTL_SECONDS = 600

# Both message tables carry the same attachment columns. Constants only: these
# names are the sole values ever interpolated into SQL below.
_TABLES = ("messages", "thread_messages")
_REPORT_TABLES = {"message": "messages", "thread_message": "thread_messages"}

_NO_OPEN_REPORT = (
    "NOT EXISTS (SELECT 1 FROM content_reports r WHERE r.content_id = m._id AND r.status = 'open')"
)


class VoiceRejected(Exception):
    """A voice send that must be refused. The message is an internal cause code,
    logged, never sent to the client."""


# -- send ---------------------------------------------------------------------

def prepare_send(sender_id: str, payload: dict) -> dict:
    """Validate a voice send and return the rebuilt ``attachment_meta``.

    Checks the flag (sender's state), refuses mentions and bounds the duration.
    Object-key ownership is ``send_guard.validate_attachment_key``'s job. The
    caller must also overwrite ``text`` with ``FALLBACK_TEXT``.

    Raises:
        VoiceRejected: For every refusal.
    """
    if not flags.is_enabled(FLAG, sender_id):
        raise VoiceRejected("flag_off")
    if payload.get("mentions"):
        raise VoiceRejected("mentions")
    meta = payload.get("attachment_meta")
    if not isinstance(meta, dict):
        raise VoiceRejected("bad_meta")
    duration = meta.get("duration_ms")
    if isinstance(duration, bool) or not isinstance(duration, int):
        raise VoiceRejected("bad_duration")
    cfg = get_voice_messages_config()
    if duration < cfg.min_duration_ms or duration > cfg.max_duration_ms + cfg.duration_tolerance_ms:
        raise VoiceRejected("duration_out_of_range")
    # A recorder that stops a moment late is clamped to the advertised maximum.
    return {"duration_ms": min(duration, cfg.max_duration_ms)}


# -- playback -----------------------------------------------------------------

def _canon(value) -> str | None:
    if not isinstance(value, str):
        return None
    try:
        return str(uuid.UUID(value))
    except ValueError:
        return None


class VoiceMessageManager(DBManager):
    """Resolves a fresh playback URL for one voice message the caller may read."""

    def __init__(self, user_id: str) -> None:
        super().__init__()
        self.user_id = _canon(user_id)

    def playback_url(self, message_id: str) -> "dict | None":
        """``{"id", "attachment_url", "expires_in"}`` for a live voice message
        (main chat or thread) that the history readers would show this user, or
        ``None`` for every denial. ``attachment_url`` is None when S3 is
        unconfigured or presigning fails. Read-only."""
        mid = _canon(message_id)
        if mid is None or self.user_id is None:
            return None
        try:
            key = self._main_chat_key(mid)
            if key is None:
                key = self._thread_key(mid)
        finally:
            self.conn.rollback()
        if key is None:
            return None
        return {"id": mid, "attachment_url": generate_download_url(key), "expires_in": DOWNLOAD_URL_TTL_SECONDS}

    def _main_chat_key(self, mid: str) -> str | None:
        self.cur.execute(
            "SELECT from_user::text, group_id::text, attachment_key FROM messages "
            "WHERE _id = %s::uuid AND attachment_kind = %s AND deleted_at IS NULL "
            "AND attachment_key IS NOT NULL AND from_user IS NOT NULL",
            (mid, KIND),
        )
        row = self.cur.fetchone()
        if not row:
            return None
        author, group_id, key = row[0].lower(), row[1], row[2]
        if group_id:
            return key if self._may_read_group(group_id, author) else None
        return key if self._may_read_dm(mid, author) else None

    def _thread_key(self, mid: str) -> str | None:
        self.cur.execute(
            "SELECT tm.from_user::text, t.group_id::text, tm.attachment_key "
            "FROM thread_messages tm JOIN threads t ON t._id = tm.thread_id "
            "WHERE tm._id = %s::uuid AND tm.attachment_kind = %s AND tm.deleted_at IS NULL "
            "AND tm.attachment_key IS NOT NULL AND tm.from_user IS NOT NULL",
            (mid, KIND),
        )
        row = self.cur.fetchone()
        if not row:
            return None
        author, group_id, key = row[0].lower(), row[1], row[2]
        return key if self._may_read_group(group_id, author) else None

    def _may_read_group(self, group_id: str, author: str) -> bool:
        """Current, non-suspended member, and the author is visible to them
        (current member, no block in either direction)."""
        from backend.interactions.groups import author_set
        from backend.interactions.send_guard import is_current_member

        if not is_current_member(self.cur, group_id, self.user_id):
            return False
        return author in author_set(self.cur, group_id, self.user_id)

    def _may_read_dm(self, mid: str, author: str) -> bool:
        """The caller is one of the two parties, still friends with the other
        and not blocked either way (the DM history gate), and not suspended."""
        self.cur.execute("SELECT user_id::text FROM message_recipients WHERE message_id = %s::uuid", (mid,))
        recipients = [r[0].lower() for r in self.cur.fetchall()]
        # A DM has exactly one recipient who is not the author. Anything else
        # (e.g. a row left behind by a deleted group) is not a DM.
        if len(recipients) != 1 or recipients[0] == author:
            return False
        recipient = recipients[0]
        if self.user_id == author:
            other = recipient
        elif self.user_id == recipient:
            other = author
        else:
            return False
        self.cur.execute(
            "SELECT 1 FROM users WHERE _id = %s::uuid AND suspended_at IS NULL", (self.user_id,)
        )
        if self.cur.fetchone() is None:
            return False
        from backend.interactions.send_guard import is_blocked_pair, is_friend

        return is_friend(self.cur, self.user_id, other) and not is_blocked_pair(self.cur, self.user_id, other)


# -- deletion and retention ---------------------------------------------------

def owned_key(author: str | None, key) -> bool:
    """True when ``key`` is an app-generated voice object that may be queued for
    deletion for this row. With a known author it must be under that author's
    prefix. With no author (account deleted; the key was validated against the
    sender when it was stored) it must have the voice key shape."""
    from backend.interactions.send_guard import validate_attachment_key

    if author:
        return validate_attachment_key(author, KIND, key)
    if not isinstance(key, str):
        return False
    parts = key.split("/")
    return (
        len(parts) == 3 and parts[0] == ATTACHMENT_KEY_PREFIX and _canon(parts[1]) is not None
        and validate_attachment_key(parts[1], KIND, key)
    )


def deletable_key(author: str | None, kind, key) -> bool:
    """The ownership rule for queueing any message attachment on delete: a voice
    key per ``owned_key`` (a held recording of a deleted account would otherwise
    be left in storage with no row pointing at it), every other kind only with a
    known author whose prefix it is under."""
    from backend.interactions.send_guard import validate_attachment_key

    if kind == KIND:
        return owned_key(author, key)
    return bool(author) and validate_attachment_key(author, kind, key)


def unreferenced_keys(cur, keys: list[str]) -> list[str]:
    """The keys that no row in either message table still points at."""
    wanted = list(dict.fromkeys(keys))
    if not wanted:
        return []
    cur.execute(
        "SELECT attachment_key FROM messages WHERE attachment_key = ANY(%s::text[]) "
        "UNION SELECT attachment_key FROM thread_messages WHERE attachment_key = ANY(%s::text[])",
        (wanted, wanted),
    )
    used = {r[0] for r in cur.fetchall()}
    return [k for k in wanted if k not in used]


def soft_delete_group_voice(cur, group_id: str) -> None:
    """Before a group row is deleted: soft-delete its main-chat voice rows.
    Main-chat rows outlive their group (``ON DELETE SET NULL``), so this is what
    makes the retention sweeper purge the recordings (after the evidence window,
    never while a report is open). ``deleted_by`` stays NULL, so no restore."""
    cur.execute(
        "UPDATE messages SET deleted_at = NOW() "
        "WHERE group_id = %s::uuid AND attachment_kind = %s AND deleted_at IS NULL",
        (group_id, KIND),
    )


def release_deleted_user_voice(cur, user_id: str) -> list[str]:
    """Before ``DELETE FROM users``, in the caller's transaction: release every
    voice object of the departing user, soft-deleted rows included.

    - No open report: the row loses its key (it stays, with no audio) and the
      key is returned for the outbox.
    - Open report: the row is soft-deleted and keeps its key. The report is
      detached from the departing account (``reported_user_id`` cascades with
      the user, which would delete the report and drop the hold).
    """
    keys: list[str] = []
    for table in _TABLES:
        cur.execute(
            f"UPDATE content_reports r SET reported_user_id = NULL FROM {table} m "
            "WHERE r.content_id = m._id AND r.status = 'open' "
            "AND m.from_user = %s::uuid AND m.attachment_kind = %s AND m.attachment_key IS NOT NULL",
            (user_id, KIND),
        )
        cur.execute(
            f"UPDATE {table} m SET deleted_at = COALESCE(m.deleted_at, NOW()) "
            "WHERE m.from_user = %s::uuid AND m.attachment_kind = %s AND m.attachment_key IS NOT NULL "
            f"AND NOT {_NO_OPEN_REPORT}",
            (user_id, KIND),
        )
        cur.execute(
            f"WITH old AS (SELECT m._id, m.attachment_key FROM {table} m "
            "WHERE m.from_user = %s::uuid AND m.attachment_kind = %s AND m.attachment_key IS NOT NULL "
            f"AND {_NO_OPEN_REPORT} FOR UPDATE OF m) "
            f"UPDATE {table} u SET attachment_key = NULL FROM old WHERE u._id = old._id "
            "RETURNING old.attachment_key",
            (user_id, KIND),
        )
        keys.extend(k for (k,) in cur.fetchall() if owned_key(str(user_id), k))
    return unreferenced_keys(cur, keys)


def queue_orphaned_voice(cur, limit: int) -> int:
    """Queue the recordings of deleted accounts that were held for a report
    which is no longer open (the retention sweeper and the moderation removers
    otherwise skip rows with no author). Returns the number of keys queued; the
    caller commits."""
    keys: list[str] = []
    for table in _TABLES:
        cur.execute(
            f"WITH old AS (SELECT m._id, m.attachment_key FROM {table} m "
            "WHERE m.attachment_kind = %s AND m.from_user IS NULL AND m.attachment_key IS NOT NULL "
            f"AND {_NO_OPEN_REPORT} LIMIT %s FOR UPDATE OF m SKIP LOCKED) "
            f"UPDATE {table} u SET attachment_key = NULL FROM old WHERE u._id = old._id "
            "RETURNING old.attachment_key",
            (KIND, limit),
        )
        keys.extend(k for (k,) in cur.fetchall() if owned_key(None, k))
    return enqueue_s3_deletes(cur, unreferenced_keys(cur, keys))


# -- moderation ---------------------------------------------------------------

def reported_voice_url(cur, content_type: str, content_id) -> str | None:
    """A short-lived playback URL for the voice message a report points at,
    soft-deleted rows included (moderation CLI only). None when the content is
    not a voice message with a stored object, or S3 is unconfigured."""
    table = _REPORT_TABLES.get(content_type)
    if table is None or not content_id:
        return None
    cur.execute(
        f"SELECT attachment_key FROM {table} WHERE _id = %s::uuid AND attachment_kind = %s",
        (str(content_id), KIND),
    )
    row = cur.fetchone()
    if not row or not row[0]:
        return None
    return generate_download_url(row[0], expires_in=MODERATOR_URL_TTL_SECONDS)
