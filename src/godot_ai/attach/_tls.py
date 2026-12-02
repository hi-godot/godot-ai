"""The TLS context shared by the attach bridge's loopback HTTP clients."""

from __future__ import annotations

import ssl

# Every attach HTTP client targets the fixed plain-HTTP loopback backend. They
# share this one context: a context per short-lived client (heartbeat, probe,
# proxied operation) holds native memory that the cycle collector reclaims far
# too late. It loads no CA roots, so it fails closed if TLS were ever attempted.
LOOPBACK_TLS = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
