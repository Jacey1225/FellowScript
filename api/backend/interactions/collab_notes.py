"""Live note rooms: the wire protocol of docs/architecture/collab-notes-protocol.md.

Rooms are in memory (one uvicorn process). Everything that touches a room, its
documents or the database is a plain function that runs to completion on the
event loop, so message handling, the sweep and the legacy PUT never interleave
and no locks are needed. Only socket reads and writes await.

Permission is read from the database on every write and before every delivery,
and by the sweep for idle sockets, so revocation needs no hook in the code that
removes members, deletes notes or ends sessions.

Logs carry ids and error types only, never note content.
"""
from __future__ import annotations

import asyncio
import base64
import hashlib
import hmac
import json
import logging
import secrets
import time
import uuid

from fastapi import WebSocket, WebSocketDisconnect

from backend.auth.sessions import _hash_token
from backend.interactions import collab_config as cfg
from backend.interactions import collab_doc as cdoc
from backend.interactions import collab_store as store
from backend.interactions import collab_wire as wire
from backend.interactions import flags
from backend.interactions import testflight
from backend.interactions.activity import NOTE_EDITED, ActivityManager
from backend.interactions.attachments import generate_download_url
from backend.interactions.collab_html import html_to_runs, plain_text
from backend.moderation.content_filter import ContentRejected, rejection_message
from backend.subscription.limits import LimitsManager, check_note_chars
from schemas.subscription import FREE_NOTE_CHAR_LIMIT

logger = logging.getLogger(__name__)

FLAG = "live_notes"

CLOSE_NORMAL = 1000
CLOSE_RETRY = 1012
CLOSE_SESSION = 4401
CLOSE_UNAVAILABLE = 4404
CLOSE_TIMEOUT = 4408
CLOSE_RESYNC = 4409
CLOSE_TOO_LARGE = 4413
CLOSE_VERSION = 4426
CLOSE_RATE = 4429

_MESSAGES = {
    "cap": "This note is over your character limit. Shorten it to save.",
    "view_only": "You can view this note but not edit it.",
    "too_large": "That change is too large to save.",
    "rate": "Changes are arriving too fast. Retrying.",
    "gap": "This change could not be synced.",
    "invalid": "This change could not be saved.",
}


# Keys the presence refs: stable while the process runs, not linkable to a user id.
_REF_KEY = secrets.token_bytes(32)


def presence_ref(note_id: str, user_id: str) -> str:
    return hmac.new(_REF_KEY, f"{note_id}|{user_id}".encode(), hashlib.sha256).hexdigest()[:24]


class Refused(Exception):
    def __init__(self, code: str, message: str | None = None):
        super().__init__(code)
        self.code = code
        self.message = message or _MESSAGES[code]


class Connection:
    def __init__(self, ws: WebSocket, user_id: str, token: str):
        self.ws = ws
        self.user_id = user_id
        self.token_hash = _hash_token(token)
        self.client_id: int | None = None
        self.ready = False  # welcomed: nothing else may be sent before that
        self.mode = "view"
        self.closed = False
        self.queue: asyncio.Queue = asyncio.Queue()
        self.queued_bytes = 0
        self.last_received = self.last_ping = time.monotonic()
        self.tokens = float(cfg.MESSAGE_BURST)
        self.refilled = time.monotonic()
        self.over_rate = 0
        self.presence_sent: tuple | None = None

    def send(self, message: dict) -> None:
        if self.closed:
            return
        frame = json.dumps(message, separators=(",", ":"))
        if self.queue.qsize() >= cfg.MAX_QUEUED_FRAMES \
                or (self.queued_bytes and self.queued_bytes + len(frame) > cfg.MAX_QUEUED_BYTES):
            self.close(CLOSE_RETRY)  # a reader this far behind resyncs on reconnect
            return
        self.queued_bytes += len(frame)
        self.queue.put_nowait(frame)

    def close(self, code: int) -> None:
        if not self.closed:
            self.closed = True
            self.queue.put_nowait(code)

    def allow(self) -> bool:
        now = time.monotonic()
        self.tokens = min(cfg.MESSAGE_BURST, self.tokens + (now - self.refilled) * cfg.MESSAGES_PER_SECOND)
        self.refilled = now
        if self.tokens < 1:
            self.over_rate += 1
            return False
        self.tokens -= 1
        self.over_rate = 0
        return True

    async def writer(self) -> None:
        while True:
            item = await self.queue.get()
            if isinstance(item, int):
                await asyncio.wait_for(self.ws.close(code=item), cfg.SEND_TIMEOUT_SECONDS)
                return
            await asyncio.wait_for(self.ws.send_text(item), cfg.SEND_TIMEOUT_SECONDS)
            self.queued_bytes -= len(item)


class Room:
    """One note's live document and the sockets on it.

    ``doc`` is the committed state. Every change is first made on ``shadow``,
    validated, committed, and only then applied to ``doc``; a refusal or failure
    rebuilds ``shadow`` from ``doc``.
    """

    def __init__(self, note_id: str):
        self.note_id = note_id
        self.conns: list[Connection] = []
        self.owner: str | None = None
        self.public = False
        with store.tx() as cur:
            note = store.load_note(cur, note_id, lock=True)
            if note is None:
                raise LookupError(note_id)
            self.owner, self.public = note["owner"], note["public"]
            state = store.load_state(cur, note_id)
            if state is None:
                # Seeded once, by the server, under the note row lock.
                title, html = store.open_note_content(note_id, note)
                client_id = cdoc.new_client_id()
                doc = cdoc.new_doc(client_id)
                cdoc.seed(doc, html, title, store.note_verses(cur, note_id))
                state = {"epoch": uuid.uuid4().hex, "server_client_id": client_id,
                         "snapshot": doc.get_update(), "updates": [], "dirty": False,
                         "filter_pending": False}
                store.create_state(cur, note_id, state["epoch"], client_id, state["snapshot"])
        self.epoch = state["epoch"]
        self.server_client_id = state["server_client_id"]
        self.doc = cdoc.new_doc(self.server_client_id)
        self.doc.apply_update(state["snapshot"])
        for update in state["updates"]:
            self.doc.apply_update(update)
        self.update_count = len(state["updates"])
        self.update_bytes = sum(map(len, state["updates"]))
        self.state_bytes = len(self.doc.get_update())
        self.dirty_since = time.monotonic() if state["dirty"] else None
        self.last_change = time.monotonic()
        # A flagged word was let through while being typed: when, and by whom.
        self.pending_at: float | None = 0.0 if state["filter_pending"] else None
        self.pending_conn: Connection | None = None
        self.settle_due = False
        self.last_access_check = 0.0
        # Who is shown as here, in join order: user id -> when their last
        # socket went (None while they have one).
        self.present: dict[str, float | None] = {}
        self.last_presence = 0.0
        self._rebuild_shadow()
        self._cache()

    # -- document ------------------------------------------------------------

    def _rebuild_shadow(self) -> None:
        self.shadow = cdoc.new_doc(self.server_client_id)
        self.shadow.apply_update(self.doc.get_update())

    def _cache(self) -> None:
        runs = cdoc.body_runs(self.doc)
        self.body_text = plain_text(runs)
        self.title = cdoc.title_str(self.doc)
        self.html_len = len(cdoc.render(runs))
        self.verse_keys = set(cdoc.verses_map(self.doc))

    def _change_shadow(self, change) -> bytes | None:
        """Run ``change(shadow)``; return the update it actually integrated.
        Structs whose dependencies are missing are held pending by pycrdt and
        are never part of it."""
        events: list[bytes] = []
        subscription = self.shadow.observe(lambda event: events.append(event.update))
        try:
            change(self.shadow)
        finally:
            self.shadow.unobserve(subscription)
        if not events:
            return None
        if len(events) == 1:
            return events[0]
        merged = cdoc.new_doc()
        merged.apply_update(self.doc.get_update())
        before = merged.get_state()
        for event in events:
            merged.apply_update(event)
        return merged.get_update(before)

    def _commit(self, cur, delta: bytes, **kwargs) -> None:
        store.append_update(cur, self.note_id, delta, **kwargs)

    def _adopt(self, delta: bytes, sender: Connection | None) -> None:
        """Apply a committed change to the live document and fan it out."""
        self.doc.apply_update(delta)
        now = time.monotonic()
        self.dirty_since = self.dirty_since or now
        self.last_change = now
        self.update_count += 1
        self.update_bytes += len(delta)
        self.state_bytes += len(delta)
        self._cache()
        self.deliver({"t": "update", "u": cdoc.b64(delta)}, exclude=sender)

    def server_edit(self, change, *, filter_pending: bool | None = None) -> bool:
        """Commit a server-made change; False when it changed nothing."""
        try:
            delta = self._change_shadow(change)
            if delta is None:
                return False
            with store.tx() as cur:
                self._commit(cur, delta, filter_pending=filter_pending)
        except BaseException:
            self._rebuild_shadow()
            raise
        self._adopt(delta, None)
        return True

    def keep_conflict_copy(self, html: str, title: str, verses: list) -> None:
        """Before a whole-note save from a client without live editing: if live
        edits would be overwritten, save them as a separate note of the owner.
        One transaction; raises (changing nothing) if the copy cannot be saved."""
        live_title = self.title or "Untitled"
        live_html = cdoc.render(cdoc.body_runs(self.doc))
        live_verses = cdoc.verse_rows(self.doc)
        same = (live_title == (cdoc._clean_title(title) or "Untitled")
                and live_html == cdoc.render(html_to_runs(html))
                and live_verses == list(dict.fromkeys(verses)))
        with store.tx() as cur:
            note = store.load_note(cur, self.note_id, lock=True)
            if note is None or not store.take_live_edited(cur, self.note_id) or same:
                return
            suffix = " (saved live version)"
            store.insert_conflict_copy(cur, note, live_title[:cdoc.MAX_TITLE_CHARS - len(suffix)] + suffix,
                                       live_html, live_verses)

    # -- access ----------------------------------------------------------------

    def refresh_access(self) -> None:
        """Close or downgrade sockets according to the database as it is now."""
        self.last_access_check = time.monotonic()
        live = [c for c in self.conns if not c.closed]
        if not live:
            return
        with store.tx() as cur:
            note = store.load_note(cur, self.note_id)
            members = store.group_members(cur, note and note["group_id"])
            sessions = store.live_sessions(cur, [c.token_hash for c in live])
            verified = testflight.verified_hashes(cur, [c.token_hash for c in live])
            has_state = note is not None and store.has_state(cur, self.note_id)
        available = bool(has_state and note["group_id"] and not note["is_reply"])
        public_changed = available and note["public"] != self.public
        if available:
            self.owner, self.public = note["owner"], note["public"]
        revoked: set[str] = set()
        for conn in live:
            if (conn.token_hash, conn.user_id) not in sessions:
                revoked.add(conn.user_id)
                conn.close(CLOSE_SESSION)
                continue
            is_owner = conn.user_id == self.owner
            allowed = flags.is_enabled(FLAG, conn.user_id, testflight=conn.token_hash in verified)
            if not available or not allowed \
                    or not (is_owner or conn.user_id in members):
                revoked.add(conn.user_id)
                conn.close(CLOSE_UNAVAILABLE)
                continue
            mode = "edit" if is_owner or self.public else "view"
            changed = mode != conn.mode or public_changed
            conn.mode = mode
            if changed and conn.ready:
                conn.send({"t": "mode", "mode": mode, "public": self.public})
        # Lost access leaves the presence list at once; only departures of
        # people who can still view are held. Their session was verified when
        # they connected, and one that lost it is in ``revoked``.
        connected = {c.user_id for c in self.conns if not c.closed}
        for user_id in list(self.present):
            if user_id not in connected and (
                    user_id in revoked or not available
                    or not flags.is_enabled(FLAG, user_id, testflight=True)
                    or not (user_id == self.owner or user_id in members)):
                del self.present[user_id]

    def deliver(self, message: dict, *, exclude: Connection | None = None) -> None:
        self.refresh_access()
        for conn in self.conns:
            if conn is not exclude and conn.ready:
                conn.send(message)

    def presence(self) -> None:
        """Send each socket the full list of the other people here, if it
        differs from what that socket last got."""
        self.refresh_access()  # identities go out: never on stale access
        now = self.last_presence = time.monotonic()
        ready = [c for c in self.conns if c.ready and not c.closed]
        connected = {c.user_id for c in ready}
        for conn in ready:
            self.present[conn.user_id] = None  # keeps its place in join order
        for user_id, left_at in list(self.present.items()):
            if user_id in connected:
                continue
            if left_at is None:
                self.present[user_id] = now
            elif now - left_at >= cfg.PRESENCE_HOLD_SECONDS:
                del self.present[user_id]
        if not ready:
            return
        user_ids = list(self.present)
        with store.tx() as cur:
            profiles = store.profiles(cur, user_ids)
            blocked = store.blocked_pairs(cur, user_ids)
        urls: dict[str, str | None] = {}
        for conn in ready:
            entries = []
            for user_id in user_ids:
                if user_id == conn.user_id or user_id not in profiles:
                    continue
                name, photo_key = profiles[user_id]
                hidden = (conn.user_id, user_id) in blocked
                if hidden:
                    name, photo_key = "Someone", None
                elif "@" in name:
                    name = name.split("@", 1)[0]  # never send an email address
                entries.append((user_id, name, photo_key, user_id == self.owner or self.public, hidden))
            signature = tuple(entries)
            if signature == conn.presence_sent:
                continue
            conn.presence_sent = signature
            people = []
            for user_id, name, photo_key, can_edit, hidden in entries:
                if photo_key and user_id not in urls:
                    urls[user_id] = generate_download_url(photo_key)
                person = {"ref": presence_ref(self.note_id, user_id), "username": name,
                          "photo_url": urls[user_id] if photo_key else None, "can_edit": can_edit}
                if hidden:
                    person["anonymous"] = True
                people.append(person)
            conn.send({"t": "presence", "others": len(people), "people": people})

    def presence_due(self, now: float) -> bool:
        return now - self.last_presence >= cfg.ACCESS_RECHECK_SECONDS or any(
            left_at is not None and now - left_at >= cfg.PRESENCE_HOLD_SECONDS
            for left_at in self.present.values())

    # -- messages --------------------------------------------------------------

    def hello(self, conn: Connection, message: dict) -> None:
        client_id = message.get("client_id")
        epoch = message.get("epoch")
        if message.get("v") != cfg.PROTOCOL_VERSION:
            conn.close(CLOSE_VERSION)
            return
        if isinstance(client_id, bool) or not isinstance(client_id, int) or not 0 <= client_id < 2 ** 32:
            conn.close(CLOSE_RESYNC)
            return
        try:
            known = cdoc.decode_state_vector(base64.b64decode(message.get("sv") or "", validate=True) or b"\x00")
        except (ValueError, TypeError):
            conn.close(CLOSE_RESYNC)
            return
        with store.tx() as cur:
            bound = store.client_owner(cur, self.note_id, client_id)
        if client_id == self.server_client_id or (bound is not None and bound != conn.user_id) \
                or (bound is None and client_id in cdoc.state_vector(self.doc)):
            conn.close(CLOSE_RESYNC)
            return
        for other in self.conns:
            if other is not conn and other.client_id == client_id:
                other.close(CLOSE_NORMAL)
        self.refresh_access()  # access may have gone since the socket opened
        if conn.closed:
            return
        conn.client_id = client_id
        reset = epoch != self.epoch if epoch is not None else bool(known)
        full = reset or not known
        update = self.doc.get_update() if full else self.doc.get_update(base64.b64decode(message["sv"]))
        manager = LimitsManager()
        try:
            chars = manager.check_note_chars(conn.user_id, 0)["limit"]
        finally:
            manager.close()
        is_owner = conn.user_id == self.owner
        conn.mode = "edit" if is_owner or self.public else "view"
        conn.ready = True
        conn.send({"t": "welcome", "v": cfg.PROTOCOL_VERSION, "epoch": self.epoch, "reset": reset,
                   "mode": conn.mode, "owner": is_owner, "public": self.public, "u": cdoc.b64(update),
                   "sv": cdoc.b64(self.doc.get_state()),
                   "limits": {"chars": chars, "update_bytes": cfg.MAX_UPDATE_BYTES}})
        self.presence()

    def handle(self, conn: Connection, message: dict) -> None:
        kind = message.get("t")
        if kind == "update":
            self.handle_update(conn, message)
        elif kind == "set_public":
            self.handle_set_public(conn, message)

    def handle_set_public(self, conn: Connection, message: dict) -> None:
        public = message.get("public")
        self.refresh_access()
        if conn.closed:
            return
        if conn.user_id != self.owner or not isinstance(public, bool):
            conn.send({"t": "mode", "mode": conn.mode, "public": self.public})
            return
        with store.tx() as cur:
            store.set_public(cur, self.note_id, public)
        self.presence()  # re-reads access, then updates can_edit

    def handle_update(self, conn: Connection, message: dict) -> None:
        seq = message.get("seq")
        if isinstance(seq, bool) or not isinstance(seq, int):
            conn.close(CLOSE_RESYNC)
            return
        try:
            self._apply_client_update(conn, message)
        except Refused as e:
            conn.send({"t": "reject", "seq": seq, "code": e.code, "message": e.message})
            return
        if not conn.closed:
            conn.send({"t": "ack", "seq": seq})
            self._after_update()

    def _apply_client_update(self, conn: Connection, message: dict) -> None:
        self.refresh_access()
        if conn.closed:
            return
        if conn.mode != "edit":
            raise Refused("view_only")
        encoded, clock = message.get("u"), message.get("clock")
        if not isinstance(encoded, str) or isinstance(clock, bool) or not isinstance(clock, int):
            raise Refused("invalid")
        if len(encoded) > cfg.MAX_UPDATE_BYTES * 4 // 3 + 4:
            raise Refused("too_large")
        try:
            raw = base64.b64decode(encoded, validate=True)
        except ValueError:
            raise Refused("invalid") from None
        if len(raw) > cfg.MAX_UPDATE_BYTES or self.state_bytes + len(raw) > cfg.MAX_STATE_BYTES:
            if len(raw) <= cfg.MAX_UPDATE_BYTES:
                self.state_bytes = len(self.doc.get_update())  # the estimate drifts upward
            if len(raw) > cfg.MAX_UPDATE_BYTES or self.state_bytes + len(raw) > cfg.MAX_STATE_BYTES:
                raise Refused("too_large")

        adopted = False
        try:
            deletes = wire.check_update(raw)  # before pycrdt sees the bytes
            before = cdoc.state_vector(self.doc)
            delta = self._change_shadow(lambda doc: doc.apply_update(raw))
            after = cdoc.state_vector(self.shadow)
            mine = after.get(conn.client_id, 0)
            if mine < clock:
                raise Refused("gap")
            if mine != clock or any(after.get(k) != before.get(k)
                                    for k in set(after) | set(before) if k != conn.client_id):
                raise Refused("invalid")
            # pycrdt would hold such a delete as pending and apply it to text written later.
            if any(end > after.get(client, 0) for client, end in deletes):
                raise Refused("gap")
            if delta is None:
                return  # nothing new (a resend, or an already-applied deletion)
            runs, title = cdoc.validate(self.shadow, self.verse_keys)
            pending = self._check_content(conn, plain_text(runs), title)
            html_len = len(cdoc.render(runs))
            if html_len > FREE_NOTE_CHAR_LIMIT and html_len > self.html_len \
                    and not check_note_chars(conn.user_id, html_len, self.html_len)["allowed"]:
                raise Refused("cap")
            with store.tx() as cur:
                owner = store.client_owner(cur, self.note_id, conn.client_id)
                if owner is not None and owner != conn.user_id:
                    raise Refused("invalid")
                store.bind_client(cur, self.note_id, conn.client_id, conn.user_id)
                self._commit(cur, delta, filter_pending=True if pending else None)
                store.set_live_edited(cur, self.note_id, True)
                active = not store.is_unannounced(cur, self.note_id) and store.claim_activity(
                    cur, self.note_id, conn.user_id, cfg.ACTIVITY_WINDOW_SECONDS)
            adopted = True
        except Refused:
            raise
        except cdoc.InvalidDoc:
            raise Refused("invalid") from None
        except (KeyboardInterrupt, SystemExit):
            raise
        except BaseException as e:  # a pycrdt (Rust) panic is not an Exception
            if type(e).__name__ == "PanicException" or isinstance(e, ValueError):
                raise Refused("invalid") from None
            # Not committed and not the client's fault: drop the socket so the
            # client reconnects and resends.
            logger.error("live note update failed note=%s error=%s", self.note_id, type(e).__name__)
            conn.close(CLOSE_RETRY)
            return
        finally:
            if not adopted:
                self._rebuild_shadow()
        self._adopt(delta, conn)
        if len(raw) > len(delta) + 64:
            self._rebuild_shadow()  # drop anything pycrdt is holding as pending
        if pending:
            self.pending_at, self.pending_conn = time.monotonic(), conn
        if active:
            _record_activity(conn.user_id)

    def _check_content(self, conn: Connection, body: str, title: str) -> bool:
        """Raise on a newly added flagged word; True when the only new one is
        still being typed."""
        pending = False
        for field, old, new in (("text", self.body_text, body), ("title", self.title, title)):
            verdict, matched, _ = cdoc.check_change(old, new)
            if verdict == "reject":
                raise Refused("content", rejection_message(ContentRejected(field, matched)))
            pending = pending or verdict == "pending"
        if not pending and self.pending_at is not None and conn is self.pending_conn:
            self.settle_due = True  # its author moved on
        return pending

    def _after_update(self) -> None:
        if self.settle_due:
            self.settle_due = False
            self.settle()
        if self.update_count >= cfg.COMPACT_UPDATES or self.update_bytes >= cfg.COMPACT_BYTES:
            self.compact()

    # -- storage ---------------------------------------------------------------

    def compact(self) -> None:
        state = self.doc.get_update()
        with store.tx() as cur:
            store.compact(cur, self.note_id, state)
        self.update_count = self.update_bytes = 0
        self.state_bytes = len(state)

    def settle(self) -> None:
        """Mask a flagged word that was let through while being typed."""
        if self.pending_at is None:
            return
        with store.tx() as cur:
            note = store.load_note(cur, self.note_id)
            if note is None:
                return
            title, html = store.open_note_content(self.note_id, note)
        masked: list = []
        self.server_edit(lambda doc: masked.extend(
            cdoc.mask_new_matches(doc, plain_text(html_to_runs(html)), title)))
        self.pending_at = None
        author, self.pending_conn = self.pending_conn, None
        if masked and author is not None:
            field, word = masked[0]
            author.send({"t": "notice", "code": "content",
                         "message": rejection_message(ContentRejected(field, word))})

    def materialize(self) -> None:
        """Write the committed document to ``notes``/``note_verses``."""
        self.settle()
        with store.tx() as cur:
            note = store.load_note(cur, self.note_id, lock=True)
            if note is None or not store.has_state(cur, self.note_id):
                self.dirty_since = None
                return
            store.write_materialized(cur, self.note_id, self.title,
                                     cdoc.render(cdoc.body_runs(self.doc)), cdoc.verse_rows(self.doc))
        self.dirty_since = None

    def flush(self) -> None:
        if self.dirty_since is not None or self.pending_at is not None:
            self.materialize()
        if self.update_count:
            with store.tx() as cur:
                if not store.has_state(cur, self.note_id):
                    return
            self.compact()


def _record_activity(user_id: str) -> None:
    activity = ActivityManager()
    try:
        activity.record_activity(user_id, NOTE_EDITED)
    except Exception as e:  # noqa: BLE001 - never fails the edit
        logger.error("Failed to record activity for %s: %s", user_id, type(e).__name__)
    finally:
        activity.close()


class RoomManager:
    def __init__(self):
        self.rooms: dict[str, Room] = {}
        self._sweeper: asyncio.Task | None = None

    def _ensure_sweeper(self) -> None:
        loop = asyncio.get_running_loop()
        if self._sweeper is None or self._sweeper.done() or self._sweeper.get_loop() is not loop:
            self._sweeper = loop.create_task(self._sweep_forever())

    def _safely(self, room: Room, step) -> None:
        try:
            step()
        except BaseException as e:  # noqa: BLE001 - one bad room must not stop the rest
            if isinstance(e, (KeyboardInterrupt, SystemExit)):
                raise
            logger.error("live note upkeep failed note=%s error=%s", room.note_id, type(e).__name__)

    async def _sweep_forever(self) -> None:
        while self.rooms:
            await asyncio.sleep(cfg.SWEEP_SECONDS)
            for room in list(self.rooms.values()):
                self._safely(room, lambda: self._sweep(room))

    def _sweep(self, room: Room) -> None:
        now = time.monotonic()
        if room.presence_due(now):
            room.presence()  # also re-reads access
        elif now - room.last_access_check >= cfg.ACCESS_RECHECK_SECONDS:
            room.refresh_access()
        for conn in room.conns:
            if now - conn.last_received > cfg.SILENCE_TIMEOUT_SECONDS:
                conn.close(CLOSE_TIMEOUT)
            elif now - conn.last_ping >= cfg.PING_SECONDS:
                conn.last_ping = now
                conn.send({"t": "ping"})
        if room.pending_at is not None and now - room.pending_at >= cfg.PENDING_WORD_SETTLE_SECONDS:
            room.settle()
        if room.dirty_since is not None and room.pending_at is None and (
                now - room.last_change >= cfg.MATERIALIZE_IDLE_SECONDS
                or now - room.dirty_since >= cfg.MATERIALIZE_MAX_SECONDS):
            room.materialize()

    def count_for(self, user_id: str, note_id: str | None = None) -> int:
        return sum(1 for room in self.rooms.values() if note_id in (None, room.note_id)
                   for c in room.conns if c.user_id == user_id and not c.closed)

    def join(self, note_id: str, conn: Connection) -> Room | None:
        """The room for a note this user may open live, else None (one answer
        for missing, not a member, personal, reply and flag off)."""
        with store.tx() as cur:
            verified = conn.token_hash in testflight.verified_hashes(cur, [conn.token_hash])
        if not flags.is_enabled(FLAG, conn.user_id, testflight=verified):
            return None
        with store.tx() as cur:
            note = store.load_note(cur, note_id)
            if note is None or not note["group_id"] or note["is_reply"]:
                return None
            if note["owner"] != conn.user_id and conn.user_id not in store.group_members(cur, note["group_id"]):
                return None
        room = self.rooms.get(note_id)
        if room is not None:
            with store.tx() as cur:
                stale = not store.has_state(cur, note_id)
            if stale:
                self.drop(note_id)
                room = None
        if room is None:
            room = self.rooms[note_id] = Room(note_id)
        room.conns.append(conn)
        self._ensure_sweeper()
        return room

    def leave(self, room: Room, conn: Connection) -> None:
        conn.closed = True
        if conn in room.conns:
            room.conns.remove(conn)
        if room.pending_conn is conn:
            room.pending_conn = None
        if self.rooms.get(room.note_id) is not room:
            return
        if room.conns:
            self._safely(room, room.presence)
        else:
            self._safely(room, room.flush)
            del self.rooms[room.note_id]

    def drop(self, note_id: str) -> None:
        """Discard a room whose stored state was deleted."""
        room = self.rooms.pop(note_id, None)
        if room is not None:
            for conn in room.conns:
                conn.close(CLOSE_UNAVAILABLE)

    # -- legacy PUT and lifecycle ---------------------------------------------

    def legacy_write(self, note_id: str, html: str, title: str, verses: list, *,
                     public: bool, group_id: str | None, keep_copy: bool = False,
                     live_client: bool = False) -> None:
        """A whole-note REST save of a note with live state, applied as a CRDT
        diff and materialized at once.

        ``keep_copy``: the writer may not have seen the live edits, keep them as
        a conflict copy first. ``live_client``: the writer has live editing, so
        its text is itself protected from a later such save."""
        room = self.rooms.get(note_id) or Room(note_id)
        room.settle()
        if keep_copy:
            room.keep_conflict_copy(html, title, verses)
        # Commit a move or toggle first: delivery reads access from the database,
        # so sockets of a group the note is leaving never get this save's text.
        with store.tx() as cur:
            store.set_sharing(cur, note_id, public, group_id)
        room.refresh_access()
        changed = room.server_edit(lambda doc: cdoc.apply_note(doc, html, title, verses))
        room.materialize()
        if changed or not live_client:
            with store.tx() as cur:
                store.set_live_edited(cur, note_id, live_client)
        if not group_id:
            with store.tx() as cur:
                store.delete_state(cur, note_id)
            self.drop(note_id)

    def materialize_dirty(self) -> None:
        """Boot: finish copies a crash or restart left behind."""
        with store.tx() as cur:
            ids = store.dirty_note_ids(cur)
        for note_id in ids:
            try:
                Room(note_id).flush()
            except Exception as e:  # noqa: BLE001
                logger.error("live note recovery failed note=%s error=%s", note_id, type(e).__name__)

    def shutdown(self) -> None:
        for room in list(self.rooms.values()):
            self._safely(room, room.flush)
        self.rooms.clear()
        if self._sweeper is not None and not self._sweeper.get_loop().is_closed():
            self._sweeper.cancel()
        self._sweeper = None
        store.close()


manager = RoomManager()


def _parse(frame: str) -> dict | None:
    try:
        message = json.loads(frame)
    except (ValueError, RecursionError):
        return None
    return message if isinstance(message, dict) else None


async def _read(conn: Connection, room: Room) -> None:
    try:
        first = await asyncio.wait_for(conn.ws.receive_text(), cfg.HELLO_TIMEOUT_SECONDS)
    except asyncio.TimeoutError:
        conn.close(CLOSE_TIMEOUT)
        return
    hello = _parse(first) if len(first) <= cfg.MAX_FRAME_BYTES else None
    if not hello or hello.get("t") != "hello":
        conn.close(CLOSE_RESYNC)
        return
    room.hello(conn, hello)
    while not conn.closed:
        frame = await conn.ws.receive_text()
        conn.last_received = time.monotonic()
        if conn.closed:
            return
        if len(frame) > cfg.MAX_FRAME_BYTES:
            conn.close(CLOSE_TOO_LARGE)
            return
        allowed = conn.allow()
        if conn.over_rate > cfg.MAX_OVER_RATE:
            conn.close(CLOSE_RATE)
            return
        message = _parse(frame)
        if message is None:
            conn.close(CLOSE_RESYNC)
            return
        if not allowed:
            if message.get("t") == "update":
                conn.send({"t": "reject", "seq": message.get("seq"), "code": "rate",
                           "message": _MESSAGES["rate"]})
            continue
        room.handle(conn, message)


async def serve(ws: WebSocket, user_id: str, note_id: str, token: str) -> None:
    """Run one accepted socket until either side closes it."""
    conn = Connection(ws, user_id, token)
    try:
        note_id = str(uuid.UUID(note_id))
    except ValueError:
        await ws.close(code=CLOSE_UNAVAILABLE)
        return
    if manager.count_for(user_id, note_id) >= cfg.MAX_CONNECTIONS_PER_USER_NOTE \
            or manager.count_for(user_id) >= cfg.MAX_CONNECTIONS_PER_USER:
        await ws.close(code=CLOSE_RATE)
        return
    try:
        room = manager.join(note_id, conn)
    except LookupError:
        room = None
    except Exception as e:  # noqa: BLE001
        logger.error("live note open failed note=%s error=%s", note_id, type(e).__name__)
        await ws.close(code=CLOSE_RETRY)
        return
    if room is None:
        await ws.close(code=CLOSE_UNAVAILABLE)
        return

    writer = asyncio.create_task(conn.writer())
    reader = asyncio.create_task(_read(conn, room))
    try:
        done, _ = await asyncio.wait({reader, writer}, return_when=asyncio.FIRST_COMPLETED)
        if reader in done:
            error = reader.exception()
            if error is not None and not isinstance(error, WebSocketDisconnect):
                logger.error("live note socket failed note=%s error=%s", note_id, type(error).__name__)
                conn.close(CLOSE_RETRY)
            if not isinstance(error, WebSocketDisconnect):
                await asyncio.wait({writer}, timeout=cfg.SEND_TIMEOUT_SECONDS)
    finally:
        for task in (reader, writer):
            task.cancel()
        await asyncio.gather(reader, writer, return_exceptions=True)
        manager.leave(room, conn)
