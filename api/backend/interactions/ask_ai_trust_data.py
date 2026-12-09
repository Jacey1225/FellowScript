"""Loader and validator for the Ask AI trust data file (task
20261208-ask-ai-trusted-sources), ``api/config/ask_ai_trusted_sources.json``.

The file is the one place that decides who counts as trusted. Runtime admission
is by allowlist match only: nothing is ever admitted automatically. The
denylist always wins over the allowlist. This module only loads, validates and
answers author-name questions; the trust filter (step 4) applies it to library
chunks and web results with one shared rule.

Author matching is exact on a normalised name (case, accents and punctuation
folded away, ``Last, First`` also tried as ``First Last``) against an author's
``name`` and ``aliases``. There is no substring or fuzzy match, so "Lewis" or
"Augustine Smith" never matches by accident. Domains are stored as registrable
domains (no scheme, path or ``www.``); matching them against a URL is the
filter's job.
"""
from __future__ import annotations

import json
import re
import unicodedata
from dataclasses import dataclass
from functools import lru_cache
from pathlib import Path

from backend.config_loader import ConfigSectionError

TRUST_PATH = Path(__file__).resolve().parents[2] / "config" / "ask_ai_trusted_sources.json"
TRADITIONS = ("early-church", "catholic", "orthodox", "protestant", "scripture")
DOMAIN_TRADITIONS = ("ecumenical", "catholic", "orthodox", "protestant")
SCRIPTURE_AUTHOR_ID = "scripture-web"

_DOMAIN_RE = re.compile(r"^(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$")
_ID_RE = re.compile(r"^[a-z0-9]+(?:-[a-z0-9]+)*$")


@dataclass(frozen=True)
class Author:
    id: str
    name: str
    tradition: str
    aliases: tuple[str, ...]


@dataclass(frozen=True)
class TrustData:
    version: int
    authors: tuple[Author, ...]
    allowed_domains: dict[str, str]  # domain -> tradition
    denied_domains: frozenset[str]
    denied_author_names: frozenset[str]  # normalised names and aliases
    topic_synonyms: dict[str, tuple[str, ...]]
    _name_to_id: dict[str, str]

    def author_by_id(self, author_id: str) -> Author | None:
        for a in self.authors:
            if a.id == author_id:
                return a
        return None


def normalise_name(name: str) -> str:
    """Case, accents and punctuation folded away; whitespace collapsed."""
    s = unicodedata.normalize("NFKD", name or "")
    s = "".join(c for c in s if not unicodedata.combining(c)).lower()
    s = re.sub(r"[^a-z0-9]+", " ", s)
    return s.strip()


def _name_variants(name: str) -> set[str]:
    """The normalised name, plus ``First Last`` when written ``Last, First``
    (Project Gutenberg style, with trailing dates dropped)."""
    out = {normalise_name(name)}
    if "," in name:
        head, _, tail = name.partition(",")
        tail = re.sub(r"\b\d{3,4}\s*(?:bce|ce|-)?.*$", "", tail.lower()).strip(" ,")
        if head.strip() and tail:
            out.add(normalise_name(f"{tail} {head}"))
    out.discard("")
    return out


def _fail(msg: str) -> ConfigSectionError:
    return ConfigSectionError(f"ask_ai_trusted_sources.json: {msg}")


def _load(path: Path) -> TrustData:
    try:
        raw = json.loads(Path(path).read_text(encoding="utf-8"))
    except FileNotFoundError:
        raise _fail(f"file not found: {path}") from None
    except json.JSONDecodeError as e:
        raise _fail(f"not valid JSON: {e}") from None
    if not isinstance(raw, dict):
        raise _fail("top level must be an object")
    version = raw.get("version")
    if not isinstance(version, int) or isinstance(version, bool) or version < 1:
        raise _fail("version must be a positive integer")

    authors: list[Author] = []
    name_to_id: dict[str, str] = {}
    seen_ids: set[str] = set()
    for i, a in enumerate(raw.get("authors") or []):
        if not isinstance(a, dict):
            raise _fail(f"authors[{i}] must be an object")
        aid, name, tradition = a.get("id"), a.get("name"), a.get("tradition")
        aliases = a.get("aliases", [])
        if not isinstance(aid, str) or not _ID_RE.match(aid):
            raise _fail(f"authors[{i}].id must be a lowercase slug")
        if aid in seen_ids:
            raise _fail(f"duplicate author id {aid!r}")
        seen_ids.add(aid)
        if not isinstance(name, str) or not name.strip():
            raise _fail(f"author {aid!r} needs a name")
        if tradition not in TRADITIONS:
            raise _fail(f"author {aid!r} tradition must be one of {TRADITIONS}")
        if not isinstance(aliases, list) or not all(isinstance(x, str) and x.strip() for x in aliases):
            raise _fail(f"author {aid!r} aliases must be a list of non-empty strings")
        for n in (name, *aliases):
            for v in _name_variants(n):
                if name_to_id.setdefault(v, aid) != aid:
                    raise _fail(f"name {n!r} is claimed by two authors ({name_to_id[v]!r} and {aid!r})")
        authors.append(Author(aid, name.strip(), tradition, tuple(x.strip() for x in aliases)))
    if not authors:
        raise _fail("authors must not be empty")
    if SCRIPTURE_AUTHOR_ID not in seen_ids:
        raise _fail(f"authors must include {SCRIPTURE_AUTHOR_ID!r} (scripture counts as a source)")

    allowed: dict[str, str] = {}
    for i, d in enumerate(raw.get("domains") or []):
        dom = d.get("domain") if isinstance(d, dict) else None
        if not isinstance(dom, str) or not _DOMAIN_RE.match(dom) or dom.startswith("www."):
            raise _fail(f"domains[{i}].domain must be a lowercase registrable domain")
        if d.get("tradition") not in DOMAIN_TRADITIONS:
            raise _fail(f"domain {dom!r} tradition must be one of {DOMAIN_TRADITIONS}")
        if dom in allowed:
            raise _fail(f"duplicate domain {dom!r}")
        allowed[dom] = d["tradition"]

    denied_domains: set[str] = set()
    for i, d in enumerate(raw.get("denied_domains") or []):
        dom = d.get("domain") if isinstance(d, dict) else None
        if not isinstance(dom, str) or not _DOMAIN_RE.match(dom) or dom.startswith("www."):
            raise _fail(f"denied_domains[{i}].domain must be a lowercase registrable domain")
        denied_domains.add(dom)

    denied_names: set[str] = set()
    for i, d in enumerate(raw.get("denied_authors") or []):
        if not isinstance(d, dict) or not isinstance(d.get("name"), str):
            raise _fail(f"denied_authors[{i}] needs a name")
        for n in (d["name"], *(d.get("aliases") or [])):
            denied_names |= _name_variants(n)

    # Denylist wins, and an entry on both lists is a data mistake worth refusing at boot.
    both = denied_domains & set(allowed)
    if both:
        raise _fail(f"domains on both lists: {sorted(both)}")
    clash = denied_names & set(name_to_id)
    if clash:
        raise _fail(f"authors on both lists: {sorted(clash)}")

    syn_raw = raw.get("topic_synonyms") or {}
    if not isinstance(syn_raw, dict):
        raise _fail("topic_synonyms must be an object")
    synonyms: dict[str, tuple[str, ...]] = {}
    for k, v in syn_raw.items():
        if (not isinstance(k, str) or k != k.lower() or not k.strip()
                or not isinstance(v, list) or not v or not all(isinstance(x, str) and x.strip() for x in v)):
            raise _fail(f"topic_synonyms[{k!r}] must map a lowercase term to a non-empty list of strings")
        synonyms[k] = tuple(x.strip() for x in v)

    return TrustData(version, tuple(authors), allowed, frozenset(denied_domains),
                     frozenset(denied_names), synonyms, name_to_id)


@lru_cache(maxsize=1)
def _cached() -> TrustData:
    return _load(TRUST_PATH)


def get_trust_data() -> TrustData:
    return _cached()


def validate_trust_data() -> None:
    """Eager boot check: re-read the file and raise on any problem."""
    _cached.cache_clear()
    _cached()


def reset_for_tests() -> None:
    _cached.cache_clear()


def is_denied_author(name: str) -> bool:
    td = get_trust_data()
    return bool(_name_variants(name) & td.denied_author_names)


def match_author(name: str) -> Author | None:
    """The allowlisted author for an author string, or None. The denylist wins:
    a denied name never matches."""
    if not isinstance(name, str) or not name.strip() or is_denied_author(name):
        return None
    td = get_trust_data()
    for v in _name_variants(name):
        aid = td._name_to_id.get(v)
        if aid is not None:
            return td.author_by_id(aid)
    return None
