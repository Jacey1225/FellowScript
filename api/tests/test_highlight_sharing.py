""""Share my highlights" and every friend-visible highlight path (task
20261227-joined-highlights-fellowship, step 2): the setting endpoints, the
friends chapter endpoint, search, friend activity and both pushes, for sharing
off, blocked (both directions), non-friend and self.

Run:  cd api && ../.venv/bin/python tests/test_highlight_sharing.py
"""
import asyncio
import sys
import uuid

import _pathfix  # noqa: F401,E402

from _highlight_common import (  # noqa: E402
    FAILED, PASSED, block, check, cleanup, forget_setting, friends, hdr, hl, share, signup, sql,
)

from fastapi.testclient import TestClient  # noqa: E402
import main as main_module  # noqa: E402
from backend.interactions import flags, push, scheduler  # noqa: E402
from backend.interactions.reaction_highlight_push import _prepare_highlights  # noqa: E402


def set_flag(name, state):
    flags.set_flag(name, state, actor="test")


def chapter(client, uid, tok, **kw):
    params = {"book": "John", "chapter": 3, **kw}
    return client.get(f"/notes/highlight/{uid}/friends", params=params, headers=hdr(tok))


def token_for(uid):
    token = "tok-" + uuid.uuid4().hex
    sql("INSERT INTO device_tokens (user_id, token) VALUES (%s,%s)", (uid, token))
    return token


def test_all(client):
    me, tme, me_name = signup(client, "shme")
    fr, tfr, fr_name = signup(client, "shfr")
    stranger, _t2, _n2 = signup(client, "shst")
    blk1, _t3, _n3 = signup(client, "shb1")
    blk2, _t4, _n4 = signup(client, "shb2")
    uids = [me, fr, stranger, blk1, blk2]
    try:
        for other in (fr, blk1, blk2):
            friends(me, other)
        block(me, blk1)
        block(blk2, me)
        hl(me, "John-3-16", 5)
        hl(fr, "John-3-17", 4, emoji="🙏")
        hl(fr, "John-3-16", 3, color="green")
        hl(fr, "John-4-1", 2)
        for i, u in enumerate((stranger, blk1, blk2)):
            hl(u, f"John-3-{18 + i}", 1)
        share(stranger, blk1, blk2)
        set_flag("friend_highlights", "off")

        print("=== setting ===")
        def setting():
            r = client.get(f"/notes/highlight-sharing/{fr}", headers=hdr(tfr))
            return r.json() if r.status_code == 200 else r.status_code

        check("new account: on, already set", setting() == {"share_highlights": True, "asked": True}, setting())
        forget_setting(fr)
        check("existing account: off, not asked", setting() == {"share_highlights": False, "asked": False}, setting())
        r = client.put(f"/notes/highlight-sharing/{fr}", json={"share_highlights": False}, headers=hdr(tfr))
        check("answering 'off' is recorded",
              r.json() == {"share_highlights": False, "asked": True} == setting(), r.text)
        forget_setting(fr)
        r = client.put(f"/notes/highlight-sharing/{fr}", json={"share_highlights": True}, headers=hdr(tme))
        check("cannot set another user's setting (403)", r.status_code == 403, r.status_code)
        r = client.get(f"/notes/highlight-sharing/{fr}", headers=hdr(tme))
        check("cannot read another user's setting (403)", r.status_code == 403, r.status_code)
        r = client.put(f"/notes/highlight-sharing/{fr}", json={"share_highlights": "yes"}, headers=hdr(tfr))
        check("non-boolean rejected (422)", r.status_code == 422, r.status_code)

        print("=== flag ===")
        r = chapter(client, me, tme)
        check("friends endpoint 404 with flag off", r.status_code == 404, r.status_code)
        set_flag("friend_highlights", "on")

        print("=== sharing off ===")
        r = chapter(client, me, tme)
        check("off: friend omitted", r.status_code == 200 and r.json() == {"friends": []}, r.text)
        r = client.get(f"/notes/highlight/{me}/search", params={"q": "John 3"}, headers=hdr(tme))
        check("off: search shows self only",
              [h["key"] for h in r.json()["highlights"]] == ["John-3-16"], r.text)
        sql("INSERT INTO user_activity (user_id, last_activity_at, last_activity_type) "
            "VALUES (%s, NOW(), 'verse_highlighted') ON CONFLICT (user_id) DO UPDATE SET "
            "last_activity_at = NOW(), last_activity_type = 'verse_highlighted'", (fr,))

        def activity():
            r = client.get(f"/friends/{me}/activity", headers=hdr(tme))
            assert r.status_code == 200, r.text
            return next(f for f in r.json()["friends_active"] if f["friend_id"] == fr)

        a = activity()
        check("off: no highlight_preview", a["highlight_preview"] is None, a)
        check("off: verse_highlighted activity type nulled", a["activity_type"] is None, a)

        token_for(me)
        set_flag("friend_highlight_push", "on")
        check("off: no highlight push", _prepare_highlights(fr, "John", 3, 16) == [])

        print("=== scheduled activity push ===")
        sent = []

        async def fake_send(token, title, body, **kw):
            sent.append((token, body))
            return True

        def run_job():
            sent.clear()
            sql("UPDATE user_activity SET became_active_at = NOW(), friend_notified_at = NULL "
                "WHERE user_id = %s", (fr,))
            original = push.send_push
            push.send_push = fake_send
            try:
                asyncio.run(scheduler._friend_went_active_notify())
            finally:
                push.send_push = original
            return [body for _t, body in sent if fr_name in body]

        check("off: no verse_highlighted activity push", run_job() == [], sent)

        print("=== signup with an existing id never opts that user in ===")
        forget_setting(fr)
        client.post("/signup", json={
            "username": "dupe" + uuid.uuid4().hex[:8], "email": f"dupe{uuid.uuid4().hex[:8]}@example.com",
            "plain_pass": "TestPass123!", "terms_accepted": True, "user_id": fr,
        }, headers={"cf-connecting-ip": "203.0.113.9"})
        client.cookies.clear()
        check("no sharing row written", sql("SELECT 1 FROM highlight_sharing WHERE user_id=%s", (fr,), fetch=True) == [])
        # That repeat signup overwrites the account row (pre-existing behavior); restore the name.
        sql("UPDATE users SET username = %s WHERE _id = %s", (fr_name, fr))

        print("=== sharing on ===")
        r = client.put(f"/notes/highlight-sharing/{fr}", json={"share_highlights": True}, headers=hdr(tfr))
        check("opt in", r.status_code == 200 and r.json() == {"share_highlights": True, "asked": True}, r.text)
        body = chapter(client, me, tme).json()["friends"]
        check("only the sharing friend (no self, non-friend, blocked)",
              [f["user_id"] for f in body] == [fr], body)
        hs = body[0]["highlights"]
        check("chapter rows sorted by verse, other chapters excluded",
              [h["verse"] for h in hs] == [16, 17], hs)
        check("row shape", set(hs[0]) == {"verse", "color", "emoji", "timestamp", "passage_id"}
              and hs[1]["emoji"] == "🙏" and hs[0]["passage_id"] is None, hs)
        check("identity fields", body[0]["username"] == fr_name and "profile_photo_url" in body[0], body[0])
        r = chapter(client, me, tme, book="Nope")
        check("bad reference 400", r.status_code == 400, r.status_code)
        r = chapter(client, fr, tme)
        check("cannot read as another user (403)", r.status_code == 403, r.status_code)
        a = activity()
        check("on: preview and activity type back",
              a["highlight_preview"] is not None and a["activity_type"] == "verse_highlighted", a)
        out = _prepare_highlights(fr, "John", 3, 16, 18)
        check("on: one push naming the range",
              len(out) == 1 and out[0]["body"].endswith("John 3:16-18")
              and out[0]["data"]["verse"] == 16 and out[0]["data"]["verse_end"] == 18, out)
        check("on: activity push sent", len(run_job()) == 1, sent)

        print("=== blocks and suspension ===")
        block(fr, me)
        check("blocked by owner: chapter empty", chapter(client, me, tme).json()["friends"] == [])
        check("blocked by owner: no activity push", run_job() == [], sent)
        sql("DELETE FROM blocked_users WHERE blocker_id = %s", (fr,))
        sql("UPDATE users SET suspended_at = NOW() WHERE _id = %s", (fr,))
        check("suspended owner: chapter empty", chapter(client, me, tme).json()["friends"] == [])
    finally:
        set_flag("friend_highlights", "off")
        set_flag("friend_highlight_push", "off")
        for u in uids:
            sql("DELETE FROM device_tokens WHERE user_id = %s", (u,))
            sql("DELETE FROM user_activity WHERE user_id = %s", (u,))
        cleanup(*uids)


if __name__ == "__main__":
    with TestClient(main_module.app) as c:
        test_all(c)
    print(f"\n{len(PASSED)} passed, {len(FAILED)} failed")
    sys.exit(1 if FAILED else 0)
