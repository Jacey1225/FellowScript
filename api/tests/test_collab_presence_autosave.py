"""Presence list and autosave/new-note server support (task
20270101-collab-note-editing, steps 7 and 8), on the real app, socket and Postgres.

Run:  cd api && ../.venv/bin/python tests/test_collab_presence_autosave.py
"""
import _pathfix  # noqa: F401,E402

import base64
import time
import uuid

import test_collab_notes as T  # shared helpers; also sets the test env and short timings
from test_collab_notes import Client, check, http, make_group, make_note, query, set_flag, signup, stored

from backend.interactions import collab_config as cfg
from backend.interactions import collab_doc as cdoc
from backend.interactions import note_autosave
from backend.subscription.limits import LimitsManager
from _plan_common import grant_paid

cfg.PRESENCE_HOLD_SECONDS = 1.5


def presence(client, predicate, timeout=5.0):
    """The first presence list matching ``predicate``, or the last one seen."""
    end, last = time.monotonic() + timeout, None
    while time.monotonic() < end:
        frame = client.wait("presence", 0.3)
        if frame:
            last = frame
            if predicate(frame):
                return frame
    return last


def names(frame):
    return [p["username"] for p in (frame or {}).get("people", [])]


def test_presence(owner, member, viewer):
    print("\n=== presence ===")
    gid = make_group(owner, [member, viewer])
    note = make_note(owner, gid, public=False)
    a = Client(owner, note)
    first = presence(a, lambda f: True)
    check("alone: empty list", first["others"] == 0 and first["people"] == [], first)
    b = Client(member, note)
    seen = presence(a, lambda f: f["people"])
    check("join appears at once", names(seen) == [member["name"]] and seen["others"] == 1, seen)
    person = seen["people"][0]
    check("only ref, username, photo_url, can_edit",
          set(person) == {"ref", "username", "photo_url", "can_edit"} and person["can_edit"] is False, person)
    check("ref does not carry the user id", member["id"] not in str(seen) and "@" not in str(seen), seen)
    ref = person["ref"]
    b2 = Client(member, note)  # second device
    c = Client(viewer, note)
    seen = presence(a, lambda f: f["others"] == 2)
    check("devices merged, join order", names(seen) == [member["name"], viewer["name"]], seen)
    check("own devices excluded", names(presence(b2, lambda f: f["others"] == 2)) == [owner["name"], viewer["name"]])

    b.close()
    b2.close()
    a.frames.clear()
    a.pump(0.6)
    check("departure is held", not [f for f in a.frames if f["t"] == "presence"], a.frames)
    seen = presence(a, lambda f: f["others"] == 1)
    check("departure sent after the hold", names(seen) == [viewer["name"]], seen)

    b = Client(member, note)
    seen = presence(a, lambda f: f["others"] == 2)
    check("rejoin keeps the same ref", seen["people"][1]["ref"] == ref, seen)
    b.close()
    time.sleep(0.4)
    b = Client(member, note)
    a.frames.clear()
    a.pump(2.0)
    check("a blip plays neither leave nor join", not [f for f in a.frames if f["t"] == "presence"], a.frames)

    http("PUT", f"/notes/{owner['id']}?note_id={note}", owner,
         json={"title": "Study", "text": "<b>Hello</b> world", "public": True, "group_id": gid, "verses": []})
    a.send({"t": "set_public", "public": True})
    seen = presence(a, lambda f: f["people"] and all(p["can_edit"] for p in f["people"]))
    check("can_edit follows the toggle", all(p["can_edit"] for p in seen["people"]), seen)

    query("INSERT INTO blocked_users (blocker_id, blocked_id) VALUES (%s, %s)", (viewer["id"], owner["id"]))
    seen = presence(a, lambda f: "Someone" in names(f))
    hidden = [p for p in seen["people"] if p["username"] == "Someone"]
    check("blocked user counted but anonymous",
          seen["others"] == 2 and len(hidden) == 1 and hidden[0]["photo_url"] is None and hidden[0]["anonymous"], seen)
    seen = presence(c, lambda f: "Someone" in names(f))
    check("block hides both ways", sorted(names(seen)) == sorted(["Someone", member["name"]]), seen)
    query("DELETE FROM blocked_users WHERE blocker_id = %s", (viewer["id"],))

    query("UPDATE groups SET users = array_remove(users, %s) WHERE _id = %s", (member["id"], gid))
    started = time.monotonic()
    seen = presence(a, lambda f: f["others"] == 1)
    check("removed member leaves without the hold",
          names(seen) == [viewer["name"]] and time.monotonic() - started < 1.4, seen)
    a.close()
    c.close()


def put(user, note_id, group="", base=None, text="body", title="T", **extra):
    body = {"title": title, "text": text, "public": False, "group_id": group, "verses": [], **extra}
    if base is not None:
        body["base_revision"] = base
    return http("PUT", f"/notes/{user['id']}?note_id={note_id}", user, json=body)


def post(user, **body):
    body = {"title": "", "text": "", "public": False, "group_id": "", "verses": [], **body}
    return http("POST", f"/notes/{user['id']}", user, json=body)


def revision(note_id):
    return query("SELECT revision FROM notes WHERE _id = %s", (note_id,))[0][0]


def finalize(user, note_id):
    return http("POST", f"/notes/{user['id']}/note/{note_id}/finalize", user).json()["result"]


def activity(user):
    rows = query("SELECT last_activity_type FROM user_activity WHERE user_id = %s", (user["id"],))
    return rows[0][0] if rows else None


def exists(note_id):
    return bool(query("SELECT 1 FROM notes WHERE _id = %s", (note_id,)))


def weekly_used(user):
    """The count the Free weekly note limit is checked against."""
    limits = LimitsManager()
    try:
        return limits._count("notes", user["id"])
    finally:
        limits.close()


def test_revision(owner, member):
    print("\n=== revision ===")
    gid = make_group(owner, [member])
    note = make_note(owner, "")
    listed = http("GET", f"/notes/{owner['id']}", owner).json()["notes"][note]
    found = http("GET", f"/notes/{owner['id']}/search?q=Hello", owner).json()["notes"][note]
    check("reads carry revision", listed["revision"] == found["revision"] == stored(owner, note)["revision"] == 0)
    grouped = make_note(owner, gid)
    for path in ("notes", "notes/search?q=Hello"):
        body = http("GET", f"/groups/{owner['id']}/{gid}/{path}", owner).json()
        row = body["notes"][owner["name"]][grouped]
        check(f"group {path} carries revision", row["revision"] == 0 and "client_key" not in row, body)

    r = put(owner, note)
    check("old client PUT: null body, bumps", r.status_code == 200 and r.json() is None and revision(note) == 1, r.text)
    r = put(owner, note, base=0, text="stale")
    check("stale base -> 409, nothing written",
          r.status_code == 409 and r.json()["detail"]["code"] == "revision_conflict"
          and r.json()["detail"]["revision"] == 1 and stored(owner, note)["text"] == "body", r.text)
    r = put(owner, note, base=1, text="fresh")
    check("current base writes", r.status_code == 200 and r.json() == {"revision": 2}
          and stored(owner, note)["text"] == "fresh", r.text)
    r = put(member, note, base=0, text="x")
    check("authorization before the 409", r.status_code == 403 and "revision" not in r.text, r.text)
    check("bad base -> 422", put(owner, note, base="1").status_code == 422)
    r = put(owner, note, base=2, text="a rapist")
    check("content filter still applies to autosave", r.status_code == 422 and revision(note) == 2, r.text)
    r = put(owner, note, base=2, text="x" * 100_001)  # over the paid cap
    check("character cap still applies", r.status_code == 403, r.text)

    # Oversized text is never scanned ahead of authorization or the cap.
    import routes.notes as notes_routes
    scanned, real = [], notes_routes.check_clean
    notes_routes.check_clean = lambda **f: (scanned.append(1), real(**f))
    try:
        huge = "x" * 100_001
        codes = [put(member, note, base=2, text=huge).status_code,
                 post(member, client_key=str(uuid.uuid4()), text=huge).status_code]
    finally:
        notes_routes.check_clean = real
    check("oversized autosave refused without a content scan",
          codes == [403, 403] and not scanned, (codes, len(scanned)))

    live = make_note(owner, gid, public=False)
    a = Client(owner, live)
    a.type(0, "Live ")
    before = revision(live)
    r = put(owner, live, gid, base=before, text="stale over live")
    check("unmaterialized live edit still conflicts", r.status_code == 409, r.text)
    current = r.json()["detail"]["revision"]
    check("materialization bumped the revision", current == before + 1 and revision(live) == current, (before, current))
    r = put(owner, live, gid, base=current, text="owner save")
    check("owner-only live PUT with current base", r.status_code == 200 and r.json()["revision"] == revision(live), r.text)
    a.close()


def test_create_and_lifecycle(owner, member):
    print("\n=== idempotent create, finalize ===")
    gid = make_group(owner, [member])
    r = post(owner, title="Old", text="client")
    check("old client create response unchanged", r.status_code == 201 and set(r.json()) == {"id"}, r.text)
    check("old client create records activity", activity(owner) == "note_created")

    author = signup()
    mate = signup()
    grant_paid(author["id"])
    gid = make_group(author, [mate, member])
    key = str(uuid.uuid4())
    r = post(author, group_id=gid, public=True, client_key=key, announce_later=True)
    note = r.json()["id"]
    check("create with key returns revision", r.status_code == 201 and r.json()["revision"] == 0, r.text)
    for _ in range(4):
        again = post(author, group_id=gid, client_key=key, announce_later=True)
    check("retry returns the same note", again.json() == {"id": note, "revision": 0, "replayed": True}
          and weekly_used(author) == 1, again.text)
    other = post(mate, client_key=key).json()
    check("key is scoped per user", other["id"] != note and "replayed" not in other, other)
    check("bad key -> 422", post(author, client_key="nope").status_code == 422)
    check("no activity while unannounced", activity(author) is None)

    a = Client(author, note)
    check("empty title seeds an empty CRDT title", str(a.doc.get("title", type=T.Text)) == "" and a.text() == "")
    b = Client(mate, note)
    check("typing while unannounced", a.type(0, "Hi")["t"] == "ack")
    check("no live activity while unannounced", activity(author) is None)
    b.type(2, " there")
    check("another editor's text keeps the note", finalize(author, note) == "announced" and exists(note))
    check("announced once", activity(author) == "note_created")
    check("repeat is kept", finalize(author, note) == "kept")
    a.close()
    b.close()

    empty = post(author, group_id=gid, client_key=str(uuid.uuid4()), announce_later=True).json()["id"]
    a = Client(author, empty)
    b = Client(mate, empty)
    a.type(0, "x")
    a.push(lambda d: cdoc.delete(cdoc.body_of(d), 0, 1))
    used = weekly_used(author)
    check("non-owner finalize is 'gone'", finalize(mate, empty) == "gone" and exists(empty))
    check("missing is 'gone' too", finalize(author, str(uuid.uuid4())) == "gone" and finalize(author, "x") == "gone")
    check("emptied note is deleted", finalize(author, empty) == "deleted" and not exists(empty))
    check("others inside get 4404", b.closed_with(3) == 4404, b.close_code)
    check("weekly slot returned", weekly_used(author) == used - 1)

    plain = post(author, title="Untitled", client_key=str(uuid.uuid4()), announce_later=True).json()["id"]
    r = put(author, plain, base=0, text="typed", announce_later=True)
    check("no activity from a PUT while unannounced", r.status_code == 200
          and query("SELECT unannounced_at IS NOT NULL FROM notes WHERE _id = %s", (plain,))[0][0])
    blank = post(author, title="Untitled", client_key=str(uuid.uuid4()), announce_later=True).json()["id"]
    check("'Untitled' with no body is empty", finalize(author, blank) == "deleted")

    used = weekly_used(author)
    gone = post(author, text="discard me").json()["id"]
    http("DELETE", f"/notes/{author['id']}?note_id={gone}", author)
    check("discard returns the weekly slot", weekly_used(author) == used)


def test_cleanup(owner):
    print("\n=== cleanup ===")
    author = signup()
    grant_paid(author["id"])

    def new(**body):
        return post(author, client_key=str(uuid.uuid4()), announce_later=True, **body).json()["id"]

    def age(note_id, seconds):
        query("UPDATE notes SET unannounced_at = NOW() - make_interval(secs => %s) WHERE _id = %s",
              (seconds, note_id))

    fresh, full, empty, old_empty = new(text="x"), new(text="written"), new(), new()
    age(full, note_autosave.ANNOUNCE_IDLE_SECONDS + 5)
    age(empty, note_autosave.ANNOUNCE_IDLE_SECONDS + 5)
    age(old_empty, note_autosave.DELETE_EMPTY_IDLE_SECONDS + 5)
    T.SERVER.run(note_autosave.cleanup)
    marked = lambda n: query("SELECT unannounced_at IS NOT NULL FROM notes WHERE _id = %s", (n,))[0][0]
    check("recent note left alone", marked(fresh))
    check("abandoned note announced", not marked(full) and activity(author) == "note_created")
    check("empty note kept within grace", exists(empty) and marked(empty))
    check("old empty note removed", not exists(old_empty))


def test_rate_and_flags(owner):
    print("\n=== rate limit, capability ===")
    note = make_note(owner, "")
    codes, rev = [], 0
    for _ in range(note_autosave.MAX_WRITES_PER_WINDOW + 1):
        r = put(owner, note, base=rev)
        codes.append(r.status_code)
        rev = r.json()["revision"] if r.status_code == 200 else rev
    check("autosave writes are limited", codes[-1] == 429 and codes.count(429) == 1
          and int(r.headers["retry-after"]) > 0, codes)
    check("old client is not limited", put(owner, note).status_code == 200)
    features = lambda: http("GET", "/app/capabilities", owner).json()["features"]
    check("note_autosave off by default", features().get("note_autosave") is False, features())
    set_flag("note_autosave", "on")
    check("note_autosave exposed", features().get("note_autosave") is True)
    set_flag("note_autosave", "off")


def paid():
    user = signup()
    grant_paid(user["id"])
    return user


def main():
    T.SERVER = T.Server()
    try:
        set_flag("live_notes", "on")
        owner, member, viewer = signup(), signup(), signup()
        grant_paid(owner["id"])
        test_presence(owner, member, viewer)
        test_revision(owner, member)
        test_create_and_lifecycle(paid(), member)
        test_cleanup(owner)
        test_rate_and_flags(paid())
    finally:
        set_flag("live_notes", "off")
        set_flag("note_autosave", "off")
        T.SERVER.stop()
    print(f"\n{len(T.PASSED)} passed, {len(T.FAILED)} failed")
    for label in T.FAILED:
        print("  FAILED:", label)
    raise SystemExit(1 if T.FAILED else 0)


if __name__ == "__main__":
    main()
