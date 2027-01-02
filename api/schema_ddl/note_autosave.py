"""DDL module ``note_autosave``: columns behind note autosave and the new-note
lifecycle. Additive and idempotent.

- ``notes.revision``: bumped by every write of title, text or verses. A PUT that
  names a stale ``base_revision`` gets 409.
- ``notes.client_key``: the client's key for one new note, so a retried create
  returns the same note. Unique per user.
- ``notes.unannounced_at``: set while a new note has not been announced yet (no
  activity or friend notification); the time of its creation or last save.
"""


def apply(cur) -> None:
    cur.execute("ALTER TABLE notes ADD COLUMN IF NOT EXISTS revision INTEGER NOT NULL DEFAULT 0")
    cur.execute("ALTER TABLE notes ADD COLUMN IF NOT EXISTS client_key UUID")
    cur.execute("ALTER TABLE notes ADD COLUMN IF NOT EXISTS unannounced_at TIMESTAMPTZ")
    cur.execute(
        "CREATE UNIQUE INDEX IF NOT EXISTS idx_notes_client_key ON notes (user_id, client_key) "
        "WHERE client_key IS NOT NULL"
    )
