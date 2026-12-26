"""The one metered OpenRouter client (task 20261209-ask-ai-free-usage-limit).

Every OpenRouter chat-completion request in the codebase goes through
``chat_completion`` here. Nothing else may ``requests.post`` to ``BASEURL``
(a test pins this). The client:

- sends the request with the caller's model, messages, max_tokens and timeout,
  exactly as each call site did before;
- raises on an HTTP error or timeout exactly as before (``OpenRouterAuthError``
  for 401/403, a ``requests.HTTPError`` subclass, so existing callers that
  catch ``Exception`` or ``HTTPError`` behave the same). It never returns a
  fabricated string;
- reads OpenRouter's ``usage`` (prompt/completion tokens) and records it in the
  per-user ledger (``ask_ai_usage``) against ``user_id`` and ``purpose``. When
  ``usage`` is missing or zero it records a conservative estimate (input chars
  / 3 plus ``max_tokens``) and logs a warning. It never charges zero silently.

Unit: deepseek-equivalent weighted tokens. Each model's input and output
weights are its list price divided by the baseline model's list price
(``api/config/openrouter_models.json``), so ``weighted = prompt * w_in +
completion * w_out`` (rounded up). Raw tokens and a cost in micro-dollars are
stored next to it for cost analysis. An unpriced model is charged at the
highest configured weights, never at zero.

Purpose is a closed set. CHARGED purposes count against a free user's Ask AI
allowance. EXEMPT purposes are still recorded (``charged = false``) for cost
visibility. An unknown purpose raises ``ValueError`` before any request is
sent, so a new caller can't skip the meter by accident. A subscribed user's
calls are always recorded with ``charged = false``.

Heartbeat purposes (scheduled devotions: note, template, timeline) are exempt
only while free users have no scheduled devotions
(``free_limits.json`` ``counts.agent_events == 0``). Raising that value moves
them into CHARGED automatically.

A failed ledger write after a successful model call is logged and the real
answer is still returned: the pre-flight gate (``ask_ai_usage.check_allowance``)
is the fail-closed point, not the recorder.

Integration points for other Ask AI builds (for example the trusted-sources
grounding task): call ``chat_completion(..., user_id=<user>, purpose=
"ask_ai_answer" | "ask_ai_verify" | "ask_ai_classify")`` for every model call,
and ``charge_fixed(user_id, "ask_ai_search", <weighted tokens>)`` for a
non-token cost such as a web search (the configured size is
``ask_ai_usage.ASK_AI_LIMITS["search_weighted_tokens"]``). Do not add a
parallel cap or a second client.

``metered_purpose`` sets the purpose for ``AgentManager._call_api`` calls made
inside a ``with`` block on the current thread or task (for the heartbeat note
and session-summary paths, which share ``_call_api`` with the chat path). The
default purpose for ``_call_api`` is ``ask_ai_answer`` (charged), so an
unlabelled caller is charged rather than missed.
"""
from __future__ import annotations

import contextlib
import contextvars
import json
import logging
import math
import os
from dataclasses import dataclass
from pathlib import Path
from typing import Iterator, Optional

import requests
from dotenv import load_dotenv

from schemas.subscription import FREE_LIMITS

load_dotenv()

logger = logging.getLogger(__name__)

BASEURL = "https://openrouter.ai/api/v1/chat/completions"
HEADERS = {
    "Authorization": f"Bearer {os.getenv('OPENROUTER_API_KEY')}",
    "Content-Type":  "application/json",
}

# ── Purposes ─────────────────────────────────────────────────────────────────
PURPOSE_ANSWER = "ask_ai_answer"
PURPOSE_MEMORY_SUMMARY = "ask_ai_memory_summary"
PURPOSE_VERIFY = "ask_ai_verify"
PURPOSE_CLASSIFY = "ask_ai_classify"
PURPOSE_SEARCH = "ask_ai_search"
PURPOSE_LOOKUP = "ask_ai_lookup"      # names Scripture references to read
PURPOSE_HEARTBEAT_NOTE = "heartbeat_note"
PURPOSE_HEARTBEAT_TEMPLATE = "heartbeat_template"
PURPOSE_HEARTBEAT_TIMELINE = "heartbeat_timeline"
PURPOSE_SESSION_SUMMARY = "session_summary"
PURPOSE_DEBUG = "debug"

_ASK_AI_PURPOSES = frozenset({
    PURPOSE_ANSWER, PURPOSE_MEMORY_SUMMARY, PURPOSE_VERIFY, PURPOSE_CLASSIFY, PURPOSE_SEARCH,
    PURPOSE_LOOKUP,
})
HEARTBEAT_PURPOSES = frozenset({
    PURPOSE_HEARTBEAT_NOTE, PURPOSE_HEARTBEAT_TEMPLATE, PURPOSE_HEARTBEAT_TIMELINE,
})
# Scheduled devotions are paid-only while the free allowance is 0, so their
# model calls are unreachable for free users and stay exempt. If free users
# ever get scheduled devotions, those calls charge the allowance.
_HEARTBEATS_FREE = FREE_LIMITS["agent_events"] > 0
CHARGED_PURPOSES = _ASK_AI_PURPOSES | (HEARTBEAT_PURPOSES if _HEARTBEATS_FREE else frozenset())
EXEMPT_PURPOSES = (
    frozenset({PURPOSE_SESSION_SUMMARY, PURPOSE_DEBUG})
    | (frozenset() if _HEARTBEATS_FREE else HEARTBEAT_PURPOSES)
)
ALL_PURPOSES = CHARGED_PURPOSES | EXEMPT_PURPOSES
assert not (CHARGED_PURPOSES & EXEMPT_PURPOSES)


def validate_purpose(purpose: str) -> str:
    if purpose not in ALL_PURPOSES:
        raise ValueError(f"unknown OpenRouter call purpose {purpose!r}")
    return purpose


_CURRENT_PURPOSE: contextvars.ContextVar[str] = contextvars.ContextVar(
    "openrouter_call_purpose", default=PURPOSE_ANSWER
)


@contextlib.contextmanager
def metered_purpose(purpose: str) -> Iterator[None]:
    """Label ``AgentManager._call_api`` calls inside this block with ``purpose``."""
    token = _CURRENT_PURPOSE.set(validate_purpose(purpose))
    try:
        yield
    finally:
        _CURRENT_PURPOSE.reset(token)


def current_purpose() -> str:
    return _CURRENT_PURPOSE.get()


# ── Pricing config (eager, strict) ──────────────────────────────────────────
_PRICING_PATH = Path(__file__).resolve().parents[2] / "config" / "openrouter_models.json"


@dataclass(frozen=True)
class ModelPrice:
    input_usd_per_mtok: float
    output_usd_per_mtok: float
    weight_in: float
    weight_out: float


def _load_pricing() -> tuple[str, dict[str, ModelPrice]]:
    try:
        raw = json.loads(_PRICING_PATH.read_text())["openrouter_models"]
    except (OSError, ValueError, KeyError) as e:
        raise RuntimeError(f"openrouter_models.json missing or invalid: {e}") from None
    if not isinstance(raw, dict) or set(raw) != {"baseline_model", "models"}:
        raise RuntimeError("openrouter_models.json keys must be exactly baseline_model, models")
    models = raw["models"]
    if not isinstance(models, dict) or not models:
        raise RuntimeError("openrouter_models.json: models must be a non-empty object")

    def _price(v, name):
        if isinstance(v, bool) or not isinstance(v, (int, float)) or v <= 0:
            raise RuntimeError(f"openrouter_models.json: {name} must be a positive number")
        return float(v)

    prices: dict[str, tuple[float, float]] = {}
    for model, entry in models.items():
        if not isinstance(model, str) or not model.strip():
            raise RuntimeError("openrouter_models.json: model names must be non-empty strings")
        if not isinstance(entry, dict) or set(entry) != {"input_usd_per_mtok", "output_usd_per_mtok"}:
            raise RuntimeError(
                f"openrouter_models.json: {model} keys must be exactly input_usd_per_mtok, output_usd_per_mtok")
        prices[model] = (_price(entry["input_usd_per_mtok"], f"{model}.input_usd_per_mtok"),
                         _price(entry["output_usd_per_mtok"], f"{model}.output_usd_per_mtok"))
    baseline = raw["baseline_model"]
    if baseline not in prices:
        raise RuntimeError("openrouter_models.json: baseline_model must be one of models")
    base_in, base_out = prices[baseline]
    return baseline, {
        m: ModelPrice(p_in, p_out, p_in / base_in, p_out / base_out) for m, (p_in, p_out) in prices.items()
    }


BASELINE_MODEL, MODEL_PRICES = _load_pricing()
# Unpriced model: charge at the most expensive configured weights (never zero).
_FALLBACK_PRICE = ModelPrice(
    max(p.input_usd_per_mtok for p in MODEL_PRICES.values()),
    max(p.output_usd_per_mtok for p in MODEL_PRICES.values()),
    max(p.weight_in for p in MODEL_PRICES.values()),
    max(p.weight_out for p in MODEL_PRICES.values()),
)


def price_for(model: str) -> ModelPrice:
    price = MODEL_PRICES.get(model)
    if price is None:
        logger.warning("openrouter model has no configured price; charging at the highest weights")
        return _FALLBACK_PRICE
    return price


def weighted_tokens(model: str, prompt_tokens: int, completion_tokens: int) -> int:
    p = price_for(model)
    return max(1, math.ceil(prompt_tokens * p.weight_in + completion_tokens * p.weight_out))


def cost_microusd(model: str, prompt_tokens: int, completion_tokens: int) -> int:
    # USD per 1M tokens == micro-USD per token.
    p = price_for(model)
    return math.ceil(prompt_tokens * p.input_usd_per_mtok + completion_tokens * p.output_usd_per_mtok)


# ── Usage parsing ────────────────────────────────────────────────────────────
@dataclass(frozen=True)
class Usage:
    prompt_tokens: int
    completion_tokens: int
    estimated: bool


@dataclass(frozen=True)
class CompletionResult:
    content: str
    usage: Usage
    raw: dict


class OpenRouterAuthError(requests.HTTPError):
    """OpenRouter rejected the credential (HTTP 401/403)."""


def _message_chars(messages: list[dict]) -> int:
    total = 0
    for m in messages:
        c = m.get("content") if isinstance(m, dict) else None
        if isinstance(c, str):
            total += len(c)
        elif c is not None:
            total += len(json.dumps(c))
    return total


def _non_negative_int(v) -> Optional[int]:
    if isinstance(v, bool) or not isinstance(v, int) or v < 0:
        return None
    return v


def parse_usage(data, messages: list[dict], max_tokens: int) -> Usage:
    """OpenRouter's reported token counts, or a conservative estimate when they
    are missing, malformed or both zero (input chars / 3 plus ``max_tokens``)."""
    usage = data.get("usage") if isinstance(data, dict) else None
    if isinstance(usage, dict):
        p = _non_negative_int(usage.get("prompt_tokens"))
        c = _non_negative_int(usage.get("completion_tokens"))
        if p is not None and c is not None and (p + c) > 0:
            return Usage(p, c, False)
    logger.warning("openrouter response has no usable usage; charging a conservative estimate")
    return Usage(max(1, math.ceil(_message_chars(messages) / 3)), max(1, int(max_tokens)), True)


# ── Ledger hand-off ──────────────────────────────────────────────────────────
def _record(user_id: Optional[str], purpose: str, model: str, prompt_tokens: int,
            completion_tokens: int, weighted: int, cost: int) -> None:
    """Record one call. Never raises: a failure is logged (no content) and the
    caller's real result still goes back to the user."""
    if not user_id:
        # No user to attribute (monitoring/debug): log counts only.
        logger.info("openrouter usage purpose=%s model=%s prompt=%d completion=%d weighted=%d",
                    purpose, model, prompt_tokens, completion_tokens, weighted)
        return
    try:
        from backend.interactions import ask_ai_usage
        ask_ai_usage.record_usage(
            user_id, purpose=purpose, charged_purpose=purpose in CHARGED_PURPOSES, model=model,
            prompt_tokens=prompt_tokens, completion_tokens=completion_tokens,
            weighted_tokens=weighted, cost_microusd=cost,
        )
    except Exception as e:
        logger.error("ASK_AI_USAGE_RECORD_FAILED purpose=%s model=%s error=%s", purpose, model, type(e).__name__)


def chat_completion(model: str, messages: list[dict], max_tokens: int, timeout: float, *,
                    user_id: Optional[str], purpose: str,
                    extra_body: Optional[dict] = None) -> CompletionResult:
    """One OpenRouter chat completion, metered.

    Raises:
        ValueError: unknown ``purpose`` (before any request is sent).
        OpenRouterAuthError: HTTP 401/403.
        requests.RequestException: any other HTTP error or a timeout.
        KeyError/IndexError/TypeError: a response with no choices, as before.
    """
    validate_purpose(purpose)
    body = {"model": model, "messages": messages, "max_tokens": max_tokens}
    if extra_body:
        reserved = set(extra_body) & set(body)
        if reserved:
            raise ValueError(f"extra_body may not override {sorted(reserved)}")
        body.update(extra_body)
    resp = requests.post(BASEURL, headers=HEADERS, json=body, timeout=timeout)
    status = getattr(resp, "status_code", None)
    if status in (401, 403):
        raise OpenRouterAuthError(
            f"OpenRouter rejected the request (HTTP {status}) -- "
            "check OPENROUTER_API_KEY: it may be missing, expired, or rotated."
        )
    resp.raise_for_status()
    data = resp.json()
    content = data["choices"][0]["message"]["content"]
    usage = parse_usage(data, messages, max_tokens)
    _record(user_id, purpose, model, usage.prompt_tokens, usage.completion_tokens,
            weighted_tokens(model, usage.prompt_tokens, usage.completion_tokens),
            cost_microusd(model, usage.prompt_tokens, usage.completion_tokens))
    return CompletionResult(content=content, usage=usage, raw=data)


def charge_fixed(user_id: str, purpose: str, weighted: int) -> None:
    """Charge a non-token cost (for example a web search) to the same ledger.

    Unlike ``chat_completion`` this raises on a bad argument or a failed write,
    because the caller chooses when to charge and must not lose it silently.
    """
    validate_purpose(purpose)
    if isinstance(weighted, bool) or not isinstance(weighted, int) or weighted < 1:
        raise ValueError("weighted must be a positive integer")
    if not user_id:
        raise ValueError("charge_fixed needs a user_id")
    from backend.interactions import ask_ai_usage
    ask_ai_usage.record_usage(
        user_id, purpose=purpose, charged_purpose=purpose in CHARGED_PURPOSES, model="fixed",
        prompt_tokens=0, completion_tokens=0, weighted_tokens=weighted,
        cost_microusd=weighted_cost_microusd(weighted),
    )


def weighted_cost_microusd(weighted: int) -> int:
    """Approximate cost of ``weighted`` baseline tokens at the baseline model's
    blended (mean of input and output) price."""
    p = MODEL_PRICES[BASELINE_MODEL]
    return math.ceil(weighted * (p.input_usd_per_mtok + p.output_usd_per_mtok) / 2)
