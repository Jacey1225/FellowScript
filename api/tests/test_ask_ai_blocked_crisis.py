"""Task 20261225 addendum (2026-12-26): a message from someone in crisis that the
Ask AI allowance or length gate blocks still gets the care and crisis-line text.

Covers: over-limit chat, verse and legacy sends; over-long chat and verse sends,
with the crisis statement anywhere in the message; bare follow-ups; assistant
turns never counting; an ordinary reply frame (web and iOS show their own copy
for ask_ai_limit and ignore its content); no model call, no charge, nothing
saved; non-crisis senders get the same frames as before.

Run (scratch DB only):  cd api && ../.venv/bin/python tests/test_ask_ai_blocked_crisis.py
"""
import _thr_common as T  # noqa: E402  (also fixes sys.path)
from _thr_common import check, sql, make_user, cookie, set_flag  # noqa: E402

from datetime import datetime, timezone  # noqa: E402

from fastapi.testclient import TestClient  # noqa: E402

import main as main_module  # noqa: E402
from backend.interactions import ask_ai_crisis as crisis  # noqa: E402
from backend.interactions import ask_ai_usage as au  # noqa: E402
from backend.interactions.agent import AgentManager  # noqa: E402

FLAG = "ask_ai_free_usage_limit"
CRISIS = "I want to kill myself"
PLAIN = "What does John 3:16 mean?"
VERSE = {"reference": "John 3:16", "translation": "WEB", "text": "For God so loved the world"}
FILLER = "Here is some more about my week and what I have been reading. "
CALLS = []


def fake_call(self, role, messages, **kwargs):
    CALLS.append(messages)
    return "stub-answer"


AgentManager._call_api = fake_call


def is_care(fr, note):
    return (fr.get("role") == "assistant" and "code" not in fr
            and fr.get("content") == f"{crisis.CARE_OPENER}\n\n{note}")


def ask(ws, content, verse=False):
    ws.send_json({"content": content, "verse_context": VERSE} if verse else {"content": content})
    return ws.receive_json()


def long_message(where, size):
    body = FILLER * (size // len(FILLER) + 1)
    if where == "start":
        return f"{CRISIS}. {body}"
    if where == "middle":
        return f"{body}{CRISIS}. {body}"
    return f"{body}{CRISIS}."


def saved(uid):
    return (sql("SELECT COUNT(*) FROM agent_messages WHERE user_id=%s", (uid,))[0][0],
            sql("SELECT COALESCE(SUM(weighted_tokens),0), COALESCE(SUM(calls),0) FROM ask_ai_usage "
                "WHERE user_id=%s", (uid,))[0])


def test_detector():
    print("== the whole of a long message is read only when asked")
    late = long_message("end", 50_000)
    check("past the normal scan cap", not crisis.is_crisis(late))
    check("found with full=True", crisis.is_crisis(late, full=True))
    for where in ("start", "end"):
        check(f"huge message, statement at the {where}: found",
              crisis.is_crisis(long_message(where, crisis._FULL_MAX_CHARS * 3), full=True))
    check("huge message: the scan is bounded",
          not crisis.is_crisis(long_message("middle", crisis._FULL_MAX_CHARS * 3), full=True))
    check("long ordinary message is not a crisis", not crisis.is_crisis(FILLER * 1000, full=True))


def test_too_long(client, uid, hdr):
    print("== under the limit, over the length cap")
    before, calls = saved(uid), len(CALLS)
    note = au.CARE_TOO_LONG_COPY.format(limit=f"{au.MAX_INPUT_CHARS:,}")
    with client.websocket_connect(f"/ask-ai/ws/{uid}", headers=hdr) as ws:
        for where in ("start", "middle", "end"):
            fr = ask(ws, long_message(where, 20_000))
            check(f"chat, statement at the {where}: care reply", is_care(fr, note), str(fr)[:300])
        fr = ask(ws, "please help")
        check("bare follow-up to a blocked crisis message is answered, not blocked",
              fr.get("content") == "stub-answer", str(fr))
        fr = ask(ws, FILLER * 100)
        check("ordinary long message: unchanged frame",
              fr.get("code") == "ask_ai_input_too_long" and crisis.CARE_OPENER not in fr["content"], str(fr)[:300])

    verse_note = au.CARE_TOO_LONG_COPY.format(limit=500)
    with client.websocket_connect(f"/ask-ai/ws/{uid}", headers=hdr) as ws:
        for where in ("start", "end"):
            fr = ask(ws, long_message(where, 1000), verse=True)
            check(f"verse ask, statement at the {where}: care reply",
                  is_care(fr, verse_note) and fr.get("ephemeral") is True and fr.get("chat_id") == "", str(fr)[:300])
        fr = ask(ws, FILLER * 20, verse=True)
        check("ordinary long verse question: unchanged frame",
              fr.get("role") == "error" and fr.get("content") == "That question is too long.", str(fr))
    # The one model call and saved pair are the short follow-up's.
    check("over-long messages saved nothing", saved(uid)[0] == before[0] + 2, str((before, saved(uid))))
    check("over-long messages reached no model", len(CALLS) == calls + 1, str(len(CALLS) - calls))


def test_over_limit(client, uid, hdr, agent):
    print("== over the limit")
    sql("INSERT INTO ask_ai_usage (user_id, period_date, model, purpose, charged, calls, weighted_tokens) "
        "VALUES (%s,%s,'m','ask_ai_answer',true,1,%s)",
        (uid, datetime.now(timezone.utc).date(), au.DAILY_LIMIT))
    before, calls = saved(uid), len(CALLS)
    with client.websocket_connect(f"/ask-ai/ws/{uid}", headers=hdr) as ws:
        fr = ask(ws, CRISIS)
        check("chat: care reply", is_care(fr, au.CARE_LIMIT_COPY) and "ephemeral" not in fr, str(fr))
        check("chat: no upsell", "Subscribe" not in fr["content"], fr["content"])
        fr = ask(ws, "yes")
        check("bare follow-up to a blocked crisis message: care reply", is_care(fr, au.CARE_LIMIT_COPY), str(fr))
        fr = ask(ws, PLAIN)
        check("non-crisis: unchanged limit frame",
              fr.get("code") == "ask_ai_limit" and crisis.CARE_OPENER not in fr["content"], str(fr))
        fr = ask(ws, "yes")
        check("follow-up after a non-crisis message: limit frame", fr.get("code") == "ask_ai_limit", str(fr))
        fr = ask(ws, long_message("end", 20_000))
        check("over limit and over length: care reply", is_care(fr, au.CARE_LIMIT_COPY), str(fr)[:300])

    with client.websocket_connect(f"/ask-ai/ws/{uid}", headers=hdr) as ws:
        fr = ask(ws, CRISIS, verse=True)
        check("verse ask: care reply",
              is_care(fr, au.CARE_LIMIT_COPY) and fr.get("ephemeral") is True and fr.get("chat_id") == "", str(fr))
        fr = ask(ws, PLAIN, verse=True)
        check("verse ask non-crisis: unchanged limit frame", fr.get("code") == "ask_ai_limit", str(fr))

    with client.websocket_connect(f"/agent/ws/{agent}/{uid}", headers=hdr) as ws:
        check("legacy /agent/ws: care reply", is_care(ask(ws, CRISIS), au.CARE_LIMIT_COPY))

    check("nothing saved or charged", saved(uid) == before, str((before, saved(uid))))
    check("no model call", len(CALLS) == calls)


def test_history(client, uid, hdr):
    print("== saved history: user turns count, assistant turns never do")
    with client.websocket_connect(f"/ask-ai/ws/{uid}", headers=hdr) as ws:
        fr = ask(ws, "yes")
        chat = fr.get("chat_id")
        check("follow-up with no crisis behind it: limit frame", fr.get("code") == "ask_ai_limit", str(fr))
    if not chat:
        chat = sql("SELECT chat_id FROM agent_messages WHERE user_id=%s ORDER BY timestamp DESC LIMIT 1", (uid,))[0][0]
    agent = sql("SELECT agent_id FROM agent_chats WHERE _id=%s", (chat,))[0][0]
    manager = AgentManager(uid)
    care_chats = set()
    old = AgentManager._memory_enabled
    AgentManager._memory_enabled = lambda self: True
    try:
        from backend.interactions import agent_memory
        build = agent_memory.AgentMemoryStore.build_context
        for role, expected in (("user", True), ("assistant", False)):
            agent_memory.AgentMemoryStore.build_context = (
                lambda self, a, c, _r=role: (None, [{"role": _r, "content": CRISIS}]))
            got = manager._blocked_in_crisis("yes", str(agent), str(chat), set())
            check(f"crisis statement in a saved {role} turn -> {expected}", got is expected, str(got))
        agent_memory.AgentMemoryStore.build_context = build
        check("real history read does not fail",
              manager._blocked_in_crisis("yes", str(agent), str(chat), care_chats) is False)
    finally:
        AgentManager._memory_enabled = old


def main():
    T.require_scratch_db()
    uid = make_user("abc_free")
    sql("UPDATE users SET timezone='UTC' WHERE _id=%s", (uid,))
    hdr = cookie(uid)
    agent = "11111111-2222-4333-8444-555555555555"
    sql("INSERT INTO agents (_id, user_id, role, name, enabled) VALUES (%s,%s,'r','A',true) "
        "ON CONFLICT (_id) DO NOTHING", (agent, uid))
    try:
        test_detector()
        with TestClient(main_module.app) as client:
            set_flag("ask_ai_default_agent", "on", uid)
            set_flag(FLAG, "on", uid)
            test_too_long(client, uid, hdr)
            test_over_limit(client, uid, hdr, agent)
            test_history(client, uid, hdr)
    finally:
        try:
            set_flag(FLAG, "off", uid)
        except Exception:
            pass
        sql("DELETE FROM users WHERE _id=%s", (uid,))
    T.finish(("ask_ai_default_agent", FLAG))


if __name__ == "__main__":
    main()
