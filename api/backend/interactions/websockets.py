import asyncio
import json
import logging
import re
import threading
import time
import uuid
from datetime import datetime, timedelta, timezone

import psycopg2
from fastapi import WebSocket
from schemas.message import Message, ATTACHMENT_KINDS
from backend.interactions import shared_objects
from db import DBManager, _connect
from backend import content_store
from backend.errors import SaveFailedError
from backend.interactions.attachments import KEYED_KINDS, generate_download_url
from backend.interactions import flags, message_mentions, message_replies, voice_messages
from backend.interactions.chat_config import get_pagination_config
from backend.interactions.paging import format_timestamp
from backend.interactions.push import send_push
from backend.interactions.push_preferences import async_disabled_user_ids
from backend.interactions.send_guard import authorize_send, Drop, Reject, SendDecision, Unavailable
from backend.moderation.content_filter import check_clean, ContentRejected, rejection_message

logger = logging.getLogger(__name__)


class _GuardCursor:
    """Cursor-shaped adapter handed to ``send_guard``: every execute goes
    through ``ConnectionManager._execute`` so locking and stale-cursor repair
    behave exactly as for the neighbouring queries."""

    def __init__(self, manager: "ConnectionManager") -> None:
        self._manager = manager

    def execute(self, query: str, params: tuple = ()) -> None:
        self._manager._execute(query, params)

    def fetchone(self):
        return self._manager.cur.fetchone()

    def fetchall(self):
        return self._manager.cur.fetchall()

# Push-notification fallback body for an attachment-only message (empty
# `text`) -- otherwise the push would show a blank body. Purely cosmetic;
# has no bearing on what's actually persisted/rendered in-thread.
_ATTACHMENT_PUSH_LABELS = {
    "image": "📷 Photo",
    "video": "🎥 Video",
    "file":  "📎 File",
    "gif":   "GIF",
    "shared_verse": "Shared a verse",
    "shared_note":  "Shared a note",
}


def push_body(text: str, attachment_kind) -> str:
    """Push preview: the text (100 chars max, ellipsis included), else the
    per-kind attachment label. Shared by the ordinary and the mention push.
    A voice message is checked first: its stored text is only the old-client
    fallback line."""
    if attachment_kind == voice_messages.KIND:
        return voice_messages.LABEL
    if text:
        return text if len(text) <= 100 else text[:97] + "…"
    return _ATTACHMENT_PUSH_LABELS.get(attachment_kind, "")


def mention_title(sender_name: str) -> str:
    return f"{sender_name} mentioned you"


# Optional client-chosen reference echoed back in the sender-only ``ack``
# frame so the client can match its optimistic bubble to the stored row.
# Anything outside this shape is ignored (the message is still saved, no ack).
_CLIENT_REF_RE = re.compile(r"[A-Za-z0-9_-]{1,64}")


def valid_client_ref(value) -> str | None:
    """The ref when it is a 1-64 char ``[A-Za-z0-9_-]`` string, else None."""
    if isinstance(value, str) and _CLIENT_REF_RE.fullmatch(value):
        return value
    return None


def parse_client_timestamp(raw) -> datetime | None:
    """Aware UTC datetime for a client-supplied ISO 8601 string, or None.

    A trailing ``Z`` is read as UTC and a naive value is taken as UTC.
    Anything that does not parse (or overflows) is None.
    """
    if not isinstance(raw, str) or not raw or len(raw) > 64:
        return None
    text = raw.strip()
    if not text:
        return None
    if text[-1] in "Zz":
        text = text[:-1] + "+00:00"
    try:
        dt = datetime.fromisoformat(text)
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=timezone.utc)
        return dt.astimezone(timezone.utc)
    except (ValueError, OverflowError):
        return None


def clamp_message_timestamp(raw, now: datetime | None = None, skew_seconds: int | None = None) -> datetime:
    """The instant to store for a client timestamp.

    An unparseable value, or one later than ``now + skew``, stores ``now``;
    past values are kept as sent. The client timestamp stays the primary sort
    key, so this only stops a forged far-future value from pinning a message
    to the bottom of the history.
    """
    if now is None:
        now = datetime.now(timezone.utc)
    if skew_seconds is None:
        skew_seconds = get_pagination_config().future_timestamp_skew_seconds
    parsed = parse_client_timestamp(raw)
    if parsed is None or parsed > now + timedelta(seconds=skew_seconds):
        return now
    return parsed


def wire_timestamp_whole_seconds(ts: datetime) -> str:
    """``2026-10-02T10:00:00Z``: the only format iOS itself sends and parses."""
    return ts.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


class ConnectionManager(DBManager):
    """Manages active WebSocket connections keyed by user ID."""

    # `active_connections` presence alone used to be treated as proof a
    # recipient was online. It isn't: a TCP-level `ws.send_json()` can
    # succeed into a backgrounded/suspended (or killed, or network-dropped)
    # client that will never surface the frame as a notification, so
    # send_msg's `ws truthy` check never fell through to the offline-push
    # branch for those recipients (task
    # 20260902-chat-push-notification-failure). HEARTBEAT_INTERVAL/TIMEOUT
    # drive a periodic background liveness probe (`run_heartbeat_check`,
    # started once via `start_heartbeat` from the app's lifespan) that
    # proactively evicts anything that hasn't proven it's alive recently —
    # feeding the *existing* evict-then-push fallback already in send_msg by
    # keeping `active_connections`/`last_seen` accurate, without touching
    # that fallback itself.
    #
    # "Proof of life" here is either (a) a probe `send_json` actually
    # raising -- the fastest, unambiguous signal, since a truly closed
    # connection (a clean client-side disconnect, or the OS tearing down a
    # killed process's sockets) surfaces as a write failure quickly -- or
    # (b) any inbound frame at all from that user's own connection (`touch`,
    # called from `websocket_endpoint`'s receive loop for every frame,
    # including a future explicit "pong" reply). HEARTBEAT_TIMEOUT is
    # deliberately generous (a few missed probe intervals, not one) so a
    # genuinely-foreground user who simply hasn't sent anything recently
    # isn't mistaken for stale and doesn't get an over-notifying duplicate
    # push -- see the acceptance criteria in this task's intake spec.
    HEARTBEAT_INTERVAL = 25.0
    HEARTBEAT_TIMEOUT   = 70.0
    # How often the heartbeat loop also drops sockets of suspended accounts
    # (a suspension takes effect on new logins immediately; this closes the
    # already-open WebSocket within about a minute).
    SUSPEND_CHECK_INTERVAL = 60.0

    def __init__(self) -> None:
        super().__init__()
        # This manager is a long-lived module-level singleton, so its Postgres
        # connection stays open for the app's lifetime. Run it in autocommit mode:
        # otherwise every SELECT (e.g. resolving a sender's username) leaves the
        # connection "idle in transaction", pinning a snapshot and holding locks
        # that can block DDL and stall vacuum until the next write.
        self.conn.autocommit = True
        self.active_connections: dict[str, WebSocket] = {}
        self.last_seen: dict[str, float] = {}
        self._heartbeat_task: "asyncio.Task | None" = None
        self._last_suspend_check: float = time.monotonic()
        # Guards _execute/_reconnect below (task 20260910-ws-stale-cursor-crash).
        # This app runs a single uvicorn worker with no thread pool for these
        # synchronous DB calls (see main.py's uvicorn invocation), so two
        # coroutines can't literally execute a query at the same instant --
        # but nothing in this class enforces that as an invariant, and a lock
        # around "check/repair the shared cursor, then use it" costs nothing
        # here. Kept explicit rather than relying on today's deployment shape
        # (Implementation Philosophy Q28: design with concurrency in mind).
        self._db_lock = threading.Lock()

    def _reconnect(self) -> None:
        """Tear down this singleton's (stale/closed) connection and open a
        fresh one with the exact same parameters DBManager.__init__ used.

        Only ConnectionManager needs this: every other DBManager subclass in
        this codebase is instantiated fresh per request and just gets thrown
        away, so it never lives long enough to go stale. This one is a
        module-level singleton (`manager = ConnectionManager()`,
        routes/messaging.py) that has to survive for the life of the server
        process -- see this class's docstring/`__init__` comment.
        """
        try:
            self.cur.close()
        except Exception:
            pass
        try:
            self.conn.close()
        except Exception:
            pass
        super().__init__(self.db_name)
        self.conn.autocommit = True
        logger.warning("ConnectionManager reconnected to Postgres after a stale/closed connection.")

    def _execute(self, query: str, params: tuple = ()) -> None:
        """Run a query on the shared cursor, transparently reconnecting once
        if the long-lived connection has gone stale/closed underneath it.

        Root cause (task 20260910-ws-stale-cursor-crash, evidence-backed, not
        a blind patch): production logs showed `psycopg2.InterfaceError:
        cursor already closed` recurring from this class's unguarded
        `self.cur.execute` calls. DB-side causes were checked and ruled out
        -- `SHOW idle_session_timeout` is 0 (disabled) on the production
        server, and Postgres's own `pg_postmaster_start_time()` predates the
        crash window by weeks (no DB restart). But `pg_stat_activity` showed
        this singleton's connection was already gone from Postgres's own
        view by the time the error surfaced -- a genuinely dead TCP session,
        not just client-side confusion. With no DB-side connection pooler/
        proxy in front of Postgres (host networking straight to `localhost`,
        per docker-compose.yml) and no keepalives previously configured on
        this connection, the most evidence-consistent explanation is an
        idle, keepalive-less TCP connection silently dropped at the OS/
        network level sometime over this singleton's many-hours-long
        lifetime, with neither side finding out until the next query. DBManager's
        `sql.connect(...)` now sets TCP keepalives (db.py) to make that far
        less likely going forward; this retry is the safety net for whenever
        it (or any other stale-connection cause) still happens -- a single
        reconnect-and-retry actually repairs the connection rather than just
        catching and logging the symptom, and a second failure (a genuinely
        unreachable database) still propagates instead of being masked.
        """
        with self._db_lock:
            try:
                self.cur.execute(query, params)
            except (psycopg2.InterfaceError, psycopg2.OperationalError) as e:
                logger.warning(
                    "ConnectionManager cursor stale/closed (%s: %s) -- reconnecting and retrying once.",
                    type(e).__name__, e,
                )
                self._reconnect()
                self.cur.execute(query, params)

    def save_message(self, msg: Message, reply: "dict | None" = None, mentions: "list[dict] | None" = None) -> "tuple[str, str] | None":
        """Persist the message and its recipient links.

        Returns:
            ``(message_id, stored_timestamp)`` where the timestamp is the
            stored instant as ISO 8601 UTC with microseconds and a trailing
            ``Z``; ``None`` if the INSERT returned no row (callers must cope).
            The client timestamp is clamped first (``clamp_message_timestamp``).
            ``reply`` is an already-validated target from
            ``message_replies.resolve_reply`` (None for an ordinary message).
            ``mentions`` is the validated canonical list from
            ``message_mentions.validate`` (None stores NULL).

        Raises:
            SaveFailedError: If a ``message_recipients`` link fails to
                write -- the message row itself was already committed by
                the first successful ``insertion`` call below (they share
                this manager's one connection), but a recipient who never
                got linked would silently never see it delivered/loaded,
                which is exactly the fake-success outcome this workflow
                exists to remove. ``send_msg`` (the only caller) catches
                this and tells the sender over their own socket, since
                there's no HTTP response to raise into here. Also raised
                (task 20260910-ws-stale-cursor-crash) if the INSERT itself
                still fails after ``_execute``'s one reconnect-and-retry --
                that means the database is genuinely unreachable, not just
                this singleton's cursor being stale, so it's surfaced the
                same way rather than crashing the WebSocket connection.
        """
        try:
            # The row id is chosen here (not by the column default) because it is
            # part of the encryption AAD (task 20261008-content-encryption-at-rest).
            new_id = str(uuid.uuid4())
            self._execute(
                "INSERT INTO messages "
                "(_id, from_user, group_id, text, timestamp, attachment_kind, attachment_key, attachment_meta, "
                "reply_to_id, mentions) "
                "VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s::jsonb) RETURNING _id, timestamp",
                (
                    new_id, msg.from_user, msg.group_id or None,
                    content_store.seal(new_id, content_store.F_MESSAGE_TEXT, msg.text),
                    clamp_message_timestamp(msg.timestamp),
                    msg.attachment_kind, msg.attachment_key, json.dumps(msg.attachment_meta or {}),
                    reply["reply_to_id"] if reply else None,
                    json.dumps(mentions) if mentions else None,
                )
            )
        except (psycopg2.InterfaceError, psycopg2.OperationalError) as e:
            try:
                self.conn.rollback()
            except Exception:
                pass
            logger.error("save_message INSERT failed after reconnect retry: %s", e)
            raise SaveFailedError() from e
        row = self.cur.fetchone()
        message_id = None
        stored_ts = None
        if row:
            message_id = str(row[0])
            stored_ts = format_timestamp(row[1])
            for uid in msg.to_users:
                if not self.insertion("message_recipients", {"message_id": message_id, "user_id": uid}):
                    self.conn.commit()
                    raise SaveFailedError()
        self.conn.commit()
        if message_id is None:
            return None
        return message_id, stored_ts

    async def connect(self, user_id: str, ws: WebSocket) -> None:
        """Accept a new WebSocket connection and register it.

        Args:
            user_id: UUID of the connecting user.
            ws: The accepted WebSocket instance.
        """
        await ws.accept()
        self.active_connections[user_id] = ws
        self.last_seen[user_id] = time.monotonic()

    async def disconnect(self, user_id: str, ws: "WebSocket | None" = None) -> None:
        """Remove a user's WebSocket from the active registry on disconnect.

        Identity-aware: when ``ws`` is given, the registry entry (and its
        ``last_seen``) is removed only if the registered socket IS that socket.
        A user who reconnected replaces the registered socket (the old one is
        not closed); the old socket's own cleanup must then not evict the new
        one. ``ws=None`` keeps the unconditional removal for callers that have
        no socket to compare.

        Args:
            user_id: UUID of the disconnecting user.
            ws: The socket whose receive loop is ending, if known.
        """
        if ws is not None and self.active_connections.get(user_id) is not ws:
            return
        self.active_connections.pop(user_id, None)
        self.last_seen.pop(user_id, None)

    def touch(self, user_id: str) -> None:
        """Record proof of life for ``user_id``'s connection.

        Called by ``websocket_endpoint`` for every frame it receives on that
        user's own socket (a real chat/signal send, or any future explicit
        "pong" reply) -- this is what lets `run_heartbeat_check` tell a
        quiet-but-live connection apart from a genuinely stale one.
        """
        if user_id in self.active_connections:
            self.last_seen[user_id] = time.monotonic()

    def start_heartbeat(self) -> None:
        """Start the periodic background liveness-probe loop.

        Idempotent -- safe to call more than once (e.g. if it's ever wired
        into more than one startup hook). Must be called from within a
        running event loop; the app's ``lifespan`` is the intended caller,
        not module import time, since this module-level singleton is
        constructed before any event loop exists.
        """
        if self._heartbeat_task is None or self._heartbeat_task.done():
            self._heartbeat_task = asyncio.create_task(self._heartbeat_loop())

    async def _heartbeat_loop(self) -> None:
        while True:
            await asyncio.sleep(self.HEARTBEAT_INTERVAL)
            await self.run_heartbeat_check()
            now = time.monotonic()
            if now - self._last_suspend_check >= self.SUSPEND_CHECK_INTERVAL:
                self._last_suspend_check = now
                await self.evict_suspended()

    async def run_heartbeat_check(self) -> None:
        """One heartbeat tick: probe every registered connection and evict
        anything that hasn't proven liveness within HEARTBEAT_TIMEOUT.

        Split out from `_heartbeat_loop` (which just sleeps and calls this)
        so tests can drive a single tick deterministically instead of
        waiting on real timers.
        """
        now = time.monotonic()
        for uid in list(self.active_connections.keys()):
            ws = self.active_connections.get(uid)
            if ws is None:
                continue
            try:
                await ws.send_json({"type": "ping"})
            except Exception as e:
                logger.warning("Heartbeat ping to %s failed, evicting stale connection: %s", uid, e)
                self.active_connections.pop(uid, None)
                self.last_seen.pop(uid, None)
                continue
            if now - self.last_seen.get(uid, now) > self.HEARTBEAT_TIMEOUT:
                logger.warning(
                    "No liveness from %s in over %.0fs, evicting stale connection",
                    uid, self.HEARTBEAT_TIMEOUT,
                )
                self.active_connections.pop(uid, None)
                self.last_seen.pop(uid, None)

    @staticmethod
    def _suspended_user_ids(user_ids: list[str]) -> set[str]:
        """Return which of ``user_ids`` are suspended. Blocking: run in an
        executor. Uses its own short-lived connection so it never touches this
        singleton's shared cursor from a worker thread."""
        valid = []
        for uid in user_ids:
            try:
                valid.append(str(uuid.UUID(str(uid))))
            except ValueError:
                continue
        if not valid:
            return set()
        conn = _connect()
        try:
            with conn.cursor() as cur:
                cur.execute(
                    "SELECT _id::text FROM users "
                    "WHERE _id = ANY(%s::uuid[]) AND suspended_at IS NOT NULL",
                    (valid,),
                )
                return {row[0] for row in cur.fetchall()}
        finally:
            conn.close()

    async def evict_suspended(self) -> None:
        """Close and unregister the sockets of suspended accounts (code 1008).

        The DB query runs in the default executor so the event loop never
        blocks on psycopg2. Never raises: a failure is logged and retried on
        the next tick.
        """
        ids = list(self.active_connections.keys())
        if not ids:
            return
        try:
            loop = asyncio.get_running_loop()
            suspended = await loop.run_in_executor(None, self._suspended_user_ids, ids)
        except Exception as e:
            logger.warning("Suspended-account socket check failed: %s", type(e).__name__)
            return
        for uid in suspended:
            ws = self.active_connections.pop(uid, None)
            self.last_seen.pop(uid, None)
            if ws is None:
                continue
            try:
                await ws.close(code=1008)
            except Exception:
                pass

    async def send_msg(self, payload: dict) -> None:
        """Persist a chat message, deliver it to online recipients via WebSocket,
        and push-notify any offline recipients.

        Args:
            payload: Message dict with at minimum ``to_users``, ``from_user``,
                ``text``, ``group_id``, and ``timestamp``.
        """
        to_users = payload.get("to_users")
        if not to_users:
            return

        from_user_id = payload.get("from_user", "")
        text         = payload.get("text", "")
        group_id     = payload.get("group_id")

        # Attachment support (task 20260904-messaging-attachments). Fail
        # closed (Security Posture Q14): a message that claims an
        # attachment_kind but doesn't carry the reference that kind actually
        # needs, or names a kind outside the recognized enum, is dropped
        # entirely rather than persisted with an ambiguous/broken reference
        # -- mirrors the existing early-return-on-empty-to_users pattern
        # above. A message with no attachment_kind at all (the ordinary
        # text-only case) is completely unaffected by any of this.
        attachment_kind = payload.get("attachment_kind")
        attachment_key  = payload.get("attachment_key")
        attachment_meta = payload.get("attachment_meta") or {}
        if attachment_kind is not None:
            if attachment_kind not in ATTACHMENT_KINDS and attachment_kind not in shared_objects.SHARED_KINDS:
                logger.warning(
                    "Dropping message from %s: unrecognized attachment_kind=%r",
                    from_user_id, attachment_kind,
                )
                return
            if attachment_kind in shared_objects.SHARED_KINDS:
                # Verse/note shares carry no object key; the stored payload is
                # rebuilt server-side after authorization (see below).
                if attachment_key or not isinstance(attachment_meta, dict):
                    logger.warning("Dropping message from %s: malformed %s", from_user_id, attachment_kind)
                    return
            elif attachment_kind == "gif":
                # GIFs never populate attachment_key (no upload of our own) --
                # the provider's url must be present in attachment_meta instead.
                if not attachment_meta.get("url"):
                    logger.warning("Dropping message from %s: gif attachment missing url", from_user_id)
                    return
            elif attachment_kind == voice_messages.KIND:
                # Every voice refusal answers an error frame (never a silent
                # drop). Meta and text are rebuilt here; the key (including a
                # missing one) is checked by authorize_send below.
                try:
                    attachment_meta = voice_messages.prepare_send(from_user_id, payload)
                except voice_messages.VoiceRejected as e:
                    logger.info("voice rejected sender=%s cause=%s", from_user_id, e)
                    sender_ws = self.active_connections.get(from_user_id)
                    if sender_ws:
                        await sender_ws.send_json({"type": "error", "reason": "not_allowed",
                                                   "detail": "Couldn't send your message."})
                    return
                text = voice_messages.FALLBACK_TEXT
                payload["text"] = text
                payload["attachment_meta"] = attachment_meta
            elif not attachment_key:
                logger.warning(
                    "Dropping message from %s: %s attachment missing object key",
                    from_user_id, attachment_kind,
                )
                return
        if attachment_kind not in KEYED_KINDS:
            # No upload of our own, so any client-supplied key is discarded: it
            # must reach neither the stored row nor the live frame's URL.
            attachment_key = payload["attachment_key"] = None

        # Guideline 1.2 content filter — this is the one message-creation path
        # with no HTTP request/response cycle, so a rejection can't be a normal
        # HTTPException; reply only to the sender's own socket instead. A
        # user-supplied filename riding along a "file" attachment is passed
        # through too -- it's just as much a free-text side channel as `text`
        # itself (Security Posture Q7: don't trust a single boundary).
        attachment_filename = attachment_meta.get("filename") if attachment_kind == "file" else None
        # Verse/note shares: the client's fallback text is discarded and rebuilt
        # server-side, so it is not filtered here; notes' rebuilt text is
        # filtered after resolve_share below (task 20261031-thread-verse-send-fail).
        # Voice messages have no user-written text (the server's constant line).
        server_text = attachment_kind in shared_objects.SHARED_KINDS or attachment_kind == voice_messages.KIND
        try:
            check_clean(text="" if server_text else text,
                        attachment_filename=attachment_filename)
        except ContentRejected as e:
            sender_ws = self.active_connections.get(from_user_id)
            if sender_ws:
                await sender_ws.send_json({
                    "type": "error",
                    "reason": "message_rejected",
                    "detail": rejection_message(e),
                })
            return

        # Send authorization (task 20261002-ws-send-hardening): membership,
        # friendship and attachment-key ownership, with recipients derived
        # server-side. One uniform not_allowed frame for every authorization denial (infrastructure failures get send_failed); a DM in a
        # blocked relationship is dropped silently, as it always was.
        decision = authorize_send(_GuardCursor(self), from_user_id, payload)
        if not isinstance(decision, SendDecision):
            _gid = str(group_id) if group_id else ""
            try:
                _gid = str(uuid.UUID(_gid)) if _gid else "-"
            except ValueError:
                _gid = "-"
            logger.info(
                "send_guard %s sender=%s kind=%s group=%s cause=%s",
                "dropped" if isinstance(decision, Drop) else "rejected",
                from_user_id, "group" if group_id else "dm", _gid, decision.cause,
            )
            if isinstance(decision, (Reject, Unavailable)):
                sender_ws = self.active_connections.get(from_user_id)
                if sender_ws:
                    if isinstance(decision, Unavailable):
                        # Infrastructure failure: fail closed (nothing saved) but
                        # report the retriable frame, not an authorization denial.
                        await sender_ws.send_json({
                            "type": "error",
                            "reason": "send_failed",
                            "detail": "Couldn't send your message. Please try again.",
                        })
                    else:
                        await sender_ws.send_json({
                            "type": "error",
                            "reason": "not_allowed",
                            "detail": "Couldn't send your message.",
                        })
            return
        payload["to_users"] = decision.recipients
        to_users = decision.recipients

        # Guideline 1.2 block enforcement. One query for the sender's full
        # bidirectional blocked-relationship set (either direction), reused
        # below for both the DM drop and the per-recipient group delivery
        # skip — avoids opening a BlockManager connection per recipient.
        #
        # This was the exact query production logs caught crashing with
        # `psycopg2.InterfaceError: cursor already closed` (task
        # 20260910-ws-stale-cursor-crash) -- it had no try/except at all, so
        # the exception propagated straight into websocket_endpoint's loop
        # and killed the sender's connection before any error frame could
        # ever be sent, which is why build 42's client-side error-frame
        # handling never had a chance to fire. `_execute` now transparently
        # reconnects and retries once; if it still fails, fail CLOSED
        # (Security Posture Q14) rather than silently falling through as if
        # no block existed -- tell the sender explicitly instead, the same
        # way ContentRejected/SaveFailedError already do just above/below.
        try:
            self._execute(
                "SELECT blocked_id FROM blocked_users WHERE blocker_id = %s "
                "UNION SELECT blocker_id FROM blocked_users WHERE blocked_id = %s",
                (from_user_id, from_user_id),
            )
        except (psycopg2.InterfaceError, psycopg2.OperationalError) as e:
            logger.error("Blocked-relationship check failed after reconnect retry: %s", e)
            sender_ws = self.active_connections.get(from_user_id)
            if sender_ws:
                await sender_ws.send_json({
                    "type": "error",
                    "reason": "send_failed",
                    "detail": "Couldn't send your message. Please try again.",
                })
            return
        blocked_relationships = {str(r[0]) for r in self.cur.fetchall()}

        if not group_id and any(uid in blocked_relationships for uid in to_users):
            # DM with a blocked relationship — drop entirely, no save/delivery.
            return

        # Verse / note shares (flag ``chat_shared_objects``): the stored payload and
        # the old-client fallback text are built HERE from validated input, never
        # copied from the client frame. Every refusal is the uniform not_allowed.
        if attachment_kind in shared_objects.SHARED_KINDS:
            sender_ws = self.active_connections.get(from_user_id)
            try:
                if not flags.is_enabled(shared_objects.FLAG, from_user_id):
                    raise shared_objects.ShareRejected("flag_off")
                attachment_meta, text = shared_objects.resolve_share(
                    self, str(uuid.UUID(from_user_id)), attachment_kind, attachment_meta)
            except shared_objects.ShareRejected as e:
                logger.info("share rejected sender=%s kind=%s cause=%s", from_user_id, attachment_kind, e)
                if sender_ws:
                    await sender_ws.send_json({"type": "error", "reason": "not_allowed",
                                               "detail": "Couldn't send your message."})
                return
            except Exception as e:  # noqa: BLE001 - fail closed, retriable
                logger.warning("share resolution failed closed: %s", type(e).__name__)
                if sender_ws:
                    await sender_ws.send_json({"type": "error", "reason": "send_failed",
                                               "detail": "Couldn't send your message. Please try again."})
                return
            try:
                # Notes carry user-authored title text -> filter the server-built
                # line. Verses are bundled public-domain scripture (and thread
                # sends never filter them): filtering would just reject ~0.2% of
                # real verses again.
                if attachment_kind != shared_objects.KIND_VERSE:
                    check_clean(text=text)
            except ContentRejected as e:
                if sender_ws:
                    await sender_ws.send_json({
                        "type": "error",
                        "reason": "message_rejected",
                        "detail": rejection_message(e),
                    })
                return
            payload["text"] = text
            payload["attachment_meta"] = attachment_meta

        # Reply target (flag ``chat_replies``). The client sends only the target id;
        # only the target id is stored and every refusal is one
        # uniform frame. Flag off: the key is ignored and this is a plain message.
        reply = None
        reply_to = payload.get("reply_to")
        if reply_to is not None and flags.is_enabled(message_replies.FLAG, from_user_id):
            sender_ws = self.active_connections.get(from_user_id)
            try:
                reply = message_replies.resolve_reply(_GuardCursor(self), from_user_id, group_id, to_users, reply_to)
            except message_replies.ReplyInvalid:
                logger.info("reply rejected sender=%s kind=%s", from_user_id, "group" if group_id else "dm")
                if sender_ws:
                    await sender_ws.send_json({
                        "type": "error",
                        "reason": "reply_invalid",
                        "detail": "That message can't be replied to.",
                    })
                return
            except Exception as e:  # fail closed; infrastructure, retriable
                logger.warning("reply resolution failed closed: %s", type(e).__name__)
                if sender_ws:
                    await sender_ws.send_json({
                        "type": "error",
                        "reason": "send_failed",
                        "detail": "Couldn't send your message. Please try again.",
                    })
                return

        # @mentions (flag ``chat_mentions``, sender's state). Flag off: the key is ignored
        # (plain message). Flag on: any invalid entry rejects the whole send, nothing saved.
        mentions_stored: list[dict] | None = None
        mentions_public: list[dict] = []
        if payload.get("mentions") is not None and flags.is_enabled(message_mentions.FLAG, from_user_id):
            sender_ws = self.active_connections.get(from_user_id)
            try:
                checked = message_mentions.validate(
                    _GuardCursor(self), from_user_id, to_users, payload.get("text", ""),
                    attachment_kind, payload.get("mentions"))
                if checked:
                    mentions_stored, mentions_public = checked
            except (message_mentions.MentionInvalid, message_mentions.MentionsTooMany) as e:
                logger.info("mention rejected sender=%s kind=%s cause=%s", from_user_id,
                            "group" if group_id else "dm", type(e).__name__)
                if sender_ws:
                    too_many = isinstance(e, message_mentions.MentionsTooMany)
                    await sender_ws.send_json({
                        "type": "error",
                        "reason": "mentions_too_many" if too_many else "mention_invalid",
                        "detail": ("You can mention up to 10 people in one message." if too_many else
                                   "Couldn't send your message. Check the people you mentioned and try again."),
                    })
                return
            except Exception as e:  # fail closed; infrastructure, retriable
                logger.warning("mention validation failed closed: %s", type(e).__name__)
                if sender_ws:
                    await sender_ws.send_json({
                        "type": "error",
                        "reason": "send_failed",
                        "detail": "Couldn't send your message. Please try again.",
                    })
                return

        try:
            if mentions_stored:
                saved = self.save_message(Message(**payload), reply=reply, mentions=mentions_stored)
            else:
                saved = self.save_message(Message(**payload), reply=reply) if reply else self.save_message(Message(**payload))
        except SaveFailedError as e:
            # Mirror the ContentRejected handling just above: no HTTP
            # response exists on this path, so tell the sender's own
            # socket rather than raising into the WS connection loop
            # (which would otherwise crash this connection for an
            # unrelated later message too).
            sender_ws = self.active_connections.get(from_user_id)
            if sender_ws:
                await sender_ws.send_json({
                    "type": "error",
                    "reason": "message_not_saved",
                    "detail": e.message,
                })
            return

        # Recipient frames keep the client's own timestamp string when the
        # stored instant equals it (shipped clients parse that exact string).
        # Only a clamped or unparseable value is replaced, in the whole-second
        # Z form iOS itself sends. ``saved`` is None only if the INSERT
        # returned no row: then there is no id, no ack, and the original
        # timestamp is relayed as before.
        frame_timestamp = payload.get("timestamp")
        message_id = None
        if saved:
            message_id, stored_iso = saved
            stored_dt = parse_client_timestamp(stored_iso)
            if stored_dt is not None and parse_client_timestamp(frame_timestamp) != stored_dt:
                frame_timestamp = wire_timestamp_whole_seconds(stored_dt)

        frame = {
            "from_user": from_user_id,
            "text":      text,
            "group_id":  group_id,
            "timestamp": frame_timestamp,
            "attachment_kind": attachment_kind,
            "attachment_meta": attachment_meta,
            # Freshly presigned at delivery time, never the stored key
            # itself (see attachments.py's module docstring) -- None for a
            # text-only message or a gif (whose url already lives in
            # attachment_meta above).
            "attachment_url": generate_download_url(attachment_key) if attachment_key else None,
        }
        if message_id is not None:
            # Omitted (never null) when there is no id.
            frame["id"] = message_id
        # Reply label keys (derived, not stored) ride on frames to recipients who have
        # the flag on; a recipient blocked with the original's author gets
        # ``reply_to_deleted`` instead of that author's text. Fail closed on a lookup error.
        if not saved:
            mentions_public = []  # nothing stored: no mention rendering and no bypass push
        mention_ids = {m["user_id"] for m in mentions_public}
        reply_fields = message_replies.public_fields(reply) if reply else None
        reply_blocked: set[str] = set()
        if reply_fields:
            try:
                reply_blocked = message_replies.blocked_with(_GuardCursor(self), reply["reply_to_author_id"])
            except Exception as e:
                logger.warning("reply block lookup failed: %s", type(e).__name__)
                reply_blocked = set(to_users)  # fail closed: nobody gets the author's text

        # Sender-only ack, after the commit: lets the sender replace its
        # optimistic bubble's local id in place. It carries a ``type`` and no
        # from_user/text, so no client can render it as a bubble, and it is
        # never sent to recipients. Only when the client supplied a valid
        # client_ref.
        client_ref = valid_client_ref(payload.get("client_ref"))
        if saved and client_ref is not None:
            sender_ws = self.active_connections.get(from_user_id)
            if sender_ws:
                try:
                    await sender_ws.send_json({
                        "type": "ack",
                        "client_ref": client_ref,
                        "id": message_id,
                        "group_id": group_id or "",
                        "timestamp": saved[1],
                        **(reply_fields or {}),
                        **({"mentions": mentions_public} if mentions_public else {}),
                    })
                except Exception as e:
                    logger.warning("Ack send to %s failed: %s", from_user_id, type(e).__name__)

        # Resolve sender username once for the notification title. Already
        # had a generic catch-and-fall-back before this task -- that stays,
        # it just wasn't addressing *why* the cursor was stale. Routed
        # through `_execute` now so the common stale-cursor case is actually
        # repaired (reconnect + retry) rather than only ever degrading to
        # the "FellowScript" fallback every time it recurred.
        sender_name = "FellowScript"
        try:
            self._execute("SELECT username FROM users WHERE _id = %s", (from_user_id,))
            row = self.cur.fetchone()
            if row:
                sender_name = row[0]
        except Exception as e:
            logger.warning("Could not resolve sender username: %s", e)

        # Batch-fetch device tokens for the whole recipient set once, rather
        # than one query per offline recipient inside the loop below — the
        # per-recipient delivery/eviction logic itself still has to stay
        # per-recipient, only the token lookup is batched. Same treatment as
        # the sender-username lookup above -- routed through `_execute` so a
        # stale cursor gets repaired instead of just degrading every time.
        device_tokens: dict[str, str] = {}
        try:
            self._execute(
                "SELECT user_id, token FROM device_tokens WHERE user_id = ANY(%s::uuid[])",
                (list(to_users),),
            )
            device_tokens = {str(r[0]): r[1] for r in self.cur.fetchall()}
        except Exception as e:
            logger.error("Batch device-token lookup failed: %s", e)

        # Task 20260929-group-info-panel: per-user group mute. Muted members
        # still receive the message in-thread (WS delivery + persisted
        # history) -- only the offline APNs push below is suppressed. One
        # batched lookup, and only for a real group (a DM's group_id is a
        # "uidA|uidB" room key, never a UUID, and has no mute concept).
        # Fails OPEN on a lookup error (a muted user gets a push they didn't
        # want) rather than closed (a user silently misses messages): mute is
        # a comfort preference, not a security control.
        muted_uids: set[str] = set()
        if group_id:
            try:
                uuid.UUID(str(group_id))
                self._execute(
                    "SELECT user_id FROM group_mutes "
                    "WHERE group_id = %s AND user_id = ANY(%s::uuid[])",
                    (group_id, list(to_users)),
                )
                muted_uids = {str(r[0]) for r in self.cur.fetchall()}
            except ValueError:
                pass
            except Exception as e:
                logger.error("Group-mute lookup failed for group %s: %s", group_id, e)

        # Task 20261012-notification-settings: per-type opt-out ("messages").
        # Like mute, only the offline push is suppressed; fails open.
        # A mentioned user is evaluated even when online: the global preference still
        # suppresses the mention push (only the chat mute and online rule are bypassed).
        pref_off: set[str] = set()
        if device_tokens:
            offline = [u for u in device_tokens
                       if self.active_connections.get(u) is None or str(u).lower() in mention_ids]
            if offline:
                pref_off = await async_disabled_user_ids(offline, "messages")

        for uid in to_users:
            if uid in blocked_relationships:
                # Group message: still persisted for other members, but skip
                # delivery to any recipient in a blocked relationship with the sender.
                continue
            if uid == from_user_id:
                # Group `to_users` includes the sender (see ChatThreadView.swift's
                # `contact.toUsers`), but the sender already has their own
                # optimistic local copy of this message — echoing it back over
                # their own live socket would duplicate it in their thread. Skip
                # entirely: no WS echo, and no push either (the existing
                # `uid != from_user_id` guard below already excludes self-push,
                # so this is a no-op there, just made explicit up front).
                continue
            ws = self.active_connections.get(uid)
            if ws:
                # Recipient is online — deliver via WebSocket. A send can fail
                # even though the socket is still registered (e.g. the peer
                # dropped the connection but no close frame has reached us
                # yet). Left unguarded, that exception would propagate out of
                # send_msg into the SENDER's websocket_endpoint loop — one
                # stale recipient socket would silently kill an unrelated,
                # perfectly healthy connection. Evict the stale entry and
                # fall through to the offline push path instead.
                out_frame = frame
                if reply_fields and flags.is_enabled(message_replies.FLAG, uid):
                    out_frame = {**frame, **(message_replies.deleted_fields(reply["reply_to_id"])
                                             if uid in reply_blocked else reply_fields)}
                if mentions_public and flags.is_enabled(message_mentions.FLAG, uid):
                    out_frame = {**out_frame, "mentions": mentions_public}
                try:
                    await ws.send_json(out_frame)
                except Exception as e:
                    logger.warning("Send to %s failed, evicting stale connection: %s", uid, e)
                    self.active_connections.pop(uid, None)
                    ws = None
            if str(uid).lower() in mention_ids:
                # Mention push REPLACES the ordinary push for this user and bypasses the chat
                # mute and the online rule. Global "messages"
                # preference, no token and a message deleted meanwhile still suppress it.
                if await self._send_mention_push(
                        uid, device_tokens.get(uid), pref_off, sender_name, text, attachment_kind,
                        group_id, from_user_id, message_id):
                    continue
                # Rate limited: only the mention push is suppressed; the ordinary push rules
                # (mute, online suppression, preference) now apply as for a normal message.
            if not ws and uid != from_user_id:
                # Recipient is offline (or was just evicted above, whether by
                # a live send failure or the heartbeat eviction in
                # run_heartbeat_check) — send APNs push notification.
                #
                # Flagged, not fixed, here (task
                # 20260902-chat-push-notification-failure, step 1): if
                # `token` is missing (recipient never registered a device
                # token) or `send_push` itself fails (env mismatch retry
                # exhausted, expired token, etc.), this is a silent no-op —
                # only logged, no retry/backoff and no surfaced signal to the
                # sender or any monitoring. That's a separate, likely
                # lower-priority gap from the stale-connection root cause
                # this step addresses; out of scope here, left for future
                # triage per the intake spec's open questions.
                try:
                    token = device_tokens.get(uid)
                    if token and uid in muted_uids:
                        token = None  # muted: skip the push, keep in-thread delivery
                    if token and str(uid).lower() in pref_off:
                        token = None  # opted out of message pushes
                    if token:
                        # Attachment-only message (empty text) falls back to a
                        # per-kind label so the push isn't blank.
                        body = push_body(text, attachment_kind)

                        # Task 20260916-chat-push-deep-link: attach enough
                        # identifying data for the client's notification-tap
                        # handler to resolve the specific conversation, per
                        # architecture's payload_shape/discriminator decision
                        # -- mirrors the existing `action: "ring"` /
                        # `devotion_id`+`group_id` convention already used by
                        # the ring and session-created/reminder pushes above
                        # in this same call graph (devotion.py, scheduler.py).
                        # Only identifiers ride along here, never message
                        # text/content (push.py's send_push docstring).
                        if group_id:
                            # Group message: group_id is already this
                            # conversation's identity.
                            push_data = {"group_id": group_id, "action": "message"}
                        elif from_user_id:
                            # DM: synthesize the same sorted "uidA|uidB"
                            # room-key string the client's own
                            # ChatThreadViewModel.roomKey/useSessions.js
                            # already produce, so AppState.openSession(groupId:)
                            # can resolve it unmodified -- no new payload
                            # field or client-side navigation path needed.
                            room_key = "|".join(sorted([uid, from_user_id]))
                            push_data = {"group_id": room_key, "action": "message"}
                        else:
                            # Unresolvable shape: no group_id and no sender
                            # id. Shouldn't happen (from_user_id is required
                            # to reach this point), but per this project's
                            # explicit-error-handling posture (Q26/Q27), fail
                            # visibly with a log rather than silently sending
                            # a payload the client can't resolve to any
                            # conversation. Identifiers only in the log --
                            # never message text (Security Posture Q13).
                            logger.error(
                                "send_msg push to %s: no group_id or from_user_id -- "
                                "skipping unresolvable notification data payload.",
                                uid,
                            )
                            push_data = None

                        if push_data is not None:
                            await send_push(token, sender_name, body, data=push_data)
                except Exception as e:
                    logger.error("Push to %s failed: %s", uid, e)

    async def _send_mention_push(self, uid, token, pref_off, sender_name, text, attachment_kind,
                                 group_id, from_user_id, message_id) -> bool:
        """One mention push for a validated, unblocked mentioned recipient.
        Returns False only when the mention push limiter suppressed it (the caller then
        applies the ordinary push rules); True when handled (sent or deliberately skipped).
        Ids only in logs. Never raises."""
        try:
            if not token:
                logger.info("mention push skipped (no device token) recipient=%s", uid)
                return True
            if str(uid).lower() in pref_off:
                return True  # global "messages" opt-out
            self._execute("SELECT 1 FROM messages WHERE _id = %s::uuid AND deleted_at IS NULL", (message_id,))
            if self.cur.fetchone() is None:
                logger.info("mention push skipped (message deleted) message=%s", message_id)
                return True
            if not message_mentions.push_limiter.allow(from_user_id, uid):
                logger.info("mention push rate limited sender=%s recipient=%s message=%s", from_user_id, uid, message_id)
                return False
            if group_id:
                push_data = {"group_id": group_id, "action": "message", "mention": True}
            else:
                push_data = {"group_id": "|".join(sorted([uid, from_user_id])),
                             "action": "message", "mention": True}
            await send_push(token, mention_title(sender_name), push_body(text, attachment_kind), data=push_data)
        except Exception as e:
            logger.error("Mention push to %s failed: %s", uid, type(e).__name__)
        return True

    async def send_sig(self, payload: dict) -> None:
        """Relay a WebRTC signaling frame without persisting it.

        Args:
            payload: Signaling dict with at minimum ``to_users``.
        """
        for uid in payload.get("to_users", []):
            ws = self.active_connections.get(uid)
            if ws:
                try:
                    await ws.send_json(payload)
                except Exception as e:
                    # Same rationale as send_msg: don't let a stale recipient
                    # socket raise into the sender's connection loop.
                    logger.warning("Signal send to %s failed, evicting stale connection: %s", uid, e)
                    self.active_connections.pop(uid, None)

    async def broadcast(self, message: dict) -> None:
        """Send a message to every currently connected user.

        Args:
            message: Arbitrary JSON-serialisable payload to broadcast.
        """
        for ws in self.active_connections.values():
            await ws.send_json(message)
