"""DB-backed feature flags (off / canary / on) with a fail-closed reader.

Flags live in the ``feature_flags`` table (DDL module ``flags``), not in a
JSON file, so a flip needs no deploy: ``PUT /admin/flags/{name}`` or
``python -m backend.admin_flags``. Claude/the pipeline never flips a flag.

Reader rules:
- One query reads every row; the snapshot is cached per process for
  ``CACHE_TTL_SECONDS`` (the API runs a single uvicorn process).
- Fail CLOSED: any DB error answers "off" for every flag (never a stale "on")
  and logs one WARNING per minute.
- Unknown flag name: off.
- ``canary``: on only for user ids in the flag's canary list; a flag
  registered ``no_canary`` treats a stored ``canary`` state as off.
- ``invalidate()`` drops the cache (the writers call it).

Registry: ``register()`` declares a flag's attributes. ``no_canary`` flags
accept only off/on; ``exposed_in_capabilities`` flags appear in
``GET /app/capabilities`` ``features``. ``testflight_only`` flags are off
unless the caller passes ``testflight=True``, meaning the SESSION proved a
TestFlight install (backend/interactions/testflight.py); a caller with no
session context gets off. Later tasks add a flag with one
``register()`` call (the DDL seed list is only a convenience, the writer
upserts).

Log wording: the CloudWatch watchdog treats the bare word ERROR as a
detection, so non-error lines here say "failed".
"""
from __future__ import annotations

import logging
import threading
import time
import uuid
from dataclasses import dataclass

from db import DBManager

logger = logging.getLogger(__name__)
audit_logger = logging.getLogger("admin_audit")

STATES = ("off", "canary", "on")
CACHE_TTL_SECONDS = 10.0
WARN_INTERVAL_SECONDS = 60.0
MAX_CANARY_IDS = 500


class FlagError(Exception):
    """Base class for writer validation failures."""


class UnknownFlagError(FlagError):
    pass


class InvalidFlagStateError(FlagError):
    pass


class InvalidCanaryError(FlagError):
    pass


@dataclass(frozen=True)
class FlagSpec:
    name: str
    no_canary: bool = False
    exposed_in_capabilities: bool = True
    testflight_only: bool = False


_REGISTRY: dict[str, FlagSpec] = {}


def register(name: str, *, no_canary: bool = False, exposed_in_capabilities: bool = True,
             testflight_only: bool = False) -> FlagSpec:
    spec = FlagSpec(name=name, no_canary=no_canary, exposed_in_capabilities=exposed_in_capabilities,
                    testflight_only=testflight_only)
    _REGISTRY[name] = spec
    invalidate()
    return spec


def registry() -> dict[str, FlagSpec]:
    """A copy of the registry (insertion order = registration order)."""
    return dict(_REGISTRY)


# -- cache --------------------------------------------------------------------

_lock = threading.Lock()
_snapshot: dict[str, tuple[str, frozenset[str]]] | None = None
_snapshot_at = 0.0
_last_warn = 0.0


def invalidate() -> None:
    global _snapshot, _snapshot_at
    with _lock:
        _snapshot = None
        _snapshot_at = 0.0


register("chat_pagination")
register("chat_pagination_dm")
register("threads")
register("message_delete")
# Chat message emoji reactions (task 20261010-chat-reactions). Ships OFF.
register("message_reactions")
# Pinned messages in DMs and groups (task 20261012-message-pins). Ships OFF; never flipped by the pipeline.
register("message_pins")
# Verse and note shares in DMs/groups (task 20261012-share-verses-notes-in-chat). Ships OFF; never flipped by the pipeline.
register("chat_shared_objects")
# Media list for the group info chip row (task 20261023-group-info-row): gates
# GET /groups/{u}/{g}/media and the Media chip. Exposed in capabilities as
# features.group_media. Ships OFF; never flipped by the pipeline.
register("group_media")
# Announcements as chat timeline lines (task 20261030-chat-announcements): gates the post_to_chat create
# field, the timeline line, its payload/frames. Exposed in capabilities as features.chat_announcements.
# Ships OFF; never flipped by the pipeline.
register("chat_announcements")
register("explorer_publish")
register("explorer_browse", no_canary=True)
register("join_requests")
register("join_request_push")
# Owner email on a new join request (task 20261011-join-requests-ios-email). Ships OFF.
register("join_request_email")
# Creator Affiliates page (task 20261007-affiliates-page): off/on only, exposed via no capability.
register("affiliates", no_canary=True, exposed_in_capabilities=False)
# Affiliate payout details (task 20261008-affiliate-payout-details): nested inside
# ``affiliates``; off/on only, server-side only. Ships OFF.
register("affiliate_payouts", no_canary=True, exposed_in_capabilities=False)
# Content encryption at rest (task 20261008-content-encryption-at-rest): gates WRITE
# encryption only; reads always handle plaintext and ciphertext. Off/on only,
# server-side only, ships OFF.
register("content_encryption_write", no_canary=True, exposed_in_capabilities=False)
register("agent_chats")
# Per-chat memory for agent chats (windowed history + rolling summary). Needs
# agent_chats on too; server-side only, so not exposed in capabilities.
register("agent_chat_memory", exposed_in_capabilities=False)
# Emoji reactions on Bible verses (task 20261009-verse-reactions): optional emoji on
# highlights. Gates server acceptance of emoji and the iOS UI. Ships OFF.
register("verse_reactions")
# Announcement title fonts and background themes (task 20261009-announcements-advanced,
# parts C and D). Exposed in capabilities so the iOS form can hide the controls. Ship OFF.
register("announcement_title_font")
register("announcement_bg_theme")
# Announcement attachments (task 20261009-announcements-advanced, part E): links,
# gallery, event payment handles (display only), RSVP capacity. Ship OFF.
register("announcement_links")
register("announcement_gallery")
register("announcement_payments")
register("announcement_rsvp")
# Optional free-text announcement location (task 20261010-announcement-location-chat-replies).
# Exposed in capabilities so the iOS form can hide the field. Ships OFF.
register("announcement_location")
register("announcement_polls")
# In-call screen share SENDING (task 20261009-session-ui-redesign). Client gate for the
# Share Screen control; receiving content shares is always on. Ships OFF.
register("screen_share_enabled")
# Discussion rooms: private breakout Chime meetings tied to a live session (task
# 20261009-discussion-rooms). Gates every /session-rooms route (flag off = uniform 404)
# and the iOS UI via capabilities. Canary allowed. Ships OFF.
register("discussion_rooms")
# Push to a message author when someone reacts (coalesced), and push to friends when a
# friend highlights a verse (task 20261010-reaction-highlight-push). Evaluated for the
# RECIPIENT. Exposed in capabilities so iOS can show the friend-highlight toggle. Ship OFF.
register("message_reaction_push")
register("friend_highlight_push")
# Reply to a specific chat message (group + DM; task 20261010-announcement-location-chat-replies).
# Gates server acceptance of ``reply_to`` on send and the reply fields in payloads/frames; exposed in
# capabilities for the iOS UI. Canary allowed. Ships OFF.
register("chat_replies")
# @mentions in chat (task 20261017-chat-mentions). Gates server acceptance of ``mentions`` on send,
# the mention push, the ``mentions`` key in payloads/frames and GET .../mention-members; exposed in
# capabilities for the clients' picker. Canary allowed. Ships OFF.
register("chat_mentions")
# Ask AI / single default agent (task 20261106-remove-agents-ask-ai). Gates the agent-id-free
# /ask-ai routes, legacy /agent/* id remapping onto the canonical agent, the user-wide chat cap,
# call-time default prompt and the fixed scheduled-devotion push copy. Implies multi-chat.
# Exposed in capabilities for clients. Ships OFF; flip only AFTER the merge script has run.
register("ask_ai_default_agent")
# Voice messages in DMs, groups and threads (task 20261128-chat-voice-messages). Gates the voice
# upload URL, voice sends on both paths and the clients' record control (sender's state). Playback,
# rendering, deletion and reporting are never gated. Canary allowed. Ships OFF.
register("voice_messages")
# Ask AI free usage allowance (task 20261209-ask-ai-free-usage-limit). Gates ENFORCEMENT only: the
# pre-flight block (ask_ai_limit frame) and the free-user input cap in connect_agent. Metering and the
# usage ledger are always on. Server-side only (clients read GET .../usage "ask_ai".enforced). Canary
# allowed. Ships OFF; flip only on Jacey's yes after real usage data confirms the allowance size.
register("ask_ai_free_usage_limit", exposed_in_capabilities=False)
# Ask AI trusted-sources grounding (task 20261208-ask-ai-trusted-sources): every user-facing Ask AI answer
# (chats page and Bible verse ask) comes only from allowlisted trusted sources, with citations and a verify
# gate. Server-side only, so not in capabilities. Ships OFF; never flipped by the pipeline.
register("ask_ai_trusted_sources", exposed_in_capabilities=False)

# Ask AI evidence gate (task 20261222-ask-ai-evidence-gate): skip the search for messages that need no
# sources (small talk, rework of a sourced answer, app how-to, plain verse lookup). Only read inside the
# ask_ai_trusted_sources path. Server-side only. Ships OFF; never flipped by the pipeline.
register("ask_ai_evidence_gate", exposed_in_capabilities=False)

# Friends' highlights in the reader and joined verse passages (task 20261227-joined-highlights-fellowship).
# Gate the new endpoints (404 when off) and the clients' new UI. The "Share my highlights" setting and its
# enforcement are never flagged. Ship OFF; never flipped by the pipeline.
register("friend_highlights")
register("highlight_passages")

# Live group-note editing (task 20270101-collab-note-editing): gates the note WebSocket, CRDT storage
# and the live rules on PUT /notes. Exposed in capabilities. Ships OFF; never flipped by the pipeline.
register("live_notes", testflight_only=True)
# Autosave in the note editors (same task): a client capability only; off means today's Save
# button. Independent of live_notes. Ships OFF; never flipped by the pipeline.
register("note_autosave", testflight_only=True)


def _load_snapshot() -> dict[str, tuple[str, frozenset[str]]]:
    db = DBManager()
    try:
        db.cur.execute("SELECT name, state, canary_user_ids::text[] FROM feature_flags")
        return {
            name: (state, frozenset(str(u).lower() for u in (canary or [])))
            for name, state, canary in db.cur.fetchall()
        }
    finally:
        db.close()


def _warn_once_per_minute() -> None:
    global _last_warn
    now = time.monotonic()
    if now - _last_warn >= WARN_INTERVAL_SECONDS or _last_warn == 0.0:
        _last_warn = now
        logger.warning("feature flag lookup failed; treating every flag as off")


def get_snapshot() -> dict[str, tuple[str, frozenset[str]]]:
    """Current ``{name: (state, canary_ids)}``; empty (all off) when the read fails."""
    global _snapshot, _snapshot_at
    now = time.monotonic()
    with _lock:
        if _snapshot is not None and now - _snapshot_at < CACHE_TTL_SECONDS:
            return _snapshot
    try:
        snap = _load_snapshot()
    except Exception:  # noqa: BLE001 - fail closed on anything
        with _lock:
            _warn_once_per_minute()
            _snapshot = None
        return {}
    with _lock:
        _snapshot = snap
        _snapshot_at = time.monotonic()
    return snap


def _evaluate(snap, name: str, user_id: str | None, testflight: bool = False) -> bool:
    spec = _REGISTRY.get(name)
    row = snap.get(name)
    if spec is None or row is None:
        return False
    if spec.testflight_only and testflight is not True:
        return False
    state, canary = row
    if state == "on":
        return True
    if state == "canary":
        if spec.no_canary or not user_id:
            return False
        return str(user_id).lower() in canary
    return False


def is_enabled(name: str, user_id: str | None = None, *, testflight: bool = False) -> bool:
    return _evaluate(get_snapshot(), name, user_id, testflight)


def is_active(name: str) -> bool:
    """True when the flag is on for anyone (``on``, or canary with a non-empty list)."""
    spec = _REGISTRY.get(name)
    row = get_snapshot().get(name)
    if spec is None or row is None:
        return False
    state, canary = row
    return state == "on" or (state == "canary" and not spec.no_canary and bool(canary))


def evaluate_all(user_id: str | None = None, *, exposed_only: bool = False,
                 testflight: bool = False) -> dict[str, bool]:
    """One snapshot read, every registered flag evaluated for ``user_id``."""
    snap = get_snapshot()
    return {
        name: _evaluate(snap, name, user_id, testflight)
        for name, spec in _REGISTRY.items()
        if spec.exposed_in_capabilities or not exposed_only
    }


# -- writer -------------------------------------------------------------------

def _clean_canary_ids(cur, ids) -> list[str]:
    if not isinstance(ids, (list, tuple)) or len(ids) > MAX_CANARY_IDS:
        raise InvalidCanaryError("invalid canary list")
    out: list[str] = []
    for raw in ids:
        try:
            if not isinstance(raw, str):
                raise ValueError
            out.append(str(uuid.UUID(raw)))
        except ValueError:
            raise InvalidCanaryError("invalid canary list") from None
    out = list(dict.fromkeys(out))
    if out:
        cur.execute("SELECT _id::text FROM users WHERE _id = ANY(%s::uuid[])", (out,))
        found = {r[0] for r in cur.fetchall()}
        if any(i not in found for i in out):
            raise InvalidCanaryError("invalid canary list")
    return out


def set_flag(name: str, state: str, canary_user_ids=None, *, actor: str) -> dict:
    """Validate and persist a flag change; the single writer for API and CLI.

    ``canary_user_ids`` None keeps the stored list. Raises FlagError subclasses
    (route -> 404/422). Logs one INFO audit line (ids and counts only).
    """
    spec = _REGISTRY.get(name)
    if spec is None:
        raise UnknownFlagError("unknown flag")
    if state not in STATES:
        raise InvalidFlagStateError("invalid state")
    if spec.no_canary and (state == "canary" or canary_user_ids):
        raise InvalidFlagStateError("flag does not support canary")
    db = DBManager()
    try:
        cur = db.cur
        ids = None if canary_user_ids is None else _clean_canary_ids(cur, canary_user_ids)
        if ids is None:
            cur.execute(
                "INSERT INTO feature_flags (name, state, updated_at, updated_by) "
                "VALUES (%s, %s, NOW(), %s) "
                "ON CONFLICT (name) DO UPDATE SET state = EXCLUDED.state, "
                "updated_at = NOW(), updated_by = EXCLUDED.updated_by "
                "RETURNING canary_user_ids::text[]",
                (name, state, actor),
            )
        else:
            cur.execute(
                "INSERT INTO feature_flags (name, state, canary_user_ids, updated_at, updated_by) "
                "VALUES (%s, %s, %s::uuid[], NOW(), %s) "
                "ON CONFLICT (name) DO UPDATE SET state = EXCLUDED.state, "
                "canary_user_ids = EXCLUDED.canary_user_ids, "
                "updated_at = NOW(), updated_by = EXCLUDED.updated_by "
                "RETURNING canary_user_ids::text[]",
                (name, state, ids, actor),
            )
        canary_count = len(cur.fetchone()[0] or [])
        db.conn.commit()
    except Exception:
        db.conn.rollback()
        raise
    finally:
        db.close()
    invalidate()
    audit_logger.info("FLAG_CHANGE name=%s state=%s actor=%s canary_count=%d",
                      name, state, actor, canary_count)
    return {"name": name, "state": state, "canary_count": canary_count}


def list_flags() -> list[dict]:
    """Registered flags with their stored state (DB read, not cached)."""
    snap = _load_snapshot()
    rows = []
    for name, spec in _REGISTRY.items():
        state, canary = snap.get(name, ("off", frozenset()))
        rows.append({"name": name, "state": state, "canary_count": len(canary),
                     "no_canary": spec.no_canary,
                     "exposed_in_capabilities": spec.exposed_in_capabilities})
    return rows
