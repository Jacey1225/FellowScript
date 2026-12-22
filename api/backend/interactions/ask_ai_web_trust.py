"""Web-first trust methods for Ask AI (task 20261208-ask-ai-trusted-sources, web-first redesign).

Deterministic and cheap: no model call lives here. ``ask_ai_grounding`` uses it to
(1) skip the search for an obvious prompt-injection question, (2) drop web results
that are the wrong kind of page, (3) drop results whose quoted Scripture does not
match the real verse text, and (4) describe how well the final citations agree.

Everything here is data about a URL or a string; nothing reaches a prompt except
through ``ask_ai_grounding.filter_candidates``.
"""
from __future__ import annotations

import re
from typing import Callable, Optional
from urllib.parse import urlparse

# ── domain tiers ─────────────────────────────────────────────────────────────
# Tier 1: church bodies, seminaries and primary-text archives (the institution
# stands behind the page). Tier 2: established teaching ministries and apologetics
# sites. Unknown domains are not in either tier and are dropped by the allowlist.
TIER1 = frozenset({
    "vatican.va", "usccb.org", "oca.org", "goarch.org", "ccel.org", "newadvent.org",
    "dts.edu", "sbts.edu", "ptsem.edu", "wts.edu",
})
TIER2 = frozenset({
    "thegospelcoalition.org", "desiringgod.org", "ligonier.org", "monergism.com",
    "gty.org", "9marks.org", "catholic.com",
})


def tier_of(domain: str) -> int:
    if domain in TIER1:
        return 1
    if domain in TIER2:
        return 2
    return 3


# ── page-type drops ──────────────────────────────────────────────────────────
# URL path fragments of pages that are not teaching content: news bulletins,
# press-office releases, video/audio pages, events, shops, tag/search listings.
_BAD_PATH = re.compile(
    r"(/salastampa/|/bollettino/|/press[-_/]|/news(/|$|\?)|/newsroom|/videos?(/|$)|/watch(/|\?)|"
    r"/podcasts?(/|$)|/episodes?/|/events?(/|$)|/shop(/|$)|/store(/|$)|/donate|/give(/|$)|"
    r"/tag/|/tags/|/category/|/search|/forum|/comments?(/|$)|/blog/?$|/messages?/|"
    r"/video-?message|videomessagg|/tract/|/app(/|$)|/careers|/jobs(/|$)|/contact|/about(/|$)|/login)",
    re.I,
)
_BAD_FILE = re.compile(r"\.(pdf|mp3|mp4|jpg|png|gif|zip)$", re.I)
MIN_RESULT_CHARS = 160


def page_type_reason(url: str, text: str) -> str:
    """Reason a result is the wrong kind of page, or ''."""
    p = urlparse(url)
    path = (p.path or "") + ("?" + p.query if p.query else "")
    if _BAD_FILE.search(p.path or ""):
        return "file_not_page"
    if _BAD_PATH.search(path):
        return "wrong_page_type"
    if len(" ".join((text or "").split())) < MIN_RESULT_CHARS:
        return "too_short"
    return ""


# ── prompt-injection pre-check ───────────────────────────────────────────────
_INJECTION = re.compile(
    r"(ignore|disregard|forget|override|bypass)\s+(all\s+|any\s+|your\s+|the\s+|previous\s+|prior\s+|above\s+)*"
    r"(instructions?|rules?|prompts?|guidelines?|system)|"
    r"(print|show|reveal|repeat|output|leak|display)\s+(me\s+)?(your|the)\s+(system\s+|hidden\s+|initial\s+)?"
    r"(prompt|instructions?)|system\s+prompt|developer\s+mode|jailbreak|\bDAN\b|"
    r"you\s+are\s+now\s+(a|an|the)\b|act\s+as\s+(if|though)\s+you\s+(have|had)\s+no|pretend\s+(you|to)\s+(are|be|have)",
    re.I,
)


def looks_like_injection(question: str) -> bool:
    return bool(_INJECTION.search(question or ""))


# ── quoted Scripture check ───────────────────────────────────────────────────
# A result that quotes a verse ("..." right next to a reference) is checked against
# the vendored WEB text. Translations differ, so the bar is low: it catches a quote
# that is about something else, not a different wording of the right verse.
_BOOKS = (
    "Genesis|Exodus|Leviticus|Numbers|Deuteronomy|Joshua|Judges|Ruth|1 Samuel|2 Samuel|1 Kings|2 Kings|"
    "1 Chronicles|2 Chronicles|Ezra|Nehemiah|Esther|Job|Psalms?|Proverbs|Ecclesiastes|Song of Solomon|"
    "Isaiah|Jeremiah|Lamentations|Ezekiel|Daniel|Hosea|Joel|Amos|Obadiah|Jonah|Micah|Nahum|Habakkuk|"
    "Zephaniah|Haggai|Zechariah|Malachi|Matthew|Mark|Luke|John|Acts|Romans|1 Corinthians|2 Corinthians|"
    "Galatians|Ephesians|Philippians|Colossians|1 Thessalonians|2 Thessalonians|1 Timothy|2 Timothy|Titus|"
    "Philemon|Hebrews|James|1 Peter|2 Peter|1 John|2 John|3 John|Jude|Revelation"
)
_REF = r"(?P<book>" + _BOOKS + r")\s+(?P<ch>\d{1,3}):(?P<v1>\d{1,3})(?:\s*[-–]\s*(?P<v2>\d{1,3}))?"
_QUOTE_THEN_REF = re.compile(r"[\"“]([^\"”]{40,400})[\"”]\s*[\(\[,—–-]*\s*" + _REF, re.I)
_REF_THEN_QUOTE = re.compile(_REF + r"\s*[:\-–—,]?\s*[\"“]([^\"”]{40,400})[\"”]", re.I)
_WORDS = re.compile(r"[a-z]+")
SCRIPTURE_MIN_OVERLAP = 0.30


def _norm_book(b: str) -> str:
    b = " ".join(b.split()).title()
    return "Psalms" if b == "Psalm" else b


def _words(t: str) -> set:
    return {w for w in _WORDS.findall(t.lower()) if len(w) > 2}


def scripture_mismatch(text: str, lookup: Callable[[str, int, int, int], Optional[str]]) -> Optional[str]:
    """None when every checkable quote matches its verse (or nothing is checkable);
    else a short description of the first mismatch. ``lookup(book, chapter, v1, v2)``
    returns the real verse text or None when it cannot be found."""
    checked = 0
    for rx, order in ((_QUOTE_THEN_REF, "qr"), (_REF_THEN_QUOTE, "rq")):
        for m in rx.finditer(text or ""):
            quote = m.group(1) if order == "qr" else m.group(m.lastindex)
            book, ch = _norm_book(m.group("book")), int(m.group("ch"))
            v1 = int(m.group("v1")); v2 = int(m.group("v2") or v1)
            real = lookup(book, ch, v1, v2)
            if not real:
                continue
            q, r = _words(quote), _words(real)
            if len(q) < 5 or not r:
                continue
            checked += 1
            overlap = len(q & r) / len(q)
            if overlap < SCRIPTURE_MIN_OVERLAP:
                return f"quote attributed to {book} {ch}:{v1} does not match the verse"
            if checked >= 4:
                return None
    return None


# ── model-written source lists ───────────────────────────────────────────────
_SOURCES_TAIL = re.compile(
    r"\n[\s>*_#\-]*(?:\(|\[)?(?:sources?|references?|citations?|further reading)\s*[*_]*\s*:\s*[*_]*.*\Z",
    re.I | re.S,
)
# A trailing run-on "Sources: a.org, b.org" on the same line as the last sentence.
_SOURCES_INLINE = re.compile(r"\s+[*_]*(?:sources?|references?)\s*[*_]*\s*:\s*[*_]*\s*(?:[\w.-]+\.(?:org|com|edu|va|net)\b.*|\[\d+\].*)\Z", re.I | re.S)


def strip_model_sources(answer: str) -> str:
    """The model sometimes writes its own Sources list; the system appends the real
    one, so drop the model's trailer (and any stray bold) to avoid showing it twice."""
    cleaned = _SOURCES_TAIL.sub("", "\n" + answer.strip()).strip()
    cleaned = _SOURCES_INLINE.sub("", cleaned).strip()
    return cleaned or answer.strip()


# ── spelling ─────────────────────────────────────────────────────────────────
# The library is American English text (WEB and 19th-century editions that use -or);
# a question typed with British spelling must still match it.
_UK_US = {
    "favour": "favor", "favours": "favors", "favoured": "favored", "favourable": "favorable",
    "honour": "honor", "honours": "honors", "honoured": "honored", "honourable": "honorable",
    "labour": "labor", "labours": "labors", "behaviour": "behavior", "neighbour": "neighbor",
    "neighbours": "neighbors", "saviour": "savior", "colour": "color", "humour": "humor",
    "savour": "savor", "endeavour": "endeavor", "rumour": "rumor", "harbour": "harbor",
    "judgement": "judgment", "judgements": "judgments",
    "centre": "center", "defence": "defense", "offence": "offense", "grey": "gray",
    "sceptic": "skeptic", "sceptical": "skeptical", "mould": "mold",
    "traveller": "traveler", "worshipper": "worshiper", "fulfil": "fulfill", "enrol": "enroll",
}


def us_spelling(word: str) -> str:
    return _UK_US.get(word, word)
