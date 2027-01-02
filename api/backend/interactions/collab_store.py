"""SQL for live note editing. One long-lived connection: every caller runs on
the event loop thread and never awaits inside a transaction, so transactions
cannot interleave. Note content is sealed/opened only through content_store."""
from __future__ import annotations

import base64
import logging
import uuid
from contextlib import contextmanager
from datetime import datetime

import psycopg2 as sql

from backend import content_store
from db import DBManager

logger = logging.getLogger(__name__)

_db: DBManager | None = None


def close() -> None:
    global _db
    if _db is not None:
        try:
            _db.close()
        except sql.Error:
            pass
        _db = None


@contextmanager
def tx():
    """A cursor in one transaction: commit on success, roll back on any error."""
    global _db
    if _db is None or _db.conn.closed:
        _db = DBManager()
    db = _db
    try:
        # A lock held by a threadpool request must not stall the event loop.
        db.cur.execute("SET LOCAL lock_timeout = '3s'")
        yield db.cur
        db.conn.commit()
    except BaseException as e:
        try:
            db.conn.rollback()
        except sql.Error:
            close()
        if isinstance(e, (sql.OperationalError, sql.InterfaceError)):
            close()
        raise


# -- note and access ---------------------------------------------------------

def load_note(cur, note_id: str, *, lock: bool = False) -> dict | None:
    cur.execute(
        "SELECT user_id::text, group_id::text, is_reply, public, title, text FROM notes WHERE _id = %s"
        + (" FOR UPDATE" if lock else ""),
        (note_id,),
    )
    row = cur.fetchone()
    if row is None:
        return None
    return {"owner": row[0], "group_id": row[1], "is_reply": bool(row[2]), "public": bool(row[3]),
            "title": row[4], "text": row[5]}


def open_note_content(note_id: str, note: dict) -> tuple[str, str]:
    """``(title, html)`` in plaintext (raises ContentDecryptError: fail closed)."""
    return (content_store.open_(note_id, content_store.F_NOTE_TITLE, note["title"]) or "",
            content_store.open_(note_id, content_store.F_NOTE_TEXT, note["text"]) or "")


def note_verses(cur, note_id: str) -> list[tuple[str, str, str]]:
    cur.execute(
        "SELECT book, chapter::text, verse::text FROM note_verses WHERE note_id = %s ORDER BY position",
        (note_id,),
    )
    return [(r[0], r[1], r[2]) for r in cur.fetchall()]


def group_members(cur, group_id: str | None) -> set[str]:
    if not group_id:
        return set()
    cur.execute("SELECT users FROM groups WHERE _id = %s", (group_id,))
    row = cur.fetchone()
    return set(row[0] or []) if row else set()


def live_sessions(cur, token_hashes: list[str]) -> set[tuple[str, str]]:
    cur.execute(
        "SELECT token_hash, user_id::text FROM sessions WHERE token_hash = ANY(%s) AND expires_at > NOW()",
        (token_hashes,),
    )
    return {(r[0], r[1]) for r in cur.fetchall()}


def set_public(cur, note_id: str, public: bool) -> None:
    cur.execute("UPDATE notes SET public = %s, timestamp = %s WHERE _id = %s",
                (public, datetime.now(), note_id))


def set_sharing(cur, note_id: str, public: bool, group_id: str | None) -> None:
    cur.execute("UPDATE notes SET public = %s, group_id = %s WHERE _id = %s", (public, group_id, note_id))


def profiles(cur, user_ids: list[str]) -> dict[str, tuple[str, str | None]]:
    """``{user_id: (username, profile_photo_key)}`` for the presence list."""
    cur.execute("SELECT _id::text, username, profile_photo_key FROM users WHERE _id = ANY(%s::uuid[])",
                (user_ids,))
    return {r[0]: (r[1] or "", r[2]) for r in cur.fetchall()}


def blocked_pairs(cur, user_ids: list[str]) -> set[tuple[str, str]]:
    """Pairs among ``user_ids`` with a block in either direction, both ways round."""
    cur.execute(
        "SELECT blocker_id::text, blocked_id::text FROM blocked_users "
        "WHERE blocker_id = ANY(%s::uuid[]) AND blocked_id = ANY(%s::uuid[])",
        (user_ids, user_ids),
    )
    rows = cur.fetchall()
    return {(a, b) for a, b in rows} | {(b, a) for a, b in rows}


# -- CRDT state --------------------------------------------------------------

def _seal(note_id: str, field: str, data: bytes) -> str:
    return content_store.seal(note_id, field, base64.b64encode(data).decode("ascii"))


def _open(note_id: str, field: str, stored: str) -> bytes:
    return base64.b64decode(content_store.open_(note_id, field, stored))


def has_state(cur, note_id: str) -> bool:
    cur.execute("SELECT 1 FROM note_crdt WHERE _id = %s", (note_id,))
    return cur.fetchone() is not None


def load_state(cur, note_id: str) -> dict | None:
    cur.execute(
        "SELECT epoch, server_client_id, snapshot, dirty, filter_pending FROM note_crdt WHERE _id = %s",
        (note_id,),
    )
    row = cur.fetchone()
    if row is None:
        return None
    epoch, client_id, snapshot, dirty, pending = row
    cur.execute("SELECT _id::text, payload FROM note_crdt_updates WHERE note_id = %s ORDER BY seq", (note_id,))
    # A snapshot's AAD row id is the note id; an update's is its own row id.
    updates = [_open(rid, content_store.F_NOTE_CRDT_UPDATE, payload) for rid, payload in cur.fetchall()]
    return {"epoch": epoch, "server_client_id": client_id, "dirty": dirty, "filter_pending": pending,
            "snapshot": _open(note_id, content_store.F_NOTE_CRDT_SNAPSHOT, snapshot), "updates": updates}


def create_state(cur, note_id: str, epoch: str, client_id: int, snapshot: bytes) -> None:
    cur.execute(
        "INSERT INTO note_crdt (_id, epoch, server_client_id, snapshot) VALUES (%s, %s, %s, %s)",
        (note_id, epoch, client_id, _seal(note_id, content_store.F_NOTE_CRDT_SNAPSHOT, snapshot)),
    )


def delete_state(cur, note_id: str) -> None:
    cur.execute("DELETE FROM note_crdt WHERE _id = %s", (note_id,))


def append_update(cur, note_id: str, update: bytes, *, filter_pending: bool | None = None) -> None:
    row_id = str(uuid.uuid4())
    cur.execute(
        "INSERT INTO note_crdt_updates (_id, note_id, payload) VALUES (%s, %s, %s)",
        (row_id, note_id, _seal(row_id, content_store.F_NOTE_CRDT_UPDATE, update)),
    )
    cur.execute(
        "UPDATE note_crdt SET dirty = TRUE, updated_at = NOW(), "
        "filter_pending = COALESCE(%s, filter_pending) WHERE _id = %s",
        (filter_pending, note_id),
    )
    if cur.rowcount != 1:
        raise sql.DatabaseError("live note state is gone")


def compact(cur, note_id: str, snapshot: bytes) -> None:
    cur.execute("UPDATE note_crdt SET snapshot = %s WHERE _id = %s",
                (_seal(note_id, content_store.F_NOTE_CRDT_SNAPSHOT, snapshot), note_id))
    cur.execute("DELETE FROM note_crdt_updates WHERE note_id = %s", (note_id,))


def write_materialized(cur, note_id: str, title: str, html: str, verses: list) -> None:
    """The server-materialized copy old clients, search, previews and AI read."""
    cur.execute(
        "UPDATE notes SET title = %s, text = %s, timestamp = %s, revision = revision + 1 WHERE _id = %s",
        (content_store.seal(note_id, content_store.F_NOTE_TITLE, title or "Untitled"),
         content_store.seal(note_id, content_store.F_NOTE_TEXT, html), datetime.now(), note_id),
    )
    if note_verses(cur, note_id) != verses:
        cur.execute("DELETE FROM note_verses WHERE note_id = %s", (note_id,))
        for position, (book, chapter, verse) in enumerate(verses):
            cur.execute(
                "INSERT INTO note_verses (note_id, position, book, chapter, verse) VALUES (%s, %s, %s, %s, %s)",
                (note_id, position, book, chapter, verse),
            )
    cur.execute("UPDATE note_crdt SET dirty = FALSE, filter_pending = FALSE WHERE _id = %s", (note_id,))


def dirty_note_ids(cur) -> list[str]:
    cur.execute("SELECT _id::text FROM note_crdt WHERE dirty")
    return [r[0] for r in cur.fetchall()]


# -- edits a client without live editing would overwrite ------------------------

def set_live_edited(cur, note_id: str, value: bool) -> None:
    cur.execute("UPDATE note_crdt SET live_edited = %s WHERE _id = %s", (value, note_id))


def take_live_edited(cur, note_id: str) -> bool:
    """True once per burst of live edits: reads and clears the mark."""
    cur.execute("UPDATE note_crdt SET live_edited = FALSE WHERE _id = %s AND live_edited RETURNING 1", (note_id,))
    return cur.fetchone() is not None


def insert_conflict_copy(cur, note: dict, title: str, html: str, verses: list) -> str:
    """A view-only note for the same owner and group. No activity is recorded and
    it does not count against the weekly limit."""
    copy_id = str(uuid.uuid4())
    now = datetime.now()
    cur.execute(
        "INSERT INTO notes (_id, user_id, title, text, public, group_id, is_reply, timestamp, created_at, "
        "conflict_copy) VALUES (%s, %s, %s, %s, FALSE, %s, FALSE, %s, %s, TRUE)",
        (copy_id, note["owner"], content_store.seal(copy_id, content_store.F_NOTE_TITLE, title),
         content_store.seal(copy_id, content_store.F_NOTE_TEXT, html), note["group_id"], now, now),
    )
    for position, (book, chapter, verse) in enumerate(verses):
        cur.execute(
            "INSERT INTO note_verses (note_id, position, book, chapter, verse) VALUES (%s, %s, %s, %s, %s)",
            (copy_id, position, book, chapter, verse),
        )
    return copy_id


# -- client ids and activity ---------------------------------------------------

def client_owner(cur, note_id: str, client_id: int) -> str | None:
    cur.execute("SELECT user_id::text FROM note_crdt_clients WHERE note_id = %s AND client_id = %s",
                (note_id, client_id))
    row = cur.fetchone()
    return row[0] if row else None


def is_unannounced(cur, note_id: str) -> bool:
    cur.execute("SELECT unannounced_at IS NOT NULL FROM notes WHERE _id = %s", (note_id,))
    row = cur.fetchone()
    return bool(row and row[0])


def bind_client(cur, note_id: str, client_id: int, user_id: str) -> None:
    cur.execute(
        "INSERT INTO note_crdt_clients (note_id, client_id, user_id) VALUES (%s, %s, %s) "
        "ON CONFLICT (note_id, client_id) DO NOTHING",
        (note_id, client_id, user_id),
    )


def claim_activity(cur, note_id: str, user_id: str, window_seconds: int) -> bool:
    """True at most once per editor per note per window."""
    cur.execute(
        "INSERT INTO note_crdt_editors (note_id, user_id) VALUES (%s, %s) "
        "ON CONFLICT (note_id, user_id) DO UPDATE SET last_activity_at = NOW() "
        "WHERE note_crdt_editors.last_activity_at < NOW() - make_interval(secs => %s) "
        "RETURNING 1",
        (note_id, user_id, window_seconds),
    )
    return cur.fetchone() is not None
