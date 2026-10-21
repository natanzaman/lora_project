import json
import unittest

import check_vectors as cv
from festy_mesh import channel as chan
from festy_mesh import friend
from festy_mesh import node_config as nc
from festy_mesh import qr
from festy_mesh.crew import CrewKey

RAW = bytes(range(32))
KEY = CrewKey(RAW)


def crew_case(name: str = "a", **over) -> dict:
    case = {"name": name, "crew_key": RAW.hex(), "key_id": KEY.key_id_hex,
            "channel_psk": KEY.channel_psk.hex(), "envelope_key": KEY.envelope_key.hex(),
            "channel_name": KEY.channel_name}
    case.update(over)
    return case


def run_crew(*cases: dict) -> cv.Reporter:
    rep = cv.Reporter("crew_key.json")
    cv.check_crew_key({"format": 1, "cases": list(cases)}, rep)
    return rep


class CrewKeyCheckerTests(unittest.TestCase):
    def test_correct_case_passes(self) -> None:
        self.assertEqual(run_crew(crew_case()).failures, [])

    def test_wrong_channel_psk_fails(self) -> None:
        rep = run_crew(crew_case(channel_psk=KEY.envelope_key.hex()))
        self.assertTrue(any("channel_psk" in f for f in rep.failures), rep.failures)

    def test_missing_channel_psk_fails(self) -> None:
        case = crew_case()
        del case["channel_psk"]
        self.assertTrue(run_crew(case).failures)

    def test_channel_psk_must_be_32_byte_lowercase_hex(self) -> None:
        for bad in (KEY.channel_psk.hex()[:-2], KEY.channel_psk.hex().upper(), 5):
            self.assertTrue(run_crew(crew_case(channel_psk=bad)).failures, bad)

    def test_pairwise_distinct_asserted(self) -> None:
        # a vector claiming PSK == crew key is flagged as such, not only as a mismatch
        for over, pair in (({"channel_psk": RAW.hex()}, "crew_key vs channel_psk"),
                           ({"envelope_key": RAW.hex()}, "crew_key vs envelope_key"),
                           ({"channel_psk": "11" * 32, "envelope_key": "11" * 32}, "channel_psk vs envelope_key")):
            rep = run_crew(crew_case(**over))
            self.assertTrue(any(pair in f for f in rep.failures), (pair, rep.failures))


def node_config_doc(**over) -> dict:
    doc = {"format": 1, "layout": "crew-only", "plan": [], "plan_errors": [], "diff": [], "connect": [],
           "transaction_abort": [], "send_gate": [], "commit_outcome": [], "sos": {"add": nc.sos_add_op(), "remove": nc.sos_remove_op()},
           "sos_precondition": []}
    doc.update(over)
    return doc


def run_node_config(doc: dict) -> cv.Reporter:
    rep = cv.Reporter("node_config.json")
    cv.check_node_config(doc, rep)
    return rep


def gate_case(refusal, channel: int = 1) -> dict:
    node = {"channels": [{"index": 0, "role": "PRIMARY", "name": KEY.channel_name, "psk": KEY.channel_psk.hex()}]
            + [{"index": i, "role": "DISABLED"} for i in range(1, 8)]}
    return {"name": "g", "crew_key": RAW.hex(), "node": node, "refusal": refusal,
            "packet": {"portnum": 256, "to": "broadcast", "channel": channel}}


def sos_pre_case(precondition, channel_index: int = 1) -> dict:
    channels = [{"index": 0, "role": "PRIMARY"}] + [{"index": i, "role": "DISABLED"} for i in range(1, 8)]
    channels[channel_index] = {"index": channel_index, "role": "SECONDARY", "name": "LongFast", "psk": "01"}
    return {"name": "s", "crew_key": RAW.hex(), "node": {"channels": channels}, "precondition": precondition}


class NodeConfigCheckerTests(unittest.TestCase):
    def test_crew_channel_refusal_is_accepted(self) -> None:
        self.assertEqual(run_node_config(node_config_doc(send_gate=[gate_case("notCrewChannel")])).failures, [])

    def test_old_draft_5_answer_for_channel_1_fails(self) -> None:
        rep = run_node_config(node_config_doc(send_gate=[gate_case(None)]))
        self.assertTrue(any("refusal" in f for f in rep.failures), rep.failures)

    def test_unknown_refusal_is_a_format_error(self) -> None:
        rep = run_node_config(node_config_doc(send_gate=[gate_case("notTheCrewChannel")]))
        self.assertTrue(rep.failures)

    def test_sos_precondition_checked(self) -> None:
        self.assertEqual(run_node_config(node_config_doc(sos_precondition=[sos_pre_case("ok")])).failures, [])
        self.assertEqual(run_node_config(node_config_doc(
            sos_precondition=[sos_pre_case("extraChannelsPresent", 2)])).failures, [])
        for wrong in (sos_pre_case("extraChannelsPresent"), sos_pre_case("ok", 2), sos_pre_case("maybe")):
            self.assertTrue(run_node_config(node_config_doc(sos_precondition=[wrong])).failures, wrong)

    def test_sos_precondition_family_is_required(self) -> None:
        doc = node_config_doc()
        del doc["sos_precondition"]
        with self.assertRaises(cv.FormatError):  # main() reports it as a load failure
            run_node_config(doc)

    def test_sos_precondition_case_keys_are_exact(self) -> None:
        case = sos_pre_case("ok")
        case["extra"] = 1
        self.assertTrue(run_node_config(node_config_doc(sos_precondition=[case])).failures)


def restarting_gate_case(refusal, restarting=True) -> dict:
    case = gate_case(refusal, channel=0)
    case["packet"] = {"portnum": 6, "to": "own", "channel": 0}
    if restarting is not None:
        case["node_restarting"] = restarting
    return case


def abort_case(fail_at: int, outcome=None, **over) -> dict:
    """A crew-channel node that lacks the rest of the plan; `COMMIT_AT` is the commit's index (-1: the last write)."""
    node = {"channels": [{"index": 0, "role": "PRIMARY", "name": KEY.channel_name,
                          "psk": KEY.channel_psk.hex(), "has_module_settings": True, "position_precision": 32,
                          "uplink_enabled": False, "downlink_enabled": False}]}
    options = {"ble_pin": 104711}  # check-secrets: allow
    _, writes = nc.diff(KEY, options, node)
    fail_at = fail_at % len(writes)
    sent = writes[:fail_at + 1] + [{"op": "reboot", "seconds": 2}]
    case = {"name": "a", "crew_key": RAW.hex(), "options": options, "node": node, "fail_at": fail_at, "sent": sent}
    if outcome is not None:
        case["outcome"] = outcome
    case.update(over)
    return case


def commit_case(answer, lost, outcome, name="c") -> dict:
    return {"name": name, "answer": answer, "link_lost_at_ms": lost, "outcome": outcome}


class NodeRestartingCheckerTests(unittest.TestCase):
    def test_node_restarting_true_false_and_absent(self) -> None:
        for case in (restarting_gate_case("nodeRestarting", True), restarting_gate_case(None, False),
                     restarting_gate_case(None, None)):
            self.assertEqual(run_node_config(node_config_doc(send_gate=[case])).failures, [], case)

    def test_wrong_answers_fail(self) -> None:
        for case in (restarting_gate_case(None, True), restarting_gate_case("nodeRestarting", False),
                     restarting_gate_case("nodeRestarting", None)):
            self.assertTrue(run_node_config(node_config_doc(send_gate=[case])).failures, case)

    def test_node_restarting_must_be_a_bool(self) -> None:
        for bad in (1, 0, "true", None):
            case = restarting_gate_case("nodeRestarting", bad)
            self.assertTrue(run_node_config(node_config_doc(send_gate=[case])).failures, bad)

    def test_unknown_key_still_rejected(self) -> None:
        case = restarting_gate_case("nodeRestarting")
        case["extra"] = 1
        self.assertTrue(run_node_config(node_config_doc(send_gate=[case])).failures)


class TransactionAbortOutcomeCheckerTests(unittest.TestCase):
    def failures(self, *cases: dict) -> list:
        return run_node_config(node_config_doc(transaction_abort=list(cases))).failures

    def test_failed_commit_and_unknown_commit_have_the_same_sent(self) -> None:
        failed, unknown = abort_case(-1), abort_case(-1, "unknown", name="b")
        self.assertEqual(failed["sent"], unknown["sent"])
        self.assertEqual(self.failures(failed, unknown), [])

    def test_unknown_outcome_with_a_wrong_sent_fails(self) -> None:
        bad = abort_case(-1, "unknown")
        bad["sent"] = bad["sent"][:-1]
        self.assertTrue(self.failures(bad))

    def test_outcome_not_at_the_commit_is_invalid(self) -> None:
        for fail_at in (0, 1, -2):
            self.assertTrue(self.failures(abort_case(fail_at, "unknown")), fail_at)
            self.assertEqual(self.failures(abort_case(fail_at)), [], fail_at)

    def test_only_unknown_is_a_valid_outcome(self) -> None:
        for outcome in ("failed", "delivered", "Unknown", "", True):
            case = abort_case(-1)
            case["outcome"] = outcome
            self.assertTrue(self.failures(case), outcome)


class CommitOutcomeCheckerTests(unittest.TestCase):
    def failures(self, *cases: dict) -> list:
        return run_node_config(node_config_doc(commit_outcome=list(cases))).failures

    def test_correct_cases_pass(self) -> None:
        self.assertEqual(self.failures(
            commit_case({"at_ms": 10000, "res": 0}, None, "delivered", "a"),
            commit_case({"at_ms": 10001, "res": 0}, None, "unknown", "b"),
            commit_case({"at_ms": 5000, "res": 7}, None, "failed", "c"),
            commit_case(None, 300, "unknown", "d"),
            commit_case({"at_ms": 4000, "res": 0}, 4000, "delivered", "e"),
            commit_case({"at_ms": 4001, "res": 0}, 4000, "unknown", "f")), [])

    def test_wrong_outcome_fails(self) -> None:
        for case in (commit_case({"at_ms": 10001, "res": 0}, None, "delivered"),
                     commit_case({"at_ms": 5000, "res": 3}, None, "delivered"),
                     commit_case({"at_ms": 4001, "res": 0}, 4000, "delivered"),
                     commit_case(None, None, "failed")):
            self.assertTrue(self.failures(case), case)

    def test_malformed_cases_fail(self) -> None:
        for case in (commit_case({"at_ms": 1, "res": 0}, None, "maybe"),
                     commit_case({"at_ms": 1}, None, "unknown"),
                     commit_case({"at_ms": 1, "res": "0"}, None, "delivered"),
                     commit_case({"at_ms": 1, "res": 0}, "5", "delivered"),
                     {"name": "c", "answer": None, "outcome": "unknown"},
                     dict(commit_case(None, None, "unknown"), extra=1)):
            self.assertTrue(self.failures(case), case)

    def test_family_is_required(self) -> None:
        doc = node_config_doc()
        del doc["commit_outcome"]
        with self.assertRaises(cv.FormatError):
            run_node_config(doc)


class CaseNameTests(unittest.TestCase):
    def test_duplicate_name_in_one_group(self) -> None:
        rep = run_crew(crew_case("x"), crew_case("x"))
        self.assertTrue(any("unique" in f for f in rep.failures), rep.failures)

    def test_duplicate_name_across_groups(self) -> None:
        q = qr.encode_invite(KEY, "Crew")
        data = {"format": 1,
                "encode": [{"name": "same", "crew_key": RAW.hex(), "crew_name": "Crew", "qr": q}],
                "decode_ok": [{"name": "same", "qr": q, "crew_key": RAW.hex(), "key_id": KEY.key_id_hex,
                               "crew_name": "Crew"}],
                "decode_errors": []}
        rep = cv.Reporter("qr.json")
        cv.check_qr(data, rep)
        self.assertEqual(len([f for f in rep.failures if "unique" in f]), 1, rep.failures)

    def test_missing_or_non_string_name(self) -> None:
        for bad in ({}, {"name": 3}, {"name": ""}):
            case = crew_case()
            case.pop("name")
            case.update(bad)
            self.assertTrue(any("case name" in f for f in run_crew(case).failures), bad)

    def test_distinct_names_pass(self) -> None:
        self.assertEqual(run_crew(crew_case("a"), crew_case("b")).failures, [])


def run_channel(**groups) -> cv.Reporter:
    doc = {"format": 1, "hash": [], "key_hash": [], "cipher": [], "data": [], "select": []}
    doc.update(groups)
    rep = cv.Reporter("channel.json")
    cv.check_channel(doc, rep)
    return rep


class ChannelCheckerTests(unittest.TestCase):
    def test_hash_and_key_hash(self) -> None:
        good = [{"name": "lf", "channel_name": "LongFast", "psk": "d4f1bb3a20290759f0bcffabcf4e6901", "hash": 8}]
        self.assertEqual(run_channel(hash=good).failures, [])
        self.assertTrue(run_channel(hash=[dict(good[0], hash=9)]).failures)
        kh = {"name": "k", "key": RAW.hex(), "key_id": KEY.key_id_hex, "channel_name": KEY.channel_name,
              "hash": chan.key_channel_hash(KEY)}
        self.assertEqual(run_channel(key_hash=[kh]).failures, [])
        self.assertTrue(run_channel(key_hash=[dict(kh, hash=(kh["hash"] + 1) % 256)]).failures)

    def test_cipher(self) -> None:
        ct = chan.ctr_crypt(KEY.channel_psk, 7, 8, b"abc")
        case = {"name": "c", "psk": KEY.channel_psk.hex(), "packet_id": 7, "from_node": 8,
                "plaintext": b"abc".hex(), "ciphertext": ct.hex()}
        self.assertEqual(run_channel(cipher=[case]).failures, [])
        self.assertTrue(run_channel(cipher=[dict(case, packet_id=8)]).failures)

    def test_data_forms(self) -> None:
        ok = {"name": "d", "plaintext": "0801", "valid": True, "portnum": 1, "payload": ""}
        self.assertEqual(run_channel(data=[ok]).failures, [])
        big = {"name": "b", "plaintext": "08ffffffffffffffffff01",
               "valid": True, "portnum": "ffffffffffffffff", "payload": ""}
        self.assertEqual(run_channel(data=[big]).failures, [])
        self.assertTrue(run_channel(data=[dict(big, portnum=2 ** 64 - 1)]).failures)  # must be hex from 2^53
        self.assertEqual(run_channel(data=[{"name": "i", "plaintext": "", "valid": False}]).failures, [])
        self.assertTrue(run_channel(data=[{"name": "i", "plaintext": "0801", "valid": False}]).failures)
        self.assertTrue(run_channel(data=[{"name": "i", "plaintext": "0801", "valid": True, "portnum": 1}]).failures)

    def test_select_ok_and_errors(self) -> None:
        other = CrewKey(bytes([9]) * 32)
        plain = bytes.fromhex("0801")
        enc = chan.ctr_crypt(KEY.channel_psk, 5, 100, plain)
        pkt = {"from_node": 100, "packet_id": 5, "channel": chan.key_channel_hash(KEY), "encrypted": enc.hex()}
        ring = [{"owner": "ann", "key": RAW.hex()}, {"owner": "bob", "key": other.key_bytes.hex()}]
        ok = {"name": "s", "keyring": ring, "registry": [{"node_num": 100, "owner": "ann"}], "packet": pkt,
              "result": "ok", "owner": "ann", "plaintext": plain.hex()}
        self.assertEqual(run_channel(select=[ok]).failures, [])
        self.assertTrue(run_channel(select=[dict(ok, owner="bob")]).failures)
        unbound = dict(ok, registry=[], result="unboundNode")
        del unbound["owner"], unbound["plaintext"]
        self.assertEqual(run_channel(select=[unbound]).failures, [])
        self.assertTrue(run_channel(select=[dict(unbound, result="noKey")]).failures)
        self.assertTrue(run_channel(select=[dict(ok, result="ok", keyring=ring + [ring[0]])]).failures)  # owners unique

    def test_keyring_orders(self) -> None:
        self.assertEqual(len(cv.keyring_orders([1, 2, 3])), 6)
        orders = cv.keyring_orders(list(range(8)))
        self.assertIn(list(reversed(range(8))), orders)


def keyed_step(role, key_id, msg_id, expect, size, sent=1_800_000_000_000,
               now=1_800_000_000_000, from_node=1) -> dict:
    return {"role": role, "key_id": key_id, "from_node": from_node, "msg_id": f"{msg_id:016x}",
            "sent_at_ms": sent, "now_ms": now, "expect": expect, "expect_size": size}


def run_keyed(*scenarios: dict) -> cv.Reporter:
    doc = {"format": 1, "max_age_ms": 86_400_000, "max_future_ms": 600_000, "scenarios": list(scenarios)}
    rep = cv.Reporter("replay_keyed.json")
    cv.check_replay_keyed(doc, rep)
    return rep


class ReplayKeyedCheckerTests(unittest.TestCase):
    def scenario(self, steps, capacity=10, name="k") -> dict:
        return {"name": name, "capacity": capacity, "steps": steps}

    def good_steps(self) -> list:
        return [keyed_step("personal", "0a0b0c0d", 5, "accept", 1),
                keyed_step("personal", "01020304", 5, "accept", 2),
                keyed_step("personal", "0a0b0c0d", 5, "duplicate", 2),
                keyed_step("crew", "0a0b0c0d", 5, "accept", 3)]

    def test_correct_scenario_passes(self) -> None:
        rep = run_keyed(self.scenario(self.good_steps()))
        self.assertEqual(rep.failures, [])
        self.assertEqual(rep.groups.get("scenarios"), 1)

    def test_wrong_verdict_and_size_fail(self) -> None:
        for idx, field, value in ((1, "expect", "duplicate"), (2, "expect", "accept"), (3, "expect_size", 2)):
            steps = self.good_steps()
            steps[idx][field] = value
            self.assertTrue(run_keyed(self.scenario(steps)).failures, (idx, field))

    def test_eviction_across_keys(self) -> None:
        a, b = "0a0b0c0d", "01020304"
        steps = [keyed_step("personal", a, 1, "accept", 1, sent=1_800_000_000_001),
                 keyed_step("personal", b, 1, "accept", 2, sent=1_800_000_000_002),
                 keyed_step("personal", b, 2, "accept", 2, sent=1_800_000_000_003),
                 keyed_step("personal", a, 1, "accept", 2, sent=1_800_000_000_001)]
        self.assertEqual(run_keyed(self.scenario(steps, capacity=2)).failures, [])

    def test_malformed_steps_fail(self) -> None:
        for over in ({"role": "friend"}, {"role": 1}, {"key_id": "0A0B0C0D"}, {"key_id": "0a0b0c"}, {"key_id": 5}):
            steps = self.good_steps()
            steps[0].update(over)
            self.assertTrue(run_keyed(self.scenario(steps)).failures, over)
        for drop in ("role", "key_id"):
            steps = self.good_steps()
            del steps[0][drop]
            self.assertTrue(run_keyed(self.scenario(steps)).failures, drop)
        steps = self.good_steps()
        steps[0]["extra"] = 1
        self.assertTrue(run_keyed(self.scenario(steps)).failures)

    def test_constants_checked(self) -> None:
        doc = {"format": 1, "max_age_ms": 1, "max_future_ms": 600_000, "scenarios": []}
        rep = cv.Reporter("replay_keyed.json")
        cv.check_replay_keyed(doc, rep)
        self.assertTrue(rep.failures)

    def test_registered_with_a_floor_of_ten_scenarios(self) -> None:
        self.assertIn("replay_keyed.json", cv.FILES)
        self.assertIs(cv.CHECKERS["replay_keyed.json"], cv.check_replay_keyed)
        self.assertEqual(cv.MINIMUMS["replay_keyed.json"], {"scenarios": 10})


class PersonCheckerTests(unittest.TestCase):
    def test_all_groups(self) -> None:
        inv = friend.encode_invite(KEY, "ann", "Ann")
        doc = {"format": 1,
               "encode": [{"name": "e", "key": RAW.hex(), "uid": "ann", "display_name": "Ann", "invite": inv}],
               "decode_ok": [{"name": "d", "invite": inv, "key": RAW.hex(), "key_id": KEY.key_id_hex,
                              "uid": "ann", "display_name": "Ann"}],
               "decode_errors": [{"name": "x", "invite": inv.replace("friend", "join"), "expect_error": "badScheme"}]}
        rep = cv.Reporter("person.json")
        cv.check_person(doc, rep)
        self.assertEqual(rep.failures, [])
        doc["decode_errors"][0]["expect_error"] = "malformed"
        rep = cv.Reporter("person.json")
        cv.check_person(doc, rep)
        self.assertTrue(rep.failures)


class JsonBomTests(unittest.TestCase):
    """Spec 10: a leading U+FEFF in a JSON string is data and must survive parsing."""

    def test_parser_keeps_leading_feff(self) -> None:
        for text in ('{"s": "\ufeffCrew"}', '{"s": "\\ufeffCrew"}'):
            self.assertEqual(json.loads(text)["s"], "\ufeffCrew")

    def test_qr_name_with_leading_feff_round_trips_through_checker(self) -> None:
        q = qr.encode_invite(KEY, "\ufeffCrew")
        self.assertIn("n=%EF%BB%BFCrew", q)
        raw_json = json.dumps({"format": 1,
                               "encode": [{"name": "e", "crew_key": RAW.hex(), "crew_name": "\ufeffCrew", "qr": q}],
                               "decode_ok": [{"name": "d", "qr": q, "crew_key": RAW.hex(),
                                              "key_id": KEY.key_id_hex, "crew_name": "\ufeffCrew"}],
                               "decode_errors": []}, ensure_ascii=False)
        rep = cv.Reporter("qr.json")
        cv.check_qr(json.loads(raw_json), rep)
        self.assertEqual(rep.failures, [])
        rep = cv.Reporter("qr.json")
        cv.check_qr(json.loads(raw_json.replace("\ufeff", "")), rep)
        self.assertTrue(rep.failures)  # the BOM is significant


if __name__ == "__main__":
    unittest.main()
