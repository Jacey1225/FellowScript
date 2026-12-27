"""Task 20261209-ask-ai-free-usage-limit: shared metered OpenRouter client, the
per-user Ask AI usage ledger and the free allowance gate.

Covers (acceptance criteria in the task's intake spec):
  1. No direct OpenRouter POST outside openrouter_client.py (source scan).
  2. Usage parsing: real counts, conservative estimate when usage is missing,
     zero or malformed (never zero); unknown purpose raises before any request;
     401/403 -> OpenRouterAuthError, other HTTP errors raise, nothing recorded.
  3. Ledger: chat_completion records real token counts, weighted tokens and
     cost against the user; atomic upsert under concurrency loses no charge;
     memory summary is charged at the summary model's weight; heartbeat,
     session-summary and debug purposes are exempt (charged=false) and the
     heartbeat create/update/commit routes stay 403 for a free user while
     agent_events == 0 (no model call).
  4. Allowance math: daily and monthly binding, rows dated "tomorrow" (a
     timezone switch west) still count, uncharged rows don't, local-midnight
     reset in the user's timezone with UTC fallback for an invalid zone.
  5. Subscribed statuses (active, trialing, grace, group member, admin comp)
     are unlimited and never charged; lapsed beyond grace and the free plan
     count as free.
  6. WS gate with flag on: free user blocked on the /ask-ai/ws chat turn, the
     verse ask and legacy /agent/ws, before the model call and before the turn
     is saved; reconnecting doesn't reset; subscribed user over the same usage
     is answered; lookup failure fails closed; free-only input cap.
  7. Flag off: the same over-limit free user is answered as before (metering
     still records).
  8. Limit frame shape and copy (iOS "too many|slow down|rate" rule; this
     also pins the module-level assert, which python -O strips).
  9. GET /subscriptions/user/{id}/usage: additive "ask_ai" key, existing keys
     unchanged, unlimited for subscribed, other user's id refused.
 10. Retention prune, cascade on user delete, strict free_limits loader.

Run (scratch DB only):  cd api && ../.venv/bin/python tests/test_ask_ai_free_usage_limit.py
"""
import _thr_common as T  # noqa: E402  (also fixes sys.path)
from _thr_common import check, sql, make_user, cookie, set_flag  # noqa: E402

import json  # noqa: E402
import os  # noqa: E402
import re  # noqa: E402
import tempfile  # noqa: E402
import threading  # noqa: E402
import uuid  # noqa: E402
from datetime import date, datetime, timedelta, timezone  # noqa: E402
from pathlib import Path  # noqa: E402
from zoneinfo import ZoneInfo  # noqa: E402

import requests  # noqa: E402
from fastapi.testclient import TestClient  # noqa: E402
from starlette.websockets import WebSocketDisconnect  # noqa: E402

import main as main_module  # noqa: E402
from backend.interactions import ask_ai_usage as au  # noqa: E402
from backend.interactions import openrouter_client as orc  # noqa: E402
from backend.interactions.agent import AgentManager, MODELNAME  # noqa: E402
from backend.interactions.agent_memory_config import get_agent_memory_config  # noqa: E402
from backend.subscription.limits import LimitsManager  # noqa: E402
from schemas import subscription as sub_schema  # noqa: E402

API_DIR = Path(__file__).resolve().parents[1]
IOS_RATE_RE = re.compile(r"too many|slow down|rate", re.IGNORECASE)  # VerseAskViewModel.swift rule
FLAG = "ask_ai_free_usage_limit"
AGENTS, SUBS = [], []

# ── Fake OpenRouter transport (patched on the shared requests module) ────────
POSTS = []
NEXT = {"usage": {"prompt_tokens": 1000, "completion_tokens": 500}, "status": 200, "content": "stub-answer"}


class _Resp:
    def __init__(self, status, payload):
        self.status_code = status
        self._payload = payload

    def raise_for_status(self):
        if self.status_code >= 400:
            raise requests.HTTPError(f"HTTP {self.status_code}")

    def json(self):
        return self._payload


def fake_post(url, headers=None, json=None, timeout=None):  # noqa: A002
    POSTS.append({"url": url, "body": json, "timeout": timeout})
    payload = {"choices": [{"message": {"content": NEXT["content"]}}]}
    if NEXT["usage"] is not None:
        payload["usage"] = NEXT["usage"]
    return _Resp(NEXT["status"], payload)


_ORIG_POST = requests.post
requests.post = fake_post


def set_next(usage=..., status=200, content="stub-answer"):
    NEXT["usage"] = {"prompt_tokens": 1000, "completion_tokens": 500} if usage is ... else usage
    NEXT["status"] = status
    NEXT["content"] = content


# ── Helpers ──────────────────────────────────────────────────────────────────
def ledger(uid, **where):
    clause = " AND ".join(f"{k} = %s" for k in where)
    q = ("SELECT purpose, model, charged, calls, prompt_tokens, completion_tokens, weighted_tokens, "
         "cost_microusd, period_date FROM ask_ai_usage WHERE user_id = %s" + (f" AND {clause}" if clause else "")
         + " ORDER BY purpose, model, charged")
    return sql(q, (uid, *where.values()))


def seed(uid, weighted, day, charged=True, purpose="ask_ai_answer", model="deepseek/deepseek-chat"):
    sql("INSERT INTO ask_ai_usage (user_id, period_date, model, purpose, charged, calls, weighted_tokens) "
        "VALUES (%s,%s,%s,%s,%s,1,%s) ON CONFLICT (user_id, period_date, model, purpose, charged) "
        "DO UPDATE SET weighted_tokens = ask_ai_usage.weighted_tokens + EXCLUDED.weighted_tokens",
        (uid, day, model, purpose, charged, weighted))


def clear_ledger(uid):
    sql("DELETE FROM ask_ai_usage WHERE user_id = %s", (uid,))


def local_today(uid):
    tz = sql("SELECT timezone FROM users WHERE _id=%s", (uid,))[0][0]
    return datetime.now(timezone.utc).astimezone(au._zone(tz)).date()


def make_sub(owner, plan_type="individual", status="active", period_end=None, provider="stripe", member=None):
    sid = str(uuid.uuid4())
    sql("INSERT INTO subscriptions (_id, user_id, plan_type, provider, status, price_cents, max_members, "
        "current_period_end) VALUES (%s,%s,%s,%s,%s,500,1,%s)",
        (sid, owner, plan_type, provider, status, period_end))
    sql("UPDATE users SET subscription_id=%s WHERE _id=%s", (sid, member or owner))
    SUBS.append(sid)
    return sid


def make_agent(uid):
    aid = str(uuid.uuid4())
    sql("INSERT INTO agents (_id, user_id, role, name, enabled) VALUES (%s,%s,'r','A',true)", (aid, uid))
    AGENTS.append(aid)
    return aid


def msg_count(uid):
    return sql("SELECT COUNT(*) FROM agent_messages WHERE user_id=%s", (uid,))[0][0]


def ws_one(client, url, hdr, frame):
    with client.websocket_connect(url, headers=hdr) as ws:
        ws.send_json(frame)
        return ws.receive_json()


VERSE = {"reference": "John 3:16", "translation": "WEB", "text": "For God so loved the world"}
LIMIT_KEYS = {"role", "code", "content", "resource", "allowed", "unlimited", "used", "limit", "remaining",
              "resets_at", "period", "agent_id", "chat_id", "timestamp"}


# ── 1. Source scan ───────────────────────────────────────────────────────────
def test_single_client():
    print("== every OpenRouter request goes through openrouter_client")
    client_path = API_DIR / "backend" / "interactions" / "openrouter_client.py"
    offenders_url, offenders_post = [], []
    post_baseurl = re.compile(r"requests\.post\(\s*BASEURL")
    for p in API_DIR.rglob("*.py"):
        if "tests" in p.relative_to(API_DIR).parts or p == client_path or "__pycache__" in p.parts:
            continue
        text = p.read_text(encoding="utf-8", errors="replace")
        if "openrouter.ai" in text:
            offenders_url.append(str(p.relative_to(API_DIR)))
        if post_baseurl.search(text):
            offenders_post.append(str(p.relative_to(API_DIR)))
    check("no other module holds the OpenRouter URL", not offenders_url, offenders_url)
    check("no requests.post(BASEURL ...) outside the client", not offenders_post, offenders_post)
    client_src = client_path.read_text()
    check("client is the one place that posts to BASEURL", len(post_baseurl.findall(client_src)) == 1)
    # Re-export identity: agent.BASEURL/HEADERS are the client's objects, not copies.
    from backend.interactions import agent as agent_mod
    check("agent.HEADERS is openrouter_client.HEADERS (same dict)", agent_mod.HEADERS is orc.HEADERS)


# ── 2. Parsing / errors (no DB writes) ───────────────────────────────────────
def test_parsing_and_errors():
    print("== usage parsing and the conservative estimate")
    msgs = [{"role": "user", "content": "x" * 300}]
    u = orc.parse_usage({"usage": {"prompt_tokens": 12, "completion_tokens": 34}}, msgs, 2048)
    check("real usage used as-is", (u.prompt_tokens, u.completion_tokens, u.estimated) == (12, 34, False), u)
    for label, data in [("missing usage", {}), ("usage null", {"usage": None}),
                        ("zero usage", {"usage": {"prompt_tokens": 0, "completion_tokens": 0}}),
                        ("negative", {"usage": {"prompt_tokens": -5, "completion_tokens": 10}}),
                        ("string tokens", {"usage": {"prompt_tokens": "100", "completion_tokens": 10}}),
                        ("bool tokens", {"usage": {"prompt_tokens": True, "completion_tokens": 10}}),
                        ("not a dict", "garbage")]:
        e = orc.parse_usage(data, msgs, 2048)
        check(f"{label} -> estimate chars/3 + max_tokens, flagged estimated",
              (e.prompt_tokens, e.completion_tokens, e.estimated) == (100, 2048, True), e)
    e = orc.parse_usage({}, [{"role": "user", "content": ""}], 0)
    check("estimate never zero even for empty input and max_tokens 0",
          e.prompt_tokens >= 1 and e.completion_tokens >= 1, e)

    print("== weights and cost")
    check("deepseek is the 1:1 baseline", orc.weighted_tokens(MODELNAME, 1000, 500) == 1500)
    summ = get_agent_memory_config().summary_model
    w = orc.weighted_tokens(summ, 6000, 800)
    check("summary model is much cheaper than baseline", 0 < w < 6800 * 0.25, w)
    check("unpriced model charged at the highest weights (never less than baseline)",
          orc.weighted_tokens("some/unpriced-model", 1000, 500) >= 1500)
    check("weighted is at least 1", orc.weighted_tokens(MODELNAME, 0, 0) == 1)
    check("cost_microusd deepseek 1M in = 320000", orc.cost_microusd(MODELNAME, 1_000_000, 0) == 320000)

    print("== closed purpose set")
    n = len(POSTS)
    try:
        orc.chat_completion(MODELNAME, msgs, 10, 5, user_id=None, purpose="sneaky_new_caller")
        raised = False
    except ValueError:
        raised = True
    check("unknown purpose raises ValueError", raised)
    check("unknown purpose sent no request", len(POSTS) == n)
    try:
        with orc.metered_purpose("nope"):
            pass
        raised = False
    except ValueError:
        raised = True
    check("metered_purpose rejects unknown purpose", raised)
    try:
        orc.chat_completion(MODELNAME, msgs, 10, 5, user_id=None, purpose=orc.PURPOSE_DEBUG,
                            extra_body={"model": "other"})
        raised = False
    except ValueError:
        raised = True
    check("extra_body cannot override model/messages/max_tokens", raised and len(POSTS) == n)
    check("default _call_api purpose is ask_ai_answer (charged)", orc.current_purpose() == orc.PURPOSE_ANSWER)
    check("agent_events == 0 pinned (scheduled devotions paid-only)", sub_schema.FREE_LIMITS["agent_events"] == 0)
    check("heartbeat purposes exempt while agent_events == 0",
          orc.HEARTBEAT_PURPOSES <= orc.EXEMPT_PURPOSES and not (orc.HEARTBEAT_PURPOSES & orc.CHARGED_PURPOSES))
    check("ask_ai purposes charged",
          {"ask_ai_answer", "ask_ai_memory_summary", "ask_ai_verify", "ask_ai_classify", "ask_ai_search",
           "ask_ai_lookup"}
          <= orc.CHARGED_PURPOSES)
    check("session_summary and debug exempt", {"session_summary", "debug"} <= orc.EXEMPT_PURPOSES)


def test_http_failures(uid):
    print("== HTTP failures raise exactly as before and record nothing")
    clear_ledger(uid)
    for status, exc in ((401, orc.OpenRouterAuthError), (403, orc.OpenRouterAuthError),
                        (500, requests.HTTPError), (429, requests.HTTPError)):
        set_next(status=status)
        try:
            orc.chat_completion(MODELNAME, [{"role": "user", "content": "q"}], 10, 5,
                                user_id=uid, purpose=orc.PURPOSE_ANSWER)
            got = None
        except Exception as e:  # noqa: BLE001
            got = e
        check(f"HTTP {status} raises {exc.__name__}", isinstance(got, exc), repr(got))
        check(f"HTTP {status} auth error message has no key value",
              got is not None and "Bearer" not in str(got))
    set_next()
    check("failed calls recorded nothing", not ledger(uid))
    # A response with no choices still raises (no fabricated empty string).
    NEXT["content"] = None

    def no_choices(url, headers=None, json=None, timeout=None):  # noqa: A002
        return _Resp(200, {"usage": {"prompt_tokens": 1, "completion_tokens": 1}})
    requests.post = no_choices
    try:
        orc.chat_completion(MODELNAME, [{"role": "user", "content": "q"}], 10, 5, user_id=uid,
                            purpose=orc.PURPOSE_ANSWER)
        raised = False
    except (KeyError, IndexError, TypeError):
        raised = True
    requests.post = fake_post
    set_next()
    check("response without choices raises, never returns ''", raised)


# ── 3. Ledger recording ──────────────────────────────────────────────────────
def test_recording(free, paid):
    print("== chat_completion records real usage against the user")
    clear_ledger(free)
    set_next(usage={"prompt_tokens": 1200, "completion_tokens": 300})
    r = orc.chat_completion(MODELNAME, [{"role": "user", "content": "hi"}], 2048, 60,
                            user_id=free, purpose=orc.PURPOSE_ANSWER)
    check("content returned", r.content == "stub-answer")
    check("timeout and max_tokens passed through", POSTS[-1]["timeout"] == 60 and POSTS[-1]["body"]["max_tokens"] == 2048)
    rows = ledger(free)
    check("one ledger row", len(rows) == 1, rows)
    p, m, charged, calls, pt, ct, w, cost, day = rows[0]
    check("row: purpose/model/charged", (p, m, charged) == ("ask_ai_answer", MODELNAME, True), rows[0])
    check("row: real token counts", (calls, pt, ct, w) == (1, 1200, 300, 1500), rows[0])
    check("row: cost_microusd from config prices", cost == orc.cost_microusd(MODELNAME, 1200, 300), cost)
    check("row: period_date is the user's local day", day == local_today(free), (day, local_today(free)))
    check("no message content stored (no text columns beyond model/purpose)",
          {c for (c,) in sql("SELECT column_name FROM information_schema.columns WHERE table_name='ask_ai_usage'")}
          == {"user_id", "period_date", "model", "purpose", "charged", "calls", "prompt_tokens",
              "completion_tokens", "weighted_tokens", "cost_microusd", "updated_at"})

    print("== missing usage charges a conservative estimate, never zero")
    set_next(usage=None)
    orc.chat_completion(MODELNAME, [{"role": "user", "content": "y" * 90}], 2048, 60,
                        user_id=free, purpose=orc.PURPOSE_ANSWER)
    rows = ledger(free, purpose="ask_ai_answer")
    check("estimate added to the same aggregate row", rows[0][3] == 2 and rows[0][6] == 1500 + 30 + 2048, rows)
    set_next()

    print("== concurrent charges are not lost (atomic upsert)")
    clear_ledger(free)
    errors = []

    def worker():
        try:
            for _ in range(5):
                au.record_usage(free, purpose="ask_ai_answer", charged_purpose=True, model=MODELNAME,
                                prompt_tokens=10, completion_tokens=5, weighted_tokens=100, cost_microusd=1)
        except Exception as e:  # noqa: BLE001
            errors.append(repr(e))
    threads = [threading.Thread(target=worker) for _ in range(8)]
    [t.start() for t in threads]
    [t.join() for t in threads]
    rows = ledger(free)
    check("no errors under concurrency", not errors, errors[:2])
    check("40 calls, 4000 weighted after 8x5 concurrent charges",
          len(rows) == 1 and rows[0][3] == 40 and rows[0][6] == 4000, rows)

    print("== subscribed user: recorded, never charged")
    clear_ledger(paid)
    orc.chat_completion(MODELNAME, [{"role": "user", "content": "hi"}], 2048, 60,
                        user_id=paid, purpose=orc.PURPOSE_ANSWER)
    rows = ledger(paid)
    check("paid call recorded with charged=false", len(rows) == 1 and rows[0][2] is False, rows)

    print("== memory summary is charged at the summary model's weight")
    clear_ledger(free)
    set_next(usage={"prompt_tokens": 6000, "completion_tokens": 800})
    mgr = AgentManager(free)
    try:
        out = mgr._summarize_chat("prev", [{"role": "user", "content": "a"}, {"role": "assistant", "content": "b"}])
    finally:
        mgr.close()
    set_next()
    summ = get_agent_memory_config().summary_model
    rows = ledger(free)
    check("summary returned", out == "stub-answer")
    check("summary sent to the summary model", POSTS[-1]["body"]["model"] == summ, POSTS[-1]["body"]["model"])
    check("summary row: ask_ai_memory_summary, charged, weighted at summary weights",
          len(rows) == 1 and rows[0][0] == "ask_ai_memory_summary" and rows[0][2] is True
          and rows[0][6] == orc.weighted_tokens(summ, 6000, 800), rows)

    print("== heartbeat / session-summary / debug: recorded but exempt")
    clear_ledger(free)
    mgr = AgentManager(free)
    try:
        mgr._call_template_api("pray daily")
        mgr._call_timeline_api("timeline")
        with orc.metered_purpose(orc.PURPOSE_HEARTBEAT_NOTE):
            mgr._call_api("role", [{"role": "user", "content": "note"}])
        with orc.metered_purpose(orc.PURPOSE_SESSION_SUMMARY):
            mgr._call_api("role", [{"role": "user", "content": "summary"}])
        mgr._call_api("role", [{"role": "user", "content": "plain"}])  # default purpose after the blocks
    finally:
        mgr.close()
    got = {(r[0], r[2]) for r in ledger(free)}
    check("template/timeline/note/session rows exempt, plain _call_api charged", got == {
        ("heartbeat_template", False), ("heartbeat_timeline", False), ("heartbeat_note", False),
        ("session_summary", False), ("ask_ai_answer", True)}, got)
    check("metered_purpose resets after the block", orc.current_purpose() == orc.PURPOSE_ANSWER)

    clear_ledger(free)
    from backend.monitoring import debug_agent
    before = sql("SELECT COUNT(*) FROM ask_ai_usage")[0][0]
    out = debug_agent._call_debug_api("logs")
    check("debug call goes through client (purpose debug), no user row",
          out == "stub-answer" and POSTS[-1]["url"] == orc.BASEURL
          and sql("SELECT COUNT(*) FROM ask_ai_usage")[0][0] == before)

    print("== charge_fixed (trusted-sources search hook)")
    clear_ledger(free)
    orc.charge_fixed(free, orc.PURPOSE_SEARCH, au.SEARCH_WEIGHTED_TOKENS)
    rows = ledger(free)
    check("search charged as fixed weighted tokens",
          len(rows) == 1 and rows[0][:3] == ("ask_ai_search", "fixed", True)
          and rows[0][6] == au.SEARCH_WEIGHTED_TOKENS and rows[0][7] > 0, rows)
    for bad in (0, -1, True, 1.5):
        try:
            orc.charge_fixed(free, orc.PURPOSE_SEARCH, bad)
            raised = False
        except ValueError:
            raised = True
        check(f"charge_fixed rejects weighted={bad!r}", raised)
    for args in ((None, orc.PURPOSE_SEARCH, 10), (free, "unknown", 10)):
        try:
            orc.charge_fixed(*args)
            raised = False
        except ValueError:
            raised = True
        check(f"charge_fixed rejects {args[0] and 'unknown purpose' or 'missing user'}", raised)
    clear_ledger(free)


def test_ledger_write_failure_keeps_answer(free):
    print("== failed ledger write still returns the real answer (gate is the fail-closed point)")
    orig = au.record_usage

    def broken(*a, **k):
        raise RuntimeError("db down")
    au.record_usage = broken
    cap = T.LogCapture()
    import logging
    logging.getLogger("backend.interactions.openrouter_client").addHandler(cap)
    try:
        r = orc.chat_completion(MODELNAME, [{"role": "user", "content": "SECRET-PROMPT"}], 10, 5,
                                user_id=free, purpose=orc.PURPOSE_ANSWER)
    finally:
        au.record_usage = orig
        logging.getLogger("backend.interactions.openrouter_client").removeHandler(cap)
    msgs = [rec.getMessage() for rec in cap.records]
    check("real answer returned", r.content == "stub-answer")
    check("ASK_AI_USAGE_RECORD_FAILED logged", any("ASK_AI_USAGE_RECORD_FAILED" in m for m in msgs), msgs)
    check("log carries no prompt or error text", not any("SECRET-PROMPT" in m or "db down" in m for m in msgs), msgs)


# ── 4. Allowance math ────────────────────────────────────────────────────────
def test_allowance_math(free):
    print("== allowance: daily / monthly / timezone")
    D, M = au.DAILY_LIMIT, au.MONTHLY_LIMIT
    now = datetime(2026, 12, 15, 12, 0, tzinfo=timezone.utc)
    sql("UPDATE users SET timezone='UTC' WHERE _id=%s", (free,))
    clear_ledger(free)
    db = LimitsManager()
    try:
        a = au.compute_allowance(db, free, now=now)
        check("fresh free user allowed with full daily remaining",
              a.allowed and not a.unlimited and a.remaining == D and a.period == "day", a)
        seed(free, D - 1, date(2026, 12, 15))
        a = au.compute_allowance(db, free, now=now)
        check("1 token left -> still allowed (block at <= 0)", a.allowed and a.remaining == 1, a)
        seed(free, 1, date(2026, 12, 15))
        a = au.compute_allowance(db, free, now=now)
        check("daily used up -> blocked, period day", not a.allowed and a.remaining == 0 and a.period == "day"
              and a.used == D and a.limit == D, a)
        check("daily resets at next local midnight (UTC)",
              a.resets_at == datetime(2026, 12, 16, tzinfo=ZoneInfo("UTC")), a.resets_at)
        check("percent_used 100", a.percent_used == 100)
        seed(free, 5000, date(2026, 12, 15), charged=False)
        check("uncharged rows never count", au.compute_allowance(db, free, now=now).daily_used == D)

        clear_ledger(free)
        seed(free, D, date(2026, 12, 14))
        a = au.compute_allowance(db, free, now=now)
        check("yesterday's usage doesn't count today (daily reset)", a.allowed and a.daily_used == 0
              and a.monthly_used == D, a)

        clear_ledger(free)
        seed(free, D, date(2026, 12, 16))
        a = au.compute_allowance(db, free, now=now)
        check("rows dated after local today (switch west) still count today", not a.allowed and a.daily_used == D, a)

        clear_ledger(free)
        per_day = M // 10
        for i in range(10):
            seed(free, per_day, date(2026, 12, 1 + i))
        seed(free, 99999, date(2026, 11, 30))  # previous month: excluded
        a = au.compute_allowance(db, free, now=now)
        check("monthly ceiling reached -> blocked, period month", not a.allowed and a.period == "month"
              and a.monthly_used == M and a.daily_used == 0, a)
        check("monthly resets at the 1st of next month",
              a.resets_at == datetime(2027, 1, 1, tzinfo=ZoneInfo("UTC")), a.resets_at)
        check("monthly copy names the reset date", "January 1" in a.message(), a.message())

        print("== local midnight in the user's timezone")
        clear_ledger(free)
        sql("UPDATE users SET timezone='America/Los_Angeles' WHERE _id=%s", (free,))
        now_la = datetime(2026, 12, 15, 7, 0, tzinfo=timezone.utc)  # 23:00 on the 14th in LA
        seed(free, D, date(2026, 12, 14))
        a = au.compute_allowance(db, free, now=now_la)
        check("LA user at 23:00 local on the 14th: the 14th's usage binds", not a.allowed, a)
        check("resets at LA midnight (08:00 UTC on the 15th)",
              a.resets_at.astimezone(timezone.utc) == datetime(2026, 12, 15, 8, 0, tzinfo=timezone.utc), a.resets_at)
        check("daily copy shows local 12:00 AM with no UTC suffix",
              "12:00 AM." in a.message() and "UTC" not in a.message(), a.message())
        a2 = au.compute_allowance(db, free, now=datetime(2026, 12, 15, 9, 0, tzinfo=timezone.utc))
        check("after LA midnight the allowance is fresh", a2.allowed and a2.daily_used == 0, a2)

        print("== UTC fallback for an invalid/empty timezone")
        for bad in ("Not/AZone", ""):
            sql("UPDATE users SET timezone=%s WHERE _id=%s", (bad, free))
            a = au.compute_allowance(db, free, now=now_la)
            check(f"timezone {bad!r} -> UTC day (the 15th), so the 14th doesn't bind",
                  a.allowed and a.zone.key == "UTC", a)
        check("_zone(None) is UTC", au._zone(None).key == "UTC")
        sql("UPDATE users SET timezone='UTC' WHERE _id=%s", (free,))
        clear_ledger(free)
        seed(free, D, date(2026, 12, 15))
        msg = au.compute_allowance(db, free, now=now).message()
        check("UTC daily copy reads 12:00 AM UTC", "12:00 AM UTC" in msg, msg)
    finally:
        db.close()
        sql("UPDATE users SET timezone='UTC' WHERE _id=%s", (free,))
        clear_ledger(free)


# ── 5. Subscription statuses ─────────────────────────────────────────────────
def test_statuses(users):
    print("== subscribed statuses are unlimited; lapsed and free count as free")
    today = date.today()
    for label, uid, want_unlimited in users:
        clear_ledger(uid)
        seed(uid, au.MONTHLY_LIMIT * 2, today)
        seed(uid, au.MONTHLY_LIMIT * 2, today + timedelta(days=1))
        a = au.check_allowance(uid)
        if want_unlimited:
            check(f"{label}: allowed + unlimited despite huge usage", a.allowed and a.unlimited
                  and a.remaining is None and a.resets_at is None, a)
        else:
            check(f"{label}: counts as free -> blocked", not a.allowed and not a.unlimited, a)
        clear_ledger(uid)
        au.record_usage(uid, purpose="ask_ai_answer", charged_purpose=True, model=MODELNAME,
                        prompt_tokens=1, completion_tokens=1, weighted_tokens=2, cost_microusd=1)
        charged = ledger(uid)[0][2]
        check(f"{label}: recorded charged={not want_unlimited}", charged is (not want_unlimited), charged)
        clear_ledger(uid)


def test_lookup_failure_fails_closed(free):
    print("== plan/ledger lookup failure propagates from check_allowance")
    orig = LimitsManager.is_subscribed

    def boom(self, user_id):
        raise RuntimeError("plan lookup down")
    LimitsManager.is_subscribed = boom
    try:
        au.check_allowance(free)
        raised = False
    except RuntimeError:
        raised = True
    finally:
        LimitsManager.is_subscribed = orig
    check("check_allowance raises (caller fails closed)", raised)
    try:
        au.check_allowance("")
        raised = False
    except ValueError:
        raised = True
    check("check_allowance rejects empty user_id", raised)


# ── 6/7. WebSocket gate ──────────────────────────────────────────────────────
def test_ws(client, free, free_h, paid, paid_h, legacy_agent):
    print("== flag ON: under the limit a free chat turn is answered and charged")
    set_flag(FLAG, "on", free)
    clear_ledger(free)
    ws_one(client, f"/ask-ai/ws/{free}", free_h, {"content": "warm-up"})
    fr = ws_one(client, f"/ask-ai/ws/{free}", free_h, {"content": "hello"})
    check("answered", fr.get("role") == "assistant" and fr.get("content") == "stub-answer", fr)
    rows = ledger(free, purpose="ask_ai_answer")
    check("chat turns charged from usage (2 x 1500)", rows and rows[0][2] is True and rows[0][6] == 3000, rows)

    print("== daily limit used: chat turn, verse ask and legacy /agent/ws all blocked before the model")
    seed(free, au.DAILY_LIMIT, local_today(free))
    n_posts, n_msgs = len(POSTS), msg_count(free)
    fr = ws_one(client, f"/ask-ai/ws/{free}", free_h, {"content": "blocked chat turn"})
    check("chat turn -> ask_ai_limit frame", fr.get("role") == "error" and fr.get("code") == "ask_ai_limit", fr)
    check("frame carries the limit-detail shape", LIMIT_KEYS <= set(fr) and fr["resource"] == "ask_ai"
          and fr["allowed"] is False and fr["unlimited"] is False and fr["remaining"] == 0
          and fr["limit"] == au.DAILY_LIMIT and fr["used"] >= au.DAILY_LIMIT and fr["period"] == "day", fr)
    check("resets_at is an ISO timestamp in the future",
          datetime.fromisoformat(fr["resets_at"]) > datetime.now(timezone.utc), fr.get("resets_at"))
    check("content is legible for old clients and not replaced by iOS rate copy",
          bool(fr["content"]) and not IOS_RATE_RE.search(fr["content"]), fr["content"])
    check("chat-turn frame is not ephemeral", "ephemeral" not in fr, fr)
    check("blocked chat turn: no model call", len(POSTS) == n_posts, len(POSTS) - n_posts)
    check("blocked chat turn: user turn NOT saved", msg_count(free) == n_msgs, msg_count(free) - n_msgs)

    fr = ws_one(client, f"/ask-ai/ws/{free}", free_h, {"content": "what?", "verse_context": VERSE})
    check("verse ask -> ask_ai_limit, ephemeral, empty chat_id",
          fr.get("code") == "ask_ai_limit" and fr.get("ephemeral") is True and fr.get("chat_id") == "", fr)
    check("verse ask: no model call", len(POSTS) == n_posts)

    fr = ws_one(client, f"/agent/ws/{legacy_agent}/{free}", free_h, {"content": "legacy door"})
    check("legacy /agent/ws -> ask_ai_limit", fr.get("code") == "ask_ai_limit", fr)
    check("legacy: no model call, nothing saved", len(POSTS) == n_posts and msg_count(free) == n_msgs)

    print("== reconnecting does not reset; several messages on one socket all blocked")
    with client.websocket_connect(f"/ask-ai/ws/{free}", headers=free_h) as ws:
        codes = []
        for i in range(3):
            ws.send_json({"content": f"again {i}"})
            codes.append(ws.receive_json().get("code"))
    check("fresh socket still blocked for every message", codes == ["ask_ai_limit"] * 3, codes)
    check("still no model call", len(POSTS) == n_posts)

    print("== monthly ceiling blocks with period month")
    clear_ledger(free)
    seed(free, au.MONTHLY_LIMIT, local_today(free).replace(day=1) if local_today(free).day > 1
         else local_today(free))
    if local_today(free).day > 1:
        fr = ws_one(client, f"/ask-ai/ws/{free}", free_h, {"content": "monthly"})
        check("monthly-only usage -> ask_ai_limit period month", fr.get("code") == "ask_ai_limit"
              and fr.get("period") == "month" and fr.get("limit") == au.MONTHLY_LIMIT, fr)
        check("monthly copy passes the iOS rule", not IOS_RATE_RE.search(fr.get("content", "")))
    clear_ledger(free)

    print("== input cap: free users only, flag on only, persisted turns only")
    long_text = "z" * (au.MAX_INPUT_CHARS + 1)
    n_posts, n_msgs = len(POSTS), msg_count(free)
    fr = ws_one(client, f"/ask-ai/ws/{free}", free_h, {"content": long_text})
    check("free + flag on + over cap -> ask_ai_input_too_long", fr.get("code") == "ask_ai_input_too_long"
          and fr.get("limit") == au.MAX_INPUT_CHARS and fr.get("used") == len(long_text), {k: fr.get(k) for k in ("code", "limit", "used")})
    check("input cap copy passes the iOS rule", not IOS_RATE_RE.search(fr.get("content", "")), fr.get("content"))
    check("over-cap turn not sent and not saved", len(POSTS) == n_posts and msg_count(free) == n_msgs)
    fr = ws_one(client, f"/ask-ai/ws/{free}", free_h, {"content": "z" * au.MAX_INPUT_CHARS})
    check("exactly at the cap is answered", fr.get("role") == "assistant", fr.get("code"))
    fr = ws_one(client, f"/ask-ai/ws/{paid}", paid_h, {"content": long_text})
    check("paid user over the cap is answered", fr.get("role") == "assistant", fr.get("code"))

    print("== subscribed user with the same huge usage is never blocked")
    seed(paid, au.MONTHLY_LIMIT * 3, local_today(paid))
    for url, frame in ((f"/ask-ai/ws/{paid}", {"content": "paid chat"}),
                       (f"/ask-ai/ws/{paid}", {"content": "paid verse?", "verse_context": VERSE})):
        fr = ws_one(client, url, paid_h, frame)
        check(f"paid {'verse ask' if 'verse_context' in frame else 'chat'} answered", fr.get("role") == "assistant", fr)
    clear_ledger(paid)

    print("== lookup failure fails closed on the socket")
    orig = au.check_allowance

    def boom(uid):
        raise RuntimeError("ledger down secret-detail")
    au.check_allowance = boom
    n_posts, n_msgs = len(POSTS), msg_count(free)
    try:
        fr = ws_one(client, f"/ask-ai/ws/{free}", free_h, {"content": "should fail closed"})
        fr2 = ws_one(client, f"/ask-ai/ws/{free}", free_h, {"content": "v?", "verse_context": VERSE})
    finally:
        au.check_allowance = orig
    check("chat turn -> ask_ai_usage_unavailable", fr.get("role") == "error"
          and fr.get("code") == "ask_ai_usage_unavailable", fr)
    check("verse ask -> ask_ai_usage_unavailable, ephemeral", fr2.get("code") == "ask_ai_usage_unavailable"
          and fr2.get("ephemeral") is True, fr2)
    check("no internals leaked", "secret-detail" not in json.dumps([fr, fr2]))
    check("unavailable copy passes the iOS rule", not IOS_RATE_RE.search(fr.get("content", "")))
    check("fail closed: no model call, nothing saved", len(POSTS) == n_posts and msg_count(free) == n_msgs)

    print("== flag OFF: over-limit free user answered exactly as before; metering still on")
    set_flag(FLAG, "off", free)
    seed(free, au.MONTHLY_LIMIT * 2, local_today(free))
    calls_gate = []
    au.check_allowance = lambda uid: calls_gate.append(uid) or orig(uid)
    try:
        before = ledger(free, purpose="ask_ai_answer")
        fr = ws_one(client, f"/ask-ai/ws/{free}", free_h, {"content": "flag off chat"})
        fr2 = ws_one(client, f"/ask-ai/ws/{free}", free_h, {"content": "flag off verse?", "verse_context": VERSE})
        fr3 = ws_one(client, f"/agent/ws/{legacy_agent}/{free}", free_h, {"content": "flag off legacy"})
        fr4 = ws_one(client, f"/ask-ai/ws/{free}", free_h, {"content": long_text})
    finally:
        au.check_allowance = orig
    check("flag off: chat answered", fr.get("role") == "assistant", fr)
    check("flag off: verse ask answered", fr2.get("role") == "assistant" and fr2.get("ephemeral") is True, fr2)
    check("flag off: legacy answered", fr3.get("role") == "assistant", fr3)
    check("flag off: no input cap", fr4.get("role") == "assistant", fr4.get("code"))
    check("flag off: gate never consulted", not calls_gate, calls_gate)
    after = ledger(free, purpose="ask_ai_answer")
    check("flag off: usage still recorded", sum(r[3] for r in after) - sum(r[3] for r in before) >= 4, (before, after))

    print("== canary scope: enforcement only for canary users")
    T.flags.set_flag(FLAG, "canary", [free], actor=free)
    T.flags.invalidate()
    fr = ws_one(client, f"/ask-ai/ws/{free}", free_h, {"content": "canary user"})
    check("canary user over limit is blocked", fr.get("code") == "ask_ai_limit", fr)
    set_flag(FLAG, "off", free)
    clear_ledger(free)
    clear_ledger(paid)


# ── 3b. Heartbeat paths unreachable for free users ───────────────────────────
def test_heartbeat_unreachable(client, free, free_h, agent):
    print("== heartbeat create/update/commit stay 403 for a free user (no model call)")
    n = len(POSTS)
    r = client.post(f"/agent/{free}/{agent}/heartbeat", headers=free_h,
                    json={"prompt": "pray", "schedule": "daily", "time": "08:00"})
    check("create heartbeat 403", r.status_code == 403, r.status_code)
    r = client.put(f"/agent/{free}/{uuid.uuid4()}/update_heartbeats", headers=free_h, json={"prompt": "x"})
    check("update heartbeat 403", r.status_code == 403, r.status_code)
    lm = LimitsManager()
    try:
        from backend.subscription.limits import check_limit
        g = check_limit(free, "agent_events")
    finally:
        lm.close()
    check("scheduler gate check_limit(agent_events) denies free user", g["allowed"] is False, g)
    check("no model call from any heartbeat route", len(POSTS) == n, len(POSTS) - n)


# ── 9. Usage endpoint ────────────────────────────────────────────────────────
def test_usage_endpoint(client, free, free_h, paid, paid_h):
    print("== GET /subscriptions/user/{id}/usage")
    clear_ledger(free)
    seed(free, au.DAILY_LIMIT // 4, local_today(free))
    r = client.get(f"/subscriptions/user/{free}/usage", headers=free_h)
    check("200", r.status_code == 200, r.text[:200])
    body = r.json()
    check("existing keys unchanged, ask_ai added",
          set(body) == {"subscribed", "plan_type", "window_days", "announcements_window_days", "resources",
                        "paid_only", "note_chars", "ask_ai"}, sorted(body))
    a = body["ask_ai"]
    check("ask_ai keys", set(a) == {"unlimited", "enforced", "period", "used", "limit", "remaining", "percent_used",
                                    "resets_at", "daily_used", "daily_limit", "monthly_used", "monthly_limit"}, sorted(a))
    check("free: 25% used, not unlimited, resets_at set",
          a["unlimited"] is False and a["percent_used"] == 25 and a["used"] == au.DAILY_LIMIT // 4
          and a["remaining"] == au.DAILY_LIMIT - au.DAILY_LIMIT // 4 and a["resets_at"], a)
    check("free: enforced mirrors flag (off)", a["enforced"] is False, a)
    set_flag(FLAG, "on", free)
    check("free: enforced true with flag on",
          client.get(f"/subscriptions/user/{free}/usage", headers=free_h).json()["ask_ai"]["enforced"] is True)
    set_flag(FLAG, "off", free)
    p = client.get(f"/subscriptions/user/{paid}/usage", headers=paid_h).json()["ask_ai"]
    check("paid: unlimited, no percent/reset", p["unlimited"] is True and p["percent_used"] is None
          and p["resets_at"] is None and p["remaining"] is None, p)
    r = client.get(f"/subscriptions/user/{paid}/usage", headers=free_h)
    check("other user's usage refused", r.status_code in (401, 403, 404), r.status_code)
    r = client.get(f"/subscriptions/user/{free}/usage")
    check("no session refused", r.status_code in (401, 403), r.status_code)
    clear_ledger(free)


# ── 8. Copy rule ─────────────────────────────────────────────────────────────
def test_copy_rule():
    print("== all user-facing copy avoids iOS's too many|slow down|rate substrings")
    for name in ("DAILY_LIMIT_COPY", "MONTHLY_LIMIT_COPY", "INPUT_TOO_LONG_COPY", "UNAVAILABLE_COPY"):
        check(f"{name} passes", not IOS_RATE_RE.search(getattr(au, name)), getattr(au, name))
    z = ZoneInfo("UTC")
    for tz in ("UTC", "America/Los_Angeles", "Asia/Kolkata", "Pacific/Chatham"):
        zz = ZoneInfo(tz)
        for period in ("day", "month"):
            a = au.Allowance(False, False, period, 1, 1, 0, datetime(2027, 1, 1, tzinfo=zz), 1, 1, 1, 1, zz)
            check(f"rendered {period} copy in {tz} passes", not IOS_RATE_RE.search(a.message()), a.message())
    unl = au.Allowance(True, True, "day", 0, 1, None, None, 0, 1, 0, 1, z)
    check("unlimited detail has nulls", unl.detail()["remaining"] is None and unl.detail()["resets_at"] is None
          and unl.percent_used is None)


# ── 10. Retention, cascade, loader, boot check ───────────────────────────────
def test_retention_and_cascade(uid_tmp):
    print("== retention prune and cascade")
    old = date.today() - timedelta(days=au.RETENTION_DAYS + 5)
    recent = date.today() - timedelta(days=10)
    seed(uid_tmp, 10, old)
    seed(uid_tmp, 10, recent)
    n = au.prune()
    days = {r[8] for r in ledger(uid_tmp)}
    check("prune removed the old row and kept the recent one", n >= 1 and days == {recent}, (n, days))
    sql("DELETE FROM users WHERE _id=%s", (uid_tmp,))
    check("deleting the user cascades its ledger rows",
          sql("SELECT COUNT(*) FROM ask_ai_usage WHERE user_id=%s", (uid_tmp,))[0][0] == 0)


def test_loader_and_boot():
    print("== strict free_limits loader for the ask_ai block")
    base = json.loads(sub_schema._FREE_LIMITS_PATH.read_text())
    check("shipped config values", base["free_limits"]["ask_ai"] == {
        "daily_weighted_tokens": 75000, "monthly_weighted_tokens": 600000, "search_weighted_tokens": 20000,
        "retention_days": 90, "max_input_chars": 4000})
    orig_path = sub_schema._FREE_LIMITS_PATH

    def load_with(mutator):
        cfg = json.loads(json.dumps(base))
        mutator(cfg["free_limits"])
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            json.dump(cfg, f)
            path = f.name
        sub_schema._FREE_LIMITS_PATH = Path(path)
        try:
            sub_schema._load_free_limits_config()
            return None
        except RuntimeError as e:
            return str(e)
        finally:
            sub_schema._FREE_LIMITS_PATH = orig_path
            os.unlink(path)

    check("valid config loads", load_with(lambda c: None) is None)
    cases = {
        "missing ask_ai block": lambda c: c.pop("ask_ai"),
        "extra key": lambda c: c["ask_ai"].update(extra=1),
        "missing key": lambda c: c["ask_ai"].pop("max_input_chars"),
        "zero daily": lambda c: c["ask_ai"].update(daily_weighted_tokens=0),
        "string value": lambda c: c["ask_ai"].update(daily_weighted_tokens="75000"),
        "bool value": lambda c: c["ask_ai"].update(retention_days=True),
        "monthly < daily": lambda c: c["ask_ai"].update(monthly_weighted_tokens=1000),
        "retention < 62": lambda c: c["ask_ai"].update(retention_days=30),
    }
    for label, mut in cases.items():
        check(f"loader refuses: {label}", load_with(mut) is not None)

    print("== boot checks")
    from backend import startup_checks
    try:
        startup_checks.check_openrouter_pricing()
        ok = True
    except RuntimeError:
        ok = False
    check("every called model has a configured price", ok)
    check("ask_ai_free_usage_limit registered, ships off",
          FLAG in T.flags._REGISTRY and T.flags.is_enabled(FLAG, None) is False)


def cleanup(users):
    for uid in users:
        sql("DELETE FROM agent_messages WHERE user_id=%s", (uid,))
        sql("DELETE FROM agent_chats WHERE user_id=%s", (uid,))
        sql("DELETE FROM agents WHERE user_id=%s", (uid,))
        sql("DELETE FROM ask_ai_usage WHERE user_id=%s", (uid,))
        sql("UPDATE users SET subscription_id=NULL WHERE _id=%s", (uid,))
    for sid in SUBS:
        sql("DELETE FROM subscriptions WHERE _id=%s", (sid,))


def main():
    T.require_scratch_db()
    free = make_user("aul_free")
    paid = make_user("aul_paid")
    sql("UPDATE users SET timezone='UTC' WHERE _id IN (%s,%s)", (free, paid))
    make_sub(paid)

    trial, grace, lapsed, host, member, admin, freeplan = (make_user(f"aul_{n}") for n in
                                                            ("trial", "grace", "lapsed", "host", "member", "admin", "fp"))
    make_sub(trial, status="trialing")
    make_sub(grace, plan_type="group", period_end=datetime.now(timezone.utc) - timedelta(days=1))
    make_sub(lapsed, plan_type="group", period_end=datetime.now(timezone.utc) - timedelta(days=10))
    make_sub(host, plan_type="group", member=member)
    sql("UPDATE users SET subscription_id=(SELECT subscription_id FROM users WHERE _id=%s) WHERE _id=%s",
        (member, host))
    from backend.subscription.subscriptions import SubscriptionsManager
    sm = SubscriptionsManager()
    try:
        SUBS.append(sm.grant_admin_comp(admin))
        fp = sm.create_free_plan(freeplan)
        if fp:
            SUBS.append(fp)
    finally:
        sm.close()
    tmp = make_user("aul_tmp")
    all_users = [free, paid, trial, grace, lapsed, host, member, admin, freeplan, tmp]

    free_h, paid_h = cookie(free), cookie(paid)
    try:
        test_single_client()
        test_parsing_and_errors()
        test_copy_rule()
        test_loader_and_boot()
        test_http_failures(free)
        test_recording(free, paid)
        test_ledger_write_failure_keeps_answer(free)
        clear_ledger(free)
        test_allowance_math(free)
        test_statuses([
            ("active individual", paid, True), ("trialing", trial, True), ("grace period", grace, True),
            ("group member", member, True), ("group host", host, True), ("admin comp", admin, True),
            ("lapsed beyond grace", lapsed, False), ("free plan", freeplan, False), ("no plan", free, False),
        ])
        test_lookup_failure_fails_closed(free)
        test_retention_and_cascade(tmp)
        all_users.remove(tmp)
        T.USERS.remove(tmp)
        with TestClient(main_module.app) as client:
            set_flag("ask_ai_default_agent", "on", free)
            legacy_agent = make_agent(free)
            test_ws(client, free, free_h, paid, paid_h, legacy_agent)
            test_heartbeat_unreachable(client, free, free_h, legacy_agent)
            test_usage_endpoint(client, free, free_h, paid, paid_h)
    finally:
        requests.post = _ORIG_POST
        try:
            set_flag(FLAG, "off", free)
        except Exception:
            pass
        cleanup(all_users)
    T.finish(("ask_ai_default_agent", FLAG))


if __name__ == "__main__":
    main()
