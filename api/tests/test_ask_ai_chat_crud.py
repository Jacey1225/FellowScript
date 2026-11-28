"""Task 20261127-ask-ai-chat-crud: rename/delete of Ask AI chats and the deletion hazards.

Covers: PATCH/DELETE /ask-ai/{user}/chats/{chat} happy path and cascade, title
validation + sealing, IDOR (other user's chat incl. their guessable default id,
own other-agent chat, malformed/unknown id, mismatched user, no session) with
every other chat untouched, flag-off 404, failed writes change nothing, the
deleted default chat stays deleted (legacy NULL rows never lost), sockets whose
chat is deleted (explicit/implicit target, mid-reply, FK race, summary refresh),
legacy no-chat_id clients, verse Ask AI creating nothing, cap slots, id-only logs.

Run (scratch DB only):  cd api && ../.venv/bin/python tests/test_ask_ai_chat_crud.py
"""
import _thr_common as T  # noqa: E402  (also fixes sys.path)
from _thr_common import check, sql, make_user, cookie, set_flag  # noqa: E402

import logging  # noqa: E402
import uuid  # noqa: E402

from fastapi.testclient import TestClient  # noqa: E402
from starlette.websockets import WebSocketDisconnect  # noqa: E402

import main as main_module  # noqa: E402
from backend import content_store  # noqa: E402
from backend.errors import SaveFailedError  # noqa: E402
from backend.interactions import agent_chats as ac, agent_memory  # noqa: E402
from backend.interactions.agent import AgentManager  # noqa: E402
from backend.interactions.agent_chats_config import get_agent_chats_config  # noqa: E402
from scripts.merge_agents_to_default import _adopt_legacy_chat  # noqa: E402

FLAG = "ask_ai_default_agent"
VERSE = {"reference": "John 3:16", "translation": "WEB", "text": "For God so loved the world"}
HOOKS = []   # callables run once, inside the next model call (i.e. mid-reply)
CALLS = []


def fake_call(self, role, messages, summary=None):
    CALLS.append(messages)
    if HOOKS:
        HOOKS.pop(0)()
    return "reply:" + messages[-1]["content"]


AgentManager._call_api = fake_call
USERS = []


class User:
    def __init__(self, tag):
        self.id = make_user(tag)
        self.h = cookie(self.id)
        self.base = f"/ask-ai/{self.id}"
        self.ws = f"/ask-ai/ws/{self.id}"
        set_flag(FLAG, "on", self.id)
        m = AgentManager(self.id)
        try:
            self.agent = m.ensure_default_agent()
        finally:
            m.close()
        self.default = ac.default_chat_id(self.id, self.agent)
        USERS.append(self.id)


def new_chat(u, title="", agent=None):
    """Insert directly: the HTTP create route is rate limited."""
    cid = str(uuid.uuid4())
    sql("INSERT INTO agent_chats (_id, user_id, agent_id, title) VALUES (%s,%s,%s,%s)",
        (cid, u.id, agent or u.agent, content_store.seal(cid, content_store.F_AGENT_CHAT_TITLE, title)))
    return cid


def add_msg(u, cid, text, role="user", agent=None):
    sql("INSERT INTO agent_messages (title, agent_id, user_id, chat_id, content) VALUES (%s,%s,%s,%s,%s)",
        (role, agent or u.agent, u.id, cid, text))


def n_msgs(u, cid=None):
    if cid is None:
        return sql("SELECT COUNT(*) FROM agent_messages WHERE user_id=%s", (u.id,))[0][0]
    return sql("SELECT COUNT(*) FROM agent_messages WHERE chat_id=%s", (cid,))[0][0]


def n_null(u):
    return sql("SELECT COUNT(*) FROM agent_messages WHERE user_id=%s AND chat_id IS NULL", (u.id,))[0][0]


def n_chats(u):
    return sql("SELECT COUNT(*) FROM agent_chats WHERE user_id=%s", (u.id,))[0][0]


def exists(cid):
    return sql("SELECT COUNT(*) FROM agent_chats WHERE _id=%s", (cid,))[0][0] == 1


def snapshot(*users):
    ids = [u.id for u in users]
    return (
        sql("SELECT _id::text, user_id::text, title, last_message_at, summary FROM agent_chats "
            "WHERE user_id = ANY(%s::uuid[]) ORDER BY _id", (ids,)),
        sql("SELECT _id::text, chat_id::text, content FROM agent_messages "
            "WHERE user_id = ANY(%s::uuid[]) ORDER BY _id", (ids,)),
    )


def listed(client, u):
    r = client.get(u.base + "/chats", headers=u.h)
    assert r.status_code == 200, r.text
    return r.json()["chats"]


def code_of(r):
    try:
        return r.json()["detail"]["code"]
    except Exception:  # noqa: BLE001
        return None


def ws_close_code(client, path, hdr):
    try:
        with client.websocket_connect(path, headers=hdr) as ws:
            ws.receive_json()
    except WebSocketDisconnect as e:
        return e.code
    return None


def say(ws, content, **extra):
    ws.send_json({"content": content, **extra})
    return ws.receive_json()


def gone(frame, chat_id):
    return (frame.get("role") == "error" and frame.get("code") == "chat_not_found"
            and frame.get("chat_id") == chat_id)


def delete_now(u, cid):
    """The real store delete on its own connection (another device)."""
    m = AgentManager(u.id)
    try:
        assert ac.AgentChatStore(m).delete_chat(u.agent, cid)
    finally:
        m.close()


# ── scenarios ────────────────────────────────────────────────────────────────

def t_rename(client, enc):
    print(f"== rename: happy path, validation, sealing (encryption {'on' if enc else 'off'})")
    u = User("cr_rn")
    cid, other = new_chat(u, "old name"), new_chat(u, "other name")
    sql("UPDATE agent_chats SET last_message_at='2026-01-01', summary='keep' WHERE _id=%s", (cid,))
    add_msg(u, cid, "hello")
    before = next(c for c in listed(client, u) if c["id"] == cid)
    other_before = sql("SELECT * FROM agent_chats WHERE _id=%s", (other,))
    url = f"{u.base}/chats/{cid}"

    r = client.patch(url, headers=u.h, json={"title": "  Morning\t\n  study\x00\x07 "})
    check("rename 200", r.status_code == 200, r.text)
    body = r.json()
    check("chat object shape", set(body) == {"id", "title", "created_at", "last_message_at"}, str(body))
    check("trimmed, collapsed, control chars removed", body["title"] == "Morning study", repr(body.get("title")))
    check("last_message_at not bumped", body["last_message_at"] == before["last_message_at"], str((body, before)))
    after = next(c for c in listed(client, u) if c["id"] == cid)
    check("persists in list (fresh request)", after["title"] == "Morning study", str(after))
    stored = sql("SELECT title, summary FROM agent_chats WHERE _id=%s", (cid,))[0]
    if enc:
        check("stored sealed", stored[0].startswith("enc:v1:") and "Morning" not in stored[0], stored[0])
    else:
        check("stored plaintext with writes off", stored[0] == "Morning study", stored[0])
    check("summary and messages untouched", stored[1] == "keep" and n_msgs(u, cid) == 1)
    check("sibling chat untouched", sql("SELECT * FROM agent_chats WHERE _id=%s", (other,)) == other_before)

    r = client.patch(f"{u.base}/chats/{cid.upper()}", headers=u.h, json={"title": "Upper"})
    check("uppercase id accepted, canonical id returned", r.status_code == 200 and r.json()["id"] == cid, r.text)
    check("uppercase rename opens under canonical id",
          next(c for c in listed(client, u) if c["id"] == cid)["title"] == "Upper")

    limit = get_agent_chats_config().title_max_length
    for label, title, want in [
        ("max length ascii", "a" * limit, "a" * limit),
        ("max length 4-byte code points", "\U0001F600" * limit, "\U0001F600" * limit),
        ("length counted after normalisation", "  " + "b" * limit + "   ", "b" * limit),
        ("literal enc: prefix survives", "enc:v1:not-a-cipher", "enc:v1:not-a-cipher"),
        ("sql-looking text stored literally", "x'; DELETE FROM agent_chats;--", "x'; DELETE FROM agent_chats;--"),
    ]:
        r = client.patch(url, headers=u.h, json={"title": title})
        check(f"{label} -> 200", r.status_code == 200 and r.json()["title"] == want, r.text)
        got = next(c for c in listed(client, u) if c["id"] == cid)["title"]
        check(f"{label} round-trips", got == want, repr(got))
    r = client.patch(url, headers={**u.h, "content-type": "application/json"}, content=b'{"title":"a\\ud800b"}')
    check("lone surrogate dropped, not 500", r.status_code == 200 and r.json()["title"] == "ab", r.text)
    r = client.patch(url, headers=u.h, json={"title": "ok", "user_id": str(uuid.uuid4()), "summary": "evil",
                                             "last_message_at": "2000-01-01"})
    check("extra body fields ignored", r.status_code == 200 and sql(
        "SELECT user_id::text, summary FROM agent_chats WHERE _id=%s", (cid,))[0] == (u.id, "keep"), r.text)

    snap = snapshot(u)
    for body, code in [
        ({"title": ""}, "title_empty"), ({"title": "   \n\t "}, "title_empty"),
        ({"title": "\x00\x01"}, "title_empty"), ({"title": "​‍"}, "title_empty"),
        ({"title": "a" * (limit + 1)}, "title_too_long"), ({"title": "a" * 100_000}, "title_too_long"),
        ({"title": None}, "invalid_title"), ({"title": 7}, "invalid_title"),
        ({"title": ["x"]}, "invalid_title"), ({}, "invalid_title"), (["x"], "invalid_title"),
        ("x", "invalid_title"), (None, "invalid_title"),
    ]:
        r = client.patch(url, headers=u.h, json=body)
        check(f"422 {code} for {str(body)[:30]!r}", r.status_code == 422 and code_of(r) == code
              and r.json()["detail"]["max_length"] == limit and r.json()["detail"]["message"], r.text[:300])
    r = client.patch(url, headers={**u.h, "content-type": "application/json"}, content=b'{"title":')
    check("malformed JSON is 4xx", 400 <= r.status_code < 500, f"{r.status_code} {r.text}")
    r = client.patch(url, headers={**u.h, "content-type": "text/plain"}, content=b'{"title":"plain"}')
    check("text/plain body does not 500", r.status_code < 500, f"{r.status_code} {r.text}")
    if r.status_code != 200:
        check("rejected renames change nothing", snapshot(u) == snap)

    print("== a user title is never overwritten by auto-title")
    named, blank = new_chat(u, ""), new_chat(u, "")
    client.patch(f"{u.base}/chats/{named}", headers=u.h, json={"title": "Mine"})
    with client.websocket_connect(f"{u.ws}?chat_id={named}", headers=u.h) as ws:
        say(ws, "auto title candidate", chat_id=named)
        say(ws, "auto for blank", chat_id=blank)
    titles = {c["id"]: c["title"] for c in listed(client, u)}
    check("renamed-before-first-message title kept", titles[named] == "Mine", str(titles))
    check("untitled chat still auto-titled", titles[blank] == "auto for blank", str(titles))
    client.patch(f"{u.base}/chats/{blank}", headers=u.h, json={"title": "Renamed later"})
    with client.websocket_connect(f"{u.ws}?chat_id={blank}", headers=u.h) as ws:
        say(ws, "more", chat_id=blank)
    check("rename of auto-titled chat survives more messages",
          {c["id"]: c["title"] for c in listed(client, u)}[blank] == "Renamed later")


def t_delete(client):
    print("== delete: cascade, scope, idempotence, cap slot")
    u = User("cr_del")
    a, b = new_chat(u, "A"), new_chat(u, "B")
    for cid in (a, b):
        add_msg(u, cid, "q")
        add_msg(u, cid, "r", "assistant")
        sql("UPDATE agent_chats SET summary='s', summary_through_ts=NOW() WHERE _id=%s", (cid,))
    b_before = (sql("SELECT * FROM agent_chats WHERE _id=%s", (b,)),
                sql("SELECT * FROM agent_messages WHERE chat_id=%s ORDER BY _id", (b,)))
    r = client.delete(f"{u.base}/chats/{a}", headers=u.h)
    check("delete 204 with empty body", r.status_code == 204 and not r.content, f"{r.status_code} {r.text}")
    check("row (and summary) gone", not exists(a))
    check("messages cascaded", n_msgs(u, a) == 0 and n_msgs(u) == 2 and n_null(u) == 0)
    check("sibling untouched", (sql("SELECT * FROM agent_chats WHERE _id=%s", (b,)),
                                sql("SELECT * FROM agent_messages WHERE chat_id=%s ORDER BY _id", (b,))) == b_before)
    check("stays gone in list", [c["id"] for c in listed(client, u)] == [b])
    r = client.delete(f"{u.base}/chats/{a}", headers=u.h)
    check("second delete 404 not_found", r.status_code == 404 and code_of(r) == "not_found", r.text)
    check("rename after delete 404",
          client.patch(f"{u.base}/chats/{a}", headers=u.h, json={"title": "z"}).status_code == 404)
    check("open after delete 404",
          client.get(f"{u.base}/messages?chat_id={a}", headers=u.h).status_code == 404)
    check("ws connect after delete 4404", ws_close_code(client, f"{u.ws}?chat_id={a}", u.h) == 4404)

    r = client.delete(f"{u.base}/chats/{b.upper()}", headers=u.h)
    check("delete last chat (uppercase id)", r.status_code == 204 and n_chats(u) == 0, r.text)
    check("empty list is valid and stays empty", listed(client, u) == [] and listed(client, u) == [])
    r = client.get(u.base + "/messages", headers=u.h)
    check("messages with no chats -> {} ", r.status_code == 200 and r.json() == {}, r.text)
    check("reads created nothing", n_chats(u) == 0)
    r = client.post(u.base + "/chats", headers=u.h)
    check("create from empty -> exactly the new chat",
          r.status_code == 201 and [c["id"] for c in listed(client, u)] == [r.json()["id"]], r.text)

    cap = get_agent_chats_config().max_chats_per_agent
    c = User("cr_cap")
    other_agent = str(uuid.uuid4())
    sql("INSERT INTO agents (_id, user_id, role, name, enabled) VALUES (%s,%s,'r','x',true)", (other_agent, c.id))
    sql("INSERT INTO agent_chats (user_id, agent_id) SELECT %s,%s FROM generate_series(1,%s)",
        (c.id, c.agent, cap - 1))
    new_chat(c, agent=other_agent)
    r = client.post(c.base + "/chats", headers=c.h)
    check("user-wide cap -> 409 chat_limit", r.status_code == 409 and code_of(r) == "chat_limit", r.text)
    client.delete(f"{c.base}/chats/{listed(client, c)[0]['id']}", headers=c.h)
    r = client.post(c.base + "/chats", headers=c.h)
    check("delete frees one slot", r.status_code == 201 and n_chats(c) == cap, r.text)
    r = client.post(c.base + "/chats", headers=c.h)
    check("only one slot freed", r.status_code == 409, r.text)


def t_idor(client):
    print("== IDOR / authz: nothing but the caller's own canonical chats")
    a, v = User("cr_att"), User("cr_vic")
    own = new_chat(a, "own")
    vchat = new_chat(v, "victim chat")
    sql("INSERT INTO agent_chats (_id, user_id, agent_id, title) VALUES (%s,%s,%s,'victim default')",
        (v.default, v.id, v.agent))
    add_msg(v, vchat, "secret")
    add_msg(v, v.default, "secret2")
    sql("INSERT INTO agent_messages (title, agent_id, user_id, content) VALUES ('user',%s,%s,'legacy')",
        (v.agent, v.id))
    add_msg(a, own, "mine")
    side_agent = str(uuid.uuid4())
    sql("INSERT INTO agents (_id, user_id, role, name, enabled) VALUES (%s,%s,'r','side',true)",
        (side_agent, a.id))
    side_chat = new_chat(a, "side", agent=side_agent)
    snap = snapshot(a, v)

    targets = [("victim chat", vchat), ("victim default id", v.default), ("unknown", str(uuid.uuid4())),
               ("malformed", "not-a-uuid"), ("sql-ish", "1' OR '1'='1"), ("overlong", "a" * 500),
               ("own chat on a non-canonical agent", side_chat)]
    bodies = set()
    for label, cid in targets:
        r1 = client.patch(f"{a.base}/chats/{cid}", headers=a.h, json={"title": "pwned"})
        r2 = client.delete(f"{a.base}/chats/{cid}", headers=a.h)
        check(f"{label}: PATCH + DELETE 404", r1.status_code == 404 and r2.status_code == 404,
              f"{r1.status_code} {r1.text} / {r2.status_code} {r2.text}")
        bodies.update([r1.text, r2.text])
    check("404 body is uniform", len(bodies) == 1, str(bodies))

    for label, hdr, allowed in [("mismatched path user_id", a.h, (403,)), ("no session", {}, (401, 403)),
                                ("bogus session", {"cookie": "session=nope"}, (401, 403))]:
        r1 = client.patch(f"{v.base}/chats/{vchat}", headers=hdr, json={"title": "pwned"})
        r2 = client.delete(f"{v.base}/chats/{vchat}", headers=hdr)
        r3 = client.delete(f"{v.base}/chats/{v.default}", headers=hdr)
        check(f"{label}: rejected {allowed}", all(r.status_code in allowed for r in (r1, r2, r3)),
              str([r.status_code for r in (r1, r2, r3)]))
    r = client.delete(f"/ask-ai/{v.id}/chats/{own}", headers=a.h)
    check("own chat id under another user's path -> 403", r.status_code == 403, str(r.status_code))
    for method in ("patch", "delete"):
        r = getattr(client, method)(f"/agent/{a.id}/{a.agent}/chats/{own}", headers=a.h)
        check(f"no legacy /agent mirror for {method.upper()}", r.status_code in (404, 405), str(r.status_code))
    check("every chat and message of both users untouched", snapshot(a, v) == snap)
    check("victim legacy row not adopted by attacker requests", n_null(v) == 1)

    with client.websocket_connect(f"{a.ws}?chat_id={own}", headers=a.h) as ws:
        for target in (vchat, v.default, side_chat):
            check("ws send to unowned chat -> chat_not_found", gone(say(ws, "intrude", chat_id=target), target))
            fr = say(ws, "intrude", chat_id=target, verse_context=VERSE)
            check("verse send naming unowned chat refused", gone(fr, target), str(fr))
    check("ws attempts wrote nothing", snapshot(a, v) == snap)
    check("ws connect to victim chat 4404", ws_close_code(client, f"{a.ws}?chat_id={vchat}", a.h) == 4404)


def t_flag_off(client):
    print("== flag off: uniform 404, legacy behaviour unchanged")
    u = User("cr_off")
    cid = new_chat(u, "stay")
    add_msg(u, cid, "m")
    snap = snapshot(u)
    for legacy_multi in ("off", "on"):
        set_flag(FLAG, "off", u.id)
        set_flag("agent_chats", legacy_multi, u.id)
        for target in (cid, str(uuid.uuid4()), "bad"):
            rs = [client.patch(f"{u.base}/chats/{target}", headers=u.h, json={"title": "x"}),
                  client.patch(f"{u.base}/chats/{target}", headers=u.h, json={"title": ""}),
                  client.patch(f"{u.base}/chats/{target}", headers=u.h),
                  client.delete(f"{u.base}/chats/{target}", headers=u.h)]
            check(f"agent_chats={legacy_multi} {target[:8]}: all 404 not_found",
                  all(r.status_code == 404 and code_of(r) == "not_found" for r in rs),
                  str([(r.status_code, r.text) for r in rs]))
    check("flag off changed nothing", snapshot(u) == snap)

    # Legacy single-thread socket: unchanged frames, no chats ever created.
    set_flag("agent_chats", "off", u.id)
    url = f"/agent/ws/{u.agent}/{u.id}"
    with client.websocket_connect(url, headers=u.h) as ws:
        fr = say(ws, "legacy")
        check("legacy ws reply, empty chat_id", fr.get("role") == "assistant" and fr.get("chat_id") == "", str(fr))
        fr = say(ws, "with id", chat_id=cid)
        check("flag-off chat_id refused with unchanged (code-less) frame",
              fr.get("role") == "error" and "code" not in fr and fr.get("chat_id") == cid, str(fr))
    check("legacy rows stay NULL, no new chat", n_null(u) == 2 and n_chats(u) == 1)

    print("== legacy multi-chat (agent_chats only) shares the no-resurrection path")
    set_flag("agent_chats", "on", u.id)
    sql("DELETE FROM agent_messages WHERE user_id=%s", (u.id,))
    sql("DELETE FROM agent_chats WHERE user_id=%s", (u.id,))
    r = client.get(f"/agent/{u.id}/{u.agent}/chats", headers=u.h)
    check("legacy list empty, nothing created", r.status_code == 200 and r.json() == {"chats": []}, r.text)
    with client.websocket_connect(url, headers=u.h) as ws:
        fr = say(ws, "first legacy")
        check("first send creates one chat, frame untagged",
              fr.get("role") == "assistant" and fr.get("chat_id") == "" and n_chats(u) == 1, str(fr))


def t_default_chat(client):
    print("== hazard 1: a deleted default chat stays deleted; legacy rows never lost")
    u = User("cr_dflt")
    keep = new_chat(u, "keep")
    for ts, role, text in [("2026-01-01", "user", "old q"), ("2026-01-02", "assistant", "old a")]:
        sql("INSERT INTO agent_messages (title, agent_id, user_id, timestamp, content) VALUES (%s,%s,%s,%s,%s)",
            (role, u.agent, u.id, ts, text))
    chats = listed(client, u)
    check("legacy rows adopted on list", {c["id"] for c in chats} == {keep, u.default} and n_null(u) == 0
          and n_msgs(u, u.default) == 2, str(chats))
    check("delete default 204", client.delete(f"{u.base}/chats/{u.default}", headers=u.h).status_code == 204)
    check("its messages gone", n_msgs(u) == 0)

    listed(client, u)
    client.get(u.base + "/messages", headers=u.h)
    with client.websocket_connect(u.ws, headers=u.h) as ws:
        say(ws, "q", verse_context=VERSE)
    client.get(f"/agent/{u.id}/{u.agent}/chats", headers=u.h)
    client.get(f"/agent/{u.id}/{u.agent}/messages", headers=u.h)
    r = client.post(u.base + "/chats", headers=u.h)
    m = AgentManager(u.id)
    try:
        store = ac.AgentChatStore(m)
        check("ensure_default_chat returns None", store.ensure_default_chat(u.agent) is None)
        check("resolve(None) picks the most recent chat", store.resolve(u.agent, None) == r.json()["id"])
        _adopt_legacy_chat(m.cur, u.id, u.agent)
        m.conn.commit()
    finally:
        m.close()
    check("default never resurrected (list/messages/ws/legacy/create/merge script)", not exists(u.default))
    check("no extra blank chats", n_chats(u) == 2, str(n_chats(u)))

    print("== deleting the default id with unadopted legacy rows")
    d = User("cr_dflt2")
    sibling = new_chat(d, "s")
    add_msg(d, sibling, "s msg")
    sql("INSERT INTO agent_chats (_id, user_id, agent_id, title) VALUES (%s,%s,%s,'d')", (d.default, d.id, d.agent))
    sql("INSERT INTO agent_messages (title, agent_id, user_id, content) VALUES ('user',%s,%s,'orphan')",
        (d.agent, d.id))
    check("delete 204", client.delete(f"{d.base}/chats/{d.default}", headers=d.h).status_code == 204)
    check("legacy rows deleted with it, sibling kept", n_null(d) == 0 and n_msgs(d) == 1 and n_msgs(d, sibling) == 1)
    check("not recreated on list", [c["id"] for c in listed(client, d)] == [sibling])

    # Default id deleted before the row was ever materialised (legacy rows only).
    sql("INSERT INTO agent_messages (title, agent_id, user_id, content) VALUES ('user',%s,%s,'unseen')",
        (d.agent, d.id))
    check("delete of not-yet-materialised default 204",
          client.delete(f"{d.base}/chats/{d.default}", headers=d.h).status_code == 204)
    check("gone, rows gone", not exists(d.default) and n_msgs(d) == 1)

    sql("INSERT INTO agent_messages (title, agent_id, user_id, content) VALUES ('user',%s,%s,'newer legacy')",
        (d.agent, d.id))
    ids = {c["id"] for c in listed(client, d)}
    check("legacy rows written afterwards are adopted, not orphaned",
          d.default in ids and n_null(d) == 0 and n_msgs(d, d.default) == 1, str(ids))


def t_failed_writes(client):
    print("== a failed rename/delete changes nothing")
    u = User("cr_fail")
    sql("INSERT INTO agent_chats (_id, user_id, agent_id, title) VALUES (%s,%s,%s,'d')", (u.default, u.id, u.agent))
    add_msg(u, u.default, "m")
    sql("INSERT INTO agent_messages (title, agent_id, user_id, content) VALUES ('user',%s,%s,'legacy')",
        (u.agent, u.id))
    snap = snapshot(u)
    sql("CREATE OR REPLACE FUNCTION crud_test_boom() RETURNS trigger LANGUAGE plpgsql AS "
        "$$ BEGIN RAISE EXCEPTION 'boom'; END $$")
    sql(f"CREATE TRIGGER crud_test_boom BEFORE UPDATE OR DELETE ON agent_chats FOR EACH ROW "
        f"WHEN (OLD.user_id = '{uuid.UUID(u.id)}') EXECUTE FUNCTION crud_test_boom()")
    try:
        r = client.delete(f"{u.base}/chats/{u.default}", headers=u.h)
        check("failed delete -> server error, no success", r.status_code >= 500, f"{r.status_code} {r.text}")
        r = client.patch(f"{u.base}/chats/{u.default}", headers=u.h, json={"title": "new"})
        check("failed rename -> server error", r.status_code >= 500, f"{r.status_code} {r.text}")
        check("chat, messages and legacy rows all rolled back", snapshot(u) == snap and n_null(u) == 1)
    finally:
        sql("DROP TRIGGER IF EXISTS crud_test_boom ON agent_chats")
        sql("DROP FUNCTION IF EXISTS crud_test_boom()")


def t_open_sockets(client):
    print("== hazard 2: open socket, chat deleted on another device")
    u = User("cr_ws")
    a, b = new_chat(u, "A"), new_chat(u, "B")
    sql("UPDATE agent_chats SET last_message_at = NOW() - INTERVAL '1 day' WHERE _id=%s", (b,))
    with client.websocket_connect(f"{u.ws}?chat_id={a}", headers=u.h) as ws:
        fr = say(ws, "one", chat_id=a)
        check("normal send tagged", fr.get("role") == "assistant" and fr.get("chat_id") == a, str(fr))
        client.delete(f"{u.base}/chats/{a}", headers=u.h)
        calls = len(CALLS)
        for _ in range(2):
            fr = say(ws, "two", chat_id=a)
            check("explicit send to deleted chat -> chat_not_found", gone(fr, a), str(fr))
        check("model not called, nothing saved or re-targeted",
              len(CALLS) == calls and n_msgs(u) == 0 and n_chats(u) == 1)
        fr = say(ws, "switch", chat_id=b)
        check("same socket still usable for another chat", fr.get("role") == "assistant" and fr.get("chat_id") == b, str(fr))

    print("== hazard 4: legacy client (no chat_id) after its chat is deleted")
    c = new_chat(u, "C")
    with client.websocket_connect(f"{u.ws}?chat_id={c}", headers=u.h) as ws:
        client.delete(f"{u.base}/chats/{c}", headers=u.h)
        fr = say(ws, "implicit")
        check("re-pointed to remaining chat, frame untagged",
              fr.get("role") == "assistant" and fr.get("chat_id") == "" and n_msgs(u, b) == 4, str(fr))
        client.delete(f"{u.base}/chats/{b}", headers=u.h)
        check("no chats left", n_chats(u) == 0)
        fr = say(ws, "after all deleted")
        check("send with no chats creates exactly one via first-send",
              fr.get("role") == "assistant" and fr.get("chat_id") == "" and n_chats(u) == 1 and n_msgs(u) == 2, str(fr))
        say(ws, "again")
        check("next send reuses it", n_chats(u) == 1 and n_msgs(u) == 4)

    # No chat_id at connect with chats present: default preferred, then most recent.
    d = User("cr_ws_dflt")
    sql("INSERT INTO agent_chats (_id, user_id, agent_id, last_message_at) VALUES (%s,%s,%s,'2026-01-01')",
        (d.default, d.id, d.agent))
    recent = new_chat(d, "recent")
    with client.websocket_connect(d.ws, headers=d.h) as ws:
        fr = say(ws, "hi")
        check("no chat_id -> default chat, tagged", fr.get("chat_id") == d.default, str(fr))
        client.delete(f"{d.base}/chats/{d.default}", headers=d.h)
        fr = say(ws, "hi again")
        check("default deleted -> most recent chat, untagged",
              fr.get("role") == "assistant" and fr.get("chat_id") == "" and n_msgs(d, recent) == 2, str(fr))
    check("default not recreated", not exists(d.default))

    print("== empty state socket + verse Ask AI creates nothing")
    e = User("cr_ws_empty")
    with client.websocket_connect(e.ws, headers=e.h) as ws:
        check("connect creates nothing", n_chats(e) == 0)
        fr = say(ws, "what?", verse_context=VERSE)
        check("verse reply ephemeral",
              fr.get("role") == "assistant" and fr.get("ephemeral") is True and fr.get("chat_id") == "", str(fr))
        check("verse creates and saves nothing", n_chats(e) == 0 and n_msgs(e) == 0)
        fr = say(ws, "ghost", chat_id=str(uuid.uuid4()))
        check("explicit unknown id never creates a chat",
              fr.get("code") == "chat_not_found" and n_chats(e) == 0, str(fr))
    cur = new_chat(e, "v")
    with client.websocket_connect(f"{e.ws}?chat_id={cur}", headers=e.h) as ws:
        client.delete(f"{e.base}/chats/{cur}", headers=e.h)
        fr = say(ws, "still?", verse_context=VERSE)
        check("verse still works after the socket's chat is deleted",
              fr.get("role") == "assistant" and fr.get("ephemeral") is True and n_chats(e) == 0, str(fr))

    # Started empty (frames untagged), then names the chat it created, which is deleted.
    g = User("cr_ws_named")
    with client.websocket_connect(g.ws, headers=g.h) as ws:
        say(ws, "first")
        made = listed(client, g)[0]["id"]
        fr = say(ws, "tagged", chat_id=made)
        check("explicit send on an empty-start socket is tagged", fr.get("chat_id") == made, str(fr))
        client.delete(f"{g.base}/chats/{made}", headers=g.h)
        fr = say(ws, "explicit gone", chat_id=made)
        check("explicit gone frame carries that id even on an untagged socket", gone(fr, made), str(fr))
        check("explicit gone never creates or re-targets", n_chats(g) == 0 and n_msgs(g) == 0)

    print("== first send with no chat respects the cap")
    f = User("cr_ws_cap")
    side = str(uuid.uuid4())
    sql("INSERT INTO agents (_id, user_id, role, name, enabled) VALUES (%s,%s,'r','x',true)", (side, f.id))
    sql("INSERT INTO agent_chats (user_id, agent_id) SELECT %s,%s FROM generate_series(1,%s)",
        (f.id, side, get_agent_chats_config().max_chats_per_agent))
    calls = len(CALLS)
    with client.websocket_connect(f.ws, headers=f.h) as ws:
        for _ in range(2):
            fr = say(ws, "over cap")
            check("chat_limit frame, socket stays open",
                  fr.get("role") == "error" and fr.get("code") == "chat_limit" and fr.get("chat_id") == "", str(fr))
    check("nothing created, saved or sent to model", len(CALLS) == calls and n_msgs(f) == 0
          and n_chats(f) == get_agent_chats_config().max_chats_per_agent)


def t_in_flight(client):
    print("== hazard 3: deletion during an in-flight reply")
    u = User("cr_fly")
    other = new_chat(u, "other")
    add_msg(u, other, "untouched")
    for label, explicit in (("explicit", True), ("implicit", False)):
        a = new_chat(u, "A")
        with client.websocket_connect(f"{u.ws}?chat_id={a}", headers=u.h) as ws:
            HOOKS.append(lambda cid=a: delete_now(u, cid))
            fr = say(ws, "mid", **({"chat_id": a} if explicit else {}))
            check(f"{label}: reply dropped with chat_not_found", gone(fr, a), str(fr))
            check(f"{label}: nothing written anywhere", n_msgs(u) == 1 and n_null(u) == 0 and not exists(a))
            fr = say(ws, "next", chat_id=other)
            check(f"{label}: socket survives", fr.get("role") == "assistant", str(fr))
        sql("DELETE FROM agent_messages WHERE chat_id=%s AND content <> 'untouched'", (other,))

    # Deleted between the existence check and the insert: only the FK catches it.
    real = AgentManager.save_agent_message
    for label, turn in (("user turn", "user"), ("assistant turn", "assistant")):
        a = new_chat(u, "race")

        def racy(self, msg, cid=a, which=turn):
            if msg.chat_id == cid and msg.title == which:
                sql("DELETE FROM agent_chats WHERE _id=%s", (cid,))
            return real(self, msg)

        with client.websocket_connect(f"{u.ws}?chat_id={a}", headers=u.h) as ws:
            AgentManager.save_agent_message = racy
            try:
                fr = say(ws, "race", chat_id=a)
            finally:
                AgentManager.save_agent_message = real
            check(f"FK race on {label}: chat_not_found", gone(fr, a), str(fr))
            check(f"FK race on {label}: nothing written", n_msgs(u) == 1 and n_null(u) == 0)
            fr = say(ws, "next", chat_id=other)
            check(f"FK race on {label}: socket and connection healthy", fr.get("role") == "assistant", str(fr))
        sql("DELETE FROM agent_messages WHERE chat_id=%s AND content <> 'untouched'", (other,))

    # A save failure for a chat that still exists is NOT reported as deleted.
    def broken(self, msg):
        raise SaveFailedError()

    with client.websocket_connect(f"{u.ws}?chat_id={other}", headers=u.h) as ws:
        AgentManager.save_agent_message = broken
        try:
            ws.send_json({"content": "x", "chat_id": other})
            try:
                fr = ws.receive_json()
            except WebSocketDisconnect:
                fr = {}
        finally:
            AgentManager.save_agent_message = real
    check("unrelated save failure is not masked as chat_not_found", fr.get("code") != "chat_not_found", str(fr))

    print("== hazard 3: background summary refresh for a deleted chat")
    s = User("cr_sum")
    keep = new_chat(s, "keep")
    for deleted_when in ("before", "during"):
        cid = new_chat(s, "sum")
        sql("INSERT INTO agent_messages (title, agent_id, user_id, chat_id, timestamp, content) "
            "SELECT 'user', %s, %s, %s, TIMESTAMPTZ '2026-01-01' + g * INTERVAL '1 second', 'm' "
            "FROM generate_series(1, 100) g", (s.agent, s.id, cid))
        if deleted_when == "before":
            delete_now(s, cid)
        seen = []

        def summarize(prev, turns, cid=cid):
            seen.append(1)
            delete_now(s, cid)
            return "summary text"

        m = AgentManager(s.id)
        try:
            ok = agent_memory.refresh_summary(m, s.agent, cid, summarize)
        finally:
            m.close()
        check(f"deleted {deleted_when} refresh: returns False", ok is False, str(ok))
        check(f"deleted {deleted_when} refresh: summarizer {'not ' if deleted_when == 'before' else ''}reached",
              len(seen) == (0 if deleted_when == "before" else 1), str(seen))
        check(f"deleted {deleted_when} refresh: nothing written",
              not exists(cid) and n_msgs(s) == 0
              and sql("SELECT summary FROM agent_chats WHERE _id=%s", (keep,))[0][0] is None)


class Capture(logging.Handler):
    def __init__(self):
        super().__init__(level=logging.DEBUG)
        self.lines = []

    def emit(self, record):
        self.lines.append(record.getMessage())


def t_logs(client):
    print("== logs carry ids only")
    u = User("cr_log")
    cid = new_chat(u, "SECRET-OLD-TITLE")
    add_msg(u, cid, "SECRET-CONTENT")
    cap = Capture()
    root = logging.getLogger()
    old = root.level
    root.addHandler(cap)
    root.setLevel(logging.DEBUG)
    try:
        client.patch(f"{u.base}/chats/{cid}", headers=u.h, json={"title": "SECRET-NEW-TITLE"})
        client.patch(f"{u.base}/chats/{cid}", headers=u.h, json={"title": "SECRET-LONG" * 20})
        client.delete(f"{u.base}/chats/{cid}", headers=u.h)
    finally:
        root.removeHandler(cap)
        root.setLevel(old)
    text = "\n".join(cap.lines)
    check("rename and delete logged with chat id",
          f"AGENT_CHAT_RENAME user={u.id} chat={cid}" in text and f"AGENT_CHAT_DELETE user={u.id} chat={cid}" in text,
          text[-600:])
    check("no title or content in logs", "SECRET" not in text, text[-600:])


def main():
    T.require_scratch_db()
    try:
        with TestClient(main_module.app) as client:
            set_flag(content_store.WRITE_FLAG, "off", "test")
            t_rename(client, enc=False)
            t_delete(client)
            t_idor(client)
            t_flag_off(client)
            t_default_chat(client)
            t_failed_writes(client)
            t_open_sockets(client)
            t_in_flight(client)
            t_logs(client)
            set_flag(content_store.WRITE_FLAG, "on", "test")
            t_rename(client, enc=True)
            t_default_chat(client)
    except Exception as e:  # noqa: BLE001
        import traceback
        traceback.print_exc()
        check("suite ran to completion", False, repr(e))
    finally:
        for uid in USERS:
            sql("DELETE FROM agents WHERE user_id=%s", (uid,))
    T.finish((FLAG, "agent_chats", content_store.WRITE_FLAG))


if __name__ == "__main__":
    main()
