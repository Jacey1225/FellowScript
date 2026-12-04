"""DDL module ``report_evidence`` (task 20261204-voice-flag-on).

``content_reports.evidence_key``: the S3 key of a voice recording that a report
protects after the reported row was hard-deleted (thread or group deletion).
NULL almost always. Set in the deleting transaction (``voice_messages.hold_thread_voice``),
cleared by the purge job once the report is no longer open
(``voice_messages.release_closed_report_keys``). Key only; idempotent; runs after
``db.create_tables`` has created ``content_reports``.
"""


def apply(cur) -> None:
    cur.execute("ALTER TABLE content_reports ADD COLUMN IF NOT EXISTS evidence_key TEXT")
    cur.execute(
        "CREATE INDEX IF NOT EXISTS idx_content_reports_evidence_key "
        "ON content_reports (evidence_key) WHERE evidence_key IS NOT NULL"
    )
