"""Joined verse highlights ("passages"), task 20261227-joined-highlights-fellowship.

Storage stays one ``highlights`` row per verse; ``passage_id`` (nullable UUID)
is the only addition. A passage is DERIVED at read time: a maximal run of
consecutive verses in one chapter with the same owner, the same non-null
``passage_id`` and the same color. A NULL ``passage_id`` is a single verse.
Nothing is ever stored about a run itself, so the per-verse POST/DELETE that
old clients use can never leave a grouping stale.

Only ``write_passage`` creates passage ids.
"""
from __future__ import annotations

import uuid
from datetime import datetime

from backend.interactions.bible_text import is_valid_reference, parse_highlight_key

# Longest chapter is Psalm 119.
MAX_PASSAGE_VERSES = 176
MAX_COLOR_LENGTH = 16  # highlights.color is VARCHAR(16)


def parse_range(book, chapter, verse_start, verse_end) -> list[str]:
    """The highlight keys of a verse range.

    Raises:
        ValueError: not integers, reversed, over-long, or any verse is not a
            recognized reference. The message is safe to return to the client.
    """
    try:
        if any(isinstance(v, (bool, float)) for v in (chapter, verse_start, verse_end)):
            raise ValueError
        chapter_i, start, end = int(chapter), int(verse_start), int(verse_end)
    except (TypeError, ValueError):
        raise ValueError("chapter, verse_start and verse_end must be integers") from None
    if start > end:
        raise ValueError("verse_start must not be after verse_end")
    if end - start >= MAX_PASSAGE_VERSES:
        raise ValueError("Verse range is too long")
    if not isinstance(book, str) or not all(
        is_valid_reference(book, chapter_i, v) for v in (start, end)
    ):
        raise ValueError("Not a recognized Bible reference")
    # Every verse between two valid ones in a chapter is valid too.
    return [f"{book}-{chapter_i}-{v}" for v in range(start, end + 1)]


def _runs(rows) -> list[list[tuple]]:
    """Split ``(verse, color, passage_id, key)`` rows into derived passages."""
    runs: list[list[tuple]] = []
    for row in sorted(rows):
        prev = runs[-1][-1] if runs else None
        if (prev and row[2] is not None and prev[2] == row[2]
                and prev[1] == row[1] and prev[0] == row[0] - 1):
            runs[-1].append(row)
        else:
            runs.append([row])
    return runs


def write_passage(db, user_id: str, keys: list[str], color: str) -> str:
    """Highlight ``keys`` (one chapter, consecutive) as one passage, in one
    transaction. Existing emoji are kept. Any same-color passage that overlaps
    or touches the range is relabeled so the whole run reads as one; rows with a
    NULL ``passage_id`` outside the range are never absorbed, and other-colored
    pieces keep their id (they split by contiguity). Returns the passage id.
    """
    passage_id = str(uuid.uuid4())
    book, chapter, start = parse_highlight_key(keys[0])
    end = start + len(keys) - 1
    try:
        db.cur.execute(
            "SELECT key, color, passage_id::text FROM highlights "
            "WHERE user_id = %s AND key LIKE %s FOR UPDATE",
            (user_id, f"{book}-{chapter}-%"),
        )
        rows = []
        for key, row_color, row_passage in db.cur.fetchall():
            parsed = parse_highlight_key(key)
            if parsed:
                rows.append((parsed[2], row_color, row_passage, key))

        absorbed = [
            row[3]
            for run in _runs(rows)
            if run[0][2] is not None and run[0][1] == color
            and run[-1][0] >= start - 1 and run[0][0] <= end + 1
            for row in run
            if not start <= row[0] <= end
        ]
        if absorbed:
            db.cur.execute(
                "UPDATE highlights SET passage_id = %s::uuid WHERE user_id = %s AND key = ANY(%s)",
                (passage_id, user_id, absorbed),
            )
        now = datetime.now()
        db.cur.executemany(
            "INSERT INTO highlights (user_id, key, color, timestamp, passage_id) "
            "VALUES (%s, %s, %s, %s, %s::uuid) "
            "ON CONFLICT (user_id, key) DO UPDATE SET color = EXCLUDED.color, "
            "timestamp = EXCLUDED.timestamp, passage_id = EXCLUDED.passage_id",
            [(user_id, key, color, now, passage_id) for key in keys],
        )
        db.conn.commit()
    except Exception:
        db.conn.rollback()
        raise
    return passage_id


def delete_range(db, user_id: str, keys: list[str]) -> int:
    """Remove the highlights in ``keys`` atomically; returns how many existed.
    Removing the middle of a passage leaves two passages (derived)."""
    try:
        db.cur.execute("DELETE FROM highlights WHERE user_id = %s AND key = ANY(%s)", (user_id, keys))
        removed = db.cur.rowcount
        db.conn.commit()
    except Exception:
        db.conn.rollback()
        raise
    return removed
