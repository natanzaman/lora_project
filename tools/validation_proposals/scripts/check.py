"""Run a vector directory through mk.py. Usage: check.py <dir> [--dump]"""
import json
import os
import sys

sys.path.insert(0, os.path.dirname(__file__))
import mk  # noqa: E402

H = bytes.fromhex
d = sys.argv[1]
dump = "--dump" in sys.argv
fails = 0
total = 0


def fail(msg):
    global fails
    fails += 1
    print("FAIL", msg)


def norm_body(b):
    return json.loads(json.dumps(b))


ck = json.load(open(os.path.join(d, "crew_key.json")))
assert ck["format"] == 1
for c in ck["cases"]:
    total += 1
    ek, kid = mk.derive(H(c["crew_key"]))
    if (ek.hex(), "%08x" % kid, mk.channel_name(kid)) != (c["envelope_key"], c["key_id"], c["channel_name"]):
        fail("crew_key " + c["name"])

env = json.load(open(os.path.join(d, "envelope.json")))
assert env["format"] == 1 and set(env) == {"format", "seal_open", "open_ok", "open_errors", "seal_errors"}
for c in env["seal_open"]:
    total += 1
    parts = mk.seal(H(c["crew_key"]), c["from_node"], c["type"], c["body"], H(c["nonce"]), return_parts=True)
    for k in ("body_plaintext", "aad", "ciphertext", "envelope"):
        if parts[k].hex() != c[k]:
            fail("seal_open %s %s" % (c["name"], k))
    t, mid, body, _ = mk.open_(H(c["crew_key"]), c["from_node"], H(c["envelope"]))
    if (t, mid, body) != (c["type"], c["msg_id"], norm_body(c["body"])):
        fail("seal_open open %s %r" % (c["name"], (t, mid, body)))
    if not (c["envelope_length"] == len(H(c["envelope"])) <= 233):
        fail("seal_open len " + c["name"])
for c in env["open_ok"]:
    total += 1
    try:
        t, mid, body, pt = mk.open_(H(c["crew_key"]), c["from_node"], H(c["envelope"]))
    except mk.SpecError as e:
        fail("open_ok %s raised %s" % (c["name"], e))
        continue
    if (t, mid, body) != (c["type"], c["msg_id"], norm_body(c["body"])):
        fail("open_ok %s got %r" % (c["name"], (t, mid, body)))
    if dump:
        print("open_ok", c["name"], "pt=", pt.hex())
for c in env["open_errors"]:
    total += 1
    try:
        r = mk.open_(H(c["crew_key"]), c["from_node"], H(c["envelope"]))
        fail("open_errors %s opened %r" % (c["name"], r[:3]))
    except mk.SpecError as e:
        if e.code != c["expect_error"]:
            fail("open_errors %s got %s want %s" % (c["name"], e, c["expect_error"]))
        elif dump:
            print("open_err", c["name"], e.code, "|", e)
    if dump and c["expect_error"] in ("malformedBody", "invalidBody"):
        # decrypt raw to show plaintext
        f = mk.take(mk.parse_fields(H(c["envelope"])), {4: (2, False), 5: (2, False), 2: (0, False)})
        ek, kid = mk.derive(H(c["crew_key"]))
        pt = mk.AESGCM(ek).decrypt(f[4], f[5], mk.aad(1, f[2], kid, c["from_node"]))
        print("     pt=", pt.hex())
for c in env["seal_errors"]:
    total += 1
    try:
        mk.seal(H(c["crew_key"]), c["from_node"], c["type"], c["body"], H(c["nonce"]))
        fail("seal_errors %s sealed" % c["name"])
    except mk.SpecError as e:
        if e.code != c["expect_error"]:
            fail("seal_errors %s got %s" % (c["name"], e.code))

qr = json.load(open(os.path.join(d, "qr.json")))
assert qr["format"] == 1 and set(qr) == {"format", "encode", "decode_ok", "decode_errors"}
for c in qr["encode"]:
    total += 1
    if mk.qr_encode(H(c["crew_key"]), c["crew_name"]) != c["qr"]:
        fail("qr encode " + c["name"])
for c in qr["decode_ok"]:
    total += 1
    try:
        key, kid, name = mk.qr_decode(c["qr"])
    except mk.SpecError as e:
        fail("qr decode_ok %s raised %s" % (c["name"], e))
        continue
    if (key.hex(), "%08x" % kid, name.encode()) != (c["crew_key"], c["key_id"], c["crew_name"].encode()):
        fail("qr decode_ok " + c["name"])
for c in qr["decode_errors"]:
    total += 1
    try:
        mk.qr_decode(c["qr"])
        fail("qr decode_errors %s decoded" % c["name"])
    except mk.SpecError as e:
        if e.code != c["expect_error"]:
            fail("qr decode_errors %s got %s want %s" % (c["name"], e.code, c["expect_error"]))

rp = json.load(open(os.path.join(d, "replay.json")))
assert rp["format"] == 1 and rp["max_age_ms"] == 86400000 and rp["max_future_ms"] == 600000
for s in rp["scenarios"]:
    total += 1
    w = mk.Window(s["capacity"])
    for i, st in enumerate(s["steps"]):
        v = w.check(st["from_node"], int(st["msg_id"], 16), st["sent_at_ms"], st["now_ms"])
        if (v, len(w.entries)) != (st["expect"], st["expect_size"]):
            fail("replay %s step %d got %s/%d" % (s["name"], i, v, len(w.entries)))

print("%s: %d cases, %d failures" % (d, total, fails))
sys.exit(1 if fails else 0)
