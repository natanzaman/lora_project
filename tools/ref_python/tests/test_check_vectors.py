import json
import unittest

import check_vectors as cv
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
