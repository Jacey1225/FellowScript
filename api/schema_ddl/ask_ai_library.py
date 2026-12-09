"""DDL module ``ask_ai_library``: the trusted-sources text library and the
Tavily monthly credit counter (task 20261208-ask-ai-trusted-sources).

- ``ask_ai_library_sources``: one row per ingested work (author, work,
  translator, edition year, acquisition URL, licence basis, tradition, sha256 of
  the fetched file). Loaded by ``api/scripts/build_ask_ai_library.py`` only.
- ``ask_ai_library_chunks``: paragraph-aligned excerpts with a human-meaningful
  ``locator`` (for example "Book II, Chapter 3" or "Genesis 1:1-5") and a
  generated ``search_tsv`` (Postgres full-text search, English config) with a GIN
  index. ``ON DELETE CASCADE`` from the source, so a per-source reload is one
  delete plus reinserts in one transaction.
- ``ask_ai_search_budget``: one row per calendar month (UTC, ``YYYY-MM``) with the
  Tavily credits spent, upserted atomically so concurrent sockets never lose a
  count.

No user data in any of these tables. Additive and idempotent; no backfill. The
tables are empty until the library is loaded (a production action that needs
Jacey's explicit yes).
"""


def apply(cur) -> None:
    cur.execute(
        "CREATE TABLE IF NOT EXISTS ask_ai_library_sources("
        "source_id TEXT PRIMARY KEY,"
        "author_id TEXT NOT NULL,"
        "author TEXT NOT NULL,"
        "work TEXT NOT NULL,"
        "translator TEXT,"
        "edition_year INTEGER,"
        "url TEXT NOT NULL,"
        "licence_basis TEXT NOT NULL,"
        "tradition TEXT NOT NULL,"
        "sha256 TEXT NOT NULL,"
        "loaded_at TIMESTAMPTZ NOT NULL DEFAULT NOW())"
    )
    cur.execute(
        "CREATE TABLE IF NOT EXISTS ask_ai_library_chunks("
        "id BIGSERIAL PRIMARY KEY,"
        "source_id TEXT NOT NULL REFERENCES ask_ai_library_sources(source_id) ON DELETE CASCADE,"
        "locator TEXT NOT NULL,"
        "position INTEGER NOT NULL,"
        "text TEXT NOT NULL,"
        "search_tsv tsvector GENERATED ALWAYS AS (to_tsvector('english', text)) STORED,"
        "UNIQUE (source_id, position))"
    )
    cur.execute(
        "CREATE INDEX IF NOT EXISTS ask_ai_library_chunks_tsv_idx "
        "ON ask_ai_library_chunks USING GIN (search_tsv)"
    )
    cur.execute(
        "CREATE TABLE IF NOT EXISTS ask_ai_search_budget("
        "month TEXT PRIMARY KEY,"
        "credits_used INTEGER NOT NULL DEFAULT 0,"
        "updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW())"
    )
