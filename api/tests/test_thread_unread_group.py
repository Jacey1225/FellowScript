"""Tests for task 20261208-chat-thread-badge-spacing step 1: group-level thread unread.

Scratch database only (asserts SHOW port = 55432 first). Proves that
GET /groups/{u}/{g} carries ``thread_unread_count`` = number of the group's threads
with at least one unread message for the caller, with the same rules as the per-thread
``unread_count`` (test_thread_unread.py):
  * own messages, soft-deleted messages, blocked senders (either direction) and injected
    non-member rows never make a thread unread
  * threads created by someone in a block relationship with the caller are excluded
    (as the threads list excludes them)
  * it counts threads, not messages; marking a thread read lowers it; per-user isolation
  * present in both the legacy shape and the paged (?limit=) shape
  * omitted entirely while the ``threads`` flag is off for the caller
  * non-members are still denied (403) and get no field
Run with: cd api && ../.venv/bin/python tests/test_thread_unread_group.py
"""
import _pathfix  # noqa: F401
from _thr_common import (  # noqa: F401
    FAILED, add_tmsg, check, cookie, finish, make_group, make_msg, make_thread, make_user,
    require_scratch_db, set_flag, sql,
)

from fastapi.testclient import TestClient

import main as main_module
from backend.rate_limiting import limiter


def group(client, uid, gid, **params):
    limiter.reset()
    return client.get(f"/groups/{uid}/{gid}", params=params, headers=cookie(uid))


def agg(client, uid, gid, **params):
    r = group(client, uid, gid, **params)
    assert r.status_code == 200, r.text
    return r.json().get("thread_unread_count", "MISSING")


def mark(client, uid, gid, tid):
    limiter.reset()
    return client.post(f"/groups/{uid}/{gid}/threads/{tid}/read", headers=cookie(uid))


def test_rules(client):
    print("group thread_unread_count rules")
    a, b, c, blocked, outsider = (make_user("thrg") for _ in range(5))
    gid = make_group([a, b, c, blocked])
    set_flag("threads", "on", a)
    sql("INSERT INTO blocked_users (blocker_id, blocked_id) VALUES (%s,%s)", (a, blocked))
    check("no threads: 0", agg(client, a, gid) == 0)
    t1 = make_thread(gid, make_msg(b, gid), b)
    check("empty thread: 0", agg(client, a, gid) == 0)
    add_tmsg(t1, a, "mine")
    check("own message only: 0", agg(client, a, gid) == 0)
    add_tmsg(t1, b, "gone", deleted=True)
    check("soft-deleted only: 0", agg(client, a, gid) == 0)
    add_tmsg(t1, blocked, "blocked sender")
    check("blocked sender only: 0", agg(client, a, gid) == 0)
    add_tmsg(t1, outsider, "injected non-member")
    check("non-member injected row only: 0", agg(client, a, gid) == 0)
    add_tmsg(t1, b, "one")
    add_tmsg(t1, c, "two")
    check("one thread with 2 unread: counts threads, so 1", agg(client, a, gid) == 1)
    t2 = make_thread(gid, make_msg(c, gid), c)
    add_tmsg(t2, c, "x")
    check("two unread threads: 2", agg(client, a, gid) == 2)
    t3 = make_thread(gid, make_msg(blocked, gid), blocked, root_author=blocked)
    add_tmsg(t3, b, "in blocked creator's thread")
    check("thread created by a blocked user is excluded", agg(client, a, gid) == 2)
    check("field is an int", isinstance(agg(client, a, gid), int))
    # From the blocked user's side: a's messages never count (both-direction block).
    t4 = make_thread(gid, make_msg(c, gid), c)
    add_tmsg(t4, a, "from the blocker")
    check("blockee side: a thread with only the blocker's message is not unread",
          agg_flag(client, blocked, gid) == 3)  # t1, t2, t3 (own thread), not t4
    check("caller side: own message in t4 does not make it unread for a", agg(client, a, gid) == 2)

    check("mark t1 read: 200", mark(client, a, gid, t1).status_code == 200)
    check("after reading t1: 1", agg(client, a, gid) == 1)
    check("per-user isolation: c still sees t1 unread (b's messages)", agg_flag(client, c, gid) >= 1)
    mark(client, a, gid, t2)
    check("all read: 0", agg(client, a, gid) == 0)
    add_tmsg(t1, b, "later")
    check("a later message from someone else counts again: 1", agg(client, a, gid) == 1)

    check("paged shape (?limit=1) also carries the field", agg_paged(client, a, gid) == 1)
    set_flag("threads", "off", a)
    check("flag off: field omitted (legacy)", agg(client, a, gid) == "MISSING")
    check("flag off: field omitted (paged)", agg_paged(client, a, gid) == "MISSING")
    set_flag("threads", "on", a)

    set_flag("threads", "on", outsider)
    r = group(client, outsider, gid)
    check("non-member still 403 with no aggregate", r.status_code == 403 and "thread_unread_count" not in r.text,
          (r.status_code, r.text))


def agg_flag(client, uid, gid):
    set_flag("threads", "on", uid)
    return agg(client, uid, gid)


def agg_paged(client, uid, gid):
    set_flag("chat_pagination", "on", uid)
    try:
        r = group(client, uid, gid, limit=1)
        assert r.status_code == 200, r.text
        body = r.json()
        assert "page" in body, "paged shape expected"
        return body.get("thread_unread_count", "MISSING")
    finally:
        set_flag("chat_pagination", "off", uid)


def test_aggregate_failure_omits_field(client):
    """A failing aggregate query must not fail the group fetch or fabricate a 0:
    the field is omitted (client reads "unknown"), the rest of the response is
    intact, and the rolled-back connection still serves the next request."""
    print("group thread_unread_count failure path")
    import routes.community as community
    a, b = make_user("thrg"), make_user("thrg")
    gid = make_group([a, b])
    set_flag("threads", "on", a)
    t1 = make_thread(gid, make_msg(b, gid), b)
    add_tmsg(t1, b, "unread")
    real = community.group_unread_thread_count

    def boom(cur, user_id, group_id):
        cur.execute("SELECT 1/0")  # real DB error, leaves the txn aborted

    community.group_unread_thread_count = boom
    try:
        r = group(client, a, gid)
        body = r.json() if r.status_code == 200 else {}
        check("aggregate failure: group fetch still 200", r.status_code == 200, (r.status_code, r.text[:200]))
        check("aggregate failure: field omitted, not a fabricated 0", "thread_unread_count" not in body, body.keys())
        check("aggregate failure: rest of response intact", "group" in body and "members" in body, list(body))
    finally:
        community.group_unread_thread_count = real
    check("after failure: next fetch carries the real count", agg(client, a, gid) == 1)


def main():
    require_scratch_db()
    client = TestClient(main_module.app)
    try:
        test_rules(client)
        test_aggregate_failure_omits_field(client)
    except BaseException as e:
        FAILED.append(("unexpected exception", repr(e)))
        raise
    finally:
        limiter.reset()
        finish(flag_names=("threads", "chat_pagination"))


if __name__ == "__main__":
    main()
