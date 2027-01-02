"""Autosave support and the lifecycle of a new note.

A note created with ``announce_later`` stays unannounced (no activity, no friend
notification) until its creator finalizes it, or the cleanup does. Finalizing or
cleaning up a note that is still empty removes it instead.

Like the live rooms, ``finalize`` and ``cleanup`` run to completion on the event
loop, so the empty check and the delete cannot interleave with a live edit or a
PUT. Logs carry ids and error types only.
"""
from __future__ import annotations

import asyncio
import logging
import math
import time
from collections import deque

from backend.interactions import collab_doc as cdoc
from backend.interactions import collab_store as store
from backend.interactions.activity import NOTE_CREATED, ActivityManager
from backend.interactions.collab_html import html_to_runs, plain_text
from backend.interactions.collab_notes import Room, manager as live_notes

logger = logging.getLogger(__name__)

FLAG = "note_autosave"

# Autosave writes per user per minute. The character budget bounds the content
# scan (about 15 ms per 1,000 characters). Only requests that carry
# base_revision or client_key count, so released apps are never limited.
WRITE_WINDOW_SECONDS = 60.0
MAX_WRITES_PER_WINDOW = 40
MAX_CHARS_PER_WINDOW = 1_200_000

CLEANUP_INTERVAL_SECONDS = 300.0
ANNOUNCE_IDLE_SECONDS = 15 * 60        # unannounced with content: announce
DELETE_EMPTY_IDLE_SECONDS = 24 * 3600  # still empty: remove (the creator may be offline)

_writes: dict[str, deque[tuple[float, int]]] = {}


def retry_after(user_id: str, chars: int) -> int | None:
    """Count one autosave write of ``chars``; seconds to wait if over the limit."""
    now = time.monotonic()
    window = _writes.setdefault(user_id, deque())
    while window and now - window[0][0] >= WRITE_WINDOW_SECONDS:
        window.popleft()
    if window and (len(window) >= MAX_WRITES_PER_WINDOW
                   or sum(n for _, n in window) + chars > MAX_CHARS_PER_WINDOW):
        return max(1, math.ceil(WRITE_WINDOW_SECONDS - (now - window[0][0])))
    window.append((now, chars))
    return None


def sync_live_copy(note_id: str) -> None:
    """Write a live room's pending edits to ``notes`` so its revision is current."""
    room = live_notes.rooms.get(note_id)
    if room is not None and (room.dirty_since is not None or room.pending_at is not None):
        room.materialize()


def _is_empty(note_id: str) -> bool:
    """No title, body, verses or replies, judged on the live document if any."""
    room = live_notes.rooms.get(note_id)
    with store.tx() as cur:
        cur.execute("SELECT 1 FROM notes WHERE parent_note_id = %s LIMIT 1", (note_id,))
        if cur.fetchone():
            return False
        has_state = store.has_state(cur, note_id)
        note = store.load_note(cur, note_id)
        verses = store.note_verses(cur, note_id)
    if room is None and has_state:
        room = Room(note_id)
    if room is not None:
        title, body, verses = room.title, room.body_text, room.verse_keys
    else:
        title, html = store.open_note_content(note_id, note)
        body = plain_text(html_to_runs(html))
    # "Untitled" is what clients and materialization store for an empty title,
    # and a live document seeded from such a note carries it too.
    return title.strip() in ("", "Untitled") and not body.strip() and not verses


def _announce(note_id: str, owner_id: str) -> None:
    """Record the creation, at most once."""
    with store.tx() as cur:
        cur.execute("UPDATE notes SET unannounced_at = NULL WHERE _id = %s AND unannounced_at IS NOT NULL",
                    (note_id,))
        claimed = cur.rowcount == 1
    if not claimed:
        return
    activity = ActivityManager()
    try:
        activity.record_activity(owner_id, NOTE_CREATED)
    except Exception as e:  # noqa: BLE001 - never fails the caller
        logger.error("Failed to record activity for %s: %s", owner_id, type(e).__name__)
    finally:
        activity.close()


def _delete_unannounced(note_id: str) -> None:
    with store.tx() as cur:
        cur.execute("DELETE FROM notes WHERE _id = %s AND unannounced_at IS NOT NULL", (note_id,))
    live_notes.drop(note_id)  # anyone still inside gets 4404


def finalize(user_id: str, note_id: str) -> str:
    """The creator is done with a new note.

    ``"deleted"``: still unannounced and empty, so removed. ``"announced"``:
    announced now. ``"kept"``: nothing to do. ``"gone"``: no such note of this
    user (missing and someone else's are the same answer).
    """
    with store.tx() as cur:
        cur.execute("SELECT unannounced_at IS NOT NULL FROM notes WHERE _id = %s AND user_id = %s",
                    (note_id, user_id))
        row = cur.fetchone()
        if row is None:
            return "gone"
        if not row[0]:
            return "kept"
    sync_live_copy(note_id)
    if _is_empty(note_id):
        _delete_unannounced(note_id)
        return "deleted"
    _announce(note_id, user_id)
    return "announced"


def cleanup() -> None:
    """Finish new notes whose client never finalized them."""
    for user_id, window in list(_writes.items()):
        if not window or time.monotonic() - window[-1][0] >= WRITE_WINDOW_SECONDS:
            del _writes[user_id]
    with store.tx() as cur:
        cur.execute(
            "SELECT n._id::text, n.user_id::text, EXTRACT(EPOCH FROM NOW() - "
            "GREATEST(n.unannounced_at, COALESCE(c.updated_at, n.unannounced_at))) "
            "FROM notes n LEFT JOIN note_crdt c ON c._id = n._id WHERE n.unannounced_at IS NOT NULL"
        )
        rows = cur.fetchall()
    for note_id, user_id, idle in rows:
        room = live_notes.rooms.get(note_id)
        if idle < ANNOUNCE_IDLE_SECONDS or (room is not None and room.conns):
            continue
        try:
            if not _is_empty(note_id):
                _announce(note_id, user_id)
            elif idle >= DELETE_EMPTY_IDLE_SECONDS:
                _delete_unannounced(note_id)
        except Exception as e:  # noqa: BLE001 - one bad note must not stop the rest
            logger.error("new note cleanup failed note=%s error=%s", note_id, type(e).__name__)


async def cleanup_forever() -> None:
    while True:
        await asyncio.sleep(CLEANUP_INTERVAL_SECONDS)
        try:
            cleanup()
        except Exception as e:  # noqa: BLE001
            logger.error("new note cleanup failed error=%s", type(e).__name__)
