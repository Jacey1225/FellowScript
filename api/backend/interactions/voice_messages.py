"""Voice messages: the ``voice`` attachment kind in DMs, group chats and group
threads (flag ``voice_messages``).

Wire contract (shared by web and iOS):

- ``attachment_kind`` ``voice``; the object is uploaded through the ordinary
  presigned upload with content type exactly ``audio/mp4`` (key suffix ``.m4a``).
- ``attachment_meta`` is ``{"duration_ms": int}`` plus an optional
  ``"waveform"``: exactly ``WAVEFORM_BARS`` integers 0..255. The server rebuilds
  it (``prepare_send``); a malformed waveform is dropped, never a rejection, and
  clients fall back to a decorative ring when it is absent.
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
- Thread and group deletion hard-delete thread rows, so a recording with an open
  report on such a row cannot stay attached to the row. ``hold_thread_voice``
  snapshots its key on the report (``content_reports.evidence_key``) in the same
  transaction and the key is not queued. The purge job re-evaluates:
  ``release_closed_report_keys`` queues a snapshot key once its report is no
  longer open and nothing else (row or other open report) uses it. There is no
  report-close hook.
- A report survives the deletion of its reporter or of the reported account when
  it protects a recording (``release_deleted_user_voice`` detaches the user).
- ``sweep_unsent_uploads`` (config ``voice_sweeper``, off by default) queues
  aged ``.m4a`` objects that no row and no open report uses.

``send_guard`` and ``message_delete`` import this module, and ``groups`` is
reached through ``send_guard``, so its imports of those are function-level.

Logs carry ids and counts only, never keys or URLs.
"""
from __future__ import annotations

import logging
import threading
import uuid
from datetime import datetime, timedelta, timezone

from botocore.exceptions import BotoCoreError, ClientError

from db import DBManager
from backend.interactions import flags
from backend.interactions.attachments import (
    ATTACHMENT_KEY_PREFIX, DOWNLOAD_URL_TTL_SECONDS, generate_download_url,
)
from backend.interactions.lifecycle import enqueue_s3_deletes
from backend.interactions.voice_messages_config import get_voice_messages_config, get_voice_sweeper_config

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


WAVEFORM_BARS = 48


def _sanitize_waveform(value) -> "list[int] | None":
    """The waveform when it is a list of exactly 48 ints in 0..255, else None."""
    if not isinstance(value, list) or len(value) != WAVEFORM_BARS:
        return None
    for v in value:
        if isinstance(v, bool) or not isinstance(v, int) or v < 0 or v > 255:
            return None
    return list(value)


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
    out = {"duration_ms": min(duration, cfg.max_duration_ms)}
    waveform = _sanitize_waveform(meta.get("waveform"))
    if waveform is not None:
        out["waveform"] = waveform
    return out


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
    # Reports that protect a recording must outlive either party. The reporter
    # column cascades too: detach it (the report stays, anonymous to the CLI).
    cur.execute(
        "UPDATE content_reports SET reported_user_id = NULL "
        "WHERE reported_user_id = %s::uuid AND evidence_key IS NOT NULL",
        (user_id,),
    )
    cur.execute(
        "UPDATE content_reports SET reporter_id = NULL "
        "WHERE reporter_id = %s::uuid AND (evidence_key IS NOT NULL OR status = 'open' AND ("
        "(content_type = 'message' AND EXISTS (SELECT 1 FROM messages m WHERE m._id = content_id "
        "AND m.attachment_kind = %s AND m.attachment_key IS NOT NULL)) OR "
        "(content_type = 'thread_message' AND EXISTS (SELECT 1 FROM thread_messages m WHERE m._id = content_id "
        "AND m.attachment_kind = %s AND m.attachment_key IS NOT NULL))))",
        (user_id, KIND, KIND),
    )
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


# -- hold against hard deletion (thread, group) -------------------------------

_HOLD_SELECT = (
    "SELECT r._id::text, m.from_user::text, m.attachment_key FROM thread_messages m "
    "JOIN threads t ON t._id = m.thread_id "
    "JOIN content_reports r ON r.content_id = m._id AND r.content_type = 'thread_message' "
    "AND r.status = 'open' "
    "WHERE m.attachment_kind = %s AND m.attachment_key IS NOT NULL AND "
)
_HOLD_BY = {"thread": "t._id = %s::uuid", "group": "t.group_id = %s::uuid"}


def hold_thread_voice(cur, *, thread_id: str | None = None, group_id: str | None = None) -> set[str]:
    """Before a thread (or every thread of a group) is hard-deleted, in the
    caller's transaction: for each voice thread message that has an open
    report, snapshot its key on the report and return those keys. The caller
    must NOT queue them. Keys that fail the ownership rule are neither held nor
    returned (they are never queued anyway)."""
    if (thread_id is None) == (group_id is None):
        raise ValueError("exactly one of thread_id, group_id")
    by, value = ("thread", thread_id) if thread_id else ("group", group_id)
    cur.execute(_HOLD_SELECT + _HOLD_BY[by] + " FOR UPDATE OF r", (KIND, value))
    held: set[str] = set()
    for report_id, author, key in cur.fetchall():
        if not owned_key(author, key):
            continue
        cur.execute("UPDATE content_reports SET evidence_key = %s WHERE _id = %s::uuid", (key, report_id))
        held.add(key)
    return held


def _held_by_open_report(cur, keys: list[str]) -> set[str]:
    cur.execute(
        "SELECT evidence_key FROM content_reports WHERE evidence_key = ANY(%s::text[]) AND status = 'open'",
        (keys,),
    )
    return {r[0] for r in cur.fetchall()}


def release_closed_report_keys(cur, limit: int) -> int:
    """The purge job's re-evaluation of held keys: a snapshot key whose report
    is no longer open is cleared from the report and queued, unless a row or
    another open report still uses it (then the later release handles it).
    Returns the number of keys queued; the caller commits."""
    cur.execute(
        "WITH done AS (SELECT r._id, r.evidence_key FROM content_reports r "
        "WHERE r.evidence_key IS NOT NULL AND r.status <> 'open' "
        "ORDER BY r.created_at LIMIT %s FOR UPDATE OF r SKIP LOCKED) "
        "UPDATE content_reports u SET evidence_key = NULL FROM done WHERE u._id = done._id "
        "RETURNING done.evidence_key",
        (limit,),
    )
    keys = [k for (k,) in cur.fetchall() if owned_key(None, k)]
    if not keys:
        return 0
    held = _held_by_open_report(cur, keys)
    return enqueue_s3_deletes(cur, unreferenced_keys(cur, [k for k in keys if k not in held]))


# -- unsent-upload sweeper ----------------------------------------------------

SWEEP_PAGE_SIZE = 500
_DENIED_CODES = frozenset({"AccessDenied", "403", "Forbidden", "AllAccessDisabled"})
_sweep_lock = threading.Lock()
_sweep_continuation: str | None = None


def reset_sweeper_for_tests() -> None:
    global _sweep_continuation
    with _sweep_lock:
        _sweep_continuation = None


def _list_page(prefix: str, token: str | None, max_keys: int):
    from backend.interactions import attachments

    attachments.validate_attachment_config()
    kwargs = {"Bucket": attachments.S3_BUCKET_NAME, "Prefix": prefix, "MaxKeys": max_keys}
    if token:
        kwargs["ContinuationToken"] = token
    response = attachments._client().list_objects_v2(**kwargs)
    return response.get("Contents", []), response.get("NextContinuationToken")


def _sweep_candidates(cur, keys: list[str]) -> list[str]:
    """Of aged voice-shaped keys: the ones no row and no report snapshot uses."""
    keys = unreferenced_keys(cur, keys)
    if not keys:
        return []
    cur.execute(
        "SELECT evidence_key FROM content_reports WHERE evidence_key = ANY(%s::text[])", (keys,)
    )
    held = {r[0] for r in cur.fetchall()}
    return [k for k in keys if k not in held]


def sweep_unsent_uploads(list_fn=None, *, now: datetime | None = None) -> dict:
    """One bounded pass over ``attachments/``: queue (outbox only, never delete)
    voice-shaped ``.m4a`` objects older than ``min_age_hours`` that no message
    row, thread row or report snapshot references (an upload that was never sent).

    ``list_fn(prefix, token, max_keys) -> (objects, next_token)`` is injectable;
    each object is ``{"Key", "LastModified"}``. Returns ``{"examined", "orphans",
    "enqueued", "list_denied", "failed", "disabled"}``. Does nothing (and never
    lists) while ``voice_sweeper.enabled`` is false. At most ``batch_size`` keys are
    queued and ``max_keys_per_run`` examined per run; the continuation token is
    kept in process so runs walk the whole prefix."""
    global _sweep_continuation
    cfg = get_voice_sweeper_config()
    counts = {"examined": 0, "orphans": 0, "enqueued": 0, "list_denied": 0, "failed": 0, "disabled": 0}
    if not cfg.enabled:
        counts["disabled"] = 1
        return counts
    if list_fn is None:
        from backend.interactions import attachments

        if not attachments.S3_BUCKET_NAME:
            return counts
        list_fn = _list_page
    cutoff = (now or datetime.now(timezone.utc)) - timedelta(hours=cfg.min_age_hours)
    with _sweep_lock:
        token = _sweep_continuation
    budget = cfg.max_keys_per_run
    room = cfg.batch_size
    db = None
    try:
        while budget > 0 and room > 0:
            try:
                objects, token = list_fn(ATTACHMENT_KEY_PREFIX + "/", token, min(SWEEP_PAGE_SIZE, budget))
            except ClientError as e:
                code = str((e.response or {}).get("Error", {}).get("Code", ""))
                if code in _DENIED_CODES:
                    counts["list_denied"] += 1
                    token = None
                else:
                    counts["failed"] += 1
                break
            except BotoCoreError:
                counts["failed"] += 1
                break
            except Exception as e:  # noqa: BLE001 - AttachmentConfigError and any lister failure
                counts["failed"] += 1
                logger.warning("VOICE_SWEEP list failed: %s", type(e).__name__)
                break
            budget -= max(len(objects), 1)
            counts["examined"] += len(objects)
            old = [
                o["Key"] for o in objects
                if isinstance(o.get("Key"), str) and o["Key"].endswith(KEY_SUFFIX)
                and ".." not in o["Key"] and owned_key(None, o["Key"]) and o["LastModified"] < cutoff
            ]
            if old:
                if db is None:
                    db = DBManager()
                try:
                    orphans = _sweep_candidates(db.cur, old)[:room]
                    counts["orphans"] += len(orphans)
                    counts["enqueued"] += enqueue_s3_deletes(db.cur, orphans)
                    db.conn.commit()
                    room -= len(orphans)
                except Exception:  # noqa: BLE001 - one bad page must not stop the job
                    db.conn.rollback()
                    counts["failed"] += 1
            if token is None:
                break
    finally:
        if db is not None:
            db.close()
    with _sweep_lock:
        _sweep_continuation = token
    if counts["list_denied"]:
        from backend.interactions import s3_outbox

        s3_outbox._log_denied_once_per_day({ATTACHMENT_KEY_PREFIX})
    if counts["list_denied"] or counts["failed"]:
        logger.warning(
            "VOICE_SWEEP partial: examined=%d orphans=%d enqueued=%d list_denied=%d failed=%d",
            counts["examined"], counts["orphans"], counts["enqueued"], counts["list_denied"], counts["failed"],
        )
    elif counts["enqueued"]:
        logger.info("VOICE_SWEEP examined=%d enqueued=%d", counts["examined"], counts["enqueued"])
    return counts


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
    key = row[0] if row else None
    if not key:
        # The row may be gone (thread or group deleted): use the snapshot key.
        cur.execute(
            "SELECT evidence_key FROM content_reports WHERE content_type = %s AND content_id = %s::uuid "
            "AND evidence_key IS NOT NULL LIMIT 1",
            (content_type, str(content_id)),
        )
        row = cur.fetchone()
        key = row[0] if row else None
    if not key:
        return None
    return generate_download_url(key, expires_in=MODERATOR_URL_TTL_SECONDS)
