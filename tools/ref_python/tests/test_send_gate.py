"""Spec 13.5: the send gate, the crew-channel rule (Draft 6) and the direct-packet rule. Fake keys only."""

import copy
import hashlib
import unittest

from festy_mesh import node_config as nc
from festy_mesh.crew import CrewKey

KEY = CrewKey(hashlib.sha256(b"send-gate-unit-test").digest())
OTHER = CrewKey(hashlib.sha256(b"send-gate-other-crew").digest())
NOT_CONFIGURED = "notConfiguredForCrew"
EXTRA = "extraChannelEnabled"
NOT_CREW_CHANNEL = "notCrewChannel"
PRIVATE_APP, TEXT, POSITION, ADMIN = 256, 1, 3, 6


def slot(index: int, role: str = "DISABLED", **fields) -> dict:
    return {"index": index, "role": role, **fields}


def node_of(channel0: dict, **enabled: str) -> dict:
    """All 8 slots: channel0 at 0, enabled={"1": role} for extras, the rest DISABLED."""
    return {"channels": [channel0] + [slot(i, enabled.get(str(i), "DISABLED")) for i in range(1, 8)]}


def crew_slot0(key: CrewKey = KEY, role: str = "PRIMARY") -> dict:
    return slot(0, role, name=key.channel_name, psk=key.channel_psk.hex())


def pkt(portnum: int, to: str, channel: int = 0) -> dict:
    return {"portnum": portnum, "to": to, "channel": channel}


def gate(node: dict, packet: dict, key: CrewKey = KEY):
    return nc.send_gate(key, node, packet)


class SendGateTests(unittest.TestCase):
    def test_crew_node_allows_everything_without_extra_channels(self) -> None:
        node = node_of(crew_slot0())
        for packet in (pkt(PRIVATE_APP, "broadcast"), pkt(PRIVATE_APP, "other"),
                       pkt(PRIVATE_APP, "own"), pkt(POSITION, "other"), pkt(TEXT, "other"),
                       pkt(TEXT, "broadcast", 1), pkt(ADMIN, "own")):
            self.assertIsNone(gate(node, packet), packet)

    def test_foreign_nodes_gate_private_app_and_direct_packets(self) -> None:
        nodes = {"factory": node_of(slot(0, "PRIMARY", psk="01")),
                 "other crew": node_of(crew_slot0(OTHER)),
                 "empty": node_of(slot(0)),
                 "no channels at all": {}}
        for label, node in nodes.items():
            for packet in (pkt(PRIVATE_APP, "broadcast"), pkt(PRIVATE_APP, "broadcast", 1), pkt(PRIVATE_APP, "other"),
                           pkt(PRIVATE_APP, "own"), pkt(POSITION, "other"), pkt(TEXT, "other")):
                self.assertEqual(gate(node, packet), NOT_CONFIGURED, (label, packet))
            # not gated: admin to the own node and the SOS text (a TEXT_MESSAGE_APP broadcast)
            for packet in (pkt(ADMIN, "own"), pkt(TEXT, "broadcast", 1), pkt(TEXT, "own")):
                self.assertIsNone(gate(node, packet), (label, packet))

    def test_private_app_to_own_node_is_gated_but_admin_is_not(self) -> None:
        node = node_of(slot(0, "PRIMARY", psk="01"))
        self.assertEqual(gate(node, pkt(PRIVATE_APP, "own")), NOT_CONFIGURED)
        self.assertIsNone(gate(node, pkt(ADMIN, "own")))

    def test_slot_0_role_must_be_primary(self) -> None:
        # N12: this crew's name and PSK are not enough
        for role in ("DISABLED", "SECONDARY"):
            node = node_of(crew_slot0(role=role))
            self.assertEqual(gate(node, pkt(PRIVATE_APP, "broadcast")), NOT_CONFIGURED, role)
            self.assertEqual(gate(node, pkt(POSITION, "other")), NOT_CONFIGURED, role)
        node = node_of(crew_slot0())
        del node["channels"][0]["role"]  # no role is DISABLED
        self.assertEqual(gate(node, pkt(PRIVATE_APP, "broadcast")), NOT_CONFIGURED)

    def test_name_and_psk_must_both_match(self) -> None:
        wrong_name = node_of({**crew_slot0(), "name": OTHER.channel_name})
        wrong_psk = node_of({**crew_slot0(), "psk": OTHER.channel_psk.hex()})
        no_psk = node_of(slot(0, "PRIMARY", name=KEY.channel_name))
        for node in (wrong_name, wrong_psk, no_psk):
            self.assertEqual(gate(node, pkt(PRIVATE_APP, "broadcast")), NOT_CONFIGURED)

    def test_other_slot_0_settings_do_not_count(self) -> None:
        node = node_of({**crew_slot0(), "uplink_enabled": True, "position_precision": 13,
                        "has_module_settings": False})
        self.assertIsNone(gate(node, pkt(PRIVATE_APP, "broadcast")))

    def test_slot_0_missing_never_matches(self) -> None:
        node = {"channels": [slot(i) for i in range(1, 8)]}
        self.assertEqual(gate(node, pkt(PRIVATE_APP, "broadcast")), NOT_CONFIGURED)


class CrewChannelRuleTests(unittest.TestCase):
    """Draft 6: a PRIVATE_APP packet on a channel other than 0 needs the crew match to fail first."""

    def test_private_app_only_on_channel_0_of_a_crew_node(self) -> None:
        node = node_of(crew_slot0())
        for to in ("broadcast", "own", "other"):
            self.assertIsNone(gate(node, pkt(PRIVATE_APP, to, 0)), to)
            for channel in (1, 2, 7):
                self.assertEqual(gate(node, pkt(PRIVATE_APP, to, channel)), NOT_CREW_CHANNEL, (to, channel))

    def test_crew_channel_rule_beats_the_direct_packet_rule(self) -> None:
        node = node_of(crew_slot0(), **{"1": "SECONDARY"})
        self.assertEqual(gate(node, pkt(PRIVATE_APP, "other", 1)), NOT_CREW_CHANNEL)
        self.assertEqual(gate(node, pkt(PRIVATE_APP, "other", 7)), NOT_CREW_CHANNEL)
        # on channel 0 the direct-packet rule is what refuses
        self.assertEqual(gate(node, pkt(PRIVATE_APP, "other", 0)), EXTRA)
        # a slot the dump did not carry counts as enabled, and the crew-channel rule still wins
        gap = node_of(crew_slot0())
        gap["channels"] = [c for c in gap["channels"] if c["index"] != 3]
        self.assertEqual(gate(gap, pkt(PRIVATE_APP, "other", 1)), NOT_CREW_CHANNEL)
        self.assertEqual(gate(gap, pkt(PRIVATE_APP, "other", 0)), EXTRA)

    def test_send_gate_beats_the_crew_channel_rule(self) -> None:
        nodes = (node_of(slot(0, "PRIMARY", psk="01")), node_of(crew_slot0(OTHER)),
                 node_of(crew_slot0(role="SECONDARY")), node_of(slot(0)), {},
                 node_of(slot(0, "PRIMARY", psk="01"), **{"1": "SECONDARY"}))
        for node in nodes:
            for to in ("broadcast", "own", "other"):
                self.assertEqual(gate(node, pkt(PRIVATE_APP, to, 1)), NOT_CONFIGURED, (node, to))

    def test_other_ports_are_not_covered_by_the_crew_channel_rule(self) -> None:
        node = node_of(crew_slot0())
        for packet in (pkt(POSITION, "broadcast", 1), pkt(ADMIN, "own", 1), pkt(TEXT, "other", 1),
                       pkt(TEXT, "broadcast", 1), pkt(255, "broadcast", 1), pkt(257, "broadcast", 1)):
            self.assertIsNone(gate(node, packet), packet)
        with_extra = node_of(crew_slot0(), **{"1": "SECONDARY"})
        self.assertIsNone(gate(with_extra, pkt(TEXT, "broadcast", 1)))
        self.assertEqual(gate(with_extra, pkt(TEXT, "other", 1)), EXTRA)
        self.assertEqual(gate(with_extra, pkt(POSITION, "other", 1)), EXTRA)

    def test_another_crews_key_is_judged_on_its_own_match(self) -> None:
        node = node_of(crew_slot0(OTHER))
        self.assertEqual(gate(node, pkt(PRIVATE_APP, "broadcast", 1), key=OTHER), NOT_CREW_CHANNEL)
        self.assertEqual(gate(node, pkt(PRIVATE_APP, "broadcast", 1), key=KEY), NOT_CONFIGURED)


class DirectPacketRuleTests(unittest.TestCase):
    def test_enabled_extra_channel_refuses_direct_packets_on_a_crew_node(self) -> None:
        for index in range(1, 8):
            for role in ("PRIMARY", "SECONDARY"):
                node = node_of(crew_slot0(), **{str(index): role})
                for packet in (pkt(PRIVATE_APP, "other"), pkt(POSITION, "other"), pkt(TEXT, "other")):
                    self.assertEqual(gate(node, packet), EXTRA, (index, role, packet))

    def test_extra_channel_does_not_touch_non_direct_packets(self) -> None:
        node = node_of(crew_slot0(), **{"1": "SECONDARY"})
        for packet in (pkt(PRIVATE_APP, "broadcast"), pkt(PRIVATE_APP, "own"), pkt(TEXT, "broadcast", 1),
                       pkt(ADMIN, "own")):
            self.assertIsNone(gate(node, packet), packet)
        # PRIVATE_APP on channel 1 is the crew-channel rule's, not a pass
        self.assertEqual(gate(node, pkt(PRIVATE_APP, "broadcast", 1)), NOT_CREW_CHANNEL)

    def test_send_gate_is_checked_before_the_direct_packet_rule(self) -> None:
        node = node_of(slot(0, "PRIMARY", psk="01"), **{"1": "SECONDARY"})
        self.assertEqual(gate(node, pkt(TEXT, "other")), NOT_CONFIGURED)
        self.assertEqual(gate(node, pkt(PRIVATE_APP, "other")), NOT_CONFIGURED)
        # slot 0 DISABLED with this crew's name and PSK and an extra channel: still the gate
        node = node_of(crew_slot0(role="DISABLED"), **{"2": "SECONDARY"})
        self.assertEqual(gate(node, pkt(POSITION, "other")), NOT_CONFIGURED)

    def test_foreign_node_with_extra_channel_still_allows_the_sos_text(self) -> None:
        node = node_of(slot(0, "PRIMARY", psk="01"), **{"1": "SECONDARY"})
        self.assertIsNone(gate(node, pkt(TEXT, "broadcast", 1)))

    def test_missing_slot_counts_as_enabled_for_direct_packets(self) -> None:
        for missing in range(1, 8):
            node = node_of(crew_slot0())
            node["channels"] = [c for c in node["channels"] if c["index"] != missing]
            self.assertEqual(gate(node, pkt(TEXT, "other")), EXTRA, missing)
            # a slot the dump lacks does not affect packets that are not direct
            self.assertIsNone(gate(node, pkt(PRIVATE_APP, "broadcast")), missing)

    def test_only_channels_slot_0_present_counts_every_other_slot_as_missing(self) -> None:
        self.assertEqual(gate({"channels": [crew_slot0()]}, pkt(TEXT, "other")), EXTRA)

    def test_missing_slot_is_disabled_for_the_diff_and_the_connect_guard(self) -> None:
        # the two readings differ on purpose: removals only target present, enabled slots
        node = {"channels": [crew_slot0()]}
        self.assertEqual(nc.connect_guard_writes(KEY, node), (True, []))

    def test_present_slot_without_role_is_disabled(self) -> None:
        node = node_of(crew_slot0())
        node["channels"][3] = {"index": 3}
        self.assertIsNone(gate(node, pkt(TEXT, "other")))


class InputValidationTests(unittest.TestCase):
    def test_bad_packets_are_rejected(self) -> None:
        node = node_of(crew_slot0())
        bad = (pkt(TEXT, "Broadcast"), pkt(TEXT, "everyone"), pkt(TEXT, None), pkt(TEXT, 1),
               pkt(True, "other"), pkt("1", "other"), pkt(-1, "other"), pkt(2 ** 32, "other"), pkt(1.0, "other"),
               pkt(TEXT, "other", 8), pkt(TEXT, "other", -1), pkt(TEXT, "other", True), pkt(TEXT, "other", "0"),
               {"portnum": 1, "to": "other"}, {"portnum": 1, "to": "other", "channel": 0, "want_ack": True},
               {})
        for packet in bad:
            with self.assertRaises(ValueError, msg=packet):
                gate(node, packet)

    def test_bad_containers_are_rejected(self) -> None:
        with self.assertRaises(TypeError):
            nc.send_gate(KEY, [], pkt(TEXT, "other"))
        with self.assertRaises(TypeError):
            nc.send_gate(KEY, node_of(crew_slot0()), [TEXT, "other", 0])

    def test_malformed_channels_are_rejected(self) -> None:
        for channels in ([{"index": 0}, {"index": 0}], [{"index": 8}], [{"role": "PRIMARY"}], "x"):
            with self.assertRaises(ValueError):
                gate({"channels": channels}, pkt(TEXT, "other"))

    def test_gate_does_not_mutate_its_input(self) -> None:
        node = node_of(crew_slot0(), **{"1": "SECONDARY"})
        before = copy.deepcopy(node)
        gate(node, pkt(TEXT, "other"))
        self.assertEqual(node, before)


def restarting(node: dict, packet: dict, key: CrewKey = KEY):
    return nc.send_gate(key, node, packet, node_restarting=True)


class NodeRestartingTests(unittest.TestCase):
    """Draft 7: nodeRestarting refuses every packet, but is checked last."""

    ALL_PACKETS = (pkt(PRIVATE_APP, "broadcast"), pkt(PRIVATE_APP, "own"), pkt(PRIVATE_APP, "other"),
                   pkt(PRIVATE_APP, "broadcast", 1), pkt(TEXT, "broadcast", 1), pkt(TEXT, "broadcast"),
                   pkt(TEXT, "other"), pkt(POSITION, "other"), pkt(ADMIN, "own"), pkt(255, "broadcast", 7))

    def test_default_and_false_change_nothing(self) -> None:
        nodes = (node_of(crew_slot0()), node_of(crew_slot0(), **{"1": "SECONDARY"}), node_of(crew_slot0(OTHER)), {})
        for node in nodes:
            for packet in self.ALL_PACKETS:
                plain = gate(node, packet)
                self.assertEqual(nc.send_gate(KEY, node, packet, False), plain, packet)
                self.assertEqual(nc.send_gate(KEY, node, packet, node_restarting=False), plain, packet)

    def test_exempt_packets_are_refused_while_restarting(self) -> None:
        for node in (node_of(crew_slot0()), node_of(slot(0, "PRIMARY", psk="01")), {}):
            for packet in (pkt(ADMIN, "own"), pkt(TEXT, "broadcast", 1), pkt(TEXT, "own")):
                self.assertIsNone(gate(node, packet))
                self.assertEqual(restarting(node, packet), "nodeRestarting", (node, packet))
        crew = node_of(crew_slot0())
        for packet in (pkt(PRIVATE_APP, "broadcast"), pkt(PRIVATE_APP, "own"), pkt(POSITION, "other")):
            self.assertIsNone(gate(crew, packet))
            self.assertEqual(restarting(crew, packet), "nodeRestarting", packet)

    def test_other_reasons_come_first(self) -> None:
        crew, foreign = node_of(crew_slot0()), node_of(crew_slot0(OTHER))
        sos = node_of(crew_slot0(), **{"1": "SECONDARY"})
        self.assertEqual(restarting(foreign, pkt(PRIVATE_APP, "broadcast")), NOT_CONFIGURED)
        self.assertEqual(restarting(foreign, pkt(TEXT, "other")), NOT_CONFIGURED)
        self.assertEqual(restarting({}, pkt(POSITION, "other")), NOT_CONFIGURED)
        self.assertEqual(restarting(crew, pkt(PRIVATE_APP, "broadcast", 1)), NOT_CREW_CHANNEL)
        self.assertEqual(restarting(sos, pkt(PRIVATE_APP, "other", 1)), NOT_CREW_CHANNEL)
        self.assertEqual(restarting(sos, pkt(POSITION, "other")), EXTRA)
        self.assertEqual(restarting(sos, pkt(TEXT, "broadcast", 1)), "nodeRestarting")

    def test_missing_slot_counts_as_enabled_for_direct_packets(self) -> None:
        node = {"channels": [crew_slot0()] + [slot(i) for i in (1, 2, 4, 5, 6, 7)]}
        self.assertEqual(restarting(node, pkt(POSITION, "other")), EXTRA)
        self.assertEqual(restarting(node, pkt(POSITION, "broadcast")), "nodeRestarting")

    def test_flag_must_be_a_bool(self) -> None:
        for bad in (1, 0, None, "true"):
            with self.assertRaises(TypeError, msg=bad):
                nc.send_gate(KEY, node_of(crew_slot0()), pkt(TEXT, "own"), bad)


if __name__ == "__main__":
    unittest.main()
