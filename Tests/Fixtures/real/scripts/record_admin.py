"""Record a config download plus one admin write transaction, in the meshctl capture format.

    ~/.venvs/meshtastic/bin/python Tests/Fixtures/real/scripts/record_admin.py --port /dev/cu.usbmodem101 \
        --out ~/lora_hw_private/cap/admin-write

meshctl has no admin writes yet, so this taps the meshtastic Python library: every ToRadio it sends
and every FromRadio it reads is written as NNNNNN-to.bin / NNNNNN-from.bin with an index.jsonl
(the format documented in Sources/MeshKit/Transport/RecordingTransport.swift). The write is the
kind of sequence NodeConfig sends: begin_edit_settings, set_module_config(telemetry) with the node's CURRENT values,
commit_edit_settings (the node reboots). Nothing changes on the node. With --position-request it
records one native position request and its answer instead.

The raw capture holds secrets (PSKs, BLE PIN, private key) and coordinates: keep it outside the repo
and publish only the output of redact_capture.py.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import threading
import time

import meshtastic.serial_interface
from meshtastic.protobuf import mesh_pb2, portnums_pb2


class Recorder:
    def __init__(self, directory: str) -> None:
        os.makedirs(directory, exist_ok=True)
        self.dir = directory
        self.seq = 0
        self.lock = threading.Lock()
        self.index = open(os.path.join(directory, "index.jsonl"), "a", buffering=1)

    def entry(self, direction: str, data: bytes | None = None, note: str | None = None) -> None:
        # The library sends heartbeats from its own thread; without the lock two frames can share a seq.
        with self.lock:
            self._entry(direction, data, note)

    def _entry(self, direction: str, data: bytes | None, note: str | None) -> None:
        self.seq += 1
        name = None
        if data is not None:
            name = "%06d-%s.bin" % (self.seq, direction)
            with open(os.path.join(self.dir, name), "wb") as f:
                f.write(data)
        self.index.write(json.dumps({"seq": self.seq, "tMs": int(time.time() * 1000), "dir": direction,
                                     "file": name, "bytes": len(data) if data is not None else 0,
                                     "note": note}, separators=(",", ":")) + "\n")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--after", type=float, default=20, help="seconds to keep recording after the action")
    ap.add_argument("--position-request", metavar="NODE_ID",
                    help="instead of the admin write, send one native position request to NODE_ID on channel 0")
    args = ap.parse_args()
    rec = Recorder(os.path.expanduser(args.out))

    class Tapped(meshtastic.serial_interface.SerialInterface):
        def _sendToRadioImpl(self, toRadio: mesh_pb2.ToRadio) -> None:
            rec.entry("to", toRadio.SerializeToString())
            super()._sendToRadioImpl(toRadio)

        def _handleFromRadio(self, fromRadioBytes) -> None:
            rec.entry("from", bytes(fromRadioBytes))
            super()._handleFromRadio(fromRadioBytes)

    rec.entry("state", note="connecting")
    iface = Tapped(devPath=args.port)
    rec.entry("state", note="connected, config download done")
    try:
        if args.position_request:
            iface.sendData(mesh_pb2.Position(), destinationId=args.position_request,
                           portNum=portnums_pb2.PortNum.POSITION_APP, wantAck=False, wantResponse=True, channelIndex=0)
            rec.entry("state", note="position request sent to %s on channel 0" % args.position_request)
        else:
            node = iface.localNode
            node.beginSettingsTransaction()
            node.writeConfig("telemetry")
            node.commitSettingsTransaction()
            rec.entry("state", note="admin write sent: begin_edit_settings, set_module_config(telemetry, unchanged), commit_edit_settings")
        time.sleep(args.after)
    finally:
        try:
            iface.close()
        except Exception as e:  # the node reboots after the commit, the port may be gone already
            rec.entry("state", note="close: %s" % type(e).__name__)
        rec.entry("state", note="disconnected")
    print("captured %d entries in %s" % (rec.seq, rec.dir))
    return 0


if __name__ == "__main__":
    sys.exit(main())
