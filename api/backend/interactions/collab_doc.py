"""CRDT document rules for live notes: seeding, reading, validating, server
edits and the streamed content filter. Pure functions over a pycrdt ``Doc``; no
database or network.

Index units: pycrdt ``Text`` positions are UTF-8 BYTES (protocol section 3);
every helper here takes Python string indices and converts with ``_b``.
"""
from __future__ import annotations

import base64
import difflib
import re
import secrets
from collections import Counter

from better_profanity import profanity
from pycrdt import Doc, Map, Text

from backend.interactions.bible_text import is_valid_reference
from backend.interactions.collab_html import (
    ATTR_KEYS, COLOR_RE, html_to_runs, merge_runs, plain_text, runs_to_html,
)
from backend.moderation import content_filter  # noqa: F401  (loads the wordlist)

ROOTS = frozenset({"body", "title", "verses"})
MAX_TITLE_CHARS = 1000
MAX_VERSES = 500
_MAX_DIFF_CELLS = 4_000_000  # changed tokens old x new


class InvalidDoc(ValueError):
    """The document breaks the protocol's document model."""


def new_client_id() -> int:
    return secrets.randbits(32)


def new_doc(client_id: int | None = None) -> Doc:
    return Doc(client_id=new_client_id() if client_id is None else client_id)


def body_of(doc: Doc) -> Text:
    return doc.get("body", type=Text)


def title_of(doc: Doc) -> Text:
    return doc.get("title", type=Text)


def verses_of(doc: Doc) -> Map:
    return doc.get("verses", type=Map)


def state_vector(doc: Doc) -> dict[int, int]:
    return decode_state_vector(doc.get_state())


def decode_state_vector(data: bytes) -> dict[int, int]:
    """lib0 varuint pairs: count, then (client, clock)."""
    pos = 0

    def varuint() -> int:
        nonlocal pos
        value = shift = 0
        while True:
            if pos >= len(data) or shift > 63:
                raise InvalidDoc("bad state vector")
            byte = data[pos]
            pos += 1
            value |= (byte & 0x7F) << shift
            shift += 7
            if byte < 0x80:
                return value

    out = {}
    count = varuint()
    if count > len(data):
        raise InvalidDoc("bad state vector")
    for _ in range(count):
        client = varuint()
        out[client] = varuint()
    return out


def b64(data: bytes) -> str:
    return base64.b64encode(data).decode("ascii")


def _b(s: str, index: int) -> int:
    return len(s[:index].encode("utf-8"))


def _full_attrs(attrs: dict) -> dict:
    return {k: attrs.get(k) for k in ATTR_KEYS}


def insert(text: Text, index: int, value: str, attrs: dict | None = None) -> None:
    current = str(text)
    if attrs is None:
        text.insert(_b(current, index), value)
    else:
        text.insert(_b(current, index), value, _full_attrs(attrs))


def delete(text: Text, start: int, end: int) -> None:
    current = str(text)
    if end > start:
        del text[_b(current, start):_b(current, end)]


# -- read --------------------------------------------------------------------

def body_runs(doc: Doc) -> list[tuple[str, dict]]:
    """Validated body runs; raises InvalidDoc on embeds or unknown attributes."""
    runs = []
    for value, attrs in body_of(doc).diff():
        if not isinstance(value, str) or "\x00" in value:
            raise InvalidDoc("non-string content")
        clean = {}
        for key, val in (attrs or {}).items():
            if val is None:
                continue
            if key not in ATTR_KEYS:
                raise InvalidDoc("unknown attribute")
            if key == "c":
                if not isinstance(val, str) or not COLOR_RE.fullmatch(val):
                    raise InvalidDoc("bad color")
            elif val is not True:
                raise InvalidDoc("bad attribute value")
            clean[key] = val
        runs.append((value, clean))
    return merge_runs(runs)


def title_str(doc: Doc) -> str:
    parts = []
    for value, attrs in title_of(doc).diff():
        if not isinstance(value, str) or any(v is not None for v in (attrs or {}).values()):
            raise InvalidDoc("title must be plain text")
        parts.append(value)
    title = "".join(parts)
    if "\n" in title or "\r" in title or "\x00" in title:
        raise InvalidDoc("title has line breaks")
    return title


def verses_map(doc: Doc) -> dict:
    return verses_of(doc).to_py() or {}


def verse_rows(doc: Doc) -> list[tuple[str, str, str]]:
    """``(book, chapter, verse)`` in display order."""
    rows = []
    for key, _ in sorted(verses_map(doc).items(), key=lambda kv: (float(kv[1]), kv[0])):
        parts = key.split("|")
        if len(parts) == 3:
            rows.append((parts[0], parts[1], parts[2]))
    return rows


def validate(doc: Doc, known_verses: set[str]) -> tuple[list, str]:
    """Check the whole document model. Returns ``(body runs, title)``.

    Verse keys already in ``known_verses`` are not re-checked against the Bible
    dataset (existing notes may hold references the dataset does not know).
    """
    if not set(doc.keys()) <= ROOTS:
        raise InvalidDoc("unknown root")
    runs = body_runs(doc)
    title = title_str(doc)
    if len(title) > MAX_TITLE_CHARS:
        raise InvalidDoc("title too long")
    verses = verses_map(doc)
    if len(verses) > MAX_VERSES:
        raise InvalidDoc("too many verses")
    for key, value in verses.items():
        if isinstance(value, bool) or not isinstance(value, (int, float)) or value != value \
                or abs(value) == float("inf"):
            raise InvalidDoc("bad verse order")
        if key in known_verses:
            continue
        parts = key.split("|")
        # ASCII digits only: Postgres rejects other digits, which would stall materialization.
        if len(parts) != 3 or "\x00" in key or not (key.isascii() and parts[1].isdigit() and parts[2].isdigit()) \
                or not is_valid_reference(parts[0], int(parts[1]), int(parts[2])):
            raise InvalidDoc("bad verse reference")
    return runs, title


# -- server edits ------------------------------------------------------------

def _clean_title(title: str | None) -> str:
    return " ".join((title or "").replace("\x00", "").splitlines())[:MAX_TITLE_CHARS]


def seed(doc: Doc, html: str | None, title: str | None, verses: list) -> None:
    """Fill an empty document from a stored note. ``verses``: (book, chapter, verse)."""
    body = body_of(doc)
    head = title_of(doc)
    marks = verses_of(doc)
    with doc.transaction():
        offset = 0
        for value, attrs in html_to_runs(html):
            body.insert(offset, value, _full_attrs(attrs))
            offset += len(value.encode("utf-8"))
        cleaned = _clean_title(title)
        if cleaned:
            head.insert(0, cleaned)
        for position, (book, chapter, verse) in enumerate(verses):
            marks[f"{book}|{chapter}|{verse}"] = position


_TOKEN_RE = re.compile(r"\s|\w+|[^\w\s]")


def _tokens(runs) -> list[tuple[str, tuple]]:
    return [(tok, tuple(sorted(attrs.items())))
            for value, attrs in runs for tok in _TOKEN_RE.findall(value)]


def _opcodes(old, new) -> list[tuple[str, int, int, int, int]]:
    """difflib opcodes with bounded work: it is quadratic on repetitive text and
    runs on the event loop. Shared ends are trimmed; a large changed middle is
    replaced whole."""
    limit = min(len(old), len(new))
    p = 0
    while p < limit and old[p] == new[p]:
        p += 1
    s = 0
    while s < limit - p and old[-1 - s] == new[-1 - s]:
        s += 1
    a, b = old[p:len(old) - s], new[p:len(new) - s]
    if len(a) * len(b) > _MAX_DIFF_CELLS:
        return [("replace", p, p + len(a), p, p + len(b))]
    return [(tag, i1 + p, i2 + p, j1 + p, j2 + p)
            for tag, i1, i2, j1, j2 in difflib.SequenceMatcher(None, a, b, autojunk=False).get_opcodes()]


def apply_note(doc: Doc, html: str, title: str, verses: list) -> None:
    """Change the document into ``(html, title, verses)`` with minimal edits
    (legacy whole-note PUT). Untouched text keeps its CRDT identity."""
    old, new = _tokens(body_runs(doc)), _tokens(html_to_runs(html))
    body, head, marks = body_of(doc), title_of(doc), verses_of(doc)
    old_title, new_title = str(head), _clean_title(title)
    starts = [0]
    for tok, _ in old:
        starts.append(starts[-1] + len(tok))
    ops = _opcodes(old, new)
    with doc.transaction():
        # From the end, so earlier offsets stay valid.
        for tag, i1, i2, j1, j2 in reversed(ops):
            if tag == "equal":
                continue
            delete(body, starts[i1], starts[i2])
            at = starts[i1]
            for value, attrs in merge_runs((tok, dict(a)) for tok, a in new[j1:j2]):
                insert(body, at, value, attrs)
                at += len(value)
        if new_title != old_title:
            for tag, i1, i2, j1, j2 in reversed(_opcodes(old_title, new_title)):
                if tag != "equal":
                    delete(head, i1, i2)
                    if j2 > j1:
                        insert(head, i1, new_title[j1:j2])
        wanted = {f"{b}|{c}|{v}": i for i, (b, c, v) in enumerate(verses[:MAX_VERSES])}
        for key in list(verses_map(doc)):
            if key not in wanted:
                del marks[key]
        current = verses_map(doc)
        for key, order in wanted.items():
            if current.get(key) != order:
                marks[key] = order


# -- content filter ------------------------------------------------------------
#
# The wordlist check runs on the words around each change, never on every
# keystroke of the whole note. A word still being typed at the caret is let
# through and settled later (masked if it is still flagged).

_WORD_RE = re.compile(r"[\w@$*]+")
_PHRASE_WORDS = 4
_SCAN_WORDS = 40
_TYPING_CHARS = 3
_CONTEXT_WORDS = 3


def flagged_spans(text: str) -> list[tuple[int, int, str]]:
    """``(start, end, lowercased match)`` for each flagged word or phrase."""
    if not text:
        return []
    found = []
    offset = 0
    for line in text.split("\n"):
        if line:
            words = [m.span() for m in _WORD_RE.finditer(line)]
            i = clean_until = 0
            while i < len(words):
                if i >= clean_until:  # skip clean stretches: a long line blocks the event loop
                    clean_until = min(i + _SCAN_WORDS, len(words))
                    last = min(clean_until + _PHRASE_WORDS - 1, len(words)) - 1
                    if not profanity.contains_profanity(line[words[i][0]:words[last][1]]):
                        i = clean_until
                        continue
                for n in range(1, _PHRASE_WORDS + 1):
                    if i + n > len(words):
                        i += 1
                        break
                    start, end = words[i][0], words[i + n - 1][1]
                    if profanity.contains_profanity(line[start:end]):
                        # Trim leading words the match does not need.
                        k = i
                        while k < i + n - 1 and profanity.contains_profanity(line[words[k + 1][0]:end]):
                            k += 1
                        start = words[k][0]
                        found.append((offset + start, offset + end, line[start:end].lower()))
                        i += n
                        break
                else:
                    i += 1
        offset += len(line) + 1
    return found


def _changed(old: str, new: str) -> tuple[int, int, int]:
    """``(prefix length, old changed end, new changed end)``."""
    limit = min(len(old), len(new))
    p = 0
    while p < limit and old[p] == new[p]:
        p += 1
    s = 0
    while s < limit - p and old[-1 - s] == new[-1 - s]:
        s += 1
    return p, len(old) - s, len(new) - s


def _window(text: str, start: int, end: int) -> tuple[int, int]:
    """Widen ``[start, end)`` by a few whole words on each side."""
    left = start
    for _ in range(_CONTEXT_WORDS + 1):
        while left > 0 and text[left - 1].isspace():
            left -= 1
        while left > 0 and not text[left - 1].isspace():
            left -= 1
    right = end
    for _ in range(_CONTEXT_WORDS + 1):
        while right < len(text) and text[right].isspace():
            right += 1
        while right < len(text) and not text[right].isspace():
            right += 1
    return left, right


def check_change(old: str, new: str) -> tuple[str, str | None, int]:
    """Filter one change: ``("ok"|"pending"|"reject", matched word, edit end)``.

    ``pending``: the only new match is the word being typed right now.
    """
    if old == new:
        return "ok", None, -1
    p, old_end, new_end = _changed(old, new)
    a, b = _window(old, p, old_end)
    c, d = _window(new, p, new_end)
    added = Counter(m for _, _, m in flagged_spans(new[c:d])) - \
        Counter(m for _, _, m in flagged_spans(old[a:b]))
    if not added:
        return "ok", None, new_end
    spans = [(c + s, c + e, m) for s, e, m in flagged_spans(new[c:d]) if m in added]
    matched = spans[0][2]
    typing = new_end - p <= _TYPING_CHARS
    if typing and all(e == new_end for _, e, _ in spans) and \
            (new_end == len(new) or not new[new_end].isalnum()):
        return "pending", matched, new_end
    return "reject", matched, new_end


def mask_new_matches(doc: Doc, baseline_body: str, baseline_title: str) -> list[tuple[str, str]]:
    """Replace flagged words that the stored note did not already have with
    ``*``, keeping length and formatting. Returns ``[(field, word)]``."""
    masked: list[tuple[str, str]] = []
    for field, text, current, baseline in (
        ("text", body_of(doc), plain_text(body_runs(doc)), baseline_body),
        ("title", title_of(doc), title_str(doc), baseline_title),
    ):
        allowed = Counter(m for _, _, m in flagged_spans(baseline))
        bad = []
        for start, end, match in flagged_spans(current):
            if allowed[match] > 0:
                allowed[match] -= 1
            else:
                bad.append((start, end, match))
        if not bad:
            continue
        runs = body_runs(doc) if field == "text" else None
        with doc.transaction():
            for start, end, match in reversed(bad):
                attrs = None
                if runs is not None:
                    pos = 0
                    for value, a in runs:
                        if pos <= start < pos + len(value):
                            attrs = a
                            break
                        pos += len(value)
                delete(text, start, end)
                insert(text, start, "*" * (end - start), attrs)
                masked.append((field, match))
    return masked


def render(runs) -> str:
    return runs_to_html(runs)
