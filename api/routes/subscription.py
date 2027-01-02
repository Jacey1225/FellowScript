from fastapi import APIRouter, HTTPException, Request, Depends
from pydantic import BaseModel, Field
from datetime import datetime, timezone
import time
import logging
from backend.subscription.subscriptions import SubscriptionsManager
from backend.subscription.limits import LimitsManager
from backend.subscription import stripe_service
from backend.subscription import apple_service
from backend.auth.dependencies import get_current_user, require_match, require_admin
from schemas.subscription import (
    SubscriptionCreate, SubscriptionUpdate, seat_change_price, is_legacy_plan, price_for, SEAT_PRICING)
from backend.interactions.invites import audit as invite_audit
from backend.rate_limiting import get_client_ip, limiter
from backend.subscription.promo import PromoManager, promo_config, promo_enabled
from backend.subscription.owner_rewards import (
    RewardManager, credit_purchase_reward, reconcile_apple_offer, rewards_enabled,
)
from backend.subscription.apple_offer_codes import offer_codes_enabled, reconcile_offer_code

subscription_router = APIRouter(prefix="/subscriptions")
logger = logging.getLogger(__name__)
# Dedicated admin-audit logger, matching routes/monitoring.py's `_audit`
# pattern exactly, so every admin action across the app lands in one
# greppable/filterable log stream independent of general app logs.
audit_logger = logging.getLogger("admin_audit")


def _audit(action: str, admin_id: str, subscription_id: str | None = None) -> None:
    """One structured admin-audit-trail line per admin action on this
    surface. `admin_id` always comes from `require_admin`'s DB-verified
    return value, never a client-supplied field."""
    audit_logger.info(
        "admin_action action=%s admin_id=%s subscription_id=%s", action, admin_id, subscription_id
    )


class CheckoutRequest(BaseModel):
    user_id: str
    member_count: int = 1
    # Optional creator/friend code (task 20260930-creator-friend-codes). Ignored
    # entirely while PROMO_CODES_ENABLED is off.
    promo_code: str | None = Field(default=None, max_length=64)


class AppleSyncRequest(BaseModel):
    user_id: str
    jws: str          # StoreKit 2 signed transaction (jwsRepresentation)


def _promo_rate() -> str:
    # Evaluated per request; only matters while the flag is on (see exempt_when).
    # The placeholder is unreachable-in-effect: with the flag off (or config
    # never validated, e.g. bare test apps) the limit is exempt.
    try:
        return promo_config().validate_rate_limit
    except Exception:
        return "100000/minute"


def _promo_limit_exempt() -> bool:
    # While PROMO_CODES_ENABLED is on, checkout creation shares the per-IP
    # promo rate limit (brute-force guard for codes tried at checkout, since
    # the code travels in the body and a decorator can't see it). Flag off =>
    # checkout is untouched.
    return not promo_enabled()


def _ts(epoch):
    """Stripe unix epoch (seconds) → tz-aware datetime (or None)."""
    return datetime.fromtimestamp(epoch, tz=timezone.utc) if epoch else None


def _ms(epoch_ms):
    """Apple unix epoch (milliseconds) → tz-aware datetime (or None)."""
    return datetime.fromtimestamp(epoch_ms / 1000, tz=timezone.utc) if epoch_ms else None


# ── Plans: CRUD ────────────────────────────────────────────────────────────────

@subscription_router.post("/", status_code=201)
async def create_subscription(sub: SubscriptionCreate, current_user: str = Depends(get_current_user)) -> dict:
    """Disabled: plans are created only by a paid Stripe checkout (webhook) or an
    Apple sync. With the 8-seat cap removed, an unpaid self-serve create path
    would hand out arbitrarily large plans for free, so it fails closed.

    Raises:
        HTTPException 403: always (wrong caller) or 410 for the caller's own request.
    """
    if sub.user_id != current_user:
        raise HTTPException(status_code=403, detail="Forbidden")
    raise HTTPException(status_code=410, detail="Plans are started from the website checkout.")


# ── Stripe billing (web) ────────────────────────────────────────────────────────
# These literal routes are declared before the "/{subscription_id}" wildcard.

@subscription_router.get("/quote")
async def seat_quote(seats: int, current_user: str = Depends(get_current_user)) -> dict:
    """Read-only price quote (advisory; checkout and seat changes re-price server-side).

    Shape: ``{seats, unit_cents, discount_percent, discount_start_seats, total_cents,
    currency, min_seats, max_seats, legacy, blocked, blocked_reason}``.
    - New/free/member callers: total = ``price_for(seats)`` (the formula).
    - A host with an existing Stripe plan on the legacy schedule: total from
      ``seat_change_price`` (what the PUT would charge); ``legacy`` is true and
      unit/discount describe the formula, not the legacy total.
    - A caller with an active Apple-billed plan: ``blocked`` true,
      ``blocked_reason`` "apple_subscription_active", ``total_cents`` null.
    Out-of-range or non-integer seats: 422 (fail closed).
    """
    cfg = SEAT_PRICING
    if not (cfg["min_members"] <= seats <= cfg["max_members"]):
        raise HTTPException(status_code=422, detail=f"seats must be between {cfg['min_members']} and {cfg['max_members']}")
    body = {"seats": seats, "unit_cents": cfg["base_per_seat_cents"],
            "discount_percent": cfg["group_discount_percent"],
            "discount_start_seats": cfg["discount_start_seats"], "total_cents": None,
            "currency": "usd", "min_seats": cfg["min_members"], "max_seats": cfg["max_members"],
            "legacy": False, "blocked": False, "blocked_reason": None}
    db = SubscriptionsManager()
    try:
        plan = db.get_user_subscription(current_user)
    finally:
        db.close()
    try:
        if plan and plan.get("provider") == "apple":
            body["blocked"], body["blocked_reason"] = True, "apple_subscription_active"
        elif plan and plan.get("user_id") == current_user and plan.get("provider") == "stripe" \
                and is_legacy_plan(plan.get("max_members"), plan.get("price_cents")):
            body["legacy"] = True
            body["total_cents"] = seat_change_price(plan.get("max_members"), plan.get("price_cents"), seats)
        else:
            body["total_cents"] = price_for(seats)
    except ValueError as e:
        raise HTTPException(status_code=422, detail=str(e))
    return body


@subscription_router.post("/checkout")
@limiter.limit(_promo_rate, exempt_when=_promo_limit_exempt)
async def create_checkout(request: Request, req: CheckoutRequest, current_user: str = Depends(get_current_user)) -> dict:
    """Create a Stripe Checkout Session for a subscription.

    Returns ``{"url": str}`` — the browser redirects there to enter payment on
    Stripe's hosted page. The subscription row is created by the webhook once
    checkout completes.

    With PROMO_CODES_ENABLED on and ``promo_code`` supplied, the code is
    re-validated server-side (never trusting an earlier validate call) and the
    shared first-month coupon is applied. Any failure returns the same uniform
    400 ``invalid_promo_code`` and creates no session (fail closed).
    """
    if req.user_id != current_user:
        raise HTTPException(status_code=403, detail="Forbidden")
    if not stripe_service.is_configured():
        raise HTTPException(status_code=503, detail="Payments are not configured.")
    db = SubscriptionsManager()
    try:
        email = db.get_user_email(req.user_id)
        # Double-billing guard: a user whose plan is billed by Apple must not
        # also start a Stripe plan (upsert_from_stripe would repoint the row
        # while Apple kept charging). They manage that plan in Apple Settings;
        # once it ends they can check out here. Fail closed if unreadable.
        existing = db.get_user_subscription(req.user_id)
    finally:
        db.close()
    if existing and existing.get("provider") == "apple":
        raise HTTPException(status_code=409, detail={
            "code": "apple_subscription_active",
            "message": "Your membership is billed through Apple. Manage or cancel it in Apple "
                       "Settings, then you can start a plan on the website."})
    if existing and existing.get("provider") == "stripe" and existing.get("status") in ("active", "trialing", "past_due"):
        raise HTTPException(status_code=409, detail={
            "code": "plan_already_active",
            "message": "You already have a plan. Change its seats from your account page."})
    promo = None
    if promo_enabled() and req.promo_code and req.promo_code.strip():
        pm = PromoManager()
        try:
            row = pm.evaluate(req.user_id, req.promo_code, req.member_count, email)
        finally:
            pm.close()
        if not row:
            raise HTTPException(status_code=400, detail={"code": "invalid_promo_code",
                                                         "message": "This code isn't valid."})
        promo = {"code_id": row["id"], "percent_off": promo_config().discount_percent}
    try:
        url = stripe_service.create_checkout_session(req.user_id, email, req.member_count, promo)
        return {"url": url}
    except ValueError as e:
        raise HTTPException(status_code=400, detail=str(e))
    except Exception as e:
        logger.error("Stripe checkout error: %s", e)
        raise HTTPException(status_code=502, detail="Could not start checkout.")


def _log_promo_redemption(session: dict, user_id: str, member_count: int) -> tuple[str, str] | None:
    """Log one promo redemption for a completed checkout session, if it carried one.

    Only logs when the session was actually paid with a discount applied, is an
    individual plan, and the buyer had no prior paid history (local records;
    the Stripe-side check already ran at checkout creation). Idempotent on the
    Checkout Session id. Raises on DB errors so the webhook 500s and retries.

    Returns ``(code_id, buyer_id)`` when the session has a counted (not
    over-cap) redemption on record, whether logged just now or by an earlier
    delivery of the same event, so the caller can (re)attempt the owner reward;
    otherwise None. The replay case matters: if a previous delivery logged the
    redemption but crediting then failed, the retry must credit again. The
    reward's own UNIQUE key (``purchase:<session id>``) makes that re-attempt a
    no-op once the reward exists.
    """
    code_id = (session.get("metadata") or {}).get("promo_code_id")
    if not code_id:
        return None
    session_id = session.get("id") or ""
    discount = (session.get("total_details") or {}).get("amount_discount") or 0
    if not session_id or session.get("payment_status") != "paid" or discount <= 0 or member_count != 1:
        logger.warning("promo redemption skipped: session %s not a paid, discounted individual checkout", session_id)
        return None
    pm = PromoManager()
    try:
        existing = pm.get_redemption(session_id)
        if existing is None:
            code = pm.get_code_by_id(code_id)
            if not code:
                logger.warning("promo redemption skipped: unknown code id %s (session %s)", code_id, session_id)
                return None
            if code["kind"] == "friend" and code["referrer_user_id"] == str(user_id):
                logger.warning("promo redemption skipped: self-referral (session %s)", session_id)
                return None
            if pm.has_local_paid_history(user_id):
                logger.warning("promo redemption skipped: buyer not a new subscriber (session %s)", session_id)
                return None
            result = pm.log_redemption(
                code_id=code_id, user_id=user_id, plan="individual", platform="web",
                store_transaction_id=session.get("invoice") or session_id,
                idempotency_key=session_id, amount_discount_cents=int(discount),
            )
            if result == "over_cap":
                logger.warning("promo redemption over max_redemptions cap, logged for review (session %s)", session_id)
                return None
            logger.info("promo redemption %s (session %s code_id %s)", result, session_id, code_id)
            if result == "logged":
                return code_id, str(user_id)
            # 'duplicate': a concurrent delivery logged it between our check and
            # insert; fall through to read the stored row.
            existing = pm.get_redemption(session_id)
        if existing is None or existing["over_cap"] or not existing["code_id"]:
            return None
        return existing["code_id"], existing["user_id"]
    finally:
        pm.close()


def _apply_next_stripe_reward(stripe_sub_id: str | None, status: str | None) -> None:
    """After a Stripe subscription update (e.g. a renewal consumed the previous
    once-off discount), queue the owner's next earned reward. Best-effort: a
    failure is logged and the reward stays earned for the next attempt, so it
    never fails the webhook."""
    if not stripe_sub_id or status != "active" or not rewards_enabled():
        return
    rm = RewardManager()
    try:
        owner = rm.owner_for_stripe_sub(stripe_sub_id)
        if owner:
            rm.apply_stripe_reward(owner)
    except Exception as e:
        rm.conn.rollback()
        logger.error("owner reward re-apply failed: %s", type(e).__name__)
    finally:
        rm.close()


@subscription_router.post("/stripe/webhook")
async def stripe_webhook(request: Request) -> dict:
    """Stripe → server events. Signature-verified; the source of truth for status.

    Handles trial start, renewals, payment failures, and cancellations, keeping
    the subscriptions table in sync with Stripe.
    """
    payload = await request.body()
    sig     = request.headers.get("stripe-signature", "")
    try:
        event = stripe_service.construct_event(payload, sig)
    except Exception as e:
        logger.warning("Rejected Stripe webhook: %s", e)
        raise HTTPException(status_code=400, detail="Invalid webhook signature")

    etype = event["type"]
    obj   = event["data"]["object"]
    db = SubscriptionsManager()
    try:
        if etype == "checkout.session.completed":
            user_id      = obj.get("client_reference_id") or (obj.get("metadata") or {}).get("user_id")
            member_count = int((obj.get("metadata") or {}).get("member_count", 1))
            customer     = obj.get("customer") or ""
            sub_id       = obj.get("subscription") or ""
            if user_id and sub_id:
                # Promo redemption is logged BEFORE the plan upsert: the upsert
                # marks the user as having held a paid plan, which would make a
                # retried delivery look "ineligible". Both steps are idempotent,
                # and any failure 500s so Stripe retries.
                credit = _log_promo_redemption(obj, user_id, member_count)
                sub  = stripe_service.retrieve_subscription(sub_id)
                card = stripe_service.card_from_subscription(sub)
                db.upsert_from_stripe(
                    user_id=user_id, member_count=member_count, customer_id=customer,
                    stripe_sub_id=sub_id, status=sub.get("status") or "active",
                    trial_end=_ts(sub.get("trial_end")),
                    current_period_end=_ts(sub.get("current_period_end")),
                    card=card,
                )
                logger.info("Stripe checkout completed → plan for user %s", user_id)
                # Owner reward for a creator-code purchase, AFTER the buyer's plan
                # is safely recorded so a crediting failure can never block the
                # buyer's activation. Runs on every delivery that has a counted
                # redemption (a replay re-attempts crediting if the first try
                # failed; the reward's idempotency key makes it a no-op once it
                # exists). Transient/infra errors propagate -> 500 -> Stripe
                # retries; ineligible/permanent outcomes return normally
                # (fail closed, nothing granted).
                if credit:
                    credit_purchase_reward(credit[0], credit[1], obj.get("id") or "")

        elif etype == "customer.subscription.updated":
            db.update_status_from_stripe(
                obj.get("id"), obj.get("status") or "active",
                current_period_end=_ts(obj.get("current_period_end")),
                trial_end=_ts(obj.get("trial_end")),
            )
            _apply_next_stripe_reward(obj.get("id"), obj.get("status"))

        elif etype == "customer.subscription.deleted":
            db.cancel_by_stripe_sub(obj.get("id"))

        elif etype == "invoice.payment_failed":
            if obj.get("subscription"):
                db.update_status_from_stripe(obj.get("subscription"), "past_due")
    except Exception as e:
        # Do NOT swallow this into a 200 — every handler above is idempotent
        # (upsert/update-by-id), so surfacing a 500 here is safe and lets
        # Stripe's automatic webhook retry actually re-deliver the event.
        # Silently acking a failed event (the previous behavior) meant a
        # transient DB error permanently dropped that status change with no
        # record of it beyond a log line — the exact silent-swallow-into-
        # false-success pattern this audit is hunting for, just on the
        # webhook ingestion path instead of a user-facing request.
        logger.error("Error handling %s: %s", etype, e)
        raise HTTPException(status_code=500, detail="Webhook processing failed")
    finally:
        db.close()
    return {"received": True}


# ── Apple StoreKit billing (iOS) ────────────────────────────────────────────────

@subscription_router.post("/apple/sync")
async def apple_sync(req: AppleSyncRequest, current_user: str = Depends(get_current_user)) -> dict:
    """Record/refresh an Apple subscription from a StoreKit 2 signed transaction.

    The iOS app sends the JWS after StoreKit has verified it on-device (on
    purchase, restore, or launch). We decode it, map the product to a plan, and
    upsert the row. If the transaction has expired/been refunded, the plan is
    removed. Returns the resulting plan (or ``{"status": ...}``).
    """
    if req.user_id != current_user:
        raise HTTPException(status_code=403, detail="Forbidden")
    try:
        payload = apple_service.decode_jws(req.jws)
    except Exception:
        raise HTTPException(status_code=400, detail="Invalid transaction")
    if not apple_service.is_own_bundle(payload.get("bundleId")):
        logger.warning("Rejected Apple sync for user %s: transaction is not for this app", req.user_id)
        raise HTTPException(status_code=400, detail="Invalid transaction")

    # StoreKit reports EVERY active entitlement on the device (Transaction.
    # currentEntitlements) on each launch, including fabricated ones from
    # Xcode's local .storekit testing config. Those must never become a real
    # paid plan — reject any transaction whose environment isn't accepted
    # BEFORE it can touch the subscriptions table.
    environment = payload.get("environment")
    if not apple_service.is_accepted_environment(environment):
        logger.warning(
            "Rejected Apple sync for user %s: untrusted environment %r (txn %r, product %r)",
            req.user_id, environment,
            payload.get("originalTransactionId") or payload.get("transactionId"),
            payload.get("productId"),
        )
        raise HTTPException(status_code=400, detail="Non-production transaction ignored")

    member_count = apple_service.member_count_for(payload.get("productId", ""))
    if not member_count:
        raise HTTPException(status_code=400, detail="Unknown product")

    otxn       = str(payload.get("originalTransactionId") or payload.get("transactionId") or "")
    expires_ms = payload.get("expiresDate")
    is_trial   = payload.get("offerType") == 1 or payload.get("offerDiscountType") == "FREE_TRIAL"
    active     = expires_ms is None or expires_ms > (time.time() * 1000)
    cpe        = _ms(expires_ms)

    db = SubscriptionsManager()
    try:
        if not active:
            db.cancel_by_apple_txn(otxn)
            return {"status": "expired"}
        status = "trialing" if is_trial else "active"
        result = db.upsert_from_apple(req.user_id, member_count, otxn, status, cpe, cpe if is_trial else None)
        if result is None:
            raise HTTPException(
                status_code=409,
                detail="This Apple subscription is already linked to a different account.",
            )
        # Owner reward: a verified transaction carrying our promotional offer
        # claims the reserved reward. The app re-syncs on launch, so a failure
        # here is logged and retried by the next sync.
        try:
            reconcile_apple_offer(req.user_id, payload)
            # Friend-invite offer code (offerType 3): credits the owner reward.
            reconcile_offer_code(req.user_id, payload)
        except Exception as e:
            logger.error("apple reward reconcile failed: %s", type(e).__name__)
        return db.get_user_subscription(req.user_id) or {"status": status}
    finally:
        db.close()


@subscription_router.post("/apple/notifications")
async def apple_notifications(request: Request) -> dict:
    """App Store Server Notifications V2 → keep status in sync (renew/expire/refund).

    Register this URL in App Store Connect. The signed payload is decoded and the
    matching plan updated by original transaction id.

    Payloads without ``data`` (summary and similar shapes) are acknowledged and
    change nothing. A ``data`` for another app, or a signed transaction inside
    it that fails verification, is a logged 400 rather than an acknowledgement,
    so a genuine event is redelivered instead of silently dropped.
    """
    try:
        body   = await request.json()
        note   = apple_service.decode_jws(body.get("signedPayload", ""))
    except Exception:
        raise HTTPException(status_code=400, detail="Invalid notification")

    ntype = note.get("notificationType")
    data  = note.get("data")
    if not data:
        return {"received": True}
    if not isinstance(data, dict) or not apple_service.is_own_bundle(data.get("bundleId")):
        logger.warning("Rejected Apple notification %r: not for this app", ntype)
        raise HTTPException(status_code=400, detail="Invalid notification")
    txn = {}
    if data.get("signedTransactionInfo"):
        try:
            txn = apple_service.decode_jws(data["signedTransactionInfo"])
        except Exception:
            logger.warning("Rejected Apple notification %r: transaction failed verification", ntype)
            raise HTTPException(status_code=400, detail="Invalid notification")
        if not apple_service.is_own_bundle(txn.get("bundleId")):
            logger.warning("Rejected Apple notification %r: transaction is not for this app", ntype)
            raise HTTPException(status_code=400, detail="Invalid notification")
    otxn = str(txn.get("originalTransactionId") or "")
    if not otxn:
        return {"received": True}

    db = SubscriptionsManager()
    try:
        if ntype in ("DID_RENEW", "SUBSCRIBED", "DID_CHANGE_RENEWAL_STATUS", "OFFER_REDEEMED"):
            db.update_status_by_apple_txn(otxn, "active", _ms(txn.get("expiresDate")))
            if (rewards_enabled() or offer_codes_enabled()) and txn.get("offerIdentifier"):
                # Raises on DB errors -> 500 below so Apple retries.
                rm = RewardManager()
                try:
                    owner = rm.user_for_apple_txn(otxn)
                finally:
                    rm.close()
                reconcile_apple_offer(owner, txn)
                reconcile_offer_code(owner, txn)
        elif ntype in ("EXPIRED", "REFUND", "REVOKE", "GRACE_PERIOD_EXPIRED"):
            db.cancel_by_apple_txn(otxn)
    except Exception as e:
        # Same reasoning as the Stripe webhook above: update_status_by_apple_txn
        # / cancel_by_apple_txn are both idempotent lookups-by-transaction-id, so
        # surfacing a 500 is safe and lets App Store Server Notifications' retry
        # schedule re-deliver instead of the event being permanently dropped on a
        # transient DB error while the client-visible response still says "received".
        logger.error("Apple notification %s error: %s", ntype, e)
        raise HTTPException(status_code=500, detail="Notification processing failed")
    finally:
        db.close()
    return {"received": True}


# ── Admin: free individual membership comp grant ────────────────────────────────
# Literal route, declared (like every route in this section) before the
# "/{subscription_id}" wildcard so it matches first.

@subscription_router.post("/admin/grant-individual", status_code=201)
async def grant_admin_individual_membership(admin_id: str = Depends(require_admin)) -> dict:
    """Grant the calling admin a free, active, individual-tier membership.

    Admin-only self-service comp grant — no Stripe/Apple billing involved.
    The target is always the DB-verified admin resolved by ``require_admin``;
    there is no request body, so there is no client-supplied field that
    could redirect the grant to a different account (guards the IDOR-shaped
    escalation named in security step 1 of this workflow). See
    ``SubscriptionsManager.grant_admin_comp`` for the idempotency and
    billing-collision-safety details (distinct ``plan_type``/``provider``
    values, ``current_period_end`` left NULL so it's never swept by the
    ``EXPIRY_GRACE_DAYS`` lapse logic).

    Returns:
        dict: the resulting subscription (same shape as ``GET /{subscription_id}``).
    """
    db = SubscriptionsManager()
    try:
        sub_id = db.grant_admin_comp(admin_id)
        _audit("grant_individual_membership", admin_id, sub_id)
        result = db.get_subscription(sub_id)
        if result is None:
            raise HTTPException(status_code=500, detail="Grant succeeded but could not be read back")
        return result
    finally:
        db.close()


# NOTE: static-prefix routes ("/user/...") are declared before the "/{subscription_id}"
# wildcard so their literal segment matches first.

@subscription_router.get("/user/{user_id}")
async def get_user_subscription(user_id: str, _: str = Depends(require_match("user_id"))) -> dict:
    """Return the plan the given user currently belongs to.

    Raises:
        HTTPException 404: If the user is not on any plan.
    """
    db = SubscriptionsManager()
    try:
        result = db.get_user_subscription(user_id)
        if result is None:
            raise HTTPException(status_code=404, detail="No active subscription")
        return result
    finally:
        db.close()


@subscription_router.get("/user/{user_id}/requests")
async def get_user_requests(user_id: str, _: str = Depends(require_match("user_id"))) -> list[dict]:
    """List the group plans this user has an outstanding join request for."""
    db = SubscriptionsManager()
    try:
        return db.get_user_requests(user_id)
    finally:
        db.close()


@subscription_router.get("/user/{user_id}/usage")
async def get_usage(user_id: str, _: str = Depends(require_match("user_id"))) -> dict:
    """Free-tier usage snapshot for the gated resources.

    Returns the user's subscription state plus, for each resource (notes, agent
    events), how much has been used against the free cap.
    Subscribed users are reported as ``unlimited``. Drives the client's usage
    meters and upgrade prompts.

    Returns:
        dict: ``{"subscribed", "plan_type", "window_days", "resources": {...},
        "paid_only", "note_chars", "ask_ai"}`` (``ask_ai``: the Ask AI free
        allowance, see ``backend.interactions.ask_ai_usage.usage_view``).
    """
    db = LimitsManager()
    try:
        return db.usage_summary(user_id)
    finally:
        db.close()


def _require_host(db: SubscriptionsManager, subscription_id: str, current_user: str) -> dict:
    """Load the plan and 403 unless ``current_user`` is its host. 404 if missing."""
    result = db.get_subscription(subscription_id)
    if result is None:
        raise HTTPException(status_code=404, detail="Subscription not found")
    if result.get("user_id") != current_user:
        raise HTTPException(status_code=403, detail="Only the plan host may do this")
    return result


@subscription_router.get("/{subscription_id}")
async def get_subscription(subscription_id: str, current_user: str = Depends(get_current_user)) -> dict:
    """Fetch a single plan by id. Caller must be the host or a member.

    Raises:
        HTTPException 404: If the plan does not exist.
        HTTPException 403: If the caller is neither the host nor a member.
    """
    db = SubscriptionsManager()
    try:
        result = db.get_subscription(subscription_id)
        if result is None:
            raise HTTPException(status_code=404, detail="Subscription not found")
        if result.get("user_id") != current_user and not any(
            m["user_id"] == current_user for m in db.get_members(subscription_id)
        ):
            raise HTTPException(status_code=403, detail="Forbidden")
        return result
    finally:
        db.close()


@subscription_router.put("/{subscription_id}")
async def update_subscription(subscription_id: str, upd: SubscriptionUpdate, current_user: str = Depends(get_current_user)) -> dict:
    """Update a plan (payment method, status, or plan_type — which re-derives price).
    Host only.

    Raises:
        HTTPException 404: If the plan does not exist.
        HTTPException 403: If the caller is not the plan's host.
    """
    db = SubscriptionsManager()
    try:
        plan = _require_host(db, subscription_id, current_user)
        if upd.member_count is not None and upd.member_count != plan.get("max_members"):
            # Seat count and price must follow billing, never a bare client write.
            try:
                new_price = seat_change_price(plan.get("max_members"), plan.get("price_cents"), upd.member_count)  # legacy plans keep the legacy schedule; validates, fail closed
            except ValueError as e:
                raise HTTPException(status_code=400, detail=str(e))
            if plan.get("provider") != "stripe" or plan.get("status") not in ("active", "trialing"):
                raise HTTPException(status_code=409, detail="Seats on this plan can't be changed here.")
            stripe_sub = db.get_stripe_sub_id(subscription_id)
            if not stripe_sub or not stripe_service.is_configured():
                raise HTTPException(status_code=409, detail="Seats on this plan can't be changed here.")
            try:
                stripe_service.update_subscription_seats(
                    stripe_sub, upd.member_count, new_price, plan.get("price_cents"))
            except ValueError as e:
                raise HTTPException(status_code=400, detail=str(e))
            except Exception as e:
                logger.error("Stripe seat update error: %s", e)
                raise HTTPException(status_code=502, detail="Could not update seats.")
        if not db.update_subscription(subscription_id, upd):
            raise HTTPException(status_code=404, detail="Subscription not found")
        return {"ok": True}
    finally:
        db.close()


@subscription_router.delete("/{subscription_id}", status_code=204)
async def delete_subscription(subscription_id: str, current_user: str = Depends(get_current_user)) -> None:
    """Cancel a plan and detach all of its members. Host only.

    If the plan is backed by a Stripe subscription, it is canceled in Stripe
    first so billing stops. The local row is only removed once that
    cancellation is confirmed — otherwise a Stripe-side failure would delete
    FellowScript's own record while the subscription kept running and
    billing the host, with no way to find it again.

    Raises:
        HTTPException 502: If Stripe cancellation could not be confirmed.
    """
    db = SubscriptionsManager()
    try:
        _require_host(db, subscription_id, current_user)
        stripe_sub = db.get_stripe_sub_id(subscription_id)
        if stripe_sub and not stripe_service.cancel_subscription(stripe_sub):
            raise HTTPException(
                status_code=502,
                detail="Could not confirm cancellation with Stripe. Please try again.",
            )
        db.delete_subscription(subscription_id)
    finally:
        db.close()


# ── Members ────────────────────────────────────────────────────────────────────

@subscription_router.get("/{subscription_id}/members")
async def get_members(subscription_id: str, current_user: str = Depends(get_current_user)) -> list[dict]:
    """List every user enrolled in the plan (host included). Host or member only."""
    db = SubscriptionsManager()
    try:
        members = db.get_members(subscription_id)
        if not any(m["user_id"] == current_user for m in members):
            raise HTTPException(status_code=403, detail="Forbidden")
        return members
    finally:
        db.close()


@subscription_router.delete("/{subscription_id}/members/{user_id}", status_code=204)
async def remove_member(subscription_id: str, user_id: str, current_user: str = Depends(get_current_user)) -> None:
    """Remove a member from a group plan (host removes, or member leaves themselves).

    Raises:
        HTTPException 400: If the plan is missing or the target is the host.
        HTTPException 403: If the caller is neither the host nor the target member.
    """
    db = SubscriptionsManager()
    try:
        if current_user != user_id:
            _require_host(db, subscription_id, current_user)
        result = db.remove_member(subscription_id, user_id)
        if result and "error" in result:
            raise HTTPException(status_code=400, detail=result["error"])
    finally:
        db.close()


# ── Group join requests ────────────────────────────────────────────────────────

@subscription_router.post("/{subscription_id}/requests", status_code=201)
async def create_request(subscription_id: str, from_user_id: str, _: str = Depends(require_match("from_user_id"))) -> dict:
    """Request to join a host's group plan.

    Args:
        subscription_id: The group plan to join.
        from_user_id: UUID of the requesting user (query parameter).

    Raises:
        HTTPException 400: If the plan is missing, not a group, full, or the
            user is already the host/a member.
    """
    db = SubscriptionsManager()
    try:
        result = db.create_request(subscription_id, from_user_id)
        if result and "error" in result:
            raise HTTPException(status_code=400, detail=result["error"])
        return {"ok": True}
    finally:
        db.close()


@subscription_router.get("/{subscription_id}/requests")
async def get_requests(subscription_id: str, current_user: str = Depends(get_current_user)) -> list[dict]:
    """List pending join requests for a plan (for the host to review). Host only."""
    db = SubscriptionsManager()
    try:
        _require_host(db, subscription_id, current_user)
        return db.get_requests(subscription_id)
    finally:
        db.close()


@subscription_router.post("/{subscription_id}/requests/{from_user_id}/accept")
async def accept_request(request: Request, subscription_id: str, from_user_id: str, current_user: str = Depends(get_current_user)) -> dict:
    """Host accepts a pending request, enrolling the user in the plan. Host only.

    Raises:
        HTTPException 400: If the plan is missing, no such request exists, or
            the plan is full.
        HTTPException 403: If the caller is not the plan's host.
    """
    db = SubscriptionsManager()
    try:
        _require_host(db, subscription_id, current_user)
        result = db.accept_request(subscription_id, from_user_id)
        if result and "error" in result:
            invite_audit("subscription_request_accept_fail", subscription=subscription_id,
                         owner=current_user, requester=from_user_id, reason=result["error"],
                         ip=get_client_ip(request))
            raise HTTPException(status_code=400, detail=result["error"])
        invite_audit("subscription_request_accept", subscription=subscription_id,
                     owner=current_user, requester=from_user_id, ip=get_client_ip(request))
        return {"ok": True}
    finally:
        db.close()


@subscription_router.delete("/{subscription_id}/requests/{from_user_id}", status_code=204)
async def decline_request(request: Request, subscription_id: str, from_user_id: str, current_user: str = Depends(get_current_user)) -> None:
    """Decline (host) or cancel (requester) a pending join request."""
    db = SubscriptionsManager()
    try:
        if current_user != from_user_id:
            _require_host(db, subscription_id, current_user)
        db.delete_request(subscription_id, from_user_id)
        invite_audit(
            "subscription_request_cancel" if current_user == from_user_id else "subscription_request_decline",
            subscription=subscription_id, user=current_user, requester=from_user_id,
            ip=get_client_ip(request))
    finally:
        db.close()
