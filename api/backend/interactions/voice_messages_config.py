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


SWEEPER_SECTION = "voice_sweeper"
# The sweeper only deletes objects older than the longest possible recording
# (max duration + tolerance) plus this retry window for a slow upload and send.
_SWEEPER_RETRY_WINDOW_MS = 3_600_000


@dataclass(frozen=True)
class VoiceSweeperConfig:
    enabled: bool
    min_age_hours: int
    batch_size: int
    max_keys_per_run: int


_cached: VoiceMessagesConfig | None = None
_sweeper_cached: VoiceSweeperConfig | None = None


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


def _load_sweeper() -> VoiceSweeperConfig:
    raw = load_section(
        CONFIG_PATH,
        SWEEPER_SECTION,
        required_keys=("enabled", "min_age_hours", "batch_size", "max_keys_per_run"),
        types={"enabled": bool, "min_age_hours": int, "batch_size": int, "max_keys_per_run": int},
    )
    voice = _load()
    floor_hours = -(-(voice.max_duration_ms + voice.duration_tolerance_ms + _SWEEPER_RETRY_WINDOW_MS) // 3_600_000)
    age = _bounded("min_age_hours", raw["min_age_hours"], floor_hours, 24 * 365)
    batch = _bounded("batch_size", raw["batch_size"], 1, 500)
    keys = _bounded("max_keys_per_run", raw["max_keys_per_run"], batch, 5000)
    return VoiceSweeperConfig(raw["enabled"], age, batch, keys)


def get_voice_sweeper_config() -> VoiceSweeperConfig:
    """Validated sweeper config, loaded once. Raises ``ConfigSectionError``; never defaults."""
    global _sweeper_cached
    if _sweeper_cached is None:
        _sweeper_cached = _load_sweeper()
    return _sweeper_cached


def get_voice_messages_config() -> VoiceMessagesConfig:
    """Validated config, loaded once. Raises ``ConfigSectionError``; never defaults."""
    global _cached
    if _cached is None:
        _cached = _load()
    return _cached


def validate_voice_messages_config() -> None:
    """Startup check: load (uncached) so a file edited since import is re-read."""
    global _cached, _sweeper_cached
    _cached = _load()
    _sweeper_cached = _load_sweeper()
