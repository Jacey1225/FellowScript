"""Build the Ask AI trusted-sources text library (task 20261208-ask-ai-trusted-sources).

NOT a boot/DDL module: an operator-run script. Never run it against production
from the pipeline; loading production needs Jacey's explicit yes, a disk check
first, and ``--prod-confirmed <label>``. Run from ``api/``:

    python scripts/build_ask_ai_library.py validate
    python scripts/build_ask_ai_library.py fetch [--only ID ...] [--update-lock]
    python scripts/build_ask_ai_library.py load            # dry run: chunk, count, no DB writes
    python scripts/build_ask_ai_library.py load --apply    # scratch DB only
    python scripts/build_ask_ai_library.py load --apply --prod-confirmed "<label>"

The manifest is ``api/config/ask_ai_library_manifest.json``; the licence record
is ``docs/legal/ask-ai-library-sources.md``; ``api/config/ask_ai_library_lock.json``
holds the sha256 of every fetched file.

- ``validate``: the licence gate. Refuses an entry with no licence_basis, an
  author that is not on the trusted allowlist, a host that is not Project
  Gutenberg, the Internet Archive or Wikisource (CCEL, New Advent and Bible
  Gateway style sites are always refused), or a translation or edition that is
  not marked public domain. Prints the entries and exits non-zero on any problem.
- ``fetch``: downloads each entry's raw file into the build directory
  (``ASK_AI_LIBRARY_DIR``, default ``~/.fellowscript-ask-ai-library``, outside the
  repo and never in the image), records its sha256 in the lock file, and
  refuses to overwrite a different recorded sha256 without ``--update-lock``.
- ``load``: for each ``confirmed`` entry, checks the file against the lock,
  strips boilerplate, chunks paragraph-aligned with locators, and (with
  ``--apply``) deletes and reinserts that source in one transaction, so a rerun
  is safe. The vendored WEB is chunked into 3-8 verse passages. The total raw
  size is capped by ``library_load_cap_mb`` (``--max-mb`` overrides).
"""
from __future__ import annotations

import argparse
import json
import os
import sys
import time
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import urlparse

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from backend.interactions import ask_ai_library_build as lib  # noqa: E402
from backend.interactions import ask_ai_trust_data  # noqa: E402

USER_AGENT = "fellowscript-library-build/1.0"
MAX_DOWNLOAD_BYTES = 120 * 1024 * 1024
FETCH_PAUSE_SECONDS = 2.0


def build_dir(arg: str | None) -> Path:
    d = Path(arg or os.environ.get("ASK_AI_LIBRARY_DIR") or Path.home() / ".fellowscript-ask-ai-library")
    return d.expanduser().resolve()


def raw_path(root: Path, entry: dict) -> Path:
    return root / "raw" / f"{entry['source_id']}.txt"


def _select(entries: list[dict], only: list[str] | None) -> list[dict]:
    if not only:
        return entries
    known = {e["source_id"] for e in entries}
    missing = [o for o in only if o not in known]
    if missing:
        raise SystemExit(f"unknown source ids: {missing}")
    return [e for e in entries if e["source_id"] in only]


def cmd_validate(args) -> int:
    try:
        entries = lib.validate_manifest(lib.load_manifest())
    except lib.ManifestError as e:
        print("manifest refused:", *str(e).split("; "), sep="\n  ", file=sys.stderr)
        return 2
    for e in entries:
        print(f"{e['status']:9} {e['source_id']:32} {e['author']} - {e['work']} ({e.get('edition_year')})")
    print(f"{len(entries)} entries ok, {len(lib.loadable(entries))} confirmed")
    return 0


def _download(url: str) -> tuple[bytes, str]:
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(req, timeout=90) as r:
        final = r.geturl()
        if not lib.host_allowed(final):
            raise RuntimeError(f"redirected to a host that is not allowed: {urlparse(final).hostname}")
        declared = r.headers.get("Content-Length")
        if declared and int(declared) > MAX_DOWNLOAD_BYTES:
            raise RuntimeError(f"file is {declared} bytes, over the {MAX_DOWNLOAD_BYTES} byte limit")
        data = r.read(MAX_DOWNLOAD_BYTES + 1)
    if len(data) > MAX_DOWNLOAD_BYTES:
        raise RuntimeError("file is over the download size limit")
    return data, final


def cmd_fetch(args) -> int:
    entries = _select(lib.validate_manifest(lib.load_manifest()), args.only)
    root = build_dir(args.dir)
    (root / "raw").mkdir(parents=True, exist_ok=True)
    lock = lib.load_lock()
    failed = 0
    for n, e in enumerate(entries):
        acq = e["acquisition"]
        sid = e["source_id"]
        if acq["kind"] == "vendored":
            sha = lib.sha256_bytes((lib.REPO_ROOT / acq["path"]).read_bytes())
            ok = sha == acq["sha256"]
            print(f"{sid}: vendored file sha256 {'matches' if ok else 'DOES NOT MATCH'} the manifest")
            failed += 0 if ok else 1
            continue
        if n and FETCH_PAUSE_SECONDS:
            time.sleep(FETCH_PAUSE_SECONDS)
        try:
            data, final = _download(acq["url"])
        except Exception as ex:  # report and keep going
            print(f"{sid}: fetch failed ({type(ex).__name__}: {ex})", file=sys.stderr)
            failed += 1
            continue
        sha = lib.sha256_bytes(data)
        prev = lock["files"].get(sid)
        if prev and prev["sha256"] != sha and not args.update_lock:
            print(f"{sid}: sha256 changed from the lock ({prev['sha256'][:12]} -> {sha[:12]}); "
                  "review, then rerun with --update-lock", file=sys.stderr)
            failed += 1
            continue
        tmp = raw_path(root, e).with_suffix(".part")
        tmp.write_bytes(data)
        tmp.replace(raw_path(root, e))
        lock["files"][sid] = {"sha256": sha, "bytes": len(data), "final_url": final,
                              "fetched_at": datetime.now(timezone.utc).strftime("%Y-%m-%d")}
        print(f"{sid}: {len(data):,} bytes sha256 {sha[:12]}")
    lib.write_lock(lock)
    return 1 if failed else 0


def _read_raw(root: Path, e: dict, lock: dict) -> str:
    sid = e["source_id"]
    p = raw_path(root, e)
    if not p.is_file():
        raise lib.CleanError(f"{sid}: raw file not fetched ({p})")
    data = p.read_bytes()
    rec = lock["files"].get(sid)
    if not rec:
        raise lib.CleanError(f"{sid}: no sha256 in the lock file; run fetch first")
    if lib.sha256_bytes(data) != rec["sha256"]:
        raise lib.CleanError(f"{sid}: file does not match the sha256 in the lock file")
    return data.decode("utf-8", errors="replace")


def prepare_source(e: dict, root: Path, lock: dict) -> tuple[list[lib.Chunk], int, str]:
    """(chunks, raw_bytes, sha256) for one confirmed entry."""
    if e["acquisition"]["kind"] == "vendored":
        path = lib.REPO_ROOT / e["acquisition"]["path"]
        data = path.read_bytes()
        sha = lib.sha256_bytes(data)
        if sha != e["acquisition"]["sha256"]:
            raise lib.CleanError(f"{e['source_id']}: vendored file does not match the manifest sha256")
        return lib.chunk_scripture(), len(data), sha
    raw = _read_raw(root, e, lock)
    text = lib.clean_text(raw, kind=e["acquisition"]["kind"], extract=e.get("extract"))
    chunks = lib.chunk_work(text, e["structure"])
    return chunks, len(raw.encode("utf-8")), lock["files"][e["source_id"]]["sha256"]


def _server_port(cur) -> str:
    cur.execute("SHOW port")
    return cur.fetchone()[0]


def _store(cur, e: dict, chunks: list[lib.Chunk], sha: str) -> None:
    from psycopg2.extras import execute_values

    author = ask_ai_trust_data.match_author(e["author"])
    cur.execute("DELETE FROM ask_ai_library_sources WHERE source_id = %s", (e["source_id"],))
    acq = e["acquisition"]
    cur.execute(
        "INSERT INTO ask_ai_library_sources (source_id, author_id, author, work, translator, edition_year, "
        "url, licence_basis, tradition, sha256) VALUES (%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)",
        (e["source_id"], author.id, e["author"], e["work"], e.get("translator"), e.get("edition_year"),
         acq.get("page_url") or acq.get("url") or acq.get("path"), e["licence_basis"], e["tradition"], sha))
    execute_values(
        cur, "INSERT INTO ask_ai_library_chunks (source_id, locator, position, text) VALUES %s",
        [(e["source_id"], c.locator, i, c.text) for i, c in enumerate(chunks)], page_size=500)


def cmd_load(args) -> int:
    entries = lib.validate_manifest(lib.load_manifest())
    todo = _select(lib.loadable(entries), args.only)
    skipped = [e["source_id"] for e in entries if e["status"] != "confirmed" and (not args.only or e["source_id"] in args.only)]
    if skipped:
        print(f"skipping {len(skipped)} candidate entries (not confirmed yet)")
    if not todo:
        print("nothing to load", file=sys.stderr)
        return 1
    root = build_dir(args.dir)
    lock = lib.load_lock()
    max_mb = args.max_mb
    if max_mb is None:
        from backend.interactions.ask_ai_grounding_config import get_ask_ai_grounding_config
        max_mb = get_ask_ai_grounding_config().library_load_cap_mb
    prepared = []
    total_raw = 0
    try:
        for e in todo:
            chunks, nbytes, sha = prepare_source(e, root, lock)
            total_raw += nbytes
            prepared.append((e, chunks, sha))
            print(f"{e['source_id']}: {len(chunks)} chunks, {nbytes / 1e6:.2f} MB raw")
    except lib.CleanError as ex:
        print(f"refused: {ex}", file=sys.stderr)
        return 2
    print(f"total raw {total_raw / 1e6:.1f} MB (cap {max_mb} MB), "
          f"{sum(len(c) for _, c, _ in prepared)} chunks")
    if total_raw > max_mb * 1024 * 1024:
        print(f"refused: total raw size is over the {max_mb} MB library load cap "
              "(raise --max-mb or library_load_cap_mb on purpose)", file=sys.stderr)
        return 2
    if not args.apply:
        print("dry run: nothing written (use --apply)")
        return 0

    from db import DBManager
    from schema_ddl import ask_ai_library as ddl

    d = DBManager()
    try:
        port = _server_port(d.cur)
        scratch = port == "55432" or (port == "5432" and os.environ.get("GITHUB_ACTIONS") == "true")
        if not scratch and not args.prod_confirmed:
            print(f"refusing --apply: database port {port} is not the scratch DB; production needs "
                  "Jacey's explicit yes and --prod-confirmed <label>", file=sys.stderr)
            return 2
        ddl.apply(d.cur)
        d.conn.commit()
        for e, chunks, sha in prepared:
            try:
                _store(d.cur, e, chunks, sha)
                d.conn.commit()
                print(f"loaded {e['source_id']}")
            except Exception:
                d.conn.rollback()
                raise
        d.cur.execute("SELECT pg_size_pretty(pg_total_relation_size('ask_ai_library_chunks'))")
        print("chunks table incl. index:", d.cur.fetchone()[0])
    finally:
        d.close()
    return 0


def main(argv=None) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("--dir", help="build directory (default ASK_AI_LIBRARY_DIR or ~/.fellowscript-ask-ai-library)")
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("validate")
    f = sub.add_parser("fetch")
    f.add_argument("--only", nargs="+")
    f.add_argument("--update-lock", action="store_true")
    ld = sub.add_parser("load")
    ld.add_argument("--only", nargs="+")
    ld.add_argument("--apply", action="store_true")
    ld.add_argument("--prod-confirmed", metavar="LABEL")
    ld.add_argument("--max-mb", type=int)
    args = p.parse_args(argv)
    try:
        return {"validate": cmd_validate, "fetch": cmd_fetch, "load": cmd_load}[args.cmd](args)
    except lib.ManifestError as e:
        print("manifest refused:", *str(e).split("; "), sep="\n  ", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
