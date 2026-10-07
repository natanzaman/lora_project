import copy
import hashlib
import unittest

from festy_mesh import node_config as nc
from festy_mesh.crew import CrewKey

KEY = CrewKey(hashlib.sha256(b"node-config-unit-test").digest())
OTHER = CrewKey(bytes(range(32)))
LOW = 10 ** 5
HIGH = 10 ** 6 - 1
GOOD_PIN = LOW + 4711
DEV_KEEP_PIN = {"development_keep_node_pin": True}


def owner(long_name, short_name) -> dict:
    return {"owner_long_name": long_name, "owner_short_name": short_name}


def error_of(options: dict) -> str | None:
    try:
        nc.build_plan(KEY, options)
    except nc.NodeConfigError as e:
        return e.code
    return None


def apply(node: dict, writes: list[dict]) -> dict:
    """Simulated node: set_channel replaces the slot, section writes overwrite their fields."""
    state = copy.deepcopy(node)
    for op in writes:
        if op["op"] == "set_channel":
            slot = {k: v for k, v in op.items() if k != "op"}
            slot["has_module_settings"] = "position_precision" in slot
            state["channels"] = [c for c in state.get("channels", []) if c["index"] != op["index"]] + [slot]
        elif op["op"] == "set_config":
            state.setdefault("config", {}).setdefault(op["section"], {}).update(op["fields"])
        elif op["op"] == "set_module_config":
            state.setdefault("module_config", {}).setdefault(op["section"], {}).update(op["fields"])
        elif op["op"] == "set_owner":
            state.setdefault("owner", {}).update(op["fields"])
    return state


def configured(key: CrewKey = KEY, **extra) -> dict:
    """A node already holding the whole plan (no PIN, no owner)."""
    node = apply({}, [op for op in nc.build_plan(key, DEV_KEEP_PIN) if op["op"] != "remove_channels_above"])
    node.update(extra)
    return node


class PinTests(unittest.TestCase):
    def test_bounds(self) -> None:
        self.assertEqual(error_of({}), "missingPin")
        self.assertIsNone(error_of(DEV_KEEP_PIN))
        self.assertEqual(error_of({"ble_pin": LOW - 1}), "badPin")
        self.assertIsNone(error_of({"ble_pin": LOW}))
        self.assertEqual(error_of({"ble_pin": 123456}), "badPin")  # check-secrets: allow
        self.assertEqual(error_of({"ble_pin": 123456, **DEV_KEEP_PIN}), "badPin")  # check-secrets: allow
        self.assertIsNone(error_of({"ble_pin": 123457}))  # check-secrets: allow
        self.assertIsNone(error_of({"ble_pin": HIGH}))
        self.assertEqual(error_of({"ble_pin": HIGH + 1}), "badPin")

    def test_non_integers_rejected(self) -> None:
        for bad in (True, False, float(GOOD_PIN), str(GOOD_PIN), [GOOD_PIN]):
            self.assertEqual(error_of({"ble_pin": bad}), "badPin", bad)

    def test_requested_pin_edges(self) -> None:
        checks = [
            ({"ble_pin": 99999}, "badPin"),
            ({"ble_pin": 100000}, None),  # check-secrets: allow
            ({"ble_pin": 123455}, None),  # check-secrets: allow
            ({"ble_pin": 123456}, "badPin"),  # check-secrets: allow
            ({"ble_pin": 123457}, None),  # check-secrets: allow
            ({"ble_pin": 999999}, None),  # check-secrets: allow
            ({"ble_pin": 1000000}, "badPin"),
        ]
        for options, expected in checks:
            self.assertEqual(error_of(options), expected, options)

    def test_missing_pin_with_and_without_development_option(self) -> None:
        self.assertEqual(error_of({}), "missingPin")
        self.assertEqual(error_of({"ble_pin": None}), "missingPin")
        self.assertIsNone(error_of(DEV_KEEP_PIN))
        self.assertIsNone(error_of({"ble_pin": None, **DEV_KEEP_PIN}))

    def test_pin_checked_before_owner(self) -> None:
        self.assertEqual(error_of({"ble_pin": 7, "owner_long_name": "A"}), "badPin")
        self.assertEqual(error_of({"ble_pin": 7, **owner("", "")}), "badPin")

    def test_none_counts_as_absent(self) -> None:
        self.assertEqual(nc.build_plan(KEY, {"ble_pin": None, **DEV_KEEP_PIN}), nc.build_plan(KEY, DEV_KEEP_PIN))

    def test_unknown_option_is_not_a_spec_error(self) -> None:
        with self.assertRaises(ValueError):
            nc.build_plan(KEY, {"ble_pin_code": GOOD_PIN})


class OwnerNameTests(unittest.TestCase):
    @staticmethod
    def opts(long_name, short_name) -> dict:
        return {"ble_pin": GOOD_PIN, **owner(long_name, short_name)}

    def test_both_or_neither(self) -> None:
        self.assertEqual(error_of({"ble_pin": GOOD_PIN, "owner_long_name": "Crew"}), "badOwnerName")
        self.assertEqual(error_of({"ble_pin": GOOD_PIN, "owner_short_name": "CR"}), "badOwnerName")
        self.assertIsNone(error_of(self.opts("Crew", "CR")))

    def test_long_name_byte_limit(self) -> None:
        for ok in ("x" * 39, "é" * 19 + "x", "€" * 13, "😀" * 9 + "abc"):
            self.assertEqual(len(ok.encode()), 39)
            self.assertIsNone(error_of(self.opts(ok, "S")), ok)
        for bad in ("x" * 40, "é" * 20, "€" * 13 + "x", "😀" * 10, ""):
            self.assertEqual(error_of(self.opts(bad, "S")), "badOwnerName", bad)

    def test_short_name_byte_limit(self) -> None:
        for ok in ("ABCD", "éé", "€x", "😀", "a"):
            self.assertIsNone(error_of(self.opts("Long", ok)), ok)
        for bad in ("ABCDE", "ééx", "€é", "😀x", ""):
            self.assertEqual(error_of(self.opts("Long", bad)), "badOwnerName", bad)

    def test_ascii_whitespace_only_rejected(self) -> None:
        for bad in (" ", "   ", " \t "):
            self.assertEqual(error_of(self.opts(bad, "S")), "badOwnerName", repr(bad))
            self.assertEqual(error_of(self.opts("Long", bad[:4])), "badOwnerName", repr(bad))

    def test_unicode_spaces_allowed(self) -> None:
        for name in ("\u00a0", "\u00a0\u00a0", "\u3000", " \u00a0 "):
            self.assertIsNone(error_of(self.opts(name, "\u00a0")), repr(name))
        self.assertIsNone(error_of(self.opts(" A ", "B ")))

    def test_controls_rejected(self) -> None:
        for cp in list(range(0x20)) + [0x7F]:
            c = chr(cp)
            self.assertEqual(error_of(self.opts(f"A{c}B", "S")), "badOwnerName", hex(cp))
            self.assertEqual(error_of(self.opts("Long", f"A{c}")), "badOwnerName", hex(cp))

    def test_c1_controls_allowed(self) -> None:
        self.assertIsNone(error_of(self.opts("A\u0085B", "A\u009f")))

    def test_non_text_rejected(self) -> None:
        for bad in (b"Crew", 5, "A\ud800"):
            self.assertEqual(error_of(self.opts(bad, "S")), "badOwnerName", repr(bad))


class PlanTests(unittest.TestCase):
    def test_order_and_contents_without_options(self) -> None:
        plan = nc.build_plan(KEY, DEV_KEEP_PIN)
        self.assertEqual([op["op"] for op in plan],
                         ["set_channel", "remove_channels_above", "begin_edit_settings", "set_config", "set_config",
                          "set_config", "set_config", "set_module_config", "commit_edit_settings"])
        self.assertEqual(plan[0], {"op": "set_channel", "index": 0, "role": "PRIMARY", "name": KEY.channel_name,
                                   "psk": KEY.channel_psk.hex(), "position_precision": 32,
                                   "uplink_enabled": False, "downlink_enabled": False})
        self.assertEqual(plan[1], {"op": "remove_channels_above", "index": 0})
        self.assertEqual([op["section"] for op in plan[3:8]], ["device", "lora", "position", "bluetooth", "telemetry"])
        self.assertEqual(list(plan[4]["fields"].items()),
                         [("region", "US"), ("use_preset", True), ("modem_preset", "LONG_FAST"),
                          ("hop_limit", 3), ("channel_num", 20)])
        self.assertEqual(plan[6]["fields"], {"enabled": True, "mode": "FIXED_PIN"})

    def test_pin_and_owner(self) -> None:
        plan = nc.build_plan(KEY, {"ble_pin": GOOD_PIN, **owner("Crew tracker", "CT")})
        self.assertEqual(plan[6]["fields"], {"enabled": True, "mode": "FIXED_PIN", "fixed_pin": GOOD_PIN})
        self.assertEqual(plan[8], {"op": "set_owner", "fields": {"long_name": "Crew tracker", "short_name": "CT"}})
        self.assertEqual(plan[9], {"op": "commit_edit_settings"})
        self.assertEqual(len(plan), 10)

    def test_node_never_gets_crew_key(self) -> None:
        text = repr(nc.build_plan(KEY, DEV_KEEP_PIN))
        self.assertNotIn(KEY.key_bytes.hex(), text)
        self.assertNotIn(KEY.envelope_key.hex(), text)

    def test_depends_on_key(self) -> None:
        self.assertNotEqual(nc.build_plan(KEY, DEV_KEEP_PIN)[0], nc.build_plan(OTHER, DEV_KEEP_PIN)[0])
        self.assertEqual(nc.build_plan(KEY, DEV_KEEP_PIN)[1:], nc.build_plan(OTHER, DEV_KEEP_PIN)[1:])


class DiffTests(unittest.TestCase):
    def assert_idempotent(self, options: dict, node: dict) -> None:
        differs, writes = nc.diff(KEY, options, node)
        self.assertEqual(bool(differs), bool(writes))
        self.assertEqual(nc.diff(KEY, options, apply(node, writes)), ([], []))

    def test_configured_node_writes_nothing(self) -> None:
        self.assertEqual(nc.diff(KEY, DEV_KEEP_PIN, configured()), ([], []))

    def test_empty_state_uses_defaults(self) -> None:
        differs, writes = nc.diff(KEY, DEV_KEEP_PIN, {})
        # enum value 0: device role CLIENT, rebroadcast ALL, preset LONG_FAST already match
        for same in ("device.role", "device.rebroadcast_mode", "lora.modem_preset", "telemetry.environment_screen_enabled",
                     "channel[0].uplink_enabled"):
            self.assertNotIn(same, differs)
        for differ in ("channel[0].role", "lora.region", "position.gps_mode", "bluetooth.mode"):
            self.assertIn(differ, differs)
        self.assertEqual([w["op"] for w in writes],
                         ["set_channel", "begin_edit_settings", "set_config", "set_config", "set_config",
                          "set_module_config", "commit_edit_settings"])
        self.assert_idempotent(DEV_KEEP_PIN, {})

    def test_removal_highest_index_first(self) -> None:
        node = configured()
        node["channels"] += [{"index": i, "role": "SECONDARY", "name": f"c{i}"} for i in (3, 1, 6)]
        node["channels"].append({"index": 4, "role": "DISABLED", "name": "old"})
        differs, writes = nc.diff(KEY, DEV_KEEP_PIN, node)
        self.assertEqual(differs, ["channel[1].role", "channel[3].role", "channel[6].role"])
        self.assertEqual(writes, [{"op": "set_channel", "index": i, "role": "DISABLED"} for i in (6, 3, 1)])
        self.assert_idempotent(DEV_KEEP_PIN, node)

    def test_channel_without_module_settings_differs_on_precision(self) -> None:
        for has_settings in (False, None):
            node = configured()
            ch = node["channels"][0]
            if has_settings is None:
                del ch["has_module_settings"]
            else:
                ch["has_module_settings"] = has_settings
            self.assertEqual(ch["position_precision"], 32)
            differs, writes = nc.diff(KEY, DEV_KEEP_PIN, node)
            self.assertEqual(differs, ["channel[0].position_precision"])
            self.assertEqual(writes, [nc.build_plan(KEY, DEV_KEEP_PIN)[0]])

    def test_psk_compared_as_bytes(self) -> None:
        node = configured()
        node["channels"][0]["psk"] = KEY.channel_psk.hex().upper()
        self.assertEqual(nc.diff(KEY, DEV_KEEP_PIN, node), ([], []))
        node["channels"][0]["psk"] = KEY.channel_psk[:16].hex()
        self.assertEqual(nc.diff(KEY, DEV_KEEP_PIN, node)[0], ["channel[0].psk"])

    def test_wrong_crew(self) -> None:
        differs, writes = nc.diff(KEY, DEV_KEEP_PIN, configured(OTHER))
        self.assertEqual(differs, ["channel[0].name", "channel[0].psk"])
        self.assertEqual(writes, [nc.build_plan(KEY, DEV_KEEP_PIN)[0]])

    def test_unplanned_keys_ignored(self) -> None:
        node = configured()
        node["config"]["lora"]["tx_power"] = 30
        node["config"]["position"]["broadcast_smart_minimum_interval_secs"] = 30
        node["config"]["security"] = {"is_managed": False}
        node["module_config"]["telemetry"]["extra_interval"] = 900
        node["channels"][0]["module_settings_extra"] = 1
        self.assertEqual(nc.diff(KEY, DEV_KEEP_PIN, node), ([], []))

    def test_json_types_are_strict(self) -> None:
        node = configured()
        node["config"]["lora"]["use_preset"] = 1
        node["channels"][0]["uplink_enabled"] = 0
        self.assertEqual(nc.diff(KEY, DEV_KEEP_PIN, node)[0], ["channel[0].uplink_enabled", "lora.use_preset"])

    def test_fixed_pin_only_checked_with_a_pin(self) -> None:
        node = configured()
        node["config"]["bluetooth"]["fixed_pin"] = LOW + 1
        self.assertEqual(nc.diff(KEY, DEV_KEEP_PIN, node), ([], []))
        differs, writes = nc.diff(KEY, {"ble_pin": GOOD_PIN}, node)
        self.assertEqual(differs, ["bluetooth.fixed_pin"])
        self.assertEqual(writes[1]["fields"]["fixed_pin"], GOOD_PIN)
        self.assert_idempotent({"ble_pin": GOOD_PIN}, node)

    def test_owner_only_checked_when_given(self) -> None:
        node = configured(owner={"long_name": "Meshtastic 1234", "short_name": "1234"})
        self.assertEqual(nc.diff(KEY, DEV_KEEP_PIN, node), ([], []))
        options = {**DEV_KEEP_PIN, **owner("Crew tracker", "1234")}
        differs, writes = nc.diff(KEY, options, node)
        self.assertEqual(differs, ["owner.long_name"])
        self.assertEqual(writes, [{"op": "begin_edit_settings"},
                                  {"op": "set_owner", "fields": {"long_name": "Crew tracker", "short_name": "1234"}},
                                  {"op": "commit_edit_settings"}])
        self.assert_idempotent(options, node)

    def test_owner_compared_without_normalisation(self) -> None:
        node = configured(owner={"long_name": "Zo\u00eb", "short_name": "Zo\u00eb"})
        self.assertEqual(nc.diff(KEY, {**DEV_KEEP_PIN, **owner("Zoe\u0308", "Zo\u00eb")}, node)[0], ["owner.long_name"])

    def test_only_differing_sections_written_in_plan_order(self) -> None:
        node = configured()
        node["module_config"]["telemetry"]["environment_measurement_enabled"] = True
        node["config"]["device"]["role"] = "ROUTER"
        node["config"]["position"]["position_broadcast_secs"] = 3600
        differs, writes = nc.diff(KEY, DEV_KEEP_PIN, node)
        self.assertEqual(differs, ["device.role", "position.position_broadcast_secs",
                                   "telemetry.environment_measurement_enabled"])
        self.assertEqual([(w["op"], w.get("section")) for w in writes],
                         [("begin_edit_settings", None), ("set_config", "device"), ("set_config", "position"),
                          ("set_module_config", "telemetry"), ("commit_edit_settings", None)])
        self.assertEqual(writes[2]["fields"]["position_broadcast_secs"], 600)
        self.assert_idempotent(DEV_KEEP_PIN, node)

    def test_idempotent_for_mixed_states(self) -> None:
        full = {"ble_pin": GOOD_PIN, **owner("\u00a0Crew", "\u00a0"), **DEV_KEEP_PIN}
        nodes = [{}, configured(OTHER), {"channels": [{"index": 7, "role": "PRIMARY"}]},
                 {"config": {"lora": {"region": "EU_868", "hop_limit": 7}}, "owner": {"long_name": "x"}}]
        for node in nodes:
            for options in (DEV_KEEP_PIN, full):
                self.assert_idempotent(options, node)

    def test_invalid_options_raise(self) -> None:
        with self.assertRaises(nc.NodeConfigError):
            nc.diff(KEY, {"ble_pin": 1}, configured())

    def test_malformed_channels_rejected(self) -> None:
        for channels in ([{"index": 0}, {"index": 0}], [{"index": 8, "role": "SECONDARY"}], [{"role": "PRIMARY"}]):
            with self.assertRaises(ValueError):
                nc.diff(KEY, DEV_KEEP_PIN, {"channels": channels})


class SosTests(unittest.TestCase):
    def test_add(self) -> None:
        self.assertEqual(nc.sos_add_op(), {"op": "set_channel", "index": 1, "role": "SECONDARY", "name": "LongFast",
                                           "psk": "01", "position_precision": 0,
                                           "uplink_enabled": False, "downlink_enabled": False})

    def test_remove(self) -> None:
        self.assertEqual(nc.sos_remove_op(), {"op": "set_channel", "index": 1, "role": "DISABLED"})

    def test_sos_channel_is_removed_by_diff(self) -> None:
        node = apply(configured(), [nc.sos_add_op()])
        differs, writes = nc.diff(KEY, DEV_KEEP_PIN, node)
        self.assertEqual((differs, writes), (["channel[1].role"], [nc.sos_remove_op()]))
        self.assertEqual(nc.diff(KEY, DEV_KEEP_PIN, apply(node, writes)), ([], []))


class ConnectAndAbortTests(unittest.TestCase):
    def test_connect_guard_requires_channel0_name_and_psk_match(self) -> None:
        node = configured()
        self.assertEqual(nc.connect_guard_writes(KEY, node), (True, []))
        node["channels"].append({"index": 1, "role": "SECONDARY"})
        self.assertEqual(nc.connect_guard_writes(KEY, node),
                         (True, [{"op": "set_channel", "index": 1, "role": "DISABLED"}]))
        node["channels"][0]["name"] = "other"
        self.assertEqual(nc.connect_guard_writes(KEY, node), (False, []))

    def test_connect_guard_requires_primary_role_on_slot_0(self) -> None:
        # Draft 5 (N12): this crew's name and PSK on a DISABLED, SECONDARY or role-less slot 0
        # is not a match, so no removal is written (it never touches index 0).
        for role in ("DISABLED", "SECONDARY", None, "primary", "", 1):
            node = configured()
            node["channels"].append({"index": 3, "role": "SECONDARY"})
            if role is None:
                del node["channels"][0]["role"]
            else:
                node["channels"][0]["role"] = role
            self.assertEqual(nc.connect_guard_writes(KEY, node), (False, []), role)

    def test_connect_guard_slot_0_missing_never_matches(self) -> None:
        node = configured()
        node["channels"] = [{"index": 1, "role": "SECONDARY"}]
        self.assertEqual(nc.connect_guard_writes(KEY, node), (False, []))

    def test_transaction_abort_appends_reboot_inside_transaction(self) -> None:
        node = configured()
        node["channels"].append({"index": 2, "role": "SECONDARY"})
        sent = nc.transaction_abort_sent(KEY, {"ble_pin": GOOD_PIN}, node, 2)
        self.assertEqual(sent[-1], {"op": "reboot", "seconds": 2})

    def test_transaction_abort_no_reboot_for_channel_write_failure(self) -> None:
        node = configured()
        node["channels"].append({"index": 2, "role": "SECONDARY"})
        sent = nc.transaction_abort_sent(KEY, {"ble_pin": GOOD_PIN}, node, 0)
        self.assertNotIn({"op": "reboot", "seconds": 2}, sent)


if __name__ == "__main__":
    unittest.main()
