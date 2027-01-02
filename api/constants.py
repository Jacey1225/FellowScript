"""Shared constants with no imports (safe to import from anywhere)."""

# Default IANA timezone for new users and for NULL/empty users.timezone fallbacks.
DEFAULT_TIMEZONE = "America/Los_Angeles"

# Browser origins allowed by CORS and by cookie-authenticated live-note sockets.
ALLOWED_WEB_ORIGINS = (
    "https://fellowscript.com",
    "https://www.fellowscript.com",
    "http://localhost:5173",
)
