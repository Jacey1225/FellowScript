"""Shared helpers for the highlight test scripts (sharing setting, visibility,
passages). Not a test itself."""
import _pathfix  # noqa: F401

import os
import uuid
from datetime import datetime, timedelta

os.environ.setdefault("AWS_EC2_METADATA_DISABLED", "true")
os.environ.setdefault("AWS_ACCESS_KEY_ID", "dummy")
os.environ.setdefault("AWS_SECRET_ACCESS_KEY", "dummy")
os.environ.setdefault("AWS_DEFAULT_REGION", "us-east-1")

from db import DBManager  # noqa: E402

PASSED, FAILED = [], []
_ctr = 0


def check(label, cond, detail=""):
    if cond:
        PASSED.append(label)
        print(f"  OK   {label}")
    else:
        FAILED.append((label, detail))
        print(f"  FAIL {label}  -- {detail}")


def signup(client, prefix):
    global _ctr
    _ctr += 1
    username = f"{prefix}{uuid.uuid4().hex[:8]}"
    r = client.post("/signup", json={
        "username": username, "email": f"{username}@example.com",
        "plain_pass": "TestPass123!", "terms_accepted": True,
    }, headers={"cf-connecting-ip": f"198.51.100.{_ctr % 250 + 1}"})
    assert r.status_code == 201, f"signup failed: {r.status_code} {r.text}"
    token = r.cookies.get("session")
    client.cookies.clear()
    return r.json()["user_id"], token, username


def hdr(tok):
    return {"cookie": f"session={tok}"}


def sql(q, params=(), fetch=False):
    db = DBManager()
    try:
        db.cur.execute(q, params)
        rows = db.cur.fetchall() if fetch else None
        db.conn.commit()
        return rows
    finally:
        db.close()


def friends(a, b):
    sql("INSERT INTO user_friends (user_id, friend_id) VALUES (%s,%s),(%s,%s)", (a, b, b, a))


def block(blocker, blocked):
    sql("INSERT INTO blocked_users (blocker_id, blocked_id) VALUES (%s,%s)", (blocker, blocked))


def hl(uid, key, minutes_ago=0, color="yellow", emoji=None):
    sql("INSERT INTO highlights (user_id, key, color, emoji, timestamp) VALUES (%s,%s,%s,%s,%s)",
        (uid, key, color, emoji, datetime.now() - timedelta(minutes=minutes_ago)))


def share(*uids, value=True):
    """Set the "Share my highlights" setting (no-op before the table exists,
    so the step-1 reproduction runs against the pre-fix code)."""
    if sql("SELECT to_regclass('highlight_sharing')", fetch=True)[0][0] is None:
        return
    for u in uids:
        sql("INSERT INTO highlight_sharing (user_id, share) VALUES (%s,%s) "
            "ON CONFLICT (user_id) DO UPDATE SET share = EXCLUDED.share", (u, value))


def forget_setting(*uids):
    """Make accounts look like they predate the sharing setting (no row)."""
    for u in uids:
        sql("DELETE FROM highlight_sharing WHERE user_id = %s", (u,))


def cleanup(*uids):
    for u in uids:
        sql("DELETE FROM highlights WHERE user_id=%s", (u,))
        sql("DELETE FROM blocked_users WHERE blocker_id=%s OR blocked_id=%s", (u, u))
        sql("DELETE FROM user_friends WHERE user_id=%s OR friend_id=%s", (u, u))
        sql("DELETE FROM users WHERE _id=%s", (u,))
