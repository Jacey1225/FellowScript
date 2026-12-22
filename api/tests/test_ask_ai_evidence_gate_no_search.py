"""Task 20261222-ask-ai-evidence-gate: with the REAL search path left in place,
a skipped turn makes no Tavily request, no search charge and no Tavily budget
reservation. A searched turn (control) does all three.

HTTP is faked at ``requests.post``; no real request is made.

Run (scratch DB only):  cd api && ../.venv/bin/python tests/test_ask_ai_evidence_gate_no_search.py
"""
import _thr_common as T  # noqa: E402  (also fixes sys.path)
from _thr_common import check, make_user, set_flag  # noqa: E402

import os  # noqa: E402

import requests  # noqa: E402

from backend.interactions import ask_ai_evidence_gate as gate  # noqa: E402
from backend.interactions import ask_ai_grounding as g  # noqa: E402
from backend.interactions import openrouter_client as orc  # noqa: E402
from backend.interactions.agent import AgentManager  # noqa: E402

FLAG = "ask_ai_evidence_gate"
POSTS, RESERVED, CHARGED = [], [], []


class _Resp:
    status_code = 200

    def __init__(self, url):
        self.url = url

    def raise_for_status(self):
        pass

    def json(self):
        if "tavily" in self.url:
            return {"results": []}
        return {"choices": [{"message": {"content": "You're welcome."}}]}


def fake_post(url, *a, **k):
    POSTS.append(url)
    return _Resp(url)


def main():
    T.require_scratch_db()
    uid = make_user("gate-nosearch")
    real = (requests.post, g._budget_reserve, orc.charge_fixed, os.environ.get("TAVILY_API_KEY"))
    requests.post = fake_post
    g._budget_reserve = lambda ceiling: RESERVED.append(ceiling) or True
    orc.charge_fixed = lambda *a, **k: CHARGED.append(a)
    os.environ["TAVILY_API_KEY"] = "test-dummy"
    previous = gate.PreviousAnswer(content="Grace is a free gift [1].", sources=[{"n": 1}])
    set_flag(FLAG, "on", uid)
    m = AgentManager(uid)
    try:
        for q in ("hi", "read Psalm 23", "what's John 3:16?", "how do I highlight a verse?", "shorter"):
            POSTS.clear()
            if q == "shorter":
                requests.post = lambda url, *a, **k: (POSTS.append(url), _Rework(url))[1]
            answer = m._grounded_answer("", q, previous=previous if q == "shorter" else None)
            requests.post = fake_post
            check(f"skip, no Tavily request: {q}",
                  answer.verdict.startswith("skip_") and not any("tavily" in u for u in POSTS),
                  f"{answer.verdict} {POSTS}")
        check("no reservation and no search charge on skips", not RESERVED and not CHARGED,
              f"{RESERVED} {CHARGED}")

        POSTS.clear()
        m._grounded_answer("", "Why does God allow suffering?")
        check("control: a searched turn calls Tavily, reserves and charges",
              any("tavily" in u for u in POSTS) and RESERVED and CHARGED, f"{POSTS} {RESERVED} {CHARGED}")
    finally:
        m.close()
        set_flag(FLAG, "off", uid)
        requests.post, g._budget_reserve, orc.charge_fixed = real[:3]
        if real[3] is None:
            os.environ.pop("TAVILY_API_KEY", None)
        else:
            os.environ["TAVILY_API_KEY"] = real[3]
    T.finish((FLAG,))


class _Rework(_Resp):
    def json(self):
        return {"choices": [{"message": {"content": "Grace is free [1]."}}]}


if __name__ == "__main__":
    main()
