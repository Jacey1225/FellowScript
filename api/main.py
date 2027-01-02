from fastapi import FastAPI, HTTPException, Response, Depends, Request
from psycopg2.errors import UniqueViolation
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse
from contextlib import asynccontextmanager
import asyncio
from routes.notes import notes_router
from routes.notes_ws import notes_ws_router
from backend.interactions.collab_notes import manager as live_notes
from backend.interactions import note_autosave
from constants import ALLOWED_WEB_ORIGINS
from routes.messaging import ws_router, chime_router
from routes.community import group_router, friend_router
from routes.filtering import filter_router, sorting_router
from routes.devotion import devo_router
from routes.session_rooms import session_rooms_router
from routes.agent import agent_router, ask_ai_router
from routes.notifications import notification_router
from routes.subscription import subscription_router
from routes.donation import donation_router
from routes.reports import report_router
from routes.blocks import block_router
from routes.monitoring import monitoring_router
from routes.admin_users import admin_users_router
from routes.activity_monitoring import activity_monitoring_router
from routes.activity_calendar import activity_calendar_router
from routes.profile_photo import profile_photo_router
from routes.profile import profile_router
from backend.interactions.profile import legacy_user_view
from routes.group_info import group_info_router
from routes.group_announcements import group_announcements_router
from routes.messages_delete import messages_delete_router
from routes.message_reactions import message_reactions_router
from routes.message_pins import message_pins_router
from routes.shared_objects import shared_objects_router
from routes.threads import threads_router
from routes.invites import invites_router
from routes.app_capabilities import capabilities_router
from routes.explorer import explorer_router
from routes.explorer_admin import explorer_admin_router
from routes.join_requests import join_requests_router
from routes.flags_admin import flags_admin_router
from routes.home_messages import home_message_router, home_messages_admin_router
from routes.affiliates import affiliates_router
from routes.affiliate_payouts import payouts_router, admin_payouts_router
from routes.email_verification import email_verification_router
from backend.auth.email_verification import (
    EmailVerificationManager, record_provider_verified, send_verification_email,
    is_enabled as email_verification_enabled, is_email_verified,
)
from backend.auth.email_verification_config import get_email_verification_config
from routes.promo import promo_router, promo_admin_router, rewards_admin_router, rewards_router
from schemas.subscription import NOTES_MAX_BODY_BYTES
from schemas.users import SignUp, Login, UpdateUser, User, CURRENT_TERMS_VERSION
from datetime import datetime, timezone
from pydantic import BaseModel, Field
import uvicorn
import bcrypt
import os
import json
import uuid
import logging
import httpx
import jwt
from jwt import PyJWKClient
from slowapi import _rate_limit_exceeded_handler
from slowapi.errors import RateLimitExceeded
from slowapi.middleware import SlowAPIMiddleware
from db import DBManager, BACKUP_DB_NAME, _connect, create_tables
from backend.errors import SaveFailedError, TimelineGenerationError, TemplateDerivationError, NoSummarizableContentError
from backend.rate_limiting import get_client_ip, limiter
from backend.subscription.owner_rewards import credit_signup_reward
from backend.interactions.helpers import load_users_data, save_users_data, save_user_row, insert_user_row
from backend.interactions.highlight_visibility import set_new_account_default
from backend.interactions.attachments import generate_download_url, delete_object
from backend.subscription.subscriptions import SubscriptionsManager
from backend.auth.sessions import SessionManager
from backend.auth.password_reset import PasswordResetManager
from backend.auth.mfa import MFAManager
from backend.auth.passwords import verify_password
from backend.auth.dependencies import get_current_user, require_match, set_session_cookie, SESSION_COOKIE
from backend.email.ses_client import send_email, EmailSendError
from backend.email.templates import password_reset_email, mfa_code_email, mfa_setup_code_email


class GoogleAuth(BaseModel):
    credential: str
    # Only enforced on the new-account branch below — these classes also serve
    # existing-user sign-ins, where the field is irrelevant.
    terms_accepted: bool = False
    invite_code: str | None = Field(default=None, max_length=64)


class AppleAuth(BaseModel):
    identity_token: str
    full_name: str | None = None
    email: str | None = None
    terms_accepted: bool = False
    invite_code: str | None = Field(default=None, max_length=64)


class PasswordResetRequest(BaseModel):
    email: str


class PasswordResetConfirm(BaseModel):
    token: str
    new_password: str


class MFACode(BaseModel):
    code: str


class MFAVerifyLogin(BaseModel):
    user_id: str
    code: str


class MFADisable(BaseModel):
    plain_pass: str

logging.basicConfig(level=logging.INFO, format="%(asctime)s [%(name)s] %(levelname)s - %(message)s")
logger = logging.getLogger(__name__)


@asynccontextmanager
async def lifespan(_: FastAPI):
    # Self-healing schema migration (task 20260903-account-events-not-loading,
    # step 2) — apply create_tables()'s CREATE TABLE IF NOT EXISTS / ALTER
    # TABLE ... ADD COLUMN IF NOT EXISTS statements on every boot, so a code
    # change that adds a column (e.g. agent_heartbeats.notes_public, task
    # 20260903-notes-public-repurpose) can never again ship and silently
    # outrun the live schema. Before this, create_tables() was only ever
    # invoked by hand (api/scripts/migrate_json_to_postgres.py, or an ad hoc
    # SSH session) — nothing ran it automatically, despite
    # docs/architecture/data.md already (incorrectly, until now) documenting
    # "these run on every server startup." All statements inside
    # create_tables() are idempotent (IF NOT EXISTS / ADD COLUMN IF NOT
    # EXISTS), so re-running it against an already-current schema on every
    # restart is a safe no-op — this is the smallest fix that closes the
    # gap, not a new migration-framework dependency. Deliberately not caught,
    # same posture as validate_apns_config() below: a schema that fails to
    # apply should stop the deploy loudly rather than let the app serve
    # traffic against a schema it doesn't actually have.
    _migration_conn = _connect()
    try:
        create_tables(_migration_conn.cursor())
        _migration_conn.commit()
        logger.info("Schema migration check complete (create_tables ran at startup).")
    finally:
        _migration_conn.close()

    # Eager APNs config validation (task
    # 20260903-push-notifications-not-delivering) — must run before the app
    # starts serving traffic, so a misconfigured/unreadable push credential
    # fails loudly at boot instead of degrading every push silently and
    # indefinitely (the prior failure mode: a file-permission mismatch on
    # the live host's AuthKey_*.p8 recurred in logs for 48+ hours with no
    # other signal). Deliberately not caught here — an invalid deployment
    # should refuse to start.
    from backend.interactions.push import validate_apns_config, validate_voip_config
    validate_apns_config()

    # Eager VoIP-topic config validation (task 20260916-callkit-voip-ring)
    # -- same rationale as validate_apns_config just above: VOIP_APNS_TOPIC
    # is new required config (Configuration Philosophy Q4 -- no implicit
    # default), required regardless of whether RING_VOIP_ENABLED currently
    # gates the feature on, so a deploy that hasn't set it explicitly (or
    # set it to the wrong format) fails loudly at boot rather than every
    # VoIP-type ring push silently getting dropped by Apple. Deliberately
    # not caught here.
    validate_voip_config()

    # Eager attachment/GIF-search config validation (task
    # 20260904-messaging-attachments) -- same rationale as validate_apns_config
    # just above: a misconfigured deployment (missing S3_BUCKET_NAME/
    # S3_REGION, or an unset/unrecognized GIF_PROVIDER/GIF_PROVIDER_API_KEY)
    # must fail loudly at boot, not degrade every upload/GIF-search request
    # silently and indefinitely. Deliberately not caught here.
    from backend.interactions.attachments import validate_attachment_config
    from backend.interactions.gif_search import validate_gif_config
    validate_attachment_config()
    validate_gif_config()

    # Eager nudge-feature config validation (task 20260906-friend-nudges) --
    # same rationale as validate_apns_config/validate_attachment_config just
    # above: NUDGE_FEATURE_ENABLED and NUDGE_RATE_LIMIT_HOURS are new
    # required config (Configuration Philosophy Q4 -- no implicit default),
    # so a deploy that hasn't set them explicitly must fail loudly at boot
    # rather than the nudge endpoint silently running with a guessed
    # rate-limit window. Deliberately not caught here.
    from backend.interactions.friends import validate_nudge_config
    validate_nudge_config()

    # Eager ring-feature config validation (task 20260916-call-ring-members)
    # -- same rationale as validate_apns_config/validate_nudge_config just
    # above: RING_FEATURE_ENABLED and RING_COOLDOWN_MINUTES are new required
    # config (Configuration Philosophy Q4 -- no implicit default), so a
    # deploy that hasn't set them explicitly must fail loudly at boot rather
    # than the ring endpoint silently running with a guessed cooldown
    # window. Deliberately not caught here.
    from backend.interactions.devotion import validate_ring_config
    validate_ring_config()

    # Eager join-window config validation (task
    # 20260920-session-join-window-gating) -- same rationale as
    # validate_apns_config/validate_ring_config just above:
    # SESSION_JOIN_GRACE_MINUTES is new required config (Configuration
    # Philosophy Q4 -- no implicit default), so a deploy that hasn't set it
    # explicitly must fail loudly at boot rather than every join request
    # silently running against a guessed early-join grace period.
    # Deliberately not caught here.
    from backend.interactions.devotion import validate_join_window_config
    validate_join_window_config()

    # Eager web free-trial config validation (task 20260930-creator-friend-codes,
    # step 1) -- TRIAL_MONTHS (0 = no trial) has no implicit default, same
    # rationale as every validate_*_config() call above. Deliberately not
    # caught here.
    from backend.subscription.stripe_service import validate_trial_config
    validate_trial_config()

    # Eager promo-code config validation (task 20260930-creator-friend-codes):
    # PROMO_CODES_ENABLED / PROMO_DISCOUNT_PERCENT / PROMO_VALIDATE_RATE_LIMIT,
    # no implicit defaults. Deliberately not caught here.
    from backend.subscription.promo import validate_promo_config
    validate_promo_config()

    # Eager owner-reward config validation (task 20261001-promo-owner-rewards):
    # OWNER_REWARD* / APPLE_PROMO_* (no implicit defaults); the Apple .p8 is
    # only loaded when OWNER_REWARDS_ENABLED=true. Deliberately not caught here.
    from backend.subscription.owner_rewards import validate_owner_rewards_config
    validate_owner_rewards_config()

    # Eager iOS offer-code config validation (task 20261003-ios-friend-offer-code-redeem):
    # IOS_OFFER_CODE* / APPLE_ASC_* / APPLE_OFFER_CODE_* / APPLE_APP_STORE_ID, no
    # implicit defaults; the ASC .p8 is only loaded when IOS_OFFER_CODES_ENABLED=true.
    # Deliberately not caught here.
    from backend.subscription.apple_offer_codes import validate_offer_codes_config
    validate_offer_codes_config()

    # Eager Bible data validation (task 20260927-esv-bible-source-migration,
    # revision 2) -- same rationale as every validate_*_config() call above.
    # `data/bible.json` is now generated from a vendored, pinned World
    # English Bible source (backend/bibleHandling/generate_bible_data.py,
    # backend/bibleHandling/web_source.py) rather than scraped from a PDF or
    # fetched from api.esv.org; `generate_bible_data.py`'s own `main()`
    # already runs this same check as a post-generation self-check, and it
    # was confirmed clean (all 66 books, 1,189 chapters) against the actual
    # regenerated, shipped `bible.json` this task produced. Wiring it in
    # here too means a future regeneration that somehow reintroduces a
    # malformed chapter fails the deploy loudly at boot, instead of
    # degrading every highlight preview/push silently in production.
    from backend.interactions.bible_text import validate_bible_data
    validate_bible_data()

    # Eager invite-links config validation (task 20260929-group-invite-links)
    # -- api/config/invites.json is a structured file (not env vars) with no
    # implicit defaults; a missing/invalid file refuses to boot. Deliberately
    # not caught here.
    from backend.interactions.invites_config import validate_invites_config
    validate_invites_config()
    from backend.auth.admin_users_config import validate_admin_users_config
    validate_admin_users_config()
    from backend.interactions.invites_config import validate_invite_link_secret
    validate_invite_link_secret()  # INVITE_LINK_SECRET: required, min length, never logged

    # Registered startup checks (backend/startup_checks.py): config sections and
    # registries added by later tasks, one entry per line. Deliberately not
    # caught here.
    from backend.startup_checks import validate_all
    validate_all()

    # Import every module that registers lifecycle hooks / report resolvers /
    # report removers (the CLIs call this too; see backend/registrations.py).
    from backend.registrations import load_all as load_registrations
    load_registrations()

    from backend.interactions.scheduler import start_scheduler
    start_scheduler()
    # WS connection-liveness heartbeat (task
    # 20260902-chat-push-notification-failure) — must start after a live
    # event loop exists, not at ConnectionManager's module-import-time
    # construction in routes/messaging.py, hence wiring it here rather than
    # in __init__.
    from routes.messaging import manager as ws_manager
    ws_manager.start_heartbeat()
    # Finish any live-note copy a crash left behind; never blocks the boot.
    try:
        live_notes.materialize_dirty()
    except Exception as e:  # noqa: BLE001
        logger.error("live note boot recovery failed: %s", type(e).__name__)
    # Finishes new notes whose client never did (announce once, or remove if empty).
    cleanup = asyncio.create_task(note_autosave.cleanup_forever())
    yield
    cleanup.cancel()
    live_notes.shutdown()


app = FastAPI(lifespan=lifespan)

# Rate-limits brute-force-able unauthenticated endpoints (signup/login) by
# client IP. Most authenticated routes (e.g. PUT /user/{id}) already require
# a valid session and aren't guessable, so they're out of scope for this --
# the one exception is routes/monitoring.py's POST .../report (on-demand
# debugging-agent rerun), which is authenticated but rate-limited anyway
# because each call is an expensive/abusable OpenRouter LLM call, not because
# it's guessable. `limiter` itself lives in backend/rate_limiting.py so that
# module (and any other route module) can apply `@limiter.limit(...)` without
# importing back through this file.
app.state.limiter = limiter
app.add_exception_handler(RateLimitExceeded, _rate_limit_exceeded_handler)
app.add_middleware(SlowAPIMiddleware)


async def _save_failed_handler(request: Request, exc: SaveFailedError) -> JSONResponse:
    """App-wide handler for db-write-failure-signaling workflow, step 2: a
    DBManager.insertion/.update/.delete call reported failure and the call
    site raised instead of continuing as if it had succeeded. Registered
    the same way slowapi's RateLimitExceeded is above, so every one of the
    ~30+ call sites across routes/*.py and the *Manager classes they call
    into reports the same 503 "couldn't be saved" response regardless of
    which layer raised it -- no per-route try/except needed.
    """
    return JSONResponse(status_code=503, content={"detail": exc.message})


app.add_exception_handler(SaveFailedError, _save_failed_handler)


@app.middleware("http")
async def _notes_body_size_guard(request: Request, call_next):
    """Reject oversized /notes request bodies from Content-Length before the
    handler parses them (task 20260929-free-note-char-cap, payload guard). The
    per-note character cap runs after parsing, so this bounds what a client can
    make the server buffer. 413, never a 500. A missing/garbled Content-Length
    is left to the reverse proxy's own body limit."""
    if request.url.path.startswith("/notes") and request.method in ("POST", "PUT"):
        try:
            declared = int(request.headers.get("content-length", "0"))
        except ValueError:
            declared = 0
        if declared > NOTES_MAX_BODY_BYTES:
            return JSONResponse(status_code=413, content={"detail": "Request body too large."})
    return await call_next(request)


async def _timeline_generation_failed_handler(request: Request, exc: TimelineGenerationError) -> JSONResponse:
    """App-wide handler for the timeline-planning agent's own bounded-retry
    exhaustion (task 20260906-heartbeat-timeline-instructions). Registered
    the same way as ``_save_failed_handler`` above -- the only caller that
    lets this propagate this far uncaught is ``AgentManager.add_heartbeat``
    (an initial-generation failure means no heartbeat row was created at
    all); ``commit_hb_response``/``_commit_hb_response_forced`` catch this
    themselves at fire time instead, to unwind their own claim/lock first.
    502, not 503: this is an upstream (LLM) failure, not a local write
    failure, mirroring ``summarize_session``'s existing 502 for the same
    OpenRouter-call-failed case.
    """
    return JSONResponse(status_code=502, content={"detail": exc.message})


app.add_exception_handler(TimelineGenerationError, _timeline_generation_failed_handler)


async def _template_derivation_failed_handler(request: Request, exc: TemplateDerivationError) -> JSONResponse:
    """App-wide handler for a failed note-template derivation (task
    20261017-devotion-note-format) reaching a route uncaught: add_heartbeat
    (no row created) or update_heartbeat (nothing written). 502 for the same
    upstream-LLM-failure reason as the timeline handler above."""
    return JSONResponse(status_code=502, content={"detail": exc.message})


app.add_exception_handler(TemplateDerivationError, _template_derivation_failed_handler)


async def _no_summarizable_content_handler(request: Request, exc: NoSummarizableContentError) -> JSONResponse:
    """App-wide handler for ``summarize_session``'s no-real-content guard
    (task 20260915-session-summary-note-fixes), registered the same way as
    ``_save_failed_handler``/``_timeline_generation_failed_handler`` above.
    422, not 502/503: this is neither an upstream LLM failure nor a local
    write failure -- the request itself has nothing summarizable in it, so
    the endpoint never reaches the LLM call or a note write at all.
    """
    return JSONResponse(status_code=422, content={"detail": exc.message})


app.add_exception_handler(NoSummarizableContentError, _no_summarizable_content_handler)

app.add_middleware(
    CORSMiddleware,
    allow_origins=list(ALLOWED_WEB_ORIGINS),
    allow_methods=["*"],
    allow_headers=["*"],
    # Explicit rather than relying on the library default (False): the
    # deployed frontend calls the API same-origin (reverse-proxied through
    # fellowscript.com), so the session cookie never needs cross-origin
    # credentialing. The one cross-origin entry above (localhost:5173, for
    # local dev against the deployed API) is intentionally left without
    # credentials for the same reason -- flip to True only if that dev
    # workflow starts needing `credentials: 'include'` against this API.
    allow_credentials=False,
)

app.include_router(notes_router)
app.include_router(notes_ws_router)
app.include_router(ws_router)
app.include_router(chime_router)
app.include_router(group_router)
app.include_router(friend_router)
app.include_router(filter_router)
app.include_router(sorting_router)
app.include_router(devo_router)
app.include_router(session_rooms_router)
app.include_router(agent_router)
app.include_router(ask_ai_router)
app.include_router(notification_router)
app.include_router(subscription_router)
app.include_router(promo_router)
app.include_router(promo_admin_router)
app.include_router(rewards_admin_router)
app.include_router(rewards_router)
app.include_router(donation_router)
app.include_router(report_router)
app.include_router(block_router)
app.include_router(monitoring_router)
app.include_router(admin_users_router)
app.include_router(activity_monitoring_router)
app.include_router(activity_calendar_router)
app.include_router(profile_photo_router)
app.include_router(profile_router)
app.include_router(group_info_router)
app.include_router(group_announcements_router)
app.include_router(messages_delete_router)
app.include_router(message_reactions_router)
app.include_router(message_pins_router)
app.include_router(shared_objects_router)
app.include_router(threads_router)
app.include_router(invites_router)
app.include_router(email_verification_router)
app.include_router(capabilities_router)
app.include_router(explorer_router)
app.include_router(explorer_admin_router)
app.include_router(join_requests_router)
app.include_router(flags_admin_router)
app.include_router(home_message_router)
app.include_router(home_messages_admin_router)
app.include_router(affiliates_router)
app.include_router(payouts_router)
app.include_router(admin_payouts_router)

main_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
user_path = "data/users.json"

# ── Helpers ───────────────────────────────────────────────────────────────────

def load_users() -> dict:
    """Load all user records from Postgres (reconstructed to the legacy shape)."""
    return load_users_data()


def save_users(users: dict) -> None:
    """Upsert user base rows into Postgres."""
    save_users_data(users)


def find_by_email(users: dict, email: str) -> tuple[str, dict] | None:
    for uid, data in users.items():
        if data.get("email") == email:
            return uid, data
    return None


def persist_new_user(user: User) -> None:
    """Create a new user's base row in Postgres — the single account-creation pipeline.

    Every provider (password signup, Google, Apple) must go through here so
    the Postgres ``users`` table gets the row that all DBManager-based
    features (friends, groups, notes, messages) query.

    Insert only: an existing row is never overwritten. Any failure raises, so a
    caller can't go on to set up (or issue a session for) an account that was
    not created.

    Raises:
        HTTPException 409: If the id, username or email is already taken.
    """
    try:
        insert_user_row(user.user_id, user.model_dump(exclude={"user_id"}))
    except UniqueViolation as e:
        taken = {"users_username_key": "username already registered",
                 "users_email_key": "email already registered"}
        detail = taken.get(e.diag.constraint_name, "account already exists")
        raise HTTPException(status_code=409, detail=detail) from e
    _share_highlights_for_new_account(user.user_id)


def _share_highlights_for_new_account(user_id: str) -> None:
    """New accounts start with "Share my highlights" on. Best-effort: on failure
    no row is written, which reads as off (and the user is asked)."""
    db = DBManager()
    try:
        set_new_account_default(db.cur, user_id)
        db.conn.commit()
    except Exception as e:  # noqa: BLE001 - never fail a signup over this
        db.conn.rollback()
        logger.error("highlight sharing default not written: %s", type(e).__name__)
    finally:
        db.close()


def find_by_apple_sub(users: dict, sub: str) -> tuple[str, dict] | None:
    """Locate a user by the stable Apple subject identifier stored at signup.

    Apple only returns the user's email/name on the *first* authorization, so
    subsequent sign-ins must be matched on the token's ``sub`` claim rather than
    on email.
    """
    for uid, data in users.items():
        if data.get("apple_sub") == sub:
            return uid, data
    return None


def find_by_google_sub(users: dict, sub: str) -> tuple[str, dict] | None:
    """Locate a user by the stable Google subject identifier.

    Mirrors the Apple flow: match returning Google users on the token's ``sub``
    (which never changes) rather than email, which a user could change.
    """
    for uid, data in users.items():
        if data.get("google_sub") == sub:
            return uid, data
    return None


# Apple issues identity tokens signed with rotating RSA keys published at this
# JWKS endpoint. PyJWKClient caches the fetched keys between requests.
_APPLE_ISSUER   = "https://appleid.apple.com"
_APPLE_JWKS_URL = "https://appleid.apple.com/auth/keys"
_apple_jwk_client = PyJWKClient(_APPLE_JWKS_URL)


def issue_session(response: Response, user_id: str) -> None:
    """Create a server-side session for ``user_id`` and set its cookie.

    The cookie carries only an opaque random token (never the user_id itself)
    and is httponly so it can't be read or exfiltrated by injected JS.
    """
    db = SessionManager()
    try:
        token = db.create_session(user_id)
    finally:
        db.close()
    set_session_cookie(response, token)


def find_by_username(users: dict, username: str) -> tuple[str, dict] | None:
    """Search the user store for a record matching the given username.

    Args:
        users: Full user mapping as returned by ``load_users()``.
        username: The username string to search for (case-sensitive).

    Returns:
        A ``(user_id, user_data)`` tuple if a match is found, otherwise ``None``.
    """
    for uid, data in users.items():
        if data.get("username") == username:
            return uid, data
    return None


# ── Routes ────────────────────────────────────────────────────────────────────

@app.post("/signup", status_code=201)
@limiter.limit("5/minute")
async def signup(request: Request, info: SignUp, response: Response) -> dict:
    """Register a new user account.

    Hashes the provided plain-text password with bcrypt and writes the new
    user to the data store. Sets a 30-day ``user_id`` cookie on the response.

    Rate-limited to 5 attempts/minute per IP to slow down mass account
    creation and username-enumeration probing.

    Args:
        request: FastAPI request object (required by the rate limiter).
        info: Sign-up payload containing username, email, and plain_pass.
        response: FastAPI response object used to attach the session cookie.

    Returns:
        dict: The new user record (excludes hash_pass).

    Raises:
        HTTPException 409: If the username or email is already registered.
    """
    users = load_users()
    if find_by_username(users, info.username):
        raise HTTPException(status_code=409, detail="username already registered")
    user = User(
        username=info.username,
        email=info.email,
        hash_pass=bcrypt.hashpw(info.plain_pass.encode(), bcrypt.gensalt()).decode(),
        # Server-stamped, never client-supplied — SignUp.terms_accepted is
        # validated True-only by schemas/users.py, this just records when/what.
        terms_accepted_at=str(datetime.now(timezone.utc)),
        terms_version=CURRENT_TERMS_VERSION,
    )
    persist_new_user(user)
    sm = SubscriptionsManager()
    try:
        sm.create_free_plan(user.user_id)
    finally:
        sm.close()
    # Owner reward for a friend invite code (fail closed; never affects signup).
    credit_signup_reward(user.user_id, user.email, info.invite_code, get_client_ip(request))
    # Email-ownership verification mail (no-op while the feature is off). Never
    # blocks or fails signup/login: only email-linked privileges are gated.
    send_verification_email(user.user_id, user.email)
    issue_session(response, user.user_id)
    return user.model_dump(exclude={"hash_pass"})


@app.post("/login")
@limiter.limit("10/minute")
async def login(request: Request, info: Login, response: Response) -> dict:
    """Authenticate a user and issue a session cookie — or, if 2FA is enabled
    on the account, pause and email a login code instead.

    Verifies the plain-text password against the stored bcrypt hash. If the
    account has ``mfa_enabled``, no session is issued yet: a 6-digit code is
    emailed and the response signals the caller to collect it and call
    ``/auth/mfa/verify-login`` to finish. Otherwise sets a 30-day session
    cookie immediately, as before.

    Rate-limited to 10 attempts/minute per IP to slow down password
    brute-forcing and credential stuffing.

    Args:
        request: FastAPI request object (required by the rate limiter).
        info: Login payload containing username and plain_pass.
        response: FastAPI response object used to attach the session cookie.

    Returns:
        dict: Either the authenticated user's data (excludes hash_pass), or
            ``{"mfa_required": True, "user_id": ...}`` if a code was emailed.

    Raises:
        HTTPException 404: If no user with the given username exists.
        HTTPException 401: If the password does not match.
        HTTPException 403: If the account has been suspended for a Terms violation.
        HTTPException 503: If the account has 2FA enabled but the code email
            could not be sent.
    """
    users = load_users()
    result = find_by_username(users, info.username)
    if not result:
        raise HTTPException(status_code=404, detail="User not found")
    uid, data = result
    if not verify_password(info.plain_pass, data.get("hash_pass") or ""):
        raise HTTPException(status_code=401, detail="Incorrect password")
    if data.get("suspended_at"):
        raise HTTPException(status_code=403, detail="This account has been suspended for violating our Terms of Service.")

    if data.get("mfa_enabled"):
        mfa = MFAManager()
        try:
            code = mfa.create_code(uid)
        finally:
            mfa.close()
        subject, html_body, text_body = mfa_code_email(code)
        try:
            send_email(data["email"], subject, html_body, text_body)
        except EmailSendError:
            logger.error("Failed to send MFA login code to user %s", uid)
            raise HTTPException(
                status_code=503,
                detail="Unable to send verification code — please try again shortly",
            )
        return {"mfa_required": True, "user_id": uid}

    issue_session(response, uid)
    result_data = {"user_id": uid, **{k: v for k, v in data.items() if k != "hash_pass"}}
    if data.get("terms_version") != CURRENT_TERMS_VERSION:
        result_data["terms_reaccept_required"] = True
    return result_data


@app.post("/auth/mfa/verify-login")
@limiter.limit("10/minute")
async def mfa_verify_login(request: Request, info: MFAVerifyLogin, response: Response) -> dict:
    """Complete a login that was paused for 2FA.

    Verifies the emailed 6-digit code and, on success, issues the session
    cookie exactly as a normal password-only login would have.

    Raises:
        HTTPException 401: If the code is wrong, expired, or already used.
        HTTPException 404: If the user no longer exists.
    """
    mfa = MFAManager()
    try:
        ok = mfa.verify(info.user_id, info.code)
    finally:
        mfa.close()
    if not ok:
        raise HTTPException(status_code=401, detail="Invalid or expired code")

    users = load_users()
    data = users.get(info.user_id)
    if not data:
        raise HTTPException(status_code=404, detail="User not found")
    if data.get("suspended_at"):
        raise HTTPException(status_code=403, detail="This account has been suspended for violating our Terms of Service.")
    issue_session(response, info.user_id)
    result_data = {"user_id": info.user_id, **{k: v for k, v in data.items() if k != "hash_pass"}}
    if data.get("terms_version") != CURRENT_TERMS_VERSION:
        result_data["terms_reaccept_required"] = True
    return result_data


@app.post("/auth/mfa/enable")
async def mfa_enable(user_id: str = Depends(get_current_user)) -> dict:
    """Start turning on 2FA: email a confirmation code to the account's address.

    Does not enable 2FA yet — call ``/auth/mfa/confirm`` with the code to
    finish. Sending the code first (rather than flipping the flag directly)
    ensures the account's email address is actually reachable before it
    becomes required for every future login.

    Raises:
        HTTPException 503: If the confirmation code email could not be sent.
    """
    users = load_users()
    data = users.get(user_id)
    if not data:
        raise HTTPException(status_code=404, detail="User not found")
    mfa = MFAManager()
    try:
        code = mfa.create_code(user_id)
    finally:
        mfa.close()
    subject, html_body, text_body = mfa_setup_code_email(code)
    try:
        send_email(data["email"], subject, html_body, text_body)
    except EmailSendError:
        raise HTTPException(
            status_code=503,
            detail="Unable to send confirmation code — please try again shortly",
        )
    return {"sent": True}


@app.post("/auth/mfa/confirm")
@limiter.limit("10/minute")
async def mfa_confirm(request: Request, info: MFACode, user_id: str = Depends(get_current_user)) -> dict:
    """Finish turning on 2FA by verifying the code sent by ``/auth/mfa/enable``.

    Raises:
        HTTPException 400: If the code is wrong, expired, or already used.
    """
    mfa = MFAManager()
    try:
        if not mfa.verify(user_id, info.code):
            raise HTTPException(status_code=400, detail="Invalid or expired code")
        mfa.set_enabled(user_id, True)
    finally:
        mfa.close()
    return {"mfa_enabled": True}


@app.post("/auth/mfa/disable")
@limiter.limit("10/minute")
async def mfa_disable(request: Request, info: MFADisable, user_id: str = Depends(get_current_user)) -> dict:
    """Turn 2FA off. Requires re-entering the current password so a hijacked
    or unattended session can't silently remove the account's second factor.

    Raises:
        HTTPException 401: If the supplied password is wrong.
        HTTPException 403: If the account is an admin (2FA is mandatory).
        HTTPException 404: If the user no longer exists.
    """
    users = load_users()
    data = users.get(user_id)
    if not data:
        raise HTTPException(status_code=404, detail="User not found")
    # Admin accounts must keep 2FA on (enforced by require_admin). Checked
    # against the DB row before the password check. Fail closed if the lookup
    # can't confirm the account is a non-admin.
    db = DBManager()
    try:
        row = db.lookup("users", {"_id": user_id})
    finally:
        db.close()
    if not row or list(row.values())[0].get("is_admin") is not False:
        raise HTTPException(status_code=403, detail="Two-factor authentication cannot be disabled on admin accounts")
    if not verify_password(info.plain_pass, data.get("hash_pass") or ""):
        raise HTTPException(status_code=401, detail="Incorrect password")
    mfa = MFAManager()
    try:
        mfa.set_enabled(user_id, False)
    finally:
        mfa.close()
    return {"mfa_enabled": False}


@app.post("/auth/password-reset/request", status_code=202)
@limiter.limit("5/minute")
async def password_reset_request(request: Request, info: PasswordResetRequest) -> dict:
    """Request a password-reset email.

    Always returns the same generic response regardless of whether the email
    belongs to an account — the response and its timing must never reveal
    account existence. If a match is found, a single-use reset link (30-minute
    expiry) is emailed; on any send failure this is logged, not surfaced, for
    the same reason.
    """
    users = load_users()
    result = find_by_email(users, info.email)
    if result:
        uid, data = result
        pr = PasswordResetManager()
        try:
            # Caught locally rather than left to propagate to the app-wide
            # SaveFailedError handler: a 503 here would only ever happen on
            # the "account exists" branch, which is exactly the kind of
            # response-based signal this endpoint's constant-response
            # design (see the docstring) exists to prevent. Logged instead,
            # same as the EmailSendError case just below.
            token = pr.create_token(uid)
        except SaveFailedError:
            logger.error("Failed to persist password reset token for user %s", uid)
            token = None
        finally:
            pr.close()
        if token:
            # The frontend is a HashRouter SPA — the router only reads the
            # fragment, so the path/query must live after the '#' or this link
            # would load the app at "/" and silently drop ?token=... entirely.
            reset_link = f"https://fellowscript.com/#/reset-password?token={token}"
            subject, html_body, text_body = password_reset_email(reset_link)
            try:
                send_email(data["email"], subject, html_body, text_body)
            except EmailSendError:
                logger.error("Failed to send password reset email to user %s", uid)
    return {"detail": "If an account with that email exists, a password reset link has been sent."}


@app.post("/auth/password-reset/confirm")
@limiter.limit("10/minute")
async def password_reset_confirm(request: Request, info: PasswordResetConfirm) -> dict:
    """Complete a password reset with a token from the emailed link.

    On success, every existing session for the account is invalidated (the
    user must log in again everywhere) since a reset is often needed because
    of a suspected compromise.

    Raises:
        HTTPException 400: If the token is invalid, expired, or already used.
    """
    pr = PasswordResetManager()
    try:
        uid = pr.resolve(info.token)
        if not uid:
            raise HTTPException(status_code=400, detail="Invalid or expired reset link")
        pr.consume(info.token)
    finally:
        pr.close()

    new_hash = bcrypt.hashpw(info.new_password.encode(), bcrypt.gensalt()).decode()
    db = DBManager()
    try:
        # uid was just resolved from a still-valid, just-consumed reset
        # token above, so the row is known to exist -- a False return here
        # is a real write failure, not an expected no-op.
        if not db.update("users", {"hash_pass": new_hash}, {"_id": uid}):
            raise SaveFailedError()
    finally:
        db.close()

    sm = SessionManager()
    try:
        sm.delete_all_for_user(uid)
    finally:
        sm.close()
    return {"detail": "Password updated. Please log in with your new password."}


@app.post("/logout", status_code=204)
async def logout(request: Request, response: Response) -> None:
    """End the caller's session and clear the cookie."""
    token = request.cookies.get(SESSION_COOKIE)
    if token:
        db = SessionManager()
        try:
            db.delete_session(token)
        finally:
            db.close()
    response.delete_cookie(SESSION_COOKIE)


@app.get("/user/{user_id}")
async def get_user(user_id: str, current_user: str = Depends(get_current_user)) -> dict:
    """Retrieve a single user's public identity (security D2).

    Any authenticated caller may look up any user (used to display friends'
    and group members' usernames and photos). For someone else this is an
    explicit allow-list: ``user_id``, ``username`` and ``profile_photo_url``,
    plus the historical keys ``email`` (""), ``mfa_enabled`` (false),
    ``friend_requests`` ([]) and ``suspended_at`` (null) as blanks so callers
    built against the old full-record shape (iOS's FSUser requires ``email``)
    still decode. No other column is ever returned for another user, and bio
    is never returned here (use ``GET /profiles/{id}``). The account owner
    looking up themselves gets their full record plus ``bio``.

    Raises:
        HTTPException 404: If no user with the given ID exists.
    """
    is_self = current_user == user_id
    users = load_users() if is_self else None
    view = legacy_user_view(user_id, is_self, users.get(user_id) if users else None)
    if view is None:
        raise HTTPException(status_code=404, detail="User not found")
    return view


@app.put("/user/{user_id}")
async def update_user(user_id: str, info: UpdateUser, _: str = Depends(require_match("user_id"))) -> dict:
    """Update mutable fields on a user account. Only the account owner may call this.

    Only fields provided (non-None) in ``info`` are updated. Passwords are
    re-hashed with bcrypt before storage.

    Args:
        user_id: UUID of the user to update.
        info: Partial update payload; any combination of username, email,
            plain_pass, and timezone may be supplied.

    Returns:
        dict: The updated user record (excludes hash_pass).

    Raises:
        HTTPException 404: If no user with the given ID exists.
        HTTPException 500: If the write to Postgres fails — the row is left
            unchanged, and the caller must not be told it succeeded.
    """
    users = load_users()
    if user_id not in users:
        raise HTTPException(status_code=404, detail="User not found")
    email_changed = False
    if info.username:
        users[user_id]["username"] = info.username
    if info.email:
        if (info.email or "").strip().lower() != (users[user_id].get("email") or "").strip().lower():
            # Changing the address drops verified state and spends outstanding
            # links BEFORE the new email is saved, so a failure here leaves the
            # old email in place and a success can never leave a stale verified
            # flag on the new address (fail closed). Unconditional on the flag.
            evm = EmailVerificationManager()
            try:
                evm.reset(user_id)
            except Exception as e:
                logger.error("update_user: failed to reset email verification for %s: %s", user_id, type(e).__name__)
                raise HTTPException(status_code=500, detail="Failed to save profile changes") from e
            finally:
                evm.close()
            email_changed = True
        users[user_id]["email"] = info.email
    # Any explicit username/email update resolves the "Apple never resupplies
    # this" prompt — the user has now set real values themselves.
    if (info.username or info.email) and users[user_id].get("needs_profile_completion"):
        users[user_id]["needs_profile_completion"] = False
    if info.plain_pass:
        users[user_id]["hash_pass"] = bcrypt.hashpw(
            info.plain_pass.encode(), bcrypt.gensalt()
        ).decode()
    if info.timezone:
        users[user_id]["timezone"] = info.timezone
    # A single targeted-row write, not save_users_data()'s bulk re-upsert of
    # every loaded user — and one that raises on failure instead of logging
    # and swallowing it, so a persistence failure can never fall through to
    # the "success" response built below from the in-memory mutation above.
    try:
        save_user_row(user_id, users[user_id])
    except Exception as e:
        logger.error("update_user: failed to persist %s: %s", user_id, e)
        raise HTTPException(status_code=500, detail="Failed to save profile changes") from e
    if email_changed:
        send_verification_email(user_id, users[user_id]["email"])
    data = {k: v for k, v in users[user_id].items() if k != "hash_pass"}
    # Same raw-key-never-leaves-the-server treatment as GET /user/{user_id}
    # above -- this route can't itself change the photo (that's the
    # dedicated routes/profile_photo.py flow), but it echoes back the
    # user's current one alongside every other field it already returns.
    photo_key = data.pop("profile_photo_key", None)
    data["profile_photo_url"] = generate_download_url(photo_key)
    return {"user_id": user_id, **data}


@app.post("/user/{user_id}/accept-terms")
async def accept_terms(user_id: str, _: str = Depends(require_match("user_id"))) -> dict:
    """Record acceptance of the current Terms of Service version.

    Called when a logged-in user is shown the "Updated Terms" gate after
    ``login``/``mfa_verify_login`` returned ``terms_reaccept_required`` (their
    account predates a material Terms change, e.g. the zero-tolerance policy).
    """
    db = DBManager()
    try:
        # require_match already confirmed the caller is user_id -- an
        # authenticated caller's own account is expected to exist, so
        # False here is a real write failure, not an expected no-op.
        if not db.update(
            "users",
            {"terms_accepted_at": datetime.now(timezone.utc), "terms_version": CURRENT_TERMS_VERSION},
            {"_id": user_id},
        ):
            raise SaveFailedError()
    finally:
        db.close()
    return {"terms_version": CURRENT_TERMS_VERSION}


@app.delete("/user/{user_id}", status_code=204)
async def delete_user(user_id: str, _: str = Depends(require_match("user_id"))) -> None:
    """Permanently remove a user account and all owned data. Only the owner may call this.

    Notes owned by the user are deleted. Messages and devotions the user created
    have their author field nulled so group content survives. All other related
    rows (highlights, bookmarks, friends, agents, subscriptions) cascade
    automatically via FK constraints. The separate nightly-backup
    database (no FK relationship to the primary DB) is purged explicitly.

    Args:
        user_id: UUID of the user to delete.

    Raises:
        HTTPException 404: If no user with the given ID exists.
    """
    db = DBManager()
    try:
        db.cur.execute("SELECT profile_photo_key FROM users WHERE _id = %s", (user_id,))
        row = db.cur.fetchone()
        if not row:
            raise HTTPException(status_code=404, detail="User not found")
        photo_key = row[0]
        # R3-5 / lifecycle: take the account out of every group's member list
        # (groups.users is a TEXT[] with no FK, so a deleted id would otherwise
        # stay behind and break later sends) BEFORE the user row goes. A
        # last-member group is deleted by the same function. Keys the hooks
        # report are enqueued to the S3 outbox in this same transaction; a hook
        # that raises aborts the whole deletion (the connection closes
        # un-committed). Nothing here flushes or talks to S3.
        from backend.interactions import lifecycle
        lifecycle.enqueue_s3_deletes(db.cur, lifecycle.run("user_delete", db.cur, user_id))
        # Tables whose FK to users has no ON DELETE rule must be handled manually.
        db.cur.execute("DELETE FROM notes    WHERE user_id   = %s", (user_id,))
        db.cur.execute("UPDATE messages   SET from_user   = NULL WHERE from_user   = %s", (user_id,))
        db.cur.execute("UPDATE devotions  SET creator_id  = NULL WHERE creator_id  = %s", (user_id,))
        db.cur.execute("DELETE FROM users WHERE _id = %s", (user_id,))
        db.conn.commit()
    finally:
        db.close()

    # task 20260905-profile-photo: a deleted account's S3 photo object (if
    # any) must not survive the account it belonged to -- best-effort,
    # logged not raised (see attachments.delete_object), same fail-soft
    # posture as the backup-DB purge below: a cleanup hiccup here must never
    # make account deletion itself appear to fail once the primary-DB row
    # is already gone.
    delete_object(photo_key)

    # The nightly-backup database is a separate, FK-less mirror (see
    # backend/backup/manager.py) — deleting the primary row above does not
    # touch it, so it must be purged explicitly to honor the Privacy Policy's
    # promise that account deletion removes data from all of our systems.
    backup_db = DBManager(dbname=BACKUP_DB_NAME)
    try:
        backup_db.cur.execute(
            "DELETE FROM note_verses WHERE note_id IN "
            "(SELECT _id FROM notes WHERE user_id = %s)", (user_id,)
        )
        backup_db.cur.execute("DELETE FROM notes      WHERE user_id = %s", (user_id,))
        backup_db.cur.execute("DELETE FROM highlights  WHERE user_id = %s", (user_id,))
        backup_db.cur.execute("DELETE FROM bookmarks   WHERE user_id = %s", (user_id,))
        backup_db.cur.execute("DELETE FROM users       WHERE _id = %s", (user_id,))
        backup_db.conn.commit()
    except Exception as e:
        logger.error("Failed to purge backup DB for deleted user %s: %s", user_id, e)
        backup_db.conn.rollback()
    finally:
        backup_db.close()


def _oauth_email_link_blocked(uid: str) -> bool:
    """Flag-on gate for the OAuth email-fallback link (task 20261007-auth-hardening).

    True when linking a provider identity to the existing account ``uid`` by
    email alone must be refused: the feature is on and that account's email is
    not verified (anyone may have pre-registered the address with their own
    password). Any lookup error propagates to a 500 (fail closed, no session).
    Flag off: always False, behavior unchanged.
    """
    if not email_verification_enabled():
        return False
    return not is_email_verified(uid)


def _oauth_conflict() -> HTTPException:
    cfg = get_email_verification_config()
    return HTTPException(status_code=cfg.oauth_conflict_status, detail=cfg.oauth_conflict_message)


@app.post("/auth/google")
async def google_auth(request: Request, info: GoogleAuth, response: Response) -> dict:
    async with httpx.AsyncClient() as client:
        r = await client.get(
            "https://oauth2.googleapis.com/tokeninfo",
            params={"id_token": info.credential},
            timeout=10.0,
        )
    if r.status_code != 200:
        raise HTTPException(status_code=401, detail="Invalid Google token")

    token_data = r.json()
    # Accept tokens from BOTH the web client (website) and the iOS client (app).
    # Google client IDs are public identifiers, so a default is safe; override
    # via env if the iOS client ever changes.
    valid_auds = {
        os.getenv("CLIENT_ID", ""),
        os.getenv("GOOGLE_IOS_CLIENT_ID",
                  "667477247503-1hgf50kh24a3gi121u1eps5cptjjufds.apps.googleusercontent.com"),
    }
    valid_auds.discard("")
    if token_data.get("aud") not in valid_auds:
        raise HTTPException(status_code=401, detail="Token audience mismatch")

    email = token_data.get("email", "")
    if not email:
        raise HTTPException(status_code=401, detail="No email in Google token")

    sub = token_data.get("sub", "")
    given_name = token_data.get("given_name") or token_data.get("name") or email.split("@")[0]

    users = load_users()

    # Match on the stable Google identifier first, then fall back to email so an
    # existing password/Apple account with the same address is linked, not duped.
    result = find_by_google_sub(users, sub) if sub else None
    # Provider-asserted email ownership counts as verified only on this
    # provider's own identity (sub match, or a brand-new account) -- never when
    # an existing password account is merely linked by email, since whoever set
    # that account's password may not own the address.
    google_email_ok = str(token_data.get("email_verified", "")).lower() == "true"
    matched_by_sub = result is not None
    if not result and email:
        result = find_by_email(users, email)
        # Never link by email to an account whose email is unverified: the
        # address may have been pre-registered by an attacker. No session issued.
        if result and _oauth_email_link_blocked(result[0]):
            logger.info("OAuth %s link refused: existing account email unverified (user %s)", "google", result[0])
            raise _oauth_conflict()

    if result:
        uid, data = result
        provider_verified = (google_email_ok and matched_by_sub and not data.get("hash_pass")
                             and (data.get("email") or "").lower() == email.lower())
        if data.get("suspended_at"):
            raise HTTPException(status_code=403, detail="This account has been suspended for violating our Terms of Service.")
        # Backfill google_sub on accounts first created via another provider.
        if sub and data.get("google_sub") != sub:
            users[uid]["google_sub"] = sub
            save_users(users)
            data = users[uid]
    else:
        uid = str(uuid.uuid4())
        base = given_name.replace(" ", "_").lower()[:16]
        username = base
        existing = {d.get("username") for d in users.values()}
        counter = 1
        while username in existing:
            username = f"{base}{counter}"
            counter += 1
        # Guideline 4.8: never block account creation on terms_accepted here.
        # Google only supplies name/email on this exact call — a rejected
        # signup means a retry gets a blank name (Apple's Sign in with Apple
        # is stricter still: it supplies the name/email exactly once, ever,
        # per Apple ID + app, so losing this attempt loses it permanently).
        # Create the account regardless, and let terms_reaccept_required
        # (below) prompt for consent immediately after, instead of discarding
        # the name/email that was just supplied.
        if info.terms_accepted:
            user = User(
                user_id=uid, username=username, email=email, hash_pass="",
                terms_accepted_at=str(datetime.now(timezone.utc)), terms_version=CURRENT_TERMS_VERSION,
            )
        else:
            user = User(user_id=uid, username=username, email=email, hash_pass="")
        persist_new_user(user)
        sm = SubscriptionsManager()
        try:
            sm.create_free_plan(uid)
        finally:
            sm.close()
        credit_signup_reward(uid, email, info.invite_code, get_client_ip(request))
        # google_sub isn't a User schema field; record it so returning Google
        # sign-ins match on the stable identifier.
        if sub:
            users = load_users()
            users[uid]["google_sub"] = sub
            save_user_row(uid, users[uid])
            data = users[uid]
        else:
            data = user.model_dump(exclude={"user_id"})
        provider_verified = google_email_ok

    if provider_verified:
        record_provider_verified(uid, email)
    issue_session(response, uid)
    result_data = {"user_id": uid, **{k: v for k, v in data.items() if k != "hash_pass"}}
    if data.get("terms_version") != CURRENT_TERMS_VERSION:
        result_data["terms_reaccept_required"] = True
    return result_data


@app.post("/auth/apple")
async def apple_auth(request: Request, info: AppleAuth, response: Response) -> dict:
    """Authenticate a Sign in with Apple identity token.

    Verifies the token's RSA signature against Apple's published JWKS, plus its
    issuer and audience, then finds or creates a user keyed on the stable ``sub``
    claim. ``full_name`` / ``email`` are only supplied by the client on the very
    first authorization, so they are used only when creating a new account.
    """
    audience = os.getenv("APPLE_CLIENT_ID", "com.fellowscript.app")

    # Verify signature + standard claims against Apple's public keys.
    try:
        signing_key = _apple_jwk_client.get_signing_key_from_jwt(info.identity_token)
        claims = jwt.decode(
            info.identity_token,
            signing_key.key,
            algorithms=["RS256"],
            audience=audience,
            issuer=_APPLE_ISSUER,
        )
    except Exception as e:
        logger.warning("Apple token verification failed: %s", e)
        raise HTTPException(status_code=401, detail="Invalid Apple token")

    sub = claims.get("sub")
    if not sub:
        raise HTTPException(status_code=401, detail="No subject in Apple token")

    users = load_users()

    # Match on the stable Apple identifier first, then fall back to email so an
    # existing password/Google account with the same address is linked, not duped.
    result = find_by_apple_sub(users, sub)
    # Only an email in Apple's SIGNED token may link to an existing account. The
    # request body's email is client-controlled (and a web authorization can
    # leave the claim out by dropping the email scope), so it is only kept for a
    # new account, and only when no account already has that address.
    email = claims.get("email") or ""
    if not result and not email and info.email and not find_by_email(users, info.email):
        email = info.email
    # Verified only when Apple's SIGNED token asserts it for a real (non-relay)
    # address that is the account's email; a client-supplied info.email, a
    # private-relay address, or an email-link to an existing password account
    # never counts (see the Google branch for why).
    apple_email_ok = (
        bool(claims.get("email"))
        and str(claims.get("email_verified", "")).lower() == "true"
        and str(claims.get("is_private_email", "")).lower() != "true"
    )
    matched_by_sub = result is not None
    if not result and email:
        result = find_by_email(users, email)
        # Never link by email to an account whose email is unverified: the
        # address may have been pre-registered by an attacker. No session issued.
        if result and _oauth_email_link_blocked(result[0]):
            logger.info("OAuth %s link refused: existing account email unverified (user %s)", "apple", result[0])
            raise _oauth_conflict()

    if result:
        uid, data = result
        provider_verified = (apple_email_ok and matched_by_sub and not data.get("hash_pass")
                             and (data.get("email") or "").lower() == email.lower())
        if data.get("suspended_at"):
            raise HTTPException(status_code=403, detail="This account has been suspended for violating our Terms of Service.")
        # Backfill apple_sub on accounts first created via another provider.
        if data.get("apple_sub") != sub:
            users[uid]["apple_sub"] = sub
            save_users(users)
            data = users[uid]
    else:
        uid = str(uuid.uuid4())
        base = (info.full_name or (email.split("@")[0] if email else "") or "apple_user")
        base = base.replace(" ", "_").lower()[:16] or "apple_user"
        username = base
        existing = {d.get("username") for d in users.values()}
        counter = 1
        while username in existing:
            username = f"{base}{counter}"
            counter += 1
        # Guideline 4.8: never block account creation on terms_accepted here.
        # Apple supplies full_name/email exactly once, ever, per Apple ID +
        # app — rejecting this call means that name is gone permanently, with
        # no way to recover it short of asking the user to type it manually
        # (exactly the complaint this fixes). Create the account regardless,
        # and let terms_reaccept_required (below) prompt for consent
        # immediately after, instead of discarding what Apple just supplied.
        #
        # If Apple didn't supply a real name and/or email on this (first-ever)
        # authorization, there is no way to ever ask Apple for it again — flag
        # the account so the client prompts the user to set them manually.
        needs_profile_completion = not (info.full_name and email)
        if info.terms_accepted:
            user = User(
                user_id=uid, username=username, email=email, hash_pass="",
                terms_accepted_at=str(datetime.now(timezone.utc)), terms_version=CURRENT_TERMS_VERSION,
                needs_profile_completion=needs_profile_completion,
            )
        else:
            user = User(
                user_id=uid, username=username, email=email, hash_pass="",
                needs_profile_completion=needs_profile_completion,
            )
        persist_new_user(user)
        # apple_sub isn't a User schema field, so it's recorded in a separate
        # step — done immediately after the row is created (before anything
        # else that could fail) so a retried sign-in with the same Apple ID
        # (e.g. the client times out and the user taps "Sign in with Apple"
        # again before profile completion) always matches this same account
        # via find_by_apple_sub instead of creating an orphaned duplicate.
        users = load_users()
        users[uid]["apple_sub"] = sub
        save_user_row(uid, users[uid])
        sm = SubscriptionsManager()
        try:
            sm.create_free_plan(uid)
        finally:
            sm.close()
        credit_signup_reward(uid, email, info.invite_code, get_client_ip(request))
        data = users[uid]
        provider_verified = apple_email_ok

    if provider_verified:
        record_provider_verified(uid, email)
    issue_session(response, uid)
    result_data = {"user_id": uid, **{k: v for k, v in data.items() if k != "hash_pass"}}
    if data.get("terms_version") != CURRENT_TERMS_VERSION:
        result_data["terms_reaccept_required"] = True
    return result_data


if __name__ == "__main__":
    uvicorn.run("main:app", host="0.0.0.0", port=8000, reload=True, log_level="info")
