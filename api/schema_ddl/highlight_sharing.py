"""DDL module ``highlight_sharing`` (task 20261227-joined-highlights-fellowship).

One optional row per user for "Share my highlights". A missing row means
``backend.interactions.highlight_visibility.SHARE_HIGHLIGHTS_DEFAULT``, so
there is no backfill. Rows cascade away with the user.
"""


def apply(cur) -> None:
    cur.execute(
        "CREATE TABLE IF NOT EXISTS highlight_sharing ("
        "user_id UUID PRIMARY KEY REFERENCES users(_id) ON DELETE CASCADE, "
        "share BOOLEAN NOT NULL, "
        "updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW())"
    )
