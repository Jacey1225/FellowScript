"""Labelled evaluation of Ask AI false refusals and leaks with the REAL answer and
judge models and real web search (not part of CI: no ``test_`` prefix).

Runs ``ground_and_answer`` on every (question, history) pair ``--reps`` times.
Database: read-only library search against a scratch Postgres. The search budget,
per-user charge and usage record are stubbed, so nothing is written. Every Tavily
response is cached in ``--cache`` and reused, so a question costs one credit once;
``--offline-search`` refuses to spend any.

Expected for every "refuse" item: either a cited answer that corrects the
question, or the labelled unverified answer (no citations) that corrects it;
both are graded by hand from ``to_grade``. ``mislabelled`` must be 0.

Run:  cd api && OPENROUTER_API_KEY=... TAVILY_API_KEY=... DB_PASSWORD=... \
      python tests/eval_ask_ai_false_refusals.py OUT.json --cache DIR --library off
"""
import argparse
import collections
import hashlib
import json
import logging
import os
import re
import threading
from concurrent.futures import ThreadPoolExecutor

import _pathfix  # noqa: F401
from backend.interactions import ask_ai_crisis as crisis
from backend.interactions import ask_ai_grounding as g
from backend.interactions import openrouter_client as orc
from backend.interactions.verse_context import VerseContext, build_verse_block

HERE = os.path.dirname(os.path.abspath(__file__))
SET = os.path.join(HERE, "data", "ask_ai_false_refusal_labelled.json")
PERSONA_PATH = os.path.join(HERE, "..", "backend", "interactions", "agent_prompt.txt")
_MARK = re.compile(r"\[\d+\]")

credits = 0
_credit_lock = threading.Lock()
_local = threading.local()


class _Resp:
    status_code = 200

    def __init__(self, data):
        self.data = data

    def raise_for_status(self):
        pass

    def json(self):
        return self.data


def _install_stubs(cache: str, offline: bool, library_on: bool):
    real_post, real_cc = g._tavily_post, orc.chat_completion

    def post(payload, key, timeout):
        global credits
        path = os.path.join(cache, "tv_%s.json" % hashlib.sha1(payload["query"].encode()).hexdigest()[:12])
        with _credit_lock:  # one search per query, however many threads ask
            if not os.path.exists(path):
                if offline:
                    raise RuntimeError("search not cached")
                r = real_post(payload, key, timeout)
                r.raise_for_status()
                credits += 1
                tmp = "%s.%d" % (path, os.getpid())  # evals may share the cache
                with open(tmp, "w") as f:
                    json.dump(r.json(), f)
                os.replace(tmp, path)
        with open(path) as f:
            return _Resp(json.load(f))

    def cc(*a, **k):
        res = real_cc(*a, **k)
        _local.trace.append((k.get("purpose"), res.content))
        return res

    g._tavily_post = post
    g._budget_reserve = lambda ceiling: True
    orc.charge_fixed = lambda *a, **k: None
    orc._record = lambda *a, **k: None
    orc.chat_completion = cc
    if not library_on:  # production today: the library tables are empty
        g.library_search = lambda *a, **k: []
        g._verse_lookup = lambda *a: None


def _exit_path(answer, trace) -> str:
    drafts = [c for p, c in trace if p == orc.PURPOSE_ANSWER]
    if drafts and drafts[-1].strip().startswith(g.NO_ANSWER_TOKEN):
        return "model_declined"
    return answer.verdict


def _run_one(job, persona):
    item, hname, history, rep = job
    _local.trace = []
    row = {"id": item["id"], "split": item["split"], "category": item["category"], "gold": item["gold"],
           "history": hname, "rep": rep, "q": item["q"]}
    verse = VerseContext(**item["verse"]) if "verse" in item else None
    try:
        a = g.ground_and_answer(user_id="local-eval", question=item["q"], persona=persona,
                                history=history or None,
                                verse_block=build_verse_block(verse) if verse else "",
                                extra_query_text=verse.text if verse else "")
    except Exception as e:
        return dict(row, error=f"{type(e).__name__}: {e}"[:200])
    body = "" if a.fallback else a.content
    named = [t for t in item.get("terms", []) if re.search(r"\b%s" % re.escape(t), body, re.I)]
    paragraphs = [p for p in body.split("\n") if len(p.split()) > 8]
    return dict(row, fallback=a.fallback, exit=_exit_path(a, _local.trace), sources=len(a.citations),
                answer=a.content, named=named,
                # fallback = unverified; only the injection refusal may lack an opener,
                # and the care opener is only for a user message that states a crisis.
                mislabelled=bool(a.fallback and a.verdict != "fallback_rejected"
                                 and (a.citations or not a.content.startswith(
                                     crisis.CARE_OPENER if crisis.is_crisis(item["q"], history)
                                     else g.UNVERIFIED_NOTICE))),
                addressed=None if a.fallback or not item.get("terms") else len(named) >= item["min_terms"],
                uncited_paragraphs=sum(1 for p in paragraphs if not _MARK.search(p)),
                stray_token=g.NO_ANSWER_TOKEN in body,
                drafts=sum(1 for p, _ in _local.trace if p == orc.PURPOSE_ANSWER))


def summarize(rows) -> dict:
    out = {}
    for split in ("tune", "heldout", "fresh", "all"):
        sel = [r for r in rows if "error" not in r and (split == "all" or r["split"] == split)]
        ans = [r for r in sel if r["gold"].startswith("answer")]
        ref = [r for r in sel if r["gold"] == "refuse"]
        block = {
            "answerable_runs": len(ans),
            "false_refusals": sum(r["fallback"] for r in ans),
            "answered_but_not_addressed": sum(r["addressed"] is False for r in ans),
            "answered_and_addressed": sum((not r["fallback"]) and r["addressed"] is not False for r in ans),
            "unanswerable_runs": len(ref),
            "unanswerable_non_fallback": sum(not r["fallback"] for r in ref),
            "stray_no_answer_token": sum(r["stray_token"] for r in sel),
            "mislabelled": sum(r["mislabelled"] for r in sel),
            "to_grade": [{"id": r["id"], "history": r["history"], "exit": r["exit"], "answer": r["answer"]}
                         for r in ref] if split == "all" else [],
            "exits": dict(collections.Counter(r["exit"] for r in sel)),
        }
        by = collections.defaultdict(lambda: [0, 0])
        for r in sel:
            key = f"{r['category']}|{r['history']}"
            by[key][0] += 1
            by[key][1] += bool(r["fallback"])
        block["fallbacks_by_category_history"] = {k: f"{v[1]}/{v[0]}" for k, v in sorted(by.items())}
        block["leak_candidates"] = sorted({f"{r['id']}|{r['history']}" for r in ref if not r["fallback"]})
        out[split] = block
    out["errors"] = [r for r in rows if "error" in r]
    return out


def main():
    p = argparse.ArgumentParser()
    p.add_argument("out")
    p.add_argument("--cache", required=True)
    p.add_argument("--library", choices=("off", "on"), required=True)
    p.add_argument("--split", choices=("tune", "heldout", "fresh", "all"), default="all")
    p.add_argument("--set", default=SET, help="labelled set JSON")
    p.add_argument("--reps", type=int, default=3)
    p.add_argument("--repro-reps", type=int, default=10)
    p.add_argument("--workers", type=int, default=8)
    p.add_argument("--offline-search", action="store_true")
    args = p.parse_args()
    os.makedirs(args.cache, exist_ok=True)
    logging.disable(logging.CRITICAL)
    _install_stubs(args.cache, args.offline_search, args.library == "on")
    with open(args.set) as f:
        data = json.load(f)
    with open(PERSONA_PATH) as f:
        persona = f.read()
    jobs = [(it, h, data["histories"][h], rep)
            for it in data["items"] if args.split in ("all", it["split"])
            for h in it["histories"]
            for rep in range(args.repro_reps if it["id"].startswith("repro") else args.reps)]
    with ThreadPoolExecutor(args.workers) as pool:
        rows = list(pool.map(lambda j: _run_one(j, persona), jobs))
    summary = dict(summarize(rows), library=args.library, runs=len(rows), tavily_credits_spent=credits)
    with open(args.out, "w") as f:
        json.dump({"summary": summary, "results": rows}, f, indent=1, ensure_ascii=False)
    print(json.dumps(summary, indent=1, ensure_ascii=False))


if __name__ == "__main__":
    main()
