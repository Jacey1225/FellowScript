"""Backend verification for task 20261207-chat-pagination-cascade.

The client-side cascade ("scrolling past the first page loads every page and
jumps to the top") could also come from the server if an older-page request
returned more than ``limit`` rows, or a ``next_cursor`` that did not move
strictly older (the client would then re-request the same or a newer window
forever, or receive the whole history at once). This proves neither happens,
for group and DM paging:

  * every page (first and older) returns at most ``limit`` rows, and exactly
    ``limit`` while ``has_more`` is true;
  * each next cursor equals the key of the oldest row on its page and is
    strictly older than the previous page's cursor (timestamp, seq, id);
  * every row on page k+1 is strictly older than every row on page k (no
    overlap, no gap: all visible rows are returned exactly once);
  * the request at the start of history returns has_more false and null
    cursors, so paging stops ("Start of conversation").

Rows mix distinct timestamps with a block sharing one timestamp, so page
boundaries fall inside the seq tie-break.

Run with: cd api && ../.venv/bin/python tests/test_chat_pagination_cursor_cascade.py
(scratch DB on port 55432 only, same guard as test_chat_pagination_endpoints.py).
"""
import _pathfix  # noqa: F401

import os
import sys
import logging
from datetime import datetime, timedelta, timezone

os.environ.setdefault("AWS_EC2_METADATA_DISABLED", "true")
os.environ.setdefault("AWS_ACCESS_KEY_ID", "dummy")
os.environ.setdefault("AWS_SECRET_ACCESS_KEY", "dummy")
os.environ.setdefault("AWS_DEFAULT_REGION", "us-east-1")

from fastapi.testclient import TestClient  # noqa: E402

import main as main_module  # noqa: E402
from db import DBManager  # noqa: E402
from backend.interactions import flags, chat_config  # noqa: E402
import test_chat_pagination as base  # noqa: E402
import test_chat_pagination_endpoints as ep  # noqa: E402

check, make_user, make_group, insert_msg = base.check, base.make_user, base.make_group, base.insert_msg
cleanup, session_cookie = base.cleanup, base.session_cookie
PASSED, FAILED = base.PASSED, base.FAILED


def row_keys(ids):
    """(timestamp, seq, id) per message id, straight from the table."""
    d = DBManager()
    try:
        d.cur.execute("SELECT _id::text, timestamp, COALESCE(seq, 0) FROM messages WHERE _id::text = ANY(%s)", (list(ids),))
        out = {}
        for mid, ts, seq in d.cur.fetchall():
            if ts.tzinfo is None:
                ts = ts.replace(tzinfo=timezone.utc)
            out[mid] = (ts, int(seq), mid.lower())
        return out
    finally:
        d.close()


def cursor_key(page):
    ts = datetime.fromisoformat(page["next_cursor_timestamp"].replace("Z", "+00:00"))
    seq = int(page["next_cursor_seq"]) if page["next_cursor_seq"] is not None else 0
    return (ts, seq, page["next_cursor_id"].lower())


def walk_and_check(client, label, first_url, older_url, headers, limit, expected_ids):
    r = client.get(first_url, params={"limit": str(limit)}, headers=headers)
    check(f"{label} limit {limit}: first page 200", r.status_code == 200, r.text[:200])
    body = r.json()
    pages, page_blocks = [body["messages"]], [body["page"]]
    requests = 1
    while page_blocks[-1]["has_more"] and requests < 500:
        r = client.get(older_url, params={"limit": str(limit), **ep.cursor_params(page_blocks[-1])}, headers=headers)
        if r.status_code != 200:
            check(f"{label} limit {limit}: older page 200", False, f"{r.status_code} {r.text[:200]}")
            return
        requests += 1
        b = r.json()
        pages.append(b["messages"])
        page_blocks.append(b["page"])

    all_ids = [m["id"] for p in pages for m in p]
    keys = row_keys(all_ids)
    check(f"{label} limit {limit}: every page has <= limit rows", all(len(p) <= limit for p in pages),
          str([len(p) for p in pages]))
    check(f"{label} limit {limit}: every page with has_more=true is exactly full",
          all(len(p) == limit for p, pb in zip(pages, page_blocks) if pb["has_more"]), str([len(p) for p in pages]))
    check(f"{label} limit {limit}: page block echoes the limit", all(pb["limit"] == limit for pb in page_blocks))
    check(f"{label} limit {limit}: each row returned exactly once, none missing",
          len(all_ids) == len(set(all_ids)) and set(all_ids) == set(expected_ids),
          f"{len(all_ids)} rows, {len(set(all_ids))} unique, expected {len(expected_ids)}")
    expected_requests = -(-len(expected_ids) // limit)  # ceil
    # One extra request is allowed only when the history is an exact multiple
    # of limit (the server cannot know the last full page is the last one).
    check(f"{label} limit {limit}: page count is ceil(total/limit) (no runaway paging)",
          requests in (expected_requests, expected_requests + (1 if len(expected_ids) % limit == 0 else 0)),
          f"{requests} requests for {len(expected_ids)} rows")

    strictly_older, cursor_matches, cursor_decreasing = True, True, True
    prev_cursor = None
    for k, (p, pb) in enumerate(zip(pages, page_blocks)):
        if pb["has_more"]:
            ck = cursor_key(pb)
            oldest = min(keys[m["id"]] for m in p)
            if ck != oldest:
                cursor_matches = False
            if prev_cursor is not None and not ck < prev_cursor:
                cursor_decreasing = False
            prev_cursor = ck
        if k + 1 < len(pages) and p and pages[k + 1]:
            if not max(keys[m["id"]] for m in pages[k + 1]) < min(keys[m["id"]] for m in p):
                strictly_older = False
    check(f"{label} limit {limit}: next cursor is the oldest row of its page", cursor_matches)
    check(f"{label} limit {limit}: next cursor strictly older on every page", cursor_decreasing)
    check(f"{label} limit {limit}: every older page is strictly older than the one before", strictly_older)
    last = page_blocks[-1]
    check(f"{label} limit {limit}: start of history has has_more=false and null cursors",
          last["has_more"] is False and last["next_cursor_id"] is None and last["next_cursor_timestamp"] is None, str(last))


def seed(sender_pairs, gid, to_users_for):
    """45 rows: 25 at distinct times, 20 sharing one timestamp (seq tie-break)."""
    base_ts = datetime.now(timezone.utc) - timedelta(hours=3)
    ids = []
    for i in range(25):
        s = sender_pairs[i % 2]
        ids.append(insert_msg(s, gid, f"cc-{i}", base_ts + timedelta(seconds=i), to_users=to_users_for(s)))
    same = base_ts + timedelta(minutes=5)
    for i in range(20):
        s = sender_pairs[i % 2]
        ids.append(insert_msg(s, gid, f"cc-same-{i}", same, to_users=to_users_for(s)))
    return ids


def flag_states():
    d = DBManager()
    try:
        d.cur.execute("SELECT name, state FROM feature_flags WHERE name IN ('chat_pagination', 'chat_pagination_dm')")
        return dict(d.cur.fetchall())
    except Exception:
        d.conn.rollback()
        return {}
    finally:
        d.close()


def main():
    logging.getLogger().setLevel(logging.WARNING)
    ep.assert_scratch()
    chat_config.reset_for_tests()
    client = TestClient(main_module.app)
    before = flag_states()
    a, b = make_user("pgc0"), make_user("pgc1")
    gid = make_group([a, b])
    base.make_friends(a, b)
    try:
        ep.set_flags("on", "on", a)
        ck = session_cookie(a)
        group_ids = seed([a, b], gid, lambda s: ())
        for limit in (1, 7, 30, 45):
            walk_and_check(client, "group", f"/groups/{a}/{gid}", f"/groups/{a}/{gid}/messages", ck, limit, group_ids)
        dm_ids = seed([a, b], None, lambda s: [b if s == a else a])
        for limit in (1, 7, 30, 45):
            walk_and_check(client, "DM", f"/friends/{a}/{b}", f"/friends/{a}/{b}/messages", ck, limit, dm_ids)
    finally:
        if before:
            for name, state in before.items():
                flags.set_flag(name, state, actor=a)
            flags.invalidate()
        cleanup([a, b], [gid])
    print("\n" + "=" * 60)
    print(f"RESULT: {len(PASSED)} passed, {len(FAILED)} failed")
    for f in FAILED:
        print("  FAILED:", f)
    sys.exit(1 if FAILED else 0)


if __name__ == "__main__":
    main()
