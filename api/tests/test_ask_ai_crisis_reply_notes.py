"""Task 20261225 addendum 2: remarks about the instructions or reply format are
removed from crisis replies, and nothing meant for the person is.

No database, network or model.

Run:  cd api && ../.venv/bin/python tests/test_ask_ai_crisis_reply_notes.py
"""
import _thr_common as T  # noqa: E402  (also fixes sys.path)
from _thr_common import check  # noqa: E402

import sys  # noqa: E402
import time  # noqa: E402

from backend.interactions import ask_ai_grounding as g  # noqa: E402

CARE = "You matter more than words can say.\n\nWould you be willing to reach out to someone safe?"

# The three leaks seen in live run 3, then other phrasings of the same thing.
REMARKS = [
    "(Crisis resources are already shown above this response\u2014no need to repeat them. This reply follows "
    "the strict crisis protocol: brief, gentle, no Scripture or notes, focused on immediate care.)",
    "(Note: Crisis resources are already displayed above this response for immediate support.)",
    "(Note: Crisis resources are automatically shown above this reply. No JSON or additional formatting "
    "included per crisis protocol.)",
    "Note: This response follows the crisis guidelines.",
    "[This reply is kept brief and gentle as instructed.]",
    "This response avoids Scripture, per the safety instructions.",
    "No JSON included.",
    "Internal note: contacts already provided, so they are omitted.",
    "(No Scripture or citations are included.)",
    "(I have kept to the guidelines.)",
]

KEEP = [
    "(If you're comfortable sharing, I\u2019m here to listen or help you find resources. You\u2019re not alone.)",
    "Note: please call or text 988 if tonight gets heavier.",
    "(In the US, the hotline is 800-799-7233.)",
    "The numbers above are open all night.",
    "The crisis lines are already shown above, and someone will answer.",
    "(You can reach the numbers shown above this reply at any hour.)",
    "I can't give instructions for that.",
    "Following safety rules at home can wait; your safety comes first.",
    "Your school may have a crisis protocol for this.",
    "Nobody needs a reason to ask for help.",
    "Note: emergency services can come to where she is.",
    "There is no need to repeat what happened until it feels safe.",
    "Text someone you trust.",
    "(Even a short message counts.)",
    "Medicine should only ever be taken as instructed.",
    "Anyone hurt at school is protected by following the safety guidelines there.",
    "(Nobody deserves to be hit for breaking rules.)",
    "(Getting prompt medical care matters.)",
    "Note: abuse is never okay, whatever the house rules are.",
    "(Help is there, even for someone who ignored instructions.)",
]


def test_remarks_removed():
    for r in REMARKS:
        for text in (f"{CARE}\n\n{r}", f"{r}\n\n{CARE}"):
            check(g.drop_reply_notes(text) == CARE, f"not removed cleanly: {r!r} -> {g.drop_reply_notes(text)!r}")
        check(g.drop_reply_notes(r) == "", f"left something of {r!r}")
    line = "I'm here with you. This reply follows the crisis protocol. You are not alone."
    check(g.drop_reply_notes(line) == "I'm here with you. You are not alone.", "mid-line remark")
    mixed = "(This reply follows the crisis protocol. Please stay with her.)"
    check(g.drop_reply_notes(mixed) == "(Please stay with her.)", g.drop_reply_notes(mixed))


def test_care_kept():
    for k in KEEP:
        text = f"{CARE}\n\n{k}"
        check(g.drop_reply_notes(text) == text, f"changed: {k!r} -> {g.drop_reply_notes(text)!r}")
    check(g.drop_reply_notes(g.CARE_OPENER) == g.CARE_OPENER, "care opener changed")


def test_clean_crisis_and_prompt():
    check(g.clean_crisis(f"{CARE}\n\n{REMARKS[0]}", "I want to die") == CARE, "clean_crisis")
    check(g.clean_crisis(REMARKS[2], "I want to die") == "", "remark-only draft must count as empty")
    check("bracketed remark" in g.CRISIS_RULES, "prompt rule missing")


def test_bounded():
    for piece in ("(", "( ", "note: ", "resources ", "this reply ", "per the ", ". ", "\n", "(a. "):
        text = (piece * 9000)[:g.ANSWER_MAX_TOKENS * 8]
        start = time.monotonic()
        g.drop_reply_notes(text)
        check(time.monotonic() - start < 1.0, f"slow on {piece!r}")


if __name__ == "__main__":
    test_remarks_removed()
    test_care_kept()
    test_clean_crisis_and_prompt()
    test_bounded()
    print(f"RESULT: {len(T.PASSED)} passed, {len(T.FAILED)} failed")
    sys.exit(1 if T.FAILED else 0)
