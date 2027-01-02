"""``GET /app/capabilities``: what this server build offers THIS user.

Session auth via ``get_current_user`` (no user id in the path). Evaluated per
user (canary lists) and, for ``testflight_only`` flags, per session
(``POST /app/testflight``). ``features`` keys come from the flag registry (flags with
``exposed_in_capabilities``), so adding a flag never needs an edit here.
Exposes booleans only: no ids, no canary lists, no state strings.

Clients treat any non-200, network error or malformed body as "all features
off, terms_current true" (a missing endpoint must not trap users behind a
terms gate).
"""
import logging

from fastapi import APIRouter, Depends, HTTPException, Request
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field

from backend.auth.dependencies import get_current_user, get_session_hash
from backend.auth.terms import terms_current
from backend.errors import SaveFailedError
from backend.interactions import flags, testflight, testflight_proof
from backend.interactions.invites_config import get_invites_config
from backend.interactions.message_reactions import capability_emoji
from backend.rate_limiting import limiter
from db import DBManager

capabilities_router = APIRouter(prefix="/app")
logger = logging.getLogger(__name__)


class TestFlightProof(BaseModel):
    jws: str = Field(min_length=1, max_length=16384)


@capabilities_router.post("/testflight")
@limiter.limit("30/minute")
def prove_testflight(request: Request, body: TestFlightProof,
                     user_id: str = Depends(get_current_user),
                     session: str | None = Depends(get_session_hash)) -> JSONResponse:
    """Record whether THIS session is a TestFlight install.

    Body ``{"jws": AppTransaction JWS}``. 200 ``{"testflight": true,
    "expires_at"}`` or ``{"testflight": false}``; a refused proof also removes
    an earlier verification of this session. 401 without a session, 422 for a
    missing or oversized field, 429 over the rate limit, 500 on a storage error.
    The client refetches ``/app/capabilities`` afterwards.
    """
    if not session:
        raise HTTPException(status_code=401, detail="Not authenticated")
    try:
        try:
            build = testflight_proof.verified_build(body.jws)
        except testflight_proof.ProofRefused as e:
            logger.info("testflight proof refused user=%s reason=%s", user_id, e.reason)
            testflight.clear(session)
            return JSONResponse({"testflight": False}, headers={"Cache-Control": "no-store"})
        expires_at = testflight.store(session, build)
    except Exception as e:  # noqa: BLE001 - never echo the proof
        logger.error("DB_WRITE_FAILURE op=testflight table=session_testflight error=%s", type(e).__name__)
        raise SaveFailedError() from e
    return JSONResponse({"testflight": True, "expires_at": expires_at.isoformat()},
                        headers={"Cache-Control": "no-store"})


@capabilities_router.get("/capabilities")
def get_capabilities(user_id: str = Depends(get_current_user),
                     session: str | None = Depends(get_session_hash)) -> JSONResponse:
    features = flags.evaluate_all(user_id, exposed_only=True, testflight=testflight.is_verified(session))
    explore = None
    if features.get("explorer_browse"):
        explore = get_invites_config().public_base_url + "/#/explore"
    db = DBManager()
    try:
        current = terms_current(db.cur, user_id)
    finally:
        db.close()
    return JSONResponse(
        {"v": 1, "features": features, "links": {"explore": explore}, "terms_current": current,
         "reaction_emoji": capability_emoji(user_id)},
        headers={"Cache-Control": "no-store"},
    )
