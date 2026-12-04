"""Mutual proof for ``/godot-ai/status`` that never discloses the capability.

A status probe is the first request a bridge or editor sends to a port, so it
runs before the listener is known to be a godot-ai backend. Sending the HTTP
bearer there hands the credential to whoever holds the port (#1339). Instead:

- the client sends a fresh random challenge and an HMAC over it, keyed by the
  capability from the private record;
- the backend answers only a valid request proof, and returns an HMAC over the
  same challenge and the exact response body.

A listener that does not hold the capability learns one request proof. It
cannot answer it, and replaying it to the real backend returns that backend's
status document, nothing more: the proof is accepted on this route only.
"""

from __future__ import annotations

import hashlib
import hmac
import re
import secrets

STATUS_PATH = "/godot-ai/status"
AUTH_SCHEME = "GodotAI-Status-Proof"
CHALLENGE_HEADER = "x-godot-ai-status-challenge"
RESPONSE_PROOF_HEADER = "x-godot-ai-status-proof"
## Sent with every 401. A backend that refuses a proof without this header
## predates the proof and cannot be verified without disclosing the bearer.
SUPPORT_HEADER = "x-godot-ai-status-proof-version"
PROOF_VERSION = "1"

_REQUEST_DOMAIN = b"godot-ai-status-request-v1\n"
_RESPONSE_DOMAIN = b"godot-ai-status-response-v1\n"
_CHALLENGE = re.compile(r"[0-9a-f]{32}\Z")
_PROOF = re.compile(r"[0-9a-f]{64}\Z")


def new_challenge() -> str:
    return secrets.token_hex(16)


def valid_challenge(value: str) -> bool:
    return _CHALLENGE.match(value) is not None


def valid_proof(value: str) -> bool:
    return _PROOF.match(value) is not None


def request_proof(capability: str, challenge: str) -> str:
    return hmac.new(
        capability.encode("ascii"), _REQUEST_DOMAIN + challenge.encode("ascii"), hashlib.sha256
    ).hexdigest()


def response_proof(capability: str, challenge: str, body: bytes) -> str:
    message = (
        _RESPONSE_DOMAIN
        + challenge.encode("ascii")
        + b"\n"
        + hashlib.sha256(body).hexdigest().encode("ascii")
    )
    return hmac.new(capability.encode("ascii"), message, hashlib.sha256).hexdigest()


def request_headers(capability: str, challenge: str) -> dict[str, str]:
    return {
        "authorization": f"{AUTH_SCHEME} {request_proof(capability, challenge)}",
        CHALLENGE_HEADER: challenge,
    }


def response_proves(capability: str, challenge: str, body: bytes, supplied: str | None) -> bool:
    """Whether ``supplied`` binds this exact body to our challenge and key."""

    if supplied is None or not valid_proof(supplied):
        return False
    return hmac.compare_digest(supplied, response_proof(capability, challenge, body))
