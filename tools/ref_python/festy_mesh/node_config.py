"""Node configuration, layout crew-only (spec section 13). Pure functions, no I/O.

Operations and node state use the JSON form of spec section 10 (`node_config.json`):
ops are dicts with an "op" key, PSKs are lowercase hex, enum values are their names.
The node only ever gets channel_psk and the channel name, never the crew key.
"""

from __future__ import annotations

from typing import Any

from .crew import CrewKey

LAYOUT = "crew-only"
PIN_MIN = 10 ** 5
PIN_MAX = 10 ** 6 - 1
LONG_NAME_MAX_BYTES = 39
SHORT_NAME_MAX_BYTES = 4
CREW_POSITION_PRECISION = 32
CHANNEL_SLOTS = 8

# ASCII whitespace as the firmware sees it (spec 13.2); U+00A0 and other Unicode spaces are not.
_ASCII_WHITESPACE = frozenset(" \t\n\v\f\r")
_OPTION_KEYS = frozenset(("ble_pin", "owner_long_name", "owner_short_name", "development_keep_node_pin"))

# Name of enum value 0 for every planned enum field: an absent field has this value (spec 10).
_ENUM_ZERO = {
    ("device", "role"): "CLIENT",
    ("device", "rebroadcast_mode"): "ALL",
    ("lora", "region"): "UNSET",
    ("lora", "modem_preset"): "LONG_FAST",
    ("position", "gps_mode"): "DISABLED",
    ("bluetooth", "mode"): "RANDOM_PIN",
}
_CHANNEL_ROLE_ZERO = "DISABLED"

# Operations 4 to 8 of spec 13.3, fields in plan order. bluetooth.fixed_pin is added only with a PIN.
_SECTIONS: tuple[tuple[str, str, tuple[tuple[str, Any], ...]], ...] = (
    ("set_config", "device", (("role", "CLIENT"), ("rebroadcast_mode", "ALL"))),
    ("set_config", "lora", (("region", "US"), ("use_preset", True), ("modem_preset", "LONG_FAST"),
                            ("hop_limit", 3), ("channel_num", 20))),
    ("set_config", "position", (("gps_mode", "ENABLED"), ("gps_update_interval", 120),
                                ("position_broadcast_secs", 120), ("position_broadcast_smart_enabled", True),
                                ("broadcast_smart_minimum_distance", 25))),
    ("set_config", "bluetooth", (("enabled", True), ("mode", "FIXED_PIN"))),
    ("set_module_config", "telemetry", (("environment_measurement_enabled", False),
                                        ("environment_screen_enabled", False),
                                        ("device_telemetry_enabled", True),
                                        ("device_update_interval", 1800))),
)


class NodeConfigError(Exception):
    """code is one of the exact spec strings (missingPin, badPin, badOwnerName)."""

    def __init__(self, code: str) -> None:
        super().__init__(code)
        self.code = code


# ---- inputs (13.2) ---------------------------------------------------------------

def _valid_name(name: Any, max_bytes: int) -> bool:
    if not isinstance(name, str):
        return False
    try:
        raw = name.encode("utf-8")
    except UnicodeEncodeError:  # lone surrogate: not text
        return False
    if not 1 <= len(raw) <= max_bytes:
        return False
    if all(c in _ASCII_WHITESPACE for c in name):
        return False
    return not any(ord(c) < 0x20 or ord(c) == 0x7F for c in name)


def validate_options(options: dict) -> tuple[int | None, tuple[str, str] | None]:
    """(pin or None, (long_name, short_name) or None). PIN is checked first, then the owner.

    A key that is absent or None counts as not given.
    """
    if not isinstance(options, dict):
        raise TypeError("options must be a dict")
    unknown = set(options) - _OPTION_KEYS
    if unknown:
        raise ValueError(f"unknown options: {sorted(unknown)}")

    keep_pin = options.get("development_keep_node_pin")
    if keep_pin is None:
        keep_pin = False
    if not isinstance(keep_pin, bool):
        raise ValueError("development_keep_node_pin must be a bool")

    pin = options.get("ble_pin")
    if pin is None:
        if not keep_pin:
            raise NodeConfigError("missingPin")
    else:
        # bool is an int in Python but never a PIN
        if (not isinstance(pin, int) or isinstance(pin, bool) or
                not PIN_MIN <= pin <= PIN_MAX or pin == 123456):
            raise NodeConfigError("badPin")

    long_name, short_name = options.get("owner_long_name"), options.get("owner_short_name")
    owner = None
    if long_name is not None or short_name is not None:
        if not (_valid_name(long_name, LONG_NAME_MAX_BYTES) and _valid_name(short_name, SHORT_NAME_MAX_BYTES)):
            raise NodeConfigError("badOwnerName")
        owner = (long_name, short_name)
    return pin, owner


# ---- the plan (13.3) ---------------------------------------------------------------

def crew_channel_op(crew_key: CrewKey) -> dict:
    """Operation 1: the crew channel as PRIMARY at index 0."""
    return {"op": "set_channel", "index": 0, "role": "PRIMARY", "name": crew_key.channel_name,
            "psk": crew_key.channel_psk.hex(), "position_precision": CREW_POSITION_PRECISION,
            "uplink_enabled": False, "downlink_enabled": False}


def removal_op(index: int) -> dict:
    """A removed channel is written as DISABLED with empty settings."""
    return {"op": "set_channel", "index": index, "role": "DISABLED"}


def _settings_ops(pin: int | None, owner: tuple[str, str] | None) -> list[tuple[str, str, dict]]:
    """Operations 4 to 9 as (op, section, planned fields); set_owner uses section "owner"."""
    out = []
    for op, section, fields in _SECTIONS:
        planned = dict(fields)
        if section == "bluetooth" and pin is not None:
            planned["fixed_pin"] = pin
        out.append((op, section, planned))
    if owner is not None:
        out.append(("set_owner", "owner", {"long_name": owner[0], "short_name": owner[1]}))
    return out


def _write_op(op: str, section: str, fields: dict) -> dict:
    if op == "set_owner":
        return {"op": op, "fields": dict(fields)}
    return {"op": op, "section": section, "fields": dict(fields)}


def build_plan(crew_key: CrewKey, options: dict) -> list[dict]:
    """The full ordered plan; raises NodeConfigError for invalid options."""
    pin, owner = validate_options(options)
    steps = [crew_channel_op(crew_key), {"op": "remove_channels_above", "index": 0},
             {"op": "begin_edit_settings"}]
    steps += [_write_op(op, section, fields) for op, section, fields in _settings_ops(pin, owner)]
    steps.append({"op": "commit_edit_settings"})
    return steps


# ---- reading the node, checks and writes (13.4) -------------------------------------

def _obj(parent: dict, key: str) -> dict:
    """A sub-object of the node state; absent means all defaults."""
    value = parent.get(key)
    if value is None:
        return {}
    if not isinstance(value, dict):
        raise ValueError(f"node state {key!r} must be an object")
    return value


def _channels(node_state: dict) -> dict[int, dict]:
    raw = node_state.get("channels")
    if raw is None:
        return {}
    if not isinstance(raw, list):
        raise ValueError("node state channels must be a list")
    out: dict[int, dict] = {}
    for ch in raw:
        if not isinstance(ch, dict):
            raise ValueError("channel must be an object")
        index = ch.get("index")
        if not isinstance(index, int) or isinstance(index, bool) or not 0 <= index < CHANNEL_SLOTS:
            raise ValueError(f"channel index must be 0 to {CHANNEL_SLOTS - 1}, got {index!r}")
        if index in out:
            raise ValueError(f"duplicate channel index {index}")
        out[index] = ch
    return out


def _same(planned: Any, current: Any) -> bool:
    """Equal with the same JSON type: false is not 0, 1 is not true."""
    return type(planned) is type(current) and planned == current


def _default(section: str, field: str, planned: Any) -> Any:
    if isinstance(planned, bool):
        return False
    if isinstance(planned, int):
        return 0
    return _ENUM_ZERO.get((section, field), "")


def _channel_role(ch: dict) -> Any:
    return ch.get("role", _CHANNEL_ROLE_ZERO)


def _crew_channel_differs(crew_key: CrewKey, ch: dict) -> list[str]:
    differs = []
    if not _same("PRIMARY", _channel_role(ch)):
        differs.append("channel[0].role")
    if not _same(crew_key.channel_name, ch.get("name", "")):
        differs.append("channel[0].name")
    psk = ch.get("psk", "")
    if not isinstance(psk, str):
        raise ValueError("channel psk must be hex")
    if bytes.fromhex(psk) != crew_key.channel_psk:
        differs.append("channel[0].psk")
    # without module_settings the precision counts as 0 and differs, whatever the field says
    has_settings = ch.get("has_module_settings", False) is True
    if not has_settings or not _same(CREW_POSITION_PRECISION, ch.get("position_precision", 0)):
        differs.append("channel[0].position_precision")
    for flag in ("uplink_enabled", "downlink_enabled"):
        if not _same(False, ch.get(flag, False)):
            differs.append(f"channel[0].{flag}")
    return differs


def _owner_bytes(value: Any) -> bytes | None:
    return value.encode("utf-8", "surrogatepass") if isinstance(value, str) else None


def diff(crew_key: CrewKey, options: dict, node_state: dict) -> tuple[list[str], list[dict]]:
    """(differing setting ids in plan order, idempotent writes in plan order)."""
    pin, owner = validate_options(options)
    if not isinstance(node_state, dict):
        raise TypeError("node state must be a dict")
    channels = _channels(node_state)
    config, module_config = _obj(node_state, "config"), _obj(node_state, "module_config")

    differs = _crew_channel_differs(crew_key, channels.get(0, {}))
    writes = [crew_channel_op(crew_key)] if differs else []

    extra = [i for i in range(1, CHANNEL_SLOTS) if not _same(_CHANNEL_ROLE_ZERO, _channel_role(channels.get(i, {})))]
    differs += [f"channel[{i}].role" for i in extra]
    writes += [removal_op(i) for i in reversed(extra)]

    section_writes = []
    for op, section, fields in _settings_ops(pin, owner):
        if op == "set_owner":
            current = _obj(node_state, "owner")
            changed = [f for f, v in fields.items() if _owner_bytes(current.get(f, "")) != _owner_bytes(v)]
        else:
            current = _obj(module_config if op == "set_module_config" else config, section)
            changed = [f for f, v in fields.items() if not _same(v, current.get(f, _default(section, f, v)))]
        if changed:
            differs += [f"{section}.{f}" for f in changed]
            section_writes.append(_write_op(op, section, fields))
    if section_writes:
        writes += [{"op": "begin_edit_settings"}, *section_writes, {"op": "commit_edit_settings"}]
    return differs, writes


# ---- SOS (13.6) ------------------------------------------------------------------------

def sos_add_op() -> dict:
    """Step 2: the public LongFast channel at index 1, default key 01, no positions."""
    return {"op": "set_channel", "index": 1, "role": "SECONDARY", "name": "LongFast", "psk": "01",
            "position_precision": 0, "uplink_enabled": False, "downlink_enabled": False}


def sos_remove_op() -> dict:
    """Step 4: index 1 back to DISABLED (operation 2)."""
    return removal_op(1)


_PORTNUM_PRIVATE_APP = 256
_PACKET_KEYS = frozenset(("portnum", "to", "channel"))
_PACKET_TO = frozenset(("broadcast", "own", "other"))


def _crew_match(crew_key: CrewKey | None, channels: dict[int, dict]) -> bool:
    """Section 13.5 crew match: slot 0 present with this crew's name and PSK and role PRIMARY.

    A missing slot 0, or one that is DISABLED, SECONDARY or has no role, never matches.
    Draft 10: the key is the client's own personal key; None (a client that holds a crew key
    but no personal key of its own) has no personal channel, so the match never holds.
    """
    if crew_key is None:
        return False
    channel0 = channels.get(0)
    if not isinstance(channel0, dict):
        return False
    if not _same(crew_key.channel_name, channel0.get("name", "")):
        return False
    psk = channel0.get("psk", "")
    if not isinstance(psk, str):
        raise ValueError("channel psk must be hex")
    if bytes.fromhex(psk) != crew_key.channel_psk:
        return False
    return _same("PRIMARY", _channel_role(channel0))


def connect_guard_writes(crew_key: CrewKey | None, node_state: dict) -> tuple[bool, list[dict]]:
    """Section 13.5 connect guard: (crew_match, removal writes)."""
    if not isinstance(node_state, dict):
        raise TypeError("node state must be a dict")
    channels = _channels(node_state)
    if not _crew_match(crew_key, channels):
        return False, []
    extra = [i for i in range(1, CHANNEL_SLOTS) if not _same(_CHANNEL_ROLE_ZERO, _channel_role(channels.get(i, {})))]
    return True, [removal_op(i) for i in reversed(extra)]


def _is_int(v: Any) -> bool:
    return isinstance(v, int) and not isinstance(v, bool)


def send_gate(crew_key: CrewKey | None, node_state: dict, packet: dict,
              node_restarting: bool = False) -> str | None:
    """Section 13.5: None (allowed), "notConfiguredForCrew", "notCrewChannel", "extraChannelEnabled"
    or "nodeRestarting".

    Draft 10: `crew_key` is the client's own personal key, or None for a client that holds a
    crew key but no personal key of its own: the personal-channel match then never holds, so
    every PRIVATE_APP packet and every direct packet is "notConfiguredForCrew".

    packet = {"portnum": int, "to": "broadcast"|"own"|"other", "channel": int}.
    When several rules refuse a packet the reason is, in this order: the send gate (the crew
    match does not hold), the crew-channel rule (PRIVATE_APP on a channel other than 0, only
    where the crew match holds), the direct-packet rule, node restarting.
    node_restarting is True while the node is restarting (section 13.4) and the packet is not
    the discard reboot: every packet is then refused, whatever its port, to and channel (the
    ones the other rules let through included), but only after the other three reasons.
    """
    if not isinstance(node_restarting, bool):
        raise TypeError("node_restarting must be a bool")
    if not isinstance(node_state, dict):
        raise TypeError("node state must be a dict")
    if not isinstance(packet, dict):
        raise TypeError("packet must be a dict")
    if set(packet) != _PACKET_KEYS:
        raise ValueError(f"packet keys must be exactly {sorted(_PACKET_KEYS)}")
    portnum, to, channel = packet["portnum"], packet["to"], packet["channel"]
    if not _is_int(portnum) or not 0 <= portnum < 2 ** 32:
        raise ValueError(f"portnum must be a uint32, got {portnum!r}")
    if not isinstance(to, str) or to not in _PACKET_TO:
        raise ValueError(f"to must be one of {sorted(_PACKET_TO)}, got {to!r}")
    if not _is_int(channel) or not 0 <= channel < CHANNEL_SLOTS:
        raise ValueError(f"channel must be 0 to {CHANNEL_SLOTS - 1}, got {channel!r}")

    channels = _channels(node_state)
    direct = to == "other"
    private_app = portnum == _PORTNUM_PRIVATE_APP
    crew_match = _crew_match(crew_key, channels)
    # Send gate: PRIVATE_APP whatever its to and channel, and any direct packet of any port.
    if not crew_match and (private_app or direct):
        return "notConfiguredForCrew"
    # Crew-channel rule: where the crew match holds, a PRIVATE_APP packet belongs on channel 0.
    if crew_match and private_app and channel != 0:
        return "notCrewChannel"
    # Direct-packet rule: a slot the dump did not carry counts as enabled (unlike the diff,
    # where it counts as DISABLED).
    if direct and any(i not in channels or not _same(_CHANNEL_ROLE_ZERO, _channel_role(channels[i]))
                      for i in range(1, CHANNEL_SLOTS)):
        return "extraChannelEnabled"
    # Node restarting: last, and for every packet (the send gate's exemptions do not apply).
    if node_restarting:
        return "nodeRestarting"
    return None


# ---- SOS precondition (13.6 step 1) ----------------------------------------------------

SOS_NAME = "LongFast"  # bytes 4c6f6e6746617374
SOS_PSK = b"\x01"


def _is_sos_channel(ch: dict) -> bool:
    """The channel step 2 writes: SECONDARY, name LongFast, psk 01, position precision 0.

    A channel without module_settings counts as precision 0; uplink/downlink do not count.
    """
    if not _same("SECONDARY", _channel_role(ch)):
        return False
    if not _same(SOS_NAME, ch.get("name", "")):
        return False
    psk = ch.get("psk", "")
    if not isinstance(psk, str):
        raise ValueError("channel psk must be hex")
    if bytes.fromhex(psk) != SOS_PSK:
        return False
    if ch.get("has_module_settings", False) is not True:
        return True
    return _same(0, ch.get("position_precision", 0))


def sos_precondition(node_state: dict) -> str:
    """Section 13.6 step 1: "ok" or "extraChannelsPresent".

    ok when no channel at index 1 to 7 is enabled, or when the only one is the SOS channel at
    index 1. The crew match plays no part. The dump must list all 8 slots (an incomplete dump
    is not a precondition case: the caller re-reads it, section 13.4), else ValueError.
    """
    if not isinstance(node_state, dict):
        raise TypeError("node state must be a dict")
    channels = _channels(node_state)
    if set(channels) != set(range(CHANNEL_SLOTS)):
        raise ValueError("the dump must list all 8 channel slots")
    enabled = [i for i in range(1, CHANNEL_SLOTS) if not _same(_CHANNEL_ROLE_ZERO, _channel_role(channels[i]))]
    if enabled == [] or (enabled == [1] and _is_sos_channel(channels[1])):
        return "ok"
    return "extraChannelsPresent"


def transaction_abort_sent(crew_key: CrewKey, options: dict, node_state: dict, fail_at: int,
                           outcome: str | None = None) -> list[dict]:
    """Section 13.4: writes sent when the write at fail_at fails.

    outcome None: the write failed (a non-zero res, ...). outcome "unknown": the commit was
    handed over and no answer came in time; only valid with fail_at at the commit's index, and
    `sent` is the same as for a failed commit. Any other combination raises ValueError.
    """
    _, writes = diff(crew_key, options, node_state)
    if not isinstance(fail_at, int) or isinstance(fail_at, bool) or fail_at < 0 or fail_at >= len(writes):
        raise ValueError("fail_at out of range")
    if outcome is not None:
        if outcome != "unknown":
            raise ValueError(f"outcome must be 'unknown' when present, got {outcome!r}")
        if writes[fail_at]["op"] != "commit_edit_settings":
            raise ValueError("outcome is only valid with fail_at at the commit's index")
    sent = writes[:fail_at + 1]
    begin_index = next((i for i, op in enumerate(writes) if op["op"] == "begin_edit_settings"), None)
    if begin_index is not None and fail_at >= begin_index:
        sent.append({"op": "reboot", "seconds": 2})
    return sent


# ---- The commit's outcome (13.4, "The commit") ------------------------------------------

COMMIT_ANSWER_WINDOW_MS = 10_000


def commit_outcome(answer: dict | None, link_lost_at_ms: int | None) -> str:
    """Section 13.4: "delivered", "failed" or "unknown" for a commit that was handed to the node.

    answer is None (no QueueStatus for the commit ever arrived) or {"at_ms", "res"}; times are
    milliseconds from the hand-over, link_lost_at_ms is None or when the link loss was processed.
    The answer counts only if it came at most 10 000 ms (inclusive) after the hand-over and, if
    the link was lost, not after the loss (the same time counts). Then res 0 is delivered and any
    other res failed; everything else is unknown (fixed at the loss or at 10 000 ms, so a later
    answer is ignored).
    """
    if link_lost_at_ms is not None and (not _is_int(link_lost_at_ms) or link_lost_at_ms < 0):
        raise ValueError(f"link_lost_at_ms must be null or a non-negative integer, got {link_lost_at_ms!r}")
    if answer is None:
        return "unknown"
    if not isinstance(answer, dict) or set(answer) != {"at_ms", "res"}:
        raise ValueError("answer must be null or an object with exactly at_ms and res")
    at_ms, res = answer["at_ms"], answer["res"]
    if not _is_int(at_ms) or at_ms < 0:
        raise ValueError(f"at_ms must be a non-negative integer, got {at_ms!r}")
    if not _is_int(res):
        raise ValueError(f"res must be an integer, got {res!r}")
    if at_ms > COMMIT_ANSWER_WINDOW_MS or (link_lost_at_ms is not None and at_ms > link_lost_at_ms):
        return "unknown"
    return "delivered" if res == 0 else "failed"
