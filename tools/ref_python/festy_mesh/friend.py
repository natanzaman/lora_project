"""Friend invite string (spec section 8.1, Draft 10). Same strictness as the crew QR (section 8).

Written from the spec text, not by reusing qr.py's decoder: the check order and the
per-field error codes differ (a bad escape in `u` is badUid, in `n` badName).
"""

from __future__ import annotations

import base64

from .crew import CrewKey

PREFIX = "festymesh://friend?"
_UNRESERVED = frozenset(
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
)
_B64URL = frozenset("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
_HEX = frozenset("0123456789abcdefABCDEF")
MAX_UID_BYTES = 64
MAX_NAME_BYTES = 32
_REQUIRED = ("v", "id", "k", "u", "n")


class FriendInviteError(Exception):
    """code is one of the exact spec strings (badScheme, malformed, missingField,
    unsupportedVersion, badKey, keyIdMismatch, badName, badUid)."""

    def __init__(self, code: str) -> None:
        super().__init__(code)
        self.code = code


def _validate_text(data: bytes, max_bytes: int, code: str) -> str:
    """1..max_bytes bytes, strict UTF-8, no control characters (U+0000-001F, U+007F)."""
    if not 1 <= len(data) <= max_bytes:
        raise FriendInviteError(code)
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        raise FriendInviteError(code) from None
    if any(ord(c) < 0x20 or ord(c) == 0x7F for c in text):
        raise FriendInviteError(code)
    return text


def _percent_encode(data: bytes) -> str:
    return "".join(
        chr(b) if b < 0x80 and chr(b) in _UNRESERVED else f"%{b:02X}" for b in data
    )


def _percent_decode(value: str, code: str) -> bytes:
    """%XX (either case); '+' stays '+'; any other character passes through as UTF-8."""
    out = bytearray()
    i = 0
    while i < len(value):
        c = value[i]
        if c == "%":
            pair = value[i + 1:i + 3]
            if len(pair) != 2 or pair[0] not in _HEX or pair[1] not in _HEX:
                raise FriendInviteError(code)
            out.append(int(pair, 16))
            i += 3
        else:
            try:
                out += c.encode("utf-8")
            except UnicodeEncodeError:  # a lone surrogate is not UTF-8
                raise FriendInviteError(code) from None
            i += 1
    return bytes(out)


def encode_invite(key: CrewKey, uid: str, display_name: str) -> str:
    try:
        uid_bytes = uid.encode("utf-8")
        name_bytes = display_name.encode("utf-8")
    except UnicodeEncodeError:
        raise FriendInviteError("badUid" if _is_bad(uid) else "badName") from None
    _validate_text(name_bytes, MAX_NAME_BYTES, "badName")
    _validate_text(uid_bytes, MAX_UID_BYTES, "badUid")
    k = base64.urlsafe_b64encode(key.key_bytes).decode("ascii").rstrip("=")
    return (f"{PREFIX}v=1&id={key.key_id_hex}&k={k}"
            f"&u={_percent_encode(uid_bytes)}&n={_percent_encode(name_bytes)}")


def _is_bad(s: str) -> bool:
    try:
        s.encode("utf-8")
    except UnicodeEncodeError:
        return True
    return False


def decode_invite(s: str) -> tuple[CrewKey, str, str]:
    """Returns (personal key, uid, display name). The key's keyId is `key.key_id`."""
    if not s.startswith(PREFIX):
        raise FriendInviteError("badScheme")
    if "#" in s:
        raise FriendInviteError("malformed")
    params: dict[str, str] = {}
    for item in s[len(PREFIX):].split("&"):
        if item.count("=") != 1:
            raise FriendInviteError("malformed")
        name, _, value = item.partition("=")
        if not name or name in params:
            raise FriendInviteError("malformed")
        params[name] = value
    if not all(p in params for p in _REQUIRED):
        raise FriendInviteError("missingField")
    if params["v"] != "1":
        raise FriendInviteError("unsupportedVersion")

    k = params["k"]
    if len(k) != 43 or not all(c in _B64URL for c in k):
        raise FriendInviteError("badKey")
    try:
        key_bytes = base64.urlsafe_b64decode(k + "=")
    except Exception:
        raise FriendInviteError("badKey") from None
    if len(key_bytes) != 32:
        raise FriendInviteError("badKey")
    key = CrewKey(key_bytes)

    id_str = params["id"]
    if len(id_str) != 8 or not all(c in _HEX for c in id_str):
        raise FriendInviteError("malformed")
    if int(id_str, 16) != key.key_id:
        raise FriendInviteError("keyIdMismatch")

    # n before u: a bad name is reported even when the uid is also bad
    name = _validate_text(_percent_decode(params["n"], "badName"), MAX_NAME_BYTES, "badName")
    uid = _validate_text(_percent_decode(params["u"], "badUid"), MAX_UID_BYTES, "badUid")
    return key, uid, name
