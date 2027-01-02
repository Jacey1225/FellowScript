"""Verification of a StoreKit 2 ``AppTransaction`` JWS as proof of a TestFlight
install. Requirements follow Apple's app-store-server-library
(``verify_and_decode_app_transaction``): a three-certificate chain to Apple Root
CA - G3 whose leaf and intermediate carry Apple's App Store marker extensions.

``apple_service.decode_jws`` alone is not enough here: it accepts any chain to
the Apple root, and other Apple-issued certificates have private keys that
developers hold.

The JWS is never stored or logged. It proves the app and build, not the caller:
a copied JWS verifies on any session.
"""
from __future__ import annotations

import base64
import json
import os
import time

from cryptography import x509
from cryptography.hazmat.primitives import hashes

from backend.interactions import testflight
from backend.subscription import apple_service

LEAF_MARKER_OID = x509.ObjectIdentifier("1.2.840.113635.100.6.11.1")
INTERMEDIATE_MARKER_OID = x509.ObjectIdentifier("1.2.840.113635.100.6.2.1")
MAX_CLOCK_SKEW_SECONDS = 5 * 60


class ProofRefused(ValueError):
    """``reason`` is a fixed word, safe to log."""

    def __init__(self, reason: str):
        super().__init__(reason)
        self.reason = reason


def _check_chain(jws: str) -> None:
    header = json.loads(apple_service._b64url_decode(jws.split(".")[0]))
    x5c = header.get("x5c")
    if header.get("alg") != "ES256" or not isinstance(x5c, list) or len(x5c) != 3:
        raise ProofRefused("chain")
    leaf, intermediate, root = (x509.load_der_x509_certificate(base64.b64decode(c, validate=True)) for c in x5c)
    if root.fingerprint(hashes.SHA256()) != apple_service._APPLE_ROOT_CA_G3.fingerprint(hashes.SHA256()):
        raise ProofRefused("root")
    leaf.extensions.get_extension_for_oid(LEAF_MARKER_OID)
    intermediate.extensions.get_extension_for_oid(INTERMEDIATE_MARKER_OID)
    if not intermediate.extensions.get_extension_for_class(x509.BasicConstraints).value.ca:
        raise ProofRefused("intermediate")


def verified_build(jws: str) -> str:
    """The app's build number if ``jws`` proves a TestFlight (or App Review)
    install of an allowed build of this app. Raises ProofRefused otherwise."""
    try:
        _check_chain(jws)
        claims = apple_service.decode_jws(jws)  # dates, signatures up the chain, JWS signature
        receipt_type = claims.get("receiptType")
        bundle_id = claims.get("bundleId")
        build = claims.get("applicationVersion")
        created = claims.get("receiptCreationDate")
    except ProofRefused:
        raise
    except Exception:  # noqa: BLE001 - anything unparsable is unverified
        raise ProofRefused("unverifiable") from None
    if receipt_type != "Sandbox":
        raise ProofRefused("environment")
    expected = os.getenv("APPLE_BUNDLE_ID", "")
    if not expected or bundle_id != expected:
        raise ProofRefused("bundle")
    if not isinstance(build, str) or build not in testflight.allowed_builds():
        raise ProofRefused("build")
    if isinstance(created, bool) or not isinstance(created, (int, float)) \
            or not 0 < created / 1000 <= time.time() + MAX_CLOCK_SKEW_SECONDS:
        raise ProofRefused("date")
    return build
