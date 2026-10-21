"""Audiences, opening an envelope as a person, and attribution of non-selected packets
(spec sections 16.2, 16.3 and 16.4 steps 1 and 2; 15.4 cases a to c).

Written from the spec text. Keys are `CrewKey` objects (the derivation is identical for both
roles, section 2); the role is what the caller knows about a key, never something the key
itself tells, so it is passed explicitly here.
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Iterable, Sequence

from . import channel as chan
from . import envelope as env
from .crew import CrewKey

PERSONAL, CREW = "personal", "crew"
ROLES = (PERSONAL, CREW)

# Section 16.2 table, by envelope type id (1 text, 2 receipts, 3 roster announce, 4 event):
# a personal key carries roster announces and events, a crew key texts, receipts and events.
_ALLOWED_TYPES = {PERSONAL: frozenset((3, 4)), CREW: frozenset((1, 2, 4))}


class AudienceError(Exception):
    """code is "wrongAudience" (a sender's caller error, final)."""

    def __init__(self, code: str) -> None:
        super().__init__(code)
        self.code = code


def audience_allows(role: str, type_id: int) -> bool:
    """16.2: may a key of this role carry envelopes of this type?"""
    if role not in _ALLOWED_TYPES:
        raise ValueError(f"role must be 'personal' or 'crew', got {role!r}")
    return type_id in _ALLOWED_TYPES[role]


def audience_gate(role: str, type_id: int) -> str:
    """16.4 step 2: "ok" or "wrongAudience"."""
    return "ok" if audience_allows(role, type_id) else "wrongAudience"


def check_seal_audience(role: str, type_name: str) -> None:
    """The sender's check before Seal (16.4 step 2): raises AudienceError("wrongAudience")."""
    if audience_gate(role, env.TYPE_IDS[type_name]) != "ok":
        raise AudienceError("wrongAudience")


@dataclass(frozen=True)
class Opened:
    """Result of steps 1 and 2. `result` is "ok", "wrongAudience" or an Open error code
    (section 7). On "ok" and "wrongAudience" the opening key's role, the type and the msg_id
    are set; the body is the decoded body."""

    result: str
    key_role: str | None = None
    type_id: int | None = None
    msg_id: int | None = None
    body: dict | None = None


def open_as(person_key: CrewKey, own_key: CrewKey, crew_keys: Iterable[CrewKey],
            other_personal_keys: Iterable[CrewKey], from_node: int, envelope: bytes) -> Opened:
    """Section 16.4 steps 1 and 2 for a `PRIVATE_APP` payload accepted as person P's.

    P is the owner of `person_key`; P is the client's own person exactly when `person_key`
    equals `own_key`. `other_personal_keys` are the other friends' keys the client holds: they
    (and the client's own key, unless P is the client) are never tried on P's channel, so they
    are accepted here only to make that explicit.
    """
    crew_keys = list(crew_keys)
    list(other_personal_keys)  # never tried (16.4 step 1); own_key too, unless it is person_key

    # Open's checks 1 to 3 run once, before any key is chosen. They do not depend on a key.
    try:
        parsed = env.parse_envelope(bytes(envelope))              # 1 unsupportedVersion / malformed
    except env.EnvelopeError as e:
        return Opened(e.code)
    if parsed["type"] not in env.TYPE_NAMES:                      # 2
        return Opened("unknownType")
    if len(parsed["nonce"]) != env.NONCE_LEN:                     # 3
        return Opened("badNonceLength")

    # Keys allowed on P's channel: P's personal key first, then every crew key in any order.
    allowed: list[tuple[str, CrewKey]] = [(PERSONAL, person_key)] + [(CREW, k) for k in crew_keys]
    candidates = [(role, k) for role, k in allowed if k.key_id == parsed["key_id"]]
    if not candidates:
        return Opened("keyIdMismatch")
    if len(parsed["ciphertext"]) < env.TAG_LEN + 1:               # Open's check 5, same under every key
        return Opened("ciphertextTooShort")

    for role, key in candidates:
        try:
            type_name, msg_id, body = env.open_envelope(key, from_node, envelope)
        except env.EnvelopeError as e:
            if e.code == "authFailed":
                continue
            return Opened(e.code)  # this key authenticated: malformedBody or invalidBody
        type_id = env.TYPE_IDS[type_name]
        if not audience_allows(role, type_id):                    # step 2, only after Open succeeded
            return Opened("wrongAudience", role, type_id, msg_id, body)
        return Opened("ok", role, type_id, msg_id, body)
    return Opened("authFailed")


# ---- 16.3 / 15.4: packets that do not go through key selection ------------------------

@dataclass(frozen=True)
class Attribution:
    """`result` is "owner" (with `owner` the person's uid), "unboundNode" or "notAttributed"."""

    result: str
    owner: str | None = None


def _bound(owner: str, from_node: int, own_node: int, own_uid: str,
           registry: Sequence[tuple[int, str]]) -> bool:
    """16.3: the client's own node counts as registered to the client's own person whatever the
    registry says; any other node only if the registry gives it to `owner` and to no one else."""
    if owner.encode("utf-8") == own_uid.encode("utf-8") and from_node == own_node:
        return True
    registered = chan.registered_owner(registry, from_node)
    return registered is not None and registered.encode("utf-8") == owner.encode("utf-8")


def attribute(own_node: int, own_uid: str, registry: Sequence[tuple[int, str]],
              personal_match: bool, from_node: int, decoded: bool, channel: int,
              pki_encrypted: bool) -> Attribution:
    """Sections 15.4 (cases a to c) and 16.3 for a packet with `decoded` or `pki_encrypted` true.

    a. pki_encrypted: attributed to no one, whatever its decoded or channel: notAttributed.
    b. decoded, channel 0: arrived on the client's own personal channel; P is the client's own
       person, and only while the personal-channel match holds (else unboundNode); the sender
       must also be bound to P.
    c. decoded, any other channel: notAttributed.
    """
    if not (decoded or pki_encrypted):
        raise ValueError("packet goes through key selection (15.4), not attribution")
    if pki_encrypted:
        return Attribution("notAttributed")
    if channel != 0:
        return Attribution("notAttributed")
    if personal_match and _bound(own_uid, from_node, own_node, own_uid, registry):
        return Attribution("owner", own_uid)
    return Attribution("unboundNode")
