"""GET /groups/{user_id}/{group_id}/highlights must only return the caller and
accepted, unblocked friends who share their highlights (task
20261227-joined-highlights-fellowship, steps 1 and 2).

Before the fix every group member's highlights came back, including
non-friends and blocked users.

Run:  cd api && ../.venv/bin/python tests/test_group_highlights_visibility.py
"""
import sys
import uuid

import _pathfix  # noqa: F401,E402

from _highlight_common import (  # noqa: E402
    FAILED, PASSED, block, check, cleanup, friends, hdr, hl, share, signup, sql,
)

from fastapi.testclient import TestClient  # noqa: E402
import main as main_module  # noqa: E402


def test_all(client):
    me, tme, _ = signup(client, "ghme")
    fr, _t, _n = signup(client, "ghfr")
    off, _t1, _n1 = signup(client, "ghoff")     # friend who does not share
    stranger, _t2, _n2 = signup(client, "ghst")
    blk1, _t3, _n3 = signup(client, "ghb1")     # I blocked them
    blk2, _t4, _n4 = signup(client, "ghb2")     # they blocked me
    oneway, _t5, _n5 = signup(client, "ghow")   # friend row only on their side
    susp, _t6, _n6 = signup(client, "ghsu")     # suspended friend
    uids = [me, fr, off, stranger, blk1, blk2, oneway, susp]
    gid = str(uuid.uuid4())
    try:
        for other in (fr, off, blk1, blk2, susp):
            friends(me, other)
        sql("INSERT INTO user_friends (user_id, friend_id) VALUES (%s,%s)", (oneway, me))
        block(me, blk1)
        block(blk2, me)
        sql("UPDATE users SET suspended_at = NOW() WHERE _id = %s", (susp,))
        sql("INSERT INTO groups (_id, title, users) VALUES (%s, %s, %s)", (gid, "vis", uids))
        for i, u in enumerate(uids):
            hl(u, f"John-3-{i + 1}")
        share(fr, stranger, blk1, blk2, oneway, susp)
        share(off, value=False)

        r = client.get(f"/groups/{me}/{gid}/highlights", headers=hdr(tme))
        check("200", r.status_code == 200, r.text)
        body = r.json()
        check("self returned", body.get(me) == {"John-3-1": "yellow"}, body.get(me))
        check("sharing friend returned", body.get(fr) == {"John-3-2": "yellow"}, body.get(fr))
        check("non-friend omitted", stranger not in body, body.get(stranger))
        check("user I blocked omitted", blk1 not in body, body.get(blk1))
        check("user who blocked me omitted", blk2 not in body, body.get(blk2))
        check("one-way friend row omitted", oneway not in body, body.get(oneway))
        check("friend with sharing off omitted", off not in body, body.get(off))
        check("suspended friend omitted", susp not in body, body.get(susp))
        check("nothing else returned", set(body) == {me, fr}, sorted(body))
    finally:
        sql("DELETE FROM groups WHERE _id = %s", (gid,))
        cleanup(*uids)


if __name__ == "__main__":
    with TestClient(main_module.app) as c:
        test_all(c)
    print(f"\n{len(PASSED)} passed, {len(FAILED)} failed")
    sys.exit(1 if FAILED else 0)
