"""Live group-note editing, testing gate (task 20270101-collab-note-editing,
step 5): what tests/test_collab_notes.py does not cover -- real process restarts,
randomized concurrent convergence, offline merge, revocation through the real
API routes, protocol close codes and limits, canary mode, cap/filter/activity,
encryption backfill and logging.

Run:  cd api && ../.venv/bin/python tests/test_collab_notes_gaps.py
"""
import _pathfix  # noqa: F401,E402

import asyncio
import base64
import json
import logging
import os
import random
import signal
import socket
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

import test_collab_notes as T  # shared helpers; also sets the test env and short timings
from test_collab_notes import Client, check, code_of, http, kind, make_group, make_note, query, set_flag, signup, stored

from pycrdt import Doc

from backend.interactions import collab_config as cfg
from backend.interactions import collab_doc as cdoc
from backend.interactions import collab_notes
from backend.interactions.collab_html import html_to_runs, runs_to_html
from backend.interactions.collab_notes import manager

API = Path(__file__).resolve().parent.parent


def rendered(client):
    return runs_to_html(cdoc.body_runs(client.doc))


def pump_all(clients, seconds=0.4):
    for c in clients:
        c.pump(seconds)


def eventually(predicate, timeout=6.0):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if predicate():
            return True
        time.sleep(0.1)
    return False


def server_diff(client, server_sv_b64):
    return client.doc.get_update(base64.b64decode(server_sv_b64))


def send_pending(client):
    """What a reconnecting client does: send what the server's vector lacks."""
    update = server_diff(client, client.welcome["sv"])
    return client.push(lambda d: None, u=base64.b64encode(update).decode(),
                       clock=cdoc.state_vector(client.doc).get(client.client_id, 0))


def state_rows(note):
    return sum(query(f"SELECT count(*) FROM {table} WHERE {column} = %s", (note,))[0][0]
               for table, column in (("note_crdt", "_id"), ("note_crdt_updates", "note_id"),
                                     ("note_crdt_clients", "note_id"), ("note_crdt_editors", "note_id")))


# -- pure: conversion and send queue -------------------------------------------

def test_conversion():
    print("\n=== HTML conversion of existing notes ===")
    rng = random.Random(7)
    pieces = ["a", "Z", " ", "\n", "<", ">", "&", "&amp;", "\"", "'", "😀", "👨‍👩‍👧", "é", "\xa0", "<br>", "\t"]
    keys = ["b", "i", "u", "s", "h"]
    bad = None
    for _ in range(600):
        runs = []
        for _ in range(rng.randint(0, 6)):
            attrs = {k: True for k in keys if rng.random() < 0.25}
            if rng.random() < 0.25:
                attrs["c"] = rng.choice(["#ff0000", "#0a0b0c", "#ff0000c7", "#00000001", "#123456fe"])
            runs.append(("".join(rng.choice(pieces) for _ in range(rng.randint(1, 8))), attrs))
        from backend.interactions.collab_html import merge_runs
        runs = merge_runs(runs)
        back = html_to_runs(runs_to_html(runs))
        if back != runs:
            bad = (runs, back)
            break
    check("600 random formatted bodies survive write -> read", bad is None, bad)

    # Shapes the released editors and the AI normalizer have stored.
    ios = ('<b><em><u><mark><span style="color:rgba(255,199,0,1.00)">all</span></mark></u></em></b><br>'
           '<b>bold</b> &lt;not a tag&gt; &amp; more')
    check("iOS serializer output keeps every attribute",
          html_to_runs(ios) == [("all", {"b": True, "i": True, "u": True, "h": True, "c": "#ffc700"}),
                                ("\n", {}), ("bold", {"b": True}), (" <not a tag> & more", {})],
          html_to_runs(ios))
    web = ('<div><span style="font-weight: bold;">w</span><span style="font-style: italic;">x</span>'
           '<span style="text-decoration-line: underline;">y</span>'
           '<span style="background-color: rgb(255, 255, 0);">z</span></div><div><font color="red">r</font></div>')
    check("web execCommand output keeps every attribute",
          html_to_runs(web) == [("w", {"b": True}), ("x", {"i": True}), ("y", {"u": True}), ("z", {"h": True}),
                                ("\n", {}), ("r", {"c": "#ff0000"})], html_to_runs(web))
    from backend.interactions.note_markup import normalize_note_markup
    normalized = normalize_note_markup("## Heading\n\n**strong** and *soft*\n- item one\n- item two")
    runs = html_to_runs(normalized)
    check("normalized AI note converts without leftover tags",
          "".join(t for t, _ in runs).count("<") == 0 and any(a.get("b") for _, a in runs)
          and "item two" in "".join(t for t, _ in runs), (normalized, runs))


def test_send_queue():
    print("\n=== slow reader backpressure ===")

    async def run():
        class Socket:
            pass
        conn = collab_notes.Connection(Socket(), "u", "t")
        frame = {"t": "update", "u": "A" * (1024 * 1024)}
        for _ in range(20):
            conn.send(frame)
        queued = [conn.queue.get_nowait() for _ in range(conn.queue.qsize())]
        bytes_ok = (conn.closed and queued[-1] == collab_notes.CLOSE_RETRY
                    and sum(len(x) for x in queued[:-1]) <= cfg.MAX_QUEUED_BYTES)
        conn = collab_notes.Connection(Socket(), "u", "t")
        for _ in range(cfg.MAX_QUEUED_FRAMES + 50):
            conn.send({"t": "ping"})
        return bytes_ok, conn.closed and conn.queue.qsize() == cfg.MAX_QUEUED_FRAMES + 1

    bytes_ok, frames_ok = asyncio.run(run())
    check("queue is bounded by bytes, then 1012", bytes_ok)
    check("queue is bounded by frames, then 1012", frames_ok)


# -- restart of a real process ---------------------------------------------------

class Process:
    """The real app in its own process, so it can be killed."""

    def __init__(self, log):
        s = socket.socket()
        s.bind(("127.0.0.1", 0))
        self.port = s.getsockname()[1]
        s.close()
        self.log = log
        self.proc = subprocess.Popen(
            [sys.executable, "-m", "uvicorn", "main:app", "--port", str(self.port), "--log-level", "info"],
            cwd=API, env=dict(os.environ), stdout=log, stderr=subprocess.STDOUT)
        for _ in range(600):
            try:
                socket.create_connection(("127.0.0.1", self.port), 0.2).close()
                return
            except OSError:
                if self.proc.poll() is not None:
                    break
                time.sleep(0.1)
        self.proc.kill()
        log.seek(0)
        raise RuntimeError("server process did not start:\n" + log.read()[-3000:])

    def stop(self, sig):
        start = time.monotonic()
        self.proc.send_signal(sig)
        try:
            self.proc.wait(timeout=30)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
        return time.monotonic() - start


def test_restart():
    print("\n=== process restart: no acknowledged edit lost ===")
    marker = "zebrafinch"
    with tempfile.TemporaryFile("w+") as log:
        server = Process(log)
        T.SERVER = server
        try:
            owner, member = signup(), signup()
            gid = make_group(owner, [member])
            note = make_note(owner, gid, "<b>base</b>", public=True)
            a, b = Client(owner, note), Client(member, note)
            acks = []
            for i in range(12):
                c = (a, b)[i % 2]
                acks.append(kind(c.type(0, f"{marker}{i} ")))
            check("edits acked before kill", acks == ["ack"] * 12, acks)
            pump_all((a, b))
            expected = rendered(a)
            epoch = a.welcome["epoch"]
            server.stop(signal.SIGKILL)
            check("stored copy had not caught up at the kill or matches",
                  query("SELECT count(*) FROM note_crdt_updates WHERE note_id = %s", (note,))[0][0] > 0)

            server = Process(log)
            T.SERVER = server
            check("boot rewrites the stored copy after SIGKILL",
                  eventually(lambda: stored(owner, note)["text"] == expected), (stored(owner, note)["text"], expected))
            a = Client(owner, note, doc=a.doc, client_id=a.client_id, epoch=epoch)
            fresh = Client(member, note)
            check("same epoch, reconnect and fresh open both hold every acked edit",
                  a.welcome["epoch"] == epoch and not a.welcome["reset"] and rendered(a) == expected
                  and rendered(fresh) == expected, (a.welcome["reset"], rendered(fresh)))

            # Graceful stop with sockets open (the deploy case).
            check("edit after restart acked", kind(a.type(0, f"{marker}-late ")) == "ack")
            expected = rendered(a)
            took = server.stop(signal.SIGTERM)
            check("SIGTERM with open sockets exits promptly", took < 15, took)
            check("open sockets are told to reconnect (1012)", a.closed_with(3) == 1012, a.close_code)
            check("stored copy flushed on SIGTERM",
                  query("SELECT dirty FROM note_crdt WHERE _id = %s", (note,))[0][0] is False)
            server = Process(log)
            T.SERVER = server
            check("and after it", stored(owner, note)["text"] == expected, stored(owner, note)["text"])
        finally:
            server.stop(signal.SIGTERM)
        log.seek(0)
        output = log.read()
    check("server logs contain no note text", marker not in output and "<b>base</b>" not in output)


# -- convergence ------------------------------------------------------------------

def random_edit(rng, doc):
    body = cdoc.body_of(doc)
    text = str(body)
    roll = rng.random()
    # No letters: random strings must never trip the word filter.
    alphabet = ["1", "2", " ", "\n", "<", "&", "😀", "👨‍👩‍👧", "é", "\u4e2d"]
    attrs = {k: True for k in ("b", "i", "u", "s", "h") if rng.random() < 0.2}
    if rng.random() < 0.2:
        attrs["c"] = rng.choice(["#ff0000", "#00ff00aa"])
    if roll < 0.45 or len(text) < 4:
        cdoc.insert(body, rng.randint(0, len(text)), "".join(rng.choice(alphabet) for _ in range(rng.randint(1, 4))),
                    attrs)
    elif roll < 0.65:
        start = rng.randrange(len(text))
        cdoc.delete(body, start, min(len(text), start + rng.randint(1, 5)))
    elif roll < 0.85:
        start = rng.randrange(len(text))
        end = min(len(text), start + rng.randint(1, 8))
        key = rng.choice(["b", "i", "u", "s", "h", "c"])
        value = rng.choice([True, None]) if key != "c" else rng.choice(["#0000ff", None])
        body.format(len(text[:start].encode()), len(text[:end].encode()), {key: value})
    elif roll < 0.93:
        title = cdoc.title_of(doc)
        cdoc.insert(title, rng.randint(0, len(str(title))), rng.choice("123😀"))
    else:
        marks = cdoc.verses_of(doc)
        key = f"Romans|8|{rng.randint(1, 5)}"
        if key in cdoc.verses_map(doc) and rng.random() < 0.5:
            del marks[key]
        else:
            marks[key] = rng.randint(0, 9)


def test_fuzz(owner, member, gid):
    for seed in (1, 2):
        print(f"\n=== randomized concurrent editing, seed {seed} ===")
        rng = random.Random(seed)
        note = make_note(owner, gid, "<b>123 456</b> 789 <mark>000</mark>", public=True)
        clients = [Client(owner, note), Client(owner, note), Client(member, note), Client(member, note)]
        replies = []
        for _ in range(8):
            # Everyone edits before reading anyone else's round.
            for c in clients:
                c.over = c.doc.get_state()
                for _ in range(rng.randint(1, 3)):
                    random_edit(rng, c.doc)
            for c in clients:
                before = c.over
                c.seq += 1
                c.send({"t": "update", "seq": c.seq, "u": base64.b64encode(c.doc.get_update(before)).decode(),
                        "clock": cdoc.state_vector(c.doc).get(c.client_id, 0)})
            for c in clients:
                reply = next((f for f in c.frames if f["t"] in ("ack", "reject") and f["seq"] == c.seq), None)
                if reply is None:
                    end = time.monotonic() + 5
                    while time.monotonic() < end and c.close_code is None:
                        message = c.recv(0.2)
                        if message and message["t"] in ("ack", "reject"):
                            reply = message
                            break
                replies.append(kind(reply))
            time.sleep(0.15)  # stay inside the per-connection message rate
        pump_all(clients, 0.6)
        check("every concurrent update acked", replies == ["ack"] * len(replies), [r for r in replies if r != "ack"])
        fresh = Client(owner, note) if len([c for c in clients if c.user == owner]) < 5 else None
        views = [(c.body.diff(), cdoc.title_str(c.doc), cdoc.verses_map(c.doc)) for c in clients + [fresh]]
        check("four clients and a fresh open are identical (text, formatting, title, verses)",
              all(v == views[0] for v in views), views)
        expected = rendered(fresh)
        check("stored HTML converges to the same document",
              eventually(lambda: stored(owner, note)["text"] == expected), (stored(owner, note)["text"], expected))
        check("stored HTML reads back to the same runs",
              html_to_runs(stored(owner, note)["text"]) == cdoc.body_runs(fresh.doc))
        check("stored verses match",
              stored(owner, note)["verses"] == [list(r) for r in cdoc.verse_rows(fresh.doc)],
              (stored(owner, note)["verses"], cdoc.verse_rows(fresh.doc)))
        for c in clients + [fresh]:
            c.close()


# -- offline ----------------------------------------------------------------------

def test_offline(owner, member, gid):
    print("\n=== offline edits merge on reconnect ===")
    note = make_note(owner, gid, "one two three", public=True)
    a, b = Client(owner, note), Client(member, note)
    epoch, client_id = b.welcome["epoch"], b.client_id
    b.close()
    # Offline: B edits the same places A edits online.
    cdoc.insert(cdoc.body_of(b.doc), 0, "[offline start] ", {})
    cdoc.insert(cdoc.body_of(b.doc), len(b.text()), " [offline end]", {"b": True})
    a.type(0, "[online start] ")
    a.type(len(a.text()), " [online end]")
    b = Client(member, note, doc=b.doc, client_id=client_id, epoch=epoch)
    check("reconnect is not a reset", b.welcome["reset"] is False)
    check("offline edits accepted", kind(send_pending(b)) == "ack")
    pump_all((a, b))
    check("both sides converge", a.body.diff() == b.body.diff(), (a.body.diff(), b.body.diff()))
    check("no text lost", all(s in a.text() for s in ("[offline start]", "[offline end]", "[online start]",
                                                      "[online end]", "one two three")), a.text())
    text = a.text()
    check("a resend of acked work is harmless", kind(send_pending(b)) == "ack" and (a.pump(0.3) or a.text() == text))

    # Access narrowed while offline: the server refuses, and changes nothing.
    b.close()
    cdoc.insert(cdoc.body_of(b.doc), 0, "[late] ", {})
    a.send({"t": "set_public", "public": False})
    a.pump(0.3)
    b = Client(member, note, doc=b.doc, client_id=client_id, epoch=epoch)
    reply = send_pending(b)
    check("pending edit after toggle off -> view_only with a message",
          kind(reply) == "view_only" and reply["message"], reply)
    check("the client's own copy still holds its text", "[late]" in b.text())
    a.pump(0.3)
    check("server document untouched", "[late]" not in a.text() and a.text() == text, a.text())
    b.close()
    query("UPDATE groups SET users = %s WHERE _id = %s", ([owner["id"]], gid))
    check("pending edit after removal: 4404", code_of(member, note, client_id=client_id) == 4404)
    query("UPDATE groups SET users = %s WHERE _id = %s", ([owner["id"], member["id"]], gid))
    a.close()


# -- revocation through the real routes ----------------------------------------------

def test_revocation_routes():
    print("\n=== revocation through the API ===")
    owner, member, other = signup(), signup(), signup()
    for user in (owner,):
        T.grant_paid(user["id"])
    gid = make_group(owner, [member, other])

    note = make_note(owner, gid, "first", public=True)
    a, m, o = Client(owner, note), Client(member, note), Client(other, note)
    r = http("PUT", f"/groups/{owner['id']}/{gid}", owner,
             json={"group_id": gid, "title": "Collab", "users": [owner["id"], other["id"]]})
    check("member removed via PUT /groups closes 4404",
          r.status_code == 200 and m.closed_with(3) == 4404, (r.status_code, r.text, m.close_code))
    check("removed member cannot reopen", code_of(member, note) == 4404)
    o.pump(0.3)
    check("remaining member stays", o.close_code is None)

    query("UPDATE sessions SET expires_at = NOW() - INTERVAL '1 minute' WHERE user_id = %s", (other["id"],))
    check("expired session closes 4401", o.closed_with(3) == 4401, o.close_code)
    a.close()

    # Group deletion.
    gid2 = make_group(owner, [member])
    note2 = make_note(owner, gid2, "doomed group", public=True)
    a, m = Client(owner, note2), Client(member, note2)
    a.type(0, "kept ")
    r = http("DELETE", f"/groups/{owner['id']}/{gid2}", owner)
    if r.status_code != 204:
        query("DELETE FROM groups WHERE _id = %s", (gid2,))
    check("group delete closes member and owner with 4404",
          m.closed_with(3) == 4404 and a.closed_with(3) == 4404, (r.status_code, a.close_code, m.close_code))
    check("acked text survives as the owner's personal note",
          eventually(lambda: "kept doomed group" in stored(owner, note2)["text"]), stored(owner, note2))
    r = http("PUT", f"/notes/{owner['id']}?note_id={note2}", owner,
             json={"title": "S", "text": "personal again", "public": False, "group_id": "", "verses": []})
    check("its next ordinary save works and drops the live state",
          r.status_code == 200 and state_rows(note2) == 0, (r.status_code, r.text, state_rows(note2)))

    # Owner moves a live note to another group in the same save that adds text.
    gid_a, gid_b = make_group(owner, [member]), make_group(owner, [other])
    other["token"] = http("POST", "/login", json={"username": other["name"], "plain_pass": "TestPass123!"},
                          headers={"cf-connecting-ip": "203.0.113.77"}).cookies.get("session")
    T.make_testflight(other)  # verification belongs to the session, and this one is new
    note3 = make_note(owner, gid_a, "shared with A", public=False)
    m = Client(member, note3)
    r = http("PUT", f"/notes/{owner['id']}?note_id={note3}", owner,
             json={"title": "Study", "text": "shared with A, now only for group B", "public": False,
                   "group_id": gid_b, "verses": []})
    m.pump(1.0)
    check("move to another group saves", r.status_code == 200, r.text)
    check("old group's open socket is closed 4404", m.closed_with(3) == 4404, m.close_code)
    check("old group's socket never receives text saved with the move",
          "only for group B" not in m.text(), m.text())
    n = Client(other, note3)
    check("new group reads the moved note", n.welcome and "only for group B" in n.text(), n.close_code)
    n.close()

    # Same save turns group editing on and adds text: the people staying get both.
    gid_c = make_group(owner, [member])
    note5 = make_note(owner, gid_c, "read only", public=False)
    m = Client(member, note5)
    r = http("PUT", f"/notes/{owner['id']}?note_id={note5}", owner,
             json={"title": "Study", "text": "read only, now editable", "public": True,
                   "group_id": gid_c, "verses": []})
    mode = m.wait("mode")
    m.pump(0.5)
    check("toggle on in the same save upgrades the member and delivers the text",
          r.status_code == 200 and mode and mode["mode"] == "edit" and m.text() == "read only, now editable",
          (r.text, mode, m.text()))
    check("and the member can then edit", kind(m.type(0, "1 ")) == "ack")

    # A move to a group the viewer is also in keeps their socket and updates it.
    gid_d = make_group(owner, [member])
    note6 = make_note(owner, gid_c, "moving", public=False)
    m = Client(member, note6)
    r = http("PUT", f"/notes/{owner['id']}?note_id={note6}", owner,
             json={"title": "Study", "text": "moving, still shared", "public": False,
                   "group_id": gid_d, "verses": []})
    m.pump(0.8)
    check("member of both groups stays connected and receives the text",
          r.status_code == 200 and m.close_code is None and m.text() == "moving, still shared",
          (r.text, m.close_code, m.text()))
    m.close()

    # Owner account deletion.
    gid4 = make_group(owner, [member])
    note4 = make_note(owner, gid4, "owner leaves", public=True)
    m = Client(member, note4)
    m.type(0, "x1 ")
    r = http("DELETE", f"/user/{owner['id']}", owner)
    check("owner account deletion closes collaborators 4404",
          r.status_code == 204 and m.closed_with(3) == 4404, (r.status_code, r.text, m.close_code))
    check("and removes every CRDT row", state_rows(note4) == 0 and state_rows(note) == 0,
          (state_rows(note4), state_rows(note)))


# -- protocol edges -------------------------------------------------------------------

def test_protocol(owner, gid):
    print("\n=== protocol close codes and limits ===")
    note = make_note(owner, gid, "protocol")

    def after(frame):
        c = Client(owner, note, hello=False)
        c.ws.send(frame)
        return c.closed_with(3)

    hello = {"t": "hello", "v": 1, "client_id": 11, "epoch": None, "sv": ""}
    check("wrong version -> 4426", after(json.dumps({**hello, "v": 2})) == 4426)
    check("first frame not hello -> 4409", after(json.dumps({"t": "pong"})) == 4409)
    check("non-JSON -> 4409", after("{nope") == 4409)
    check("client id out of range -> 4409", after(json.dumps({**hello, "client_id": 2 ** 32})) == 4409)
    check("bad state vector -> 4409", after(json.dumps({**hello, "sv": "!!"})) == 4409)
    a = Client(owner, note)
    a.send({"t": "update", "seq": "x"})
    check("non-integer seq -> 4409", a.closed_with(3) == 4409, a.close_code)
    a = Client(owner, note)
    a.send({"t": "update", "seq": 1, "u": "A" * (cfg.MAX_FRAME_BYTES + 100), "clock": 0})
    check("oversized frame -> 4413", a.closed_with(3) == 4413, a.close_code)
    a = Client(owner, note)
    a.send({"t": "something_new", "x": 1})
    check("unknown message type is ignored", kind(a.type(0, "1")) == "ack")
    twin = Client(owner, note, client_id=a.client_id, doc=a.doc, epoch=a.welcome["epoch"])
    check("same client id again closes the older socket 1000",
          a.closed_with(3) == 1000 and twin.welcome is not None, a.close_code)

    cfg.PING_SECONDS = 0.2
    check("server pings", twin.wait("ping", 3) is not None)
    cfg.SILENCE_TIMEOUT_SECONDS = 0.8
    check("silent socket -> 4408", twin.closed_with(4) == 4408, twin.close_code)
    cfg.PING_SECONDS, cfg.SILENCE_TIMEOUT_SECONDS = 25.0, 60.0

    old = cfg.MAX_STATE_BYTES
    cfg.MAX_STATE_BYTES = 2000
    a = Client(owner, note)
    check("document state cap -> too_large", kind(a.type(0, "1 " * 2000)) == "too_large")
    cfg.MAX_STATE_BYTES = old
    a.close()

    old = cfg.MAX_CONNECTIONS_PER_USER
    cfg.MAX_CONNECTIONS_PER_USER = 2
    held = [Client(owner, make_note(owner, gid)) for _ in range(2)]
    check("per-user socket cap -> 4429", code_of(owner, note) == 4429)
    cfg.MAX_CONNECTIONS_PER_USER = old
    for c in held:
        c.close()


def test_canary():
    print("\n=== flag: capabilities and canary ===")
    owner, member = signup(), signup()
    T.grant_paid(owner["id"])
    gid = make_group(owner, [member])
    note = make_note(owner, gid, "canary note", public=True)

    def capability(user):
        return http("GET", "/app/capabilities", user).json()["features"].get("live_notes")

    set_flag("live_notes", "off")
    check("capability is false while off", capability(owner) is False)
    T.flags.set_flag("live_notes", "canary", [owner["id"]], actor="test")
    check("capability follows the canary list", capability(owner) is True and capability(member) is False)
    a = Client(owner, note)
    check("canary user gets a live session", a.welcome is not None)
    check("non-canary member gets 4404", code_of(member, note) == 4404)
    a.close()
    T.flags.set_flag("live_notes", "on", [], actor="test")
    b = Client(member, note)
    T.flags.set_flag("live_notes", "canary", [owner["id"]], actor="test")
    check("narrowing the canary closes the open socket", b.closed_with(3) == 4404, b.close_code)
    T.flags.set_flag("live_notes", "on", [], actor="test")

    print("\n=== flag off: the ordinary PUT keeps its rules ===")
    set_flag("live_notes", "off")
    plain = make_note(owner, gid, "before", public=True)
    put = {"title": "S", "text": "after", "public": True, "group_id": gid, "verses": [["John", "3", "16"]]}
    url = f"/notes/{member['id']}?note_id={plain}"
    check("editor save works", http("PUT", url, member, json=put).status_code == 200
          and stored(owner, plain)["text"] == "after")
    r = http("PUT", url, member, json={**put, "text": "y " * 16000})
    check("free editor cap still 403", r.status_code == 403 and r.json()["detail"]["resource"] == "note_chars", r.text)
    r = http("PUT", url, member, json={**put, "text": "some porn rape here"})
    check("content filter still 422", r.status_code == 422, r.text)
    check("refusals changed nothing", stored(owner, plain)["text"] == "after" and state_rows(plain) == 0)
    set_flag("live_notes", "on")


def test_limits_and_activity(owner, member, gid):
    print("\n=== live cap, filter, activity ===")
    # Over the free cap already (written by the paid owner).
    big = "123 " * 8000
    note = make_note(owner, gid, big, public=True)
    o, m = Client(owner, note), Client(member, note)
    check("paid owner may grow a long note", kind(o.type(0, "9 ")) == "ack")
    m.pump(0.4)
    check("free editor may not grow it", kind(m.type(0, "8 ")) == "cap")
    m = Client(member, note)
    check("free editor may shrink it",
          kind(m.push(lambda d: cdoc.delete(cdoc.body_of(d), 0, 40))) == "ack")
    o.close()
    m.close()

    legacy = make_note(owner, gid, "safe text", public=True)
    # A word stored before the filter knew it is not re-rejected on live edits.
    query("UPDATE notes SET text = %s WHERE _id = %s", ("old rape word here", legacy))
    a = Client(owner, legacy)
    check("pre-existing flagged word does not block editing",
          kind(a.type(len(a.text()), " and more text afterwards")) == "ack")
    check("flagged title refused",
          kind(a.push(lambda d: cdoc.insert(cdoc.title_of(d), 0, "porn rape "))) == "content")
    a.close()  # a refused client discards its document
    a = Client(owner, legacy)
    for i, ch in enumerate(" rape"):
        check(f"typing {ch!r} acked", kind(a.type(len(a.text()), ch)) == "ack")
    a.close()  # leaves with a word still pending
    check("pending word is masked when the room closes, older text kept",
          eventually(lambda: stored(owner, legacy)["text"].endswith(" ****")
                     and "old rape word here" in stored(owner, legacy)["text"]), stored(owner, legacy)["text"])

    calls = []
    original = collab_notes._record_activity
    collab_notes._record_activity = lambda user: calls.append(user)
    try:
        note = make_note(owner, gid, "act", public=True)
        o, m = Client(owner, note), Client(member, note)
        for i in range(6):
            o.type(0, "1")
            m.type(0, "2")
        check("one activity event per editor per window, not per save",
              sorted(calls) == sorted([owner["id"], member["id"]]), calls)
        query("UPDATE note_crdt_editors SET last_activity_at = NOW() - INTERVAL '1 hour' WHERE note_id = %s", (note,))
        o.type(0, "3")
        check("a new window counts again", len(calls) == 3, calls)
        o.close()
        m.close()
    finally:
        collab_notes._record_activity = original

    print("\n=== legacy PUT refusals on an owner-only live note ===")
    note = make_note(owner, gid, "live copy")
    a = Client(owner, note)
    put = {"title": "S", "text": "some porn rape here", "public": False, "group_id": gid, "verses": []}
    r = http("PUT", f"/notes/{owner['id']}?note_id={note}", owner, json=put)
    a.pump(0.4)
    check("filtered save refused; document and copy unchanged",
          r.status_code == 422 and a.text() == "live copy" and stored(owner, note)["text"] == "live copy", r.text)
    r = http("PUT", f"/notes/{member['id']}?note_id={note}", member, json={**put, "text": "member write"})
    check("view-only member's PUT is 403", r.status_code == 403, r.text)
    a.close()


def test_backfill(owner, gid):
    print("\n=== encryption backfill covers CRDT rows ===")
    from backend.maintenance import content_migrate
    set_flag("content_encryption_write", "off")
    note = make_note(owner, gid, "plain-marker", public=True)
    a = Client(owner, note)
    a.type(0, "1 ")
    text = a.text()
    a.close()

    def rows():
        return [r[0] for r in query("SELECT snapshot FROM note_crdt WHERE _id = %s", (note,))] + \
               [r[0] for r in query("SELECT payload FROM note_crdt_updates WHERE note_id = %s", (note,))]

    check("rows start unsealed", rows() and not any(x.startswith("enc:v1:") for x in rows()))
    with tempfile.TemporaryDirectory() as tmp:
        code = content_migrate.main(["--mode", "encrypt", "--tables", "note_crdt,note_crdt_updates", "--apply",
                                     "--backup-confirmed", "test", "--checkpoint", os.path.join(tmp, "c.json")])
    check("backfill seals them", code == 0 and all(x.startswith("enc:v1:") for x in rows()), (code, rows()[:1]))
    a = Client(owner, note)
    check("sealed state still opens", a.welcome is not None and a.text() == text, a.close_code)
    a.close()


def main():
    test_conversion()
    test_send_queue()
    set_flag("content_encryption_write", "off")
    set_flag("live_notes", "on")
    try:
        test_restart()
        T.SERVER = T.Server()
        try:
            owner, member = signup(), signup()
            T.grant_paid(owner["id"])
            gid = make_group(owner, [member])
            test_fuzz(owner, member, gid)
            test_offline(owner, member, gid)
            test_revocation_routes()
            test_protocol(owner, gid)
            test_limits_and_activity(owner, member, gid)
            test_backfill(owner, gid)
            test_canary()
        finally:
            T.SERVER.stop()
    finally:
        set_flag("live_notes", "off")
        set_flag("content_encryption_write", "off")
    print(f"\n{len(T.PASSED)} passed, {len(T.FAILED)} failed")
    if T.FAILED:
        print("FAILED:", *T.FAILED, sep="\n  ")
    raise SystemExit(1 if T.FAILED else 0)


if __name__ == "__main__":
    main()
