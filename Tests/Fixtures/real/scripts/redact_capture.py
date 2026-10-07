"""Make a raw capture (meshctl record / record_admin.py format) safe to commit.

    ~/.venvs/meshtastic/bin/python Tests/Fixtures/real/scripts/redact_capture.py \
        ~/lora_hw_private/cap/<name> Tests/Fixtures/real/<name> --own !f1b1cefe --own !0a655e95

On top of what CaptureRedaction does (PSKs, BLE PIN, private key zeroed, same length), this blanks:
- every coordinate: Position / PositionLite / Waypoint latitude, longitude and altitudes are set
  to 0 (fields stay present), in FromRadio packets, node_info entries and admin messages;
- the payload of every packet the node could not decrypt (zeroed, same length). Public LongFast
  traffic uses a well-known key, so those bytes would otherwise give away strangers' positions;
- other people's names (long name "redacted", short name "RDCT"; node numbers and keys stay);
- the text of debug lines (the firmware logs coordinates in plain text); entries stay, note
  "<debug text removed>".
Frames that need no change are copied byte for byte. Changed entries get "redacted" in the note.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import sys

from meshtastic.protobuf import admin_pb2, mesh_pb2, portnums_pb2

POS_FIELDS = ("latitude_i", "longitude_i", "altitude", "altitude_hae", "altitude_geoidal_separation")


def blank_position(pos) -> bool:
    changed = False
    for f in POS_FIELDS:
        if f in pos.DESCRIPTOR.fields_by_name and getattr(pos, f):
            setattr(pos, f, 0)
            changed = True
    return changed


def blank_user(user, own: set[int], num: int) -> bool:
    if num in own or not (user.long_name or user.short_name):
        return False
    user.long_name, user.short_name = "redacted", "RDCT"
    return True


def redact_channel(ch) -> bool:
    psk = ch.settings.psk
    if len(psk) > 1 and any(psk):
        ch.settings.psk = bytes(len(psk))
        return True
    return False


def redact_config(cfg) -> bool:
    which = cfg.WhichOneof("payload_variant")
    if which == "bluetooth" and cfg.bluetooth.fixed_pin:
        cfg.bluetooth.fixed_pin = 0
        return True
    if which == "security" and any(cfg.security.private_key):
        cfg.security.private_key = bytes(len(cfg.security.private_key))
        return True
    return False


def redact_admin(admin) -> bool:
    which = admin.WhichOneof("payload_variant")
    if which in ("get_channel_response", "set_channel"):
        return redact_channel(getattr(admin, which))
    if which in ("get_config_response", "set_config"):
        return redact_config(getattr(admin, which))
    if which == "set_fixed_position":
        return blank_position(admin.set_fixed_position)
    return False


def redact_packet(pkt, own: set[int]) -> bool:
    which = pkt.WhichOneof("payload_variant")
    if which == "encrypted":
        if any(pkt.encrypted):
            pkt.encrypted = bytes(len(pkt.encrypted))
            return True
        return False
    if which != "decoded":
        return False
    d = pkt.decoded
    port = d.portnum
    msg = None
    if port == portnums_pb2.PortNum.POSITION_APP:
        msg = mesh_pb2.Position()
        fn = blank_position
    elif port == portnums_pb2.PortNum.WAYPOINT_APP:
        msg = mesh_pb2.Waypoint()
        fn = blank_position
    elif port == portnums_pb2.PortNum.NODEINFO_APP:
        msg = mesh_pb2.User()
        fn = lambda u: blank_user(u, own, getattr(pkt, "from"))  # noqa: E731
    elif port == portnums_pb2.PortNum.ADMIN_APP:
        msg = admin_pb2.AdminMessage()
        fn = redact_admin
    if msg is None or not d.payload:
        return False
    try:
        msg.ParseFromString(d.payload)
    except Exception:
        return False
    if not fn(msg):
        return False
    d.payload = msg.SerializeToString()
    return True


def redact_from(data: bytes, own: set[int]) -> bytes | None:
    fr = mesh_pb2.FromRadio()
    fr.ParseFromString(data)
    which = fr.WhichOneof("payload_variant")
    changed = False
    if which == "packet":
        changed = redact_packet(fr.packet, own)
    elif which == "node_info":
        ni = fr.node_info
        changed = blank_position(ni.position) if ni.HasField("position") else False
        changed = blank_user(ni.user, own, ni.num) or changed
    elif which == "channel":
        changed = redact_channel(fr.channel)
    elif which == "config":
        changed = redact_config(fr.config)
    return fr.SerializeToString() if changed else None


def redact_to(data: bytes, own: set[int]) -> bytes | None:
    tr = mesh_pb2.ToRadio()
    tr.ParseFromString(data)
    if tr.WhichOneof("payload_variant") == "packet" and redact_packet(tr.packet, own):
        return tr.SerializeToString()
    return None


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("src")
    ap.add_argument("dst")
    ap.add_argument("--own", action="append", default=[], help="node id whose names stay, e.g. !f1b1cefe")
    args = ap.parse_args()
    own = {int(o.lstrip("!"), 16) for o in args.own}
    src, dst = os.path.expanduser(args.src), args.dst
    if os.path.exists(dst):
        shutil.rmtree(dst)
    os.makedirs(dst)
    counts = {"frames": 0, "changed": 0, "debug_removed": 0}
    files = [json.loads(line).get("file") for line in open(os.path.join(src, "index.jsonl"))]
    files = [f for f in files if f]
    if len(files) != len(set(files)):
        sys.exit(f"{src}: two index entries share a frame file; re-record")
    with open(os.path.join(src, "index.jsonl")) as fin, open(os.path.join(dst, "index.jsonl"), "w") as fout:
        for line in fin:
            e = json.loads(line)
            if e["dir"] == "debug":
                e["note"], e["bytes"] = "<debug text removed>", 0
                counts["debug_removed"] += 1
            elif e["dir"] in ("from", "to") and e.get("file"):
                data = open(os.path.join(src, e["file"]), "rb").read()
                new = (redact_from if e["dir"] == "from" else redact_to)(data, own)
                counts["frames"] += 1
                if new is not None:
                    data = new
                    counts["changed"] += 1
                    if "redacted" not in (e.get("note") or ""):
                        e["note"] = "redacted" if not e.get("note") else e["note"] + "; redacted"
                e["bytes"] = len(data)
                with open(os.path.join(dst, e["file"]), "wb") as f:
                    f.write(data)
            fout.write(json.dumps(e, separators=(",", ":")) + "\n")
    print(f"{dst}: {counts['frames']} frames, {counts['changed']} changed, {counts['debug_removed']} debug lines emptied")
    return 0


if __name__ == "__main__":
    sys.exit(main())
