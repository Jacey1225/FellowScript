"""Tests for task 20261128-chat-voice-messages (backend): the ``voice``
attachment kind in DMs, group chats and group threads (flag ``voice_messages``).

Scratch database only (``require_scratch_db``). Proves:
  * flag: registered and seeded, in capabilities, canary; flag off refuses the upload
    URL and both send paths; playback and delete stay open
  * upload policy: audio/mp4 only, ``.m4a`` key under the caller's prefix, 10 MB signed cap
  * both send paths: foreign key (and every other bad key), mentions, duration bounds and
    types are refused with a ``not_allowed`` frame and nothing saved; meta and text are
    rebuilt server-side; frames, history readers and acks never carry the stored key
  * C5: no attachment kind / gif cannot store or presign a client-supplied key
  * playback URL endpoint: party / current member only; uniform 404 for non-member, removed,
    blocked, unfriended, suspended, deleted, non-voice and unknown; per-user rate limit
  * labels: push (main chat, DM, thread), reply snippet, thread root preview, pins
  * delete / restore / retention purge, thread delete, group delete, last-member leave
  * account deletion with and without an open report, shared keys, orphan cleanup
  * moderation removers, ``admin_actions playback`` CLI and the report email hint
  * config: shipped values, startup check, bad files refused
  * logs carry no stored key or presigned URL
Run with: cd api && ../.venv/bin/python tests/test_voice_messages.py
"""
import _pathfix  # noqa: F401
from _thr_common import (  # noqa: F401
    API_DIR, FAILED, KEYS, FakeWS, LogCapture, check, cookie, finish, make_group, make_msg,
    make_thread, make_user, own_key, require_scratch_db, set_flag, sql,
)

import asyncio
import json
import logging
import os
import subprocess
import sys
import tempfile
import uuid
from pathlib import Path

from fastapi.testclient import TestClient

import main as main_module
from backend import startup_checks
from backend.config_loader import ConfigSectionError
from backend.email.templates import content_report_email
from backend.interactions import flags, message_delete as md, thread_send, voice_messages as vm
from backend.interactions import reports as reports_module
from backend.interactions import voice_messages_config as vmc
from backend.interactions import websockets as ws_module
from backend.interactions.attachments import PER_KIND_LIMITS
from backend.interactions.thread_send import send_thread_message
from backend.moderation.removers import CONTENT_REMOVERS
from backend.rate_limiting import limiter
from backend.registrations import load_all
from db import DBManager
from routes.messaging import manager
from schema_ddl.flags import SEED_FLAG_NAMES

load_all()

FALLBACK = "Voice message (update FellowScript to play it)"
LABEL = "Voice message"
FLAG_NAMES = ("voice_messages", "threads", "chat_replies", "message_pins", "message_delete",
              "chat_mentions", "chat_pagination", "chat_pagination_dm", "group_media")
PUSHED: list = []
TS = "2026-11-28T00:00:00Z"


async def _fake_push(token, title, body, data=None):
    PUSHED.append({"token": token, "title": title, "body": body, "data": data})
    return True


ws_module.send_push = _fake_push
thread_send.send_push = _fake_push


def vkey(uid):
    return own_key(uid, "m4a")


def connect(uid):
    manager.active_connections[uid] = FakeWS()
    return manager.active_connections[uid]


def offline(uid):
    manager.active_connections.pop(uid, None)


def befriend(a, b):
    sql("INSERT INTO user_friends (user_id, friend_id) VALUES (%s,%s),(%s,%s) ON CONFLICT DO NOTHING", (a, b, b, a))


def send(sender, key, to, gid=None, meta=None, **extra):
    """One main-chat voice frame through ``send_msg``; returns the sender socket frames."""
    sock = connect(sender)
    payload = {"from_user": sender, "to_users": [to], "group_id": gid, "timestamp": TS, "text": "forged text",
               "attachment_kind": "voice", "attachment_key": key,
               "attachment_meta": {"duration_ms": 5000} if meta is None else meta}
    payload.update(extra)
    asyncio.run(manager.send_msg(payload))
    return sock.sent


def tsend(sender, tid, key, meta=None, **extra):
    sock = connect(sender)
    payload = {"from_user": sender, "type": "thread_message", "thread_id": tid, "text": "forged text",
               "attachment_kind": "voice", "attachment_key": key,
               "attachment_meta": {"duration_ms": 5000} if meta is None else meta}
    payload.update(extra)
    asyncio.run(send_thread_message(manager, payload))
    return sock.sent


def stored(key, table="messages"):
    rows = sql(f"SELECT _id::text, from_user::text, attachment_kind, attachment_key, attachment_meta, deleted_at "
               f"FROM {table} WHERE attachment_key = %s ORDER BY seq DESC LIMIT 1", (key,))
    return rows[0] if rows else None


def new_voice(sender, to, gid=None):
    key = vkey(sender)
    send(sender, key, to, gid)
    row = stored(key)
    assert row, "voice send failed"
    return row[0], key


def new_tvoice(sender, tid):
    key = vkey(sender)
    tsend(sender, tid, key)
    row = stored(key, "thread_messages")
    assert row, "voice thread send failed"
    return row[0], key


def row_state(table, mid):
    rows = sql(f"SELECT attachment_key, deleted_at FROM {table} WHERE _id = %s", (mid,))
    return rows[0] if rows else None


def voice_count():
    return sql("SELECT (SELECT COUNT(*) FROM messages WHERE attachment_kind='voice') + "
               "(SELECT COUNT(*) FROM thread_messages WHERE attachment_kind='voice')")[0][0]


def queued(key):
    return bool(sql("SELECT 1 FROM pending_s3_deletes WHERE key = %s", (key,)))


def age(table, mid, days=400):
    sql(f"UPDATE {table} SET deleted_at = NOW() - make_interval(days => %s) WHERE _id = %s", (days, mid))


def refused(frames):
    return bool(frames) and frames[-1].get("type") == "error" and frames[-1].get("reason") == "not_allowed"


def run_remover(content_type, mid):
    db = DBManager()
    try:
        CONTENT_REMOVERS[content_type](db.cur, mid)
        db.conn.commit()
    finally:
        db.close()


def admin_cli(*args):
    return subprocess.run([sys.executable, "-m", "backend.moderation.admin_actions", *args],
                          cwd=API_DIR, capture_output=True, text=True, timeout=120)


class World:
    """a, b friends; group of a, b, c; one thread; outsider d."""

    def __init__(self):
        self.a, self.b, self.c, self.d = (make_user("voice") for _ in range(4))
        befriend(self.a, self.b)
        self.g = make_group([self.a, self.b, self.c], creator=self.a)
        self.root = make_msg(self.a, self.g, "text root")
        self.t = make_thread(self.g, self.root, self.a)


def test_config_and_flag(client, w):
    print("config, flag, upload")
    cfg = vmc.get_voice_messages_config()
    check("config values", (cfg.min_duration_ms, cfg.max_duration_ms, cfg.duration_tolerance_ms) == (1000, 300000, 1000)
          and cfg.playback_url_rate == "120/minute", cfg)
    check("startup check registered", startup_checks.check_voice_messages_config in startup_checks.CHECKS)
    good = {"min_duration_ms": 1000, "max_duration_ms": 300000, "duration_tolerance_ms": 1000,
            "playback_url_rate": "120/minute"}
    bad = {
        "missing section": None,
        "missing key": {k: v for k, v in good.items() if k != "max_duration_ms"},
        "unknown key": {**good, "extra": 1},
        "string number": {**good, "min_duration_ms": "1000"},
        "max below min": {**good, "max_duration_ms": 500},
        "zero min": {**good, "min_duration_ms": 0},
        "negative tolerance": {**good, "duration_tolerance_ms": -1},
        "bad rate": {**good, "playback_url_rate": "lots"},
    }
    real_path = vmc.CONFIG_PATH
    try:
        with tempfile.TemporaryDirectory() as tmp:
            for label, section in bad.items():
                path = Path(tmp) / "chat.json"
                path.write_text(json.dumps({} if section is None else {"voice_messages": section}))
                vmc.CONFIG_PATH = type(real_path)(path)
                try:
                    vmc.validate_voice_messages_config()
                    check(f"bad config refused: {label}", False, "loaded")
                except ConfigSectionError:
                    check(f"bad config refused: {label}", True)
    finally:
        vmc.CONFIG_PATH = real_path
        vmc.validate_voice_messages_config()

    check("flag registered and seeded", "voice_messages" in SEED_FLAG_NAMES)
    set_flag("voice_messages", "off", w.a)
    check("flag off", not flags.is_enabled("voice_messages", w.a))
    caps = client.get("/app/capabilities", headers=cookie(w.a))
    check("capability false when off", caps.json()["features"]["voice_messages"] is False, caps.text)

    n = voice_count()
    check("flag off: DM send refused", refused(send(w.a, vkey(w.a), w.b)))
    check("flag off: group send refused", refused(send(w.a, vkey(w.a), w.b, w.g)))
    check("flag off: thread send refused", refused(tsend(w.a, w.t, vkey(w.a))))
    check("flag off: nothing saved", voice_count() == n)
    up = f"/message/upload-url/{w.a}"
    body = {"attachment_kind": "voice", "content_type": "audio/mp4"}
    r = client.post(up, json=body, headers=cookie(w.a))
    check("flag off: upload URL 400", r.status_code == 400 and "not available" in r.text, r.text)
    r = client.post(up, json={"attachment_kind": "image", "content_type": "image/png"}, headers=cookie(w.a))
    check("flag off: other kinds unaffected", r.status_code == 200, r.text)

    flags.set_flag("voice_messages", "canary", [w.a], actor=w.a)
    flags.invalidate()
    limiter.reset()
    n = voice_count()
    r = client.post(up, json=body, headers=cookie(w.a))
    check("canary: listed user gets an upload URL", r.status_code == 200, r.text)
    r = client.post(f"/message/upload-url/{w.b}", json=body, headers=cookie(w.b))
    check("canary: unlisted user refused", r.status_code == 400, r.text)
    check("canary: unlisted sender refused on both paths", refused(send(w.b, vkey(w.b), w.a))
          and refused(tsend(w.b, w.t, vkey(w.b))) and voice_count() == n)
    k = vkey(w.a)
    send(w.a, k, w.b)
    check("canary: listed sender reaches an unlisted recipient", stored(k) is not None)
    set_flag("voice_messages", "on", w.a)
    caps = client.get("/app/capabilities", headers=cookie(w.a))
    check("capability true when on", caps.json()["features"]["voice_messages"] is True, caps.text)
    r = client.post(up, json=body, headers=cookie(w.a))
    key = r.json().get("object_key", "") if r.status_code == 200 else ""
    check("upload URL: own prefix and .m4a", key.startswith(f"attachments/{w.a}/") and key.endswith(".m4a"), r.text)
    check("size cap 10 MB", PER_KIND_LIMITS["voice"] == {"max_size_mb": 10, "allowed_mime": {"audio/mp4"}})
    import base64
    fields = r.json().get("fields", {})
    policy = json.loads(base64.b64decode(fields["policy"])) if "policy" in fields else {}
    conds = policy.get("conditions", [])
    check("signed policy pins size and content type",
          ["content-length-range", 1, 10 * 1024 * 1024] in conds and {"Content-Type": "audio/mp4"} in conds, r.text)
    for mime in ("audio/webm", "audio/mp4;codecs=mp4a.40.2", "audio/mpeg", "video/mp4", "audio/x-m4a"):
        r = client.post(up, json={"attachment_kind": "voice", "content_type": mime}, headers=cookie(w.a))
        check(f"upload refused for {mime}", r.status_code == 400, r.text)
    r = client.post(up, json={"attachment_kind": "file", "content_type": "audio/mp4"}, headers=cookie(w.a))
    check("audio not accepted as another kind", r.status_code == 400, r.text)
    r = client.post(up, json=body, headers=cookie(w.d))
    check("upload URL is self-scoped", r.status_code == 403, r.text)


def test_send_refusals(w):
    print("send refusals")
    other = vkey(w.a)[:-4]
    cases = {
        "foreign key": dict(key=vkey(w.b)),
        "wrong suffix": dict(key=own_key(w.a, "jpg")),
        "no suffix": dict(key=other),
        "missing key": dict(key=None),
        "empty key": dict(key=""),
        "non-string key": dict(key=["x"]),
        "traversal": dict(key=f"attachments/{w.a}/../{w.b}/x.m4a"),
        "other root": dict(key=f"profile-photos/{w.a}/x.m4a"),
        "below minimum": dict(meta={"duration_ms": 999}),
        "zero": dict(meta={"duration_ms": 0}),
        "negative": dict(meta={"duration_ms": -5000}),
        "above max + tolerance": dict(meta={"duration_ms": 301001}),
        "huge": dict(meta={"duration_ms": 10 ** 30}),
        "bool": dict(meta={"duration_ms": True}),
        "float": dict(meta={"duration_ms": 5000.0}),
        "string": dict(meta={"duration_ms": "5000"}),
        "null": dict(meta={"duration_ms": None}),
        "empty meta": dict(meta={}),
        "list meta": dict(meta=[5000]),
        "mentions": dict(mentions=[{"user_id": str(uuid.uuid4()), "offset": 0, "length": 2}]),
    }
    for label, case in cases.items():
        extra = {k: v for k, v in case.items() if k not in ("key", "meta")}
        meta = case.get("meta")
        for path in ("dm", "group", "thread"):
            limiter.reset()
            n = voice_count()
            key = case["key"] if "key" in case else vkey(w.a)
            if path == "thread":
                frames = tsend(w.a, w.t, key, meta, **extra)
            else:
                frames = send(w.a, key, w.b, w.g if path == "group" else None, meta, **extra)
            check(f"{path} refuses {label}", refused(frames) and voice_count() == n, frames)
    n = voice_count()
    check("non-member group send refused", refused(send(w.d, vkey(w.d), w.a, w.g)) and voice_count() == n)
    check("non-member thread send refused", refused(tsend(w.d, w.t, vkey(w.d))) and voice_count() == n)
    check("non-friend DM refused", refused(send(w.a, vkey(w.a), w.c)) and voice_count() == n)


def test_send_ok(client, w):
    print("accepted sends, frames, history, push labels")
    limiter.reset()
    for u in (w.b, w.c):
        sql("INSERT INTO device_tokens (user_id, token) VALUES (%s,%s)", (u, f"tok-{u}"))

    sock_b = connect(w.b)
    key = vkey(w.a)
    frames = send(w.a, key, w.b, meta={"duration_ms": 301000, "waveform": [1, 2], "url": "https://evil/x",
                                       "filename": "x"}, client_ref="ref-1", mentions=[])
    row = stored(key)
    check("DM saved, meta rebuilt and clamped", row and row[2] == "voice" and row[4] == {"duration_ms": 300000}, row)
    ack = [f for f in frames if f.get("type") == "ack"]
    check("ack to sender, no key", len(ack) == 1 and "attachment_key" not in json.dumps(ack) and key not in json.dumps(ack), frames)
    f = sock_b.sent[-1]
    check("DM frame: constant text, rebuilt meta", f["text"] == FALLBACK and f["attachment_meta"] == {"duration_ms": 300000}
          and f["attachment_kind"] == "voice", f)
    check("DM frame: URL, never a key field", f["attachment_url"] and "attachment_key" not in f, f)
    for ms in (1000, 300000):
        k = vkey(w.a)
        send(w.a, k, w.b, meta={"duration_ms": ms})
        check(f"boundary {ms} accepted", (stored(k) or [0] * 5)[4] == {"duration_ms": ms}, stored(k))
    # text that the content filter would reject is simply discarded, not filtered
    k = vkey(w.a)
    send(w.a, k, w.b, text="blowjob")
    check("client text discarded (not filtered, not stored)", stored(k) is not None and sock_b.sent[-1]["text"] == FALLBACK, stored(k))

    offline(w.b)
    offline(w.c)
    PUSHED.clear()
    dm_id, dm_key = new_voice(w.a, w.b)
    check("DM push label", [p["body"] for p in PUSHED] == [LABEL], PUSHED)
    PUSHED.clear()
    gm_id, gm_key = new_voice(w.a, w.b, w.g)
    check("group push label", sorted(p["body"] for p in PUSHED) == [LABEL, LABEL], PUSHED)
    sql("INSERT INTO thread_followers (thread_id, user_id) VALUES (%s,%s),(%s,%s) ON CONFLICT DO NOTHING",
        (w.t, w.b, w.t, w.c))
    sock_c = connect(w.c)
    PUSHED.clear()
    tkey = vkey(w.a)
    tsend(w.a, w.t, tkey, meta={"duration_ms": 4000, "x": 1})
    trow = stored(tkey, "thread_messages")
    check("thread saved with rebuilt meta", trow and trow[4] == {"duration_ms": 4000}, trow)
    tf = [f for f in sock_c.sent if f.get("type") == "thread_message"][-1]
    check("thread frame: constant body, URL, no key", tf["body"] == FALLBACK and tf["attachment_url"]
          and "attachment_key" not in tf, tf)
    check("thread push label", [p["body"] for p in PUSHED] == [LABEL], PUSHED)
    tm_id = trow[0]

    H = cookie(w.b)
    set_flag("chat_pagination", "on", w.a)
    set_flag("chat_pagination_dm", "on", w.a)
    for label, url, mid, k in (
        ("group history", f"/groups/{w.b}/{w.g}/messages", gm_id, gm_key),
        ("DM history", f"/friends/{w.b}/{w.a}/messages", dm_id, dm_key),
        ("thread history", f"/groups/{w.b}/{w.g}/threads/{w.t}/messages", tm_id, tkey),
    ):
        r = client.get(url, headers=H)
        rows = [m for m in r.json().get("messages", []) if m.get("id") == mid] if r.status_code == 200 else []
        check(f"{label}: voice row with URL and meta", len(rows) == 1 and rows[0]["attachment_kind"] == "voice"
              and rows[0]["attachment_url"] and rows[0]["text"] == FALLBACK, r.text[:600])
        check(f"{label}: no stored key field", "attachment_key" not in r.text, r.text[:600])
    set_flag("group_media", "on", w.a)
    r = client.get(f"/groups/{w.b}/{w.g}/media", headers=H)
    check("voice not listed in media gallery", r.status_code == 200 and gm_id not in r.text, r.text[:300])
    return (dm_id, dm_key), (gm_id, gm_key), (tm_id, tkey)


def test_labels(client, w, gm_id, tm_id):
    print("reply, thread preview, pin labels")
    for flag in ("chat_replies", "message_pins"):
        set_flag(flag, "on", w.a)
    limiter.reset()
    sock = connect(w.c)
    send(w.b, vkey(w.b), w.a, w.g, reply_to=gm_id)
    f = sock.sent[-1]
    check("reply snippet label (main chat)", f.get("reply_to_text") == LABEL, f)
    tsend(w.b, w.t, vkey(w.b), reply_to=tm_id)
    f = sock.sent[-1]
    check("reply snippet label (thread), voice reply allowed", f.get("reply_to_text") == LABEL, f)
    r = client.post(f"/groups/{w.b}/{w.g}/threads", json={"message_id": gm_id}, headers=cookie(w.b))
    check("thread root preview and auto title use the label", r.status_code == 201
          and r.json()["root_preview"] == LABEL and "update FellowScript" not in r.text, r.text)
    r = client.post(f"/message-pins/{w.a}/{gm_id}", headers=cookie(w.a))
    check("pin voice message", r.status_code == 200, r.text)
    r = client.get(f"/message-pins/{w.a}/group/{w.g}", headers=cookie(w.a))
    check("pin preview label", r.status_code == 200 and LABEL in r.text and "update FellowScript" not in r.text, r.text)
    base = f"/groups/{w.a}/{w.g}/threads/{w.t}"
    r = client.post(f"{base}/messages/{tm_id}/pin", headers=cookie(w.a))
    check("pin thread voice message", r.status_code == 200, r.text)
    r = client.get(f"{base}/pins", headers=cookie(w.a))
    check("thread pin preview label", r.status_code == 200 and LABEL in r.text and "update FellowScript" not in r.text, r.text)


def test_c5(w):
    print("C5: unkeyed kinds cannot carry a key")
    for kind in (None, "gif"):
        for gid in (None, w.g):
            sock = connect(w.b)
            marker = f"c5-{uuid.uuid4().hex}"
            foreign = vkey(w.c)
            asyncio.run(manager.send_msg({
                "from_user": w.a, "to_users": [w.b], "group_id": gid, "timestamp": TS, "text": marker,
                "attachment_kind": kind, "attachment_key": foreign,
                "attachment_meta": {"url": "https://media.giphy.com/x.gif"}}))
            label = f"kind={kind} {'group' if gid else 'dm'}"
            check(f"C5 {label}: key not stored", stored(foreign) is None, stored(foreign))
            f = sock.sent[-1] if sock.sent else {}
            check(f"C5 {label}: delivered without URL", f.get("text") == marker and not f.get("attachment_url"), f)
        foreign = vkey(w.c)
        tmarker = f"c5t-{uuid.uuid4().hex}"
        sock = connect(w.b)
        asyncio.run(send_thread_message(manager, {
            "from_user": w.a, "type": "thread_message", "thread_id": w.t, "text": tmarker,
            "attachment_kind": kind, "attachment_key": foreign,
            "attachment_meta": {"url": "https://media.giphy.com/x.gif"}}))
        check(f"C5 thread kind={kind}: key not stored", stored(foreign, "thread_messages") is None)


def test_playback(client, w, dm, gm, tm):
    print("playback endpoint")
    (dm_id, dm_key), (gm_id, _), (tm_id, _) = dm, gm, tm
    limiter.reset()
    cookies = {u: cookie(u) for u in (w.a, w.b, w.c, w.d)}

    def get(user, mid):
        return client.get(f"/message/voice-url/{user}/{mid}", headers=cookies[user])

    not_found = get(w.d, str(uuid.uuid4()))
    check("unknown id 404", not_found.status_code == 404, not_found.text)

    def denied(label, user, mid):
        r = get(user, mid)
        check(f"404 uniform: {label}", r.status_code == 404 and r.json() == not_found.json(), (r.status_code, r.text))

    for u, label in ((w.a, "author"), (w.b, "recipient")):
        for mid, where in ((dm_id, "dm"), (gm_id, "group"), (tm_id, "thread")):
            r = get(u, mid)
            body = r.json()
            check(f"200 {label} {where}", r.status_code == 200 and set(body) == {"id", "attachment_url", "expires_in"}
                  and body["id"] == mid and body["expires_in"] == 3600 and body["attachment_url"].startswith("https://")
                  and r.headers.get("cache-control") == "no-store", r.text)
    check("200 other member group", get(w.c, gm_id).status_code == 200)
    check("upper-case message id resolves", get(w.b, gm_id.upper()).status_code == 200)
    denied("third party on a DM", w.c, dm_id)
    denied("non-member on DM", w.d, dm_id)
    denied("non-member on group", w.d, gm_id)
    denied("non-member on thread", w.d, tm_id)
    denied("malformed id", w.a, "not-a-uuid")
    denied("text message", w.a, w.root)
    image_key = own_key(w.a)
    denied("image message", w.a, make_msg(w.a, w.g, kind="image", key=image_key))
    r = client.get(f"/message/voice-url/{w.a}/{dm_id}", headers=cookies[w.d])
    check("another user's path 403", r.status_code == 403, r.text)
    r = client.get(f"/message/voice-url/{w.a}/{dm_id}")
    check("anonymous 401/403", r.status_code in (401, 403), r.text)

    for blocker, blocked in ((w.c, w.a), (w.a, w.c)):
        sql("INSERT INTO blocked_users (blocker_id, blocked_id) VALUES (%s,%s)", (blocker, blocked))
        denied("blocked pair, group", w.c, gm_id)
        denied("blocked pair, thread", w.c, tm_id)
        sql("DELETE FROM blocked_users WHERE blocker_id=%s AND blocked_id=%s", (blocker, blocked))
    for blocker, blocked in ((w.b, w.a), (w.a, w.b)):
        sql("INSERT INTO blocked_users (blocker_id, blocked_id) VALUES (%s,%s)", (blocker, blocked))
        denied("blocked DM, recipient", w.b, dm_id)
        denied("blocked DM, author", w.a, dm_id)
        n = voice_count()
        frames = send(w.a, vkey(w.a), w.b)  # DM rows still friends: blocked is a silent drop
        check("blocked DM send saves nothing", voice_count() == n, frames)
        sql("DELETE FROM blocked_users WHERE blocker_id=%s AND blocked_id=%s", (blocker, blocked))
    sql("DELETE FROM user_friends WHERE user_id IN (%s,%s) AND friend_id IN (%s,%s)", (w.a, w.b, w.a, w.b))
    denied("unfriended DM", w.b, dm_id)
    befriend(w.a, w.b)

    sql("UPDATE groups SET users=%s WHERE _id=%s", ([w.a, w.b], w.g))
    denied("removed member, group", w.c, gm_id)
    denied("removed member, thread", w.c, tm_id)
    sql("UPDATE groups SET users=%s WHERE _id=%s", ([w.b, w.c], w.g))
    denied("author left the group", w.b, gm_id)
    denied("author left the group, thread", w.b, tm_id)
    denied("removed author reads own", w.a, gm_id)
    sql("UPDATE groups SET users=%s WHERE _id=%s", ([w.a, w.b, w.c], w.g))

    sql("UPDATE users SET suspended_at = NOW() WHERE _id=%s", (w.b,))
    r_dm, r_g, r_t = get(w.b, dm_id), get(w.b, gm_id), get(w.b, tm_id)
    check("suspended caller gets nothing", all(r.status_code in (401, 403, 404) for r in (r_dm, r_g, r_t)),
          (r_dm.status_code, r_g.status_code, r_t.status_code))
    db = vm.VoiceMessageManager(w.b)
    try:
        check("suspended caller denied by the resolver itself",
              all(db.playback_url(m) is None for m in (dm_id, gm_id, tm_id)))
    finally:
        db.close()
    sql("UPDATE users SET suspended_at = NULL WHERE _id=%s", (w.b,))
    cookies[w.b] = cookie(w.b)

    set_flag("voice_messages", "off", w.a)
    check("playback works with flag off", all(get(w.b, m).status_code == 200 for m in (dm_id, gm_id, tm_id)))
    set_flag("voice_messages", "on", w.a)

    original = vm.generate_download_url
    vm.generate_download_url = lambda *a, **k: None
    try:
        r = get(w.b, dm_id)
        check("storage unavailable 503", r.status_code == 503 and dm_key not in r.text, r.text)
        check("503 not leaked to the unauthorized", get(w.d, dm_id).status_code == 404)
    finally:
        vm.generate_download_url = original

    limiter.reset()
    codes = [get(w.b, dm_id).status_code for _ in range(60)]
    codes += [get(w.b, gm_id).status_code for _ in range(60)]
    check("120 requests allowed", codes == [200] * 120, sorted(set(codes)))
    check("121st limited across message ids", get(w.b, tm_id).status_code == 429)
    check("limit is per user", get(w.a, dm_id).status_code == 200)
    limiter.reset()


def test_delete(client, w):
    print("delete, restore, purge, removers")
    set_flag("message_delete", "on", w.a)
    limiter.reset()
    A, B = cookie(w.a), cookie(w.b)
    mid, key = new_voice(w.a, w.b, w.g)
    url = f"/groups/{w.a}/{w.g}/messages/{mid}"
    check("non-author cannot delete", client.delete(f"/groups/{w.b}/{w.g}/messages/{mid}", headers=B).status_code == 404)
    set_flag("voice_messages", "off", w.a)
    r = client.delete(url, headers=A)
    check("author delete (voice flag off)", r.status_code == 200, r.text)
    check("deleted: no playback", client.get(f"/message/voice-url/{w.b}/{mid}", headers=B).status_code == 404)
    r = client.post(url + "/restore", headers=A)
    check("restore keeps the recording", r.status_code == 200 and
          client.get(f"/message/voice-url/{w.b}/{mid}", headers=B).status_code == 200, r.text)
    client.delete(url, headers=A)
    set_flag("voice_messages", "on", w.a)
    md.purge_once(10000)
    check("inside retention: kept", row_state("messages", mid)[0] == key and not queued(key))
    age("messages", mid)
    r = client.post("/reports/", json={"content_type": "message", "content_id": mid, "reason": "abuse"}, headers=B)
    check("deleted message can still be reported", r.status_code == 201, r.text)
    md.purge_once(10000)
    check("open report: kept", row_state("messages", mid)[0] == key and not queued(key))
    sql("UPDATE content_reports SET status='dismissed' WHERE content_id=%s", (mid,))
    md.purge_once(10000)
    check("purged and queued", row_state("messages", mid)[0] is None and queued(key))

    k = vkey(w.a)
    send(w.a, k, w.b, w.g)
    first = stored(k)[0]
    send(w.a, k, w.b, w.g)
    second = stored(k)[0]
    check("same key sent twice", first != second)
    run_remover("message", first)
    check("remover keeps a still-referenced key", row_state("messages", first) is None and not queued(k))
    run_remover("message", second)
    check("remover queues the last reference", queued(k))
    tid, tk = new_tvoice(w.a, w.t)
    run_remover("thread_message", tid)
    check("thread remover queues", row_state("thread_messages", tid) is None and queued(tk))
    img_key = own_key(w.a)
    img = make_msg(w.a, w.g, kind="image", key=img_key)
    run_remover("message", img)
    check("image removal behaviour unchanged (not queued)", row_state("messages", img) is None and not queued(img_key))
    run_remover("message", str(uuid.uuid4()))
    check("remover of an unknown id is a no-op", True)


def test_thread_and_group_delete(client, w):
    print("thread delete, group delete, last-member leave")
    limiter.reset()
    A, B = cookie(w.a), cookie(w.b)
    root = make_msg(w.a, w.g, "r2")
    t2 = make_thread(w.g, root, w.a)
    _, k = new_tvoice(w.a, t2)
    r = client.delete(f"/groups/{w.a}/{w.g}/threads/{t2}", headers=A)
    check("thread delete queues voice object", r.status_code == 204 and queued(k), r.text)

    g2 = make_group([w.a, w.b], creator=w.a)
    gm_id, gm_key = new_voice(w.a, w.b, g2)
    t3 = make_thread(g2, make_msg(w.a, g2), w.a)
    _, tk = new_tvoice(w.a, t3)
    shared = vkey(w.a)
    send(w.a, shared, w.b, g2)
    shared_mid = stored(shared)[0]
    tsend(w.a, t3, shared)
    r = client.delete(f"/groups/{w.a}/{g2}", headers=A)
    check("group delete ok", r.status_code == 204, r.text)
    state = row_state("messages", gm_id)
    check("main-chat voice soft-deleted, key held", state[1] is not None and state[0] == gm_key and not queued(gm_key), state)
    check("thread voice queued", queued(tk))
    check("key shared with main chat not queued early", not queued(shared))
    check("not restorable", client.post(f"/groups/{w.a}/{g2}/messages/{gm_id}/restore", headers=A).status_code == 404)
    for u, h in ((w.a, A), (w.b, B)):
        check("orphaned group voice not playable",
              client.get(f"/message/voice-url/{u}/{gm_id}", headers=h).status_code == 404)
    r = client.get(f"/friends/{w.b}/{w.a}/messages", headers=B)
    check("orphaned group voice not in DM history", r.status_code == 200 and gm_id not in r.text, r.text[:200])
    age("messages", gm_id)
    age("messages", shared_mid)
    md.purge_once(10000)
    check("sweeper queues group voice after retention", queued(gm_key) and queued(shared))

    g3 = make_group([w.a], creator=w.a)
    mid, key = new_voice(w.a, w.a, g3)
    r = client.post(f"/groups/{w.a}/{g3}/leave", headers=A)
    check("last-member leave soft-deletes voice", r.status_code == 204 and row_state("messages", mid)[1] is not None, r.text)


def test_account_deletion(client):
    print("account deletion")
    w = World()
    set_flag("threads", "on", w.a)
    limiter.reset()
    u, b = w.a, w.b
    A, B = cookie(u), cookie(b)
    plain = new_voice(u, b, w.g)
    dm = new_voice(u, b)
    tplain = new_tvoice(u, w.t)
    gone = new_voice(u, b, w.g)
    sql("UPDATE messages SET deleted_at = NOW() WHERE _id=%s", (gone[0],))
    held = new_voice(u, b, w.g)
    theld = new_tvoice(u, w.t)
    dheld = new_voice(u, b)
    # one object referenced by a reported and an unreported row
    skey = vkey(u)
    send(u, skey, b, w.g)
    s_reported = stored(skey)[0]
    send(u, skey, b, w.g)
    s_free = stored(skey)[0]
    other = new_voice(b, u, w.g)
    image_key = own_key(u)
    image = make_msg(u, w.g, kind="image", key=image_key)

    reports = {}
    for ct, mid in (("message", held[0]), ("thread_message", theld[0]), ("message", dheld[0]), ("message", s_reported)):
        mails = []
        original_send = reports_module.send_email
        reports_module.send_email = lambda *a, **k: mails.append(a)
        try:
            r = client.post("/reports/", json={"content_type": ct, "content_id": mid, "reason": "abuse"}, headers=B)
        finally:
            reports_module.send_email = original_send
        check(f"report {ct} accepted", r.status_code == 201, r.text)
        reports[mid] = r.json().get("id")
        check(f"report {ct} email carries the playback command",
              len(mails) == 1 and f"admin_actions playback {reports[mid]}" in mails[0][3], mails)

    r = client.delete(f"/user/{u}", headers=A)
    check("account deleted", r.status_code == 204, r.text)
    for label, table, (mid, key) in (("group", "messages", plain), ("dm", "messages", dm),
                                     ("thread", "thread_messages", tplain), ("soft-deleted", "messages", gone)):
        state = row_state(table, mid)
        check(f"unreported {label}: row stays, key cleared, object queued",
              state is not None and state[0] is None and queued(key), state)
    check("unreported: not playable",
          client.get(f"/message/voice-url/{b}/{plain[0]}", headers=B).status_code == 404)
    for label, table, (mid, key) in (("group", "messages", held), ("thread", "thread_messages", theld),
                                     ("dm", "messages", dheld)):
        state = row_state(table, mid)
        check(f"reported {label}: hidden, key held",
              state[0] == key and state[1] is not None and not queued(key), state)
        check(f"reported {label}: not playable to members",
              client.get(f"/message/voice-url/{b}/{mid}", headers=B).status_code == 404)
    check("shared key held while one row is reported",
          row_state("messages", s_free)[0] is None and row_state("messages", s_reported)[0] == skey and not queued(skey))
    n_open = sql("SELECT COUNT(*) FROM content_reports WHERE _id = ANY(%s::uuid[]) AND status='open'",
                 (list(reports.values()),))[0][0]
    check("reports survive the account", n_open == 4, n_open)
    check("another user's voice untouched", row_state("messages", other[0]) == (other[1], None) and not queued(other[1]))
    check("image object behaviour unchanged", row_state("messages", image)[0] == image_key and not queued(image_key))

    md.purge_once(10000)
    for mid, key in (held, dheld):
        age("messages", mid)
    md.purge_once(10000)
    check("purge keeps reported recordings, even past retention",
          all(row_state(t, m)[0] == k and not queued(k) for t, (m, k) in
              (("messages", held), ("messages", dheld), ("thread_messages", theld))))

    res = admin_cli("playback", reports[held[0]])
    check("CLI playback: soft-deleted reported message, 10 minute link", res.returncode == 0
          and held[1] in res.stdout and "expires in 10 minutes" in res.stdout and "Expires=" in res.stdout,
          (res.returncode, res.stdout[-400:], res.stderr[-400:]))
    ttls = []
    original_url = vm.generate_download_url
    vm.generate_download_url = lambda key, expires_in=None: ttls.append((key, expires_in)) or "https://example"
    db = DBManager()
    try:
        vm.reported_voice_url(db.cur, "message", held[0])
        check("moderator link: held key, 600 s TTL", ttls == [(held[1], 600)], ttls)
        check("moderator link: non-voice content gives nothing",
              vm.reported_voice_url(db.cur, "message", image) is None
              and vm.reported_voice_url(db.cur, "note", held[0]) is None)
    finally:
        db.close()
        vm.generate_download_url = original_url
    res = admin_cli("playback", reports[theld[0]])
    check("CLI playback: thread message", res.returncode == 0 and theld[1] in res.stdout, res.stderr[-400:])
    res = admin_cli("playback", str(uuid.uuid4()))
    check("CLI playback: unknown report fails", res.returncode == 1 and "No report" in res.stderr, res.stderr[-400:])

    # remove-content on a held recording of a deleted account
    res = admin_cli("resolve", reports[held[0]], "--remove-content", "--eject")
    check("CLI resolve --remove-content --eject on deleted account", res.returncode == 0, res.stderr[-600:])
    check("removed content queued", row_state("messages", held[0]) is None and queued(held[1]))
    res = admin_cli("resolve", reports[theld[0]], "--remove-content")
    check("CLI resolve thread message", res.returncode == 0 and row_state("thread_messages", theld[0]) is None
          and queued(theld[1]), res.stderr[-600:])
    res = admin_cli("playback", reports[held[0]])
    check("CLI playback after removal fails cleanly", res.returncode == 1 and "No playable" in res.stderr, res.stderr[-400:])

    # dismissed reports release on the next purge run, with message_delete off
    set_flag("message_delete", "off", b)
    sql("UPDATE content_reports SET status='dismissed' WHERE _id = ANY(%s::uuid[])",
        ([reports[dheld[0]], reports[s_reported]],))
    md.purge_once(10000)
    check("closed report: orphan released", row_state("messages", dheld[0])[0] is None and queued(dheld[1]))
    check("closed report: shared key released", row_state("messages", s_reported)[0] is None and queued(skey))
    counts = md.purge_once(10000)
    check("purge is idempotent", counts["failed"] == 0, counts)
    sql("DELETE FROM content_reports WHERE _id = ANY(%s::uuid[])", (list(reports.values()),))

    # a failing hook aborts the whole deletion
    z = make_user("voice")
    befriend(z, b)
    zm = new_voice(z, b)
    sql("INSERT INTO content_reports (reporter_id, reported_user_id, content_type, content_id, reason) "
        "VALUES (%s,%s,'message',%s,'abuse')", (b, z, zm[0]))
    original = vm.unreferenced_keys

    def boom(*a, **k):
        raise RuntimeError("boom")

    vm.unreferenced_keys = boom
    try:
        quiet = TestClient(main_module.app, raise_server_exceptions=False)
        r = quiet.delete(f"/user/{z}", headers=cookie(z))
    finally:
        vm.unreferenced_keys = original
    check("failing hook: deletion fails", r.status_code >= 500, r.status_code)
    check("failing hook: nothing changed",
          sql("SELECT 1 FROM users WHERE _id=%s", (z,)) and row_state("messages", zm[0]) == (zm[1], None)
          and sql("SELECT reported_user_id::text FROM content_reports WHERE content_id=%s", (zm[0],))[0][0] == z)


def test_delete_held_thread_after_account_deletion(client):
    print("thread / group delete of a held recording whose author account is gone")
    w = World()
    set_flag("threads", "on", w.a)
    limiter.reset()
    A, B = cookie(w.a), cookie(w.b)
    t2 = make_thread(w.g, make_msg(w.b, w.g, "r2"), w.b)
    in_thread = new_tvoice(w.a, t2)
    in_group = new_tvoice(w.a, w.t)
    for mid, _ in (in_thread, in_group):
        sql("INSERT INTO content_reports (reporter_id, reported_user_id, content_type, content_id, reason) "
            "VALUES (%s,%s,'thread_message',%s,'abuse')", (w.b, w.a, mid))
    r = client.delete(f"/user/{w.a}", headers=A)
    check("held: author deleted, keys held", r.status_code == 204
          and not queued(in_thread[1]) and not queued(in_group[1]), r.text)
    r = client.delete(f"/groups/{w.b}/{w.g}/threads/{t2}", headers=B)
    check("held: thread delete keeps the recording (snapshot on the open report)",
          r.status_code == 204 and not queued(in_thread[1])
          and sql("SELECT evidence_key FROM content_reports WHERE content_id=%s", (in_thread[0],))[0][0] == in_thread[1],
          r.text)
    for u in (w.b, w.c):
        r = client.post(f"/groups/{u}/{w.g}/leave", headers=cookie(u))
        check("held: member leaves", r.status_code == 204, r.text)
    check("held: group delete keeps the recording",
          not queued(in_group[1])
          and sql("SELECT evidence_key FROM content_reports WHERE content_id=%s", (in_group[0],))[0][0] == in_group[1])
    sql("UPDATE content_reports SET status='dismissed' WHERE content_id = ANY(%s::uuid[])", ([in_thread[0], in_group[0]],))
    md.purge_once(10000)
    check("held: released after the reports close", queued(in_thread[1]) and queued(in_group[1]))
    sql("DELETE FROM content_reports WHERE content_id = ANY(%s::uuid[])", ([in_thread[0], in_group[0]],))


def test_report_email():
    print("report email")
    rid = str(uuid.uuid4())
    for ct in ("message", "thread_message"):
        _, html_body, text_body = content_report_email(rid, "r", "u", "id", ct, str(uuid.uuid4()), FALLBACK, "abuse", "")
        cmd = f"admin_actions playback {rid}"
        check(f"{ct} email says how to listen", cmd in html_body and cmd in text_body)
    _, html_body, text_body = content_report_email(rid, "r", "u", "id", "message", str(uuid.uuid4()), "hi", "abuse", "")
    check("text report email unchanged", "playback" not in html_body and "playback" not in text_body)


def test_real_socket(client, w):
    print("real websocket")
    limiter.reset()
    offline(w.a)
    offline(w.b)
    key = vkey(w.a)
    with client.websocket_connect(f"/message/ws/{w.a}", headers=cookie(w.a)) as sock:
        sock.send_json({"from_user": w.b, "to_users": [w.b], "group_id": None, "timestamp": TS, "text": "",
                        "attachment_kind": "voice", "attachment_key": key,
                        "attachment_meta": {"duration_ms": 2500}, "client_ref": "ref-ws"})
        frame = sock.receive_json()
        while frame.get("type") == "ping":
            frame = sock.receive_json()
        check("real socket: ack, sender from session", frame.get("type") == "ack"
              and (stored(key) or [None, None])[1] == w.a, frame)
        sock.send_json({"to_users": [w.b], "group_id": None, "timestamp": TS, "text": "",
                        "attachment_kind": "voice", "attachment_key": vkey(w.b),
                        "attachment_meta": {"duration_ms": 2500}})
        frame = sock.receive_json()
        while frame.get("type") == "ping":
            frame = sock.receive_json()
        check("real socket: foreign key refused, socket stays", frame.get("reason") == "not_allowed", frame)


def main():
    require_scratch_db()
    cap = LogCapture()
    logging.getLogger().addHandler(cap)
    limiter.reset()
    try:
        with TestClient(main_module.app) as client:
            w = World()
            set_flag("threads", "on", w.a)
            test_config_and_flag(client, w)
            test_send_refusals(w)
            dm, gm, tm = test_send_ok(client, w)
            test_labels(client, w, gm[0], tm[0])
            test_c5(w)
            test_playback(client, w, dm, gm, tm)
            test_delete(client, w)
            test_thread_and_group_delete(client, w)
            test_account_deletion(client)
            test_delete_held_thread_after_account_deletion(client)
            test_report_email()
            test_real_socket(client, w)
        messages = [r.getMessage() for r in cap.records
                    if r.name.startswith(("backend", "routes", "main", "db"))]
        leaked = [m for m in messages if any(k in m for k in KEYS) or "X-Amz-" in m or "Signature=" in m]
        check("logs carry no stored key or presigned URL", not leaked, leaked[:5])
    finally:
        logging.getLogger().removeHandler(cap)
        if KEYS:
            ids = "SELECT _id FROM messages WHERE attachment_key = ANY(%s)"
            sql(f"DELETE FROM message_recipients WHERE message_id IN ({ids})", (KEYS,))
            sql("DELETE FROM messages WHERE attachment_key = ANY(%s)", (KEYS,))
        manager.active_connections.clear()
        finish(FLAG_NAMES)


if __name__ == "__main__":
    main()
