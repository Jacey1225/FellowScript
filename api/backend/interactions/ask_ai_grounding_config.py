"""Validated tunables for the Ask AI trusted-sources grounding pipeline (task
20261208-ask-ai-trusted-sources). Every key lives in
``api/config/ask_ai_grounding.json`` section ``ask_ai_grounding``; every key is
required (no implicit defaults), validated at startup from ``startup_checks``.

Environment: ``TAVILY_API_KEY`` is the only new env var and is OPTIONAL. A
missing key is never a boot error (a missing prod env must not crash-loop the
container): ``validate_ask_ai_grounding_config`` logs one warning and the
pipeline runs library-only. A malformed JSON file or trust data file does fail
the boot (they ship in the image, so that is a developer error caught in CI).

Cost bounds are not configured here. The free allowance (``free_limits.json``
``ask_ai``) and the usage meter (``ask_ai_usage``) are the only per-user cap.
"""
from __future__ import annotations

import logging
import os
from dataclasses import dataclass
from pathlib import Path

from backend.config_loader import ConfigSectionError, load_section

logger = logging.getLogger(__name__)

CONFIG_PATH = Path(__file__).resolve().parents[2] / "config" / "ask_ai_grounding.json"
SECTION = "ask_ai_grounding"
FLAG = "ask_ai_trusted_sources"
TAVILY_ENV = "TAVILY_API_KEY"
SEARCH_DEPTHS = ("basic",)

_INT_KEYS = (
    "library_top_k",
    "min_library_hits",
    "query_max_keywords",
    "tavily_monthly_credit_ceiling",
    "tavily_max_results",
    "tavily_timeout_seconds",
    "max_sources",
    "excerpt_max_chars",
    "answer_timeout_seconds",
    "verify_timeout_seconds",
    "max_attempts",
    "overall_deadline_seconds",
    "unverified_reserve_seconds",
    "scripture_fallback_max_passages",
    "library_load_cap_mb",
    "scripture_lookup_max_passages",
    "scripture_lookup_max_chars",
    "scripture_lookup_timeout_seconds",
)
_KEYS = _INT_KEYS + ("library_min_rank", "library_or_min_rank", "library_or_min_coverage", "tavily_enabled", "tavily_search_depth", "verify_model")


@dataclass(frozen=True)
class AskAiGroundingConfig:
    library_top_k: int
    library_min_rank: float
    library_or_min_rank: float
    library_or_min_coverage: float
    min_library_hits: int
    query_max_keywords: int
    tavily_enabled: bool
    tavily_monthly_credit_ceiling: int
    tavily_max_results: int
    tavily_timeout_seconds: int
    tavily_search_depth: str
    max_sources: int
    excerpt_max_chars: int
    verify_model: str
    answer_timeout_seconds: int
    verify_timeout_seconds: int
    max_attempts: int
    overall_deadline_seconds: int
    unverified_reserve_seconds: int      # part of the overall deadline kept for the unverified answer
    scripture_fallback_max_passages: int   # unused: unverified answers carry no passages
    library_load_cap_mb: int
    scripture_lookup_max_passages: int   # 0 turns the bundled-Bible lookup off
    scripture_lookup_max_chars: int
    scripture_lookup_timeout_seconds: int


_cached: AskAiGroundingConfig | None = None


def _bounded(name: str, value, low, high):
    if value < low or value > high:
        raise ConfigSectionError(f"ask_ai_grounding.json[{SECTION}]: {name} must be between {low} and {high}")
    return value


def _load() -> AskAiGroundingConfig:
    types: dict = {k: int for k in _INT_KEYS}
    types.update({
        "library_min_rank": (int, float),
        "library_or_min_rank": (int, float),
        "library_or_min_coverage": (int, float),
        "tavily_enabled": bool,
        "tavily_search_depth": str,
        "verify_model": str,
    })
    raw = load_section(CONFIG_PATH, SECTION, required_keys=_KEYS, types=types)
    model = raw["verify_model"].strip()
    if not model or len(model) > 200:
        raise ConfigSectionError(f"ask_ai_grounding.json[{SECTION}]: verify_model must be a non-empty model name")
    depth = raw["tavily_search_depth"]
    if depth not in SEARCH_DEPTHS:
        raise ConfigSectionError(
            f"ask_ai_grounding.json[{SECTION}]: tavily_search_depth must be one of {SEARCH_DEPTHS}"
        )
    cfg = AskAiGroundingConfig(
        library_top_k=_bounded("library_top_k", raw["library_top_k"], 1, 50),
        library_min_rank=float(_bounded("library_min_rank", raw["library_min_rank"], 0.0, 1.0)),
        library_or_min_rank=float(_bounded("library_or_min_rank", raw["library_or_min_rank"], 0.0, 1.0)),
        library_or_min_coverage=float(_bounded(
            "library_or_min_coverage", raw["library_or_min_coverage"], 0.0, 1.0)),
        min_library_hits=_bounded("min_library_hits", raw["min_library_hits"], 0, 50),
        query_max_keywords=_bounded("query_max_keywords", raw["query_max_keywords"], 1, 40),
        tavily_enabled=raw["tavily_enabled"],
        # Tavily free tier is 1,000 credits a month; the ceiling must stay under it.
        tavily_monthly_credit_ceiling=_bounded(
            "tavily_monthly_credit_ceiling", raw["tavily_monthly_credit_ceiling"], 0, 999),
        tavily_max_results=_bounded("tavily_max_results", raw["tavily_max_results"], 1, 20),
        tavily_timeout_seconds=_bounded("tavily_timeout_seconds", raw["tavily_timeout_seconds"], 1, 60),
        tavily_search_depth=depth,
        max_sources=_bounded("max_sources", raw["max_sources"], 1, 20),
        excerpt_max_chars=_bounded("excerpt_max_chars", raw["excerpt_max_chars"], 200, 10000),
        verify_model=model,
        answer_timeout_seconds=_bounded("answer_timeout_seconds", raw["answer_timeout_seconds"], 1, 120),
        verify_timeout_seconds=_bounded("verify_timeout_seconds", raw["verify_timeout_seconds"], 1, 120),
        max_attempts=_bounded("max_attempts", raw["max_attempts"], 1, 5),
        overall_deadline_seconds=_bounded("overall_deadline_seconds", raw["overall_deadline_seconds"], 5, 300),
        unverified_reserve_seconds=_bounded(
            "unverified_reserve_seconds", raw["unverified_reserve_seconds"], 2,
            max(2, raw["overall_deadline_seconds"] - 3)),
        scripture_fallback_max_passages=_bounded(
            "scripture_fallback_max_passages", raw["scripture_fallback_max_passages"], 0, 10),
        library_load_cap_mb=_bounded("library_load_cap_mb", raw["library_load_cap_mb"], 1, 5000),
        scripture_lookup_max_passages=_bounded(
            "scripture_lookup_max_passages", raw["scripture_lookup_max_passages"], 0, 6),
        scripture_lookup_max_chars=_bounded(
            "scripture_lookup_max_chars", raw["scripture_lookup_max_chars"], 200, 5000),
        scripture_lookup_timeout_seconds=_bounded(
            "scripture_lookup_timeout_seconds", raw["scripture_lookup_timeout_seconds"], 2, 30),
    )
    return cfg


def get_ask_ai_grounding_config() -> AskAiGroundingConfig:
    global _cached
    if _cached is None:
        _cached = _load()
    return _cached


def tavily_api_key() -> str | None:
    """The Tavily key, or None when unset/blank. Never logged."""
    key = (os.getenv(TAVILY_ENV) or "").strip()
    return key or None


def validate_ask_ai_grounding_config() -> None:
    """Eager boot check. Raises on a bad config or trust data file, never on a
    missing ``TAVILY_API_KEY`` (that logs one warning: library-only)."""
    global _cached
    _cached = _load()
    from backend.interactions import ask_ai_trust_data

    ask_ai_trust_data.validate_trust_data()
    if _cached.tavily_enabled and tavily_api_key() is None:
        logger.warning(
            "TAVILY_API_KEY is not set: Ask AI trusted sources will answer from the "
            "public-domain library only (no web search)."
        )


def reset_for_tests() -> None:
    global _cached
    _cached = None
