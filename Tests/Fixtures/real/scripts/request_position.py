"""Send one native position request (POSITION_APP, want_response) and log everything that comes back.

    ~/.venvs/meshtastic/bin/python Tests/Fixtures/real/scripts/request_position.py --port /dev/cu.usbmodem101 \
        --dest '!0a655e95' --channel 0 --out ~/lora_hw_private/step5.jsonl [--wait 90]

Phase 0 bench tool. Prints a summary without coordinates (only whether lat/lon are present);
the JSONL log has the full packets, so keep it outside the repo. The firmware answers at most
one position request every 3 minutes (PositionModule::allocReply, v2.7.26).
"""

from __future__ import annotations

import argparse
import json
import sys
import time

import meshtastic.serial_interface
from meshtastic.protobuf import mesh_pb2, portnums_pb2
from pubsub import pub

sys.path.insert(0, __file__.rsplit("/", 1)[0])
from listen import summarize  # noqa: E402


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", required=True)
    ap.add_argument("--dest", required=True)
    ap.add_argument("--channel", type=int, default=0)
    ap.add_argument("--out", required=True)
    ap.add_argument("--wait", type=float, default=90)
    args = ap.parse_args()

    log = open(args.out, "a", buffering=1)
    sent: dict = {}

    def emit(kind: str, d: dict) -> None:
        log.write(json.dumps({"kind": kind, **d}, default=str) + "\n")
        brief = {k: v for k, v in d.items() if k not in ("position", "payload_b64", "telemetry")}
        if "position" in d:
            p = d["position"] or {}
            brief["position"] = {"has_latlon": p.get("latitudeI") is not None, "precisionBits": p.get("precisionBits"),
                                 "time": p.get("time"), "sats": p.get("satsInView")}
        print(kind, json.dumps(brief, default=str), flush=True)

    def on_receive(packet, interface):  # noqa: ARG001
        d = summarize(packet)
        d["dt_since_send"] = round(d["t"] - sent["t"], 3) if sent else None
        emit("rx", d)

    def on_response(packet):
        d = summarize(packet)
        d["dt_since_send"] = round(d["t"] - sent["t"], 3) if sent else None
        emit("response", d)

    pub.subscribe(on_receive, "meshtastic.receive")
    iface = meshtastic.serial_interface.SerialInterface(devPath=args.port)
    try:
        sent["t"] = time.time()
        pkt = iface.sendData(mesh_pb2.Position(), destinationId=args.dest, portNum=portnums_pb2.PortNum.POSITION_APP,
                             wantAck=False, wantResponse=True, onResponse=on_response, channelIndex=args.channel)
        emit("sent", {"t": sent["t"], "id": pkt.id, "to": args.dest, "channel": args.channel,
                      "hop_limit": pkt.hop_limit, "want_response": True})
        end = time.time() + args.wait
        while time.time() < end:
            time.sleep(0.5)
    finally:
        iface.close()
        log.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
