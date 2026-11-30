"""Presigned-S3 attachment upload/download for human-to-human messaging.

The server never receives or stores raw attachment bytes for general
uploads (image/video/file): the client requests a presigned S3 POST policy
here, uploads directly to S3 with it, and only the resulting object key is
ever persisted in the message record. GIF attachments never reach this
module at all -- only the GIF provider's own id/url is stored (see
``backend/interactions/gif_search.py``), per the existing no-hosting design
decision.

Configuration split (Configuration Philosophy Q2/Q9):
    - Deployment-specific values (where the bucket lives) come from the
      environment, validated eagerly at startup by ``validate_attachment_config``
      (called from main.py's lifespan, mirroring ``push.py``'s
      ``validate_apns_config`` precedent -- a misconfigured deployment
      should refuse to start rather than fail every upload silently):
          S3_BUCKET_NAME
          S3_REGION
    - Application-behavior tunables (per-kind size/MIME limits, presigned
      URL TTLs) are foreseeable, proactively-configurable constants, not
      secrets or per-deploy values -- this project has no separate
      config-file module yet, so (matching the existing precedent of
      ``FriendsManager.CHECK_IN_POOL_SIZE`` / ``schemas/subscription.py``'s
      ``FREE_LIMITS``) they live as plain module-level constants below,
      not environment variables.

Threat-model decisions this module implements (security gate step 1,
task 20260904-messaging-attachments):
    - A presigned **POST** (policy document), not a bare presigned PUT --
      only a POST policy's conditions can cryptographically bind
      content-length-range and an exact content-type; a PUT's signature
      only covers the URL, so a client could swap the body's size/type
      after the URL was issued.
    - Object keys are entirely server-derived
      (``attachments/{user_id}/{uuid4()}{ext}``) -- the authenticated
      session's user_id, a fresh random UUID, and an extension mapped from
      the *validated* content-type. No client-supplied filename or
      extension ever reaches the key, closing path traversal and
      extension-spoofing entirely rather than sanitizing client input.
    - Fail closed: an attachment_kind/content_type pairing that isn't on
      the allowlist below is rejected outright (raises ``ValueError``,
      mapped to a 400 by the route) -- never falls back to a generic/"file"
      bucket for an unrecognized type.
    - Rendering uses a fresh, short-lived presigned GET issued at read time
      (``generate_download_url``) rather than a permanently public object
      URL or a stored presigned URL -- only the object key is ever
      persisted, so a leaked/stored key alone can't grant durable access.
"""

import logging
import os
import uuid

import boto3
from botocore.config import Config
from botocore.exceptions import BotoCoreError, ClientError

logger = logging.getLogger(__name__)

# ── Deployment-specific config (env vars) ───────────────────────────────────
S3_BUCKET_NAME = os.getenv("S3_BUCKET_NAME", "")
S3_REGION = os.getenv("S3_REGION", "")

# ── Application-behavior tunables (see module docstring for why these are
# plain constants rather than env vars) ─────────────────────────────────────

# How long an issued presigned upload POST policy remains usable.
UPLOAD_URL_TTL_SECONDS = 300

# How long a freshly-issued presigned GET (used to render an attachment)
# remains usable. Short enough to bound the blast radius of a URL that leaks
# out of the client (e.g. via a copy/paste or a proxy log) without being so
# short that a slow network makes an image/video/file fail to load.
DOWNLOAD_URL_TTL_SECONDS = 3600

ATTACHMENT_KEY_PREFIX = "attachments"

# The attachment kinds that own an upload of ours, so may carry an object key.
# Every other kind (none, gif, shared verse/note) must have none: a key under
# them is never stored on send, never presigned and never queued for deletion.
KEYED_KINDS = ("image", "video", "file", "voice")

# Per-kind allowlists + size caps. GIF is deliberately absent: GIF bytes
# never touch our storage or these limits at all -- only the provider's
# URL/ID is stored (backend/interactions/gif_search.py).
#
# `application/zip` is deliberately excluded from the "file" allowlist --
# generic archive containers are a common malware-delivery vector and add
# no rendering value (a file still just shows a name + download link either
# way). Documented here, not silently hardcoded, so it can be revisited.
PER_KIND_LIMITS: dict[str, dict] = {
    "image": {
        "max_size_mb": 15,
        "allowed_mime": {"image/jpeg", "image/png", "image/webp", "image/heic"},
    },
    "video": {
        "max_size_mb": 250,
        "allowed_mime": {"video/mp4", "video/quicktime"},
    },
    "file": {
        "max_size_mb": 50,
        "allowed_mime": {
            "application/pdf",
            "text/plain",
            "application/msword",
            "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
            "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        },
    },
    # Voice messages (backend/interactions/voice_messages.py): AAC in MP4 only,
    # so one stored format plays on every client.
    "voice": {
        "max_size_mb": 10,
        "allowed_mime": {"audio/mp4"},
    },
}

# Server-derived extension for each allowed MIME type -- never the client's
# supplied filename/extension (see module docstring: path-traversal /
# extension-spoofing defense).
_MIME_EXTENSIONS: dict[str, str] = {
    "image/jpeg": ".jpg",
    "image/png": ".png",
    "image/webp": ".webp",
    "image/heic": ".heic",
    "video/mp4": ".mp4",
    "video/quicktime": ".mov",
    "audio/mp4": ".m4a",
    "application/pdf": ".pdf",
    "text/plain": ".txt",
    "application/msword": ".doc",
    "application/vnd.openxmlformats-officedocument.wordprocessingml.document": ".docx",
    "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet": ".xlsx",
}

_s3_client = None

# Bug 20260917-desktop-gif-image-render-bug: passing only `region_name` to
# `boto3.client("s3", ...)` is NOT enough to make botocore actually address
# the bucket at its region-specific endpoint when presigning. Confirmed live
# against this project's production container (same S3_BUCKET_NAME/S3_REGION
# it runs with): with no `Config` at all, `generate_presigned_url`/
# `generate_presigned_post` both resolved to the legacy global host
# (`<bucket>.s3.amazonaws.com`, SigV2-style `AWSAccessKeyId`/`Signature`
# query params) even though `client.meta.endpoint_url` correctly reported
# the regional endpoint -- botocore's S3 addressing-style auto-detection and
# its presign code path are evaluated separately, and for this SDK version
# the auto-detected default did not pick the regional virtual-hosted form on
# its own. Since this bucket does not live in us-east-1 (S3's default
# "US Standard" region), every URL generated that way pointed at a host that
# AWS answers with a 307 redirect to the real regional endpoint
# (`<bucket>.s3-<region>.amazonaws.com`) -- and a browser `fetch()` in CORS
# mode refuses to follow that redirect unless the redirect target's response
# already carries an `Access-Control-Allow-Origin` covering the calling
# origin, which produced exactly the "Cross-origin redirection ... denied by
# Cross-Origin Resource Sharing policy" / "TypeError: Load failed" errors
# reported from the desktop app's attachment-upload `fetch()` call.
# `addressing_style: "virtual"` forces the regional virtual-hosted host
# (`<bucket>.s3.<region>.amazonaws.com`) up front, so the redirect (and the
# CORS-on-redirect failure mode) never happens in the first place; pinning
# `signature_version` to SigV4 is the AWS-recommended modern signer (some
# regions enabled after March 2019 reject SigV2 outright) and was verified
# alongside the addressing fix rather than assumed compatible.
def _client():
    global _s3_client
    if _s3_client is None:
        _s3_client = boto3.client(
            "s3",
            region_name=S3_REGION or None,
            config=Config(s3={"addressing_style": "virtual"}, signature_version="s3v4"),
        )
    return _s3_client


class AttachmentConfigError(RuntimeError):
    """Attachment uploads/downloads are unconfigured.

    Deliberately never swallowed -- mirrors ``push.py``'s
    ``APNsConfigError`` precedent: a missing S3_BUCKET_NAME/S3_REGION must
    surface loudly at startup (``validate_attachment_config`` is called
    from main.py's lifespan) rather than degrade every upload/render
    silently. Callers on a live request path (the upload-url and message
    read/send routes) catch this specifically and turn it into a clear
    503, never a generic 500.
    """


def _missing_config_vars() -> list[str]:
    return [
        name for name, value in (
            ("S3_BUCKET_NAME", S3_BUCKET_NAME),
            ("S3_REGION", S3_REGION),
        )
        if not value
    ]


def validate_attachment_config() -> None:
    """Eagerly validate the S3 attachment env vars are set.

    Raises ``AttachmentConfigError`` naming exactly which variable(s) are
    missing -- there is no implicit default for where attachments are
    stored. Does not itself verify bucket/IAM access (that would require a
    live call on every boot); it only guarantees the config needed to
    construct requests is present.
    """
    missing = _missing_config_vars()
    if missing:
        raise AttachmentConfigError(
            "Attachment uploads are not configured: missing required "
            f"environment variable(s) {', '.join(missing)}. Set them "
            "explicitly -- there is no implicit default for where "
            "attachments are stored."
        )


def generate_upload_policy(
    user_id: str,
    attachment_kind: str,
    content_type: str,
    key_prefix: str = ATTACHMENT_KEY_PREFIX,
) -> dict:
    """Issue a presigned S3 POST policy for one attachment upload.

    Fails closed: an ``attachment_kind``/``content_type`` combination that
    isn't confidently on the allowlist raises ``ValueError`` (mapped to a
    400 by the route) rather than falling back to a generic bucket.

    Args:
        user_id: The *authenticated* caller's own user_id (never
            client-supplied path data) -- becomes part of the object key.
        attachment_kind: One of ``PER_KIND_LIMITS``' keys ("image", "video",
            "file", "voice"). "gif" is never valid here -- GIFs never upload to our S3.
        content_type: The MIME type the client intends to upload; validated
            against the per-kind allowlist and cryptographically pinned into
            the returned policy's conditions (a client can't swap the
            Content-Type between requesting this URL and using it).
        key_prefix: Object-key namespace this upload lives under. Defaults
            to ``ATTACHMENT_KEY_PREFIX`` ("attachments") for message
            attachments; a sibling caller with its own namespace (e.g.
            ``backend/interactions/profile_photo.py``'s "profile-photos")
            passes its own prefix so its objects can never be confused with
            (or accidentally swept alongside) a message attachment despite
            sharing one bucket.

    Returns:
        dict: ``{"url", "fields", "object_key", "expires_in"}`` -- ``url``
            and ``fields`` are passed straight through to the client's
            multipart POST to S3; ``object_key`` is what the client must
            reference (as the ``attachment_key`` of the message it sends,
            or the caller's own equivalent) once the upload succeeds.

    Raises:
        ValueError: If ``attachment_kind``/``content_type`` isn't a
            recognized, allowed combination.
        AttachmentConfigError: If S3 isn't configured (see
            ``validate_attachment_config``).
    """
    validate_attachment_config()
    limits = PER_KIND_LIMITS.get(attachment_kind)
    if limits is None or content_type not in limits["allowed_mime"]:
        raise ValueError(
            f"Unsupported attachment_kind/content_type combination: "
            f"{attachment_kind!r}/{content_type!r}"
        )
    ext = _MIME_EXTENSIONS.get(content_type, "")
    object_key = f"{key_prefix}/{user_id}/{uuid.uuid4()}{ext}"
    max_bytes = limits["max_size_mb"] * 1024 * 1024

    response = _client().generate_presigned_post(
        Bucket=S3_BUCKET_NAME,
        Key=object_key,
        Fields={"Content-Type": content_type},
        Conditions=[
            {"Content-Type": content_type},
            ["content-length-range", 1, max_bytes],
        ],
        ExpiresIn=UPLOAD_URL_TTL_SECONDS,
    )
    return {
        "url": response["url"],
        "fields": response["fields"],
        "object_key": object_key,
        "expires_in": UPLOAD_URL_TTL_SECONDS,
    }


def generate_download_url(object_key: str | None, expires_in: int = DOWNLOAD_URL_TTL_SECONDS) -> str | None:
    """Issue a fresh, short-lived presigned GET for rendering one attachment.

    Returns ``None`` (rather than raising) for a blank key, or if S3 isn't
    configured, or if presigning itself fails -- a rendering hiccup should
    degrade to "attachment temporarily unavailable" on the client, not break
    the surrounding message thread/history load.
    """
    if not object_key:
        return None
    try:
        validate_attachment_config()
        return _client().generate_presigned_url(
            "get_object",
            Params={"Bucket": S3_BUCKET_NAME, "Key": object_key},
            ExpiresIn=expires_in,
        )
    except (AttachmentConfigError, ClientError) as e:
        logger.error("Could not presign GET for attachment %s: %s", object_key, e)
        return None


def delete_object(object_key: str | None) -> None:
    """Best-effort delete of one S3 object (any key namespace/prefix).

    Never raises -- a failed cleanup (missing config, transient S3 error) is
    logged, not surfaced, so a caller replacing/removing a stored object
    (e.g. ``routes/profile_photo.py`` replacing or clearing a profile photo,
    or account deletion sweeping a departing user's photo) never fails the
    user-facing action just because the *old* object couldn't be swept --
    same fail-soft posture as ``generate_download_url`` above, for the same
    reason. No-op for a blank key.
    """
    if not object_key:
        return
    try:
        validate_attachment_config()
        _client().delete_object(Bucket=S3_BUCKET_NAME, Key=object_key)
    except (AttachmentConfigError, ClientError) as e:
        logger.error("Could not delete S3 object %s: %s", object_key, e)


# S3 error codes that mean "this principal may not delete this object".
_DENIED_CODES = frozenset({"AccessDenied", "403", "Forbidden", "AllAccessDisabled"})


def delete_object_status(object_key: str) -> str:
    """Delete one S3 object and report the outcome for the outbox sweeper.

    Returns ``"ok"`` (deleted, or already absent: S3 answers success for a
    missing key), ``"denied"`` (AccessDenied-class error: an IAM gap, not a
    transient fault) or ``"error"`` (anything else). Never raises and, unlike
    ``delete_object``, never logs: the caller aggregates counts per run.
    ``delete_object`` itself is unchanged and is not used by the outbox.
    """
    if not object_key:
        return "ok"
    try:
        validate_attachment_config()
        _client().delete_object(Bucket=S3_BUCKET_NAME, Key=object_key)
        return "ok"
    except ClientError as e:
        code = str((e.response or {}).get("Error", {}).get("Code", ""))
        return "denied" if code in _DENIED_CODES else "error"
    except (AttachmentConfigError, BotoCoreError):
        return "error"
