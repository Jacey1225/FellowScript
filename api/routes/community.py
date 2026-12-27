import logging
import re
import uuid

from fastapi import APIRouter, BackgroundTasks, HTTPException, Depends, Query, Request
from backend.interactions.groups import (
    GroupFullError, GroupsManager, MEDIA_KINDS, InvalidMemberError, ListedGroupOwnerOnlyError, normalize_group_title,
)
from backend.interactions.friends import  FriendsManager, is_nudge_enabled
from backend.interactions.profile_limits import (
    friend_accept_dependency, friend_decline_dependency, friend_request_dependency,
)
from backend.interactions.push import send_push
from backend.interactions.push_preferences import async_is_push_enabled
from backend.interactions import flags, friend_request_notifier, member_joined_notifier, paging
from backend.interactions.chat_config import get_pagination_config
from backend.interactions.threads import group_unread_thread_count
from backend.auth.dependencies import require_match
from backend.moderation.content_filter import check_clean, ContentRejected, rejection_message
from backend.rate_limiting import limiter
from schemas.message import Group
from routes.notes import NOTES_PAGE_SIZE

logger = logging.getLogger(__name__)

group_router = APIRouter(prefix="/groups")
friend_router = APIRouter(prefix="/friends")

# One body for every invalid new member id (malformed, unknown or suspended):
# no existence oracle.
INVALID_MEMBER_DETAIL = {"code": "invalid_member", "message": "One of the people you tried to add can't be added."}


# ── Groups ─────────────────────────────────────────────────────────────────────

@group_router.post("/{user_id}", status_code=201)
async def create_group(user_id: str, group: Group, _: str = Depends(require_match("user_id"))) -> dict:
    """Create a new study group and add all specified members.

    Args:
        user_id: UUID of the user creating the group.
        group: Group payload containing group_id, title, and initial member list.

    Returns:
        dict: ``{"group_id": str}`` confirming the created group's ID.
    """
    try:
        check_clean(title=group.title)
    except ContentRejected as e:
        raise HTTPException(status_code=422, detail=rejection_message(e))
    manager = GroupsManager(user_id)
    try:
        try:
            manager.create_group(group.users, group)
        except InvalidMemberError:
            raise HTTPException(status_code=422, detail=INVALID_MEMBER_DETAIL)
    finally:
        manager.close()
    return {"group_id": group.group_id}


_LIMIT_RE = re.compile(r"[+-]?[0-9]{1,64}", re.ASCII)


def _parse_page_limit(raw: str, default: int, maximum: int) -> int:
    """``limit`` query value -> effective page size. Non-integer or < 1 is 422
    (fail closed, never a legacy fallthrough); above the max is clamped. The
    error body never echoes the value."""
    if not isinstance(raw, str) or not _LIMIT_RE.fullmatch(raw):
        raise HTTPException(status_code=422, detail={"code": "invalid_limit"})
    value = int(raw)
    if value < 1:
        raise HTTPException(status_code=422, detail={"code": "invalid_limit"})
    return paging.clamp_limit(value, default, maximum)


@group_router.get("/{user_id}/{group_id}")
async def fetch_group(
    user_id: str,
    group_id: str,
    limit: str | None = Query(default=None, description="Opt in to paging: page size for the newest page of history. Ignored while chat pagination is off for the caller."),
    include_system: bool = Query(default=False, description="Opt in to in-chat 'member joined' system lines (system_kind=member_joined). Omit for the contact-list/unread load."),
    _: str = Depends(require_match("user_id")),
) -> dict:
    """Fetch full group data including members and message history.

    With ``limit`` and the ``chat_pagination`` flag on for the caller, the
    response carries ``messages`` (oldest-first, newest page) and a ``page``
    block instead of ``host_msgs``/``other_msgs``. Otherwise (no ``limit``,
    flag off) it is the legacy shape; a client treats a missing ``page`` key
    as full history.

    Args:
        user_id: UUID of the requesting user.
        group_id: ID of the group to retrieve.
        limit: optional page size (integer >= 1; above the configured max is
            clamped; invalid is 422 only while the flag is on).

    Returns:
        dict: Contains ``group``, ``members`` and either ``host_msgs`` +
            ``other_msgs`` (legacy) or ``messages`` + ``page``. While the
            ``threads`` flag is on for the caller, both shapes also carry
            ``thread_unread_count``: the number of the group's threads with
            at least one unread message from someone else.

    Raises:
        HTTPException 404: If the group does not exist.
        HTTPException 403: If the caller is not a member of the group.
        HTTPException 422: Invalid ``limit`` (flag on).
    """
    manager = GroupsManager(user_id, group_id)
    manager.include_system = include_system
    try:
        if not manager.is_member():
            raise HTTPException(status_code=403, detail="Not a member of this group")
        page_limit = None
        if limit is not None and flags.is_enabled("chat_pagination", user_id):
            cfg = get_pagination_config()
            page_limit = _parse_page_limit(limit, cfg.initial_page_size, cfg.max_page_size)
        result = manager.fetch_group(paged=page_limit is not None)
        if "error" in result:
            raise HTTPException(status_code=404, detail=result["error"])
        if page_limit is not None:
            page = manager.fetch_message_page(page_limit)
            result.update(paging.envelope(
                "messages", page["messages"], page_limit, page["has_more"], page["next_cursor"],
            ))
        _attach_thread_unread_count(manager, user_id, group_id, result)
        return result
    finally:
        manager.close()


def _attach_thread_unread_count(manager: GroupsManager, user_id: str, group_id: str, result: dict) -> None:
    """Add ``thread_unread_count`` (threads in the group with unread > 0 for
    the caller) to a ``fetch_group`` response, in both the paged and legacy
    shapes. Only while the ``threads`` flag is on for the caller; the field is
    omitted otherwise. A failed aggregate query also omits the field (a client
    reads a missing field as "unknown", never as zero) rather than failing the
    whole group fetch."""
    if not flags.is_enabled("threads", user_id):
        return
    try:
        result["thread_unread_count"] = group_unread_thread_count(manager.cur, user_id, group_id)
    except Exception:
        manager.conn.rollback()
        logger.exception("thread_unread_count aggregate failed")


@group_router.get("/{user_id}/{group_id}/messages")
@limiter.limit(lambda: get_pagination_config().rate_limits["messages_page"])
def fetch_group_messages(
    request: Request,
    user_id: str,
    group_id: str,
    limit: str | None = Query(default=None, description="Page size; default is the configured page_size, above max_page_size is clamped."),
    cursor_timestamp: str | None = Query(default=None, description="ISO 8601 timestamp of the oldest row of the previous page (the page's next_cursor_timestamp)."),
    cursor_seq: str | None = Query(default=None, description="next_cursor_seq of the previous page (integer >= 0, optional)."),
    cursor_id: str | None = Query(default=None, description="next_cursor_id of the previous page."),
    include_system: bool = Query(default=False, description="Opt in to in-chat 'member joined' system lines (system_kind=member_joined)."),
    _: str = Depends(require_match("user_id")),
) -> dict:
    """One older page of group history, oldest-first within the page.

    Authorization order: authenticate -> ``require_match`` -> flag (404 while
    ``chat_pagination`` is off for the caller, as if the route did not exist)
    -> membership (403) -> validate ``limit`` and the cursor (422, before any
    SQL) -> query. Membership and the current-members author filter are
    re-applied on every request, so a forged cursor can only choose a window
    of rows the caller may already see.

    Returns:
        dict: ``{"messages": [...], "page": {limit, has_more,
            next_cursor_timestamp, next_cursor_seq, next_cursor_id}}``; the
            ``next_cursor_*`` fields are null when ``has_more`` is false.
    """
    if not flags.is_enabled("chat_pagination", user_id):
        raise HTTPException(status_code=404, detail="Not Found")
    try:
        uuid.UUID(group_id)
    except ValueError:
        # Same 403 a non-member gets, without the lookup that would log an
        # ERROR for an expected denial (a malformed id never names a group).
        raise HTTPException(status_code=403, detail="Not a member of this group")
    manager = GroupsManager(user_id, group_id)
    manager.include_system = include_system
    try:
        if not manager.is_member():
            raise HTTPException(status_code=403, detail="Not a member of this group")
        cfg = get_pagination_config()
        page_limit = cfg.page_size if limit is None else _parse_page_limit(limit, cfg.page_size, cfg.max_page_size)
        params = {
            k: v for k, v in (
                ("cursor_timestamp", cursor_timestamp), ("cursor_seq", cursor_seq), ("cursor_id", cursor_id),
            ) if v is not None
        }
        cursor = paging.decode_cursor(params, id_type="uuid", with_seq=True)
        page = manager.fetch_message_page(page_limit, cursor)
        return paging.envelope("messages", page["messages"], page_limit, page["has_more"], page["next_cursor"])
    finally:
        manager.close()


def _parse_media_kinds(raw: str | None) -> list[str]:
    """``kind`` query (comma list of ``MEDIA_KINDS``) -> de-duplicated list.
    Omitted means all three. Empty, unknown or oversized is 422 (never
    coerced, value not echoed)."""
    if raw is None:
        return list(MEDIA_KINDS)
    parts = raw.split(",") if len(raw) <= 64 else []
    if not parts or any(p not in MEDIA_KINDS for p in parts):
        raise HTTPException(status_code=422, detail={"code": "invalid_kind"})
    return list(dict.fromkeys(parts))


@group_router.get("/{user_id}/{group_id}/media")
@limiter.limit(lambda: get_pagination_config().rate_limits["messages_page"])
def fetch_group_media(
    request: Request,
    user_id: str,
    group_id: str,
    kind: str | None = Query(default=None, description="Comma list of image, video, gif; omitted means all three."),
    limit: str | None = Query(default=None, description="Page size; default is the configured page_size, above max_page_size is clamped."),
    cursor_timestamp: str | None = Query(default=None, description="next_cursor_timestamp of the previous page."),
    cursor_seq: str | None = Query(default=None, description="next_cursor_seq of the previous page (integer >= 0, optional)."),
    cursor_id: str | None = Query(default=None, description="next_cursor_id of the previous page."),
    _: str = Depends(require_match("user_id")),
) -> dict:
    """One page of the group's main-chat media (image, video, gif), newest first.

    Authorization order: authenticate -> ``require_match`` -> flag (404 while
    ``group_media`` is off for the caller, as if the route did not exist) ->
    membership (403) -> validate ``kind``/``limit``/cursor (422, before any
    SQL) -> query. Membership and the current-member/blocked author filter are
    re-applied on every request. Thread media is not included.

    Returns:
        dict: ``{"media": [{message_id, kind, thumb_url, url, width, height,
            duration, sender_id, sender_name, created_at}], "page": {limit,
            has_more, next_cursor_timestamp, next_cursor_seq, next_cursor_id}}``.
    """
    if not flags.is_enabled("group_media", user_id):
        raise HTTPException(status_code=404, detail="Not Found")
    try:
        uuid.UUID(group_id)
    except ValueError:
        raise HTTPException(status_code=403, detail="Not a member of this group")
    manager = GroupsManager(user_id, group_id)
    try:
        if not manager.is_member():
            raise HTTPException(status_code=403, detail="Not a member of this group")
        cfg = get_pagination_config()
        page_limit = cfg.page_size if limit is None else _parse_page_limit(limit, cfg.page_size, cfg.max_page_size)
        kinds = _parse_media_kinds(kind)
        params = {
            k: v for k, v in (
                ("cursor_timestamp", cursor_timestamp), ("cursor_seq", cursor_seq), ("cursor_id", cursor_id),
            ) if v is not None
        }
        cursor = paging.decode_cursor(params, id_type="uuid", with_seq=True)
        page = manager.fetch_media_page(kinds, page_limit, cursor)
        return paging.envelope("media", page["items"], page_limit, page["has_more"], page["next_cursor"])
    finally:
        manager.close()


@group_router.get("/{user_id}/{group_id}/notes")
async def fetch_group_notes(
    user_id: str,
    group_id: str,
    cursor_created_at: str | None = Query(default=None, description="created_at of the last note seen on the previous page; omit (with cursor_id) to fetch the first page"),
    cursor_id: str | None = Query(default=None, description="_id of the last note seen on the previous page; omit (with cursor_created_at) to fetch the first page"),
    _: str = Depends(require_match("user_id")),
) -> dict:
    """Retrieve one page of notes shared within a group, newest first,
    using keyset pagination anchored on (created_at, _id). Blocked
    users' notes are excluded at the SQL level, so a full page always
    contains NOTES_PAGE_SIZE visible notes.

    Args:
        user_id: UUID of the requesting user.
        group_id: ID of the group whose notes to retrieve.
        cursor_created_at: created_at of the last note from the previous
            page. Omit together with cursor_id to fetch the first page.
        cursor_id: _id of the last note from the previous page. Must be
            supplied together with cursor_created_at.

    Returns:
        dict: ``{"notes": {username: {note_id: note data}},
            "next_cursor_created_at": str | None, "next_cursor_id":
            str | None, "has_more": bool}``. Pass next_cursor_created_at/
            next_cursor_id back as cursor_created_at/cursor_id to fetch the
            following page; has_more is False once the true end of the
            group's notes has been reached.

    Raises:
        HTTPException 403: If the caller is not a member of the group.
    """
    manager = GroupsManager(user_id, group_id)
    try:
        if not manager.is_member():
            raise HTTPException(status_code=403, detail="Not a member of this group")
        return manager.fetch_notes(limit=NOTES_PAGE_SIZE, cursor_created_at=cursor_created_at, cursor_id=cursor_id)
    finally:
        manager.close()


@group_router.get("/{user_id}/{group_id}/notes/search")
async def search_group_notes(
    user_id: str,
    group_id: str,
    q: str = Query(..., min_length=1, description="Keyword to match (case-insensitive substring) against note title or text"),
    _: str = Depends(require_match("user_id")),
) -> dict:
    """Search notes shared within a group by keyword against title/text.

    Returns every matching note in one response rather than a keyset-
    paginated page -- see GroupsManager.search_notes for why that's safe
    here (bounded by the query, not a full-collection dump).

    Args:
        user_id: UUID of the requesting user.
        group_id: ID of the group whose notes to search.
        q: Keyword to match (ILIKE substring, case-insensitive) against
            title or text.

    Returns:
        dict: ``{"notes": {username: {note_id: note data}}}``, newest first.

    Raises:
        HTTPException 403: If the caller is not a member of the group.
    """
    manager = GroupsManager(user_id, group_id)
    try:
        if not manager.is_member():
            raise HTTPException(status_code=403, detail="Not a member of this group")
        return manager.search_notes(q)
    finally:
        manager.close()


@group_router.get("/{user_id}/{note_id}/{group_id}/replies")
async def fetch_group_replies(user_id: str, note_id: str, group_id: str, _: str = Depends(require_match("user_id"))) -> list[dict] | dict[str, str]:
    """Retrieve all replies attached to a specific note in a group.

    Args:
        user_id: UUID of the requesting user.
        note_id: ID of the parent note whose replies to fetch.
        group_id: ID of the group context.

    Returns:
        list[dict]: List of reply note data dicts on success.
        dict: ``{"error": str}`` if the parent note is not found.

    Raises:
        HTTPException 403: If the caller is not a member of the group.
    """
    manager = GroupsManager(user_id, group_id)
    try:
        if not manager.is_member():
            raise HTTPException(status_code=403, detail="Not a member of this group")
        return manager.fetch_replies(note_id)
    finally:
        manager.close()


@group_router.get("/{user_id}/{group_id}/highlights")
async def fetch_group_highlights(user_id: str, group_id: str, _: str = Depends(require_match("user_id"))) -> dict:
    """Retrieve highlight data for the group members the caller may see (self
    and friends who share their highlights).

    Args:
        user_id: UUID of the requesting user.
        group_id: ID of the group.

    Returns:
        dict: Mapping of user_id -> highlights dict for each visible member.

    Raises:
        HTTPException 403: If the caller is not a member of the group.
    """
    manager = GroupsManager(user_id, group_id)
    try:
        if not manager.is_member():
            raise HTTPException(status_code=403, detail="Not a member of this group")
        return manager.fetch_highlights()
    finally:
        manager.close()


@group_router.put("/{user_id}/{group_id}")
async def update_group(
    user_id: str, group_id: str, group: Group, background: BackgroundTasks,
    _: str = Depends(require_match("user_id")),
) -> None:
    """Update a group's title and/or member list.

    Args:
        user_id: UUID of the user making the update.
        group_id: ID of the group to update.
        group: Replacement group payload with updated title and users.

    Raises:
        HTTPException 403: If the caller is not a member of the group.
    """
    manager = GroupsManager(user_id, group_id)
    try:
        if not manager.is_member():
            raise HTTPException(status_code=403, detail="Not a member of this group")
        try:
            check_clean(title=group.title)
        except ContentRejected as e:
            raise HTTPException(status_code=422, detail=rejection_message(e))
        # Hardening (task 20260929-group-info-panel): reject a blank/overlong
        # title as a clean 422 instead of a DB error. Valid titles from old
        # clients pass through unchanged apart from trimmed whitespace.
        try:
            group.title = normalize_group_title(group.title)
        except ValueError as e:
            raise HTTPException(status_code=422, detail=str(e))
        try:
            manager.update_group(group)
            if manager.last_added_member_ids:  # essential push, never fails the edit
                background.add_task(member_joined_notifier.notify_members_of_new_members,
                                    group_id, list(manager.last_added_member_ids))
        except GroupFullError:
            raise HTTPException(
                status_code=409, detail={"code": "group_full", "message": "This group is full."})
        except ListedGroupOwnerOnlyError:
            raise HTTPException(
                status_code=409,
                detail={"code": "owner_only", "message": "Only the group's owner can change the members of a listed group."})
        except InvalidMemberError:
            raise HTTPException(status_code=422, detail=INVALID_MEMBER_DETAIL)
    finally:
        manager.close()


@group_router.post("/{user_id}/{group_id}/leave", status_code=204)
async def leave_group(user_id: str, group_id: str, _: str = Depends(require_match("user_id"))) -> None:
    """Leave a group: remove only the caller from ``groups.users``.

    Distinct from ``DELETE /{user_id}/{group_id}`` below -- this never
    deletes the group for anyone else. If the caller is the last remaining
    member, the now-empty group is auto-deleted as a system-triggered
    cleanup (see ``GroupsManager.leave_group``'s docstring) -- that cleanup
    path is unrelated to, and cannot be used to bypass, the owner-gated
    delete action below.

    Args:
        user_id: UUID of the user leaving the group.
        group_id: ID of the group to leave.

    Raises:
        HTTPException 403: If the caller is not a member of the group.
    """
    manager = GroupsManager(user_id, group_id)
    try:
        if not manager.is_member():
            raise HTTPException(status_code=403, detail="Not a member of this group")
        manager.leave_group()
    finally:
        manager.close()


@group_router.delete("/{user_id}/{group_id}", status_code=204)
async def remove_group(user_id: str, group_id: str, _: str = Depends(require_match("user_id"))) -> None:
    """Delete a group outright and remove it from all members' records.

    A deliberate, explicitly-authorized action distinct from leaving
    (``POST /{user_id}/{group_id}/leave`` above) -- gated to the group's
    recorded creator (or, for a group with no recorded creator, any
    current member -- the approved permissive fallback; see
    ``GroupsManager.can_delete``), never to membership alone.

    Args:
        user_id: UUID of the user initiating the deletion.
        group_id: ID of the group to remove.

    Raises:
        HTTPException 403: If the caller is not authorized to delete this
            group (not its creator, and -- for a creator_id-NULL group --
            not a current member either; also returned if the group does
            not exist, matching this route's prior not-found-as-403
            behavior).
    """
    manager = GroupsManager(user_id, group_id)
    try:
        if not manager.can_delete():
            raise HTTPException(status_code=403, detail="Not authorized to delete this group")
        manager.delete_group()
    finally:
        manager.close()


# ── Friends ────────────────────────────────────────────────────────────────────

@friend_router.get("/{user_id}")
async def get_friends(user_id: str, _: str = Depends(require_match("user_id"))) -> list[dict]:
    """Return the full friend list for a user.

    Args:
        user_id: UUID of the user whose friends to list.

    Returns:
        list[dict]: List of friend user records (excludes hash_pass).
    """
    manager = FriendsManager(user_id)
    try:
        return manager.get_friends()
    finally:
        manager.close()


@friend_router.get("/{user_id}/requests")
async def get_friend_requests(user_id: str, _: str = Depends(require_match("user_id"))) -> list[dict]:
    """Return pending incoming friend requests for the user.

    NOTE: declared before ``/{user_id}/{friend_id}`` so the literal ``requests``
    segment matches first (routes resolve in definition order).

    Returns:
        list[dict]: ``[{"user_id": str, "username": str}, ...]`` of requesters.
    """
    manager = FriendsManager(user_id)
    try:
        return manager.get_requests()
    finally:
        manager.close()


@friend_router.get("/{user_id}/activity")
async def get_friend_activity(user_id: str, _: str = Depends(require_match("user_id"))) -> dict:
    """Friend-activity read surface for the dashboard's Friend Activity hero
    card.

    NOTE: declared before ``/{user_id}/{friend_id}`` so the literal
    ``activity`` segment matches first (routes resolve in definition
    order), same reasoning as ``/{user_id}/requests`` above.

    Args:
        user_id: UUID of the requesting user (their own friend list only).

    Returns:
        dict: ``{"friends_active": [...], "check_in_candidates": [...]}`` --
            see ``FriendsManager.get_friend_activity`` for the full shape.
    """
    manager = FriendsManager(user_id)
    try:
        return manager.get_friend_activity()
    finally:
        manager.close()


@friend_router.get("/{user_id}/{friend_id}")
async def read_friend(
    user_id: str,
    friend_id: str,
    limit: str | None = Query(default=None, description="Opt in to paging: page size for the newest page of DM history. Ignored while DM pagination is off for the caller."),
    _: str = Depends(require_match("user_id")),
) -> dict:
    """Fetch a friend's profile and the shared DM history.

    With ``limit`` and the ``chat_pagination_dm`` flag on for the caller, the
    response carries ``friend`` plus ``messages`` (oldest-first, newest page)
    and a ``page`` block instead of ``host_msgs``/``other_msgs``. Otherwise
    it is the legacy shape; a missing ``page`` key means full history.

    Args:
        user_id: UUID of the requesting user.
        friend_id: UUID of the friend to read.
        limit: optional page size (integer >= 1; above the configured max is
            clamped; invalid is 422 only while the flag is on).

    Returns:
        dict: Contains ``friend`` profile data and either ``host_msgs`` +
            ``other_msgs`` (legacy) or ``messages`` + ``page``.

    Raises:
        HTTPException 404: If the friend record is not found.
        HTTPException 422: Invalid ``limit`` (flag on).
    """
    manager = FriendsManager(user_id)
    try:
        page_limit = None
        if limit is not None and flags.is_enabled("chat_pagination_dm", user_id):
            cfg = get_pagination_config()
            page_limit = _parse_page_limit(limit, cfg.initial_page_size, cfg.max_page_size)
        result = manager.read_friend(friend_id, page_limit=page_limit)
        if "error" in result:
            raise HTTPException(status_code=404, detail=result["error"])
        return result
    finally:
        manager.close()


@friend_router.get("/{user_id}/{friend_id}/messages")
@limiter.limit(lambda: get_pagination_config().rate_limits["messages_page"])
def fetch_friend_messages(
    request: Request,
    user_id: str,
    friend_id: str,
    limit: str | None = Query(default=None, description="Page size; default is the configured page_size, above max_page_size is clamped."),
    cursor_timestamp: str | None = Query(default=None, description="ISO 8601 timestamp of the oldest row of the previous page (the page's next_cursor_timestamp)."),
    cursor_seq: str | None = Query(default=None, description="next_cursor_seq of the previous page (integer >= 0, optional)."),
    cursor_id: str | None = Query(default=None, description="next_cursor_id of the previous page."),
    _: str = Depends(require_match("user_id")),
) -> dict:
    """One older page of DM history, oldest-first within the page.

    Authorization order: authenticate -> ``require_match`` -> flag (404 while
    ``chat_pagination_dm`` is off for the caller) -> friend exists and is not
    blocked (404, same as ``read_friend``) -> validate ``limit`` and the
    cursor (422, before any SQL) -> query. Only rows exchanged between the
    caller and ``friend_id`` can be returned, so a forged cursor can only
    choose a window of the caller's own conversation.

    Returns:
        dict: ``{"messages": [...], "page": {limit, has_more,
            next_cursor_timestamp, next_cursor_seq, next_cursor_id}}``.
    """
    if not flags.is_enabled("chat_pagination_dm", user_id):
        raise HTTPException(status_code=404, detail="Not Found")
    try:
        uuid.UUID(friend_id)
    except ValueError:
        raise HTTPException(status_code=404, detail="Friend not found")
    manager = FriendsManager(user_id)
    try:
        cfg = get_pagination_config()
        page_limit = cfg.page_size if limit is None else _parse_page_limit(limit, cfg.page_size, cfg.max_page_size)
        params = {
            k: v for k, v in (
                ("cursor_timestamp", cursor_timestamp), ("cursor_seq", cursor_seq), ("cursor_id", cursor_id),
            ) if v is not None
        }
        cursor = paging.decode_cursor(params, id_type="uuid", with_seq=True)
        page = manager.dm_page_for_route(friend_id, page_limit, cursor)
        if "error" in page:
            raise HTTPException(status_code=404, detail=page["error"])
        return paging.envelope("messages", page["messages"], page_limit, page["has_more"], page["next_cursor"])
    finally:
        manager.close()


@friend_router.post("/{user_id}/request", dependencies=[friend_request_dependency])
async def send_friend_request(
    user_id: str, friend_username: str, background: BackgroundTasks,
    _: str = Depends(require_match("user_id")),
) -> None:
    """Send a friend request to a user identified by username.

    Args:
        user_id: UUID of the requesting user.
        friend_username: Username of the intended recipient.

    The response is identical whether or not the username exists, is blocked
    or suspended (security D5, no enumeration oracle); only a self-request
    (400) and the pending-request cap (429) are reported distinctly.

    Raises:
        HTTPException 400: If the user attempts to add themselves.
        HTTPException 429: Over the friend-request rate limit or pending cap.
    """
    manager = FriendsManager(user_id)
    try:
        result = manager.send_add_request(friend_username)
        if result and "error" in result:
            raise HTTPException(status_code=result.get("status", 400), detail=result["error"])
        if manager.new_request_recipient_id:  # essential push, never fails the request
            background.add_task(friend_request_notifier.notify_friend_request,
                                manager.new_request_recipient_id, user_id)
    finally:
        manager.close()


@friend_router.post("/{user_id}/add", status_code=204, dependencies=[friend_accept_dependency])
async def add_friend(user_id: str, friend_username: str, _: str = Depends(require_match("user_id"))) -> None:
    """Accept a friend request and create a mutual friendship.

    Args:
        user_id: UUID of the user accepting the request.
        friend_username: Username of the user to add.

    Requires a pending request from ``friend_username`` (security D1).

    Raises:
        HTTPException 404: Uniform refusal for an unknown user, a blocked or
            suspended user, or no pending request from that user.
    """
    manager = FriendsManager(user_id)
    try:
        result = manager.add_friend(friend_username)
        if result and "error" in result:
            raise HTTPException(status_code=404, detail=result["error"])
    finally:
        manager.close()


@friend_router.post("/{user_id}/requests/{sender_id}/decline", status_code=204,
                    dependencies=[friend_decline_dependency])
async def decline_friend_request(
    user_id: str, sender_id: str, _: str = Depends(require_match("user_id")),
) -> None:
    """Decline (delete) the pending friend request from ``sender_id`` to the caller.

    Recipient-only: ``user_id`` must be the signed-in caller and only a row
    addressed to the caller is removed. The response is the same 204 whether or
    not a request exists and whether the sender is unknown, blocked or
    suspended (no enumeration oracle). No cooldown is recorded.

    Args:
        user_id: UUID of the caller (the request's recipient).
        sender_id: UUID of the user whose request is declined.
    """
    try:
        sender = str(uuid.UUID(sender_id))
    except (ValueError, AttributeError, TypeError):
        return
    manager = FriendsManager(user_id)
    try:
        manager.decline_request_by_id(sender)
    finally:
        manager.close()


@friend_router.delete("/{user_id}/{friend_id}", status_code=204)
async def remove_friend(user_id: str, friend_id: str, _: str = Depends(require_match("user_id"))) -> None:
    """Remove a friend from both users' friend lists.

    Args:
        user_id: UUID of the user initiating the removal.
        friend_id: UUID of the friend to remove.
    """
    manager = FriendsManager(user_id)
    try:
        manager.remove_friend(friend_id)
    finally:
        manager.close()


# Fixed, non-user-authored push copy (task 20260906-friend-nudges) --
# deliberately not user-composable, per this project's precedent of having
# fully removed the prior open-ended user-authored notification subsystem
# (see routes/notifications.py's docstring). A nudge is a single templated
# action against a specific friend, never free text.
_NUDGE_TITLE = "FellowScript"


def _nudge_body(sender_username: str) -> str:
    return f"{sender_username} wants you to hop back into FellowScript"


@friend_router.post("/{user_id}/{friend_id}/nudge", status_code=204)
@limiter.limit("30/minute")
async def nudge_friend(
    request: Request, user_id: str, friend_id: str, _: str = Depends(require_match("user_id")),
) -> None:
    """Send a fixed-copy "nudge" push notification to a friend, prompting
    them to come back and use FellowScript.

    Gated behind ``NUDGE_FEATURE_ENABLED`` (see
    ``backend.interactions.friends.validate_nudge_config``) -- while
    disabled, this 404s exactly as if the route didn't exist, rather than
    exposing a "feature not available" surface during rollout.

    A coarse per-IP ``30/minute`` backstop (``backend.rate_limiting.limiter``,
    the same shared instance/shape already applied to comparable
    another-user-affecting endpoints in ``messaging.py``/``profile_photo.py``)
    sits in front of the real per-(sender, recipient) rate limit below --
    it exists to blunt brute-force/enumeration traffic hitting this route at
    all, not to replace the per-recipient limit, which stays the actual
    anti-spam/harassment control.

    Friendship/block authorization is resolved by
    ``FriendsManager.check_nudge_allowed`` (friend-only, block-respecting
    both directions, deny-by-default on any unresolved case). The
    per-recipient rate-limit window is then claimed atomically via
    ``FriendsManager.claim_nudge_slot`` -- BEFORE the push is sent, closing
    the race a prior version of this endpoint had (check and mark-sent were
    two separate, unsynchronized DB round trips, letting concurrent
    requests all pass the check before either recorded a claim). This
    handler then calls ``push.send_push`` directly with fixed,
    non-user-authored copy -- no wrapper -- and releases the claim
    (``FriendsManager.release_nudge_claim``) if the send itself fails, so a
    failed send doesn't consume the sender's window for nothing.

    Args:
        request: Injected by FastAPI/slowapi for the ``@limiter.limit`` IP
            check above.
        user_id: UUID of the sender (must match the session).
        friend_id: UUID of the intended nudge recipient.

    Raises:
        HTTPException 404: The nudge feature is disabled, or the recipient
            has no registered device token to nudge.
        HTTPException 403: ``friend_id`` is not a friend of ``user_id``, or
            either direction has blocked the other (the two cases are
            deliberately not distinguished -- see
            ``FriendsManager.check_nudge_allowed``).
        HTTPException 429: A nudge was already sent to this recipient within
            the configured rate-limit window (``FriendsManager.claim_nudge_slot``
            returned ``False``), or the per-IP backstop above was tripped.
        HTTPException 502: APNs reported the push as undeliverable after
            trying both environments -- an upstream failure, not a local
            one (mirrors this project's other upstream-failure 502s).

    Note:
        A missing/unreadable APNs credential raises ``push.APNsConfigError``.
        The already-won rate-limit claim is released first (so the failed
        attempt doesn't burn the sender's window), then the error is
        deliberately re-raised uncaught -- see that class's docstring for
        why it must propagate loudly (surfaces as this route's default 500)
        rather than being swallowed.
    """
    if not is_nudge_enabled():
        raise HTTPException(status_code=404, detail="Not found")

    manager = FriendsManager(user_id)
    try:
        check = manager.check_nudge_allowed(friend_id)
        if "error" in check:
            status_by_reason = {
                "not_friends": 403,
                "unreachable": 404,
            }
            raise HTTPException(
                status_code=status_by_reason.get(check["reason"], 403),
                detail=check["error"],
            )
        # Task 20261012-notification-settings: recipient opted out of
        # "friend_activity" pushes. Same response as an unreachable friend so
        # the sender cannot read the recipient's settings; no slot is claimed.
        if not await async_is_push_enabled(friend_id, "friend_activity"):
            raise HTTPException(status_code=404, detail="This friend can't be reached right now")
        if not manager.claim_nudge_slot(friend_id):
            raise HTTPException(
                status_code=429,
                detail="You already nudged this friend recently",
            )
        try:
            sent = await send_push(
                check["token"], _NUDGE_TITLE, _nudge_body(manager.user.username),
            )
        except Exception:
            manager.release_nudge_claim(friend_id)
            raise
        if not sent:
            manager.release_nudge_claim(friend_id)
            raise HTTPException(
                status_code=502,
                detail="Couldn't deliver the nudge. Please try again.",
            )
    finally:
        manager.close()
