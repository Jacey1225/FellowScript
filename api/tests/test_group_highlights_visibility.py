"""GET /groups/{user_id}/{group_id}/highlights must only return the caller and
accepted friends with no block in either direction. Group membership alone
grants nothing.

Run:  cd api && ../.venv/bin/python tests/test_group_highlights_visibility.py
"""
import os
import sys
import uuid

import _pathfix  # noqa: F401,E402

os.environ.setdefault("AWS_EC2_METADATA_DISABLED", "true")
os.environ.setdefault("AWS_ACCESS_KEY_ID", "dummy")
os.environ.setdefault("AWS_SECRET_ACCESS_KEY", "dummy")
os.environ.setdefault("AWS_DEFAULT_REGION", "us-east-1")

from fastapi.testclient import TestClient  # noqa: E402
from db import DBManager  # noqa: E402
import main as main_module  # noqa: E402

PASSED, FAILED = [], []


def check(label, cond, detail=""):
    if cond:
        PASSED.append(label)
        print(f"  OK   {label}")
    else:
        FAILED.append((label, detail))
        print(f"  FAIL {label}  -- {detail}")


def signup(client, n):
    username = f"ghv{uuid.uuid4().hex[:10]}"
    r = client.post("/signup", json={
        "username": username, "email": f"{username}@example.com",
        "plain_pass": "TestPass123!", "terms_accepted": True,
    }, headers={"cf-connecting-ip": f"198.51.100.{n + 1}"})
    assert r.status_code == 201, f"signup failed: {r.status_code} {r.text}"
    token = r.cookies.get("session")
    client.cookies.clear()
    return r.json()["user_id"], token


def sql(q, params=()):
    db = DBManager()
    try:
        db.cur.execute(q, params)
        db.conn.commit()
    finally:
        db.close()


def friends(a, b):
    sql("INSERT INTO user_friends (user_id, friend_id) VALUES (%s,%s),(%s,%s)", (a, b, b, a))


def block(blocker, blocked):
    sql("INSERT INTO blocked_users (blocker_id, blocked_id) VALUES (%s,%s)", (blocker, blocked))


def test_all(client):
    users = [signup(client, i) for i in range(6)]
    uids = [u for u, _ in users]
    me, fr, stranger, blk1, blk2, oneway = uids
    token = users[0][1]
    gid = str(uuid.uuid4())
    try:
        for other in (fr, blk1, blk2):
            friends(me, other)
        sql("INSERT INTO user_friends (user_id, friend_id) VALUES (%s,%s)", (oneway, me))
        block(me, blk1)
        block(blk2, me)
        sql("INSERT INTO groups (_id, title, users) VALUES (%s, %s, %s)", (gid, "vis", uids))
        for i, u in enumerate(uids):
            sql("INSERT INTO highlights (user_id, key, color) VALUES (%s,%s,%s)",
                (u, f"John-3-{i + 1}", "yellow"))

        r = client.get(f"/groups/{me}/{gid}/highlights", headers={"cookie": f"session={token}"})
        check("200", r.status_code == 200, r.text)
        body = r.json()
        check("self returned", body.get(me) == {"John-3-1": "yellow"}, body.get(me))
        check("friend returned", body.get(fr) == {"John-3-2": "yellow"}, body.get(fr))
        check("non-friend omitted", stranger not in body, body.get(stranger))
        check("user I blocked omitted", blk1 not in body, body.get(blk1))
        check("user who blocked me omitted", blk2 not in body, body.get(blk2))
        check("one-way friend row omitted", oneway not in body, body.get(oneway))
        check("nothing else returned", set(body) == {me, fr}, sorted(body))
    finally:
        sql("DELETE FROM groups WHERE _id = %s", (gid,))
        for u in uids:
            sql("DELETE FROM highlights WHERE user_id=%s", (u,))
            sql("DELETE FROM blocked_users WHERE blocker_id=%s OR blocked_id=%s", (u, u))
            sql("DELETE FROM user_friends WHERE user_id=%s OR friend_id=%s", (u, u))
            sql("DELETE FROM users WHERE _id=%s", (u,))


if __name__ == "__main__":
    with TestClient(main_module.app) as c:
        test_all(c)
    print(f"\n{len(PASSED)} passed, {len(FAILED)} failed")
    sys.exit(1 if FAILED else 0)
