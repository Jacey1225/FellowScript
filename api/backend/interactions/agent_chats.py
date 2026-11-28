"""Multiple chats per (user, agent) (flag ``agent_chats``).

``AgentChatStore`` wraps an open ``AgentManager`` connection. Every method is
scoped to ``db.user_id`` and every chat lookup re-checks the chat belongs to
BOTH the caller and the named agent, so a guessed chat id never reads or
writes another user's (or another agent's) chat. Callers must have confirmed
``owns_agent(agent_id)`` first. Unknown or unowned ids resolve to ``None``
(the route answers 404); nothing is ever created or substituted on a miss.

Legacy rows (``agent_messages.chat_id IS NULL``) are adopted into one
deterministic default chat per (user, agent) the first time it is needed. That
chat is only ever inserted to hold such rows, so a deleted chat stays deleted
and a user may have no chats at all.

Never logs message content or titles: ids only.
"""
from __future__ import annotations

import logging
import unicodedata
import uuid
from typing import Optional

import psycopg2

from backend import content_store
from backend.errors import SaveFailedError
from backend.interactions import flags
from backend.interactions.agent_chats_config import get_agent_chats_config

logger = logging.getLogger(__name__)

_DEFAULT_NS = uuid.UUID("6f1d3a52-0c43-4e0e-9d57-5d1b7a0c9a11")
_COLS = "_id, title, created_at, last_message_at"


class ChatLimitError(Exception):
    """The agent already has ``max_chats_per_agent`` chats."""


class ChatTitleError(ValueError):
    """A user-supplied title was rejected; ``code`` is a stable API code."""

    def __init__(self, code: str, message: str):
        super().__init__(message)
        self.code = code
        self.message = message


ASK_AI_FLAG = "ask_ai_default_agent"


def ask_ai_enabled(user_id: str) -> bool:
    return flags.is_enabled(ASK_AI_FLAG, user_id)


def multi_chat_enabled(user_id: str) -> bool:
    """Multi-chat is on via its own flag or implied by Ask AI."""
    return flags.is_enabled("agent_chats", user_id) or ask_ai_enabled(user_id)


def default_chat_id(user_id: str, agent_id: str) -> str:
    return str(uuid.uuid5(_DEFAULT_NS, f"{user_id}:{agent_id}"))


def valid_uuid(value) -> bool:
    try:
        uuid.UUID(str(value))
        return True
    except (ValueError, AttributeError, TypeError):
        return False


def make_title(text: str) -> str:
    return " ".join(text.split())[: get_agent_chats_config().auto_title_length]


def normalize_title(value) -> str:
    """A user-supplied chat title: control characters removed, whitespace
    collapsed and trimmed. Rejected (never truncated) when not a string, when
    nothing visible is left, or when longer than ``title_max_length`` code
    points."""
    if not isinstance(value, str):
        raise ChatTitleError("invalid_title", "A chat title is required.")
    kept = []
    for ch in value:
        if ch.isspace():
            kept.append(" ")
        # Cc: control characters (incl. NUL); Cs: lone surrogates.
        elif unicodedata.category(ch) not in ("Cc", "Cs"):
            kept.append(ch)
    title = " ".join("".join(kept).split())
    # A title made only of invisible format characters is blank to the user.
    if all(ch == " " or unicodedata.category(ch) == "Cf" for ch in title):
        raise ChatTitleError("title_empty", "A chat title can't be empty.")
    limit = get_agent_chats_config().title_max_length
    if len(title) > limit:
        raise ChatTitleError("title_too_long", f"A chat title can be at most {limit} characters.")
    return title


def _row(r) -> dict:
    return {
        "id": str(r[0]),
        "title": content_store.open_(r[0], content_store.F_AGENT_CHAT_TITLE, r[1]) or "",
        "created_at": r[2].isoformat() if r[2] else None,
        "last_message_at": r[3].isoformat() if r[3] else None,
    }


class AgentChatStore:
    def __init__(self, db):
        self.db = db
        self.user_id = db.user_id

    def _fail(self, op: str, e: Exception):
        self.db.conn.rollback()
        logger.error("DB_WRITE_FAILURE op=%s table=agent_chats error=%s", op, type(e).__name__)
        raise SaveFailedError()

    def _adopt_legacy(self, agent_id: str) -> None:
        """Move legacy NULL-chat_id rows into the default chat, creating that
        chat only if there are such rows. Does not commit."""
        cid = default_chat_id(self.user_id, agent_id)
        cur = self.db.cur
        cur.execute(
            "SELECT MIN(timestamp), MAX(timestamp) FROM agent_messages "
            "WHERE user_id = %s AND agent_id = %s AND chat_id IS NULL",
            (self.user_id, agent_id),
        )
        first_ts, last_ts = cur.fetchone()
        if last_ts is None:
            return
        # The default chat is auto-titled from the first user message. The
        # content may be ciphertext, so the title is derived in the app
        # (never LEFT(content, n) in SQL) and sealed under the chat id.
        cur.execute(
            "SELECT _id, content FROM agent_messages "
            "WHERE user_id = %s AND agent_id = %s AND chat_id IS NULL AND title = 'user' "
            "ORDER BY timestamp LIMIT 1",
            (self.user_id, agent_id),
        )
        first_user = cur.fetchone()
        auto_title = ""
        if first_user is not None:
            first_text = content_store.open_(first_user[0], content_store.F_AGENT_CONTENT, first_user[1]) or ""
            auto_title = first_text[: get_agent_chats_config().auto_title_length]
        cur.execute(
            "INSERT INTO agent_chats (_id, user_id, agent_id, title, created_at, last_message_at) "
            "VALUES (%s, %s, %s, %s, COALESCE(%s, NOW()), COALESCE(%s, NOW())) "
            "ON CONFLICT (_id) DO NOTHING",
            (cid, self.user_id, agent_id,
             content_store.seal(cid, content_store.F_AGENT_CHAT_TITLE, auto_title), first_ts, last_ts),
        )
        cur.execute(
            "UPDATE agent_messages SET chat_id = %s "
            "WHERE user_id = %s AND agent_id = %s AND chat_id IS NULL",
            (cid, self.user_id, agent_id),
        )
        cur.execute(
            "UPDATE agent_chats SET last_message_at = GREATEST(last_message_at, %s) "
            "WHERE _id = %s AND user_id = %s AND agent_id = %s",
            (last_ts, cid, self.user_id, agent_id),
        )

    def ensure_default_chat(self, agent_id: str) -> Optional[str]:
        """Adopt legacy NULL rows (creating the default chat only for them).
        Returns the default chat id if that chat exists, else None. Never
        creates an empty chat. Idempotent."""
        try:
            self._adopt_legacy(agent_id)
            self.db.conn.commit()
        except psycopg2.Error as e:
            self._fail("ensure_default", e)
        chat = self.get_chat(agent_id, default_chat_id(self.user_id, agent_id))
        return chat["id"] if chat else None

    def list_chats(self, agent_id: str) -> list[dict]:
        self.ensure_default_chat(agent_id)
        cur = self.db.cur
        try:
            cur.execute(
                f"SELECT {_COLS} FROM agent_chats WHERE user_id = %s AND agent_id = %s "
                "ORDER BY last_message_at DESC, _id DESC",
                (self.user_id, agent_id),
            )
            rows = cur.fetchall()
        except psycopg2.Error:
            self.db.conn.rollback()
            raise
        return [_row(r) for r in rows]

    def create_chat(self, agent_id: str) -> dict:
        self.ensure_default_chat(agent_id)
        cur = self.db.cur
        try:
            if ask_ai_enabled(self.user_id):
                # One default AI: the cap is on the user's total chats.
                cur.execute("SELECT COUNT(*) FROM agent_chats WHERE user_id = %s", (self.user_id,))
            else:
                cur.execute(
                    "SELECT COUNT(*) FROM agent_chats WHERE user_id = %s AND agent_id = %s",
                    (self.user_id, agent_id),
                )
            if cur.fetchone()[0] >= get_agent_chats_config().max_chats_per_agent:
                self.db.conn.rollback()
                raise ChatLimitError()
            cur.execute(
                f"INSERT INTO agent_chats (user_id, agent_id) VALUES (%s, %s) RETURNING {_COLS}",
                (self.user_id, agent_id),
            )
            row = cur.fetchone()
            self.db.conn.commit()
        except psycopg2.Error as e:
            self._fail("insert", e)
        return _row(row)

    def get_chat(self, agent_id: str, chat_id: str) -> Optional[dict]:
        """The chat iff it belongs to (caller, agent); otherwise None."""
        if not valid_uuid(chat_id):
            return None
        cur = self.db.cur
        try:
            cur.execute(
                f"SELECT {_COLS} FROM agent_chats WHERE _id = %s AND user_id = %s AND agent_id = %s",
                (str(uuid.UUID(str(chat_id))), self.user_id, agent_id),
            )
            row = cur.fetchone()
            # Do not sit idle in a transaction across a following model call.
            self.db.conn.commit()
        except psycopg2.Error:
            self.db.conn.rollback()
            raise
        return _row(row) if row else None

    def latest_chat_id(self, agent_id: str) -> Optional[str]:
        cur = self.db.cur
        try:
            cur.execute(
                "SELECT _id FROM agent_chats WHERE user_id = %s AND agent_id = %s "
                "ORDER BY last_message_at DESC, _id DESC LIMIT 1",
                (self.user_id, agent_id),
            )
            row = cur.fetchone()
            self.db.conn.commit()
        except psycopg2.Error:
            self.db.conn.rollback()
            raise
        return str(row[0]) if row else None

    def resolve(self, agent_id: str, chat_id: Optional[str]) -> Optional[str]:
        """Absent/empty chat_id (legacy clients) -> the default chat if it
        exists, else the most recent chat, else None (nothing is created). A
        given chat_id must be owned or the result is None (fail closed)."""
        if not chat_id:
            return self.ensure_default_chat(agent_id) or self.latest_chat_id(agent_id)
        chat = self.get_chat(agent_id, chat_id)
        return chat["id"] if chat else None

    def rename_chat(self, agent_id: str, chat_id: str, title: str) -> Optional[dict]:
        """Set a title already passed through ``normalize_title``. None when the
        chat is not (caller, agent)'s. ``last_message_at`` is not bumped."""
        if not valid_uuid(chat_id):
            return None
        cid = str(uuid.UUID(str(chat_id)))
        cur = self.db.cur
        try:
            cur.execute(
                "UPDATE agent_chats SET title = %s "
                f"WHERE _id = %s AND user_id = %s AND agent_id = %s RETURNING {_COLS}",
                (content_store.seal(cid, content_store.F_AGENT_CHAT_TITLE, title),
                 cid, self.user_id, agent_id),
            )
            row = cur.fetchone()
            self.db.conn.commit()
        except psycopg2.Error as e:
            self._fail("rename", e)
        return _row(row) if row else None

    def delete_chat(self, agent_id: str, chat_id: str) -> bool:
        """Hard-delete one of (caller, agent)'s chats; its messages cascade and
        its summary lives on the row. False when there is no such chat."""
        if not valid_uuid(chat_id):
            return False
        cid = str(uuid.UUID(str(chat_id)))
        cur = self.db.cur
        try:
            if cid == default_chat_id(self.user_id, agent_id):
                # Same transaction: unadopted legacy rows go with the chat
                # instead of recreating it on the next list.
                self._adopt_legacy(agent_id)
            cur.execute(
                "DELETE FROM agent_chats WHERE _id = %s AND user_id = %s AND agent_id = %s",
                (cid, self.user_id, agent_id),
            )
            if cur.rowcount != 1:
                self.db.conn.rollback()
                return False
            self.db.conn.commit()
        except psycopg2.Error as e:
            self._fail("delete", e)
        return True

    def get_messages(self, agent_id: str, chat_id: str) -> dict:
        return self.db.lookup(
            self.db.msg_table,
            {"agent_id": agent_id, "user_id": self.user_id, "chat_id": chat_id},
        )

    def touch(self, agent_id: str, chat_id: str, first_user_text: Optional[str] = None) -> None:
        """Bump last_message_at; set the auto-title if still blank."""
        try:
            self.db.cur.execute(
                "UPDATE agent_chats SET last_message_at = NOW(), "
                "title = CASE WHEN title = '' AND %s <> '' THEN %s ELSE title END "
                "WHERE _id = %s AND user_id = %s AND agent_id = %s",
                (content_store.seal(chat_id, content_store.F_AGENT_CHAT_TITLE, make_title(first_user_text or "")),) * 2
                + (chat_id, self.user_id, agent_id),
            )
            self.db.conn.commit()
        except psycopg2.Error as e:
            self._fail("touch", e)
