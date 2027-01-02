"""Verification of a StoreKit 2 ``AppTransaction`` JWS as proof of a TestFlight
install. The certificate chain, date and signature checks are
``apple_service.decode_jws``, shared with the payment routes; this module adds
the AppTransaction claim checks (Sandbox receipt, bundle, allowed build, date).

The JWS is never stored or logged. It proves the app and build, not the caller:
a copied JWS verifies on any session.
"""
from __future__ import annotations

import time

from backend.interactions import testflight
from backend.subscription import apple_service

LEAF_MARKER_OID = apple_service.LEAF_MARKER_OID
INTERMEDIATE_MARKER_OID = apple_service.INTERMEDIATE_MARKER_OID
MAX_CLOCK_SKEW_SECONDS = 5 * 60


class ProofRefused(ValueError):
    """``reason`` is a fixed word, safe to log."""

    def __init__(self, reason: str):
        super().__init__(reason)
        self.reason = reason


def verified_build(jws: str) -> str:
    """The app's build number if ``jws`` proves a TestFlight (or App Review)
    install of an allowed build of this app. Raises ProofRefused otherwise."""
    try:
        claims = apple_service.decode_jws(jws)  # certificate chain and JWS signature
        receipt_type = claims.get("receiptType")
        bundle_id = claims.get("bundleId")
        build = claims.get("applicationVersion")
        created = claims.get("receiptCreationDate")
    except apple_service.ChainError as e:
        raise ProofRefused(e.reason) from None
    except Exception:  # noqa: BLE001 - anything unparsable is unverified
        raise ProofRefused("unverifiable") from None
    if receipt_type != "Sandbox":
        raise ProofRefused("environment")
    if not apple_service.is_own_bundle(bundle_id):
        raise ProofRefused("bundle")
    if not isinstance(build, str) or build not in testflight.allowed_builds():
        raise ProofRefused("build")
    if isinstance(created, bool) or not isinstance(created, (int, float)) \
            or not 0 < created / 1000 <= time.time() + MAX_CLOCK_SKEW_SECONDS:
        raise ProofRefused("date")
    return build
