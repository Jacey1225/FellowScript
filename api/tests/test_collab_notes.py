"""Live group-note editing (task 20270101-collab-note-editing, step 3):
convergence, authorization, revocation, storage and legacy PUT, against the
real app on a real socket and the real Postgres.

Run:  cd api && ../.venv/bin/python tests/test_collab_notes.py
"""
import _pathfix  # noqa: F401,E402

import asyncio
import base64
import hashlib
import json
import os
import socket
import threading
import time
import uuid
from pathlib import Path

os.environ.setdefault("AWS_EC2_METADATA_DISABLED", "true")
os.environ.setdefault("AWS_ACCESS_KEY_ID", "dummy")
os.environ.setdefault("AWS_SECRET_ACCESS_KEY", "dummy")
os.environ.setdefault("AWS_DEFAULT_REGION", "us-east-1")
os.environ.setdefault("S3_BUCKET_NAME", "fellowscript-test-bucket-placeholder")
os.environ.setdefault("S3_REGION", "us-east-1")
os.environ.setdefault("GIF_PROVIDER", "giphy")
os.environ.setdefault("GIF_PROVIDER_API_KEY", "test-placeholder-key-not-a-real-secret")
os.environ["TESTFLIGHT_BUILDS"] = "170"

import _fake_timeline  # noqa: F401,E402

import httpx  # noqa: E402
import uvicorn  # noqa: E402
from pycrdt import Doc, Map, Text  # noqa: E402
from websockets.exceptions import ConnectionClosed, InvalidStatus  # noqa: E402
from websockets.sync.client import connect  # noqa: E402

import main as main_module  # noqa: E402
from db import DBManager  # noqa: E402
from _plan_common import grant_paid  # noqa: E402
from backend.interactions import collab_config as cfg  # noqa: E402
from backend.interactions import collab_doc as cdoc  # noqa: E402
from backend.interactions import flags  # noqa: E402
from backend.interactions import testflight  # noqa: E402
from backend.interactions.collab_notes import manager  # noqa: E402
from backend.interactions.collab_html import html_to_runs, runs_to_html  # noqa: E402

cfg.ACCESS_RECHECK_SECONDS = 0.5
cfg.SWEEP_SECONDS = 0.1
cfg.MATERIALIZE_IDLE_SECONDS = 0.3
cfg.MATERIALIZE_MAX_SECONDS = 1.0
cfg.PENDING_WORD_SETTLE_SECONDS = 1.0

PASSED, FAILED = [], []


def check(label, cond, detail=""):
    (PASSED if cond else FAILED).append(label)
    print(f"  OK   {label}" if cond else f"  FAIL {label}  -- {detail}")


def query(sql, params=()):
    db = DBManager()
    try:
        db.cur.execute(sql, params)
        rows = db.cur.fetchall() if db.cur.description else []
        db.conn.commit()
        return rows
    finally:
        db.close()


def set_flag(name, state):
    flags.set_flag(name, state, actor="test")


class Server:
    def __init__(self):
        s = socket.socket()
        s.bind(("127.0.0.1", 0))
        self.port = s.getsockname()[1]
        s.close()
        self.server = uvicorn.Server(uvicorn.Config(main_module.app, port=self.port, log_level="warning"))
        self.loop = asyncio.new_event_loop()
        self.thread = threading.Thread(
            target=self.loop.run_until_complete, args=(self.server.serve(),), daemon=True)
        self.thread.start()
        for _ in range(300):
            if self.server.started:
                return
            time.sleep(0.05)
        raise RuntimeError("server did not start")

    def run(self, fn):
        """Call ``fn`` on the server's event loop."""
        async def call():
            return fn()
        return asyncio.run_coroutine_threadsafe(call(), self.loop).result(timeout=20)

    def stop(self):
        self.server.should_exit = True
        self.thread.join(timeout=15)


SERVER: Server = None


def http(method, path, user=None, **kw):
    headers = kw.pop("headers", {})
    if user:
        headers["cookie"] = f"session={user['token']}"
    return httpx.request(method, f"http://127.0.0.1:{SERVER.port}{path}", headers=headers, timeout=20, **kw)


def make_testflight(user):
    """Mark this session verified directly (the proof itself is covered in
    test_collab_testflight.py)."""
    testflight.store(hashlib.sha256(user["token"].encode()).hexdigest(), "170")


def signup(testflight_session=True):
    name = f"collab_{uuid.uuid4().hex[:8]}"
    ip = f"203.0.113.{uuid.uuid4().int % 250 + 1}"
    r = http("POST", "/signup", json={"username": name, "email": f"{name}@example.com",
                                      "plain_pass": "TestPass123!", "terms_accepted": True},
             headers={"cf-connecting-ip": ip})
    assert r.status_code == 201, r.text
    user = {"id": r.json()["user_id"], "token": r.cookies.get("session"), "name": name}
    if testflight_session:
        make_testflight(user)
    return user


def make_group(owner, members):
    gid = str(uuid.uuid4())
    query("INSERT INTO groups (_id, title, users) VALUES (%s, 'Collab', %s)",
          (gid, [owner["id"]] + [m["id"] for m in members]))
    return gid


def make_note(owner, group_id, text="<b>Hello</b> world", public=False, title="Study"):
    r = http("POST", f"/notes/{owner['id']}", owner, json={
        "title": title, "text": text, "public": public, "group_id": group_id,
        "verses": [["John", "3", "16"]]})
    assert r.status_code == 201, r.text
    return r.json()["id"]


def stored(owner, note_id):
    return http("GET", f"/notes/{owner['id']}/note/{note_id}", owner).json()


class Client:
    def __init__(self, user, note_id, *, origin=None, client_id=None, doc=None, epoch=None, hello=True):
        self.user = user
        self.client_id = client_id if client_id is not None else cdoc.new_client_id()
        self.doc = doc if doc is not None else Doc(client_id=self.client_id)
        self.seq = 0
        self.frames = []
        self.close_code = None
        self.welcome = None
        headers = {"cookie": f"session={user['token']}"}
        if origin:
            headers["origin"] = origin
        self.ws = connect(f"ws://127.0.0.1:{SERVER.port}/notes/ws/{user['id']}/{note_id}",
                          additional_headers=headers, max_size=8 * 1024 * 1024)
        if hello:
            self.send({"t": "hello", "v": 1, "client_id": self.client_id, "epoch": epoch,
                       "sv": base64.b64encode(self.doc.get_state()).decode() if doc is not None else ""})
            self.welcome = self.wait("welcome")
            if self.welcome:
                self.doc.apply_update(base64.b64decode(self.welcome["u"]))

    @property
    def body(self):
        return self.doc.get("body", type=Text)

    def text(self):
        return str(self.body)

    def send(self, message):
        try:
            self.ws.send(json.dumps(message))
        except ConnectionClosed as e:
            self.close_code = e.rcvd.code if e.rcvd else None

    def recv(self, timeout):
        try:
            message = json.loads(self.ws.recv(timeout=timeout))
        except TimeoutError:
            return None
        except ConnectionClosed as e:
            self.close_code = e.rcvd.code if e.rcvd else None
            return None
        if message["t"] == "update":
            self.doc.apply_update(base64.b64decode(message["u"]))
        return message

    def wait(self, kind, timeout=5.0):
        for i, frame in enumerate(self.frames):
            if frame["t"] == kind:
                return self.frames.pop(i)
        end = time.monotonic() + timeout
        while time.monotonic() < end and self.close_code is None:
            message = self.recv(max(0.01, end - time.monotonic()))
            if message is None:
                continue
            if message["t"] == kind:
                return message
            self.frames.append(message)
        return None

    def pump(self, seconds=0.5):
        end = time.monotonic() + seconds
        while time.monotonic() < end and self.close_code is None:
            message = self.recv(max(0.01, end - time.monotonic()))
            if message:
                self.frames.append(message)

    def closed_with(self, timeout=5.0):
        end = time.monotonic() + timeout
        while time.monotonic() < end and self.close_code is None:
            self.recv(0.2)
        return self.close_code

    def push(self, change, **override):
        """Make a local change and send it; returns the ack or reject."""
        before = self.doc.get_state()
        change(self.doc)
        self.seq += 1
        message = {"t": "update", "seq": self.seq,
                   "u": base64.b64encode(self.doc.get_update(before)).decode(),
                   "clock": cdoc.state_vector(self.doc).get(self.client_id, 0)}
        message.update(override)
        self.send(message)
        end = time.monotonic() + 5
        while time.monotonic() < end and self.close_code is None:
            for i, f in enumerate(self.frames):
                if f["t"] in ("ack", "reject") and f["seq"] == self.seq:
                    return self.frames.pop(i)
            reply = self.recv(0.2)
            if reply:
                self.frames.append(reply)
        return None

    def type(self, index, value, attrs=None):
        return self.push(lambda d: cdoc.insert(cdoc.body_of(d), index, value, attrs or {}))

    def close(self):
        self.ws.close()


def code_of(user, note_id, **kw):
    try:
        c = Client(user, note_id, **kw)
    except InvalidStatus as e:
        return f"http{e.response.status_code}"
    return c.closed_with(2) if c.welcome is None else "open"


def kind(reply):
    return reply and (reply["t"] if reply["t"] == "ack" else reply["code"])


def test_html_fixtures():
    print("\n=== HTML <-> runs fixtures ===")
    cases = json.loads((Path(__file__).parent / "data" / "collab_html_fixtures.json").read_text())["cases"]
    for case in cases:
        runs = [(t, a) for t, a in case["runs"]]
        got = html_to_runs(case["html"])
        check(f"read: {case['name']}", got == runs, got)
        out = runs_to_html(runs)
        check(f"write: {case['name']}", out == case["canonical"], out)
        check(f"round trip: {case['name']}", html_to_runs(out) == runs, html_to_runs(out))
        doc = cdoc.new_doc()
        cdoc.seed(doc, case["html"], "t", [])
        check(f"crdt round trip: {case['name']}", cdoc.body_runs(doc) == runs, cdoc.body_runs(doc))


def test_flag_off(owner, member, gid):
    print("\n=== flag off ===")
    note = make_note(owner, gid, public=True)
    check("socket closes 4404", code_of(owner, note) == 4404)
    r = http("PUT", f"/notes/{member['id']}?note_id={note}", member,
             json={"title": "S", "text": "by member", "public": False, "group_id": gid, "verses": []})
    check("legacy PUT unchanged (member, may flip public)",
          r.status_code == 200 and stored(owner, note)["public"] is False, r.text)
    check("no CRDT state", not query("SELECT 1 FROM note_crdt WHERE _id = %s", (note,)))


def test_access(owner, member, viewer_only, outsider, gid):
    print("\n=== access ===")
    note = make_note(owner, gid)
    personal = make_note(owner, "")
    check("outsider 4404", code_of(outsider, note) == 4404)
    check("missing note 4404", code_of(owner, str(uuid.uuid4())) == 4404)
    check("bad note id 4404", code_of(owner, "nope") == 4404)
    check("personal note 4404", code_of(owner, personal) == 4404)
    check("foreign origin refused", code_of(owner, note, origin="https://evil.example") == "http403")
    check("allowed origin", code_of(owner, note, origin="https://fellowscript.com") == "open")
    check("no session refused", code_of({"id": owner["id"], "token": "bogus"}, note) == "http403")
    check("another user's id refused", code_of({"id": owner["id"], "token": member["token"]}, note) == "http403")
    silent = Client(owner, note, hello=False)
    cfg.HELLO_TIMEOUT_SECONDS = 0.5
    late = Client(owner, note, hello=False)
    check("no hello -> 4408", late.closed_with(3) == 4408, late.close_code)
    cfg.HELLO_TIMEOUT_SECONDS = 10.0
    silent.close()


def test_convergence(owner, member, viewer, gid):
    print("\n=== live sync, convergence, view-only ===")
    note = make_note(owner, gid, "<b>Hello</b> world")
    a = Client(owner, note)
    v = Client(viewer, note)
    check("seeded from HTML", a.text() == "Hello world" and a.body.diff()[0] == ("Hello", {"b": True}),
          a.body.diff())
    check("welcome modes", a.welcome["mode"] == "edit" and a.welcome["owner"] and v.welcome["mode"] == "view",
          (a.welcome, v.welcome))
    check("presence counts other users", (a.wait("presence") or {}).get("others") in (0, 1))
    check("owner edit acked", kind(a.type(11, " 😀")) == "ack")
    v.pump(0.5)
    check("viewer receives it", v.text() == "Hello world 😀", v.text())
    check("viewer write refused", kind(v.type(0, "x")) == "view_only")
    a.pump(0.3)
    check("viewer write not applied", a.text() == "Hello world 😀", a.text())
    v.close()  # a refused client discards its document
    v = Client(viewer, note)

    b = Client(member, note)
    check("member view-only before toggle", b.welcome["mode"] == "view")
    b.send({"t": "set_public", "public": True})
    check("non-owner cannot toggle", (b.wait("mode") or {}).get("public") is False)
    a.send({"t": "set_public", "public": True})
    mode = b.wait("mode")
    check("owner toggle upgrades member", mode and mode["mode"] == "edit" and mode["public"], mode)
    a2 = Client(owner, note)  # same user, second device

    # Concurrent: each edits before seeing the others.
    r1 = a.type(0, "A😀 ", {"i": True})
    r2 = b.type(0, "B👨‍👩‍👧 ", {"u": True})
    r3 = a2.type(len(a2.text()), " two")
    check("concurrent edits acked", [kind(r) for r in (r1, r2, r3)] == ["ack"] * 3, (r1, r2, r3))
    for c in (a, a2, b, v):
        c.pump(0.5)
    docs = [c.body.diff() for c in (a, a2, b, v)]
    check("all clients converge, formatting included", all(d == docs[0] for d in docs), docs)
    check("nobody's text lost", all(s in a.text() for s in ("A😀 ", "B👨‍👩‍👧 ", " two", "Hello world 😀")), a.text())
    check("title syncs", kind(b.push(lambda d: cdoc.insert(cdoc.title_of(d), 0, "Our "))) == "ack")
    check("verses sync", kind(b.push(lambda d: cdoc.verses_of(d).__setitem__("Romans|8|28", 1))) == "ack")
    time.sleep(1.0)
    saved = stored(owner, note)
    check("materialized HTML matches the document",
          saved["text"] == runs_to_html(cdoc.body_runs(a.doc)) or saved["text"] == cdoc.render(cdoc.body_runs(b.doc)),
          saved["text"])
    check("materialized title and verses",
          saved["title"] == "Our Study" and saved["verses"] == [["John", "3", "16"], ["Romans", "8", "28"]],
          saved)
    rows = query("SELECT count(*) FROM note_crdt_editors WHERE note_id = %s", (note,))
    check("one activity claim per editor", rows[0][0] == 2, rows)

    print("\n=== refused updates ===")
    opened = []

    def reconnect():
        # A refused client discards its document and connects afresh.
        while opened:
            opened.pop().close()
        time.sleep(0.1)
        opened.append(Client(member, note))
        return opened[0]
    c = reconnect()
    reply = c.push(lambda d: cdoc.insert(cdoc.body_of(d), 0, "q"), clock=10 ** 6)
    check("missing dependency -> gap", kind(reply) == "gap", reply)
    c = reconnect()
    check("unknown root -> invalid", kind(c.push(lambda d: d.get("junk", type=Text).insert(0, "x"))) == "invalid")
    c = reconnect()
    check("unknown attribute -> invalid",
          kind(c.push(lambda d: cdoc.body_of(d).insert(0, "x", {"href": "javascript:1"}))) == "invalid")
    c = reconnect()
    check("embed -> invalid", kind(c.push(lambda d: cdoc.body_of(d).insert_embed(0, {"image": "x"}))) == "invalid")
    c = reconnect()
    check("bad verse -> invalid", kind(c.push(lambda d: cdoc.verses_of(d).__setitem__("Nope|1|1", 0))) == "invalid")
    c = reconnect()
    check("garbage bytes -> invalid", kind(c.push(lambda d: None, u="////", clock=0)) == "invalid")
    c = reconnect()
    check("oversize -> too_large", kind(c.type(0, "z" * (cfg.MAX_UPDATE_BYTES + 10))) == "too_large")
    c = reconnect()
    check("pasted explicit text -> content", kind(c.type(0, "some porn rape here ")) == "content")
    c = reconnect()
    check("over the free cap -> cap", kind(c.type(0, "y " * 16000)) == "cap")
    check("server still serves a clean doc", reconnect().text() == a.text())
    thief = Client(viewer, note, client_id=a.client_id)
    check("another user's client id -> 4409", thief.closed_with(3) == 4409, thief.close_code)
    reconnect().close()
    stale = Client(member, note, epoch="0" * 32, doc=Doc(client_id=5), client_id=5)
    check("unknown epoch -> reset", stale.welcome["reset"] is True)

    print("\n=== word being typed ===")
    end = len(a.text())
    replies = [a.type(end + i, ch) for i, ch in enumerate(" grape")]
    check("'grape' typed char by char is never refused", [kind(r) for r in replies] == ["ack"] * 6, replies)
    end = len(a.text())
    replies = [a.type(end + i, ch) for i, ch in enumerate(" rape ")]
    check("explicit word typed char by char is acked", [kind(r) for r in replies] == ["ack"] * 6, replies)
    notice = a.wait("notice")
    b.pump(0.5)
    check("then masked for everyone, author told", notice and " **** " in b.text() and " rape" not in b.text(),
          (notice, b.text()))
    end = len(a.text())
    for i, ch in enumerate(" rape"):
        a.type(end + i, ch)
    check("unterminated word masked after idle", a.wait("notice", 4) is not None)
    time.sleep(0.8)
    check("masked in the stored copy", " rape" not in stored(owner, note)["text"], stored(owner, note)["text"])
    for c in (a, a2, b, v):
        c.close()


def test_revocation(owner, member, viewer, gid):
    print("\n=== revocation on open sockets ===")
    note = make_note(owner, gid, public=True)
    a, b = Client(owner, note), Client(member, note)
    a.send({"t": "set_public", "public": False})
    mode = b.wait("mode")
    check("toggle off downgrades", mode and mode["mode"] == "view", mode)
    check("then writes are refused", kind(b.type(0, "x")) == "view_only")

    query("UPDATE groups SET users = array_remove(users, %s) WHERE _id = %s", (member["id"], gid))
    a.type(0, "secret ")
    b.pump(0.3)
    check("removed member gets no further updates", "secret" not in b.text(), b.text())
    check("removed member closed 4404", b.closed_with(3) == 4404, b.close_code)
    query("UPDATE groups SET users = array_append(users, %s) WHERE _id = %s", (member["id"], gid))

    v = Client(viewer, note)
    http("POST", "/logout", viewer)
    check("logout closes 4401 while idle", v.closed_with(3) == 4401, v.close_code)
    r = http("POST", "/login", json={"username": viewer["name"], "plain_pass": "TestPass123!"},
             headers={"cf-connecting-ip": "203.0.113.9"})
    viewer["token"] = r.cookies.get("session")

    b = Client(member, note)
    r = http("POST", f"/groups/{member['id']}/{gid}/leave", member)
    if r.status_code == 404:
        query("UPDATE groups SET users = array_remove(users, %s) WHERE _id = %s", (member["id"], gid))
    check("leaving closes 4404", b.closed_with(3) == 4404, (r.status_code, b.close_code))
    query("UPDATE groups SET users = array_append(users, %s) WHERE _id = %s", (member["id"], gid))

    temp = signup()
    query("UPDATE groups SET users = array_append(users, %s) WHERE _id = %s", (temp["id"], gid))
    t = Client(temp, note)
    r = http("DELETE", f"/user/{temp['id']}", temp)
    check("account deletion closes 4401", r.status_code == 204 and t.closed_with(3) == 4401,
          (r.status_code, t.close_code))

    b = Client(member, note)
    set_flag("live_notes", "off")
    check("flag off closes 4404", b.closed_with(3) == 4404, b.close_code)
    a.closed_with(3)
    set_flag("live_notes", "on")

    a, b = Client(owner, note), Client(member, note)
    r = http("DELETE", f"/notes/{owner['id']}?note_id={note}", owner)
    check("note delete closes 4404", a.closed_with(3) == 4404 and b.closed_with(3) == 4404,
          (r.text, a.close_code, b.close_code))
    check("state cascades away", not query("SELECT 1 FROM note_crdt WHERE _id = %s", (note,)))


def test_legacy_put(owner, member, gid):
    print("\n=== legacy PUT on a live note ===")
    note = make_note(owner, gid, "<b>Keep</b> this line", public=True)
    a, b = Client(owner, note), Client(member, note)
    b.type(len(b.text()), " and mine")
    put = {"title": "Study", "text": "overwrite", "public": True, "group_id": gid, "verses": []}
    for who in (owner, member):
        r = http("PUT", f"/notes/{who['id']}?note_id={note}", who, json=put)
        check(f"group-editable rejects ({'owner' if who is owner else 'member'})",
              r.status_code == 422 and "Update FellowScript" in r.json()["detail"], r.text)
    time.sleep(0.6)
    check("collaborator text intact", "and mine" in stored(owner, note)["text"])

    a.send({"t": "set_public", "public": False})
    b.wait("mode")
    r = http("PUT", f"/notes/{owner['id']}?note_id={note}", owner,
             json={**put, "title": "New title", "public": False,
                   "text": "<b>Keep</b> that line and mine", "verses": [["Romans", "8", "28"]]})
    b.pump(0.5)
    check("owner-only PUT applies as a diff", r.status_code == 200 and b.text() == "Keep that line and mine",
          (r.text, b.text()))
    check("formatting kept and title/verses synced",
          b.body.diff()[0] == ("Keep", {"b": True}) and str(b.doc.get("title", type=Text)) == "New title"
          and list(b.doc.get("verses", type=Map)) == ["Romans|8|28"], b.body.diff())
    saved = stored(owner, note)
    check("stored copy updated at once", saved["text"] == "<b>Keep</b> that line and mine"
          and saved["verses"] == [["Romans", "8", "28"]], saved)

    r = http("PUT", f"/notes/{owner['id']}?note_id={note}", owner,
             json={**put, "public": False, "group_id": "", "text": "now personal"})
    check("moving out of the group closes and drops state",
          r.status_code == 200 and b.closed_with(3) == 4404
          and not query("SELECT 1 FROM note_crdt WHERE _id = %s", (note,))
          and stored(owner, note)["text"] == "now personal", (r.text, b.close_code))
    check("text saved with the move to personal is not sent to the group",
          "now personal" not in b.text(), b.text())

    note = make_note(owner, gid, "start", public=True)
    a = Client(owner, note)
    epoch = a.welcome["epoch"]
    a.close()
    set_flag("live_notes", "off")
    r = http("PUT", f"/notes/{owner['id']}?note_id={note}", owner, json={**put, "text": "flag off save"})
    set_flag("live_notes", "on")
    a = Client(owner, note)
    check("flag-off save wins and keeps the live state (same epoch)",
          r.status_code == 200 and a.text() == "flag off save" and a.welcome["epoch"] == epoch, (r.text, a.text()))
    a.close()


def test_storage(owner, member, gid):
    print("\n=== encryption, compaction, restart ===")
    set_flag("content_encryption_write", "on")
    cfg.COMPACT_UPDATES = 5
    note = make_note(owner, gid, "sealed-marker", public=True)
    a = Client(owner, note)
    for i in range(8):
        check(f"edit {i} acked", kind(a.type(0, f"{i} ")) == "ack")
    count = query("SELECT count(*) FROM note_crdt_updates WHERE note_id = %s", (note,))[0][0]
    check("compacted", count < 5, count)
    blobs = [r[0] for r in query("SELECT snapshot FROM note_crdt WHERE _id = %s", (note,))]
    blobs += [r[0] for r in query("SELECT payload FROM note_crdt_updates WHERE note_id = %s", (note,))]
    check("CRDT rows are ciphertext", blobs and all(x.startswith("enc:v1:") for x in blobs))
    check("stored copy is ciphertext",
          query("SELECT text FROM notes WHERE _id = %s", (note,))[0][0].startswith("enc:v1:"))
    expected, doc, client_id, epoch = a.text(), a.doc, a.client_id, a.welcome["epoch"]

    # Restart: shutdown flushes, then every room is rebuilt from storage.
    # (The app's scheduler cannot be started twice in one process, so the
    # restart is the live-note manager's own shutdown on the server loop.)
    cfg.MATERIALIZE_IDLE_SECONDS = cfg.MATERIALIZE_MAX_SECONDS = 60
    a.type(0, "last ")
    expected = a.text()
    check("copy is behind until flushed", stored(owner, note)["text"] != expected)
    SERVER.run(manager.shutdown)
    check("stored copy flushed on shutdown", stored(owner, note)["text"] == expected, stored(owner, note))
    a.close()
    a = Client(owner, note, doc=doc, client_id=client_id, epoch=epoch)
    check("reconnect: same epoch, nothing lost", a.welcome["epoch"] == epoch and not a.welcome["reset"]
          and a.text() == expected, (a.welcome, a.text()))
    check("resend after restart is acked", kind(a.push(lambda d: None)) == "ack")

    # A crash (no flush) is repaired at boot from the committed updates.
    a.type(0, "crash ")
    expected = a.text()
    SERVER.run(manager.rooms.clear)
    SERVER.run(manager.materialize_dirty)
    check("boot recovery rewrites the copy", stored(owner, note)["text"] == expected, stored(owner, note))
    a.close()
    cfg.MATERIALIZE_IDLE_SECONDS, cfg.MATERIALIZE_MAX_SECONDS = 0.3, 1.0
    set_flag("content_encryption_write", "off")


def test_rate(owner, gid):
    print("\n=== rate and connection limits ===")
    note = make_note(owner, gid)
    clients = [Client(owner, note) for _ in range(5)]
    check("sixth socket -> 4429", code_of(owner, note) == 4429)
    a = clients[0]
    for i in range(80):
        a.send({"t": "update", "seq": i, "u": "AAA=", "clock": 0})
    a.pump(2)
    check("burst -> reject/rate", any(f.get("code") == "rate" for f in a.frames))
    for c in clients:
        c.close()


def _varuint(n):
    out = bytearray()
    while n > 0x7F:
        out.append(0x80 | (n & 0x7F))
        n >>= 7
    out.append(n)
    return bytes(out)


def _string(b):
    return _varuint(len(b)) + b


def test_hostile(owner, member, gid):
    print("\n=== hostile updates ===")
    note = make_note(owner, gid, "Hello", public=True)
    # 40 KB of nested arrays as a verse value: pycrdt segfaults on this.
    nested = (bytes([1, 1, 7, 0, 0x28, 1]) + _string(b"verses") + _string(b"k")
              + bytes([1]) + bytes([117, 1]) * 20000 + bytes([126, 0]))
    cases = {
        "deeply nested value": nested,
        "nested shared type": bytes([1, 1, 7, 0, 7, 1]) + _string(b"body") + bytes([1, 0]),
        "huge count": _varuint(2 ** 50),
        "trailing bytes": bytes([0, 0, 0]),
    }
    for name, raw in cases.items():
        c = Client(member, note)
        reply = c.push(lambda d: None, u=base64.b64encode(raw).decode(), clock=0)
        check(f"{name} -> invalid, server alive", kind(reply) == "invalid", reply)
        c.close()
    # A delete of text that does not exist yet must not be held for later.
    c = Client(member, note)
    ahead = bytes([0, 1]) + _varuint(12345) + bytes([1, 0, 5])
    reply = c.push(lambda d: None, u=base64.b64encode(ahead).decode(), clock=0)
    check("delete ahead of the document -> gap", kind(reply) == "gap", reply)
    c.close()
    c = Client(member, note)
    check("formatting, emoji, map and delete still accepted",
          [kind(c.type(0, "a\U0001F600", {"b": True, "c": "#aabbccdd"})),
           kind(c.push(lambda d: cdoc.body_of(d).__delitem__(slice(0, 1)))),
           kind(c.push(lambda d: cdoc.verses_of(d).__setitem__("Romans|8|28", 2))),
           kind(c.push(lambda d: cdoc.verses_of(d).__setitem__("Romans|8|28", 3)))] == ["ack"] * 4)
    check("non-ASCII verse digits -> invalid",
          kind(c.push(lambda d: cdoc.verses_of(d).__setitem__("John|\u0663|16", 1))) == "invalid")
    c.close()
    gone = Client(member, note, hello=False)
    query("UPDATE groups SET users = %s WHERE _id = %s", ([owner["id"]], gid))
    gone.send({"t": "hello", "v": 1, "client_id": gone.client_id, "epoch": None, "sv": ""})
    check("removed before hello: no document, 4404",
          gone.wait("welcome", 2) is None and gone.closed_with(3) == 4404, gone.close_code)
    query("UPDATE groups SET users = %s WHERE _id = %s", ([owner["id"], member["id"]], gid))


def main():
    global SERVER
    test_html_fixtures()
    SERVER = Server()
    try:
        set_flag("live_notes", "off")
        owner, member, viewer, outsider = signup(), signup(), signup(), signup()
        grant_paid(owner["id"])  # unlimited weekly notes; editors stay free
        gid = make_group(owner, [member, viewer])
        test_flag_off(owner, member, gid)
        set_flag("live_notes", "on")
        test_access(owner, member, viewer, outsider, gid)
        test_convergence(owner, member, viewer, gid)
        test_revocation(owner, member, viewer, gid)
        test_legacy_put(owner, member, gid)
        test_storage(owner, member, gid)
        test_hostile(owner, member, gid)
        test_rate(owner, gid)
    finally:
        set_flag("live_notes", "off")
        set_flag("content_encryption_write", "off")
        SERVER.stop()
    print(f"\n{len(PASSED)} passed, {len(FAILED)} failed")
    raise SystemExit(1 if FAILED else 0)


if __name__ == "__main__":
    main()
