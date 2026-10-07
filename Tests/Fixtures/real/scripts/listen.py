"""Log every packet a USB-connected node hands to its client, one JSON object per line.

    ~/.venvs/meshtastic/bin/python Tests/Fixtures/real/scripts/listen.py --port /dev/cu.usbmodem101 \
        --out ~/lora_hw_private/listen-<name>.jsonl [--duration 600]

Phase 0 bench tool (meshtastic Python library). Lines carry positions, so write them outside
the repo. `channel` is the receiving node's local channel index the packet decoded on; packets
the node cannot decrypt never reach the client.
"""

from __future__ import annotations

import argparse
import base64
import json
import sys
import time

import meshtastic.serial_interface
from pubsub import pub


def summarize(packet: dict) -> dict:
    decoded = packet.get("decoded", {})
    port = decoded.get("portnum")
    out = {
        "t": round(time.time(), 3),
        "id": packet.get("id"),
        "from": packet.get("fromId") or packet.get("from"),
        "to": packet.get("toId") or packet.get("to"),
        "channel": packet.get("channel", 0),
        "port": port,
        "hop_start": packet.get("hopStart"),
        "hop_limit": packet.get("hopLimit"),
        "relay_node": packet.get("relayNode"),
        "want_ack": packet.get("wantAck", False),
        "rx_snr": packet.get("rxSnr"),
        "rx_rssi": packet.get("rxRssi"),
        "pki": packet.get("pkiEncrypted", False),
        "request_id": decoded.get("requestId"),
        "want_response": decoded.get("wantResponse", False),
    }
    if port == "POSITION_APP":
        pos = decoded.get("position", {})
        out["position"] = {k: pos.get(k) for k in (
            "latitudeI", "longitudeI", "altitude", "time", "precisionBits", "satsInView", "PDOP", "locationSource")}
    elif port == "TEXT_MESSAGE_APP":
        out["text"] = decoded.get("text")
    elif port == "ROUTING_APP":
        out["routing"] = decoded.get("routing")
    elif port == "TELEMETRY_APP":
        out["telemetry"] = decoded.get("telemetry")
    elif port == "PRIVATE_APP":
        raw = decoded.get("payload", b"")
        out["payload_len"] = len(raw)
        out["payload_b64"] = base64.b64encode(raw).decode()
    elif port == "NODEINFO_APP":
        user = decoded.get("user", {})
        out["user"] = {k: user.get(k) for k in ("id", "longName", "shortName", "hwModel", "role")}
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--duration", type=float, default=0, help="seconds; 0 = until Ctrl-C")
    args = ap.parse_args()

    log = open(args.out, "a", buffering=1)

    def on_receive(packet, interface):  # noqa: ARG001 (pubsub signature)
        line = json.dumps(summarize(packet), default=str)
        log.write(line + "\n")
        print(line, flush=True)

    pub.subscribe(on_receive, "meshtastic.receive")
    iface = meshtastic.serial_interface.SerialInterface(devPath=args.port)
    me = iface.getMyNodeInfo() or {}
    print(json.dumps({"t": time.time(), "listening_as": me.get("user", {}).get("id")}), flush=True)
    try:
        end = time.time() + args.duration if args.duration else None
        while end is None or time.time() < end:
            time.sleep(0.5)
    except KeyboardInterrupt:
        pass
    finally:
        iface.close()
        log.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
