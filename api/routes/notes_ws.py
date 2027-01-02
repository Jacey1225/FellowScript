"""``WS /notes/ws/{user_id}/{note_id}``: live group-note editing.
Protocol: docs/architecture/collab-notes-protocol.md."""
from fastapi import APIRouter, WebSocket

from backend.auth.dependencies import SESSION_COOKIE, authenticate_ws
from backend.interactions import collab_notes
from constants import ALLOWED_WEB_ORIGINS

notes_ws_router = APIRouter()


@notes_ws_router.websocket("/notes/ws/{user_id}/{note_id}")
async def live_note_socket(websocket: WebSocket, user_id: str, note_id: str) -> None:
    # Cookie auth: a browser sends the cookie from any site, so check Origin.
    # Native clients send none.
    origin = websocket.headers.get("origin")
    if origin is not None and origin not in ALLOWED_WEB_ORIGINS:
        await websocket.close(code=1008)
        return
    authenticated = await authenticate_ws(websocket)
    if authenticated is None or authenticated != user_id:
        await websocket.close(code=collab_notes.CLOSE_SESSION)
        return
    await websocket.accept()
    await collab_notes.serve(websocket, user_id, note_id, websocket.cookies[SESSION_COOKIE])
