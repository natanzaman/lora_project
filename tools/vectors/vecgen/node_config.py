"""Produces node_config.json (spec 13: crew-only node configuration plan, diff, connect, send gate, SOS).
"""
from .common import *  # noqa: F401,F403


# Planned fields per section, in the order of spec 13.3 (operations 4 to 8).
NC_SECTIONS = [
    ("set_config", "device", [("role", "CLIENT"), ("rebroadcast_mode", "ALL")]),
    ("set_config", "lora", [("region", "US"), ("use_preset", True), ("modem_preset", "LONG_FAST"),
                            ("hop_limit", 3), ("channel_num", 20)]),
    ("set_config", "position", [("gps_mode", "ENABLED"), ("gps_update_interval", 120),
                                ("position_broadcast_secs", 120), ("position_broadcast_smart_enabled", True),
                                ("broadcast_smart_minimum_distance", 25)]),
    ("set_config", "bluetooth", [("enabled", True), ("mode", "FIXED_PIN")]),
    ("set_module_config", "telemetry", [("environment_measurement_enabled", False),
                                        ("environment_screen_enabled", False),
                                        ("device_telemetry_enabled", True), ("device_update_interval", 1800)]),
]
NC_DEFAULT_PIN = 123_456  # the firmware's defaultBLEPin (NodeDB.cpp); refused as a crew PIN
NC_DEV_PIN = "development_keep_node_pin"
NC_REBOOT = {"op": "reboot", "seconds": 2}
# Proto3 defaults for the fields above (enum value 0 names), used for absent keys.
NC_DEFAULTS = {
    ("device", "role"): "CLIENT", ("device", "rebroadcast_mode"): "ALL",
    ("lora", "region"): "UNSET", ("lora", "modem_preset"): "LONG_FAST",
    ("position", "gps_mode"): "DISABLED", ("bluetooth", "mode"): "RANDOM_PIN",
}
NC_WS = " \t\n\v\f\r"


class NodeConfigError(Exception):
    pass


def nc_check_options(o):
    if NC_DEV_PIN in o:
        assert o[NC_DEV_PIN] is True, "the option is present only when on"
    if "ble_pin" not in o:
        if not o.get(NC_DEV_PIN, False):
            raise NodeConfigError("missingPin")
    else:
        pin = o["ble_pin"]
        if (not isinstance(pin, int) or isinstance(pin, bool) or not 100000 <= pin <= 999999
                or pin == NC_DEFAULT_PIN):
            raise NodeConfigError("badPin")
    has_long, has_short = "owner_long_name" in o, "owner_short_name" in o
    if has_long != has_short:
        raise NodeConfigError("badOwnerName")
    if has_long:
        for value, limit in ((o["owner_long_name"], 39), (o["owner_short_name"], 4)):
            b = value.encode("utf-8")
            if not 1 <= len(b) <= limit:
                raise NodeConfigError("badOwnerName")
            if all(c in NC_WS for c in value):
                raise NodeConfigError("badOwnerName")
            if any(ord(c) < 0x20 or ord(c) == 0x7F for c in value):
                raise NodeConfigError("badOwnerName")


def nc_crew_channel(key):
    return {"op": "set_channel", "index": 0, "role": "PRIMARY", "name": f"fm{key_id(key):08x}",
            "psk": hx(channel_psk(key)), "position_precision": 32,
            "uplink_enabled": False, "downlink_enabled": False}


def nc_sections(o):
    """(op, section, fields dict) for operations 4 to 9, PIN and owner applied."""
    out = []
    for op, section, fields in NC_SECTIONS:
        f = dict(fields)
        if section == "bluetooth" and "ble_pin" in o:
            f["fixed_pin"] = o["ble_pin"]
        out.append((op, section, f))
    if "owner_long_name" in o:
        out.append(("set_owner", "owner", {"long_name": o["owner_long_name"], "short_name": o["owner_short_name"]}))
    return out


def nc_plan(key, o):
    nc_check_options(o)
    steps = [nc_crew_channel(key), {"op": "remove_channels_above", "index": 0}, {"op": "begin_edit_settings"}]
    for op, section, f in nc_sections(o):
        steps.append({"op": op, "fields": f} if op == "set_owner" else {"op": op, "section": section, "fields": f})
    steps.append({"op": "commit_edit_settings"})
    return steps


def nc_diff(key, o, node):
    """Oracle for spec 13.4: (differs, writes)."""
    nc_check_options(o)
    chans = {c["index"]: c for c in node.get("channels", [])}
    want = nc_crew_channel(key)
    c0 = chans.get(0, {})
    differs = []
    for fld in ("role", "name", "psk", "position_precision", "uplink_enabled", "downlink_enabled"):
        if fld == "role":
            got = c0.get("role", "DISABLED")
        elif fld == "position_precision":
            got = c0.get("position_precision", 0) if c0.get("has_module_settings", False) else None
        elif fld in ("name", "psk"):
            got = c0.get(fld, "")
        else:
            got = c0.get(fld, False)
        if got != want[fld]:
            differs.append(f"channel[0].{fld}")
    extra = sorted(i for i, c in chans.items() if 1 <= i <= 7 and c.get("role", "DISABLED") != "DISABLED")
    differs += [f"channel[{i}].role" for i in extra]
    section_writes = []
    for op, section, f in nc_sections(o):
        if section == "owner":
            cur = node.get("owner", {})
        elif op == "set_config":
            cur = node.get("config", {}).get(section, {})
        else:
            cur = node.get("module_config", {}).get(section, {})
        bad = []
        for k, v in f.items():
            default = NC_DEFAULTS.get((section, k), "" if isinstance(v, str) else (False if isinstance(v, bool) else 0))
            if cur.get(k, default) != v:
                bad.append(f"{section}.{k}")
        differs += bad
        if bad:
            section_writes.append({"op": op, "fields": f} if op == "set_owner" else {"op": op, "section": section, "fields": f})
    writes = []
    if any(d.startswith("channel[0].") for d in differs):
        writes.append(want)
    writes += [{"op": "set_channel", "index": i, "role": "DISABLED"} for i in reversed(extra)]
    if section_writes:
        writes += [{"op": "begin_edit_settings"}] + section_writes + [{"op": "commit_edit_settings"}]
    return differs, writes


def nc_configured_node(key, pin=None, owner=None):
    """A node state that matches the plan exactly (plus unrelated fields the plan must ignore)."""
    ch = nc_crew_channel(key)
    node = {
        "channels": [{"index": 0, "role": "PRIMARY", "name": ch["name"], "psk": ch["psk"], "has_module_settings": True,
                      "position_precision": 32, "uplink_enabled": False, "downlink_enabled": False}],
        "config": {
            "device": {"role": "CLIENT", "rebroadcast_mode": "ALL"},
            "lora": {"region": "US", "use_preset": True, "modem_preset": "LONG_FAST", "hop_limit": 3, "channel_num": 20},
            "position": {"gps_mode": "ENABLED", "gps_update_interval": 120, "position_broadcast_secs": 120,
                         "position_broadcast_smart_enabled": True, "broadcast_smart_minimum_distance": 25},
            "bluetooth": {"enabled": True, "mode": "FIXED_PIN", "fixed_pin": pin if pin is not None else 123456},
        },
        "module_config": {"telemetry": {"environment_measurement_enabled": False, "environment_screen_enabled": False,
                                        "device_telemetry_enabled": True, "device_update_interval": 1800}},
        "owner": {"long_name": owner[0], "short_name": owner[1]} if owner else {"long_name": "Meshtastic cefe", "short_name": "cefe"},
    }
    return node


def nc_crew_match(key, node):
    """Spec 13.5: channel 0's name and PSK are this crew's (bytes) and its role is PRIMARY. Draft 10: a client
    with no personal key of its own (`key` None) has no personal channel, so the match never holds."""
    if key is None:
        return False
    c0 = {c["index"]: c for c in node.get("channels", [])}.get(0, {})
    return (c0.get("name", "") == f"fm{key_id(key):08x}" and c0.get("psk", "") == hx(channel_psk(key))
            and c0.get("role", "DISABLED") == "PRIMARY")


def nc_complete(node):
    """The node with all 8 channel slots explicit (a missing slot becomes DISABLED), so the
    `send_gate` cases do not depend on how an implementation treats a slot the dump lacks."""
    import copy
    node = copy.deepcopy(node)
    have = {c["index"] for c in node.get("channels", [])}
    node.setdefault("channels", [])
    node["channels"] += [{"index": i, "role": "DISABLED"} for i in range(8) if i not in have]
    node["channels"].sort(key=lambda c: c["index"])
    return node


def nc_send_gate(key, node, packet, node_restarting=False):
    """Spec 13.5, refusal order: the send gate (notConfiguredForCrew), then the crew-channel rule
    (notCrewChannel), then the direct-packet rule (extraChannelEnabled), then nodeRestarting (only
    with `node_restarting`, and it refuses every packet the first three let through). `packet` =
    {portnum, to, channel} with `to` one of broadcast / own / other. Returns the refusal or None."""
    assert isinstance(node_restarting, bool)
    private_app = packet["portnum"] == 256
    direct = packet["to"] == "other"
    matches = nc_crew_match(key, node)
    if not matches and (private_app or direct):
        return "notConfiguredForCrew"
    if matches and private_app and packet["channel"] != 0:
        return "notCrewChannel"
    if direct:
        have = {c["index"]: c for c in node.get("channels", [])}
        for i in range(1, 8):
            if i not in have or have[i].get("role", "DISABLED") != "DISABLED":
                return "extraChannelEnabled"
    if node_restarting:
        return "nodeRestarting"
    return None


def nc_is_sos_channel(ch):
    """Spec 13.6 step 1: the SOS channel is role SECONDARY, name bytes 4c6f6e6746617374, psk bytes 01,
    position precision 0 (no module_settings counts as 0). Other fields do not count."""
    precision = ch.get("position_precision", 0) if ch.get("has_module_settings", False) else 0
    return (ch.get("role", "DISABLED") == "SECONDARY"
            and ch.get("name", "").encode("utf-8") == bytes.fromhex("4c6f6e6746617374")
            and bytes.fromhex(ch.get("psk", "")) == b"\x01"
            and precision == 0)


def nc_sos_precondition(node):
    """Spec 13.6 step 1 on a complete dump: 'ok' or 'extraChannelsPresent'. The crew match is not used."""
    chans = node["channels"]
    assert sorted(c["index"] for c in chans) == list(range(8)), "a precondition case lists all 8 slots"
    enabled = [c for c in chans if c["index"] >= 1 and c.get("role", "DISABLED") != "DISABLED"]
    if not enabled:
        return "ok"
    if len(enabled) == 1 and enabled[0]["index"] == 1 and nc_is_sos_channel(enabled[0]):
        return "ok"
    return "extraChannelsPresent"


def nc_connect(key, node):
    """Spec 13.5: (crew_match, writes on connect)."""
    if not nc_crew_match(key, node):
        return False, []
    chans = {c["index"]: c for c in node.get("channels", [])}
    extra = sorted(i for i, c in chans.items() if 1 <= i <= 7 and c.get("role", "DISABLED") != "DISABLED")
    return True, [{"op": "set_channel", "index": i, "role": "DISABLED"} for i in reversed(extra)]


def nc_abort(writes, fail_at, outcome=None):
    """Spec 13.4: what is sent when write `fail_at` fails. `outcome` "unknown" (the commit was handed
    over and not answered in time) gives the same `sent`; it is refused anywhere but at the commit."""
    if outcome is not None:
        if outcome != "unknown":
            raise ValueError(f"outcome must be 'unknown', got {outcome!r}")
        if writes[fail_at]["op"] != "commit_edit_settings":
            raise ValueError("outcome is only allowed with fail_at at the commit's index")
    sent = list(writes[: fail_at + 1])
    ops = [w["op"] for w in writes]
    if "begin_edit_settings" in ops and fail_at >= ops.index("begin_edit_settings"):
        sent.append(dict(NC_REBOOT))
    assert sent.count({"op": "commit_edit_settings"}) <= (1 if writes[fail_at]["op"] == "commit_edit_settings" else 0)
    return sent


COMMIT_WAIT_MS = 10_000  # spec 13.4, "The commit"


def nc_commit_outcome(answer, link_lost_at_ms):
    """Spec 13.4, "The commit": delivered when `res` is 0 and the answer came at most 10 000 ms
    after the hand-over and, if the link was lost, not after the loss; failed for a non-zero `res`
    under the same time conditions; unknown otherwise."""
    if answer is None:
        return "unknown"
    in_time = answer["at_ms"] <= COMMIT_WAIT_MS and (link_lost_at_ms is None or answer["at_ms"] <= link_lost_at_ms)
    if not in_time:
        return "unknown"
    return "delivered" if answer["res"] == 0 else "failed"


def nc_with_planned_telemetry(node):
    """Phase 2b review nodes predate the device telemetry fields: give them the planned values
    (when absent) so each case keeps testing what it was written for."""
    import copy
    node = copy.deepcopy(node)
    t = node.setdefault("module_config", {}).setdefault("telemetry", {})
    t.setdefault("device_telemetry_enabled", True)
    t.setdefault("device_update_interval", 1800)
    return node


def nc_public_channel(index, name, precision):
    return {"index": index, "role": "PRIMARY" if index == 0 else "SECONDARY", "name": name, "psk": "01",
            "has_module_settings": True, "position_precision": precision,
            "uplink_enabled": False, "downlink_enabled": False}


def nc_review_cases(k1_psk):
    """Inputs proposed by the Phase 2b exit review (meshkit-spec-adversary), all with crew key K1.
    Expected outputs come from nc_plan / nc_diff; the listed differs and error codes are asserted."""
    return {'plan': [('owner_long_39_bytes_nfd_kept',
               {'owner_long_name': 'ééééééééééééé', 'owner_short_name': 'é'}),
              ('owner_non_ascii_whitespace_only_allowed',
               {'owner_long_name': '\xa0', 'owner_short_name': '\u3000'}),
              ('owner_nel_only_allowed', {'owner_long_name': '\x85', 'owner_short_name': '\x85'}),
              ('owner_long_39_bytes_4byte_tail',
               {'owner_long_name': 'LLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLL😀', 'owner_short_name': 'A'}),
              ('owner_bom_and_noncharacter_kept',
               {'owner_long_name': '\ufeffA\uffff', 'owner_short_name': '\ufeff'}),
              ('owner_space_with_one_visible_char', {'owner_long_name': '   x   ', 'owner_short_name': ' x '})],
     'plan_errors': [('pin_uint32_wrap', {'ble_pin': 4_295_072_007}, 'badPin'),
                     ('pin_negative_wrap', {'ble_pin': -4_294_862_585}, 'badPin'),
                     ('pin_one_below_min_with_valid_owner',
                      {'ble_pin': 99_999, 'owner_long_name': 'A', 'owner_short_name': 'A'},
                      'badPin'),
                     ('owner_long_40_bytes_nfd',
                      {'owner_long_name': 'ééééééééééééée', 'owner_short_name': 'A'},
                      'badOwnerName'),
                     ('owner_short_5_bytes_combining',
                      {'owner_long_name': 'A', 'owner_short_name': 'ABĆ'},
                      'badOwnerName'),
                     ('owner_long_40_bytes_4byte_tail',
                      {'owner_long_name': 'LLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLL😀', 'owner_short_name': 'A'},
                      'badOwnerName'),
                     ('owner_long_unit_separator',
                      {'owner_long_name': 'A\x1f', 'owner_short_name': 'A'},
                      'badOwnerName'),
                     ('owner_long_single_space',
                      {'owner_long_name': ' ', 'owner_short_name': 'A'},
                      'badOwnerName'),
                     ('owner_long_all_ascii_whitespace',
                      {'owner_long_name': ' \t\n\x0b\x0c\r', 'owner_short_name': 'A'},
                      'badOwnerName')],
     'diff': [('channel0_no_module_settings_precision_32',
               {},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'has_module_settings': False,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False}],
                'config': {'device': {'role': 'CLIENT', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False}},
                'owner': {'long_name': 'Meshtastic cefe', 'short_name': 'cefe'}},
               ['channel[0].position_precision']),
              ('channel0_has_module_settings_absent_precision_32',
               {},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False}],
                'config': {'device': {'role': 'CLIENT', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False}},
                'owner': {'long_name': 'Meshtastic cefe', 'short_name': 'cefe'}},
               ['channel[0].position_precision']),
              ('channel0_module_settings_present_precision_absent',
               {},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'has_module_settings': True,
                              'uplink_enabled': False,
                              'downlink_enabled': False}],
                'config': {'device': {'role': 'CLIENT', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False}},
                'owner': {'long_name': 'Meshtastic cefe', 'short_name': 'cefe'}},
               ['channel[0].position_precision']),
              ('channel0_missing_crew_primary_at_1',
               {},
               {'channels': [{'index': 1,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'has_module_settings': True,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False}],
                'config': {'device': {'role': 'CLIENT', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False}},
                'owner': {'long_name': 'Meshtastic cefe', 'short_name': 'cefe'}},
               ['channel[0].role',
                'channel[0].name',
                'channel[0].psk',
                'channel[0].position_precision',
                'channel[1].role']),
              ('all_seven_extras',
               {},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'has_module_settings': True,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False},
                             {'index': 1, 'role': 'SECONDARY', 'name': 'c1', 'psk': '01'},
                             {'index': 2, 'role': 'SECONDARY', 'name': 'c2', 'psk': '01'},
                             {'index': 3, 'role': 'SECONDARY', 'name': 'c3', 'psk': '01'},
                             {'index': 4, 'role': 'SECONDARY', 'name': 'c4', 'psk': '01'},
                             {'index': 5, 'role': 'SECONDARY', 'name': 'c5', 'psk': '01'},
                             {'index': 6, 'role': 'SECONDARY', 'name': 'c6', 'psk': '01'},
                             {'index': 7, 'role': 'SECONDARY', 'name': 'c7', 'psk': '01'}],
                'config': {'device': {'role': 'CLIENT', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False}},
                'owner': {'long_name': 'Meshtastic cefe', 'short_name': 'cefe'}},
               ['channel[1].role',
                'channel[2].role',
                'channel[3].role',
                'channel[4].role',
                'channel[5].role',
                'channel[6].role',
                'channel[7].role']),
              ('dump_channels_unordered_second_primary',
               {},
               {'channels': [{'index': 6, 'role': 'SECONDARY', 'name': 'b', 'psk': '01'},
                             {'index': 3, 'role': 'PRIMARY', 'name': 'a', 'psk': '01'},
                             {'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'has_module_settings': True,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False}],
                'config': {'device': {'role': 'CLIENT', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False}},
                'owner': {'long_name': 'Meshtastic cefe', 'short_name': 'cefe'}},
               ['channel[3].role', 'channel[6].role']),
              ('owner_absent_owner_given',
               {'owner_long_name': 'Crew tracker A', 'owner_short_name': 'FSTA'},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'has_module_settings': True,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False}],
                'config': {'device': {'role': 'CLIENT', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False}}},
               ['owner.long_name', 'owner.short_name']),
              ('owner_absent_owner_not_given',
               {},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'has_module_settings': True,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False}],
                'config': {'device': {'role': 'CLIENT', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False}}},
               []),
              ('owner_short_name_differs_only',
               {'owner_long_name': 'Crew tracker A', 'owner_short_name': 'FSTA'},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'has_module_settings': True,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False}],
                'config': {'device': {'role': 'CLIENT', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False}},
                'owner': {'long_name': 'Crew tracker A', 'short_name': 'FST'}},
               ['owner.short_name']),
              ('unplanned_sections_and_channel_keys_ignored',
               {},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'has_module_settings': True,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False,
                              'is_muted': True,
                              'id': 7}],
                'config': {'device': {'role': 'CLIENT', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456},
                           'display': {'screen_on_secs': 60},
                           'power': {'is_power_saving': True},
                           'security': {'private_key': "11" * 32,
                                        'is_managed': False}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False},
                                  'mqtt': {'enabled': True}},
                'owner': {'long_name': 'Meshtastic cefe', 'short_name': 'cefe'}},
               []),
              ('absent_enum_fields_are_value_0',
               {},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'has_module_settings': True,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False}],
                'config': {'device': {},
                           'lora': {'region': 'US', 'use_preset': True, 'hop_limit': 3, 'channel_num': 20},
                           'position': {'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False}},
                'owner': {'long_name': 'Meshtastic cefe', 'short_name': 'cefe'}},
               ['position.gps_mode']),
              ('readback_after_empty_state_writes',
               {},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'has_module_settings': True,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False}],
                'config': {'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN'}}},
               []),
              ('channel0_psk_empty',
               {},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': '',
                              'has_module_settings': True,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False}],
                'config': {'device': {'role': 'CLIENT', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False}},
                'owner': {'long_name': 'Meshtastic cefe', 'short_name': 'cefe'}},
               ['channel[0].psk']),
              ('channel0_name_trailing_nul',
               {},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63\x00',
                              'psk': k1_psk,
                              'has_module_settings': True,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False}],
                'config': {'device': {'role': 'CLIENT', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False}},
                'owner': {'long_name': 'Meshtastic cefe', 'short_name': 'cefe'}},
               ['channel[0].name']),
              ('bluetooth_no_pin_mode_pin_matches',
               {'ble_pin': 104_711},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'has_module_settings': True,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False}],
                'config': {'device': {'role': 'CLIENT', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'NO_PIN', 'fixed_pin': 104_711}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False}},
                'owner': {'long_name': 'Meshtastic cefe', 'short_name': 'cefe'}},
               ['bluetooth.mode']),
              ('every_operation_differs',
               {'ble_pin': 104_711, 'owner_long_name': 'Crew tracker A', 'owner_short_name': 'FSTA'},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'has_module_settings': True,
                              'position_precision': 32,
                              'uplink_enabled': True,
                              'downlink_enabled': False},
                             {'index': 4, 'role': 'SECONDARY', 'name': 'z', 'psk': '01'}],
                'config': {'device': {'role': 'ROUTER', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 4,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 100},
                           'bluetooth': {'enabled': False, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456}},
                'module_config': {'telemetry': {'environment_measurement_enabled': True,
                                                'environment_screen_enabled': False}},
                'owner': {'long_name': 'Meshtastic cefe', 'short_name': 'cefe'}},
               ['channel[0].uplink_enabled',
                'channel[4].role',
                'device.role',
                'lora.hop_limit',
                'position.broadcast_smart_minimum_distance',
                'bluetooth.enabled',
                'bluetooth.fixed_pin',
                'telemetry.environment_measurement_enabled',
                'owner.long_name',
                'owner.short_name'])]}


def gen_node_config():
    import copy

    doc = {"format": 1, "layout": "crew-only", "plan": [], "plan_errors": [], "diff": [], "connect": [],
           "transaction_abort": [], "send_gate": [], "commit_outcome": [], "sos": {}, "sos_precondition": []}
    pin_a = 100000 + 4711
    owner_utf8 = "Zo\u00eb's \u2764 tracker"  # 2-byte and 3-byte sequences

    def with_pin_rule(o, default_pin=None):
        o = dict(o)
        if "ble_pin" not in o and NC_DEV_PIN not in o:
            if default_pin is not None:
                o["ble_pin"] = default_pin
            else:
                o[NC_DEV_PIN] = True
        return o

    def plan(name, key, o):
        o = with_pin_rule(o)
        doc["plan"].append({"name": name, "crew_key": hx(key), "options": o, "steps": nc_plan(key, o)})

    plan("development_option_no_pin", K1, {})
    plan("development_option_no_pin_other_key", K3, {})
    plan("key_id_zero", K0, {})
    plan("key_id_leading_zeros", KZ4, {})
    plan("ble_pin", K1, {"ble_pin": pin_a})
    plan("ble_pin_minimum", K1, {"ble_pin": 100_000})
    plan("ble_pin_maximum", K2, {"ble_pin": 999_999})
    plan("owner", K1, {"owner_long_name": "Crew tracker A", "owner_short_name": "FSTA"})
    plan("ble_pin_and_owner", K2, {"ble_pin": pin_a, "owner_long_name": "Crew tracker B", "owner_short_name": "FSTB"})
    long39 = "L" * 38 + "x"
    plan("owner_limits_ascii", K1, {"owner_long_name": long39, "owner_short_name": "ABCD"})
    plan("owner_limits_utf8", K1, {"owner_long_name": "\u00e9" * 19 + "e", "owner_short_name": "\U0001F600"})
    plan("owner_multibyte", K3, {"owner_long_name": owner_utf8, "owner_short_name": "Zo\u00eb"})
    plan("owner_leading_space_kept", K1, {"owner_long_name": " A", "owner_short_name": "B "})
    plan("owner_c1_control_allowed", K1, {"owner_long_name": "A\u0085B", "owner_short_name": "AB"})
    plan("ble_pin_with_development_option_uses_pin", K1, {"ble_pin": pin_a, NC_DEV_PIN: True})
    plan("ble_pin_123457", K1, {"ble_pin": 123_457})
    plan("ble_pin_123455", K1, {"ble_pin": 123_455})
    for c in doc["plan"]:
        assert c["steps"][0]["name"] == f"fm{key_id(bytes.fromhex(c['crew_key'])):08x}"
    assert doc["plan"][2]["steps"][0]["name"] == "fm00000000"

    def err(name, o, code, key=K1):
        # Errors after the PIN check get a valid PIN, so they test what they name.
        if code != "missingPin":
            o = with_pin_rule(o, default_pin=pin_a)
        try:
            nc_plan(key, o)
        except NodeConfigError as e:
            assert str(e) == code, (name, str(e))
        else:
            raise AssertionError(name)
        doc["plan_errors"].append({"name": name, "crew_key": hx(key), "options": o, "expect_error": code})

    err("pin_missing", {}, "missingPin")
    err("pin_missing_with_valid_owner", {"owner_long_name": "A", "owner_short_name": "A"}, "missingPin")
    err("pin_missing_checked_before_owner", {"owner_long_name": "", "owner_short_name": ""}, "missingPin")
    err("pin_firmware_default_123456", {"ble_pin": 123_456}, "badPin")
    err("pin_firmware_default_with_development_option", {"ble_pin": 123_456, NC_DEV_PIN: True}, "badPin")
    err("pin_five_digits", {"ble_pin": 99999}, "badPin")
    err("pin_seven_digits", {"ble_pin": 1000000}, "badPin")
    err("pin_zero", {"ble_pin": 0}, "badPin")
    err("pin_negative", {"ble_pin": -123456}, "badPin")
    err("pin_leading_zero_value", {"ble_pin": 12345}, "badPin")
    err("pin_checked_before_owner", {"ble_pin": 5, "owner_long_name": "", "owner_short_name": ""}, "badPin")
    for pin in (99999, 1000000, 0):
        err(f"pin_{pin}_with_development_option", {"ble_pin": pin, NC_DEV_PIN: True}, "badPin")
    err("pin_bad_before_owner_with_development_option", {"ble_pin": 123_456, NC_DEV_PIN: True, "owner_long_name": "A"}, "badPin")
    err("owner_long_only_with_development_option", {NC_DEV_PIN: True, "owner_long_name": "A"}, "badOwnerName")
    err("owner_short_only_with_development_option", {NC_DEV_PIN: True, "owner_short_name": "A"}, "badOwnerName")
    err("owner_whitespace_with_development_option", {NC_DEV_PIN: True, "owner_long_name": "  ", "owner_short_name": "A"},
        "badOwnerName")
    err("pin_int64_max", {"ble_pin": (1 << 63) - 1}, "badPin")
    err("pin_int64_min", {"ble_pin": -(1 << 63)}, "badPin")
    err("pin_123456_plus_2pow32", {"ble_pin": 123_456 + (1 << 32)}, "badPin")
    err("owner_long_only", {"owner_long_name": "A"}, "badOwnerName")
    err("owner_short_only", {"owner_short_name": "A"}, "badOwnerName")
    err("owner_long_empty", {"owner_long_name": "", "owner_short_name": "A"}, "badOwnerName")
    err("owner_short_empty", {"owner_long_name": "A", "owner_short_name": ""}, "badOwnerName")
    err("owner_long_40_bytes", {"owner_long_name": "L" * 40, "owner_short_name": "A"}, "badOwnerName")
    err("owner_long_40_bytes_utf8", {"owner_long_name": "\u00e9" * 20, "owner_short_name": "A"}, "badOwnerName")
    err("owner_short_5_bytes", {"owner_long_name": "A", "owner_short_name": "ABCDE"}, "badOwnerName")
    err("owner_short_5_bytes_utf8", {"owner_long_name": "A", "owner_short_name": "a\U0001F600"}, "badOwnerName")
    err("owner_long_whitespace_only", {"owner_long_name": " \t ", "owner_short_name": "A"}, "badOwnerName")
    err("owner_short_whitespace_only", {"owner_long_name": "A", "owner_short_name": "  "}, "badOwnerName")
    err("owner_long_control", {"owner_long_name": "A\u0007B", "owner_short_name": "A"}, "badOwnerName")
    err("owner_long_del", {"owner_long_name": "A\u007f", "owner_short_name": "A"}, "badOwnerName")
    err("owner_short_newline", {"owner_long_name": "A", "owner_short_name": "A\n"}, "badOwnerName")
    err("owner_short_nul", {"owner_long_name": "A", "owner_short_name": "A\u0000"}, "badOwnerName")

    def diff(name, node, o=None, key=K1, expect_differs=None):
        o = with_pin_rule(o or {})
        d, w = nc_diff(key, o, node)
        if expect_differs is not None:
            assert d == expect_differs, (name, d)
        doc["diff"].append({"name": name, "crew_key": hx(key), "options": o, "node": node, "differs": d, "writes": w})

    good = nc_configured_node(K1)
    diff("configured_nothing_to_write", good, expect_differs=[])
    diff("configured_with_pin_option_matching", nc_configured_node(K1, pin=pin_a), {"ble_pin": pin_a}, expect_differs=[])
    diff("configured_pin_not_given_any_pin_ok", nc_configured_node(K1, pin=999_999), expect_differs=[])
    n = nc_configured_node(K1, pin=123_456)
    diff("pin_differs", n, {"ble_pin": pin_a}, expect_differs=["bluetooth.fixed_pin"])
    diff("configured_owner_matching", nc_configured_node(K1, owner=("Crew tracker A", "FSTA")),
         {"owner_long_name": "Crew tracker A", "owner_short_name": "FSTA"}, expect_differs=[])
    diff("owner_long_name_differs", nc_configured_node(K1, owner=("Crew tracker", "FSTA")),
         {"owner_long_name": "Crew tracker A", "owner_short_name": "FSTA"}, expect_differs=["owner.long_name"])
    diff("owner_not_given_any_owner_ok", nc_configured_node(K1, owner=("Anything", "ANY")), expect_differs=[])

    # Factory T1000-E after region US (docs/hardware.md step 3 defaults).
    factory = {
        "channels": [{"index": 0, "role": "PRIMARY", "name": "", "psk": "01", "has_module_settings": True,
                      "position_precision": 13}],
        "config": {
            "device": {"role": "CLIENT", "rebroadcast_mode": "ALL"},
            "lora": {"region": "US", "use_preset": True, "modem_preset": "LONG_FAST", "hop_limit": 3, "channel_num": 0},
            "position": {"gps_mode": "ENABLED", "gps_update_interval": 120, "position_broadcast_secs": 3600,
                         "position_broadcast_smart_enabled": True, "broadcast_smart_minimum_distance": 100},
            "bluetooth": {"enabled": True, "mode": "FIXED_PIN", "fixed_pin": 123_456},
        },
        "module_config": {"telemetry": {"device_update_interval": 2_147_483_647}},
        "owner": {"long_name": "Meshtastic cefe", "short_name": "cefe"},
    }
    diff("factory_t1000e_region_us", factory, expect_differs=[
        "channel[0].name", "channel[0].psk", "channel[0].position_precision", "lora.channel_num",
        "position.position_broadcast_secs", "position.broadcast_smart_minimum_distance",
        "telemetry.device_telemetry_enabled", "telemetry.device_update_interval"])
    diff("factory_t1000e_with_pin", factory, {"ble_pin": pin_a}, expect_differs=[
        "channel[0].name", "channel[0].psk", "channel[0].position_precision", "lora.channel_num",
        "position.position_broadcast_secs", "position.broadcast_smart_minimum_distance",
        "bluetooth.fixed_pin", "telemetry.device_telemetry_enabled", "telemetry.device_update_interval"])
    f2 = copy.deepcopy(factory)
    f2["config"]["lora"]["region"] = "UNSET"
    diff("factory_region_unset", f2, {"ble_pin": pin_a, "owner_long_name": "FSTA", "owner_short_name": "FSTA"})
    diff("empty_state_everything_differs", {})
    n = copy.deepcopy(good)
    n["config"]["position"]["position_broadcast_secs"] = 3600
    diff("firmware_coerced_interval_3600", n, expect_differs=["position.position_broadcast_secs"])
    # A node set up before P3-18 (plan value 600 s): only the broadcast interval differs.
    n = copy.deepcopy(good)
    n["config"]["position"]["position_broadcast_secs"] = 600
    diff("configured_before_p3_18_broadcast_600", n, expect_differs=["position.position_broadcast_secs"])
    w = doc["diff"][-1]["writes"]
    assert [x["op"] for x in w] == ["begin_edit_settings", "set_config", "commit_edit_settings"]
    n = copy.deepcopy(good)
    n["channels"].append(nc_public_channel(1, "LongFast", 0))
    diff("sos_channel_left_over", n, expect_differs=["channel[1].role"])
    n = copy.deepcopy(good)
    n["channels"] += [nc_public_channel(1, "LongFast", 0), nc_public_channel(2, "x", 0),
                      {"index": 3, "role": "DISABLED"}, nc_public_channel(5, "y", 13)]
    diff("extra_channels_removed_highest_first", n, expect_differs=["channel[1].role", "channel[2].role", "channel[5].role"])
    assert [w["index"] for w in doc["diff"][-1]["writes"]] == [5, 2, 1]
    n = copy.deepcopy(good)
    n["channels"].append({"index": 7, "role": "SECONDARY"})
    diff("extra_channel_at_index_7_without_settings", n, expect_differs=["channel[7].role"])
    n = copy.deepcopy(good)
    n["channels"].append({"index": 4, "role": "DISABLED", "name": "old", "psk": "01"})
    diff("disabled_channel_with_settings_ignored", n, expect_differs=[])
    # Phase 0 layouts that crew-only supersedes.
    crew = {k: v for k, v in good["channels"][0].items()}
    n = copy.deepcopy(good)
    n["channels"] = [nc_public_channel(0, "", 0), dict(crew, index=1, role="SECONDARY")]
    diff("old_layout_secondary", n, expect_differs=[
        "channel[0].name", "channel[0].psk", "channel[0].position_precision", "channel[1].role"])
    n = copy.deepcopy(good)
    n["channels"].append(nc_public_channel(1, "LongFast", 0))
    diff("old_layout_primary", n, expect_differs=["channel[1].role"])
    # Channel 0 details.
    n = copy.deepcopy(good)
    n["channels"][0]["psk"] = hx(K1)
    diff("crew_channel_psk_is_raw_crew_key_draft1", n, expect_differs=["channel[0].psk"])
    n = copy.deepcopy(good)
    n["channels"][0]["psk"] = hx(channel_psk(K1)[:16])
    diff("crew_channel_psk_aes128_prefix", n, expect_differs=["channel[0].psk"])
    n = copy.deepcopy(good)
    n["channels"][0]["has_module_settings"] = False
    n["channels"][0]["position_precision"] = 0
    diff("crew_channel_without_module_settings", n, expect_differs=["channel[0].position_precision"])
    n = copy.deepcopy(good)
    n["channels"][0]["position_precision"] = 31
    diff("crew_channel_precision_31", n, expect_differs=["channel[0].position_precision"])
    n = copy.deepcopy(good)
    n["channels"][0]["uplink_enabled"] = True
    n["channels"][0]["downlink_enabled"] = True
    diff("crew_channel_mqtt_flags", n, expect_differs=["channel[0].uplink_enabled", "channel[0].downlink_enabled"])
    n = copy.deepcopy(good)
    n["channels"][0]["role"] = "SECONDARY"
    diff("crew_channel_role_secondary", n, expect_differs=["channel[0].role"])
    n = copy.deepcopy(good)
    n["channels"][0]["role"] = "DISABLED"
    diff("crew_channel_disabled", n, expect_differs=["channel[0].role"])
    n = copy.deepcopy(good)
    n["channels"][0]["name"] = "FM" + n["channels"][0]["name"][2:]
    diff("crew_channel_name_case_differs", n, expect_differs=["channel[0].name"])
    n = copy.deepcopy(good)
    n["channels"][0]["name"] = f"fm{key_id(K2):08x}"
    n["channels"][0]["psk"] = hx(channel_psk(K2))
    diff("other_crew_on_channel_0", n, expect_differs=["channel[0].name", "channel[0].psk"])
    # Config sections.
    n = copy.deepcopy(good)
    n["config"]["device"]["role"] = "CLIENT_MUTE"
    n["module_config"]["telemetry"]["environment_screen_enabled"] = True
    diff("device_role_and_telemetry", n, expect_differs=["device.role", "telemetry.environment_screen_enabled"])
    n = copy.deepcopy(good)
    n["config"]["device"]["rebroadcast_mode"] = "LOCAL_ONLY"
    diff("rebroadcast_local_only", n, expect_differs=["device.rebroadcast_mode"])
    n = copy.deepcopy(good)
    n["config"]["lora"] = {"region": "US", "use_preset": False, "modem_preset": "LONG_FAST", "hop_limit": 7, "channel_num": 20}
    diff("lora_custom_and_hops", n, expect_differs=["lora.use_preset", "lora.hop_limit"])
    n = copy.deepcopy(good)
    n["config"]["lora"]["modem_preset"] = "MEDIUM_FAST"
    n["config"]["lora"]["region"] = "EU_868"
    diff("lora_other_region_and_preset", n, expect_differs=["lora.region", "lora.modem_preset"])
    n = copy.deepcopy(good)
    del n["config"]["lora"]["modem_preset"]
    diff("lora_absent_preset_is_long_fast", n, expect_differs=[])
    n = copy.deepcopy(good)
    n["config"]["position"]["gps_mode"] = "NOT_PRESENT"
    n["config"]["position"]["position_broadcast_smart_enabled"] = False
    n["config"]["position"]["gps_update_interval"] = 30
    diff("position_three_fields", n, expect_differs=[
        "position.gps_mode", "position.gps_update_interval", "position.position_broadcast_smart_enabled"])
    n = copy.deepcopy(good)
    n["config"]["bluetooth"] = {"enabled": False, "mode": "RANDOM_PIN", "fixed_pin": pin_a}
    diff("bluetooth_off_random_pin", n, {"ble_pin": pin_a}, expect_differs=["bluetooth.enabled", "bluetooth.mode"])
    n = copy.deepcopy(good)
    del n["config"]["bluetooth"]
    diff("bluetooth_section_absent", n, expect_differs=["bluetooth.enabled", "bluetooth.mode"])
    n = copy.deepcopy(good)
    n["module_config"]["telemetry"] = {"environment_measurement_enabled": True, "environment_screen_enabled": False,
                                       "device_telemetry_enabled": True, "device_update_interval": 1800}
    diff("telemetry_environment_on", n, expect_differs=["telemetry.environment_measurement_enabled"])
    n = copy.deepcopy(good)
    n["module_config"]["telemetry"]["device_telemetry_enabled"] = False
    n["module_config"]["telemetry"]["device_update_interval"] = 2_147_483_647
    diff("device_telemetry_factory_never", n, {"ble_pin": 123_457},
         expect_differs=["bluetooth.fixed_pin", "telemetry.device_telemetry_enabled", "telemetry.device_update_interval"])
    n = copy.deepcopy(good)
    n["module_config"]["telemetry"]["device_update_interval"] = 900
    diff("device_telemetry_interval_900", n, expect_differs=["telemetry.device_update_interval"])
    n = copy.deepcopy(good)
    del n["module_config"]["telemetry"]["device_update_interval"]
    diff("device_telemetry_interval_absent_is_zero", n, expect_differs=["telemetry.device_update_interval"])
    diff("configured_with_pin_but_node_has_default_pin", nc_configured_node(K1), {"ble_pin": pin_a},
         expect_differs=["bluetooth.fixed_pin"])
    n = copy.deepcopy(good)
    n["config"]["lora"]["tx_power"] = 30
    n["config"]["device"]["node_info_broadcast_secs"] = 10800
    n["config"]["position"]["broadcast_smart_minimum_interval_secs"] = 30
    diff("unplanned_fields_ignored", n, expect_differs=[])
    n = copy.deepcopy(good)
    n["owner"] = {"long_name": "\u00c5sa", "short_name": "A\u030asa"[:2]}
    diff("owner_bytes_compared_not_normalised",
         n, {"owner_long_name": "A\u030asa", "owner_short_name": "A\u030a"}, expect_differs=["owner.long_name"])
    n = copy.deepcopy(good)
    n["channels"][0]["psk"] = hx(K1)
    n["channels"].append(nc_public_channel(2, "LongFast", 0))
    n["config"]["position"]["position_broadcast_secs"] = 900
    diff("channel_removal_and_transaction", n)
    w = doc["diff"][-1]["writes"]
    assert [x["op"] for x in w] == ["set_channel", "set_channel", "begin_edit_settings", "set_config", "commit_edit_settings"]

    # Readbacks are the same computation: every plan applied to its state reads back clean.
    for c in doc["diff"]:
        assert c["writes"] == [] or c["differs"], c["name"]

    review = nc_review_cases(hx(channel_psk(K1)))
    for name, o in review["plan"]:
        plan(name, K1, o)
    for name, o, code in review["plan_errors"]:
        err(name, o, code)
    for name, o, node, expect in review["diff"]:
        diff(name, nc_with_planned_telemetry(node), o, expect_differs=expect)

    n = copy.deepcopy(good)
    n["config"]["bluetooth"] = {"enabled": True, "mode": "NO_PIN", "fixed_pin": 0}
    diff("development_option_keeps_stored_pin_zero", n, {NC_DEV_PIN: True}, expect_differs=["bluetooth.mode"])

    # Spec 13.5: removal on connect only on this crew's node.
    def connect(name, node, key=K1, expect_match=None):
        match, writes = nc_connect(key, node)
        if expect_match is not None:
            assert match == expect_match, name
        doc["connect"].append({"name": name, "crew_key": hx(key), "node": node, "crew_match": match, "writes": writes})

    connect("crew_node_nothing_to_remove", good, expect_match=True)
    n = copy.deepcopy(good)
    n["channels"].append(nc_public_channel(1, "LongFast", 0))
    connect("crew_node_sos_channel_left_over", n, expect_match=True)
    n = copy.deepcopy(good)
    n["channels"] += [nc_public_channel(1, "LongFast", 0), nc_public_channel(2, "x", 0),
                      {"index": 3, "role": "DISABLED", "name": "old", "psk": "01"}, nc_public_channel(5, "y", 13),
                      {"index": 7, "role": "SECONDARY"}]
    connect("crew_node_extras_removed_highest_first", n, expect_match=True)
    assert [w["index"] for w in doc["connect"][-1]["writes"]] == [7, 5, 2, 1]
    n = copy.deepcopy(n)
    n["channels"][0]["role"] = "SECONDARY"
    n["channels"][0]["position_precision"] = 0
    n["config"] = {}
    connect("crew_match_role_secondary_does_not_match", n, expect_match=False)
    n = copy.deepcopy(n)
    n["channels"][0]["role"] = "PRIMARY"
    connect("crew_match_ignores_other_settings", n, expect_match=True)
    n = copy.deepcopy(good)
    n["channels"][0]["role"] = "DISABLED"
    n["channels"].append(nc_public_channel(1, "LongFast", 0))
    connect("slot0_disabled_with_crew_name_and_psk", n, expect_match=False)
    n = copy.deepcopy(good)
    n["channels"][0].pop("role")
    n["channels"].append(nc_public_channel(1, "LongFast", 0))
    connect("slot0_role_absent_with_crew_name_and_psk", n, expect_match=False)
    n = copy.deepcopy(good)
    n["channels"][0]["name"] = f"fm{key_id(K2):08x}"
    n["channels"][0]["psk"] = hx(channel_psk(K2))
    n["channels"].append(nc_public_channel(1, "private", 0))
    connect("other_crew_node_untouched", n, expect_match=False)
    connect("other_crew_node_is_that_crews", n, key=K2, expect_match=True)
    f3 = copy.deepcopy(factory)
    f3["channels"].append(nc_public_channel(1, "family", 0))
    connect("factory_node_untouched", f3, expect_match=False)
    n = copy.deepcopy(good)
    n["channels"][0]["psk"] = hx(K1)
    n["channels"].append(nc_public_channel(1, "LongFast", 0))
    connect("name_matches_psk_is_raw_crew_key", n, expect_match=False)
    n = copy.deepcopy(good)
    n["channels"][0]["name"] = "FM" + n["channels"][0]["name"][2:]
    n["channels"].append(nc_public_channel(1, "LongFast", 0))
    connect("psk_matches_name_case_differs", n, expect_match=False)
    n = copy.deepcopy(good)
    n["channels"][0]["psk"] = hx(channel_psk(K1)[:16])
    n["channels"].append(nc_public_channel(1, "LongFast", 0))
    connect("psk_prefix_only", n, expect_match=False)
    n = copy.deepcopy(good)
    n["channels"] = [nc_public_channel(1, "LongFast", 0), dict(good["channels"][0], index=2, role="SECONDARY")]
    connect("crew_channel_not_at_index_0", n, expect_match=False)
    connect("empty_state", {}, expect_match=False)
    connect("key_id_zero_crew_node", nc_configured_node(K0), key=K0, expect_match=True)
    n = nc_configured_node(K0)
    n["channels"].append(nc_public_channel(4, "LongFast", 0))
    connect("key_id_zero_crew_node_with_extra", n, key=K0, expect_match=True)
    # Phase 2c spec adversary: near misses of the name and PSK compare as bytes.
    def near_miss(name, field, value, key=K1):
        n = copy.deepcopy(nc_configured_node(key))
        n["channels"][0][field] = value
        n["channels"].append(nc_public_channel(1, "LongFast", 0))
        connect(name, n, key=key, expect_match=False)

    crew_name = f"fm{key_id(K1):08x}"
    near_miss("name_trailing_nul", "name", crew_name + "\u0000")
    upper_key = next(k for k in (K1, K2, K3) if f"{key_id(k):08x}" != f"{key_id(k):08X}")
    near_miss("name_key_id_hex_uppercase", "name", "fm" + f"{key_id(upper_key):08X}", key=upper_key)
    near_miss("name_without_fm_prefix", "name", crew_name[2:])
    near_miss("psk_crew_psk_plus_one_byte", "psk", hx(channel_psk(K1)) + "00")
    near_miss("psk_is_envelope_key", "psk", hx(envelope_key(K1)))
    near_miss("psk_empty", "psk", "")
    near_miss("psk_default_01", "psk", "01")
    n = copy.deepcopy(good)
    n["channels"][0]["name"] = f"fm{key_id(K2):08x}"
    n["channels"].append(nc_public_channel(1, "LongFast", 0))
    connect("other_crew_name_this_crew_psk", n, expect_match=False)
    n = copy.deepcopy(good)
    n["channels"] = [{"index": 0, "role": "PRIMARY"}, nc_public_channel(1, "LongFast", 0)]
    connect("slot0_role_only_no_settings", n, expect_match=False)
    n = copy.deepcopy(good)
    n["channels"].append(dict(nc_public_channel(3, "x", 0), role="PRIMARY"))
    connect("second_primary_at_index_3_removed", n, expect_match=True)
    assert [w["index"] for w in doc["connect"][-1]["writes"]] == [3]

    # Spec 13.4: a failed write inside the transaction is discarded by a reboot, never committed.
    def abort(name, node, o=None, key=K1, fail_ats=None):
        o = with_pin_rule(o or {})
        _, writes = nc_diff(key, o, node)
        assert writes, name
        for fail_at in (range(len(writes)) if fail_ats is None else fail_ats):
            doc["transaction_abort"].append({
                "name": f"{name}_fail_at_{fail_at}", "crew_key": hx(key), "options": o, "node": node,
                "fail_at": fail_at, "sent": nc_abort(writes, fail_at)})

    n = copy.deepcopy(factory)
    n["channels"].append(nc_public_channel(2, "LongFast", 0))
    abort("factory_with_extra_channel", n, {"ble_pin": pin_a, "owner_long_name": "FSTA", "owner_short_name": "FSTA"})
    n = copy.deepcopy(good)
    n["config"]["position"]["position_broadcast_secs"] = 3600
    abort("only_transaction", n)
    abort("only_channel_writes", copy.deepcopy(doc["connect"][2]["node"]), fail_ats=[0, 1])
    n = copy.deepcopy(good)
    n["channels"].append(nc_public_channel(1, "LongFast", 0))
    n["module_config"]["telemetry"]["device_update_interval"] = 900
    abort("crew_node_removal_then_telemetry", n, {NC_DEV_PIN: True})
    abort("pin_only_differs", copy.deepcopy(good), {"ble_pin": 104711})  # check-secrets: allow
    for c in doc["transaction_abort"]:
        sent_ops = [w["op"] for w in c["sent"]]
        assert "commit_edit_settings" not in sent_ops[:-2] or sent_ops[-2] == "commit_edit_settings", c["name"]

    # Draft 7 (spec 13.4, "The commit"): a commit handed over and not answered in time is not a failure
    # of the write, but the client treats it as one: the same `sent`. One duplicate of every case
    # whose failing write is the commit, with "outcome":"unknown".
    failed_commit = [c for c in doc["transaction_abort"]
                     if nc_diff(bytes.fromhex(c["crew_key"]), c["options"], c["node"])[1][c["fail_at"]]["op"]
                     == "commit_edit_settings"]
    assert len(failed_commit) >= 4, len(failed_commit)
    for c in failed_commit:
        writes = nc_diff(bytes.fromhex(c["crew_key"]), c["options"], c["node"])[1]
        assert c["name"].endswith(f"_fail_at_{c['fail_at']}") and c["fail_at"] == len(writes) - 1, c["name"]
        unknown = dict(copy.deepcopy(c), name=c["name"][: -len(f"_fail_at_{c['fail_at']}")] + "_commit_unknown",
                       outcome="unknown", sent=nc_abort(writes, c["fail_at"], outcome="unknown"))
        assert unknown["sent"] == c["sent"], c["name"]
        doc["transaction_abort"].append(unknown)
    # The generator refuses `outcome` anywhere but at the commit (and any value but "unknown").
    for bad_at, bad_outcome in ((0, "unknown"), (len(writes) - 2, "unknown"), (len(writes) - 1, "failed"),
                                (len(writes) - 1, "delivered")):
        try:
            nc_abort(writes, bad_at, outcome=bad_outcome)
        except ValueError:
            pass
        else:
            raise AssertionError(f"nc_abort accepted outcome {bad_outcome!r} at {bad_at}")

    # Spec 13.5 send gate: PRIVATE_APP and direct packets need the crew match; own-node packets
    # and the SOS text never do; the extra-channel rule for direct packets still applies.
    packets = {
        "envelope_broadcast_ch0": {"portnum": 256, "to": "broadcast", "channel": 0},
        "envelope_broadcast_ch1": {"portnum": 256, "to": "broadcast", "channel": 1},
        "private_app_direct": {"portnum": 256, "to": "other", "channel": 0},
        "private_app_to_own_node": {"portnum": 256, "to": "own", "channel": 0},
        "position_request_direct": {"portnum": 3, "to": "other", "channel": 0},
        "text_direct": {"portnum": 1, "to": "other", "channel": 0},
        "sos_text_broadcast_ch1": {"portnum": 1, "to": "broadcast", "channel": 1},
        "admin_to_own_node": {"portnum": 6, "to": "own", "channel": 0},
    }

    def gate(name, node, packet_name, key=K1, expect=None, complete=True, restarting=None):
        """`restarting` None leaves `node_restarting` out of the case (it means false); True or False writes it."""
        node = {"channels": (nc_complete(node) if complete else node).get("channels", [])}  # only channels matter here
        packet = packets[packet_name]
        refusal = nc_send_gate(key, node, packet, bool(restarting))
        assert refusal == expect, (name, packet_name, refusal, expect)
        case = {"name": f"{name}__{packet_name}", "crew_key": hx(key), "node": node, "packet": packet}
        if restarting is not None:
            case["node_restarting"] = restarting
        case["refusal"] = refusal
        doc["send_gate"].append(case)

    gate_nodes = {}
    gate_nodes["crew_node"] = copy.deepcopy(good)
    gate_nodes["factory_node"] = copy.deepcopy(factory)
    n = copy.deepcopy(good)
    n["channels"][0]["name"] = f"fm{key_id(K2):08x}"
    n["channels"][0]["psk"] = hx(channel_psk(K2))
    gate_nodes["other_crew_node"] = n
    n = copy.deepcopy(good)
    n["channels"][0]["role"] = "DISABLED"
    gate_nodes["slot0_disabled_crew_name_and_psk"] = n
    n = copy.deepcopy(good)
    n["channels"][0]["role"] = "SECONDARY"
    gate_nodes["slot0_secondary_crew_name_and_psk"] = n
    gate_nodes["empty_node"] = {}
    for node_name, expect_ok in (("crew_node", True), ("factory_node", False), ("other_crew_node", False),
                                 ("slot0_disabled_crew_name_and_psk", False),
                                 ("slot0_secondary_crew_name_and_psk", False), ("empty_node", False)):
        for packet_name in packets:
            gated = packets[packet_name]["portnum"] == 256 or packets[packet_name]["to"] == "other"
            # Draft 6 crew-channel rule: PRIVATE_APP on a channel other than 0 on a matching node.
            wrong_channel = packets[packet_name]["portnum"] == 256 and packets[packet_name]["channel"] != 0
            gate(node_name, gate_nodes[node_name], packet_name,
                 expect=("notConfiguredForCrew" if gated and not expect_ok
                         else "notCrewChannel" if wrong_channel and expect_ok else None))
    # An enabled extra channel (an SOS in progress or a leftover): direct packets are refused
    # for that reason on a crew node, and for the crew gate first on any other node.
    n = copy.deepcopy(good)
    n["channels"].append(nc_public_channel(1, "LongFast", 0))
    gate("crew_node_with_sos_channel", n, "private_app_direct", expect="extraChannelEnabled")
    gate("crew_node_with_sos_channel", n, "position_request_direct", expect="extraChannelEnabled")
    gate("crew_node_with_sos_channel", n, "envelope_broadcast_ch0")
    gate("crew_node_with_sos_channel", n, "sos_text_broadcast_ch1")
    gate("crew_node_with_sos_channel", n, "admin_to_own_node")
    f4 = copy.deepcopy(factory)
    f4["channels"].append(nc_public_channel(1, "LongFast", 0))
    gate("factory_node_with_extra_channel", f4, "text_direct", expect="notConfiguredForCrew")
    # Draft 6 crew-channel rule (spec 13.5): a PRIVATE_APP packet on a channel other than 0 is refused on a
    # crew node whatever its `to`; it comes after the send gate and before the direct-packet rule.
    for ch in (1, 2, 7):
        packets[f"envelope_broadcast_ch{ch}"] = {"portnum": 256, "to": "broadcast", "channel": ch}
        packets[f"private_app_to_own_node_ch{ch}"] = {"portnum": 256, "to": "own", "channel": ch}
        packets[f"private_app_direct_ch{ch}"] = {"portnum": 256, "to": "other", "channel": ch}
    packets["position_broadcast_ch1"] = {"portnum": 3, "to": "broadcast", "channel": 1}
    packets["admin_to_own_node_ch1"] = {"portnum": 6, "to": "own", "channel": 1}
    packets["text_direct_ch1"] = {"portnum": 1, "to": "other", "channel": 1}
    packets["portnum_255_broadcast_ch1"] = {"portnum": 255, "to": "broadcast", "channel": 1}
    packets["portnum_257_broadcast_ch1"] = {"portnum": 257, "to": "broadcast", "channel": 1}
    for ch in (2, 7):
        gate("crew_node", good, f"envelope_broadcast_ch{ch}", expect="notCrewChannel")
    for ch in (1, 2, 7):
        gate("crew_node", good, f"private_app_to_own_node_ch{ch}", expect="notCrewChannel")
        gate("crew_node", good, f"private_app_direct_ch{ch}", expect="notCrewChannel")
    n = copy.deepcopy(good)
    n["channels"].append(nc_public_channel(1, "LongFast", 0))
    gate("crew_node_with_sos_channel", n, "envelope_broadcast_ch1", expect="notCrewChannel")
    gate("crew_node_with_sos_channel", n, "private_app_to_own_node_ch1", expect="notCrewChannel")
    # notCrewChannel wins over extraChannelEnabled for a direct PRIVATE_APP packet.
    gate("crew_node_with_sos_channel", n, "private_app_direct_ch1", expect="notCrewChannel")
    gate("crew_node_with_sos_channel", n, "private_app_direct_ch7", expect="notCrewChannel")
    # Not covered by the rule: other ports on channel 1 (null, or the direct-packet rule).
    for packet_name in ("position_broadcast_ch1", "admin_to_own_node_ch1", "text_direct_ch1",
                        "portnum_255_broadcast_ch1", "portnum_257_broadcast_ch1"):
        gate("crew_node", good, packet_name)
        gate("crew_node_with_sos_channel", n, packet_name,
             expect="extraChannelEnabled" if packets[packet_name]["to"] == "other" else None)
    # On a node whose crew match does not hold, the send gate comes first.
    gate("factory_node", factory, "private_app_direct_ch1", expect="notConfiguredForCrew")
    f5 = copy.deepcopy(factory)
    f5["channels"].append(nc_public_channel(1, "LongFast", 0))
    gate("factory_node_with_sos_channel", f5, "envelope_broadcast_ch1", expect="notConfiguredForCrew")
    gate("other_crew_node", gate_nodes["other_crew_node"], "private_app_to_own_node_ch1", expect="notConfiguredForCrew")
    # A slot the dump did not carry counts as enabled for the direct-packet rule (spec 13.5).
    gate("crew_node_slot_3_missing", {**copy.deepcopy(good), "channels": [good["channels"][0]] + [
        {"index": i, "role": "DISABLED"} for i in (1, 2, 4, 5, 6, 7)]}, "text_direct",
         expect="extraChannelEnabled", complete=False)
    gate("crew_node_slot_3_missing", {**copy.deepcopy(good), "channels": [good["channels"][0]] + [
        {"index": i, "role": "DISABLED"} for i in (1, 2, 4, 5, 6, 7)]}, "envelope_broadcast_ch0", complete=False)
    # A crew key with key id 0 matches its own node only.
    gate("key_id_zero_crew_node", nc_configured_node(K0), "envelope_broadcast_ch0", key=K0)
    gate("key_id_zero_key_on_k1_node", good, "envelope_broadcast_ch0", key=K0, expect="notConfiguredForCrew")
    gate("key_id_zero_crew_node", nc_configured_node(K0), "envelope_broadcast_ch1", key=K0, expect="notCrewChannel")
    gate("key_id_zero_key_on_k1_node", good, "envelope_broadcast_ch1", key=K0, expect="notConfiguredForCrew")

    # Phase 2c live-session spec adversary: 17 more cases whose results follow from the text of 13.5.
    with open(os.path.join(os.path.dirname(__file__), "..", "..", "validation_proposals", "send_gate_current_text.json")) as f:
        for c in json.load(f)["send_gate"]:
            assert nc_send_gate(bytes.fromhex(c["crew_key"]), c["node"], c["packet"]) == c["refusal"], c["name"]
            doc["send_gate"].append(c)

    # Draft 7 (spec 13.4/13.5): while the node is restarting every packet other than the discard reboot is
    # refused with nodeRestarting, the packets the send gate exempts included, but only after the other three
    # reasons. `node_restarting` false or absent changes nothing.
    def restarting_expect(match, packet, extra_enabled):
        private_app, direct = packet["portnum"] == 256, packet["to"] == "other"
        if not match and (private_app or direct):
            return "notConfiguredForCrew"
        if match and private_app and packet["channel"] != 0:
            return "notCrewChannel"
        if direct and extra_enabled:
            return "extraChannelEnabled"
        return "nodeRestarting"

    sos_on_crew = copy.deepcopy(good)
    sos_on_crew["channels"].append(nc_public_channel(1, "LongFast", 0))
    sos_on_factory = copy.deepcopy(factory)
    sos_on_factory["channels"].append(nc_public_channel(1, "LongFast", 0))
    for node_name, node, match, extra in (
            ("restarting_crew_node", good, True, False), ("restarting_factory_node", factory, False, False),
            ("restarting_other_crew_node", gate_nodes["other_crew_node"], False, False),
            ("restarting_slot0_secondary_crew_name_and_psk", gate_nodes["slot0_secondary_crew_name_and_psk"], False, False),
            ("restarting_empty_node", {}, False, False),
            ("restarting_crew_node_with_sos_channel", sos_on_crew, True, True),
            ("restarting_factory_node_with_sos_channel", sos_on_factory, False, True)):
        for packet_name, packet in packets.items():
            gate(node_name, node, packet_name, expect=restarting_expect(match, packet, extra), restarting=True)
    # The exempt packets, named: admin to the own node, the SOS text (TEXT_MESSAGE_APP broadcast on channel 1),
    # PRIVATE_APP on channel 0 of a crew node, a position request. Each is allowed without the flag.
    for packet_name in ("admin_to_own_node", "sos_text_broadcast_ch1", "envelope_broadcast_ch0",
                        "private_app_to_own_node", "position_request_direct"):
        gate("exempt_crew_node", good, packet_name, expect=None)
        gate("exempt_crew_node_restarting_false", good, packet_name, expect=None, restarting=False)
    for packet_name in ("admin_to_own_node", "sos_text_broadcast_ch1", "envelope_broadcast_ch0",
                        "private_app_to_own_node", "position_request_direct"):
        gate("exempt_crew_node_restarting", good, packet_name, expect="nodeRestarting", restarting=True)
    gate("exempt_factory_node", factory, "admin_to_own_node", expect=None)
    gate("exempt_factory_node", factory, "sos_text_broadcast_ch1", expect=None)
    gate("exempt_factory_node_restarting", factory, "admin_to_own_node", expect="nodeRestarting", restarting=True)
    gate("exempt_factory_node_restarting", factory, "sos_text_broadcast_ch1", expect="nodeRestarting", restarting=True)
    # An explicit false keeps every result (a refusing and an allowed packet on a crew and a factory node).
    gate("restarting_false", good, "envelope_broadcast_ch1", expect="notCrewChannel", restarting=False)
    gate("restarting_false", factory, "envelope_broadcast_ch0", expect="notConfiguredForCrew", restarting=False)
    gate("restarting_false", sos_on_crew, "position_request_direct", expect="extraChannelEnabled", restarting=False)
    gate("restarting_false", good, "text_direct", expect=None, restarting=False)
    gate("restarting_false", factory, "admin_to_own_node", expect=None, restarting=False)
    # Precedence, one case each (the order is crew match, crew channel, extra channel, restarting).
    gate("precedence", factory, "envelope_broadcast_ch0", expect="notConfiguredForCrew", restarting=True)
    gate("precedence", good, "envelope_broadcast_ch1", expect="notCrewChannel", restarting=True)
    gate("precedence", sos_on_crew, "private_app_direct_ch1", expect="notCrewChannel", restarting=True)
    gate("precedence", sos_on_crew, "position_request_direct", expect="extraChannelEnabled", restarting=True)
    gate("precedence", sos_on_factory, "text_direct", expect="notConfiguredForCrew", restarting=True)
    gate("precedence_slot_3_missing", {**copy.deepcopy(good), "channels": [good["channels"][0]] + [
        {"index": i, "role": "DISABLED"} for i in (1, 2, 4, 5, 6, 7)]}, "position_request_direct",
         expect="extraChannelEnabled", complete=False, restarting=True)
    gate("precedence_slot_3_missing", {**copy.deepcopy(good), "channels": [good["channels"][0]] + [
        {"index": i, "role": "DISABLED"} for i in (1, 2, 4, 5, 6, 7)]}, "admin_to_own_node",
         expect="nodeRestarting", complete=False, restarting=True)
    gate("key_id_zero_crew_node_restarting", nc_configured_node(K0), "envelope_broadcast_ch0", key=K0,
         expect="nodeRestarting", restarting=True)
    gate("key_id_zero_key_on_k1_node_restarting", good, "envelope_broadcast_ch0", key=K0,
         expect="notConfiguredForCrew", restarting=True)

    # Draft 10 (spec 13.5, "Send gate"): a client that holds a crew key but no personal key of its own
    # (`crew_key` null) has no personal channel, so the personal-channel match never holds, whatever the node
    # carries: it writes no PRIVATE_APP packet and no direct packet (notConfiguredForCrew). Packets to the own
    # node of another port are not gated; while the node is restarting they are nodeRestarting.
    sos_on_crew_n = copy.deepcopy(good)
    sos_on_crew_n["channels"].append(nc_public_channel(1, "LongFast", 0))
    for node_name, node, packet_names in (
            ("no_personal_key_crew_node", good, list(packets)),
            ("no_personal_key_factory_node", factory, ["envelope_broadcast_ch0", "private_app_direct",
                                                       "private_app_to_own_node", "admin_to_own_node",
                                                       "sos_text_broadcast_ch1", "text_direct"]),
            ("no_personal_key_crew_node_with_sos_channel", sos_on_crew_n,
             ["envelope_broadcast_ch0", "envelope_broadcast_ch1", "private_app_direct", "position_request_direct",
              "admin_to_own_node", "sos_text_broadcast_ch1"])):
        only_channels = {"channels": nc_complete(node)["channels"]}
        for packet_name in packet_names:
            packet = packets[packet_name]
            for restarting in (None, True):
                # by the text of 13.5: PRIVATE_APP or a direct packet is refused by the send gate first
                if packet["portnum"] == 256 or packet["to"] == "other":
                    want = "notConfiguredForCrew"
                else:
                    want = "nodeRestarting" if restarting else None
                got = nc_send_gate(None, only_channels, packet, bool(restarting))
                assert got == want, (node_name, packet_name, restarting, got, want)
                case = {"name": f"{node_name}__{packet_name}" + ("__restarting" if restarting else ""),
                        "crew_key": None, "node": only_channels, "packet": packet}
                if restarting is not None:
                    case["node_restarting"] = restarting
                case["refusal"] = got
                doc["send_gate"].append(case)
    for packet_name in ("admin_to_own_node", "envelope_broadcast_ch0"):
        packet = packets[packet_name]
        got = nc_send_gate(None, {"channels": nc_complete(good)["channels"]}, packet, False)
        doc["send_gate"].append({"name": f"no_personal_key_crew_node__{packet_name}__restarting_false",
                                 "crew_key": None, "node": {"channels": nc_complete(good)["channels"]},
                                 "packet": packet, "node_restarting": False, "refusal": got})
        assert got == (None if packet_name == "admin_to_own_node" else "notConfiguredForCrew")

    # Spec 13.4, "The commit": the outcome of a handed-over commit from its answer and the link loss, in ms
    # from the hand-over. Delivered or failed needs the answer at most 10 000 ms after the hand-over and, if
    # the link was lost, not after the loss; everything else is unknown.
    def commit(name, answer_at, res, lost, expect):
        answer = None if answer_at is None else {"at_ms": answer_at, "res": res}
        got = nc_commit_outcome(answer, lost)
        assert got == expect, (name, got, expect)
        doc["commit_outcome"].append({"name": name, "answer": answer, "link_lost_at_ms": lost, "outcome": got})

    commit("res0_at_0", 0, 0, None, "delivered")
    commit("res0_at_1", 1, 0, None, "delivered")
    commit("res0_at_5000", 5000, 0, None, "delivered")
    commit("res0_at_9999", 9999, 0, None, "delivered")
    commit("res0_at_10000", 10000, 0, None, "delivered")
    commit("res0_at_10001", 10001, 0, None, "unknown")
    commit("res0_at_60000", 60000, 0, None, "unknown")
    commit("res1_at_0", 0, 1, None, "failed")
    commit("res1_at_5000", 5000, 1, None, "failed")
    commit("res3_at_9999", 9999, 3, None, "failed")
    commit("res3_at_10000", 10000, 3, None, "failed")
    commit("res7_at_10000", 10000, 7, None, "failed")
    commit("res7_at_10001", 10001, 7, None, "unknown")
    commit("res1_at_10001", 10001, 1, None, "unknown")
    commit("no_answer_no_loss", None, None, None, "unknown")
    commit("no_answer_loss_at_0", None, None, 0, "unknown")
    commit("no_answer_loss_at_300", None, None, 300, "unknown")
    commit("no_answer_loss_at_10000", None, None, 10000, "unknown")
    commit("no_answer_loss_at_20000", None, None, 20000, "unknown")
    commit("res0_at_4000_loss_at_4000", 4000, 0, 4000, "delivered")
    commit("res0_at_4001_loss_at_4000", 4001, 0, 4000, "unknown")
    commit("res0_at_3999_loss_at_4000", 3999, 0, 4000, "delivered")
    commit("res0_at_3000_loss_at_3500", 3000, 0, 3500, "delivered")
    commit("res0_at_0_loss_at_0", 0, 0, 0, "delivered")
    commit("res0_at_1_loss_at_0", 1, 0, 0, "unknown")
    commit("res1_at_3000_loss_at_2999", 3000, 1, 2999, "unknown")
    commit("res1_at_3000_loss_at_3000", 3000, 1, 3000, "failed")
    commit("res3_at_3000_loss_at_3001", 3000, 3, 3001, "failed")
    commit("res7_at_4001_loss_at_4000", 4001, 7, 4000, "unknown")
    commit("res0_at_10000_loss_at_10000", 10000, 0, 10000, "delivered")
    commit("res0_at_10000_loss_at_9999", 10000, 0, 9999, "unknown")
    commit("res0_at_10000_loss_at_10001", 10000, 0, 10001, "delivered")
    commit("res0_at_10001_loss_at_10001", 10001, 0, 10001, "unknown")
    commit("res0_at_5000_loss_at_30000", 5000, 0, 30000, "delivered")
    commit("res1_at_10000_loss_at_10000", 10000, 1, 10000, "failed")
    commit("res1_at_10001_loss_at_20000", 10001, 1, 20000, "unknown")
    commit("res0_at_10001_loss_at_20000", 10001, 0, 20000, "unknown")
    commit("res0_at_0_loss_at_20000", 0, 0, 20000, "delivered")

    # Spec 13.6 step 1 (Draft 6): the precondition on a complete dump (all 8 slots). The crew match is not used.
    def sos_ch(**over):
        ch = {"index": 1, "role": "SECONDARY", "name": "LongFast", "psk": "01", "has_module_settings": True,
              "position_precision": 0, "uplink_enabled": False, "downlink_enabled": False}
        ch.update(over)
        for k in [k for k, v in over.items() if v is None]:  # None drops the key (protobuf default)
            del ch[k]
        return ch

    def sos_node(base, *extra):
        """`base`'s slot 0 plus the given channels at their indices; every other slot DISABLED."""
        chans = [copy.deepcopy(base["channels"][0])] + [copy.deepcopy(c) for c in extra]
        have = {c["index"] for c in chans}
        chans += [{"index": i, "role": "DISABLED"} for i in range(1, 8) if i not in have]
        chans.sort(key=lambda c: c["index"])
        return {"channels": chans}

    def sos_pre(name, node, expect, key=K1):
        got = nc_sos_precondition(node)
        assert got == expect, (name, got, expect)
        doc["sos_precondition"].append({"name": name, "crew_key": hx(key), "node": node, "precondition": expect})

    OK, EXTRA = "ok", "extraChannelsPresent"
    other_crew = copy.deepcopy(good)
    other_crew["channels"][0]["name"] = f"fm{key_id(K2):08x}"
    other_crew["channels"][0]["psk"] = hx(channel_psk(K2))
    slot0_disabled = copy.deepcopy(good)
    slot0_disabled["channels"][0]["role"] = "DISABLED"
    slot0_secondary = copy.deepcopy(good)
    slot0_secondary["channels"][0]["role"] = "SECONDARY"
    sos_pre("crew_node_all_disabled", sos_node(good), OK)
    sos_pre("factory_node_all_disabled", sos_node(factory), OK)
    sos_pre("other_crew_node_all_disabled", sos_node(other_crew), OK)
    sos_pre("factory_node_sos_channel_at_1", sos_node(factory, sos_ch()), OK)
    # The exception holds on any node, a crew node included (the crew match does not change the result).
    sos_pre("crew_node_sos_channel_at_1", sos_node(good, sos_ch()), OK)
    sos_pre("other_crew_node_sos_channel_at_1", sos_node(other_crew, sos_ch()), OK)
    sos_pre("slot0_disabled_crew_name_and_psk_sos_channel_at_1", sos_node(slot0_disabled, sos_ch()), OK)
    sos_pre("slot0_secondary_crew_name_and_psk_sos_channel_at_1", sos_node(slot0_secondary, sos_ch()), OK)
    sos_pre("key_id_zero_crew_node_sos_channel_at_1", sos_node(nc_configured_node(K0), sos_ch()), OK, key=K0)
    sos_pre("key_id_zero_key_on_k1_node_sos_channel_at_1", sos_node(good, sos_ch()), OK, key=K0)  # check-secrets: allow (a vector case name that looks like base64, not a key)
    sos_pre("empty_slot_0_sos_channel_at_1", sos_node({"channels": [{"index": 0, "role": "DISABLED"}]}, sos_ch()), OK)
    # Each field of the SOS channel different, one at a time, on a factory node and on a crew node.
    for label, base in (("factory", factory), ("crew_node", good)):
        def variant(suffix, expect, **over):
            sos_pre(f"{label}_sos_{suffix}", sos_node(base, sos_ch(**over)), expect)

        variant("name_lowercase", EXTRA, name="longfast")
        variant("name_trailing_space", EXTRA, name="LongFast ")
        variant("name_trailing_nul", EXTRA, name="LongFast\u0000")
        variant("name_extra_char", EXTRA, name="LongFast2")
        variant("name_empty", EXTRA, name="")
        variant("name_absent", EXTRA, name=None)
        variant("psk_empty", EXTRA, psk="")
        variant("psk_absent", EXTRA, psk=None)
        variant("psk_expanded_default_key_16_bytes", EXTRA, psk="d4f1bb3a20290759f0bcffabcf4e6901")
        variant("psk_2_bytes_0100", EXTRA, psk="0100")
        variant("psk_2_bytes_0101", EXTRA, psk="0101")
        variant("psk_02", EXTRA, psk="02")
        variant("role_primary", EXTRA, role="PRIMARY")
        variant("role_disabled_with_sos_values", OK, role="DISABLED")
        variant("role_absent_with_sos_values", OK, role=None)
        variant("precision_32", EXTRA, position_precision=32)
        variant("precision_13", EXTRA, position_precision=13)
        variant("module_settings_present_precision_absent", OK, position_precision=None)
        variant("no_module_settings", OK, has_module_settings=False, position_precision=None)
        variant("no_module_settings_stale_precision_32", OK, has_module_settings=False, position_precision=32)
        variant("module_settings_flag_absent_stale_precision_32", OK, has_module_settings=None, position_precision=32)
        variant("uplink_true", OK, uplink_enabled=True)
        variant("downlink_true", OK, downlink_enabled=True)
        variant("uplink_and_downlink_absent", OK, uplink_enabled=None, downlink_enabled=None)
    # Where the SOS channel sits, and what else is enabled.
    for i in (2, 3, 7):
        sos_pre(f"factory_sos_channel_at_{i}_only", sos_node(factory, sos_ch(index=i)), EXTRA)
    sos_pre("crew_node_sos_channel_at_2_only", sos_node(good, sos_ch(index=2)), EXTRA)
    sos_pre("factory_sos_at_1_and_at_2", sos_node(factory, sos_ch(), sos_ch(index=2)), EXTRA)
    sos_pre("factory_sos_at_1_plus_extra_at_3", sos_node(factory, sos_ch(), nc_public_channel(3, "private", 0)), EXTRA)
    sos_pre("factory_sos_at_1_plus_role_only_secondary_at_7", sos_node(factory, sos_ch(), {"index": 7, "role": "SECONDARY"}), EXTRA)
    sos_pre("crew_node_sos_at_1_plus_primary_at_4", sos_node(good, sos_ch(), dict(nc_public_channel(4, "x", 0), role="PRIMARY")), EXTRA)
    sos_pre("factory_sos_at_1_plus_sos_values_disabled_at_2", sos_node(factory, sos_ch(), sos_ch(index=2, role="DISABLED")), OK)
    sos_pre("factory_other_secondary_at_1", sos_node(factory, nc_public_channel(1, "private", 0)), EXTRA)
    sos_pre("factory_other_secondary_with_psk_at_1", sos_node(factory, sos_ch(name="family", psk=hx(channel_psk(K2)))), EXTRA)
    sos_pre("crew_node_other_secondary_at_1", sos_node(good, nc_public_channel(1, "private", 0)), EXTRA)
    sos_pre("crew_node_role_only_secondary_at_1", sos_node(good, {"index": 1, "role": "SECONDARY"}), EXTRA)
    sos_pre("crew_node_role_only_secondary_at_7", sos_node(good, {"index": 7, "role": "SECONDARY"}), EXTRA)
    sos_pre("crew_node_sos_values_disabled_at_1", sos_node(good, sos_ch(role="DISABLED")), OK)
    names = [c["name"] for c in doc["sos_precondition"]]
    assert len(names) == len(set(names))

    doc["sos"] = {
        "add": {"op": "set_channel", "index": 1, "role": "SECONDARY", "name": "LongFast", "psk": "01",
                "position_precision": 0, "uplink_enabled": False, "downlink_enabled": False},
        "remove": {"op": "set_channel", "index": 1, "role": "DISABLED"},
    }
    names = [c["name"] for k in ("plan", "plan_errors", "diff", "connect", "transaction_abort", "send_gate", "commit_outcome", "sos_precondition") for c in doc[k]]
    assert len(names) == len(set(names))
    return doc


