"""Which sign-in sessions are verified TestFlight installs.

A session becomes verified by posting Apple's signed AppTransaction
(``POST /app/testflight``, backend/interactions/testflight_proof.py). The result
is stored against the session token hash, never per user, with an expiry the
client renews. Flags registered ``testflight_only`` are on only for such a
session (backend/interactions/flags.py).

``TESTFLIGHT_BUILDS`` (optional, comma-separated build numbers) is re-read on
every check: empty or unset means nobody. Everything here fails closed.
"""
from __future__ import annotations

import logging
import os
from datetime import datetime

from db import DBManager

logger = logging.getLogger(__name__)

BUILDS_ENV = "TESTFLIGHT_BUILDS"
TTL_SECONDS = 24 * 60 * 60


def allowed_builds() -> frozenset[str]:
    return frozenset(b.strip() for b in os.getenv(BUILDS_ENV, "").split(",") if b.strip())


def verified_hashes(cur, token_hashes: list[str]) -> set[str]:
    """The given session hashes that are verified right now. Raises on a DB error."""
    builds = allowed_builds()
    hashes = [h for h in token_hashes if h]
    if not builds or not hashes:
        return set()
    cur.execute(
        "SELECT t.token_hash FROM session_testflight t JOIN sessions s ON s.token_hash = t.token_hash "
        "WHERE t.token_hash = ANY(%s) AND t.build = ANY(%s) AND t.expires_at > NOW() AND s.expires_at > NOW()",
        (hashes, list(builds)),
    )
    return {row[0] for row in cur.fetchall()}


def is_verified(token_hash: str | None) -> bool:
    """``verified_hashes`` for one session on its own connection; off on any error."""
    if not token_hash or not allowed_builds():
        return False
    try:
        db = DBManager()
        try:
            return token_hash in verified_hashes(db.cur, [token_hash])
        finally:
            db.close()
    except Exception as e:  # noqa: BLE001 - fail closed
        logger.warning("testflight check failed (%s); treating the session as not verified", type(e).__name__)
        return False


def store(token_hash: str, build: str) -> datetime:
    """Mark the session verified; returns when that lapses."""
    db = DBManager()
    try:
        db.cur.execute(
            "INSERT INTO session_testflight (token_hash, build, expires_at) "
            "VALUES (%s, %s, NOW() + make_interval(secs => %s)) "
            "ON CONFLICT (token_hash) DO UPDATE SET build = EXCLUDED.build, expires_at = EXCLUDED.expires_at "
            "RETURNING expires_at",
            (token_hash, build, TTL_SECONDS),
        )
        expires_at = db.cur.fetchone()[0]
        db.conn.commit()
        return expires_at
    except Exception:
        db.conn.rollback()
        raise
    finally:
        db.close()


def clear(token_hash: str) -> None:
    db = DBManager()
    try:
        db.cur.execute("DELETE FROM session_testflight WHERE token_hash = %s", (token_hash,))
        db.conn.commit()
    except Exception:
        db.conn.rollback()
        raise
    finally:
        db.close()
