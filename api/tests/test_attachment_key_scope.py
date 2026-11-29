"""Regression tests for task 20261128-attachment-key-hotfix.

Only the image / video / file kinds own an upload. The main-chat send path used
to store and presign any client-supplied ``attachment_key`` sent with no
``attachment_kind`` or with ``gif``, so knowing a key was enough to mint new
links to that object. This suite proves, against the scratch database only:

  1. DM and group sends with such a key: stored key NULL, live
     ``attachment_url`` null, no URL in any history shape; the gif still sends
  2. rows already stored that way are never presigned (history, restore frame)
     and the purge sweeper never queues their key for deletion
  3. control: own-prefix image/video/file keys are still stored and presigned

Run with: cd api && ../.venv/bin/python tests/test_attachment_key_scope.py
"""
import asyncio
import json
import os
import sys
import uuid

import _pathfix  # noqa: F401,E402

os.environ.setdefault("S3_BUCKET_NAME", "test-bucket")
os.environ.setdefault("S3_REGION", "us-east-1")

# Sets the dummy AWS credentials and supplies the shared scratch-DB helpers.
from test_ws_send_hardening import (  # noqa: E402
    Env, befriend, cleanup, new_group, new_user, payload, saved, sql,
)
from db import DBManager  # noqa: E402
from backend.interactions import message_delete as md  # noqa: E402
from backend.interactions.friends import FriendsManager  # noqa: E402
from backend.interactions.groups import GroupsManager  # noqa: E402
from backend.interactions.threads_config import get_message_delete_config  # noqa: E402
from backend.interactions.send_guard import validate_attachment_key  # noqa: E402

PASSED, FAILED = [], []
GIF_URL = "https://media.example/g.gif"


def check(label: str, cond: bool, detail: str = ""):
    if cond:
        PASSED.append(label)
        print(f"  OK   {label}")
    else:
        FAILED.append((label, detail))
        print(f"  FAIL {label}  -- {detail}")


def stored_key(marker):
    ids = saved(marker)
    return sql("SELECT attachment_key FROM messages WHERE _id = %s", (ids[0],))[0][0] if ids else "<not saved>"


def history_rows(viewer, friend, group_id, marker):
    """Every history shape that carries ``marker``: legacy and paged."""
    rows = []
    if group_id:
        m = GroupsManager(viewer, group_id)
        try:
            data = m.fetch_group()
            rows += data["host_msgs"] + data["other_msgs"]
            rows += m.fetch_message_page(100)["messages"]
        finally:
            m.close()
    else:
        for page_limit in (None, 100):
            m = FriendsManager(viewer)
            try:
                data = m.read_friend(friend, page_limit=page_limit)
                rows += data.get("messages", []) + data.get("host_msgs", []) + data.get("other_msgs", [])
            finally:
                m.close()
    return [r for r in rows if r.get("text") == marker]


def check_no_url(label, rows):
    check(f"{label}: legacy and paged history carry the row with no URL or key",
          len(rows) == 2 and all(not r.get("attachment_url") and "attachment_key" not in r for r in rows),
          str(rows))


async def run():
    users, groups = [], []

    def mk(prefix):
        u = new_user(prefix)
        users.append(u)
        return u

    sender, peer = mk("akey_sender"), mk("akey_peer")
    befriend(sender, peer)
    gid = new_group([sender, peer])
    groups.append(gid)
    env = Env(sender, peer)
    victim = str(uuid.uuid4())
    foreign = [f"attachments/{victim}/{uuid.uuid4().hex}.jpg", f"profile-photos/{victim}/{uuid.uuid4().hex}.jpg"]
    variants = [
        ("no kind", {}),
        ("null kind", {"attachment_kind": None}),
        ("gif", {"attachment_kind": "gif", "attachment_meta": {"url": GIF_URL}}),
    ]
    try:
        print("=== 1. send path discards a key under a kind that owns no upload ===")
        for chat, group_id in (("DM", ""), ("group", gid)):
            for label, extra in variants:
                for key in foreign + [f"attachments/{sender}/own.jpg"]:
                    name = f"{chat} {label} {key.split('/')[0]}{' (own)' if sender in key else ''}"
                    marker = f"akey-{uuid.uuid4().hex[:10]}"
                    env.ws[sender].sent.clear()
                    env.ws[peer].sent.clear()
                    await env.send(payload(sender, [peer], group_id, marker, attachment_key=key, **extra))
                    check(f"{name}: sent, stored key NULL", stored_key(marker) is None, str(stored_key(marker)))
                    frames = [f for f in env.ws[peer].sent if f.get("text") == marker]
                    check(f"{name}: live frame attachment_url null",
                          len(frames) == 1 and frames[0]["attachment_url"] is None and key not in json.dumps(frames),
                          str(frames))
                    if label == "gif":
                        check(f"{name}: gif still delivered",
                              len(frames) == 1 and frames[0]["attachment_kind"] == "gif"
                              and frames[0]["attachment_meta"].get("url") == GIF_URL, str(frames))
                    check_no_url(name, history_rows(peer, sender, group_id, marker))

        print("\n=== 2. rows already stored with such a key ===")
        days = get_message_delete_config().evidence_retention_days + 1
        for kind in (None, "gif", "verse", "note"):
            for chat, group_id in (("DM", ""), ("group", gid)):
                marker = f"akey-old-{uuid.uuid4().hex[:10]}"
                await env.send(payload(sender, [peer], group_id, marker))
                mid = saved(marker)[0]
                key = f"profile-photos/{victim}/{uuid.uuid4().hex}.jpg"
                sql("UPDATE messages SET attachment_kind = %s, attachment_key = %s WHERE _id = %s", (kind, key, mid))
                name = f"stored {chat} kind={kind}"
                check_no_url(name, history_rows(peer, sender, group_id, marker))
                frame = md.restored_frame({
                    "id": mid, "group_id": group_id, "sender": sender, "body": marker, "created_at": "t",
                    "seq": 0, "attachment_kind": kind, "attachment_key": key, "attachment_meta": {},
                    "mentions": None,
                })
                check(f"{name}: restore frame has no URL", frame["attachment_url"] is None, str(frame))
                sql("UPDATE messages SET deleted_at = NOW() - make_interval(days => %s) WHERE _id = %s", (days, mid))
                md.purge_once(batch_size=1000)
                check(f"{name}: purged without queueing the key",
                      stored_key_by_id(mid) is None
                      and not sql("SELECT 1 FROM pending_s3_deletes WHERE key = %s", (key,)))
        check("a key under an unkeyed kind never validates",
              not validate_attachment_key(sender, None, foreign[0])
              and not validate_attachment_key(sender, "gif", f"attachments/{sender}/own.jpg"))

        for kind in ("image", "video", "file"):
            key = f"attachments/{sender}/{uuid.uuid4().hex}.bin"
            frame = md.restored_frame({
                "id": str(uuid.uuid4()), "group_id": gid, "sender": sender, "body": "b", "created_at": "t",
                "seq": 0, "attachment_kind": kind, "attachment_key": key, "attachment_meta": {},
                "mentions": None,
            })
            check(f"{kind}: restore frame keeps its URL", key in (frame["attachment_url"] or ""), str(frame))

        print("\n=== 3. control: own upload keys still stored and presigned ===")
        for chat, group_id in (("DM", ""), ("group", gid)):
            for kind, meta in (("image", {"width": 1, "height": 1}), ("video", {"duration": 1}),
                               ("file", {"filename": "a.pdf"})):
                marker = f"akey-own-{uuid.uuid4().hex[:10]}"
                key = f"attachments/{sender}/{uuid.uuid4().hex}.bin"
                env.ws[peer].sent.clear()
                await env.send(payload(sender, [peer], group_id, marker, attachment_kind=kind,
                                       attachment_key=key, attachment_meta=meta))
                frames = [f for f in env.ws[peer].sent if f.get("text") == marker]
                check(f"{chat} {kind}: key stored", stored_key(marker) == key)
                check(f"{chat} {kind}: live frame has a URL",
                      len(frames) == 1 and key in (frames[0]["attachment_url"] or ""), str(frames))
                rows = history_rows(peer, sender, group_id, marker)
                check(f"{chat} {kind}: both history shapes have a URL",
                      len(rows) == 2 and all(key in (r.get("attachment_url") or "") for r in rows), str(rows))
    finally:
        env.close()
        for uid in users:
            sql("DELETE FROM message_recipients WHERE message_id IN (SELECT _id FROM messages WHERE from_user = %s)", (uid,))
        cleanup(users, groups)


def stored_key_by_id(mid):
    return sql("SELECT attachment_key FROM messages WHERE _id = %s", (mid,))[0][0]


def main():
    d = DBManager()
    d.cur.execute("SHOW port")
    port = d.cur.fetchone()[0]
    d.close()
    if not (port == "55432" or (port == "5432" and os.environ.get("GITHUB_ACTIONS") == "true")):
        raise SystemExit(f"refusing to continue: not the scratch database (port {port})")
    asyncio.run(run())

    print(f"\n{'=' * 60}")
    if FAILED:
        print(f"RESULT: {len(PASSED)} passed, {len(FAILED)} FAILED")
        for label, detail in FAILED:
            print(f"  X {label} -- {detail}")
        print("STATUS: FAIL")
        sys.exit(1)
    print(f"RESULT: {len(PASSED)} passed, 0 failed")
    print("STATUS: ALL PASS")


if __name__ == "__main__":
    main()
