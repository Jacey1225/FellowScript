from fastapi import APIRouter, BackgroundTasks, HTTPException, Request, WebSocket, WebSocketDisconnect, Depends, Query
from fastapi.responses import JSONResponse
from backend.interactions.websockets import ConnectionManager
from backend.interactions.thread_send import send_thread_message
from backend.interactions.friends import FriendsManager
from backend.interactions.profile_limits import friend_accept_dependency, friend_request_dependency
from backend.interactions import flags, friend_request_notifier, voice_messages
from backend.interactions.voice_messages_config import get_voice_messages_config
from backend.interactions.chat_config import get_pagination_config
from backend.interactions.devotion import DevotionManager, is_legacy_dm_session
from backend.interactions.attachments import generate_upload_policy, AttachmentConfigError
from backend.interactions.gif_search import search_gifs, browse_gifs, GifConfigError, GifSearchError
from backend.auth.dependencies import get_current_user, require_match, authenticate_ws
from backend.rate_limiting import limiter
from schemas.message import UploadUrlRequest
from botocore.exceptions import ClientError
import boto3
from backend.interactions.session_call_transcription import join_transcription_fields
import logging
import uuid
import json

ws_router    = APIRouter(prefix="/message")
chime_router = APIRouter(prefix="/chime")
manager      = ConnectionManager()
logger       = logging.getLogger(__name__)

_CHIME_ERROR_DETAIL = "Could not start the call. Please try again."


def _enforce_dm_call_rules(db: DevotionManager, session: dict, user_id: str) -> None:
    """Task 20261028-dm-direct-call security review: the /chime routes are a
    second entry to the same Chime meeting as /devotions/join-call, so they
    must apply the same DM rules. Legacy scheduled DM rows are inert (410), and
    the ad hoc DM call row also requires the caller to be in the verified,
    non-blocked friendship roster (fail closed). Group sessions: no change."""
    if is_legacy_dm_session(session):
        raise HTTPException(
            status_code=410,
            detail="Scheduled sessions are no longer available in direct messages. Start a call instead.",
        )
    if session.get("call_kind") and user_id not in db.real_group_roster(str(session.get("group_id") or "")):
        raise HTTPException(status_code=403, detail="Not authorized")


_SIGNAL_TYPES = frozenset({
    "call-invite", "call-accept", "call-reject", "call-end",
    "offer", "answer", "ice-candidate",
    "session-created", "session-joined", "session-left", "talking",
})

chime = boto3.client("chime-sdk-meetings", region_name="us-east-1")


def _create_and_save_meeting(db: DevotionManager, session_id: str) -> dict:
    """Create a fresh Chime meeting for ``session_id`` and persist it --
    shared by the initial lazy-create path (``_get_or_create_meeting``) and
    the stale-meeting recreate path (``_create_attendee``) so both save
    through the same call."""
    resp = chime.create_meeting(
        ClientRequestToken=str(uuid.uuid4()),
        MediaRegion="us-east-1",
        ExternalMeetingId=session_id,
    )
    meeting_data = resp["Meeting"]
    db.save_chime_meeting(session_id, meeting_data["MeetingId"], meeting_data)
    from backend.interactions.session_call_transcription import on_meeting_recreated
    on_meeting_recreated(session_id)
    return meeting_data


def _is_meeting_not_found(e: ClientError) -> bool:
    """True only for Chime's specific "meeting no longer exists" error.

    Confirmed against botocore's own chime-sdk-meetings service model:
    ``CreateAttendee`` raises ``NotFoundException`` ("One or more of the
    resources in the request does not exist in the system") when the
    ``MeetingId`` has been torn down (e.g. AWS's own idle-meeting expiry).
    This must stay a narrow match on that one error code -- never a blanket
    ``except ClientError`` retry -- so a genuinely different failure (e.g.
    the AccessDeniedException IAM misconfiguration 20260827 fixed) keeps
    falling through to the existing generic-error path unchanged (task
    20260916-chime-stale-meeting-retry; Q14 fail-closed / "don't
    blanket-catch-and-retry").
    """
    return e.response.get("Error", {}).get("Code") == "NotFoundException"


def _get_or_create_meeting(session_id: str, user_id: str) -> dict:
    """Return the existing Chime meeting for a session, creating it if needed.

    ``user_id`` must be authorized on the session (creator, existing
    participant, or a member of the group/DM it belongs to) -- mirrors the
    check ``devotion.py::join_call`` already applies to the same underlying
    feature; this parallel chime_router implementation was missing it.

    The ``chime_meeting_id and meeting_data`` cached-trust branch below
    stays lazy on purpose (task 20260916-chime-stale-meeting-retry): it
    makes no AWS call, so it can't itself surface a "meeting not found"
    error to recover from -- it just returns whatever was last cached, dead
    or not. Validating liveness here would mean a ``get_meeting`` call on
    every ``start_meeting``, for no benefit, since the actual self-healing
    point is ``create_attendee`` in ``_create_attendee`` below, which is
    where a torn-down meeting would fail anyway.
    """
    db = DevotionManager()
    try:
        session = db.get_session(session_id)
        if not session:
            raise HTTPException(status_code=404, detail="Session not found")
        if not db.is_authorized(session, user_id):
            raise HTTPException(status_code=403, detail="Not authorized")
        _enforce_dm_call_rules(db, session, user_id)

        chime_meeting_id = session.get("chime_meeting_id", "")
        meeting_data     = session.get("chime_meeting") or {}
        if isinstance(meeting_data, str):
            meeting_data = json.loads(meeting_data)

        if chime_meeting_id and meeting_data:
            return meeting_data

        try:
            return _create_and_save_meeting(db, session_id)
        except ClientError as e:
            logger.error("Chime create_meeting failed for session %s: %s", session_id, e)
            raise HTTPException(status_code=500, detail=_CHIME_ERROR_DETAIL)
    finally:
        db.close()


def _create_attendee(db: DevotionManager, session_id: str, chime_meeting_id: str, user_id: str) -> tuple[dict, dict | None]:
    """Create an attendee for ``chime_meeting_id``, transparently recreating
    the meeting and retrying once if it's a torn-down meeting.

    Returns ``(attendee, new_meeting)`` -- ``new_meeting`` is ``None`` on the
    ordinary path and the freshly created ``Meeting`` dict when a recreate
    happened, so the caller can surface it to a client that may otherwise be
    holding a now-stale ``Meeting`` from an earlier ``start_meeting`` call.
    """
    try:
        resp = chime.create_attendee(MeetingId=chime_meeting_id, ExternalUserId=user_id)
        return resp["Attendee"], None
    except ClientError as e:
        if not _is_meeting_not_found(e):
            logger.error("Chime create_attendee failed for meeting %s, user %s: %s", chime_meeting_id, user_id, e)
            raise HTTPException(status_code=500, detail=_CHIME_ERROR_DETAIL)

        # Cached chime_meeting_id refers to a meeting AWS already tore down
        # (idle-meeting expiry) -- transparently recreate it and retry once,
        # rather than surfacing a terminal failure for a stale-cache case.
        logger.warning(
            "Chime meeting %s for session %s no longer exists (torn down); "
            "recreating and retrying create_attendee once",
            chime_meeting_id, session_id,
        )
        try:
            new_meeting = _create_and_save_meeting(db, session_id)
            resp = chime.create_attendee(MeetingId=new_meeting["MeetingId"], ExternalUserId=user_id)
            return resp["Attendee"], new_meeting
        except ClientError as retry_e:
            # Recreate itself failed, or the retried create_attendee failed
            # for any reason (including a second "not found") -- fall back
            # to the generic error rather than looping again.
            logger.error(
                "Chime create_attendee retry after meeting recreation failed "
                "for session %s, user %s: %s",
                session_id, user_id, retry_e,
            )
            raise HTTPException(status_code=500, detail=_CHIME_ERROR_DETAIL)


@ws_router.websocket("/ws/{user_id}")
async def websocket_endpoint(websocket: WebSocket, user_id: str, msg_type: str = "chat") -> None:
    session_user = await authenticate_ws(websocket)
    if session_user is None or session_user != user_id:
        await websocket.close(code=4401)
        return
    await manager.connect(user_id, websocket)
    try:
        try:
            while True:
                payload = await websocket.receive_json()
                # Any frame at all on this socket is proof of life for the
                # heartbeat liveness check (ConnectionManager.run_heartbeat_check)
                # — a real chat/signal send, or a future explicit "pong" reply.
                # This doesn't need to gate the blocking receive_json() call
                # above with its own timeout: the heartbeat's periodic probe
                # runs as an independent background task
                # (ConnectionManager.start_heartbeat), decoupled from whatever
                # this particular connection's receive loop is doing.
                manager.touch(user_id)
                # Never trust the client-supplied sender identity — a connected
                # user could otherwise claim to be anyone in `from_user` and
                # impersonate them in DMs/group chat/call signaling, bypassing
                # block enforcement (which keys off this field).
                payload["from_user"] = session_user
                effective_type = payload.get("type") or msg_type
                if effective_type == "pong":
                    # Client-side reply to our heartbeat ping (not sent by the
                    # current iOS client yet, but harmless/inert here for any
                    # client — including a future one, or the web client —
                    # that does reply) — touch() above already recorded it.
                    continue
                if effective_type in _SIGNAL_TYPES:
                    await manager.send_sig(payload)
                elif effective_type == "thread_message":
                    await send_thread_message(manager, payload)
                else:
                    await manager.send_msg(payload)
        except WebSocketDisconnect:
            pass
    finally:
        # Previously this only ran on a clean WebSocketDisconnect. Any other
        # exception escaping the loop (e.g. a malformed frame from
        # receive_json(), or a manager dispatch error) left this user's dead
        # socket behind in ConnectionManager.active_connections — every
        # future message sent to them would then hit the same failure, and
        # (before the send_msg/send_sig hardening above) could even crash an
        # unrelated sender's connection loop. Run cleanup on every exit path.
        await manager.disconnect(user_id, websocket)


@chime_router.post("/{session_id}")
async def start_meeting(session_id: str, current_user: str = Depends(get_current_user)) -> dict:
    """Get or create the Chime meeting for a session."""
    return {"Meeting": _get_or_create_meeting(session_id, current_user)}


@chime_router.post("/{session_id}/{user_id}/attend")
async def join_meeting(session_id: str, user_id: str, _: str = Depends(require_match("user_id"))) -> dict:
    """Create an attendee token for a user joining a session's Chime meeting."""
    db = DevotionManager()
    try:
        session = db.get_session(session_id)
        if not session:
            raise HTTPException(status_code=404, detail="Session not found")
        if not db.is_authorized(session, user_id):
            raise HTTPException(status_code=403, detail="Not authorized")
        _enforce_dm_call_rules(db, session, user_id)
        chime_meeting_id = session.get("chime_meeting_id", "")
        if not chime_meeting_id:
            raise HTTPException(status_code=400, detail="No active meeting for this session")
        attendee, new_meeting = _create_attendee(db, session_id, chime_meeting_id, user_id)
        result: dict = {"Attendee": attendee}
        # Same consent + relay signals as /devotions/join-call (web/desktop use this path).
        result.update(join_transcription_fields(
            session_id, (new_meeting or {}).get("MeetingId") or chime_meeting_id, user_id,
            str(session.get("creator_id") or "")))
        if new_meeting is not None:
            # The cached meeting had been torn down and was transparently
            # recreated -- surface the fresh Meeting so a caller relying on
            # this two-step flow can reinitialize against it instead of the
            # stale one it may hold from an earlier start_meeting call.
            result["Meeting"] = new_meeting
        return result
    finally:
        db.close()


@ws_router.get("/messages/{host_user}/")
async def read_dm(
    host_user: str,
    guest_user: str,
    limit: str | None = Query(default=None, description="Opt in to paging (e.g. limit=1 for a last-message preview). Ignored while DM pagination is off for the caller."),
    _: str = Depends(require_match("host_user")),
) -> dict:
    friend_manager = FriendsManager(host_user)
    try:
        page_limit = None
        if limit is not None and flags.is_enabled("chat_pagination_dm", host_user):
            from routes.community import _parse_page_limit  # shared limit validation
            cfg = get_pagination_config()
            page_limit = _parse_page_limit(limit, cfg.initial_page_size, cfg.max_page_size)
        result = friend_manager.read_friend(guest_user, page_limit=page_limit)
        if "error" in result:
            raise HTTPException(status_code=404, detail=result["error"])
        return {"payload": result}
    finally:
        friend_manager.close()


@ws_router.post("/upload-url/{user_id}")
@limiter.limit("30/minute")
async def request_upload_url(
    request: Request,
    user_id: str,
    info: UploadUrlRequest,
    _: str = Depends(require_match("user_id")),
) -> dict:
    """Issue a presigned S3 POST policy for a direct-to-S3 attachment upload.

    Authenticated + self-scoped (``require_match``): a user can only ever
    request an upload URL for themselves. Deny-by-default -- an
    ``attachment_kind``/``content_type`` combination outside the per-kind
    allowlist is rejected (400) rather than falling back to a generic
    bucket (Security Posture Q2/Q14). The client uploads the raw bytes
    directly to S3 with the returned ``url``/``fields``; the server never
    receives them.

    Raises:
        HTTPException 400: If ``attachment_kind``/``content_type`` isn't a
            recognized, allowed combination, or the kind is ``voice`` while
            flag ``voice_messages`` is off for the caller.
        HTTPException 503: If attachment uploads aren't configured yet
            (missing S3_BUCKET_NAME/S3_REGION).
    """
    if info.attachment_kind == voice_messages.KIND and not flags.is_enabled(voice_messages.FLAG, user_id):
        raise HTTPException(status_code=400, detail="Voice messages are not available.")
    try:
        return generate_upload_policy(user_id, info.attachment_kind, info.content_type)
    except ValueError as e:
        raise HTTPException(status_code=400, detail=str(e))
    except AttachmentConfigError as e:
        logger.error("Attachment upload requested but not configured: %s", e)
        raise HTTPException(status_code=503, detail="Attachment uploads are not available right now.")


def _voice_playback_rate() -> str:
    return get_voice_messages_config().playback_url_rate


def _voice_user_key(request: Request) -> str:
    # Runs after require_match resolved the path user_id against the session.
    # The URL path holds {message_id}, so a fixed shared scope makes one bucket per user.
    return f"voice-playback-user:{request.path_params.get('user_id')}"


# Plain ``def``: blocking DB work runs in the threadpool.
@ws_router.get("/voice-url/{user_id}/{message_id}")
@limiter.shared_limit(_voice_playback_rate, scope="voice_playback_url", key_func=_voice_user_key)
def voice_playback_url(
    request: Request,
    user_id: str,
    message_id: str,
    _: str = Depends(require_match("user_id")),
) -> JSONResponse:
    """A fresh playback URL for one voice message (main chat or thread), for a
    client whose earlier ``attachment_url`` expired. Returns ``{"id",
    "attachment_url", "expires_in"}``; never the stored key. Not gated by the
    ``voice_messages`` flag (playback of stored messages always works).

    Raises:
        HTTPException 404: One uniform answer for an unknown, deleted or
            non-voice message and for a caller who may not read it.
        HTTPException 503: If attachment storage is unavailable.
    """
    db = voice_messages.VoiceMessageManager(user_id)
    try:
        result = db.playback_url(message_id)
    finally:
        db.close()
    if result is None:
        raise HTTPException(status_code=404, detail={"code": "not_found", "message": "Not found"})
    if not result["attachment_url"]:
        raise HTTPException(status_code=503, detail="Attachments are not available right now.")
    return JSONResponse(result, headers={"Cache-Control": "no-store"})


@ws_router.get("/gif-search")
@limiter.limit("30/minute")
async def gif_search(
    request: Request,
    q: str = "",
    page_token: str | None = None,
    _: str = Depends(get_current_user),
) -> dict:
    """Authenticated GIF search/browse, proxied server-side so the provider
    API key never reaches the client (Security Posture Q2/Q6). Returns only
    the fields the composer needs, not the provider's raw response.

    An empty/absent ``q`` requests the default-browse (trending/featured)
    page shown before any query is typed, instead of a search -- same auth
    + rate limit, no new trust boundary. ``page_token`` is only meaningful
    for the browse mode: pass back a previous browse response's
    ``next_page_token`` to fetch the next page; omit it for the first page.
    A non-empty ``q`` behaves exactly as before and ignores ``page_token``.

    Rate-limited per client IP (mirrors this file's other endpoints) so one
    account can't burn the shared provider quota/cost for everyone.

    Raises:
        HTTPException 503: If GIF search isn't configured yet (missing/
            unrecognized GIF_PROVIDER or GIF_PROVIDER_API_KEY).
        HTTPException 502: If the configured provider's API call itself fails.
    """
    try:
        if q.strip():
            results = await search_gifs(q)
            return {"results": results}
        browsed = await browse_gifs(page_token)
        return {
            "results": browsed["results"],
            "next_page_token": browsed["next_page_token"],
            "has_more": browsed["has_more"],
        }
    except GifConfigError as e:
        logger.error("GIF search requested but not configured: %s", e)
        raise HTTPException(status_code=503, detail="GIF search is not available right now.")
    except GifSearchError as e:
        logger.warning("GIF search failed: %s", e)
        raise HTTPException(status_code=502, detail="Couldn't reach the GIF search provider — please try again.")


@ws_router.post("/friend-request", dependencies=[friend_request_dependency])
async def send_request(
    user_id: str, friend_user: str, background: BackgroundTasks,
    _: str = Depends(require_match("user_id")),
) -> None:
    friend_manager = FriendsManager(user_id)
    try:
        result = friend_manager.send_add_request(friend_user)
        if result and "error" in result:
            raise HTTPException(status_code=result.get("status", 400), detail=result["error"])
        if friend_manager.new_request_recipient_id:  # essential push, never fails the request
            background.add_task(friend_request_notifier.notify_friend_request,
                                friend_manager.new_request_recipient_id, user_id)
    finally:
        friend_manager.close()


@ws_router.post("/add-friend", status_code=204, dependencies=[friend_accept_dependency])
async def add_friend(host_user: str, user_to_add: str, _: str = Depends(require_match("host_user"))) -> None:
    friend_manager = FriendsManager(host_user)
    try:
        result = friend_manager.add_friend(user_to_add)
        if result and "error" in result:  # uniform refusal, same as POST /friends/{id}/add
            raise HTTPException(status_code=404, detail=result["error"])
    finally:
        friend_manager.close()


@ws_router.delete("/remove-friend", status_code=204)
async def remove_friend(host_user: str, user_to_del: str, _: str = Depends(require_match("host_user"))) -> None:
    friend_manager = FriendsManager(host_user)
    try:
        friend_manager.remove_friend(user_to_del)
    finally:
        friend_manager.close()
