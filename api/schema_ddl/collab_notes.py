"""DDL module ``collab_notes``: CRDT state for live group-note editing
(docs/architecture/collab-notes-protocol.md). Additive and idempotent.

- ``note_crdt``: one row per note that has been opened live. ``snapshot`` is the
  base64 Yjs state, sealed through ``content_store`` like ``notes.text``.
  ``dirty``: ``notes.title/text/note_verses`` is behind the CRDT.
  ``filter_pending``: a word was let through while still being typed.
- ``note_crdt_updates``: committed updates since the snapshot (sealed).
- ``note_crdt_clients``: which user each Yjs client id belongs to.
- ``note_crdt_editors``: throttle for the NOTE_EDITED activity bump.

- ``note_crdt.live_edited``: the document holds edits that a client without live
  editing has not overwritten yet (so its next save keeps a conflict copy).
- ``notes.conflict_copy``: marks that copy; not counted against the weekly limit.

Everything cascades from ``notes`` (note and account deletion). ``_id`` is the
first column of the sealed tables (content_store/DBManager convention).
"""


def apply(cur) -> None:
    cur.execute(
        "CREATE TABLE IF NOT EXISTS note_crdt ("
        "_id UUID PRIMARY KEY REFERENCES notes(_id) ON DELETE CASCADE, "
        "epoch TEXT NOT NULL, "
        "server_client_id BIGINT NOT NULL, "
        "snapshot TEXT NOT NULL, "
        "dirty BOOLEAN NOT NULL DEFAULT FALSE, "
        "filter_pending BOOLEAN NOT NULL DEFAULT FALSE, "
        "updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW())"
    )
    cur.execute(
        "CREATE TABLE IF NOT EXISTS note_crdt_updates ("
        "_id UUID PRIMARY KEY DEFAULT gen_random_uuid(), "
        "note_id UUID NOT NULL REFERENCES note_crdt(_id) ON DELETE CASCADE, "
        "seq BIGSERIAL NOT NULL, "
        "payload TEXT NOT NULL)"
    )
    cur.execute(
        "CREATE INDEX IF NOT EXISTS idx_note_crdt_updates_note ON note_crdt_updates (note_id, seq)"
    )
    cur.execute(
        "CREATE TABLE IF NOT EXISTS note_crdt_clients ("
        "note_id UUID NOT NULL REFERENCES note_crdt(_id) ON DELETE CASCADE, "
        "client_id BIGINT NOT NULL, "
        "user_id UUID NOT NULL REFERENCES users(_id) ON DELETE CASCADE, "
        "PRIMARY KEY (note_id, client_id))"
    )
    cur.execute(
        "CREATE TABLE IF NOT EXISTS note_crdt_editors ("
        "note_id UUID NOT NULL REFERENCES note_crdt(_id) ON DELETE CASCADE, "
        "user_id UUID NOT NULL REFERENCES users(_id) ON DELETE CASCADE, "
        "last_activity_at TIMESTAMPTZ NOT NULL DEFAULT NOW(), "
        "PRIMARY KEY (note_id, user_id))"
    )
    cur.execute("ALTER TABLE note_crdt ADD COLUMN IF NOT EXISTS live_edited BOOLEAN NOT NULL DEFAULT FALSE")
    cur.execute("ALTER TABLE notes ADD COLUMN IF NOT EXISTS conflict_copy BOOLEAN NOT NULL DEFAULT FALSE")
