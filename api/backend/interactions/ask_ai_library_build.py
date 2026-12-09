"""Pure logic behind ``scripts/build_ask_ai_library.py`` (task
20261208-ask-ai-trusted-sources): manifest validation (the licence gate),
text cleaning, structure-aware chunking and scripture chunking. No network and
no database in here, so it is unit-testable and importable by the tests.

Licence gate (``validate_manifest``). An entry is refused unless:
- it has a ``licence_basis`` text;
- its author matches the trust allowlist (``ask_ai_trust_data.match_author``,
  denylist wins) and its ``tradition`` equals that author's tradition;
- it comes from an allowed host (gutenberg.org, archive.org, wikisource.org) or
  is the vendored WEB; CCEL, New Advent, Bible Gateway and similar sites are
  never accepted;
- for a non-vendored work: the edition year is before 1929 (US public domain
  turns on the copy's publication year) and the author's death year is recorded, no modern translation and no modern editorial matter are
  declared, and any translation is declared public domain;
- ``status`` is ``confirmed`` before it may be loaded (``candidate`` entries
  validate but are skipped by the loader until step 3 confirms them).

Chunking. Paragraph-aligned chunks of up to 350 words (typically 200-350; shorter at the end
of a section) with a one-paragraph overlap, split on the work's own structure so each chunk has a locator such as
"Book II, Chapter 3" ("Book II, Chapter 3 (part 2)" when a section spans
several chunks). A chunk never crosses a heading. Text before the first
structural heading (title pages, licence text, introductions) is dropped.
Scripture is chunked as passages of 3-8 verses within one chapter.
"""
from __future__ import annotations

import hashlib
import json
import re
from dataclasses import dataclass
from pathlib import Path
from typing import Iterable
from urllib.parse import urlparse

from backend.interactions import ask_ai_trust_data

REPO_ROOT = Path(__file__).resolve().parents[3]
MANIFEST_PATH = REPO_ROOT / "api" / "config" / "ask_ai_library_manifest.json"
LOCK_PATH = REPO_ROOT / "api" / "config" / "ask_ai_library_lock.json"

ALLOWED_HOSTS = ("gutenberg.org", "archive.org", "wikisource.org")
# Never accepted, even if someone adds them to a manifest entry: their page text
# may be old but the site's compilation and reuse terms are unverified.
REFUSED_HOSTS = ("ccel.org", "newadvent.org", "biblegateway.com", "biblehub.com",
                 "blueletterbible.org", "bible.com", "esv.org", "catholic.org")
KINDS = ("gutenberg", "internet_archive", "wikisource", "vendored")
STATUSES = ("candidate", "confirmed")
MAX_PD_YEAR = 1928  # published before 1929 is public domain in the US

TARGET_MAX_WORDS = 350
OVERLAP_MAX_WORDS = 150
MIN_SECTION_WORDS = 25
HEADING_MAX_WORDS = 30
SCRIPTURE_MIN_VERSES = 3
SCRIPTURE_MAX_VERSES = 8
SCRIPTURE_TARGET_VERSES = 6

_SLUG_RE = re.compile(r"^[a-z0-9]+(?:-[a-z0-9]+)*$")
_ROMAN = r"[IVXLCDM]+"
_NUM = rf"(?:{_ROMAN}|\d+)"


class ManifestError(ValueError):
    """The manifest failed the licence or shape gate. The message lists every problem."""


# ── Structure profiles ───────────────────────────────────────────────────────
# Each profile is an ordered list of heading levels. Matching a level clears
# deeper levels. ``label`` is formatted with the regex groups (1-based).
_ORD = (r"(?:FIRST|SECOND|THIRD|FOURTH|FIFTH|SIXTH|SEVENTH|EIGHTH|NINTH|TENTH|ELEVENTH|TWELFTH|THIRTEENTH|"
        r"FOURTEENTH|FIFTEENTH|SIXTEENTH|SEVENTEENTH|EIGHTEENTH|NINETEENTH|TWENTIETH|TWENTY-FIRST|TWENTY-SECOND)")
# "BOOK II", "BOOK FIRST." and "THE FIRST BOOK" (exactly one of the two groups matches).
_BOOK = (rf"^\s*(?:(?:BOOK|Book)\s+({_NUM}|{_ORD})|THE\s+({_ORD})\s+BOOK)\b", "Book {1}{2}")
_PART = (rf"^\s*PART\s+({_NUM}|FIRST|SECOND|THIRD|FOURTH)\b", "Part {1}")
_CHAPTER = (rf"^\s*(?:CHAPTER|Chapter|CHAP\.)\s+({_NUM})\b", "Chapter {1}")
_PROFILES: dict[str, list[tuple[str, str]]] = {
    "book_chapter": [_BOOK, _CHAPTER],
    "part_chapter": [_PART, _CHAPTER],
    "chapter": [_CHAPTER],
    "summa": [(r"^\s*(?:QUESTION|Question|Q\.)\s*(\d+)\b", "Question {1}"),
              (r"^\s*(?:ARTICLE|Article)\s+(\d+)\b", "Article {1}")],
    "homily": [(rf"^\s*(?:HOMILY|Homily)\s+({_NUM})\b", "Homily {1}")],
    "psalm": [(rf"^\s*(?:PSALM|Psalm)\s+(\d+|{_ROMAN})\b", "Psalm {1}")],
    "section": [(rf"^\s*(?:SECTION|Section|ARTICLE|Article)\s+({_NUM})\b", "Section {1}"),
                (rf"^\s*({_ROMAN})\.?\s*$", "Section {1}")],
    "catechism": [(r"^\s*((?:THE\s+)?[A-Z][A-Z ,'-]{5,70})\s*$", "{1}")],
    # No headings in the work: locator is "Part N" by position. Explicit opt-in only.
    "blocks": [],
    "scripture": [],
}
PROFILES = tuple(_PROFILES)


@dataclass(frozen=True)
class Chunk:
    locator: str
    text: str
    words: int


# ── Manifest ─────────────────────────────────────────────────────────────────
def load_manifest(path: Path | str = MANIFEST_PATH) -> dict:
    try:
        raw = json.loads(Path(path).read_text(encoding="utf-8"))
    except FileNotFoundError:
        raise ManifestError(f"manifest not found: {path}") from None
    except json.JSONDecodeError as e:
        raise ManifestError(f"manifest is not valid JSON: {e}") from None
    if not isinstance(raw, dict) or not isinstance(raw.get("sources"), list):
        raise ManifestError("manifest needs a top-level object with a 'sources' list")
    return raw


def _host_ok(url: str) -> tuple[bool, str]:
    p = urlparse(url)
    host = (p.hostname or "").lower()
    if p.scheme != "https" or not host:
        return False, "url must be https"
    for h in REFUSED_HOSTS:
        if host == h or host.endswith("." + h):
            return False, f"host {host} is refused (terms unverified)"
    for h in ALLOWED_HOSTS:
        if host == h or host.endswith("." + h):
            return True, ""
    return False, f"host {host} is not one of {ALLOWED_HOSTS}"


def host_allowed(url: str) -> bool:
    return _host_ok(url)[0]


def validate_entry(e: dict, *, repo_root: Path = REPO_ROOT) -> list[str]:
    """Every licence or shape problem with one entry (empty list means it passes)."""
    errs: list[str] = []
    sid = e.get("source_id") if isinstance(e, dict) else None
    tag = f"{sid!r}" if isinstance(sid, str) else "<entry>"

    def bad(msg: str) -> None:
        errs.append(f"{tag}: {msg}")

    if not isinstance(e, dict):
        return ["<entry>: must be an object"]
    if not isinstance(sid, str) or not _SLUG_RE.match(sid):
        bad("source_id must be a lowercase slug")
    for k in ("author", "work"):
        if not isinstance(e.get(k), str) or not e[k].strip():
            bad(f"{k} is required")
    basis = e.get("licence_basis")
    if not isinstance(basis, str) or len(basis.strip()) < 40:
        bad("licence_basis is required (a sentence saying why this text is public domain)")
    author = ask_ai_trust_data.match_author(e.get("author") or "")
    if author is None:
        bad(f"author {e.get('author')!r} is not on the trusted allowlist (or is denied)")
    tradition = e.get("tradition")
    if author is not None and tradition != author.tradition:
        bad(f"tradition {tradition!r} must equal the allowlist tradition {author.tradition!r}")
    if e.get("status") not in STATUSES:
        bad(f"status must be one of {STATUSES}")
    if e.get("structure") not in _PROFILES:
        bad(f"structure must be one of {PROFILES}")
    ex = e.get("extract")
    if ex is not None:
        if not isinstance(ex, dict) or set(ex) - {"start", "end"}:
            bad("extract must be null or an object with optional start and end regexes")
        else:
            for k, v in ex.items():
                if v is None:
                    continue
                try:
                    re.compile(v)
                except (re.error, TypeError):
                    bad(f"extract.{k} is not a valid regex")

    acq = e.get("acquisition")
    pd = e.get("public_domain")
    if not isinstance(acq, dict) or acq.get("kind") not in KINDS:
        bad(f"acquisition.kind must be one of {KINDS}")
        return errs
    if not isinstance(pd, dict):
        bad("public_domain block is required")
        return errs
    if pd.get("modern_translation") is not False:
        bad("public_domain.modern_translation must be false (a modern translation is never ingested)")
    if pd.get("modern_editorial_matter") is not False:
        bad("public_domain.modern_editorial_matter must be false (modern notes or introductions are never ingested)")

    if acq["kind"] == "vendored":
        if pd.get("declared_public_domain") is not True:
            bad("a vendored source needs public_domain.declared_public_domain: true")
        doc = acq.get("licence_doc")
        if not isinstance(doc, str) or not (repo_root / doc).is_file():
            bad("a vendored source needs acquisition.licence_doc pointing at an existing repo file")
        path = acq.get("path")
        if not isinstance(path, str) or not (repo_root / path).is_file():
            bad("a vendored source needs acquisition.path pointing at an existing repo file")
        sha = acq.get("sha256")
        if not isinstance(sha, str) or not re.fullmatch(r"[0-9a-f]{64}", sha):
            bad("a vendored source needs acquisition.sha256")
    else:
        ok, why = _host_ok(acq.get("url") or "")
        if not ok:
            bad(f"acquisition.url: {why}")
        # US public domain turns on the publication year of the copy we ingest, not on the
        # author's death (a 1908 book by an author who died in 1936 is public domain).
        v = e.get("edition_year")
        if not isinstance(v, int) or isinstance(v, bool) or v > MAX_PD_YEAR:
            bad(f"edition_year must be an integer no later than {MAX_PD_YEAR} (public domain in the US)")
        v = e.get("author_died")
        if not isinstance(v, int) or isinstance(v, bool):
            bad("author_died is required (recorded for the licence record)")
        tr = e.get("translator")
        if tr:
            if pd.get("translation_public_domain") is not True:
                bad("a translated work needs public_domain.translation_public_domain: true")
        elif pd.get("translation_public_domain") not in (None,):
            bad("translation_public_domain must be null when there is no translator")
        if e.get("status") == "confirmed":
            if pd.get("edition_year_confirmed") is not True:
                bad("a confirmed entry needs public_domain.edition_year_confirmed: true")
    if e.get("status") == "confirmed":
        if not e.get("verified_by") or not e.get("verified_at"):
            bad("a confirmed entry needs verified_by and verified_at")
    return errs


def validate_manifest(manifest: dict, *, repo_root: Path = REPO_ROOT) -> list[dict]:
    """Return the entries, or raise ManifestError listing every problem."""
    errs: list[str] = []
    seen: set[str] = set()
    for e in manifest.get("sources", []):
        errs.extend(validate_entry(e, repo_root=repo_root))
        sid = e.get("source_id") if isinstance(e, dict) else None
        if sid in seen:
            errs.append(f"{sid!r}: duplicate source_id")
        seen.add(sid)
    if errs:
        raise ManifestError("; ".join(errs))
    return list(manifest["sources"])


def loadable(entries: Iterable[dict]) -> list[dict]:
    """Entries the loader will ingest: only ``confirmed`` ones."""
    return [e for e in entries if e.get("status") == "confirmed"]


# ── Lock file (sha256 of each fetched file) ──────────────────────────────────
def load_lock(path: Path | str = LOCK_PATH) -> dict:
    p = Path(path)
    if not p.exists():
        return {"version": 1, "files": {}}
    return json.loads(p.read_text(encoding="utf-8"))


def write_lock(lock: dict, path: Path | str = LOCK_PATH) -> None:
    Path(path).write_text(json.dumps(lock, indent=2, sort_keys=True, ensure_ascii=False) + "\n", encoding="utf-8")


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


# ── Cleaning ─────────────────────────────────────────────────────────────────
_PG_START = re.compile(r"\*{3}\s*START OF (?:THE|THIS) PROJECT GUTENBERG EBOOK[^\n]*\*{3}[^\n]*\n", re.I)
_PG_END = re.compile(r"\*{3}\s*END OF (?:THE|THIS) PROJECT GUTENBERG EBOOK", re.I)
_PG_NOISE_PARA = re.compile(
    r"^\s*(?:\[?\s*(?:Produced|Transcribed|E-?text prepared|This e-?book was (?:prepared|produced)|"
    r"Transcriber|Proofread|Updated editions)\b)", re.I)


class CleanError(ValueError):
    pass


def strip_gutenberg(text: str) -> str:
    """Keep only the work between the Gutenberg START and END markers."""
    m = _PG_START.search(text)
    if not m:
        raise CleanError("Gutenberg START marker not found (not a Project Gutenberg text, or the format changed)")
    body = text[m.end():]
    e = _PG_END.search(body)
    if not e:
        raise CleanError("Gutenberg END marker not found")
    return body[:e.start()]


def _normalise(text: str) -> str:
    text = text.replace("\r\n", "\n").replace("\r", "\n").lstrip("﻿")
    text = re.sub(r"-\n(?=[a-z])", "", text)  # OCR end-of-line hyphenation
    text = re.sub(r"\[Pg\s*\w+\]|\{\d+\}", "", text)  # Gutenberg page markers
    text = re.sub(r"\[Illustration[^\]]*\]", "", text)
    return text


def clean_text(raw: str, *, kind: str, extract: dict | None = None) -> str:
    """Boilerplate-free text of the work (still hard-wrapped), ready to paragraph-split."""
    text = raw
    if kind == "gutenberg":
        text = strip_gutenberg(text)
    text = _normalise(text)
    ex = extract or {}
    if ex.get("start"):
        m = re.search(ex["start"], text, re.M)
        if not m:
            raise CleanError(f"extract.start did not match: {ex['start']!r}")
        text = text[m.start():]
    if ex.get("end"):
        m = re.search(ex["end"], text, re.M)
        if not m:
            raise CleanError(f"extract.end did not match: {ex['end']!r}")
        text = text[:m.start()]
    return text


def _paragraphs(text: str) -> list[str]:
    out = []
    for block in re.split(r"\n\s*\n", text):
        lines = [ln.strip() for ln in block.split("\n") if ln.strip()]
        # IA OCR page numbers: a line that is only digits or a roman numeral.
        lines = [ln for ln in lines if not re.fullmatch(r"\d{1,4}|[ivxlcdm]{1,7}", ln, re.I)]
        para = re.sub(r"\s+", " ", " ".join(lines)).strip()
        if not para or "project gutenberg" in para.lower() or _PG_NOISE_PARA.match(para):
            continue
        out.append(para)
    return out


# ── Chunking ─────────────────────────────────────────────────────────────────
def _words(s: str) -> int:
    return len(s.split())


def _split_long(para: str) -> list[str]:
    """Split a paragraph over TARGET_MAX_WORDS at sentence ends."""
    if _words(para) <= TARGET_MAX_WORDS:
        return [para]
    sentences = re.split(r"(?<=[.!?;:])\s+", para)
    out, cur = [], []
    for s in sentences:
        if cur and _words(" ".join(cur)) + _words(s) > TARGET_MAX_WORDS:
            out.append(" ".join(cur))
            cur = []
        cur.append(s)
    if cur:
        out.append(" ".join(cur))
    # A sentence-less wall of text: hard split on words.
    final = []
    for p in out:
        w = p.split()
        for i in range(0, len(w), TARGET_MAX_WORDS):
            final.append(" ".join(w[i:i + TARGET_MAX_WORDS]))
    return final


def chunk_paragraphs(paras: list[str]) -> list[str]:
    """Group paragraphs into ~200-350 word chunks with a one-paragraph overlap."""
    units: list[str] = []
    for p in paras:
        units.extend(_split_long(p))
    chunks: list[list[str]] = []
    cur: list[str] = []
    cur_w = 0
    for u in units:
        w = _words(u)
        if cur and cur_w + w > TARGET_MAX_WORDS:
            chunks.append(cur)
            last = cur[-1]
            cur = [last] if _words(last) <= OVERLAP_MAX_WORDS else []
            cur_w = _words(" ".join(cur))
        cur.append(u)
        cur_w += w
    if cur:
        chunks.append(cur)
    # Fold a tiny trailing chunk (mostly overlap) into the previous one when it fits.
    if len(chunks) >= 2:
        tail_words = _words(" ".join(chunks[-1]))
        overlap = _words(chunks[-1][0]) if chunks[-1] and chunks[-2] and chunks[-1][0] == chunks[-2][-1] else 0
        if tail_words - overlap < 60 and _words(" ".join(chunks[-2])) + tail_words - overlap <= TARGET_MAX_WORDS + 100:
            extra = chunks.pop()
            chunks[-1].extend(extra[1:] if overlap else extra)
    return [" ".join(c) for c in chunks]


def _heading_label(profile: list[tuple[str, str]], para: str):
    """(level_index, label) when the paragraph is a heading of this profile."""
    if _words(para) > HEADING_MAX_WORDS:
        return None
    for i, (pat, label) in enumerate(profile):
        m = re.match(pat, para)
        if m:
            text = label
            for gi, g in enumerate(m.groups(), start=1):
                g = (g or "").strip()
                if re.fullmatch(_ORD, g):
                    g = g.title()
                if len(profile) == 1 and profile[0][1] == "{1}":
                    g = g.title()
                text = text.replace("{%d}" % gi, g)
            return i, text
    return None


def chunk_work(text: str, structure: str) -> list[Chunk]:
    """Chunks (with locators) for one cleaned work. Raises CleanError when a
    heading profile finds no headings (fail loud, never guess a structure)."""
    if structure not in _PROFILES or structure == "scripture":
        raise CleanError(f"cannot chunk with structure {structure!r}")
    profile = _PROFILES[structure]
    paras = _paragraphs(text)
    if not paras:
        raise CleanError("no text after cleaning")
    sections: list[tuple[str, list[str]]] = []
    if not profile:
        sections.append(("", paras))
    else:
        levels: list[str | None] = [None] * len(profile)
        cur: list[str] | None = None
        cur_loc = ""
        for para in paras:
            h = _heading_label(profile, para)
            if h is not None:
                if cur is not None:
                    sections.append((cur_loc, cur))
                idx, label = h
                levels[idx] = label
                for j in range(idx + 1, len(levels)):
                    levels[j] = None
                cur_loc = ", ".join(x for x in levels if x)
                cur = []
            elif cur is not None:
                cur.append(para)
        if cur is not None:
            sections.append((cur_loc, cur))
        if not sections:
            raise CleanError(f"no headings matched structure {structure!r}")
    out: list[Chunk] = []
    blocks_n = 0
    for loc, body in sections:
        if sum(_words(p) for p in body) < MIN_SECTION_WORDS:
            continue  # table-of-contents lines and bare headings
        pieces = chunk_paragraphs(body)
        for i, piece in enumerate(pieces):
            if not profile:
                blocks_n += 1
                locator = f"Part {blocks_n}"
            else:
                locator = loc if len(pieces) == 1 else f"{loc} (part {i + 1})"
            out.append(Chunk(locator, piece, _words(piece)))
    if not out:
        raise CleanError("no chunks produced")
    return out


# ── Scripture ────────────────────────────────────────────────────────────────
def verse_groups(n: int) -> list[int]:
    """Sizes of consecutive passage chunks for a chapter of ``n`` verses (3-8
    verses each; a chapter under 3 verses is one chunk)."""
    if n <= 0:
        return []
    if n <= SCRIPTURE_MAX_VERSES:
        return [n]
    g = -(-n // SCRIPTURE_TARGET_VERSES)
    base, extra = divmod(n, g)
    return [base + (1 if i < extra else 0) for i in range(g)]


def chunk_chapter(book: str, chapter: int, verses: dict[int, str]) -> list[Chunk]:
    nums = sorted(v for v, t in verses.items() if t)
    out: list[Chunk] = []
    pos = 0
    for size in verse_groups(len(nums)):
        group = nums[pos:pos + size]
        pos += size
        text = " ".join(f"[{v}] {verses[v]}" for v in group)
        loc = f"{book} {chapter}:{group[0]}" if len(group) == 1 else f"{book} {chapter}:{group[0]}-{group[-1]}"
        out.append(Chunk(loc, text, _words(text)))
    return out


def chunk_scripture() -> list[Chunk]:
    """Passage chunks for all 66 books of the vendored WEB."""
    from backend.bibleHandling import web_source
    from backend.bibleHandling.bible_books import BOOK_CHAPTER_COUNTS

    out: list[Chunk] = []
    for book, count in BOOK_CHAPTER_COUNTS.items():
        chapters = web_source.extract_book(book)
        for ch in range(1, count + 1):
            raw = chapters.get(ch)
            if not raw:
                raise CleanError(f"WEB is missing {book} {ch}")
            verses = {v: web_source.clean_whitespace(t) for v, t in raw.items()}
            out.extend(chunk_chapter(book, ch, verses))
    return out
