"""Account-takeover regression: creating an account never overwrites another one.

POST /signup used to accept a client-supplied ``user_id`` and upsert on it, so
signing up with another account's id replaced that account's username, email and
password. The server now decides the id and every creation path inserts only.

Run with: cd api && python tests/test_signup_takeover.py
"""
import _pathfix  # noqa: F401

import os
import uuid
from unittest.mock import AsyncMock, MagicMock

os.environ.setdefault("AWS_EC2_METADATA_DISABLED", "true")
os.environ.setdefault("AWS_ACCESS_KEY_ID", "dummy")
os.environ.setdefault("AWS_SECRET_ACCESS_KEY", "dummy")
os.environ.setdefault("AWS_DEFAULT_REGION", "us-east-1")

from fastapi import HTTPException  # noqa: E402
from fastapi.testclient import TestClient  # noqa: E402
import main as main_module  # noqa: E402
from db import DBManager  # noqa: E402
from schemas.users import User  # noqa: E402

PASSED, FAILED = [], []
PASSWORD = "TestPass123!"
CREATED: set[str] = set()


def check(label: str, cond: bool, detail: str = ""):
    if cond:
        PASSED.append(label)
        print(f"  OK   {label}")
    else:
        FAILED.append((label, detail))
        print(f"  FAIL {label}  -- {detail}")


def sql(query: str, params: tuple = ()) -> list:
    db = DBManager()
    try:
        db.cur.execute(query, params)
        rows = db.cur.fetchall() if db.cur.description else []
        db.conn.commit()
        return rows
    finally:
        db.close()


def row(uid: str):
    rows = sql("SELECT username, email, hash_pass, subscription_id::text, google_sub "
               "FROM users WHERE _id = %s", (uid,))
    return rows[0] if rows else None


def name(prefix: str) -> str:
    return f"{prefix}_{uuid.uuid4().hex[:10]}"


_ip = 0


def signup(client, username: str, email: str | None = None, password: str = PASSWORD, **extra):
    global _ip
    _ip += 1
    client.cookies.clear()
    r = client.post("/signup", json={
        "username": username, "email": email or f"{username}@example.com",
        "plain_pass": password, "terms_accepted": True, **extra,
    }, headers={"cf-connecting-ip": f"203.0.113.{_ip}"})
    if r.status_code == 201:
        CREATED.add(r.json()["user_id"])
    client.cookies.clear()
    return r


def login(client, username: str, password: str):
    global _ip
    _ip += 1
    r = client.post("/login", json={"username": username, "plain_pass": password},
                    headers={"cf-connecting-ip": f"203.0.113.{_ip}"})
    client.cookies.clear()
    return r


def main():
    with TestClient(main_module.app) as client:
        print("=== Signup with another account's user_id ===")
        victim = name("victim")
        r = signup(client, victim)
        assert r.status_code == 201, r.text
        vid = r.json()["user_id"]
        before = row(vid)

        attacker = name("attacker")
        r = signup(client, attacker, password="Attacker123!", user_id=vid)
        check("the request still succeeds (a stray user_id is ignored)", r.status_code == 201, r.text)
        new_id = r.json().get("user_id")
        check("the server picked a different id", new_id != vid, str(new_id))
        check("the victim's row is untouched (username, email, password, plan)",
              row(vid) == before, f"{before[:2]} -> {row(vid)}")
        r = login(client, victim, PASSWORD)
        check("the victim can still log in", r.status_code == 200 and r.json().get("user_id") == vid, r.text)
        check("the attacker's password does not open the victim's account",
              login(client, victim, "Attacker123!").status_code == 401)

        print("\n=== An unused client id is not honoured either ===")
        wanted = str(uuid.uuid4())
        r = signup(client, name("chooser"), user_id=wanted)
        check("server-decided id", r.status_code == 201 and r.json()["user_id"] != wanted, r.text)
        check("nothing was created under the requested id", row(wanted) is None)

        print("\n=== Duplicate email / username ===")
        dup = name("dupemail")
        r = signup(client, dup, email=f"{victim}@example.com")
        check("an email already in use is a 409", r.status_code == 409, f"{r.status_code} {r.text}")
        check("with a readable reason", r.json().get("detail") == "email already registered", r.text)
        check("no session cookie", r.cookies.get("session") is None)
        check("no second account", not sql("SELECT 1 FROM users WHERE username = %s", (dup,)))
        r = signup(client, victim, email=f"{name('other')}@example.com")
        check("a username already in use is a 409", r.status_code == 409, r.text)
        check("the victim's row is still untouched", row(vid) == before)

        print("\n=== The creation helper itself is insert-only ===")
        clash = User(user_id=vid, username=name("clash"), email=f"{name('clash')}@example.com", hash_pass="x")
        try:
            main_module.persist_new_user(clash)
            status = None
        except HTTPException as e:
            status = e.status_code
        check("creating over an existing id raises 409", status == 409, str(status))
        check("and leaves the row alone", row(vid) == before, str(row(vid)))

        print("\n=== Google account creation writes only the new row ===")
        # A bystander changes their password between the route's load of all
        # users and its write of the new account's google_sub.
        real_load = main_module.load_users
        loads = []

        def load_then_bystander_writes():
            users = real_load()
            loads.append(1)
            if len(loads) == 2:
                sql("UPDATE users SET hash_pass = 'changed-meanwhile' WHERE _id = %s", (vid,))
            return users

        sub = f"google-{uuid.uuid4().hex}"
        response = MagicMock(status_code=200)
        response.json.return_value = {
            "sub": sub, "email": f"{name('g')}@example.com", "given_name": "Taylor",
            "aud": os.getenv("CLIENT_ID") or "ci-test-google-client-id",
        }
        http = MagicMock()
        http.__aenter__ = AsyncMock(return_value=http)
        http.__aexit__ = AsyncMock(return_value=False)
        http.get = AsyncMock(return_value=response)
        os.environ.setdefault("CLIENT_ID", "ci-test-google-client-id")
        real_client = main_module.httpx.AsyncClient
        main_module.httpx.AsyncClient = MagicMock(return_value=http)
        main_module.load_users = load_then_bystander_writes
        try:
            r = client.post("/auth/google", json={"credential": "fake", "terms_accepted": True})
        finally:
            main_module.load_users = real_load
            main_module.httpx.AsyncClient = real_client
        check("Google account created", r.status_code == 200, r.text)
        if r.status_code == 200:
            gid = r.json()["user_id"]
            CREATED.add(gid)
            check("its google_sub is stored", row(gid)[4] == sub, str(row(gid)))
        check("the bystander's concurrent change was not reverted",
              row(vid)[2] == "changed-meanwhile", "stale snapshot written back over another account")


if __name__ == "__main__":
    try:
        main()
    finally:
        for uid in CREATED:
            sql("DELETE FROM users WHERE _id = %s", (uid,))

    print(f"\n{'=' * 60}")
    print(f"RESULT: {len(PASSED)} passed, {len(FAILED)} failed")
    for label, detail in FAILED:
        print(f"  X {label} -- {detail}")
    raise SystemExit(1 if FAILED else 0)
