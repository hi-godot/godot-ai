"""Wire format of the status proof (#1339)."""

from __future__ import annotations

from godot_ai.transport import status_proof

CAPABILITY = "h" * 32
CHALLENGE = "0123456789abcdef0123456789abcdef"
BODY = b'{"name":"godot-ai"}'


def test_proofs_match_the_editor_side_vectors() -> None:
    """Same vectors as test_server_lifecycle.gd: the GDScript probe and this
    module must agree byte for byte."""

    assert status_proof.request_proof(CAPABILITY, CHALLENGE) == (
        "c76b6329dc4d16ed09315a4b59bc0a81c91c97a57a924e8822d9a6ba30e23084"
    )
    assert status_proof.response_proof(CAPABILITY, CHALLENGE, BODY) == (
        "c803aa2312cd7d3724ba6d36cadb1d669f89c278cb77ad4b12c6384beb9380f3"
    )
    assert status_proof.response_proof(CAPABILITY, CHALLENGE, b"") == (
        "9b4abd9c42686899f3e965986f8c63bfbab0a4beef061c8368b0793d2de43812"
    )


def test_request_and_response_proofs_are_domain_separated() -> None:
    """A request proof can never be replayed as a response proof."""

    request = status_proof.request_proof(CAPABILITY, CHALLENGE)
    assert not status_proof.response_proves(CAPABILITY, CHALLENGE, b"", request)
    assert not status_proof.response_proves(CAPABILITY, CHALLENGE, BODY, request)


def test_response_proof_binds_key_challenge_and_body() -> None:
    proof = status_proof.response_proof(CAPABILITY, CHALLENGE, BODY)
    assert status_proof.response_proves(CAPABILITY, CHALLENGE, BODY, proof)
    assert not status_proof.response_proves("x" * 32, CHALLENGE, BODY, proof)
    assert not status_proof.response_proves(CAPABILITY, "f" * 32, BODY, proof)
    assert not status_proof.response_proves(CAPABILITY, CHALLENGE, BODY + b" ", proof)
    assert not status_proof.response_proves(CAPABILITY, CHALLENGE, BODY, None)
    assert not status_proof.response_proves(CAPABILITY, CHALLENGE, BODY, proof.upper())
    assert not status_proof.response_proves(CAPABILITY, CHALLENGE, BODY, proof + "0")


def test_challenges_are_fresh_lowercase_hex() -> None:
    first, second = status_proof.new_challenge(), status_proof.new_challenge()
    assert first != second
    assert status_proof.valid_challenge(first) and status_proof.valid_challenge(second)
    assert not status_proof.valid_challenge(first.upper() if first.upper() != first else "A" * 32)
    assert not status_proof.valid_challenge(first[:-1])
    assert not status_proof.valid_challenge(first + "\n")


def test_request_headers_never_contain_the_capability() -> None:
    headers = status_proof.request_headers(CAPABILITY, CHALLENGE)
    assert headers[status_proof.CHALLENGE_HEADER] == CHALLENGE
    assert headers["authorization"].startswith(f"{status_proof.AUTH_SCHEME} ")
    assert all(CAPABILITY not in value for value in headers.values())
