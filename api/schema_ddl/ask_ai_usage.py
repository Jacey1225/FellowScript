"""DDL module ``ask_ai_usage``: per-user OpenRouter usage ledger (task
20261209-ask-ai-free-usage-limit).

One aggregate row per (user, local day, model, purpose, charged), updated with
an atomic ``INSERT ... ON CONFLICT DO UPDATE`` so concurrent calls never lose a
charge. Stores token counts and cost only, never message content.
``period_date`` is the day in the user's ``users.timezone`` (UTC when that is
invalid) at the time of the call. ``charged`` is true only for a free user's
Ask AI purposes; the free allowance sums those rows. ON DELETE CASCADE on the
user, so account deletion removes it. Rows older than the configured retention
are pruned by the scheduler. Additive and idempotent; no backfill.
"""


def apply(cur) -> None:
    cur.execute(
        "CREATE TABLE IF NOT EXISTS ask_ai_usage("
        "user_id UUID NOT NULL REFERENCES users(_id) ON DELETE CASCADE,"
        "period_date DATE NOT NULL,"
        "model TEXT NOT NULL,"
        "purpose TEXT NOT NULL,"
        "charged BOOLEAN NOT NULL,"
        "calls INTEGER NOT NULL DEFAULT 0,"
        "prompt_tokens BIGINT NOT NULL DEFAULT 0,"
        "completion_tokens BIGINT NOT NULL DEFAULT 0,"
        "weighted_tokens BIGINT NOT NULL DEFAULT 0,"
        "cost_microusd BIGINT NOT NULL DEFAULT 0,"
        "updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),"
        "PRIMARY KEY (user_id, period_date, model, purpose, charged))"
    )
    # Retention prune scans by date.
    cur.execute("CREATE INDEX IF NOT EXISTS ask_ai_usage_period_idx ON ask_ai_usage (period_date)")
