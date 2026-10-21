"""Spec 16.2 to 16.4 (audiences, open_as, attribution) and the Draft 10 send gate with no
personal key. Fake keys only (hashes of labels)."""

import hashlib
import itertools
import unittest

from cryptography.hazmat.primitives.ciphers.aead import AESGCM

import check_vectors as cv
from festy_mesh import audience as aud
from festy_mesh import envelope as env
from festy_mesh import node_config as nc
from festy_mesh.crew import CrewKey


def fake_key(label: str) -> CrewKey:
    return CrewKey(hashlib.sha256(b"audience-unit-test " + label.encode()).digest())


PERSON = fake_key("person")        # friend P's personal key
OWN = fake_key("own")              # the client's own personal key
OTHER_FRIEND = fake_key("other friend")
CREW_A = fake_key("crew a")
CREW_B = fake_key("crew b")
FROM = 4242
NONCE = bytes(range(12))
SENT = 1_700_000_000_000

BODIES = {
    "text": {"sent_at_ms": SENT, "text": "hello"},
    "receipts": {"sent_at_ms": SENT, "receipts": [{"from_node": 7, "msg_id": 1}]},
    "roster_announce": {"sent_at_ms": SENT, "uid": "ann", "display_name": "Ann", "node_num": FROM},
    "event": {"sent_at_ms": SENT, "kind": 7},
}


def sealed(key: CrewKey, type_name: str, from_node: int = FROM) -> bytes:
    return env.seal(key, from_node, type_name, BODIES[type_name], NONCE)


def forged(key: CrewKey, type_id: int, plaintext: bytes, from_node: int = FROM) -> bytes:
    """An envelope whose authenticated body is arbitrary bytes (Seal would refuse it)."""
    aad = env.build_aad(env.VERSION, type_id, key.key_id, from_node)
    ct = AESGCM(key.envelope_key).encrypt(NONCE, plaintext, aad)
    return env.encode_envelope(type_id, key.key_id, NONCE, ct)


def run(envelope: bytes, person=PERSON, own=OWN, crew=(CREW_A, CREW_B), others=(OTHER_FRIEND,),
        from_node: int = FROM) -> aud.Opened:
    return aud.open_as(person, own, list(crew), list(others), from_node, envelope)


class AudienceTableTests(unittest.TestCase):
    def test_table(self) -> None:
        for type_id in (1, 2, 3, 4):
            self.assertEqual(aud.audience_gate("personal", type_id), "ok" if type_id in (3, 4) else "wrongAudience")
            self.assertEqual(aud.audience_gate("crew", type_id), "ok" if type_id in (1, 2, 4) else "wrongAudience")

    def test_unknown_role_is_a_caller_error(self) -> None:
        with self.assertRaises(ValueError):
            aud.audience_gate("friend", 1)

    def test_sender_check(self) -> None:
        aud.check_seal_audience("crew", "text")
        aud.check_seal_audience("personal", "roster_announce")
        for role, type_name in (("personal", "text"), ("personal", "receipts"), ("crew", "roster_announce")):
            with self.assertRaises(aud.AudienceError) as cm:
                aud.check_seal_audience(role, type_name)
            self.assertEqual(cm.exception.code, "wrongAudience")


class OpenAsTests(unittest.TestCase):
    def test_ok_under_each_role(self) -> None:
        got = run(sealed(PERSON, "event"))
        self.assertEqual((got.result, got.key_role, got.type_id), ("ok", "personal", 4))
        self.assertEqual(got.msg_id, env.msg_id_from_nonce(NONCE))
        got = run(sealed(CREW_B, "text"))
        self.assertEqual((got.result, got.key_role, got.type_id), ("ok", "crew", 1))

    def test_wrong_audience(self) -> None:
        for key, type_name in ((PERSON, "text"), (PERSON, "receipts"), (CREW_A, "roster_announce")):
            self.assertEqual(run(sealed(key, type_name)).result, "wrongAudience", type_name)

    def test_other_personal_keys_are_not_tried(self) -> None:
        self.assertEqual(run(sealed(OTHER_FRIEND, "event")).result, "keyIdMismatch")

    def test_own_key_on_a_friends_channel_is_not_tried(self) -> None:
        self.assertEqual(run(sealed(OWN, "event")).result, "keyIdMismatch")

    def test_own_person_opens_its_personal_envelopes(self) -> None:
        got = run(sealed(OWN, "roster_announce"), person=OWN)
        self.assertEqual((got.result, got.key_role, got.type_id), ("ok", "personal", 3))

    def test_crew_key_opens_on_any_persons_channel(self) -> None:
        self.assertEqual(run(sealed(CREW_A, "event"), person=OWN).result, "ok")

    def test_checks_1_to_3_run_before_key_selection(self) -> None:  # check-secrets: allow (test name)
        good = sealed(PERSON, "event")
        self.assertEqual(run(b"\x08\x02" + good[2:]).result, "unsupportedVersion")
        self.assertEqual(run(b"\x08\x01\x10").result, "malformed")
        self.assertEqual(run(forged_type(PERSON, 5)).result, "unknownType")
        bad_nonce = env.encode_envelope(4, PERSON.key_id, bytes(11), bytes(20))
        self.assertEqual(run(bad_nonce).result, "badNonceLength")
        # even with no key that could match the key_id
        stranger = env.encode_envelope(4, fake_key("stranger").key_id, bytes(11), bytes(20))
        self.assertEqual(run(stranger).result, "badNonceLength")

    def test_short_ciphertext(self) -> None:
        for n in (0, 1, 16):
            matching = env.encode_envelope(4, PERSON.key_id, NONCE, bytes(n))
            self.assertEqual(run(matching).result, "ciphertextTooShort", n)
            unmatched = env.encode_envelope(4, fake_key("none").key_id, NONCE, bytes(n))
            self.assertEqual(run(unmatched).result, "keyIdMismatch", n)

    def test_auth_failed_when_every_key_tried_fails(self) -> None:
        self.assertEqual(run(sealed(PERSON, "event", from_node=FROM + 1)).result, "authFailed")

    def test_open_error_wins_over_wrong_audience(self) -> None:
        # crew key, roster announce (forbidden for the crew role), node_num differs from fromNode
        body = dict(BODIES["roster_announce"], node_num=FROM + 5)
        invalid = forged(CREW_A, 3, env.encode_body("roster_announce", body))
        self.assertEqual(run(invalid).result, "invalidBody")
        # a malformed body under a forbidding role
        self.assertEqual(run(forged(PERSON, 1, b"\x0b")).result, "malformedBody")
        self.assertEqual(run(forged(CREW_B, 3, b"\x0b")).result, "malformedBody")

    def test_personal_key_is_tried_before_crew_keys(self) -> None:
        # roles can share a keyId (16.1) but cannot be ground in a test; the same key in both
        # roles has the same effect on order: P's personal key is tried first.
        self.assertEqual(run(sealed(PERSON, "event"), crew=[PERSON]).key_role, "personal")

    def test_order_independence(self) -> None:
        crews = [CREW_A, CREW_B, fake_key("crew c")]
        envelopes = [sealed(k, "text") for k in crews] + [sealed(PERSON, "event"), sealed(OTHER_FRIEND, "event")]
        for e in envelopes:
            results = {run(e, crew=perm).result for perm in itertools.permutations(crews)}
            self.assertEqual(len(results), 1)


def forged_type(key: CrewKey, type_id: int) -> bytes:
    return env.encode_envelope(type_id, key.key_id, NONCE, bytes(20))


class AttributeTests(unittest.TestCase):
    OWN_NODE, FRIEND_NODE, SECOND_NODE = 100, 200, 300
    REGISTRY = [(100, "me"), (200, "ann"), (300, "me")]

    def attribute(self, from_node, decoded=True, channel=0, pki=False, match=True, registry=None, own_uid="me"):
        reg = self.REGISTRY if registry is None else registry
        return aud.attribute(self.OWN_NODE, own_uid, reg, match, from_node, decoded, channel, pki)

    def test_pki_is_never_attributed(self) -> None:
        for from_node in (self.OWN_NODE, self.FRIEND_NODE, self.SECOND_NODE, 999):
            for decoded in (True, False):
                got = self.attribute(from_node, decoded=decoded, pki=True)
                self.assertEqual(got, aud.Attribution("notAttributed"), (from_node, decoded))

    def test_decoded_other_channel_is_not_attributed(self) -> None:
        for channel in (1, 7, 8, 256):
            self.assertEqual(self.attribute(self.OWN_NODE, channel=channel).result, "notAttributed", channel)

    def test_decoded_channel_0_from_the_own_nodes(self) -> None:
        self.assertEqual(self.attribute(self.OWN_NODE), aud.Attribution("owner", "me"))
        self.assertEqual(self.attribute(self.SECOND_NODE), aud.Attribution("owner", "me"))

    def test_own_node_counts_whatever_the_registry_says(self) -> None:
        self.assertEqual(self.attribute(self.OWN_NODE, registry=[]).result, "owner")
        self.assertEqual(self.attribute(self.OWN_NODE, registry=[(100, "ann")]).result, "owner")

    def test_second_node_needs_the_registry(self) -> None:
        self.assertEqual(self.attribute(self.SECOND_NODE, registry=[]).result, "unboundNode")
        self.assertEqual(self.attribute(self.SECOND_NODE, registry=[(300, "me"), (300, "ann")]).result, "unboundNode")
        self.assertEqual(self.attribute(self.SECOND_NODE, registry=[(300, "me"), (300, "me")]).result, "owner")

    def test_friend_node_on_my_channel_is_unbound(self) -> None:
        self.assertEqual(self.attribute(self.FRIEND_NODE).result, "unboundNode")

    def test_no_personal_match_is_unbound(self) -> None:
        self.assertEqual(self.attribute(self.OWN_NODE, match=False).result, "unboundNode")

    def test_uids_compare_as_utf8_bytes(self) -> None:
        self.assertEqual(self.attribute(300, registry=[(300, "Me")]).result, "unboundNode")
        self.assertEqual(self.attribute(300, registry=[(300, "é")], own_uid="é").result, "unboundNode")

    def test_key_selection_cases_are_not_attribution(self) -> None:
        with self.assertRaises(ValueError):
            self.attribute(self.OWN_NODE, decoded=False)


class SendGateWithoutPersonalKeyTests(unittest.TestCase):
    NODE = {"channels": [{"index": 0, "role": "PRIMARY", "name": "fm00000000", "psk": ""}]
            + [{"index": i, "role": "DISABLED"} for i in range(1, 8)]}

    def gate(self, portnum, to, channel=0, restarting=False, node=None):
        return nc.send_gate(None, self.NODE if node is None else node,
                            {"portnum": portnum, "to": to, "channel": channel}, restarting)

    def test_private_app_and_direct_packets_are_refused(self) -> None:
        self.assertEqual(self.gate(256, "broadcast"), "notConfiguredForCrew")
        self.assertEqual(self.gate(256, "other"), "notConfiguredForCrew")
        self.assertEqual(self.gate(256, "own"), "notConfiguredForCrew")
        self.assertEqual(self.gate(3, "other"), "notConfiguredForCrew")

    def test_other_packets_to_the_own_node_pass(self) -> None:
        self.assertIsNone(self.gate(6, "own"))
        self.assertIsNone(self.gate(1, "broadcast", 1))

    def test_restarting_refuses_the_rest(self) -> None:
        self.assertEqual(self.gate(6, "own", restarting=True), "nodeRestarting")
        self.assertEqual(self.gate(256, "broadcast", restarting=True), "notConfiguredForCrew")

    def test_match_never_holds_even_on_a_matching_looking_node(self) -> None:
        match, writes = nc.connect_guard_writes(None, {"channels": [dict(self.NODE["channels"][0])]
                                                       + [{"index": 1, "role": "SECONDARY"}]})
        self.assertEqual((match, writes), (False, []))


def key_json(key: CrewKey) -> str:
    return key.key_bytes.hex()


class CheckerTests(unittest.TestCase):
    def doc(self, **groups) -> dict:
        return {"format": 1, "audience_gate": groups.get("audience_gate", []),
                "open_as": groups.get("open_as", []), "attribute": groups.get("attribute", [])}

    def run_doc(self, doc: dict) -> cv.Reporter:
        rep = cv.Reporter("audience.json")
        cv.check_audience(doc, rep)
        return rep

    def open_case(self, envelope: bytes, result: str, name="o", **extra) -> dict:
        case = {"name": name, "person_key": key_json(PERSON), "own_key": key_json(OWN),
                "crew_keys": [key_json(CREW_A), key_json(CREW_B)], "other_personal_keys": [key_json(OTHER_FRIEND)],
                "from_node": FROM, "envelope": envelope.hex(), "result": result}
        case.update(extra)
        return case

    def test_registered(self) -> None:
        self.assertIn("audience.json", cv.FILES)
        self.assertIs(cv.CHECKERS["audience.json"], cv.check_audience)
        self.assertEqual(set(cv.MINIMUMS["audience.json"]), {"audience_gate", "open_as", "attribute"})

    def test_audience_gate_group(self) -> None:
        good = [{"name": f"{r}{t}", "role": r, "type": t, "result": aud.audience_gate(r, t)}
                for r in ("personal", "crew") for t in (1, 2, 3, 4)]
        self.assertEqual(self.run_doc(self.doc(audience_gate=good)).failures, [])
        bad = [dict(good[0], result="ok" if good[0]["result"] == "wrongAudience" else "wrongAudience")]
        self.assertTrue(self.run_doc(self.doc(audience_gate=bad)).failures)

    def test_open_as_group(self) -> None:
        ok = self.open_case(sealed(PERSON, "event"), "ok", key_role="personal", type=4,
                            msg_id=f"{env.msg_id_from_nonce(NONCE):016x}")
        wrong = self.open_case(sealed(PERSON, "text"), "wrongAudience", name="w")
        mismatch = self.open_case(sealed(OWN, "event"), "keyIdMismatch", name="m")
        self.assertEqual(self.run_doc(self.doc(open_as=[ok, wrong, mismatch])).failures, [])
        for broken in (dict(ok, key_role="crew"), dict(ok, type=1), dict(ok, msg_id="0" * 16),
                       dict(wrong, result="ok"), dict(mismatch, result="authFailed")):
            self.assertTrue(self.run_doc(self.doc(open_as=[broken])).failures, broken)

    def test_open_as_own_person(self) -> None:
        case = self.open_case(sealed(OWN, "event"), "ok", key_role="personal", type=4,
                              msg_id=f"{env.msg_id_from_nonce(NONCE):016x}", person_key=key_json(OWN))
        self.assertEqual(self.run_doc(self.doc(open_as=[case])).failures, [])

    def test_open_as_format_errors(self) -> None:
        base = self.open_case(sealed(PERSON, "text"), "wrongAudience")
        for over in ({"crew_keys": [key_json(PERSON)]}, {"other_personal_keys": [key_json(OWN)]},
                     {"result": "nope"}, {"extra": 1}):
            self.assertTrue(self.run_doc(self.doc(open_as=[dict(base, **over)])).failures, over)

    def attr_case(self, result: str, name="a", **over) -> dict:
        case = {"name": name, "own_node": 100, "own_uid": "me", "registry": [{"node_num": 200, "owner": "ann"}],
                "personal_match": True,
                "packet": {"from_node": 200, "decoded": True, "channel": 0, "pki_encrypted": True},
                "result": result}
        case.update(over)
        return case

    def test_attribute_group(self) -> None:
        self.assertEqual(self.run_doc(self.doc(attribute=[self.attr_case("notAttributed")])).failures, [])
        own = self.attr_case("owner", name="b", owner="me",
                             packet={"from_node": 100, "decoded": True, "channel": 0, "pki_encrypted": False})
        self.assertEqual(self.run_doc(self.doc(attribute=[own])).failures, [])
        for bad in (self.attr_case("unboundNode"), dict(own, owner="ann"), dict(own, result="unboundNode", owner=None),
                    self.attr_case("owner")):
            self.assertTrue(self.run_doc(self.doc(attribute=[bad])).failures, bad)
        keysel = self.attr_case("noKey", packet={"from_node": 1, "decoded": False, "channel": 5, "pki_encrypted": False})
        self.assertTrue(self.run_doc(self.doc(attribute=[keysel])).failures)

    def test_null_crew_key_send_gate_case(self) -> None:
        node = {"channels": [{"index": 0, "role": "PRIMARY"}] + [{"index": i, "role": "DISABLED"} for i in range(1, 8)]}
        doc = {"format": 1, "layout": nc.LAYOUT, "plan": [], "plan_errors": [], "diff": [], "connect": [],
               "transaction_abort": [], "send_gate": [], "commit_outcome": [],
               "sos": {"add": nc.sos_add_op(), "remove": nc.sos_remove_op()}, "sos_precondition": []}
        case = {"name": "g", "crew_key": None, "node": node, "refusal": "notConfiguredForCrew",
                "packet": {"portnum": 256, "to": "broadcast", "channel": 0}}
        for c, ok in ((case, True), (dict(case, refusal=None), False)):
            rep = cv.Reporter("node_config.json")
            cv.check_node_config(dict(doc, send_gate=[c]), rep)
            self.assertEqual(not rep.failures, ok, rep.failures)


if __name__ == "__main__":
    unittest.main()
