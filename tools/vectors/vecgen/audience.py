"""Produces audience.json (spec 16.2 audiences, 16.3 node binding for decoded/PKI packets, 16.4 steps 1 and 2).

The three oracles below are direct readings of the spec: the 16.2 table, 16.4 (Open checks 1 to 3 once, then
only keys whose keyId equals the envelope's, P's personal key first, then the crew keys; the Open error of a key
that authenticated wins over `wrongAudience`), and sections 15.4 (cases a to c) and 16.3 (binding rule). Every
declared expectation is checked against them before the file is written, and each `open_as` case is also
checked under every order of `crew_keys` and of `other_personal_keys`. Case inventory: the adversary's proposal
(docs/design-d1-adversary/proposed_audience.json), re-derived from the spec.
"""
import itertools

from .common import *  # noqa: F401,F403

FROM = 1_000_001  # P's node (MeshPacket.from)
PRIVATE_APP = 256

# Keys: P (a friend) = K1; the client's own personal key = K4 (all zero); other friend = K3; crew keys K2, K0
# (keyId 0, so the envelope's key_id field is absent) and the two keys with leading-zero keyIds.
PK, OWN, FRIEND2 = K1, K4, K3
CREW, CREW_ZERO, CREW_Z4, CREW_Z2 = K2, K0, KZ4, KZ2
PERSONAL_KEYS = [PK, OWN, FRIEND2]
CREW_KEYS = [CREW, CREW_ZERO, CREW_Z4, CREW_Z2]
assert len({*PERSONAL_KEYS, *CREW_KEYS}) == 7
assert len({key_id(k) for k in PERSONAL_KEYS}) == 3 and len({key_id(k) for k in CREW_KEYS}) == 4

# Spec 16.2: which body types a key's role may carry.
ALLOWED = {"personal": (3, 4), "crew": (1, 2, 4)}


def oracle_audience(role, type_id):
    return "ok" if type_id in ALLOWED[role] else "wrongAudience"


def _header(env):
    """Open checks 1 to 3 (spec 7, 3.3) -> error string, or (type, nonce, key_id field, ciphertext)."""
    schema = {1: 0, 2: 0, 3: 5, 4: 2, 5: 2}
    versions, fields = [], {}
    try:
        for f, w, v in o_fields(env):
            if f in schema:
                if w != schema[f]:
                    raise Violation("wrong wire type")
                if f == 1:
                    versions.append(v)
                fields[f] = v
    except Violation:
        return "unsupportedVersion" if versions and versions[-1] != 1 else "malformed"
    if fields.get(1, 0) != 1:
        return "unsupportedVersion"
    t = fields.get(2, 0)
    if t not in (1, 2, 3, 4):
        return "unknownType"
    nonce = fields.get(4, b"")
    if len(nonce) != 12:
        return "badNonceLength"
    kid = struct.unpack("<I", fields.get(3, bytes(4)))[0]
    return t, nonce, kid, fields.get(5, b"")


def oracle_open_as(person_key, own_key, crew_keys, other_personal_keys, from_node, env):
    """Spec 16.4 steps 1 and 2 -> an error string, "wrongAudience", or ("ok", key_role, type, msg_id).

    `other_personal_keys` are never tried; `own_key` is tried only when it is `person_key` (P is the client)."""
    h = _header(env)
    if isinstance(h, str):
        return h
    _t, _nonce, kid, ct = h
    # P's personal key first, then the crew keys in the given order; no other personal key.
    tried = [(person_key, "personal")] + [(k, "crew") for k in crew_keys]
    matching = [(k, role) for k, role in tried if key_id(k) == kid]
    if not matching:
        return "keyIdMismatch"
    if len(ct) < 17:
        return "ciphertextTooShort"
    errors = []
    for k, role in matching:
        r = oracle_open(k, from_node, env)
        if isinstance(r, tuple):
            name, msg_id, _body = r
            verdict = oracle_audience(role, TYPES[name])
            return ("ok", role, TYPES[name], msg_id) if verdict == "ok" else verdict
        errors.append(r)
    # Every key failed: the error of one that authenticated (malformedBody / invalidBody), else authFailed.
    for e in errors:
        if e in ("malformedBody", "invalidBody"):
            return e
    assert all(e == "authFailed" for e in errors), errors
    return "authFailed"


def oracle_attribute(own_node, own_uid, registry, personal_match, packet):
    """Spec 15.4 cases a to c and 16.3 -> ("notAttributed",), ("unboundNode",) or ("owner", uid)."""
    if packet["pki_encrypted"]:
        return ("notAttributed",)  # case a: whatever `decoded` and `channel`
    assert packet["decoded"], "an attribute case does not go through key selection"
    if packet["channel"] != 0:
        return ("notAttributed",)  # case c
    # Case b: the client's own person, and only while the personal-channel match holds.
    if not personal_match:
        return ("unboundNode",)
    n = packet["from_node"]
    owners = {r["owner"] for r in registry if r["node_num"] == n}  # uids compared as UTF-8 bytes
    registered_to_own = n == own_node or owners == {own_uid}  # a node under two uids is registered to none
    return ("owner", own_uid) if registered_to_own else ("unboundNode",)


def gen_audience():
    doc = {"format": 1, "audience_gate": [], "open_as": [], "attribute": []}

    # ---------------------------------------------------------------- audience_gate
    for role in ("personal", "crew"):
        for type_id, tname in ((1, "text"), (2, "receipts"), (3, "roster"), (4, "event")):
            want = "ok" if type_id in ALLOWED[role] else "wrongAudience"
            assert oracle_audience(role, type_id) == want
            doc["audience_gate"].append({"name": f"{role}_{tname}", "role": role, "type": type_id, "result": want})
    # the table of 16.2: personal = roster + event, crew = text + receipts + event
    assert [c["result"] for c in doc["audience_gate"]] == [
        "wrongAudience", "wrongAudience", "ok", "ok", "ok", "ok", "wrongAudience", "ok"]

    # ---------------------------------------------------------------- open_as
    n_seal = [0]

    def nonce_for(label):
        return det("nonce/audience/" + label, 12)

    def sealed(name, key, from_node, type_name, body):
        return seal(key, from_node, type_name, body, nonce_for(name))["env"]

    def raw_sealed(name, key, from_node, type_id, plaintext):
        return seal_raw_body(key, from_node, type_id, plaintext, nonce_for(name))[0]

    def oa(name, env, expect, *, person=PK, own=OWN, crew=(CREW,), others=(FRIEND2,), from_node=FROM, role=None,
           type_id=None):
        got = oracle_open_as(person, own, list(crew), list(others), from_node, env)
        want = ("ok", role, type_id, int.from_bytes(env_msg_id(env), "big")) if expect == "ok" else expect
        assert got == want, (name, got, want)
        # the result must not depend on the order of the crew keys or of the other friends' keys
        for cp in itertools.permutations(crew):
            for op in itertools.permutations(others):
                assert oracle_open_as(person, own, list(cp), list(op), from_node, env) == got, name
        assert len({person, own, *crew, *others}) == len(crew) + len(others) + (1 if person == own else 2), name
        case = {"name": name, "person_key": hx(person), "own_key": hx(own), "crew_keys": [hx(k) for k in crew],
                "other_personal_keys": [hx(k) for k in others], "from_node": from_node, "envelope": hx(env),
                "result": "ok" if expect == "ok" else expect}
        if expect == "ok":
            case["key_role"], case["type"], case["msg_id"] = role, type_id, f"{got[3]:016x}"
        doc["open_as"].append(case)
        n_seal[0] += 1

    def env_msg_id(env):
        return _header(env)[1][:8]

    TXT = {"sent_at_ms": TS, "text": "hi"}
    EVT = {"sent_at_ms": TS, "kind": HERE, "ref": "pin:1"}
    PAUSED = {"sent_at_ms": TS, "kind": SHARING_PAUSED}
    RCP = {"sent_at_ms": TS, "receipts": [{"from_node": 1_000_002, "msg_id": 0x1122334455667788}]}
    ROSTER = {"sent_at_ms": TS, "uid": "uid-alice", "display_name": "Alice", "node_num": FROM}
    ROSTER_OTHER_NODE = dict(ROSTER, node_num=FROM + 1)
    BIG_TS = {"sent_at_ms": 1 << 42, "text": "hi"}
    MALFORMED = b"\x12\xff"  # a length that never ends: a body-level violation for every type

    # -- the audience table, end to end
    oa("crew_text_ok", sealed("crew_text_ok", CREW, FROM, "text", TXT), "ok", role="crew", type_id=1)
    oa("crew_event_ok", sealed("crew_event_ok", CREW, FROM, "event", EVT), "ok", role="crew", type_id=4)
    oa("crew_receipts_ok", sealed("crew_receipts_ok", CREW, FROM, "receipts", RCP), "ok", role="crew", type_id=2)
    oa("friends_event_ok", sealed("friends_event_ok", PK, FROM, "event", PAUSED), "ok", role="personal", type_id=4)
    oa("friends_roster_ok", sealed("friends_roster_ok", PK, FROM, "roster_announce", ROSTER), "ok",
       role="personal", type_id=3)
    oa("text_under_personal_key", sealed("text_under_personal_key", PK, FROM, "text", TXT), "wrongAudience")
    oa("receipts_under_personal_key", sealed("receipts_under_personal_key", PK, FROM, "receipts", RCP),
       "wrongAudience")
    oa("roster_under_crew_key", sealed("roster_under_crew_key", CREW, FROM, "roster_announce", ROSTER),
       "wrongAudience")

    # -- which keys are tried (16.4 step 1)
    oa("unknown_crew_key_id", sealed("unknown_crew_key_id", CREW, FROM, "text", TXT), "keyIdMismatch", crew=())
    oa("no_keys_but_personal_event_ok", sealed("no_keys_but_personal_event_ok", PK, FROM, "event", PAUSED), "ok",
       crew=(), others=(), role="personal", type_id=4)
    oa("other_friends_key_never_tried", sealed("other_friends_key_never_tried", FRIEND2, FROM, "event", PAUSED),
       "keyIdMismatch")
    oa("other_friends_key_text_never_tried", sealed("other_friends_key_text_never_tried", FRIEND2, FROM, "text", TXT),
       "keyIdMismatch")
    oa("own_key_not_tried_on_friend_channel", sealed("own_key_not_tried_on_friend_channel", OWN, FROM, "event", PAUSED),
       "keyIdMismatch")
    oa("own_key_text_not_tried_on_friend_channel", sealed("own_key_text_not_tried_on_friend_channel", OWN, FROM, "text", TXT),
       "keyIdMismatch")
    oa("crew_key_id_zero_absent_field", sealed("crew_key_id_zero_absent_field", CREW_ZERO, FROM, "text", TXT), "ok",
       crew=(CREW_ZERO, CREW), role="crew", type_id=1)
    # An explicit key_id field of 0 reads as the absent field: same key, same result.
    s = seal(CREW_ZERO, FROM, "text", TXT, nonce_for("crew_key_id_zero_explicit_field"))
    explicit = (f_varint(1, 1) + f_varint(2, 1) + f_fixed32(3, 0) + f_ld(4, nonce_for("crew_key_id_zero_explicit_field"))
                + f_ld(5, s["ct"]))
    assert explicit != s["env"]
    oa("crew_key_id_zero_explicit_field", explicit, "ok", crew=(CREW_ZERO, CREW), role="crew", type_id=1)
    oa("crew_key_id_zero_not_held", sealed("crew_key_id_zero_not_held", CREW_ZERO, FROM, "text", TXT), "keyIdMismatch")
    oa("many_crew_keys_select_by_key_id", sealed("many_crew_keys_select_by_key_id", CREW_Z2, FROM, "event", EVT), "ok",
       crew=CREW_KEYS, role="crew", type_id=4)
    oa("many_crew_keys_first_listed", sealed("many_crew_keys_first_listed", CREW, FROM, "receipts", RCP), "ok",
       crew=CREW_KEYS, role="crew", type_id=2)
    oa("many_crew_keys_personal_wins_by_id", sealed("many_crew_keys_personal_wins_by_id", PK, FROM, "roster_announce", ROSTER),
       "ok", crew=CREW_KEYS, role="personal", type_id=3)

    # -- authentication
    oa("wrong_from_node_auth_failed", sealed("wrong_from_node_auth_failed", CREW, FROM, "text", TXT), "authFailed",
       from_node=FROM + 1)
    oa("wrong_from_node_auth_failed_personal", sealed("wrong_from_node_auth_failed_personal", PK, FROM, "event", PAUSED),
       "authFailed", from_node=FROM + 1)
    s = seal(CREW, FROM, "text", TXT, nonce_for("tampered_ciphertext"))
    bad_ct = s["ct"][:-1] + bytes([s["ct"][-1] ^ 1])
    oa("tampered_ciphertext_auth_failed", env_bytes(1, 1, key_id(CREW), nonce_for("tampered_ciphertext"), bad_ct),
       "authFailed")
    # key_id names the personal key, but the envelope was sealed with a crew key: the only key tried fails.
    pt = ENC["event"](PAUSED)
    ct = gcm(CREW, nonce_for("kid_of_personal_sealed_with_crew"), pt, aad(1, 4, key_id(PK), FROM))
    oa("key_id_of_personal_key_sealed_with_other_key", env_bytes(1, 4, key_id(PK), nonce_for("kid_of_personal_sealed_with_crew"), ct),
       "authFailed")
    ct = gcm(PK, nonce_for("kid_of_crew_sealed_with_personal"), ENC["text"](TXT), aad(1, 1, key_id(CREW), FROM))
    oa("key_id_of_crew_key_sealed_with_other_key", env_bytes(1, 1, key_id(CREW), nonce_for("kid_of_crew_sealed_with_personal"), ct),
       "authFailed")
    oa("min_length_ciphertext_auth_failed", env_bytes(1, 1, key_id(CREW), nonce_for("min17"), bytes(17)), "authFailed")

    # -- Open's checks 1 to 3 run once, before any key is chosen
    oa("malformed_header_before_key_selection", bytes.fromhex("0801100118"), "malformed")
    oa("unknown_type_5_before_key_selection", bytes.fromhex("08011005"), "unknownType")
    oa("unknown_type_5_with_matching_key_id", env_bytes(1, 5, key_id(CREW), nonce_for("t5"), bytes(40)), "unknownType")
    oa("unsupported_version_before_key_selection", env_bytes(2, 1, key_id(CREW), nonce_for("v2"), bytes(40)),
       "unsupportedVersion")
    oa("bad_nonce_length_matching_key_id", env_bytes(1, 1, key_id(CREW), nonce_for("short")[:11], bytes(40)),
       "badNonceLength")
    oa("bad_nonce_length_beats_key_id_mismatch", env_bytes(1, 1, 0x0BADF00D, nonce_for("short")[:11], bytes(40)),
       "badNonceLength")
    oa("bad_nonce_length_beats_short_ciphertext", env_bytes(1, 1, key_id(CREW), nonce_for("short")[:11], bytes(3)),
       "badNonceLength")
    oa("type_5_beats_bad_nonce", env_bytes(1, 5, key_id(CREW), nonce_for("short")[:11], bytes(40)), "unknownType")

    # -- ciphertext shorter than 17 bytes: under a matching key_id, and under none
    sh = nonce_for("short")
    for label, kid, ct, crew, want in (
            ("matching_crew_key_id_16_bytes", key_id(CREW), bytes(16), (CREW,), "ciphertextTooShort"),
            ("matching_crew_key_id_1_byte", key_id(CREW), b"\x00", (CREW,), "ciphertextTooShort"),
            ("matching_crew_key_id_empty", key_id(CREW), b"", (CREW,), "ciphertextTooShort"),
            ("matching_personal_key_id_16_bytes", key_id(PK), bytes(16), (CREW,), "ciphertextTooShort"),
            ("absent_key_id_zero_crew_held", 0, bytes(16), (CREW_ZERO, CREW), "ciphertextTooShort"),
            ("no_matching_key_id_16_bytes", 0x0BADF00D, bytes(16), (CREW,), "keyIdMismatch"),
            ("no_matching_key_id_empty", 0x0BADF00D, b"", (CREW,), "keyIdMismatch"),
            ("absent_key_id_no_zero_key_held", 0, bytes(16), (CREW,), "keyIdMismatch"),
            ("other_friends_key_id_16_bytes", key_id(FRIEND2), bytes(16), (CREW,), "keyIdMismatch"),
            ("own_key_id_16_bytes_on_friend_channel", key_id(OWN), bytes(16), (CREW,), "keyIdMismatch"),
            ("crew_key_not_held_16_bytes", key_id(CREW), bytes(16), (), "keyIdMismatch")):
        assert kid not in ([] if want == "ciphertextTooShort" else [key_id(k) for k in (PK, *crew)]), label
        oa("short_ciphertext_" + label, env_bytes(1, 4, kid, sh, ct), want, crew=crew)

    # -- a body that fails Open's checks 7 to 9 under a key whose role forbids its type: the Open error wins
    oa("invalid_body_beats_wrong_audience_text_personal",
       raw_sealed("ib_text_personal", PK, FROM, 1, ENC["text"](BIG_TS)), "invalidBody")
    oa("invalid_body_beats_wrong_audience_roster_crew",
       raw_sealed("ib_roster_crew", CREW, FROM, 3, ENC["roster_announce"](ROSTER_OTHER_NODE)), "invalidBody")
    oa("malformed_body_beats_wrong_audience_text_personal",
       raw_sealed("mb_text_personal", PK, FROM, 1, MALFORMED), "malformedBody")
    oa("malformed_body_beats_wrong_audience_roster_crew",
       raw_sealed("mb_roster_crew", CREW, FROM, 3, MALFORMED), "malformedBody")
    oa("malformed_body_beats_wrong_audience_receipts_personal",
       raw_sealed("mb_receipts_personal", PK, FROM, 2, MALFORMED), "malformedBody")
    # ... and under a key whose role allows the type
    oa("malformed_body_event_personal", raw_sealed("mb_event_personal", PK, FROM, 4, MALFORMED), "malformedBody")
    oa("malformed_body_text_crew", raw_sealed("mb_text_crew", CREW, FROM, 1, MALFORMED), "malformedBody")
    oa("invalid_body_event_kind_9_personal",
       raw_sealed("ib_kind9_personal", PK, FROM, 4, ENC["event"]({"sent_at_ms": TS, "kind": 9})), "invalidBody")
    oa("invalid_body_text_future_timestamp_crew", raw_sealed("ib_text_crew", CREW, FROM, 1, ENC["text"](BIG_TS)),
       "invalidBody")
    oa("invalid_body_roster_node_num_personal",
       raw_sealed("ib_roster_personal", PK, FROM, 3, ENC["roster_announce"](ROSTER_OTHER_NODE)), "invalidBody")

    # -- P is the client's own person (person_key == own_key): its personal envelopes open
    own = dict(person=OWN, own=OWN, others=(PK, FRIEND2))
    oa("own_person_event_ok", sealed("own_person_event_ok", OWN, FROM, "event", PAUSED), "ok", role="personal",
       type_id=4, **own)
    oa("own_person_roster_ok", sealed("own_person_roster_ok", OWN, FROM, "roster_announce", ROSTER), "ok",
       role="personal", type_id=3, **own)
    oa("own_person_crew_text_ok", sealed("own_person_crew_text_ok", CREW, FROM, "text", TXT), "ok", role="crew",
       type_id=1, **own)
    oa("own_person_text_under_own_key_wrong_audience", sealed("own_person_text_own_key", OWN, FROM, "text", TXT),
       "wrongAudience", **own)
    oa("own_person_receipts_under_own_key_wrong_audience", sealed("own_person_receipts_own_key", OWN, FROM, "receipts", RCP),
       "wrongAudience", **own)
    oa("own_person_friends_key_never_tried", sealed("own_person_friends_key", PK, FROM, "event", PAUSED),
       "keyIdMismatch", **own)
    oa("own_person_other_friends_key_never_tried", sealed("own_person_other_friend", FRIEND2, FROM, "event", PAUSED),
       "keyIdMismatch", **own)
    oa("own_person_short_ciphertext_own_key_id", env_bytes(1, 4, key_id(OWN), sh, bytes(16)), "ciphertextTooShort",
       **own)
    oa("own_person_wrong_from_node_auth_failed", sealed("own_person_wrong_from", OWN, FROM, "event", PAUSED),
       "authFailed", from_node=FROM + 2, **own)

    # ---------------------------------------------------------------- attribute
    ME, FR_UID = "me", "alice"
    OWN_NODE, OWN_NODE2, FR_NODE, STRANGER = 1_000_005, 1_000_006, 1_000_001, 1_000_077

    def reg(*pairs):
        return [{"node_num": n, "owner": o} for n, o in pairs]

    def at(name, registry, packet, expect, *, own_node=OWN_NODE, own_uid=ME, match=True):
        p = {"from_node": packet[0], "decoded": packet[1], "channel": packet[2], "pki_encrypted": packet[3]}
        got = oracle_attribute(own_node, own_uid, registry, match, p)
        want = ("owner", own_uid) if expect == "owner" else (expect,)
        assert got == want, (name, got, want)
        case = {"name": name, "own_node": own_node, "own_uid": own_uid, "registry": registry,
                "personal_match": match, "packet": p, "result": expect}
        if expect == "owner":
            case["owner"] = own_uid
        doc["attribute"].append(case)

    base = reg((OWN_NODE, ME), (FR_NODE, FR_UID))
    both = reg((OWN_NODE, ME), (OWN_NODE2, ME), (FR_NODE, FR_UID))
    # case b: decoded by the node on channel 0 = the client's own personal channel
    at("decoded_ch0_own_node", reg((OWN_NODE, ME)), (OWN_NODE, True, 0, False), "owner")
    at("decoded_ch0_own_second_node", both, (OWN_NODE2, True, 0, False), "owner")
    at("decoded_ch0_friend_node_unbound", base, (FR_NODE, True, 0, False), "unboundNode")
    at("decoded_ch0_unregistered_node", base, (STRANGER, True, 0, False), "unboundNode")
    at("own_node_missing_from_registry", [], (OWN_NODE, True, 0, False), "owner")
    at("own_node_registered_to_other_person", reg((OWN_NODE, FR_UID)), (OWN_NODE, True, 0, False), "owner")
    at("own_node_listed_under_two_uids", reg((OWN_NODE, ME), (OWN_NODE, FR_UID)), (OWN_NODE, True, 0, False), "owner")
    at("decoded_ch0_second_node_listed_twice_under_me", reg((OWN_NODE2, ME), (OWN_NODE2, ME)),
       (OWN_NODE2, True, 0, False), "owner")
    at("decoded_ch0_second_node_listed_under_two_uids", reg((OWN_NODE2, ME), (OWN_NODE2, FR_UID)),
       (OWN_NODE2, True, 0, False), "unboundNode")
    at("decoded_ch0_second_node_registered_to_friend_only", reg((OWN_NODE2, FR_UID)), (OWN_NODE2, True, 0, False),
       "unboundNode")
    at("decoded_ch0_without_personal_match_second_node", both, (OWN_NODE2, True, 0, False), "unboundNode", match=False)
    at("decoded_ch0_without_personal_match_own_node", both, (OWN_NODE, True, 0, False), "unboundNode", match=False)
    at("decoded_ch0_without_personal_match_friend_node", base, (FR_NODE, True, 0, False), "unboundNode", match=False)
    # uids are compared as UTF-8 bytes: no case folding, no normalisation
    nfc, nfd = "Café", "Café"
    at("uid_case_differs_is_another_person", reg((OWN_NODE2, "ME")), (OWN_NODE2, True, 0, False), "unboundNode")
    at("uid_nfd_vs_nfc_is_another_person", reg((OWN_NODE2, nfc)), (OWN_NODE2, True, 0, False), "unboundNode",
       own_uid=nfd)
    at("uid_nfd_same_bytes_is_own_person", reg((OWN_NODE2, nfd)), (OWN_NODE2, True, 0, False), "owner", own_uid=nfd)
    at("uid_non_ascii_two_uids_registered_to_none", reg((OWN_NODE2, nfd), (OWN_NODE2, nfc)),
       (OWN_NODE2, True, 0, False), "unboundNode", own_uid=nfd)
    # case c: decoded by the node, any other channel index (the SOS channel while it exists)
    for ch in (1, 2, 7):
        at(f"decoded_ch{ch}_friend_node_not_attributed", base, (FR_NODE, True, ch, False), "notAttributed")
    at("decoded_ch1_own_node_not_attributed", base, (OWN_NODE, True, 1, False), "notAttributed")
    at("decoded_ch1_unregistered_node_not_attributed", base, (STRANGER, True, 1, False), "notAttributed")
    at("decoded_ch1_without_personal_match_not_attributed", base, (OWN_NODE2, True, 1, False), "notAttributed",
       match=False)
    # case a: a PKI direct message is attributed to no one, whatever decoded and channel say
    at("decoded_pki_ch0_from_friend_node", base, (FR_NODE, True, 0, True), "notAttributed")
    at("decoded_pki_ch0_from_own_second_node", both, (OWN_NODE2, True, 0, True), "notAttributed")
    at("decoded_pki_ch0_from_own_node", base, (OWN_NODE, True, 0, True), "notAttributed")
    at("decoded_pki_ch0_from_unregistered_node", base, (STRANGER, True, 0, True), "notAttributed")
    at("decoded_pki_ch0_without_personal_match", both, (OWN_NODE2, True, 0, True), "notAttributed", match=False)
    at("decoded_pki_ch1_from_friend_node", base, (FR_NODE, True, 1, True), "notAttributed")
    at("encrypted_pki_ch0_from_friend_node", base, (FR_NODE, False, 0, True), "notAttributed")
    at("encrypted_pki_ch0_from_own_second_node", both, (OWN_NODE2, False, 0, True), "notAttributed")
    at("encrypted_pki_hash_channel_from_friend_node", base, (FR_NODE, False, 77, True), "notAttributed")
    at("encrypted_pki_channel_above_255", base, (FR_NODE, False, 256, True), "notAttributed")

    for k in ("audience_gate", "open_as", "attribute"):
        assert_unique_names("audience_" + k, [doc[k]])
    assert n_seal[0] == len(doc["open_as"])
    return doc
