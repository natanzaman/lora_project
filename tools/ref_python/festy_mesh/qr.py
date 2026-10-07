"""Crew QR invite string (spec section 8). No URL library: the rules are stricter."""

from __future__ import annotations

import base64

from .crew import CrewKey

PREFIX = "festymesh://join?"
_UNRESERVED = frozenset(
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
)
_B64URL = frozenset("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
_HEX = frozenset("0123456789abcdefABCDEF")
MAX_NAME_BYTES = 32


class InviteError(Exception):
    """code is one of the exact spec strings (badScheme, malformed, missingField,
    unsupportedVersion, badKey, keyIdMismatch, badName)."""

    def __init__(self, code: str) -> None:
        super().__init__(code)
        self.code = code


def _validate_name(name_bytes: bytes) -> str:
    """1..32 bytes, strict UTF-8, no control characters; returns the decoded name."""
    if not 1 <= len(name_bytes) <= MAX_NAME_BYTES:
        raise InviteError("badName")
    try:
        name = name_bytes.decode("utf-8")
    except UnicodeDecodeError:
        raise InviteError("badName") from None
    if any(ord(c) < 0x20 or ord(c) == 0x7F for c in name):
        raise InviteError("badName")
    return name


def _percent_encode(data: bytes) -> str:
    out = []
    for b in data:
        c = chr(b)
        out.append(c if b < 0x80 and c in _UNRESERVED else f"%{b:02X}")
    return "".join(out)


def _percent_decode(value: str) -> bytes:
    """%XX (either case); '+' stays '+'; any other char passes through as UTF-8."""
    out = bytearray()
    i = 0
    while i < len(value):
        c = value[i]
        if c == "%":
            pair = value[i + 1:i + 3]
            if len(pair) != 2 or pair[0] not in _HEX or pair[1] not in _HEX:
                raise InviteError("badName")
            out.append(int(pair, 16))
            i += 3
        else:
            try:
                out += c.encode("utf-8")
            except UnicodeEncodeError:  # lone surrogate cannot be UTF-8
                raise InviteError("badName") from None
            i += 1
    return bytes(out)


def encode_invite(crew_key: CrewKey, crew_name: str) -> str:
    try:
        name_bytes = crew_name.encode("utf-8")
    except UnicodeEncodeError:
        raise InviteError("badName") from None
    _validate_name(name_bytes)
    k = base64.urlsafe_b64encode(crew_key.key_bytes).decode("ascii").rstrip("=")
    return f"{PREFIX}v=1&id={crew_key.key_id_hex}&k={k}&n={_percent_encode(name_bytes)}"


def decode_invite(s: str) -> tuple[CrewKey, str]:
    if not s.startswith(PREFIX):
        raise InviteError("badScheme")
    if "#" in s:
        raise InviteError("malformed")
    params: dict[str, str] = {}
    for item in s[len(PREFIX):].split("&"):
        # exactly one '=' per item (a raw '=' in a value is malformed); names are
        # compared as written, never percent-decoded
        if item.count("=") != 1:
            raise InviteError("malformed")
        name, _, value = item.partition("=")
        if not name or name in params:
            raise InviteError("malformed")
        params[name] = value
    if not all(p in params for p in ("v", "id", "k", "n")):
        raise InviteError("missingField")
    if params["v"] != "1":
        raise InviteError("unsupportedVersion")

    k = params["k"]
    # 32 bytes <=> exactly 43 unpadded characters
    if len(k) != 43 or not all(c in _B64URL for c in k):
        raise InviteError("badKey")
    try:
        key_bytes = base64.urlsafe_b64decode(k + "=")
    except Exception:
        raise InviteError("badKey") from None
    if len(key_bytes) != 32:
        raise InviteError("badKey")
    crew_key = CrewKey(key_bytes)

    id_str = params["id"]
    if len(id_str) != 8 or not all(c in _HEX for c in id_str):
        raise InviteError("malformed")
    if int(id_str, 16) != crew_key.key_id:
        raise InviteError("keyIdMismatch")

    name = _validate_name(_percent_decode(params["n"]))
    return crew_key, name
