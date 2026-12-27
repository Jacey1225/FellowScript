"""Task 20261208-ask-ai-trusted-sources, testing step 7 re-run after the relevance bounce.

The relevance bar on the OR fallback makes MORE questions "thin" (fewer than
min_library_hits usable library excerpts), and thin is what triggers a Tavily
search. This script proves, with a faked Tavily transport and a fake model:

  1. A question whose only library matches are OR coincidences used to count as
     thick (no web search). With the relevance bar it is thin, so with a key and
     credits it goes to Tavily exactly once, is charged BEFORE the request, uses
     one monthly credit, and answers from the allowlisted web page only.
  2. A strict AND match is still thick: no web search, no charge.
  3. Spend respects the monthly ceiling now that more questions are thin: N thin
     questions against ceiling C send exactly C requests, charge exactly C times,
     use exactly C credits, and every later question degrades to library-only /
     honest fallback without an error and without a charge.
  4. No key, blank key, tavily_enabled=false, a full month: no request, no charge.
  5. A question made only of search stop words returns no excerpts and does not
     raise (the zero-weight guard in the OR search).
  6. Off-topic + web result from a non-allowlisted host: charged once, honest fallback.

Synthetic library only (source ids prefixed ``thn-``, invented words); fake model;
fake Tavily transport (no network). Scratch DB only.
Run:  cd api && ../.venv/bin/python tests/test_ask_ai_thin_tavily_budget.py
"""
import _thr_common as T  # noqa: E402  (also fixes sys.path)
from _thr_common import check, sql, make_user  # noqa: E402

import dataclasses  # noqa: E402
import os  # noqa: E402
from collections import deque  # noqa: E402

from backend.interactions import ask_ai_grounding as g  # noqa: E402
from backend.interactions import ask_ai_grounding_config as gcfg  # noqa: E402
from backend.interactions import ask_ai_usage as au  # noqa: E402
from backend.interactions import openrouter_client as orc  # noqa: E402
from backend.interactions import ask_ai_web_trust as webtrust  # noqa: E402

# Legacy fixtures use short snippets and zero search scores; the web-first page-quality
# floors are covered by tests/test_ask_ai_web_first.py.
webtrust.MIN_RESULT_CHARS = 0
g.WEB_MIN_SCORE = 0.0

BASE = gcfg.get_ask_ai_grounding_config()
GUT = "https://www.gutenberg.org/ebooks/1"
KEY = "ci-test-key-not-real"
CALLS, ANS = [], deque()
POSTS = []
WEB = {"results": []}
PASS = '{"verdict": "pass", "unsupported": []}'


class _R:
    def __init__(self, content):
        self.content = content


def fake_cc(model, messages, max_tokens, timeout, *, user_id, purpose, extra_body=None):
    if purpose == orc.PURPOSE_LOOKUP:  # bundled-Bible lookup: finds nothing here
        return _R("NONE")
    CALLS.append({"messages": messages, "purpose": purpose})
    if purpose == orc.PURPOSE_VERIFY:
        return _R(PASS)
    return _R(ANS.popleft() if ANS else "Fine [1].")


class _Resp:
    status_code = 200

    def raise_for_status(self):
        pass

    def json(self):
        return {"results": WEB["results"]}


def fake_post(payload, key, timeout):
    POSTS.append({"payload": payload, "key": key})
    return _Resp()


_REAL_CC, _REAL_POST = orc.chat_completion, g._tavily_post
orc.chat_completion = fake_cc
g._tavily_post = fake_post


def use_cfg(**kw):
    cfg = dataclasses.replace(BASE, **kw)
    g.get_ask_ai_grounding_config = lambda: cfg
    return cfg


def set_key(k):
    if k is None:
        os.environ.pop("TAVILY_API_KEY", None)
    else:
        os.environ["TAVILY_API_KEY"] = k


def reset(web_ok=True):
    CALLS.clear(); ANS.clear(); POSTS.clear()
    WEB["results"] = ([{"url": "https://www.ligonier.org/p", "content": "WEBPAGE text about zorblequat teaching.",
                        "title": "Zorblequat", "score": 0.9}] if web_ok else [])


def ledger(uid):
    return sql("SELECT calls, weighted_tokens, charged FROM ask_ai_usage WHERE user_id=%s AND purpose=%s",
               (uid, orc.PURPOSE_SEARCH))


def clear_ledger(uid):
    sql("DELETE FROM ask_ai_usage WHERE user_id=%s AND purpose=%s", (uid, orc.PURPOSE_SEARCH))


def budget_used():
    rows = sql("SELECT credits_used FROM ask_ai_search_budget WHERE month=%s", (g._month_key(),))
    return rows[0][0] if rows else 0


def set_budget(n):
    sql("DELETE FROM ask_ai_search_budget WHERE month=%s", (g._month_key(),))
    if n:
        sql("INSERT INTO ask_ai_search_budget (month, credits_used) VALUES (%s,%s)", (g._month_key(), n))


def add_source(sid, author_id, author, work, chunks):
    sql("INSERT INTO ask_ai_library_sources (source_id, author_id, author, work, translator, edition_year, "
        "url, licence_basis, tradition, sha256) VALUES (%s,%s,%s,%s,'T',1890,%s,'test fixture','early-church','x') "
        "ON CONFLICT (source_id) DO NOTHING", (sid, author_id, author, work, GUT))
    for i, (loc, text) in enumerate(chunks):
        sql("INSERT INTO ask_ai_library_chunks (source_id, locator, position, text) VALUES (%s,%s,%s,%s) "
            "ON CONFLICT (source_id, position) DO NOTHING", (sid, loc, i, text))


def drop():
    sql("DELETE FROM ask_ai_library_sources WHERE source_id LIKE 'thn-%%'")


def build():
    drop()
    # Four trusted works: each holds ONE of the two invented words, never both together
    # (so "zorblequat plimsolvane" has no strict AND hit, only OR coincidences).
    for i, (aid, au_name) in enumerate([("augustine", "Augustine of Hippo"), ("john-calvin", "John Calvin"),
                                        ("martin-luther", "Martin Luther"), ("john-chrysostom", "John Chrysostom")]):
        word = "zorblequat" if i % 2 == 0 else "plimsolvane"
        add_source(f"thn-{i}", aid, au_name, f"Thn Work {i}",
                   [("Ch 1", f"A long discourse on {word} and on patience in suffering.")])
    # One strict AND chunk for the thick-library control question.
    add_source("thn-and", "augustine", "Augustine of Hippo", "Thn Work AND",
               [("Ch 9", "The wumpleflux and the gribblestone are joined in one teaching."),
                ("Ch 10", "More on wumpleflux and gribblestone together, a second passage."),
                ("Ch 11", "A third passage on wumpleflux with gribblestone as well.")])
    add_source("thn-and2", "john-calvin", "John Calvin", "Thn Work AND2",
               [("Ch 1", "Calvin on wumpleflux and gribblestone in one sentence.")])
    add_source("thn-and3", "martin-luther", "Martin Luther", "Thn Work AND3",
               [("Ch 1", "Luther on wumpleflux and gribblestone in one sentence.")])


def ask(uid, q):
    return g.ground_and_answer(user_id=uid, question=q, persona="P")


OR_Q = "zorblequat plimsolvane"


def main():
    T.require_scratch_db()
    uid = make_user("tthn")
    saved_key = os.environ.get("TAVILY_API_KEY")
    try:
        build()
        set_budget(0)
        clear_ledger(uid)
        set_key(KEY)

        print("== the bar is what makes an OR-coincidence question thin")
        loose = use_cfg(library_or_min_coverage=0.0, library_or_min_rank=0.0)
        core, syn = g.build_queries(OR_Q, "", "", loose)
        old = [c for c in g.library_search(core, syn, loose) if c.kind != "web"]
        check("old behaviour: OR coincidences give 3 or more library hits (thick)", len(old) >= BASE.min_library_hits, str(len(old)))
        reset()
        ask(uid, OR_Q)
        check("web-first: a web request is sent whatever the library holds", len(POSTS) == 1, str(len(POSTS)))
        cur = use_cfg()
        core, syn = g.build_queries(OR_Q, "", "", cur)
        new = [c for c in g.library_search(core, syn, cur) if c.kind != "web"]
        check("new bar: the same question has no usable library hit (thin)", len(new) < cur.min_library_hits, str(len(new)))

        print("== thin question with key and credits goes to (faked) Tavily once")
        set_budget(0); clear_ledger(uid); reset()
        ANS.append("The page teaches this [1].")
        res = ask(uid, OR_Q)
        check("exactly one Tavily request", len(POSTS) == 1, str(len(POSTS)))
        check("request carries the key and the allowlist as include_domains",
              POSTS and POSTS[0]["key"] == KEY and POSTS[0]["payload"].get("include_domains"), str(POSTS and POSTS[0]["payload"]))
        check("charged once at the search weight", ledger(uid) == [(1, au.SEARCH_WEIGHTED_TOKENS, True)], str(ledger(uid)))
        check("one monthly credit used", budget_used() == 1, str(budget_used()))
        check("answered from the web page only, no OR-coincidence library text in the prompt",
              res.verdict == "pass" and "WEBPAGE" in CALLS[0]["messages"][-1]["content"]
              and "long discourse" not in "\n".join(m["content"] for m in CALLS[0]["messages"]), res.verdict)
        check("citation is the web source", [c["kind"] for c in res.citations] == ["web"], str(res.citations))

        print("== strict AND match: web-first still searches once")
        set_budget(0); clear_ledger(uid); reset()
        ANS.append("Both are taught together [1].")
        res = ask(uid, "wumpleflux gribblestone")
        check("one request, one charge, one credit (web-first)", len(POSTS) == 1 and len(ledger(uid)) == 1 and budget_used() == 1,
              f"{len(POSTS)} {ledger(uid)} {budget_used()}")
        check("answered with a cited source", res.verdict == "pass" and bool(res.citations))

        print("== off-topic question, web result from a non-allowlisted host")
        set_budget(0); clear_ledger(uid); reset(web_ok=False)
        WEB["results"] = [{"url": "https://www.jw.org/x", "content": "bad", "title": "t", "score": 0.9}]
        res = ask(uid, "quizzleberry dumplingspoon recipe")
        check("sent once and charged once (the request was made)", len(POSTS) == 1 and ledger(uid) == [(1, au.SEARCH_WEIGHTED_TOKENS, True)])
        check("unverified answer, nothing from the bad host",
              res.fallback and res.citations == [] and len(CALLS) == 1 and "jw.org" not in str(CALLS), res.verdict)

        print("== monthly ceiling with many thin questions")
        use_cfg(tavily_monthly_credit_ceiling=3)
        set_budget(0); clear_ledger(uid); reset()
        results = []
        for i in range(8):
            ANS.append("The page teaches this [1].")
            results.append(ask(uid, f"zorblequat plimsolvane{'x' * i} variant"))
        check("8 thin questions, ceiling 3: exactly 3 requests", len(POSTS) == 3, str(len(POSTS)))
        check("exactly 3 charges at the search weight", ledger(uid) == [(3, 3 * au.SEARCH_WEIGHTED_TOKENS, True)], str(ledger(uid)))
        check("exactly 3 credits used (never above the ceiling)", budget_used() == 3, str(budget_used()))
        check("no exception, every question got a result", len(results) == 8 and all(r.content for r in results))
        check("questions past the ceiling are honest fallbacks, not ungrounded answers",
              all(r.fallback for r in results[3:]) and not any(r.verdict == "pass" for r in results[3:]),
              str([r.verdict for r in results]))
        set_budget(3); clear_ledger(uid); reset()
        res = ask(uid, OR_Q)
        check("full month: no request, no charge", not POSTS and not ledger(uid) and budget_used() == 3)

        print("== no key, blank key, tavily_enabled=false")
        for label, key, cfg in (("no key", None, {}), ("blank key", "   ", {}), ("tavily_enabled=false", KEY, {"tavily_enabled": False})):
            use_cfg(**cfg)
            set_key(key)
            set_budget(0); clear_ledger(uid); reset()
            res = ask(uid, OR_Q)
            check(f"{label}: no request, no charge, no credit, honest fallback",
                  not POSTS and not ledger(uid) and budget_used() == 0 and res.fallback, f"{len(POSTS)} {ledger(uid)} {budget_used()}")

        print("== question of only search stop words does not raise")
        use_cfg(); set_key(KEY); set_budget(0); clear_ledger(uid); reset(web_ok=False)
        check("library_search of a tsearch stopword returns nothing", g.library_search(["again"], [], BASE) == [])
        try:
            res = ask(uid, "again")
            check("question made of a stop word: no exception", True)
        except Exception as e:  # noqa: BLE001
            check("question made of a stop word: no exception", False, repr(e))
    finally:
        orc.chat_completion = _REAL_CC
        g._tavily_post = _REAL_POST
        g.get_ask_ai_grounding_config = gcfg.get_ask_ai_grounding_config
        set_key(saved_key)
        try:
            drop(); set_budget(0)
        except Exception as e:  # noqa: BLE001
            print("cleanup problem:", e)
    T.finish(())


if __name__ == "__main__":
    main()
