"""Validated tunables for voice messages (``api/config/chat.json``, section
``voice_messages``).

Same rules as ``chat_config``: loaded through the shared ``config_loader``
(every key required, unknown keys and wrong types rejected, rate strings must
parse), no implicit defaults, cached after the first successful load.
``validate_voice_messages_config()`` runs from ``startup_checks`` so a bad file
refuses to boot. The upload size cap is not here: it lives with the other kinds
in ``attachments.PER_KIND_LIMITS``.
"""
from __future__ import annotations

from dataclasses import dataclass

from backend.config_loader import ConfigSectionError, load_section
from backend.interactions.chat_config import CONFIG_PATH

SECTION = "voice_messages"

# Ceilings that only catch typos.
_MAX_DURATION_MS = 3_600_000
_MAX_TOLERANCE_MS = 60_000


@dataclass(frozen=True)
class VoiceMessagesConfig:
    min_duration_ms: int
    max_duration_ms: int
    duration_tolerance_ms: int
    playback_url_rate: str


_cached: VoiceMessagesConfig | None = None


def _bounded(name: str, value: int, low: int, high: int) -> int:
    if value < low or value > high:
        raise ConfigSectionError(f"chat.json[{SECTION}]: {name} must be between {low} and {high}")
    return value


def _load() -> VoiceMessagesConfig:
    raw = load_section(
        CONFIG_PATH,
        SECTION,
        required_keys=("min_duration_ms", "max_duration_ms", "duration_tolerance_ms", "playback_url_rate"),
        types={
            "min_duration_ms": int, "max_duration_ms": int,
            "duration_tolerance_ms": int, "playback_url_rate": str,
        },
        rate_keys=("playback_url_rate",),
    )
    minimum = _bounded("min_duration_ms", raw["min_duration_ms"], 1, _MAX_DURATION_MS)
    maximum = _bounded("max_duration_ms", raw["max_duration_ms"], minimum, _MAX_DURATION_MS)
    tolerance = _bounded("duration_tolerance_ms", raw["duration_tolerance_ms"], 0, _MAX_TOLERANCE_MS)
    return VoiceMessagesConfig(minimum, maximum, tolerance, raw["playback_url_rate"])


def get_voice_messages_config() -> VoiceMessagesConfig:
    """Validated config, loaded once. Raises ``ConfigSectionError``; never defaults."""
    global _cached
    if _cached is None:
        _cached = _load()
    return _cached


def validate_voice_messages_config() -> None:
    """Startup check: load (uncached) so a file edited since import is re-read."""
    global _cached
    _cached = _load()
