#!/usr/bin/env python3
"""Generates spec/vectors/*.json straight from spec/PROTOCOL.md.

Deliberately independent of tools/ref_python/festy_mesh (and of the Swift code):
it uses `cryptography`'s own HKDF and AESGCM plus a minimal inline protobuf
writer, so a spec misreading in an implementation shows up as a vector mismatch
instead of being copied into the vectors. Deterministic: same output every run.

Run from the repo root (the vector code lives in the vecgen package next to this file):
  tools/ref_python/.venv/bin/python tools/vectors/generate.py [--out spec/vectors]
"""
import argparse
import json
import os

from vecgen.audience import gen_audience
from vecgen.channel import gen_channel
from vecgen.common import assert_unique_names
from vecgen.crew_key import gen_crew_key
from vecgen.envelope import gen_envelope
from vecgen.node_config import gen_node_config
from vecgen.person import gen_person
from vecgen.qr import gen_qr
from vecgen.replay import gen_replay
from vecgen.replay_keyed import gen_replay_keyed


# ---------------------------------------------------------------- main


def main():
    ap = argparse.ArgumentParser()
    root = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
    ap.add_argument("--out", default=os.path.join(root, "spec", "vectors"))
    args = ap.parse_args()
    os.makedirs(args.out, exist_ok=True)
    files = {
        "crew_key.json": gen_crew_key(),
        "envelope.json": gen_envelope(),
        "qr.json": gen_qr(),
        "replay.json": gen_replay(),
        "replay_keyed.json": gen_replay_keyed(),
        "node_config.json": gen_node_config(),
        "channel.json": gen_channel(),
        "person.json": gen_person(),
        "audience.json": gen_audience(),
    }
    assert_unique_names("crew_key", [files["crew_key.json"]["cases"]])
    for name, doc in files.items():
        with open(os.path.join(args.out, name), "w", encoding="utf-8") as f:
            json.dump(doc, f, indent=1, ensure_ascii=False)
            f.write("\n")
    env = files["envelope.json"]
    print(
        f"crew_key {len(files['crew_key.json']['cases'])}, "
        f"envelope seal_open {len(env['seal_open'])} open_ok {len(env['open_ok'])} "
        f"open_errors {len(env['open_errors'])} seal_errors {len(env['seal_errors'])}, "
        f"qr encode {len(files['qr.json']['encode'])} ok {len(files['qr.json']['decode_ok'])} "
        f"err {len(files['qr.json']['decode_errors'])}, replay {len(files['replay.json']['scenarios'])} scenarios, "
        f"replay_keyed {len(files['replay_keyed.json']['scenarios'])} scenarios, "
        f"node_config plan {len(files['node_config.json']['plan'])} errors {len(files['node_config.json']['plan_errors'])} "
        f"diff {len(files['node_config.json']['diff'])} connect {len(files['node_config.json']['connect'])} "
        f"transaction_abort {len(files['node_config.json']['transaction_abort'])} "
        f"send_gate {len(files['node_config.json']['send_gate'])} "
        f"commit_outcome {len(files['node_config.json']['commit_outcome'])} "
        f"sos_precondition {len(files['node_config.json']['sos_precondition'])}, "
        f"channel hash {len(files['channel.json']['hash'])} key_hash {len(files['channel.json']['key_hash'])} "
        f"cipher {len(files['channel.json']['cipher'])} data {len(files['channel.json']['data'])} "
        f"select {len(files['channel.json']['select'])}, "
        f"person encode {len(files['person.json']['encode'])} ok {len(files['person.json']['decode_ok'])} "
        f"err {len(files['person.json']['decode_errors'])}, "
        f"audience gate {len(files['audience.json']['audience_gate'])} open_as {len(files['audience.json']['open_as'])} "
        f"attribute {len(files['audience.json']['attribute'])}"
    )


if __name__ == "__main__":
    main()
