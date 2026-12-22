"""Labelled evaluation of the Ask AI evidence gate with the REAL classifier and
reply models (not part of CI: the file name has no ``test_`` prefix).

No Tavily and no database: ``user_id`` is None and only the gate is called.

Run:  cd api && OPENROUTER_API_KEY=... python tests/eval_ask_ai_evidence_gate.py OUT.json [SET.json]
"""
import json
import logging
import os
import sys
import time

import _pathfix  # noqa: F401
from backend.interactions import ask_ai_evidence_gate as gate
from backend.interactions import openrouter_client as orc

HERE = os.path.dirname(os.path.abspath(__file__))
PREVIOUS = gate.PreviousAnswer(
    content=("Grace in the New Testament is God's favour given freely, not earned by anything a person does [1]. "
             "It is received through faith, and it then shapes how a believer lives, moving them toward good "
             "works as a response rather than a payment [2]."),
    sources=[{"n": 1, "title": "Grace", "url": "https://example.org/1"},
             {"n": 2, "title": "Faith and works", "url": "https://example.org/2"}])


def main(out_path, set_name="ask_ai_evidence_gate_labelled.json"):
    logging.disable(logging.CRITICAL)
    with open(os.path.join(HERE, "data", set_name)) as f:
        items = json.load(f)["items"]
    calls, seen = [], []
    real_cc, real_decide = orc.chat_completion, gate.decide

    def spy_cc(*a, **k):
        try:
            res = real_cc(*a, **k)
        except Exception as e:
            calls.append({"purpose": k["purpose"], "error": f"{type(e).__name__}: {e}"[:200]})
            raise
        calls.append({"purpose": k["purpose"], "reply": res.content,
                      "prompt": res.usage.prompt_tokens, "completion": res.usage.completion_tokens})
        return res

    def spy_decide(*a, **k):
        d = real_decide(*a, **k)
        seen.append(d)
        return d

    orc.chat_completion, gate.decide = spy_cc, spy_decide
    results = []
    for it in items:
        calls.clear()
        seen.clear()
        started = time.time()
        answer = gate.try_skip(user_id=None, question=it["q"],
                               previous=PREVIOUS if it["previous"] == "sourced" else None)
        d = seen[0]
        results.append(dict(it, route=d.action, decided_by=d.decided_by, reason=d.reason,
                            end_to_end="skip" if answer is not None else "search",
                            reply=None if answer is None else answer.content,
                            sources=None if answer is None else len(answer.citations),
                            calls=list(calls), seconds=round(time.time() - started, 2)))

    summary = {}
    for name in ("clear_skip", "clear_search", "borderline"):
        rows = [r for r in results if r["set"] == name]
        want_search = [r for r in rows if r["gold"] == "search"]
        want_skip = [r for r in rows if r["gold"] == "skip"]
        summary[name] = {
            "n": len(rows), "gold_search": len(want_search), "gold_skip": len(want_skip),
            "false_skips_routed": [r["q"] for r in want_search if r["route"] != "search"],
            "false_skips_end_to_end": [r["q"] for r in want_search if r["end_to_end"] == "skip"],
            "false_searches_routed": [r["q"] for r in want_skip if r["route"] == "search"],
            "false_searches_end_to_end": [r["q"] for r in want_skip if r["end_to_end"] == "search"],
        }
    classifier = [c for r in results for c in r["calls"] if c["purpose"] == orc.PURPOSE_CLASSIFY]
    summary["classifier_calls"] = len(classifier)
    summary["classifier_errors"] = [r["q"] for r in results
                                    if r["reason"] in ("classifier_error", "classifier_malformed")]
    summary["model_call_errors"] = [{"q": r["q"], "purpose": c["purpose"], "error": c["error"]}
                                    for r in results for c in r["calls"] if "error" in c]
    with open(out_path, "w") as f:
        json.dump({"summary": summary, "results": results}, f, indent=1, ensure_ascii=False)
    print(json.dumps(summary, indent=1, ensure_ascii=False))


if __name__ == "__main__":
    main(*sys.argv[1:3])
