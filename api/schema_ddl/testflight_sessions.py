"""DDL module ``testflight_sessions``: which sessions proved a TestFlight install
(backend/interactions/testflight.py). Additive and idempotent. Rows go with
their session (logout, account deletion, expiry sweep)."""


def apply(cur) -> None:
    cur.execute(
        "CREATE TABLE IF NOT EXISTS session_testflight ("
        "token_hash VARCHAR(64) PRIMARY KEY REFERENCES sessions(token_hash) ON DELETE CASCADE, "
        "build TEXT NOT NULL, "
        "expires_at TIMESTAMPTZ NOT NULL)"
    )
