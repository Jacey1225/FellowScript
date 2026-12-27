"""Who may see a user's highlights (task 20261227-joined-highlights-fellowship).

THE one predicate. Every path that shows one user's highlight to another (the
friends chapter list, search, the group overlay, the friend-activity card and
both highlight pushes) must go through it. Deny by default: an owner is visible
to a viewer only when

- the viewer's own ``user_friends`` row names the owner,
- there is no block in either direction,
- the owner shares highlights (``highlight_sharing``; no row means
  ``SHARE_HIGHLIGHTS_DEFAULT``), and
- the owner is not suspended.

Self-visibility is not part of the predicate; callers add ``owner = viewer``.
Lookup errors propagate: a failed lookup must hide or send nothing, never fall
back to showing. Enforcement is never behind a feature flag.
"""
from __future__ import annotations

# "Share my highlights" (product owner's decision):
# - no row (account older than the setting, never answered): off;
# - accounts created from this release on: written as on at creation.
SHARE_HIGHLIGHTS_DEFAULT = False
NEW_ACCOUNT_SHARE_HIGHLIGHTS = True


def shared_with_sql(viewer: str, owner: str) -> str:
    """SQL boolean: may ``viewer`` see ``owner``'s highlights?

    ``viewer`` and ``owner`` are SQL column expressions written by the calling
    code (never request data). The fragment binds no parameters.
    """
    default = "TRUE" if SHARE_HIGHLIGHTS_DEFAULT else "FALSE"
    return (
        f"(EXISTS (SELECT 1 FROM user_friends hv_f "
        f"WHERE hv_f.user_id = {viewer} AND hv_f.friend_id = {owner}) "
        f"AND NOT EXISTS (SELECT 1 FROM blocked_users hv_b "
        f"WHERE (hv_b.blocker_id = {owner} AND hv_b.blocked_id = {viewer}) "
        f"OR (hv_b.blocker_id = {viewer} AND hv_b.blocked_id = {owner})) "
        f"AND COALESCE((SELECT hv_s.share FROM highlight_sharing hv_s "
        f"WHERE hv_s.user_id = {owner}), {default}) "
        f"AND EXISTS (SELECT 1 FROM users hv_u "
        f"WHERE hv_u._id = {owner} AND hv_u.suspended_at IS NULL))"
    )


def viewers_who_can_see(cur, owner_id: str, viewer_ids: list[str]) -> set[str]:
    """The subset of ``viewer_ids`` (lower-case strings) allowed to see
    ``owner_id``'s highlights."""
    if not viewer_ids:
        return set()
    cur.execute(
        "SELECT v.id::text FROM unnest(%s::uuid[]) AS v(id) "
        "CROSS JOIN (SELECT %s::uuid AS id) o "
        "WHERE " + shared_with_sql("v.id", "o.id"),
        ([str(v) for v in viewer_ids], str(owner_id)),
    )
    return {row[0].lower() for row in cur.fetchall()}


def get_share_setting(cur, user_id: str) -> tuple[bool, bool]:
    """``(share, asked)``. ``asked`` is False only for a user who has neither
    answered nor been given a value at account creation, so the client can ask."""
    cur.execute("SELECT share FROM highlight_sharing WHERE user_id = %s::uuid", (user_id,))
    row = cur.fetchone()
    if row is None:
        return SHARE_HIGHLIGHTS_DEFAULT, False
    return bool(row[0]), True


def set_new_account_default(cur, user_id: str) -> None:
    """For a just-created account only. Never overwrites a stored answer."""
    cur.execute(
        "INSERT INTO highlight_sharing (user_id, share) "
        "SELECT _id, %s FROM users WHERE _id = %s::uuid ON CONFLICT (user_id) DO NOTHING",
        (NEW_ACCOUNT_SHARE_HIGHLIGHTS, user_id),
    )


def set_share_setting(cur, user_id: str, share: bool) -> None:
    cur.execute(
        "INSERT INTO highlight_sharing (user_id, share) VALUES (%s::uuid, %s) "
        "ON CONFLICT (user_id) DO UPDATE SET share = EXCLUDED.share, updated_at = NOW()",
        (user_id, share),
    )
