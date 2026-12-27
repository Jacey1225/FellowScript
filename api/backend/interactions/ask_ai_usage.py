"""Ask AI usage ledger and free allowance gate (task 20261209-ask-ai-free-usage-limit).

Two halves:

- Recording (always on, no flag): ``record_usage`` is called by
  ``openrouter_client`` after every model call that has a user. It upserts one
  aggregate row per (user, local day, model, purpose, charged) in
  ``ask_ai_usage`` with an atomic ``ON CONFLICT DO UPDATE``, so concurrent
  sockets or devices never lose a charge. No message content is stored.

- Enforcement (flag ``ask_ai_free_usage_limit``, ships off):
  ``check_allowance(user_id)`` is the single pre-flight gate, called once per
  user message in ``AgentManager.connect_agent`` before the verse-ask branch
  splits off and before the chat turn is saved, so it covers ``/ask-ai/ws``
  and the legacy ``/agent/ws`` route alike. Subscribed users (active,
  trialing, grace, group, admin comp: ``LimitsManager.is_subscribed``) are
  always allowed and never charged. A free user is blocked when the charged
  weighted tokens for their local day reach ``daily_weighted_tokens`` or the
  local calendar month reaches ``monthly_weighted_tokens``
  (``api/config/free_limits.json`` ``ask_ai``). Any lookup error propagates
  and the caller fails closed (visible error frame, no model call).

Overshoot: no lock is held across a model call, so each concurrent socket can
finish one in-flight answer after the allowance is used up (worst case about
28k weighted tokens per socket for a grounded answer with one regenerate).
The per-connection rate limit and the monthly ceiling bound it further.

Day boundary: the user's ``users.timezone`` (the same source the scheduler
uses), UTC when it is missing or invalid. Switching timezone east can start a
new day early; the monthly ceiling bounds that. Rows dated after the current
local day (a switch west) still count toward today, so that direction can't
reset anything.

Other Ask AI builds (trusted-sources) don't add a parallel cap: they call
``openrouter_client.chat_completion`` / ``charge_fixed`` and rely on this gate.
"""
from __future__ import annotations

import logging
import re
from dataclasses import dataclass
from datetime import date, datetime, time, timedelta, timezone
from typing import Optional
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from backend.interactions.ask_ai_crisis import CARE_OPENER
from backend.interactions import flags
from backend.subscription.limits import LimitsManager
from schemas.subscription import ASK_AI_LIMITS

logger = logging.getLogger(__name__)

FLAG = "ask_ai_free_usage_limit"
RESOURCE = "ask_ai"
LIMIT_CODE = "ask_ai_limit"
INPUT_TOO_LONG_CODE = "ask_ai_input_too_long"
UNAVAILABLE_CODE = "ask_ai_usage_unavailable"

DAILY_LIMIT = ASK_AI_LIMITS["daily_weighted_tokens"]
MONTHLY_LIMIT = ASK_AI_LIMITS["monthly_weighted_tokens"]
SEARCH_WEIGHTED_TOKENS = ASK_AI_LIMITS["search_weighted_tokens"]
RETENTION_DAYS = ASK_AI_LIMITS["retention_days"]
MAX_INPUT_CHARS = ASK_AI_LIMITS["max_input_chars"]

# iOS verse ask replaces any server text matching this (case-insensitive
# substring) with its generic rate-limit copy, so user-facing copy here must
# never match it.
_IOS_RATE_COPY_RE = re.compile(r"too many|slow down|rate", re.IGNORECASE)

DAILY_LIMIT_COPY = "You've used today's free Ask AI allowance. It resets at {time}. Subscribe for unlimited Ask AI."
MONTHLY_LIMIT_COPY = ("You've used this month's free Ask AI allowance. It resets on {date}. "
                      "Subscribe for unlimited Ask AI.")
INPUT_TOO_LONG_COPY = "That message is too long for free Ask AI. Shorten it to {limit} characters or less."
UNAVAILABLE_COPY = "Ask AI isn't available right now. Please try again in a moment."

# A blocked message from someone in crisis gets the care text instead, then one
# of these (no upsell).
CARE_LIMIT_COPY = "Your message wasn't answered because your free Ask AI allowance is used up."
CARE_TOO_LONG_COPY = ("Your message wasn't answered because it is too long. To ask it, shorten it to "
                      "{limit} characters or less.")

for _copy in (DAILY_LIMIT_COPY, MONTHLY_LIMIT_COPY, INPUT_TOO_LONG_COPY, UNAVAILABLE_COPY,
              CARE_OPENER, CARE_LIMIT_COPY, CARE_TOO_LONG_COPY):
    assert not _IOS_RATE_COPY_RE.search(_copy), _copy


def enforcement_enabled(user_id: str) -> bool:
    """True when the free allowance is enforced for this user (flag, canary ok)."""
    return flags.is_enabled(FLAG, user_id)


# ── Time helpers ─────────────────────────────────────────────────────────────
def _zone(tzname: Optional[str]) -> ZoneInfo:
    if tzname:
        try:
            return ZoneInfo(tzname)
        except (ZoneInfoNotFoundError, ValueError, TypeError):
            pass
    return ZoneInfo("UTC")


def _user_zone(cur, user_id: str) -> ZoneInfo:
    cur.execute("SELECT timezone FROM users WHERE _id = %s", (user_id,))
    row = cur.fetchone()
    return _zone(row[0] if row else None)


def _local_midnight(day: date, zone: ZoneInfo) -> datetime:
    return datetime.combine(day, time(0), tzinfo=zone)


def _next_month(day: date) -> date:
    return (day.replace(day=28) + timedelta(days=4)).replace(day=1)


# ── Recording ────────────────────────────────────────────────────────────────
def record_usage(user_id: str, *, purpose: str, charged_purpose: bool, model: str,
                 prompt_tokens: int, completion_tokens: int, weighted_tokens: int,
                 cost_microusd: int) -> None:
    """Add one call to the user's ledger row for their local day. Raises on a
    DB error (the caller decides whether that is fatal)."""
    db = LimitsManager()
    try:
        charged = bool(charged_purpose) and not db.is_subscribed(user_id)
        zone = _user_zone(db.cur, user_id)
        period = datetime.now(timezone.utc).astimezone(zone).date()
        db.cur.execute(
            "INSERT INTO ask_ai_usage (user_id, period_date, model, purpose, charged, calls, "
            "prompt_tokens, completion_tokens, weighted_tokens, cost_microusd, updated_at) "
            "VALUES (%s, %s, %s, %s, %s, 1, %s, %s, %s, %s, NOW()) "
            "ON CONFLICT (user_id, period_date, model, purpose, charged) DO UPDATE SET "
            "calls = ask_ai_usage.calls + 1, "
            "prompt_tokens = ask_ai_usage.prompt_tokens + EXCLUDED.prompt_tokens, "
            "completion_tokens = ask_ai_usage.completion_tokens + EXCLUDED.completion_tokens, "
            "weighted_tokens = ask_ai_usage.weighted_tokens + EXCLUDED.weighted_tokens, "
            "cost_microusd = ask_ai_usage.cost_microusd + EXCLUDED.cost_microusd, "
            "updated_at = NOW()",
            (user_id, period, model[:200], purpose, charged, int(prompt_tokens), int(completion_tokens),
             int(weighted_tokens), int(cost_microusd)),
        )
        db.conn.commit()
    except Exception:
        try:
            db.conn.rollback()
        except Exception:
            pass
        raise
    finally:
        db.close()


# ── Allowance ────────────────────────────────────────────────────────────────
@dataclass(frozen=True)
class Allowance:
    allowed: bool
    unlimited: bool
    period: str                     # "day" or "month": the window that binds
    used: int                       # in that window
    limit: int
    remaining: Optional[int]        # None when unlimited
    resets_at: Optional[datetime]   # None when unlimited
    daily_used: int
    daily_limit: int
    monthly_used: int
    monthly_limit: int
    zone: ZoneInfo

    @property
    def percent_used(self) -> Optional[int]:
        if self.unlimited:
            return None
        return min(100, (self.used * 100) // self.limit)

    def detail(self) -> dict:
        """The limit-detail shape the clients' upgrade prompts already read."""
        return {
            "resource": RESOURCE,
            "allowed": self.allowed,
            "unlimited": self.unlimited,
            "used": self.used,
            "limit": self.limit,
            "remaining": self.remaining,
            "resets_at": self.resets_at.isoformat() if self.resets_at else None,
            "period": self.period,
        }

    def message(self) -> str:
        if self.resets_at is None:
            return UNAVAILABLE_COPY
        local = self.resets_at.astimezone(self.zone)
        if self.period == "month":
            return MONTHLY_LIMIT_COPY.format(date=f"{local:%B} {local.day}")
        clock = local.strftime("%I:%M %p").lstrip("0")
        if self.zone.key == "UTC":
            clock += " UTC"
        return DAILY_LIMIT_COPY.format(time=clock)


def compute_allowance(db: LimitsManager, user_id: str, subscribed: Optional[bool] = None,
                      now: Optional[datetime] = None) -> Allowance:
    """Allowance on ``db``'s connection. Errors propagate (fail closed)."""
    if subscribed is None:
        subscribed = db.is_subscribed(user_id)
    zone = _user_zone(db.cur, user_id)
    if subscribed:
        return Allowance(True, True, "day", 0, DAILY_LIMIT, None, None, 0, DAILY_LIMIT, 0, MONTHLY_LIMIT, zone)
    local_now = (now or datetime.now(timezone.utc)).astimezone(zone)
    today = local_now.date()
    month_start = today.replace(day=1)
    db.cur.execute(
        "SELECT COALESCE(SUM(weighted_tokens) FILTER (WHERE period_date >= %s), 0), "
        "COALESCE(SUM(weighted_tokens), 0) "
        "FROM ask_ai_usage WHERE user_id = %s AND charged AND period_date >= %s",
        (today, user_id, month_start),
    )
    daily_used, monthly_used = (int(v) for v in db.cur.fetchone())
    daily_rem = DAILY_LIMIT - daily_used
    monthly_rem = MONTHLY_LIMIT - monthly_used
    if monthly_rem < daily_rem:
        period, used, limit, reset = "month", monthly_used, MONTHLY_LIMIT, _next_month(today)
    else:
        period, used, limit, reset = "day", daily_used, DAILY_LIMIT, today + timedelta(days=1)
    remaining = max(0, min(daily_rem, monthly_rem))
    return Allowance(
        allowed=remaining > 0, unlimited=False, period=period, used=used, limit=limit,
        remaining=remaining, resets_at=_local_midnight(reset, zone),
        daily_used=daily_used, daily_limit=DAILY_LIMIT,
        monthly_used=monthly_used, monthly_limit=MONTHLY_LIMIT, zone=zone,
    )


def check_allowance(user_id: str) -> Allowance:
    """Pre-flight gate on its own connection. Raises on any lookup error; the
    caller must then fail closed (no model call)."""
    if not user_id:
        raise ValueError("check_allowance needs a user_id")
    db = LimitsManager()
    try:
        return compute_allowance(db, user_id)
    finally:
        db.close()


def usage_view(db: LimitsManager, user_id: str, subscribed: bool) -> dict:
    """The additive ``ask_ai`` key of ``LimitsManager.usage_summary``."""
    a = compute_allowance(db, user_id, subscribed=subscribed)
    return {
        "unlimited": a.unlimited,
        "enforced": enforcement_enabled(user_id),
        "period": a.period,
        "used": a.used,
        "limit": a.limit,
        "remaining": a.remaining,
        "percent_used": a.percent_used,
        "resets_at": a.resets_at.isoformat() if a.resets_at else None,
        "daily_used": a.daily_used,
        "daily_limit": a.daily_limit,
        "monthly_used": a.monthly_used,
        "monthly_limit": a.monthly_limit,
    }


# ── WebSocket frames ─────────────────────────────────────────────────────────
def limit_frame(a: Allowance, agent_id: str, chat_id: str, ephemeral: bool) -> dict:
    """Coded error frame for a blocked message. Carries only the caller's own usage."""
    frame = {
        "role": "error",
        "code": LIMIT_CODE,
        "content": a.message(),
        **a.detail(),
        "agent_id": agent_id,
        "chat_id": chat_id,
        "timestamp": str(datetime.now()),
    }
    if ephemeral:
        frame["ephemeral"] = True
    return frame


def input_too_long_frame(agent_id: str, chat_id: str, length: int) -> dict:
    return {
        "role": "error",
        "code": INPUT_TOO_LONG_CODE,
        "content": INPUT_TOO_LONG_COPY.format(limit=f"{MAX_INPUT_CHARS:,}"),
        "resource": "ask_ai_input_chars",
        "allowed": False,
        "unlimited": False,
        "used": length,
        "limit": MAX_INPUT_CHARS,
        "remaining": 0,
        "agent_id": agent_id,
        "chat_id": chat_id,
        "timestamp": str(datetime.now()),
    }


def care_frame(note: str, agent_id: str, chat_id: str, ephemeral: bool) -> dict:
    """Sent in place of a block frame to someone in crisis. It is an ordinary
    reply, not an error: web and iOS show their own copy for ``ask_ai_limit`` and
    ignore its ``content``, but both display a reply. Never saved."""
    frame = {
        "role": "assistant",
        "content": f"{CARE_OPENER}\n\n{note}",
        "agent_id": agent_id,
        "chat_id": chat_id,
        "timestamp": str(datetime.now()),
    }
    if ephemeral:
        frame["ephemeral"] = True
    return frame


def unavailable_frame(agent_id: str, chat_id: str, ephemeral: bool) -> dict:
    frame = {
        "role": "error",
        "code": UNAVAILABLE_CODE,
        "content": UNAVAILABLE_COPY,
        "agent_id": agent_id,
        "chat_id": chat_id,
        "timestamp": str(datetime.now()),
    }
    if ephemeral:
        frame["ephemeral"] = True
    return frame


# ── Retention ────────────────────────────────────────────────────────────────
def prune(retention_days: int = RETENTION_DAYS) -> int:
    """Delete ledger rows older than ``retention_days``. Returns the count."""
    db = LimitsManager()
    try:
        db.cur.execute(
            "DELETE FROM ask_ai_usage WHERE period_date < CURRENT_DATE - %s::int",
            (int(retention_days),),
        )
        n = db.cur.rowcount
        db.conn.commit()
        return n
    except Exception:
        db.conn.rollback()
        raise
    finally:
        db.close()
