"""Gaps in presence, autosave revisions, idempotent create and the new-note
lifecycle (task 20270101-collab-note-editing, testing step 10), on the real app,
socket and Postgres.

Run:  cd api && ../.venv/bin/python tests/test_collab_step10_gaps.py
"""
import _pathfix  # noqa: F401,E402

import uuid
from concurrent.futures import ThreadPoolExecutor

import test_collab_presence_autosave as P  # shared helpers; sets env and short timings
from test_collab_presence_autosave import (
    T, Client, activity, check, exists, finalize, http, make_group, make_note, names, paid, post, presence,
    put, query, revision, set_flag, signup, stored, weekly_used,
)

from backend.interactions import collab_doc as cdoc
from backend.interactions import note_autosave
from backend.interactions.activity import ActivityManager

RECORDED: list[tuple[str, str]] = []
_record = ActivityManager.record_activity


def _spy(self, user_id, activity_type):
    RECORDED.append((user_id, activity_type))
    return _record(self, user_id, activity_type)


def recorded(user):
    return [t for u, t in RECORDED if u == user["id"]]


def updates(client, seconds):
    client.frames.clear()
    client.pump(seconds)
    return [f for f in client.frames if f["t"] == "presence"]


def new_note(user, group="", **body):
    r = post(user, group_id=group, client_key=str(uuid.uuid4()), announce_later=True, **body)
    assert r.status_code == 201, r.text
    return r.json()["id"]


def marked(note_id):
    return query("SELECT unannounced_at IS NOT NULL FROM notes WHERE _id = %s", (note_id,))[0][0]


def age(note_id, seconds):
    query("UPDATE notes SET unannounced_at = NOW() - make_interval(secs => %s) WHERE _id = %s", (seconds, note_id))
    query("UPDATE note_crdt SET updated_at = NOW() - make_interval(secs => %s) WHERE _id = %s", (seconds, note_id))


def test_presence_gaps():
    print("\n=== presence gaps ===")
    owner, member, viewer, outsider = paid(), signup(), signup(), signup()
    gid = make_group(owner, [member, viewer])
    note = make_note(owner, gid, public=True)
    query("UPDATE users SET username = %s, profile_photo_key = %s WHERE _id = %s",
          (f"{member['name']}@example.com", f"profile-photos/{member['id']}/a.jpg", member["id"]))
    a = Client(owner, note)
    b = Client(member, note)
    seen = presence(a, lambda f: f["people"])
    check("email-shaped username cut at @", names(seen) == [member["name"]], seen)
    check("photo url present for a visible member", bool(seen["people"][0]["photo_url"]), seen)

    b2 = Client(member, note)
    presence(b2, lambda f: f["people"])
    b.close()
    got = updates(a, P.cfg.PRESENCE_HOLD_SECONDS + 1.0)
    check("closing one of two devices changes nothing", not got, got)

    x = Client(outsider, note, hello=False)
    check("outsider gets 4404 and no presence",
          x.closed_with(3) == 4404 and not [f for f in x.frames if f["t"] == "presence"], x.frames)
    check("outsider never listed", not updates(a, 1.0))

    b2.close()
    c = Client(viewer, note)  # joins while the member's departure is held
    check("a joiner during the hold sees the held person", len(presence(c, lambda f: f["people"])["people"]) == 2)
    query("UPDATE groups SET users = array_remove(users, %s) WHERE _id = %s", (member["id"], gid))
    seen = presence(a, lambda f: f["others"] == 1, timeout=1.2)
    check("removal during the hold drops the person at once", names(seen) == [viewer["name"]], seen)

    query("UPDATE sessions SET expires_at = NOW() - INTERVAL '1 hour' WHERE user_id = %s", (viewer["id"],))
    check("expired session closes", c.closed_with(3) == 4401, c.close_code)
    seen = presence(a, lambda f: f["others"] == 0, timeout=1.2)
    check("expired session leaves without the hold", seen and seen["others"] == 0, seen)
    a.close()


def test_concurrency():
    print("\n=== concurrent PUT and create ===")
    owner, member = paid(), signup()
    note = make_note(owner, "")
    with ThreadPoolExecutor(6) as pool:
        replies = list(pool.map(lambda i: (i, put(owner, note, base=0, text=f"writer {i}")), range(6)))
    codes = sorted(r.status_code for _, r in replies)
    winner = [i for i, r in replies if r.status_code == 200]
    check("concurrent PUTs on one base: one wins", codes == [200] + [409] * 5 and revision(note) == 1, codes)
    check("the stored text is the winner's", winner and stored(owner, note)["text"] == f"writer {winner[0]}")

    gid = make_group(owner, [member])
    shared = make_note(owner, gid, public=True)
    with ThreadPoolExecutor(2) as pool:
        codes = sorted(r.status_code for r in pool.map(
            lambda u: put(u, shared, gid, base=0, text=u["name"], public=True), (owner, member)))
    check("two users on one base (live off): one wins", codes == [200, 409], codes)

    author = paid()
    key = str(uuid.uuid4())
    with ThreadPoolExecutor(6) as pool:
        replies = list(pool.map(lambda _: post(author, client_key=key), range(6)))
    bodies = [r.json() for r in replies]
    check("concurrent create retries make one note",
          len({b.get("id") for b in bodies}) == 1 and weekly_used(author) == 1
          and sum("replayed" not in b for b in bodies) == 1, bodies)

    free = signup()
    keys, first = [], None
    for _ in range(40):
        keys.append(str(uuid.uuid4()))
        r = post(free, client_key=keys[-1])
        if r.status_code != 201:
            break
        first = first or r.json()["id"]
    check("free weekly limit applies to keyed creates", r.status_code == 403, r.text)
    again = post(free, client_key=keys[0])
    check("retry at the limit still replays", again.json().get("id") == first, again.text)
    check("refused create left nothing",
          not query("SELECT 1 FROM notes WHERE user_id = %s AND client_key = %s", (free["id"], keys[-1])))


def test_live_revision_and_flags():
    print("\n=== live revision, flags, old clients ===")
    owner, member = paid(), signup()
    gid = make_group(owner, [member])
    note = make_note(owner, gid, public=True)
    a = Client(member, note)
    before = revision(note)
    a.push(lambda d: cdoc.insert(cdoc.title_of(d), 0, "New ", {}))
    a.pump(1.5)
    check("live edit materialization bumps the revision", revision(note) > before, (before, revision(note)))
    settled = revision(note)
    a.close()
    check("closing without edits keeps the revision", revision(note) == settled, (settled, revision(note)))
    r = put(owner, note, gid, base=settled, text="overwrite", public=True)
    check("group-editable live note refuses even a current-base PUT",
          r.status_code == 422 and revision(note) == settled and stored(owner, note)["text"] != "overwrite", r.text)

    set_flag("live_notes", "off")
    x = Client(member, note, hello=False)
    check("live off: socket unavailable", x.closed_with(3) == 4404, x.close_code)
    r = put(member, note, gid, text="old member save", public=True)
    check("live off: old group editor PUT unchanged", r.status_code == 200 and r.json() is None, r.text)
    current = revision(note)
    check("live off: stale autosave still conflicts",
          put(owner, note, gid, base=current - 1, public=True).status_code == 409)
    r = put(owner, note, gid, base=current, text="autosaved", public=True)
    check("live off: autosave writes group notes", r.json() == {"revision": current + 1}, r.text)
    made = post(owner, group_id=gid)
    check("live off: old create unchanged", made.status_code == 201 and set(made.json()) == {"id"}, made.text)
    kept = new_note(owner, gid, text="with text")
    empty = new_note(owner, gid)
    check("live off: finalize still works",
          finalize(owner, kept) == "announced" and finalize(owner, empty) == "deleted")
    set_flag("live_notes", "on")


def test_lifecycle():
    print("\n=== new-note lifecycle ===")
    author, mate = paid(), paid()
    gid = make_group(author, [mate])

    key = str(uuid.uuid4())
    note = post(author, group_id=gid, public=True, client_key=key, announce_later=True).json()["id"]
    a = Client(author, note)
    a.type(0, "typed after handoff")
    a.close()
    again = post(author, group_id=gid, public=True, client_key=key, announce_later=True).json()
    check("late create retry keeps the live text and reports the current revision",
          again["id"] == note and again["revision"] == revision(note) > 0
          and stored(author, note)["text"] == "typed after handoff", again)
    RECORDED.clear()
    with ThreadPoolExecutor(5) as pool:
        results = sorted(pool.map(lambda _: finalize(author, note), range(5)))
    T.SERVER.run(note_autosave.cleanup)
    check("concurrent finalize announces once",
          results == ["announced"] + ["kept"] * 4 and recorded(author) == ["note_created"], (results, RECORDED))

    creator_leaves = new_note(author, gid, public=True)
    a = Client(author, creator_leaves)
    b = Client(mate, creator_leaves)
    b.type(0, "mate's words")
    a.close()
    check("creator leaves: the other editor's text survives",
          finalize(author, creator_leaves) == "announced" and b.type(0, "still ")["t"] == "ack")
    b.close()

    titled = new_note(author, gid)
    a = Client(author, titled)
    a.push(lambda d: d.get("title", type=T.Text).insert(0, "Only a title"))
    a.close()
    check("title only is content", finalize(author, titled) == "announced" and exists(titled))

    versed = new_note(author, gid, verses=[["John", "3", "16"]])
    check("verse only is content", finalize(author, versed) == "announced")

    replied = new_note(author, gid)
    http("POST", f"/notes/reply/{replied}", mate,
         json={"user": mate["id"], "title": "", "text": "reply", "group_id": gid})
    check("a note with a reply is kept", finalize(author, replied) == "announced" and exists(replied))

    discarded = new_note(author, gid, public=True)
    a = Client(author, discarded)
    b = Client(mate, discarded)
    b.type(0, "draft")
    RECORDED.clear()
    used = weekly_used(author)
    r = http("DELETE", f"/notes/{author['id']}?note_id={discarded}", mate)
    check("only the owner can discard", r.status_code == 403 and exists(discarded), r.text)
    r = http("DELETE", f"/notes/{author['id']}?note_id={discarded}", author)
    check("explicit discard removes a note others are in",
          r.status_code == 200 and not exists(discarded) and b.closed_with(3) == 4404 and a.closed_with(3) == 4404,
          (r.text, b.close_code))
    check("discard: no activity, slot returned", recorded(author) == [] and weekly_used(author) == used - 1, RECORDED)
    check("finalize after discard is 'gone'", finalize(author, discarded) == "gone")

    # Client convention today (web, iOS): an empty title is sent as "Untitled".
    untitled = new_note(author, gid, title="Untitled")
    a = Client(author, untitled)
    a.close()
    result = finalize(author, untitled)
    check("empty 'Untitled' group note opened live and left is removed",
          result == "deleted" and not exists(untitled), result)

    print("\n=== cleanup with live notes ===")
    owner = paid()
    gid = make_group(owner, [mate])
    connected = new_note(owner, gid)
    a = Client(owner, connected)
    age(connected, note_autosave.DELETE_EMPTY_IDLE_SECONDS + 5)
    recent = new_note(owner, gid)
    b = Client(owner, recent)
    age(recent, note_autosave.DELETE_EMPTY_IDLE_SECONDS + 5)
    b.type(0, "fresh typing")
    b.close()
    abandoned = new_note(owner, gid)
    c = Client(owner, abandoned)
    c.type(0, "abandoned text")
    c.close()
    age(abandoned, note_autosave.ANNOUNCE_IDLE_SECONDS + 5)
    RECORDED.clear()
    T.SERVER.run(note_autosave.cleanup)
    T.SERVER.run(note_autosave.cleanup)
    check("cleanup skips a note someone is in", exists(connected) and marked(connected))
    check("a recent live edit resets the idle clock", marked(recent))
    check("abandoned live note announced once",
          not marked(abandoned) and recorded(owner) == ["note_created"], RECORDED)
    a.close()


def main():
    ActivityManager.record_activity = _spy
    T.SERVER = T.Server()
    try:
        set_flag("live_notes", "on")
        test_presence_gaps()
        test_concurrency()
        test_live_revision_and_flags()
        test_lifecycle()
    finally:
        ActivityManager.record_activity = _record
        set_flag("live_notes", "off")
        set_flag("note_autosave", "off")
        T.SERVER.stop()
    print(f"\n{len(T.PASSED)} passed, {len(T.FAILED)} failed")
    for label in T.FAILED:
        print("  FAILED:", label)
    raise SystemExit(1 if T.FAILED else 0)


if __name__ == "__main__":
    main()
