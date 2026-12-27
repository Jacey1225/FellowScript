"""Joined verse highlights (task 20261227-joined-highlights-fellowship, step 3):
range write/delete, join rules, split, partial recolor, emoji, the legacy
per-verse calls, grouped search and its pagination, unchanged old shapes and
DDL idempotency.

Run:  cd api && ../.venv/bin/python tests/test_highlight_passages.py
"""
import sys

import _pathfix  # noqa: F401,E402

from _highlight_common import (  # noqa: E402
    FAILED, PASSED, check, cleanup, friends, hdr, hl, share, signup, sql,
)

from fastapi.testclient import TestClient  # noqa: E402
from db import DBManager, create_tables  # noqa: E402
import main as main_module  # noqa: E402
from backend.interactions import flags  # noqa: E402


def test_all(client):
    me, tme, _ = signup(client, "psme")
    fr, tfr, fr_name = signup(client, "psfr")
    uids = [me, fr]

    def write(start, end, color="yellow", uid=me, tok=tme, book="Exodus", chapter=3):
        return client.post(f"/notes/highlight-passage/{uid}", headers=hdr(tok), json={
            "book": book, "chapter": chapter, "verse_start": start, "verse_end": end, "color": color})

    def remove(start, end):
        return client.delete(f"/notes/highlight-passage/{me}", headers=hdr(tme), params={
            "book": "Exodus", "chapter": 3, "verse_start": start, "verse_end": end})

    def single(verse, color="yellow", emoji=None):
        body = {"book": "Exodus", "chapter": 3, "verse": verse, "color": color}
        if emoji:
            body["emoji"] = emoji
        return client.post(f"/notes/highlight/{me}", headers=hdr(tme), json=body)

    def own(**params):
        return client.get(f"/notes/highlight/{me}", headers=hdr(tme), params=params).json()

    def search(q="Exodus 3", **params):
        r = client.get(f"/notes/highlight/{me}/search", headers=hdr(tme),
                       params={"q": q, "group": "passage", **params})
        assert r.status_code == 200, r.text
        return r.json()

    def spans(q="Exodus 3"):
        return sorted((h["verse"], h["verse_end"], h["color"])
                      for h in search(q, limit=50)["highlights"] if h["is_self"])

    def reset():
        sql("DELETE FROM highlights WHERE user_id = %s", (me,))

    try:
        print("=== flag and input ===")
        flags.set_flag("highlight_passages", "off", actor="test")
        check("write 404 with flag off", write(2, 5).status_code == 404)
        check("delete 404 with flag off", remove(2, 5).status_code == 404)
        flags.set_flag("highlight_passages", "on", actor="test")
        flags.set_flag("verse_reactions", "on", actor="test")
        for label, kw in (("reversed", dict(start=5, end=2)), ("over-long", dict(start=1, end=177)),
                          ("bad book", dict(start=1, end=2, book="Nope")),
                          ("bad chapter", dict(start=1, end=2, chapter=999)),
                          ("zero verse", dict(start=0, end=2)), ("bool", dict(start=True, end=2)),
                          ("long color", dict(start=1, end=2, color="x" * 17)),
                          ("no color", dict(start=1, end=2, color=None))):
            r = write(**kw)
            check(f"rejected: {label}", r.status_code == 400, (r.status_code, r.text))
        r = write(2, 5, uid=fr)
        check("cannot write for another user (403)", r.status_code == 403, r.status_code)
        check("nothing was written", own() == {}, own())

        print("=== create ===")
        r = write(2, 5)
        check("write ok", r.status_code == 200 and r.json()["keys"] == [f"Exodus-3-{v}" for v in range(2, 6)], r.text)
        pid = r.json()["passage_id"]
        check("legacy GET shape unchanged", own() == {f"Exodus-3-{v}": "yellow" for v in range(2, 6)}, own())
        check("include_emoji shape unchanged",
              own(include_emoji="true")["Exodus-3-2"] == {"color": "yellow", "emoji": None})
        check("include_passage adds the id",
              {v["passage_id"] for v in own(include_emoji="true", include_passage="true").values()} == {pid})
        check("include_passage alone changes nothing", own(include_passage="true") == own())
        check("one passage", spans() == [(2, 5, "yellow")], spans())
        item = search()["highlights"][0]
        check("grouped item shape", item["key"] == "Exodus-3-2" and item["verse"] == 2 and item["verse_end"] == 5
              and item["passage_id"] == pid and item["emojis"] == [] and item["verse_text"], item)
        check("matching a member verse returns the whole passage", spans("Exodus 3:4") == [(2, 5, "yellow")])
        r = client.get(f"/notes/highlight/{me}/search", headers=hdr(tme), params={"q": "Exodus 3"})
        check("ungrouped search unchanged (per verse, no new keys)",
              len(r.json()["highlights"]) == 4 and "verse_end" not in r.json()["highlights"][0]
              and "passage_id" not in r.json()["highlights"][0], r.text)
        r = client.get(f"/notes/highlight/{me}/search", headers=hdr(tme), params={"q": "x", "group": "book"})
        check("unknown group 422", r.status_code == 422, r.status_code)

        print("=== emoji and legacy per-verse calls ===")
        single(3, emoji="🙏")
        check("emoji on a member keeps the passage", spans() == [(2, 5, "yellow")], spans())
        item = search()["highlights"][0]
        check("per-verse emoji list", item["emojis"] == [{"verse": 3, "emoji": "🙏"}], item["emojis"])
        single(3)
        check("removing the emoji keeps the passage", spans() == [(2, 5, "yellow")], spans())
        client.delete(f"/notes/highlight/{me}/Exodus-3-3", headers=hdr(tme))
        check("legacy delete of a middle verse splits",
              spans() == [(2, 2, "yellow"), (4, 5, "yellow")], spans())
        single(3)
        check("legacy re-add stays a single verse",
              spans() == [(2, 2, "yellow"), (3, 3, "yellow"), (4, 5, "yellow")], spans())
        reset()
        write(2, 5)
        single(4, color="green")
        check("legacy recolor leaves the passage",
              spans() == [(2, 3, "yellow"), (4, 4, "green"), (5, 5, "yellow")], spans())

        print("=== partial recolor and removal ===")
        reset()
        write(2, 8)
        single(5, emoji="🙏")
        write(4, 5, color="green")
        check("recolor splits by contiguity",
              spans() == [(2, 3, "yellow"), (4, 5, "green"), (6, 8, "yellow")], spans())
        check("recolor keeps emoji", own(include_emoji="true")["Exodus-3-5"]["emoji"] == "🙏")
        write(4, 5)
        check("recoloring back rejoins", spans() == [(2, 8, "yellow")], spans())
        r = remove(4, 5)
        check("range delete", r.status_code == 200 and r.json()["removed"] == 2, r.text)
        check("middle removal leaves two", spans() == [(2, 3, "yellow"), (6, 8, "yellow")], spans())
        check("range delete is idempotent", remove(4, 5).json()["removed"] == 0)

        print("=== join rules ===")
        reset()
        write(2, 4)
        write(5, 6)
        check("touching same color joins", spans() == [(2, 6, "yellow")], spans())
        write(6, 9)
        check("overlapping same color joins", spans() == [(2, 9, "yellow")], spans())
        write(10, 11, color="green")
        check("touching other color stays apart", spans() == [(2, 9, "yellow"), (10, 11, "green")], spans())
        write(14, 15)
        check("gap stays apart", (14, 15, "yellow") in spans() and (2, 9, "yellow") in spans(), spans())
        reset()
        hl(me, "Exodus-3-1")
        hl(me, "Exodus-3-6")
        hl(me, "Exodus-3-3")
        write(2, 5)
        check("older singles beside the range are not absorbed, inside are",
              spans() == [(1, 1, "yellow"), (2, 5, "yellow"), (6, 6, "yellow")], spans())
        write(2, 5, book="Exodus", chapter=4)
        check("chapters never join", spans("Exodus 4") == [(2, 5, "yellow")], spans("Exodus 4"))

        print("=== friends and pagination ===")
        reset()
        friends(me, fr)
        share(fr)
        write(3, 4, uid=fr, tok=tfr)
        write(2, 5)
        items = search()["highlights"]
        check("each person keeps their own range",
              sorted((h["is_self"], h["verse"], h["verse_end"]) for h in items)
              == [(False, 3, 4), (True, 2, 5)], items)
        flags.set_flag("friend_highlights", "on", actor="test")
        r = client.get(f"/notes/highlight/{me}/friends", headers=hdr(tme),
                       params={"book": "Exodus", "chapter": 3})
        hs = r.json()["friends"][0]["highlights"]
        check("friends endpoint carries passage_id",
              [h["verse"] for h in hs] == [3, 4] and hs[0]["passage_id"] == hs[1]["passage_id"] is not None, hs)
        share(fr, value=False)
        check("sharing off hides the friend's passage",
              [h["is_self"] for h in search()["highlights"]] == [True])
        share(fr)
        write(8, 11)
        write(13, 14)
        hl(me, "Exodus-3-20", minutes_ago=60)
        seen, cursor = [], {}
        for _ in range(10):
            page = search(limit=2, **cursor)
            seen += [(h["owner_id"], h["verse"], h["verse_end"]) for h in page["highlights"]]
            if not page["page"]["has_more"]:
                break
            cursor = {"cursor_timestamp": page["page"]["next_cursor_timestamp"],
                      "cursor_id": page["page"]["next_cursor_id"], "cursor_key": page["page"]["next_cursor_key"]}
        check("pages hold whole passages, no duplicates or gaps",
              sorted(seen) == sorted([(fr, 3, 4), (me, 2, 5), (me, 8, 11), (me, 13, 14), (me, 20, 20)]), seen)

        print("=== DDL ===")
        db = DBManager()
        try:
            create_tables(db.cur)
            create_tables(db.cur)
            db.conn.commit()
        finally:
            db.close()
        cols = sql("SELECT is_nullable FROM information_schema.columns "
                   "WHERE table_name='highlights' AND column_name='passage_id'", fetch=True)
        check("passage_id is nullable and DDL reruns cleanly", cols == [("YES",)], cols)
    finally:
        for name in ("highlight_passages", "friend_highlights", "verse_reactions"):
            flags.set_flag(name, "off", actor="test")
        cleanup(*uids)


if __name__ == "__main__":
    with TestClient(main_module.app) as c:
        test_all(c)
    print(f"\n{len(PASSED)} passed, {len(FAILED)} failed")
    sys.exit(1 if FAILED else 0)
