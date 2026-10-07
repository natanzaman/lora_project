"""Phase 0 step 6: PRIVATE_APP (256) payload size and want_ack behaviour on real radios.

Three stages, because sealing needs the Python reference venv and sending needs the meshtastic venv:

    PYTHONPATH=tools/ref_python tools/ref_python/.venv/bin/python Tests/Fixtures/real/scripts/payload_test.py \
        seal --crew-file ~/lora_hw_private/test-crew.invite --from-node 4054961918 --out ~/lora_hw_private/step6-plan.json
    ~/.venvs/meshtastic/bin/python Tests/Fixtures/real/scripts/payload_test.py \
        send --port /dev/cu.usbmodem101 --plan ~/lora_hw_private/step6-plan.json --dm '!0a655e95' \
        --out ~/lora_hw_private/step6.jsonl
    PYTHONPATH=tools/ref_python tools/ref_python/.venv/bin/python Tests/Fixtures/real/scripts/payload_test.py \
        open --crew-file ~/lora_hw_private/test-crew.invite --log ~/lora_hw_private/step6.jsonl

Sizes up to 232 are real sealed text envelopes (the largest valid envelope is 232 bytes); 233 and up
are random bytes, because no valid envelope is that long. Payloads above 233 bypass the Python
library's own 233-byte check so the node's behaviour is what gets measured. Sends one packet at a
time and waits for its result: modest traffic. Keep the logs outside the repo.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time

# Firmware v2.7.26: the encoded Data (portnum 3 bytes, payload tag + 2-byte length, the 2-byte
# bitfield the node adds to packets it originates) must fit 255 - 16 header bytes, so the payload
# limit is 231 for broadcasts and 219 for PKI-encrypted DMs (12 more bytes). Measured in step 6.
BROADCAST_SIZES = [100, 200, 231, 232, 233]
DM_SIZES = [100, 200, 219, 220]


def cmd_seal(args) -> int:
    from festy_mesh.envelope import seal
    from festy_mesh.qr import decode_invite

    crew, _ = decode_invite(open(os.path.expanduser(args.crew_file)).read().strip())
    by_len: dict[int, tuple[int, str]] = {}
    sent_at = int(time.time() * 1000)
    for n in range(1, 181):
        env = seal(crew, args.from_node, "text", {"sent_at_ms": sent_at, "text": "x" * n})
        by_len.setdefault(len(env), (n, env.hex()))
    plan = []
    for kind, sizes in (("broadcast", args.broadcast_sizes), ("dm", args.dm_sizes)):
        for size in sizes:
            if size in by_len:
                n, hexed = by_len[size]
                plan.append({"kind": kind, "size": size, "sealed": True, "text_len": n, "payload_hex": hexed})
            else:
                plan.append({"kind": kind, "size": size, "sealed": False, "payload_hex": os.urandom(size).hex()})
    json.dump(plan, open(os.path.expanduser(args.out), "w"), indent=1)
    for p in plan:
        print(p["kind"], p["size"], "sealed text %d chars" % p["text_len"] if p["sealed"] else "random bytes")
    return 0


def cmd_send(args) -> int:
    import meshtastic.serial_interface
    from meshtastic.protobuf import mesh_pb2, portnums_pb2
    from pubsub import pub

    plan = json.load(open(os.path.expanduser(args.plan)))
    log = open(os.path.expanduser(args.out), "a", buffering=1)
    routing: list[dict] = []
    echoes: list[dict] = []

    def on_rx(packet, interface):  # noqa: ARG001
        d = packet.get("decoded", {})
        if d.get("portnum") == "ROUTING_APP":
            routing.append({"t": time.time(), "from": packet.get("from"), "to": packet.get("to"),
                            "request_id": d.get("requestId"),
                            "error": d.get("routing", {}).get("errorReason", "NONE"),
                            "hop_start": packet.get("hopStart"), "rx_snr": packet.get("rxSnr")})
        elif d.get("portnum") == "PRIVATE_APP":
            echoes.append({"t": time.time(), "from": packet.get("from"), "id": packet.get("id"),
                           "len": len(d.get("payload", b""))})

    pub.subscribe(on_rx, "meshtastic.receive")
    iface = meshtastic.serial_interface.SerialInterface(devPath=args.port)
    me = iface.myInfo.my_node_num
    dm_num = int(args.dm.lstrip("!"), 16)
    try:
        for p in plan:
            payload = bytes.fromhex(p["payload_hex"])
            pkt = mesh_pb2.MeshPacket()
            pkt.decoded.portnum = portnums_pb2.PortNum.PRIVATE_APP
            pkt.decoded.payload = payload
            pkt.channel = args.channel
            pkt.hop_limit = 3
            pkt.want_ack = True
            dest = 0xFFFFFFFF if p["kind"] == "broadcast" else dm_num
            n_routing, n_echo = len(routing), len(echoes)
            t0 = time.time()
            sent = iface._sendPacket(pkt, destinationId=dest, wantAck=True)
            pid = sent.id
            deadline = t0 + args.wait
            results = []
            while time.time() < deadline:
                time.sleep(0.25)
                results = [r for r in routing[n_routing:] if r["request_id"] == pid]
                # A DM can get an implicit ack (a relay heard repeating it, from = us) before the real one.
                if any(r["error"] != "NONE" or r["from"] != me or p["kind"] == "broadcast" for r in results):
                    time.sleep(3)
                    results = [r for r in routing[n_routing:] if r["request_id"] == pid]
                    break
            rec = {"t": t0, "kind": p["kind"], "size": p["size"], "sealed": p["sealed"], "id": pid,
                   "to": dest, "channel": args.channel, "payload_hex": p["payload_hex"],
                   "routing": [dict(r, dt=round(r["t"] - t0, 2), from_is_me=r["from"] == me) for r in results],
                   "echoed_to_client": [e for e in echoes[n_echo:] if e["id"] == pid]}
            log.write(json.dumps(rec) + "\n")
            summary = [(r["error"], "from me" if r["from"] == me else "from %08x" % r["from"], round(r["t"] - t0, 2))
                       for r in results] or "no routing result within %ds" % args.wait
            print(f"{p['kind']:9} {p['size']:3} bytes id {pid:#010x}: {summary}; echoed: {bool(rec['echoed_to_client'])}",
                  flush=True)
            time.sleep(args.gap)
    finally:
        iface.close()
        log.close()
    return 0


def cmd_open(args) -> int:
    from festy_mesh.envelope import open_envelope
    from festy_mesh.qr import decode_invite

    crew, _ = decode_invite(open(os.path.expanduser(args.crew_file)).read().strip())
    for line in open(os.path.expanduser(args.log)):
        rec = json.loads(line)
        if not rec["sealed"]:
            continue
        type_name, _, body = open_envelope(crew, args.from_node, bytes.fromhex(rec["payload_hex"]))
        print(rec["kind"], rec["size"], "opens:", type_name, "text length", len(body["text"]))
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("seal")
    s.add_argument("--crew-file", required=True)
    s.add_argument("--from-node", type=int, required=True)
    s.add_argument("--out", required=True)
    s.add_argument("--broadcast-sizes", type=lambda v: [int(x) for x in v.split(",") if x], default=BROADCAST_SIZES)
    s.add_argument("--dm-sizes", type=lambda v: [int(x) for x in v.split(",") if x], default=DM_SIZES)
    s = sub.add_parser("send")
    s.add_argument("--port", required=True)
    s.add_argument("--plan", required=True)
    s.add_argument("--dm", required=True, help="node id for the direct-message sizes, e.g. !0a655e95")
    s.add_argument("--channel", type=int, default=0)
    s.add_argument("--out", required=True)
    s.add_argument("--wait", type=float, default=45)
    s.add_argument("--gap", type=float, default=5)
    s = sub.add_parser("open")
    s.add_argument("--crew-file", required=True)
    s.add_argument("--from-node", type=int, default=4054961918)
    s.add_argument("--log", required=True)
    args = ap.parse_args()
    return {"seal": cmd_seal, "send": cmd_send, "open": cmd_open}[args.cmd](args)


if __name__ == "__main__":
    sys.exit(main())
