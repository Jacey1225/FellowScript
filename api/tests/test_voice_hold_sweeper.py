"""Tests for task 20261204-voice-flag-on (backend steps 1-2): reported voice
recordings are held against thread, group and account deletion, released by the
purge job once the report is no longer open, and the unsent-upload sweeper.

Scratch database only (``require_scratch_db``); S3 is never contacted (the lister
is injected, downloads are stubbed). Proves:
  * hold: thread delete, group delete (API and last-member leave), reporter and
    reported account deletion keep a recording with an open report (key snapshot
    on ``content_reports.evidence_key``), never queue it, and release it through
    ``message_delete.purge_once`` after the report closes (also with several
    reports or a key still used by another row); unreported and foreign-prefix
    keys behave as before; moderator playback works after the row is gone
  * ``deletable_key`` single-ownership rule
  * sweeper: disabled by default and never lists; with an injected lister it
    queues only aged, unreferenced, unreported ``attachments/<uid>/<hex>.m4a`` keys,
    in a bounded batch, through the outbox only; denied listing and lister errors
    are counted; the continuation token is kept
  * sweeper config: shipped values, startup check, bad files refused
Run with: cd api && ../.venv/bin/python tests/test_voice_hold_sweeper.py
"""
import _pathfix  # noqa: F401
from _thr_common import (  # noqa: F401
    FAILED, KEYS, check, cookie, finish, make_group, make_msg, make_thread, make_user, own_key,
    require_scratch_db, set_flag, sql,
)

import json
import tempfile
import uuid
from datetime import datetime, timedelta, timezone
from pathlib import Path

from botocore.exceptions import ClientError
from fastapi.testclient import TestClient

import main as main_module
from backend import startup_checks
from backend.interactions import attachments
from backend.config_loader import ConfigSectionError
from backend.interactions import message_delete as md, voice_messages as vm
from backend.interactions import voice_messages_config as vmc
from backend.rate_limiting import limiter
from db import DBManager
from test_voice_messages import FLAG_NAMES, World, new_tvoice, new_voice, queued, row_state, send, stored, vkey

NOW = datetime.now(timezone.utc)
OLD = NOW - timedelta(hours=48)
YOUNG = NOW - timedelta(hours=1)


RIDS: list = []


def new_world():
    """World with the voice_messages flag on (seeded off; main() resets it via finish)."""
    w = World()
    set_flag("voice_messages", "on", w.a)
    return w


def report(reporter, reported, ctype, mid, status="open"):
    rid = str(uuid.uuid4())
    RIDS.append(rid)
    sql("INSERT INTO content_reports (_id, reporter_id, reported_user_id, content_type, content_id, reason, status) "
        "VALUES (%s,%s,%s,%s,%s,'abuse',%s)", (rid, reporter, reported, ctype, mid, status))
    return rid


def evidence(rid):
    rows = sql("SELECT evidence_key FROM content_reports WHERE _id = %s", (rid,))
    return rows[0][0] if rows else "(report gone)"


def close(*rids):
    sql("UPDATE content_reports SET status='dismissed' WHERE _id = ANY(%s::uuid[])", (list(rids),))


def set_sweeper(enabled=True, age=24, batch=50, keys=1000):
    vmc._sweeper_cached = vmc.VoiceSweeperConfig(enabled, age, batch, keys)
    vm.reset_sweeper_for_tests()


def test_hold_thread_delete(client):
    print("thread delete holds a reported recording")
    w = new_world()
    set_flag("threads", "on", w.a)
    limiter.reset()
    A = cookie(w.a)
    t2 = make_thread(w.g, make_msg(w.a, w.g, "r2"), w.a)
    held_id, held_key = new_tvoice(w.a, t2)
    plain_id, plain_key = new_tvoice(w.a, t2)
    shared_id, shared_key = new_tvoice(w.a, t2)
    send(w.a, shared_key, w.b, w.g)  # the same object is also a main-chat message
    rid = report(w.b, w.a, "thread_message", held_id)
    rid_shared = report(w.b, w.a, "thread_message", shared_id)
    rid_closed = report(w.b, w.a, "thread_message", plain_id, status="dismissed")
    r = client.delete(f"/groups/{w.a}/{w.g}/threads/{t2}", headers=A)
    check("thread deleted", r.status_code == 204, r.text)
    check("open report: key not queued, snapshot on the report", not queued(held_key) and evidence(rid) == held_key)
    check("closed report: nothing held, normal queueing", queued(plain_key) and evidence(rid_closed) is None)
    check("key shared with a main-chat row: not queued", not queued(shared_key) and evidence(rid_shared) == shared_key)
    check("row is gone (hard delete), report remains",
          row_state("thread_messages", held_id) is None and bool(sql("SELECT 1 FROM content_reports WHERE _id=%s", (rid,))))

    ttls = []
    original = vm.generate_download_url
    vm.generate_download_url = lambda key, expires_in=None: ttls.append((key, expires_in)) or "https://example"
    db = DBManager()
    try:
        url = vm.reported_voice_url(db.cur, "thread_message", held_id)
        check("moderator link works from the snapshot (600 s)", url and ttls == [(held_key, 600)], ttls)
        check("no link for an unreported id", vm.reported_voice_url(db.cur, "thread_message", plain_id) is None)
    finally:
        db.close()
        vm.generate_download_url = original

    md.purge_once(10000)
    check("purge keeps it while the report is open", not queued(held_key) and evidence(rid) == held_key)
    close(rid, rid_shared)
    counts = md.purge_once(10000)
    check("closed: released and queued", queued(held_key) and evidence(rid) is None and counts["failed"] == 0, counts)
    check("closed but still used by a main-chat row: snapshot cleared, not queued",
          not queued(shared_key) and evidence(rid_shared) is None)
    check("release is idempotent", md.purge_once(10000)["failed"] == 0)


def test_hold_two_reports(client):
    print("two reports on one recording")
    w = new_world()
    set_flag("threads", "on", w.a)
    limiter.reset()
    t2 = make_thread(w.g, make_msg(w.a, w.g, "r2"), w.a)
    mid, key = new_tvoice(w.a, t2)
    r1, r2 = report(w.b, w.a, "thread_message", mid), report(w.c, w.a, "thread_message", mid)
    client.delete(f"/groups/{w.a}/{w.g}/threads/{t2}", headers=cookie(w.a))
    check("both reports hold the key", evidence(r1) == key and evidence(r2) == key and not queued(key))
    close(r1)
    md.purge_once(10000)
    check("one report still open: key stays held", not queued(key) and evidence(r1) is None and evidence(r2) == key)
    close(r2)
    md.purge_once(10000)
    check("last report closed: queued", queued(key) and evidence(r2) is None)


def test_hold_group_delete(client):
    print("group delete holds a reported thread recording")
    w = new_world()
    set_flag("threads", "on", w.a)
    limiter.reset()
    held_id, held_key = new_tvoice(w.a, w.t)
    plain_id, plain_key = new_tvoice(w.a, w.t)
    main_id, main_key = new_voice(w.a, w.b, w.g)
    rid = report(w.b, w.a, "thread_message", held_id)
    rmain = report(w.b, w.a, "message", main_id)
    r = client.delete(f"/groups/{w.a}/{w.g}", headers=cookie(w.a))
    check("group deleted", r.status_code == 204, r.text)
    check("reported thread voice held, unreported queued",
          not queued(held_key) and evidence(rid) == held_key and queued(plain_key))
    check("reported main-chat voice keeps its row and key",
          row_state("messages", main_id)[0] == main_key and not queued(main_key) and evidence(rmain) is None)
    close(rid)
    md.purge_once(10000)
    check("released after close", queued(held_key))
    close(rmain)
    sql("UPDATE messages SET deleted_at = NOW() - interval '400 days' WHERE _id = %s", (main_id,))
    md.purge_once(10000)
    check("main-chat row follows the normal retention after close", queued(main_key))

    g3 = make_group([w.a], creator=w.a)
    t3 = make_thread(g3, make_msg(w.a, g3), w.a)
    lid, lkey = new_tvoice(w.a, t3)
    lrid = report(w.b, w.a, "thread_message", lid)
    r = client.post(f"/groups/{w.a}/{g3}/leave", headers=cookie(w.a))
    check("last-member leave holds too", r.status_code == 204 and not queued(lkey) and evidence(lrid) == lkey, r.text)
    close(lrid)
    md.purge_once(10000)
    check("last-member leave: released after close", queued(lkey))


def test_hold_foreign_key_not_held(client):
    print("ownership rule is unchanged")
    w = new_world()
    set_flag("threads", "on", w.a)
    t2 = make_thread(w.g, make_msg(w.a, w.g, "r2"), w.a)
    foreign = vkey(w.b)  # another user's prefix on a row authored by a
    mid = str(uuid.uuid4())
    sql("INSERT INTO thread_messages (_id, thread_id, from_user, text, attachment_kind, attachment_key) "
        "VALUES (%s,%s,%s,'x','voice',%s)", (mid, t2, w.a, foreign))
    rid = report(w.b, w.a, "thread_message", mid)
    client.delete(f"/groups/{w.a}/{w.g}/threads/{t2}", headers=cookie(w.a))
    check("foreign-prefix key: neither held nor queued", evidence(rid) is None and not queued(foreign))
    a, b = w.a, w.b
    check("deletable_key: author prefix", vm.deletable_key(a, "voice", vkey(a)))
    check("deletable_key: foreign prefix refused", not vm.deletable_key(a, "voice", vkey(b)))
    check("deletable_key: authorless voice key by shape", vm.deletable_key(None, "voice", vkey(b)))
    check("deletable_key: authorless non-voice refused", not vm.deletable_key(None, "image", vkey(b)))
    check("deletable_key: authorless junk shape refused", not vm.deletable_key(None, "voice", "attachments/x/y.m4a"))


def test_hold_account_deletion(client):
    print("reporter / reported account deletion keeps the hold")
    w = new_world()
    set_flag("threads", "on", w.a)
    limiter.reset()
    # reporter deletes their account: the report on a live voice message survives
    mid, key = new_voice(w.a, w.b, w.g)
    reporter = make_user("voice")
    rid = report(reporter, w.a, "message", mid)
    other = report(reporter, w.a, "message", make_msg(w.a, w.g, "plain text"))
    r = client.delete(f"/user/{reporter}", headers=cookie(reporter))
    check("reporter account deleted", r.status_code == 204, r.text)
    kept = sql("SELECT reporter_id FROM content_reports WHERE _id=%s", (rid,))
    check("report on a voice message survives its reporter", kept == [(None,)], kept)
    check("report on plain text still cascades with its reporter",
          not sql("SELECT 1 FROM content_reports WHERE _id=%s", (other,)))
    md.purge_once(10000)
    sql("UPDATE messages SET deleted_at = NOW() - interval '400 days' WHERE _id = %s", (mid,))
    md.purge_once(10000)
    check("recording still held (report open) past retention", row_state("messages", mid)[0] == key and not queued(key))
    close(rid)
    md.purge_once(10000)
    check("released once the report closes", queued(key))

    # reported author deletes their account after the thread was already deleted
    t2 = make_thread(w.g, make_msg(w.b, w.g, "r2"), w.b)
    tid, tkey = new_tvoice(w.a, t2)
    trid = report(w.b, w.a, "thread_message", tid)
    client.delete(f"/groups/{w.b}/{w.g}/threads/{t2}", headers=cookie(w.b))
    check("snapshot taken", evidence(trid) == tkey)
    r = client.delete(f"/user/{w.a}", headers=cookie(w.a))
    check("author account deleted", r.status_code == 204, r.text)
    check("report survives the reported account, snapshot intact",
          sql("SELECT reported_user_id FROM content_reports WHERE _id=%s", (trid,)) == [(None,)] and evidence(trid) == tkey)
    check("still not queued", not queued(tkey))
    close(trid)
    md.purge_once(10000)
    check("released after close", queued(tkey))


# -- sweeper ------------------------------------------------------------------

class Lister:
    """Injected S3 lister: pages of ``{"Key", "LastModified"}``, records the calls."""

    def __init__(self, pages, error=None):
        self.pages, self.error, self.calls = pages, error, []

    def __call__(self, prefix, token, max_keys):
        self.calls.append((prefix, token, max_keys))
        if self.error:
            raise self.error
        i = int(token or 0)
        return self.pages[i][:max_keys], (str(i + 1) if i + 1 < len(self.pages) else None)


def obj(key, when=OLD):
    return {"Key": key, "LastModified": when}


def test_sweeper(client):
    print("unsent-upload sweeper")
    w = new_world()
    set_flag("threads", "on", w.a)
    limiter.reset()
    a = w.a
    orphans = [vkey(a) for _ in range(3)]
    young = vkey(a)
    in_msg = new_voice(a, w.b, w.g)[1]
    in_thread = new_tvoice(a, w.t)[1]
    held_id, held_key = new_tvoice(a, w.t)
    hrid = report(w.b, a, "thread_message", held_id)
    sql("UPDATE content_reports SET evidence_key = %s WHERE _id = %s", (held_key, hrid))
    sql("DELETE FROM thread_messages WHERE _id = %s", (held_id,))  # row gone, only the snapshot protects it
    image = own_key(a, "jpg")
    odd_shape = "attachments/not-a-user/" + uuid.uuid4().hex + ".m4a"
    KEYS.append(odd_shape)
    traversal = f"attachments/{a}/../{uuid.uuid4().hex}.m4a"
    KEYS.append(traversal)
    pages = [[obj(orphans[0]), obj(young, YOUNG), obj(in_msg), obj(in_thread), obj(held_key), obj(image)],
             [obj(odd_shape), obj(traversal), obj(orphans[1]), obj(orphans[2])]]

    # shipped config: enabled (2026-12-05, after IAM ListBucket was applied and probed), 24 h, small batch.
    # The disabled behaviour (never lists, never touches S3) is tested below with an explicit disabled config.
    cfg = vmc.get_voice_sweeper_config()
    check("shipped config: enabled, 24 h, small batch", (cfg.enabled, cfg.min_age_hours, cfg.batch_size, cfg.max_keys_per_run)
          == (True, 24, 50, 1000), cfg)
    lister = Lister(pages)
    original_list = vm._list_page
    vm._list_page = lambda *a_, **k: (_ for _ in ()).throw(AssertionError("S3 listed while disabled"))
    try:
        vm.reset_sweeper_for_tests()
        saved = vmc._sweeper_cached
        vmc._sweeper_cached = vmc.VoiceSweeperConfig(False, 24, 50, 1000)
        res = vm.sweep_unsent_uploads()
        check("disabled: does nothing", res["disabled"] == 1 and res["examined"] == 0 and res["enqueued"] == 0, res)
        res = vm.sweep_unsent_uploads(lister)
        check("disabled: injected lister not called either", not lister.calls and res["enqueued"] == 0, res)
        vmc._sweeper_cached = saved
    finally:
        vm._list_page = original_list

    set_sweeper(True, 24, 50, 1000)
    res = vm.sweep_unsent_uploads(lister, now=NOW)
    check("lists the attachments/ prefix, walks both pages", [c[0] for c in lister.calls] == ["attachments/"] * 2
          and lister.calls[1][1] == "1", lister.calls)
    check("queues exactly the aged, unreferenced, unreported m4a keys",
          all(queued(k) for k in orphans) and res["enqueued"] == 3 and res["orphans"] == 3, res)
    check("young upload kept", not queued(young))
    check("key of a message row kept", not queued(in_msg))
    check("key of a thread row kept", not queued(in_thread))
    check("key held by a report snapshot kept", not queued(held_key))
    check("non-m4a kept", not queued(image))
    check("foreign shape and traversal kept", not queued(odd_shape) and not queued(traversal))
    check("nothing deleted inline: outbox only", res["failed"] == 0 and row_state("messages", stored(in_msg)[0])[0] == in_msg)
    sql("DELETE FROM pending_s3_deletes WHERE key = ANY(%s)", (orphans,))
    res = vm.sweep_unsent_uploads(Lister(pages), now=NOW)
    check("second run over the same listing is clean", res["failed"] == 0, res)

    # a reported row is protected, an unreferenced object with a closed-report snapshot is not
    sql("DELETE FROM pending_s3_deletes WHERE key = ANY(%s)", (orphans,))
    close(hrid)
    sql("UPDATE content_reports SET evidence_key = NULL WHERE _id = %s", (hrid,))
    res = vm.sweep_unsent_uploads(Lister([[obj(held_key)]]), now=NOW)
    check("after the snapshot is released the backstop may take it", queued(held_key) and res["enqueued"] == 1, res)

    # bounded batch
    sql("DELETE FROM pending_s3_deletes WHERE key = ANY(%s)", (orphans,))
    set_sweeper(True, 24, 2, 1000)
    res = vm.sweep_unsent_uploads(Lister([[obj(k) for k in orphans]]), now=NOW)
    check("batch bound: at most batch_size queued", res["enqueued"] == 2 and sum(queued(k) for k in orphans) == 2, res)
    # examined budget
    set_sweeper(True, 24, 2, 3)
    lister = Lister([[obj(vkey(a)) for _ in range(3)], [obj(vkey(a))]])
    vm.sweep_unsent_uploads(lister, now=NOW)
    check("examine budget stops the walk and keeps the token", len(lister.calls) == 1)
    lister2 = Lister([[], [obj(vkey(a))]])
    vm.sweep_unsent_uploads(lister2, now=NOW)
    check("next run resumes from the continuation token", lister2.calls[0][1] == "1", lister2.calls)

    # failures are counted, never raised, nothing queued
    set_sweeper(True, 24, 50, 1000)
    denied = ClientError({"Error": {"Code": "AccessDenied"}}, "ListObjectsV2")
    res = vm.sweep_unsent_uploads(Lister([], error=denied), now=NOW)
    check("ListBucket denied: counted, nothing queued", res["list_denied"] == 1 and res["enqueued"] == 0, res)
    res = vm.sweep_unsent_uploads(Lister([], error=RuntimeError("boom")), now=NOW)
    check("lister error: counted", res["failed"] == 1 and res["enqueued"] == 0, res)
    vmc._sweeper_cached = None
    vm.reset_sweeper_for_tests()


def test_purge_runs_sweeper_and_budget(client):
    print("purge_once triggers the sweeper; max_keys_per_run is honoured")
    w = new_world()
    a = w.a
    # (a) purge_once calls the sweeper, which lists through the injected page lister
    orphan = vkey(a)
    lister = Lister([[obj(orphan)]])
    set_sweeper(True, 24, 50, 1000)
    original_list, original_bucket = vm._list_page, attachments.S3_BUCKET_NAME
    vm._list_page = lister
    attachments.S3_BUCKET_NAME = "test-bucket"
    try:
        counts = md.purge_once(10000)
        check("enabled: purge_once lists attachments/ and queues the orphan",
              len(lister.calls) == 1 and lister.calls[0][0] == "attachments/" and queued(orphan)
              and counts["failed"] == 0, (lister.calls, counts))
        calls = []
        original_sweep = vm.sweep_unsent_uploads
        vm.sweep_unsent_uploads = lambda *a_, **k: calls.append(1) or original_sweep(*a_, **k)
        try:
            md.purge_once(10000)
        finally:
            vm.sweep_unsent_uploads = original_sweep
        check("purge_once calls sweep_unsent_uploads once per run", len(calls) == 1, calls)
        set_sweeper(False, 24, 50, 1000)
        lister.calls.clear()
        md.purge_once(10000)
        check("disabled: purge_once never lists", not lister.calls, lister.calls)
    finally:
        vm._list_page, attachments.S3_BUCKET_NAME = original_list, original_bucket
        vm.reset_sweeper_for_tests()

    # (b) max_keys_per_run bounds the walk on its own (batch_size is not the limiter)
    set_sweeper(True, 24, 50, 3)
    pages = [[obj(vkey(a)) for _ in range(3)], [obj(vkey(a)) for _ in range(3)], [obj(vkey(a))]]
    lister = Lister(pages)
    res = vm.sweep_unsent_uploads(lister, now=NOW)
    check("budget 3: one page of at most 3 keys, then stop",
          len(lister.calls) == 1 and lister.calls[0][2] == 3 and res["examined"] == 3, (lister.calls, res))
    set_sweeper(True, 24, 50, 4)
    lister = Lister([[obj(vkey(a)) for _ in range(3)], [obj(vkey(a)) for _ in range(3)], [obj(vkey(a))]])
    res = vm.sweep_unsent_uploads(lister, now=NOW)
    check("budget 4: second page asks for the remaining 1 key",
          [c[2] for c in lister.calls] == [4, 1] and res["examined"] == 4, (lister.calls, res))
    vmc._sweeper_cached = None
    vm.reset_sweeper_for_tests()


def test_sweeper_config():
    print("sweeper config")
    cfg = vmc.get_voice_sweeper_config()
    check("startup check covers the sweeper", startup_checks.check_voice_messages_config in startup_checks.CHECKS)
    voice = {"min_duration_ms": 1000, "max_duration_ms": 300000, "duration_tolerance_ms": 1000,
             "playback_url_rate": "120/minute"}
    good = {"enabled": False, "min_age_hours": 24, "batch_size": 50, "max_keys_per_run": 1000}
    bad = {
        "missing section": None,
        "missing key": {k: v for k, v in good.items() if k != "batch_size"},
        "unknown key": {**good, "extra": 1},
        "enabled as string": {**good, "enabled": "false"},
        "enabled as number": {**good, "enabled": 0},
        "age as string": {**good, "min_age_hours": "24"},
        "age below the max recording plus retry window": {**good, "min_age_hours": 1},
        "zero batch": {**good, "batch_size": 0},
        "huge batch": {**good, "batch_size": 501},
        "budget below batch": {**good, "batch_size": 50, "max_keys_per_run": 10},
        "bool as int": {**good, "batch_size": True},
    }
    real_path = vmc.CONFIG_PATH
    try:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "chat.json"
            vmc.CONFIG_PATH = type(real_path)(path)
            path.write_text(json.dumps({"voice_messages": voice, "voice_sweeper": good}))
            try:
                vmc.validate_voice_messages_config()
                check("good config loads", vmc.get_voice_sweeper_config() == vmc.VoiceSweeperConfig(False, 24, 50, 1000))
            except ConfigSectionError as e:
                check("good config loads", False, e)
            for label, section in bad.items():
                body = {"voice_messages": voice}
                if section is not None:
                    body["voice_sweeper"] = section
                path.write_text(json.dumps(body))
                try:
                    vmc.validate_voice_messages_config()
                    check(f"bad config refused: {label}", False, "loaded")
                except ConfigSectionError:
                    check(f"bad config refused: {label}", True)
    finally:
        vmc.CONFIG_PATH = real_path
        vmc.validate_voice_messages_config()
    check("shipped file valid and sweeper enabled", vmc.get_voice_sweeper_config().enabled is True)


def main():
    require_scratch_db()
    limiter.reset()
    try:
        with TestClient(main_module.app) as client:
            test_sweeper_config()
            test_hold_thread_delete(client)
            test_hold_two_reports(client)
            test_hold_group_delete(client)
            test_hold_foreign_key_not_held(client)
            test_hold_account_deletion(client)
            test_sweeper(client)
            test_purge_runs_sweeper_and_budget(client)
    finally:
        vmc._sweeper_cached = None
        sql("DELETE FROM content_reports WHERE _id = ANY(%s::uuid[]) OR evidence_key = ANY(%s)", (RIDS, KEYS))
        finish(FLAG_NAMES)


if __name__ == "__main__":
    main()
