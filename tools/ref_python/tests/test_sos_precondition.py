"""Spec 13.6 step 1: the SOS precondition on a complete dump. Fake keys only."""

import copy
import unittest

from festy_mesh import node_config as nc

OK, EXTRA = "ok", "extraChannelsPresent"
DEFAULT_KEY_16 = "d4f1bb3a20290759f0bcffabcf4e6901"  # the public expanded default key


def sos(index: int = 1, **over) -> dict:
    """The exact channel step 2 writes; a None override drops the key (protobuf default)."""
    ch = {"index": index, "role": "SECONDARY", "name": "LongFast", "psk": "01", "has_module_settings": True,
          "position_precision": 0, "uplink_enabled": False, "downlink_enabled": False}
    ch.update(over)
    return {k: v for k, v in ch.items() if v is not None}


def node_of(*channels: dict, slot0: dict | None = None) -> dict:
    """All 8 slots: the given channels at their indices, the rest DISABLED."""
    have = {c["index"]: c for c in channels}
    have.setdefault(0, slot0 or {"index": 0, "role": "PRIMARY", "name": "", "psk": "01"})
    return {"channels": [have.get(i, {"index": i, "role": "DISABLED"}) for i in range(8)]}


class SosPreconditionTests(unittest.TestCase):
    def test_no_enabled_extra_channel_is_ok(self) -> None:
        self.assertEqual(nc.sos_precondition(node_of()), OK)

    def test_sos_channel_alone_at_1_is_ok(self) -> None:
        self.assertEqual(nc.sos_precondition(node_of(sos())), OK)

    def test_crew_match_is_irrelevant(self) -> None:
        crew_slot0 = {"index": 0, "role": "PRIMARY", "name": "fm00000001", "psk": "aa" * 32}
        for slot0 in (crew_slot0, {"index": 0, "role": "DISABLED"}, {"index": 0, "role": "SECONDARY"}):
            self.assertEqual(nc.sos_precondition(node_of(sos(), slot0=slot0)), OK)
            self.assertEqual(nc.sos_precondition(node_of(slot0=slot0)), OK)
            self.assertEqual(nc.sos_precondition(node_of(sos(2), slot0=slot0)), EXTRA)

    def test_each_field_of_the_sos_channel_different(self) -> None:
        refused = {"name case": sos(name="longfast"), "name extra char": sos(name="LongFast2"),
                   "name trailing space": sos(name="LongFast "), "name trailing NUL": sos(name="LongFast\0"),
                   "name empty": sos(name=""), "name absent": sos(name=None),
                   "psk empty": sos(psk=""), "psk absent": sos(psk=None),
                   "psk 16-byte default key": sos(psk=DEFAULT_KEY_16), "psk 2 bytes": sos(psk="0100"),
                   "psk other byte": sos(psk="02"), "role PRIMARY": sos(role="PRIMARY"),
                   "precision 32": sos(position_precision=32), "precision 13": sos(position_precision=13)}
        for label, ch in refused.items():
            self.assertEqual(nc.sos_precondition(node_of(ch)), EXTRA, label)

    def test_fields_that_do_not_count(self) -> None:
        ignored = {"uplink": sos(uplink_enabled=True), "downlink": sos(downlink_enabled=True),
                   "flags absent": sos(uplink_enabled=None, downlink_enabled=None),
                   "precision absent with module settings": sos(position_precision=None),
                   "no module settings": sos(has_module_settings=False, position_precision=None),
                   "no module settings, stale precision 32": sos(has_module_settings=False, position_precision=32),
                   "module settings flag absent, stale precision": sos(has_module_settings=None, position_precision=32)}
        for label, ch in ignored.items():
            self.assertEqual(nc.sos_precondition(node_of(ch)), OK, label)

    def test_a_disabled_channel_is_not_enabled_whatever_it_holds(self) -> None:
        self.assertEqual(nc.sos_precondition(node_of(sos(role="DISABLED"))), OK)
        self.assertEqual(nc.sos_precondition(node_of(sos(role=None))), OK)
        self.assertEqual(nc.sos_precondition(node_of(sos(role="DISABLED", position_precision=32, psk="02"))), OK)

    def test_sos_channel_elsewhere_than_index_1_is_refused(self) -> None:
        for index in range(2, 8):
            self.assertEqual(nc.sos_precondition(node_of(sos(index))), EXTRA, index)

    def test_sos_channel_plus_any_other_enabled_channel_is_refused(self) -> None:
        for index in range(2, 8):
            for other in ({"index": index, "role": "SECONDARY"}, sos(index), {"index": index, "role": "PRIMARY"}):
                self.assertEqual(nc.sos_precondition(node_of(sos(), other)), EXTRA, (index, other))
        # a disabled slot holding SOS values next to the real one does not count
        self.assertEqual(nc.sos_precondition(node_of(sos(), sos(2, role="DISABLED"))), OK)

    def test_other_channel_at_index_1_is_refused(self) -> None:
        for ch in ({"index": 1, "role": "SECONDARY"}, sos(name="private", psk="aa" * 16), sos(role="PRIMARY")):
            self.assertEqual(nc.sos_precondition(node_of(ch)), EXTRA)

    def test_order_of_entries_does_not_matter(self) -> None:
        node = node_of(sos())
        node["channels"].reverse()
        self.assertEqual(nc.sos_precondition(node), OK)

    def test_incomplete_or_malformed_dump_is_not_a_case(self) -> None:
        node = node_of(sos())
        node["channels"] = [c for c in node["channels"] if c["index"] != 3]
        with self.assertRaises(ValueError):
            nc.sos_precondition(node)
        with self.assertRaises(ValueError):
            nc.sos_precondition({})
        with self.assertRaises(ValueError):
            nc.sos_precondition({"channels": node_of()["channels"] + [{"index": 1}]})
        with self.assertRaises(TypeError):
            nc.sos_precondition([])

    def test_does_not_mutate_its_input(self) -> None:
        node = node_of(sos(), sos(3))
        before = copy.deepcopy(node)
        nc.sos_precondition(node)
        self.assertEqual(node, before)

    def test_exception_matches_the_sos_add_operation(self) -> None:
        # what step 2 writes must pass step 1 of the next SOS once the node holds it
        op = nc.sos_add_op()
        ch = {k: v for k, v in op.items() if k != "op"}
        ch["has_module_settings"] = True
        self.assertEqual(nc.sos_precondition(node_of(ch)), OK)


if __name__ == "__main__":
    unittest.main()
