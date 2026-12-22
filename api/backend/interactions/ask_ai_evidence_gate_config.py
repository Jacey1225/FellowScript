"""Validated tunables for the Ask AI evidence gate (flag ``ask_ai_evidence_gate``,
task 20261222-ask-ai-evidence-gate). Every key lives in
``api/config/ask_ai_evidence_gate.json``; every key is required (no implicit
defaults) and validated at startup from ``startup_checks``.
"""
from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path

from backend.config_loader import ConfigSectionError, load_section

CONFIG_PATH = Path(__file__).resolve().parents[2] / "config" / "ask_ai_evidence_gate.json"
SECTION = "ask_ai_evidence_gate"
FLAG = "ask_ai_evidence_gate"

_TYPES = {
    "classifier_model": str,
    "classifier_timeout_seconds": int,
    "classifier_max_tokens": int,
    "classifier_min_confidence": (int, float),
    "classifier_max_message_chars": int,
    "reply_model": str,
    "reply_timeout_seconds": int,
    "reply_max_tokens": int,
    "smalltalk_max_tokens": int,
    "verse_max_verses": int,
    "veto_words": list,
}


@dataclass(frozen=True)
class AskAiEvidenceGateConfig:
    classifier_model: str
    classifier_timeout_seconds: int
    classifier_max_tokens: int
    classifier_min_confidence: float
    classifier_max_message_chars: int
    reply_model: str
    reply_timeout_seconds: int
    reply_max_tokens: int
    smalltalk_max_tokens: int
    verse_max_verses: int
    veto_words: tuple[str, ...]


_cached: AskAiEvidenceGateConfig | None = None


def _fail(message: str):
    raise ConfigSectionError(f"ask_ai_evidence_gate.json[{SECTION}]: {message}")


def _load() -> AskAiEvidenceGateConfig:
    raw = load_section(CONFIG_PATH, SECTION, required_keys=tuple(_TYPES), types=_TYPES)

    def bounded(name, low, high):
        if not low <= raw[name] <= high:
            _fail(f"{name} must be between {low} and {high}")
        return raw[name]

    def model(name):
        value = raw[name].strip()
        if not value or len(value) > 200:
            _fail(f"{name} must be a non-empty model name")
        return value

    words = raw["veto_words"]
    if not words or not all(isinstance(w, str) and w.strip() for w in words):
        _fail("veto_words must be a non-empty list of non-empty strings")
    return AskAiEvidenceGateConfig(
        classifier_model=model("classifier_model"),
        classifier_timeout_seconds=bounded("classifier_timeout_seconds", 1, 30),
        classifier_max_tokens=bounded("classifier_max_tokens", 20, 300),
        # A threshold under 0.5 would skip on a coin flip.
        classifier_min_confidence=float(bounded("classifier_min_confidence", 0.5, 1.0)),
        classifier_max_message_chars=bounded("classifier_max_message_chars", 1, 500),
        reply_model=model("reply_model"),
        reply_timeout_seconds=bounded("reply_timeout_seconds", 1, 120),
        reply_max_tokens=bounded("reply_max_tokens", 50, 4000),
        smalltalk_max_tokens=bounded("smalltalk_max_tokens", 20, 500),
        verse_max_verses=bounded("verse_max_verses", 1, 176),
        veto_words=tuple(w.strip().lower() for w in words),
    )


def get_ask_ai_evidence_gate_config() -> AskAiEvidenceGateConfig:
    global _cached
    if _cached is None:
        _cached = _load()
    return _cached


def validate_ask_ai_evidence_gate_config() -> None:
    global _cached
    _cached = _load()
