#!/usr/bin/env python3
"""Verify the shared JSON vectors of spec section 10 against this reference implementation.

    tools/ref_python/.venv/bin/python tools/ref_python/check_vectors.py [--dir DIR] [--allow-missing]

Default DIR is <repo>/spec/vectors, resolved relative to this file. Exit code 0 only
if every file is present (unless --allow-missing) and every case passed.
"""

from __future__ import annotations

import argparse
import copy
import itertools
import json
import re
import sys
from pathlib import Path
from typing import Any, Callable

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

from festy_mesh import audience as aud  # noqa: E402
from festy_mesh import channel as chan  # noqa: E402
from festy_mesh import envelope as env  # noqa: E402
from festy_mesh import friend  # noqa: E402
from festy_mesh import node_config as nc  # noqa: E402
from festy_mesh import qr, replay  # noqa: E402
from festy_mesh.crew import CrewKey  # noqa: E402

FILES = ("crew_key.json", "envelope.json", "qr.json", "replay.json", "replay_keyed.json",
         "node_config.json", "channel.json", "person.json", "audience.json")

_HEX_RE = re.compile(r"^(?:[0-9a-f]{2})*$")
_MSG_ID_RE = re.compile(r"^[0-9a-f]{16}$")
_KEY_ID_RE = re.compile(r"^[0-9a-f]{8}$")


class Reporter:
    def __init__(self, fname: str) -> None:
        self.fname = fname
        self.cases = 0
        self.groups: dict[str, int] = {}
        self.failures: list[str] = []
        self.names: set[str] = set()

    def fail(self, case: str, what: str, expected: Any, got: Any) -> None:
        self.failures.append(f"FAIL {self.fname} [{case}] {what}: expected {expected!r}, got {got!r}")

    def name_of(self, case: Any) -> str:
        """The case's name; spec 10: a string, unique within the file (across all groups)."""
        name = case.get("name") if isinstance(case, dict) else None
        if not isinstance(name, str) or not name:
            label = str(name)
            self.fail(label, "case name", "a non-empty string", name)
            return label
        if name in self.names:
            self.fail(name, "case name", "unique within the file", "duplicate")
        self.names.add(name)
        return name

    def run(self, case: str, fn: Callable[[], None], group: str) -> None:
        """Run one case; any exception that is not a recorded mismatch is itself a failure."""
        self.cases += 1
        self.groups[group] = self.groups.get(group, 0) + 1
        before = len(self.failures)
        try:
            fn()
        except FormatError as e:
            self.fail(case, "vector format", "spec section 10 format", str(e))
        except Exception as e:  # noqa: BLE001 - report, never crash the whole run
            if len(self.failures) == before:
                self.fail(case, "unexpected exception", "no exception", f"{type(e).__name__}: {e}")


class FormatError(Exception):
    """The vector itself violates the section 10 format."""


# ---- strict field parsers ------------------------------------------------------

def get(d: dict, key: str) -> Any:
    if not isinstance(d, dict) or key not in d:
        raise FormatError(f"missing field {key!r}")
    return d[key]


def require_exact_keys(d: dict, required: set[str], where: str) -> None:
    if not isinstance(d, dict):
        raise FormatError(f"{where} must be an object")
    keys = set(d)
    missing = sorted(required - keys)
    unknown = sorted(keys - required)
    if missing:
        raise FormatError(f"{where} missing key(s): {missing}")
    if unknown:
        raise FormatError(f"{where} unknown key(s): {unknown}")


def require_top_level_keys(data: dict, keys: set[str], fname: str) -> None:
    require_exact_keys(data, keys, f"{fname} top-level")


def hexbytes(v: Any, field: str, length: int | None = None) -> bytes:
    if not isinstance(v, str) or not _HEX_RE.match(v):
        raise FormatError(f"{field} must be lowercase hex, got {v!r}")
    b = bytes.fromhex(v)
    if length is not None and len(b) != length:
        raise FormatError(f"{field} must be {length} bytes, got {len(b)}")
    return b


def jint(v: Any, field: str, bits: int | None = None) -> int:
    if not isinstance(v, int) or isinstance(v, bool):
        raise FormatError(f"{field} must be a JSON integer, got {v!r}")
    if bits is not None and not 0 <= v < (1 << bits):
        raise FormatError(f"{field} out of u{bits} range: {v}")
    return v


def msg_id_int(v: Any, field: str = "msg_id") -> int:
    if not isinstance(v, str) or not _MSG_ID_RE.match(v):
        raise FormatError(f"{field} must be 16 lowercase hex digits, got {v!r}")
    return int(v, 16)


def key_id_int(v: Any, field: str = "key_id") -> int:
    if not isinstance(v, str) or not _KEY_ID_RE.match(v):
        raise FormatError(f"{field} must be 8 lowercase hex digits, got {v!r}")
    return int(v, 16)


def crew_key_of(case: dict) -> CrewKey:
    return CrewKey(hexbytes(get(case, "crew_key"), "crew_key", 32))


def ref_from_json(r: Any) -> dict:
    if not isinstance(r, dict):
        raise FormatError("reference must be an object")
    return {"from_node": jint(get(r, "from_node"), "from_node", 32), "msg_id": msg_id_int(get(r, "msg_id"))}


def ref_to_json(r: dict) -> dict:
    return {"from_node": r["from_node"], "msg_id": f"{r['msg_id']:016x}"}


def body_from_json(type_name: str, body: Any) -> dict:
    """Vector body -> internal dict (msg_id hex strings become ints)."""
    if not isinstance(body, dict):
        raise FormatError("body must be an object")
    if type_name == "text":
        out = {"sent_at_ms": jint(get(body, "sent_at_ms"), "sent_at_ms"), "text": get(body, "text")}
        if "reply_to" in body:
            out["reply_to"] = ref_from_json(body["reply_to"])
        return out
    if type_name == "receipts":
        rs = get(body, "receipts")
        if not isinstance(rs, list):
            raise FormatError("receipts must be an array")
        out = {
            "sent_at_ms": jint(get(body, "sent_at_ms"), "sent_at_ms"),
            "receipts": [ref_from_json(r) for r in rs],
        }
        reads = body.get("reads", [])
        if not isinstance(reads, list):
            raise FormatError("reads must be an array")
        if reads:  # absent and empty both mean no read entries
            out["reads"] = [ref_from_json(r) for r in reads]
        return out
    if type_name == "roster_announce":
        return {
            "sent_at_ms": jint(get(body, "sent_at_ms"), "sent_at_ms"),
            "uid": get(body, "uid"), "display_name": get(body, "display_name"),
            "node_num": jint(get(body, "node_num"), "node_num"),
        }
    if type_name == "event":
        # spec 10: kind is always present; ref/code/eta_min only when carried, and an
        # absent key, an empty ref, a code or eta_min of 0 all mean "absent on the wire".
        out = {"sent_at_ms": jint(get(body, "sent_at_ms"), "sent_at_ms"), "kind": jint(get(body, "kind"), "kind")}
        ref = body.get("ref", "")
        if not isinstance(ref, str):
            raise FormatError("ref must be a JSON string")
        if ref:
            out["ref"] = ref
        for k in ("code", "eta_min"):
            v = jint(body.get(k, 0), k)
            if v:
                out[k] = v
        return out
    raise FormatError(f"unknown type {type_name!r}")


def body_to_json(type_name: str, body: dict) -> dict:
    if type_name == "receipts":
        out = {"sent_at_ms": body["sent_at_ms"], "receipts": [ref_to_json(r) for r in body["receipts"]]}
        if body.get("reads"):
            out["reads"] = [ref_to_json(r) for r in body["reads"]]
        return out
    if type_name == "text" and "reply_to" in body:
        return dict(body, reply_to=ref_to_json(body["reply_to"]))
    return dict(body)


def expect_eq(rep: Reporter, case: str, what: str, expected: Any, got: Any) -> None:
    if expected != got:
        rep.fail(case, what, expected, got)


def expect_error(rep: Reporter, case: str, exc_type: type, code: str, fn: Callable[[], Any]) -> None:
    """fn must raise exc_type with .code == code."""
    try:
        result = fn()
    except exc_type as e:
        expect_eq(rep, case, "error code", code, e.code)
        return
    except Exception as e:  # noqa: BLE001
        rep.fail(case, "error", code, f"{type(e).__name__}: {e}")
        return
    rep.fail(case, "error", code, f"success: {result!r}")


# ---- per-file checkers -----------------------------------------------------------

def check_crew_key(data: dict, rep: Reporter) -> None:
    require_top_level_keys(data, {"format", "cases"}, rep.fname)
    for case in get(data, "cases"):
        name = rep.name_of(case)

        def one(case: dict = case, name: str = name) -> None:
            require_exact_keys(case, {"name", "crew_key", "key_id", "channel_psk", "envelope_key", "channel_name"}, name)
            key = crew_key_of(case)
            key_id_int(get(case, "key_id"))
            expect_eq(rep, name, "key_id", case["key_id"], key.key_id_hex)
            vec_psk = hexbytes(get(case, "channel_psk"), "channel_psk", 32)
            vec_env = hexbytes(get(case, "envelope_key"), "envelope_key", 32)
            expect_eq(rep, name, "channel_psk", vec_psk.hex(), key.channel_psk.hex())
            expect_eq(rep, name, "envelope_key", vec_env.hex(), key.envelope_key.hex())
            expect_eq(rep, name, "channel_name", get(case, "channel_name"), key.channel_name)
            # spec 2/10: the node's PSK, the envelope key and the crew key are all different
            values = {"crew_key": key.key_bytes, "channel_psk": vec_psk, "envelope_key": vec_env}
            labels = list(values)
            for i, a in enumerate(labels):
                for b in labels[i + 1:]:
                    if values[a] == values[b]:
                        rep.fail(name, f"{a} vs {b}", "different", "equal")

        rep.run(name, one, "cases")


def check_envelope(data: dict, rep: Reporter) -> None:
    require_top_level_keys(data, {"format", "seal_open", "open_ok", "open_errors", "seal_errors"}, rep.fname)
    for case in get(data, "seal_open"):
        name = rep.name_of(case)

        def seal_open(case: dict = case, name: str = name) -> None:
            require_exact_keys(
                case,
                {"name", "crew_key", "from_node", "nonce", "type", "body", "msg_id",
                 "body_plaintext", "aad", "ciphertext", "envelope", "envelope_length"},
                name,
            )
            key = crew_key_of(case)
            from_node = jint(get(case, "from_node"), "from_node", 32)
            nonce = hexbytes(get(case, "nonce"), "nonce", 12)
            type_name = get(case, "type")
            body = body_from_json(type_name, get(case, "body"))
            exp_msg_id = msg_id_int(get(case, "msg_id"))
            exp = {k: hexbytes(get(case, k), k) for k in ("body_plaintext", "aad", "ciphertext", "envelope")}
            exp_len = jint(get(case, "envelope_length"), "envelope_length")

            sealed = env.seal_detailed(key, from_node, type_name, body, nonce)
            for k in ("body_plaintext", "aad", "ciphertext", "envelope"):
                expect_eq(rep, name, f"seal {k}", exp[k].hex(), sealed[k].hex())
            expect_eq(rep, name, "seal msg_id", exp_msg_id, sealed["msg_id"])

            got_type, got_msg_id, got_body = env.open_envelope(key, from_node, exp["envelope"])
            expect_eq(rep, name, "open type", type_name, got_type)
            expect_eq(rep, name, "open msg_id", f"{exp_msg_id:016x}", f"{got_msg_id:016x}")
            if type_name == "event":  # absent key and zero value are alike (spec 10): compare normalised
                expect_eq(rep, name, "open body", body, got_body)
            else:
                expect_eq(rep, name, "open body", get(case, "body"), body_to_json(got_type, got_body))

            expect_eq(rep, name, "envelope_length", exp_len, len(exp["envelope"]))
            if len(exp["envelope"]) > 212:
                rep.fail(name, "seal_open envelope size", "<= 212", len(exp["envelope"]))

        rep.run(name, seal_open, "seal_open")

    for case in get(data, "open_ok"):
        name = rep.name_of(case)

        def open_ok(case: dict = case, name: str = name) -> None:
            require_exact_keys(case, {"name", "crew_key", "from_node", "envelope", "type", "msg_id", "body"}, name)
            key = crew_key_of(case)
            from_node = jint(get(case, "from_node"), "from_node", 32)
            data_bytes = hexbytes(get(case, "envelope"), "envelope")
            type_name = get(case, "type")
            exp_msg_id = msg_id_int(get(case, "msg_id"))
            exp_body = body_from_json(type_name, get(case, "body"))
            got_type, got_msg_id, got_body = env.open_envelope(key, from_node, data_bytes)
            expect_eq(rep, name, "type", type_name, got_type)
            expect_eq(rep, name, "msg_id", exp_msg_id, got_msg_id)
            expect_eq(rep, name, "body", exp_body, got_body)

        rep.run(name, open_ok, "open_ok")

    for case in get(data, "open_errors"):
        name = rep.name_of(case)

        def open_err(case: dict = case, name: str = name) -> None:
            require_exact_keys(case, {"name", "crew_key", "from_node", "envelope", "expect_error"}, name)
            key = crew_key_of(case)
            from_node = jint(get(case, "from_node"), "from_node", 32)
            data_bytes = hexbytes(get(case, "envelope"), "envelope")
            expect_error(rep, name, env.EnvelopeError, get(case, "expect_error"),
                         lambda: env.open_envelope(key, from_node, data_bytes))

        rep.run(name, open_err, "open_errors")

    for case in get(data, "seal_errors"):
        name = rep.name_of(case)

        def seal_err(case: dict = case, name: str = name) -> None:
            require_exact_keys(case, {"name", "crew_key", "from_node", "nonce", "type", "body", "expect_error"}, name)
            key = crew_key_of(case)
            from_node = jint(get(case, "from_node"), "from_node", 32)
            nonce = hexbytes(get(case, "nonce"), "nonce")
            type_name = get(case, "type")
            body = get(case, "body")
            # Bodies in error vectors may be deliberately invalid, so convert leniently:
            # only the msg_id hex strings of receipts are rewritten to ints. An event body
            # needs no conversion (kind, code, eta_min are integers; ref a string), and a
            # kind of 0, an empty ref, a code or eta_min of 0 are absent to seal as well.
            def fix(r: Any) -> Any:
                return dict(r, msg_id=msg_id_int(r["msg_id"])) if isinstance(r, dict) and isinstance(r.get("msg_id"), str) else r

            if type_name == "receipts" and isinstance(body, dict):
                body = dict(body)
                for k in ("receipts", "reads"):
                    if isinstance(body.get(k), list):
                        body[k] = [fix(r) for r in body[k]]
            elif type_name == "text" and isinstance(body, dict) and "reply_to" in body:
                body = dict(body, reply_to=fix(body["reply_to"]))
            expect_error(rep, name, env.EnvelopeError, get(case, "expect_error"),
                         lambda: env.seal(key, from_node, type_name, body, nonce))

        rep.run(name, seal_err, "seal_errors")


def check_qr(data: dict, rep: Reporter) -> None:
    require_top_level_keys(data, {"format", "encode", "decode_ok", "decode_errors"}, rep.fname)
    for case in get(data, "encode"):
        name = rep.name_of(case)

        def enc(case: dict = case, name: str = name) -> None:
            require_exact_keys(case, {"name", "crew_key", "crew_name", "qr"}, name)
            key = crew_key_of(case)
            expect_eq(rep, name, "qr", get(case, "qr"), qr.encode_invite(key, get(case, "crew_name")))

        rep.run(name, enc, "encode")

    for case in get(data, "decode_ok"):
        name = rep.name_of(case)

        def dec(case: dict = case, name: str = name) -> None:
            require_exact_keys(case, {"name", "qr", "crew_key", "key_id", "crew_name"}, name)
            key, crew_name = qr.decode_invite(get(case, "qr"))
            expect_eq(rep, name, "crew_key", get(case, "crew_key"), key.key_bytes.hex())
            expect_eq(rep, name, "key_id", get(case, "key_id"), key.key_id_hex)
            key_id_int(case["key_id"])
            # compared as UTF-8 bytes (spec 10)
            expect_eq(rep, name, "crew_name", get(case, "crew_name").encode("utf-8"), crew_name.encode("utf-8"))

        rep.run(name, dec, "decode_ok")

    for case in get(data, "decode_errors"):
        name = rep.name_of(case)

        def dec_err(case: dict = case, name: str = name) -> None:
            require_exact_keys(case, {"name", "qr", "expect_error"}, name)
            expect_error(rep, name, qr.InviteError, get(case, "expect_error"),
                         lambda: qr.decode_invite(get(case, "qr")))

        rep.run(name, dec_err, "decode_errors")


def check_replay(data: dict, rep: Reporter) -> None:
    require_top_level_keys(data, {"format", "max_age_ms", "max_future_ms", "scenarios"}, rep.fname)
    def consts() -> None:
        expect_eq(rep, "constants", "max_age_ms", get(data, "max_age_ms"), replay.MAX_AGE_MS)
        expect_eq(rep, "constants", "max_future_ms", get(data, "max_future_ms"), replay.MAX_FUTURE_MS)

    rep.run("constants", consts, "constants")

    for sc in get(data, "scenarios"):
        name = rep.name_of(sc)

        def scenario(sc: dict = sc, name: str = name) -> None:
            require_exact_keys(sc, {"name", "capacity", "steps"}, name)
            win = replay.ReplayWindow(capacity=jint(get(sc, "capacity"), "capacity"))
            for i, step in enumerate(get(sc, "steps")):
                label = f"{name} step {i}"
                require_exact_keys(step, {"from_node", "msg_id", "sent_at_ms", "now_ms", "expect", "expect_size"}, label)
                verdict = win.check(
                    jint(get(step, "from_node"), "from_node", 32),
                    msg_id_int(get(step, "msg_id")),
                    jint(get(step, "sent_at_ms"), "sent_at_ms"),
                    jint(get(step, "now_ms"), "now_ms"),
                )
                expect_eq(rep, label, "verdict", get(step, "expect"), verdict)
                expect_eq(rep, label, "stored count", jint(get(step, "expect_size"), "expect_size"), len(win))

        rep.run(name, scenario, "scenarios")


def check_replay_keyed(data: dict, rep: Reporter) -> None:
    require_top_level_keys(data, {"format", "max_age_ms", "max_future_ms", "scenarios"}, rep.fname)

    def consts() -> None:
        expect_eq(rep, "constants", "max_age_ms", get(data, "max_age_ms"), replay.MAX_AGE_MS)
        expect_eq(rep, "constants", "max_future_ms", get(data, "max_future_ms"), replay.MAX_FUTURE_MS)

    rep.run("constants", consts, "constants")

    for sc in get(data, "scenarios"):
        name = rep.name_of(sc)

        def scenario(sc: dict = sc, name: str = name) -> None:
            require_exact_keys(sc, {"name", "capacity", "steps"}, name)
            win = replay.KeyedReplayWindow(capacity=jint(get(sc, "capacity"), "capacity"))
            for i, step in enumerate(get(sc, "steps")):
                label = f"{name} step {i}"
                require_exact_keys(step, {"role", "key_id", "from_node", "msg_id", "sent_at_ms", "now_ms",
                                          "expect", "expect_size"}, label)
                role = get(step, "role")
                if role not in replay.ROLES:
                    raise FormatError(f"role must be 'crew' or 'personal', got {role!r}")
                key_id = get(step, "key_id")
                if not isinstance(key_id, str) or not _KEY_ID_RE.match(key_id):
                    raise FormatError("key_id must be 8 lowercase hex digits")
                verdict = win.check(
                    role,
                    key_id,
                    jint(get(step, "from_node"), "from_node", 32),
                    msg_id_int(get(step, "msg_id")),
                    jint(get(step, "sent_at_ms"), "sent_at_ms"),
                    jint(get(step, "now_ms"), "now_ms"),
                )
                expect_eq(rep, label, "verdict", get(step, "expect"), verdict)
                expect_eq(rep, label, "stored count", jint(get(step, "expect_size"), "expect_size"), len(win))

        rep.run(name, scenario, "scenarios")


def _canon(v: Any) -> str:
    """JSON text with sorted keys: exact compare where Python would equate false and 0."""
    return json.dumps(v, sort_keys=True, ensure_ascii=False)


def ops_of(v: Any, field: str) -> list[dict]:
    if not isinstance(v, list) or not all(isinstance(op, dict) and isinstance(op.get("op"), str) for op in v):
        raise FormatError(f"{field} must be an array of operation objects")
    return v


def expect_ops(rep: Reporter, case: str, what: str, expected: list[dict], got: list[dict]) -> None:
    """Every operation in order, every key and value."""
    if len(expected) != len(got):
        rep.fail(case, f"{what} count", [op.get("op") for op in expected], [op.get("op") for op in got])
        return
    for i, (e, g) in enumerate(zip(expected, got)):
        if _canon(e) != _canon(g):
            rep.fail(case, f"{what}[{i}]", e, g)


def options_of(case: dict) -> dict:
    options = get(case, "options")
    if not isinstance(options, dict):
        raise FormatError("options must be an object")
    return options


def apply_node_writes(node: dict, writes: list[dict]) -> dict:
    """The node state after the writes: a set_channel replaces the slot, a section write
    overwrites its planned fields (what the readback of spec 13.4 sees)."""
    state = copy.deepcopy(node)
    for op in writes:
        kind = op["op"]
        if kind == "set_channel":
            slot = {k: v for k, v in op.items() if k != "op"}
            if "position_precision" in slot:
                slot["has_module_settings"] = True
            state["channels"] = [ch for ch in state.get("channels", []) if ch.get("index") != op["index"]] + [slot]
        elif kind == "set_config":
            state.setdefault("config", {}).setdefault(op["section"], {}).update(op["fields"])
        elif kind == "set_module_config":
            state.setdefault("module_config", {}).setdefault(op["section"], {}).update(op["fields"])
        elif kind == "set_owner":
            state.setdefault("owner", {}).update(op["fields"])
        elif kind == "reboot":
            continue
        elif kind not in ("begin_edit_settings", "commit_edit_settings"):
            raise ValueError(f"not a write operation: {kind!r}")
    return state


def check_node_config(data: dict, rep: Reporter) -> None:
    require_top_level_keys(
        data,
        {"format", "layout", "plan", "plan_errors", "diff", "connect", "transaction_abort", "send_gate", "commit_outcome",
         "sos", "sos_precondition"},
        rep.fname,
    )
    def layout() -> None:
        expect_eq(rep, "layout", "layout", nc.LAYOUT, get(data, "layout"))

    rep.run("layout", layout, "constants")

    for case in get(data, "plan"):
        name = rep.name_of(case)

        def plan(case: dict = case, name: str = name) -> None:
            require_exact_keys(case, {"name", "crew_key", "options", "steps"}, name)
            expected = ops_of(get(case, "steps"), "steps")
            expect_ops(rep, name, "step", expected, nc.build_plan(crew_key_of(case), options_of(case)))

        rep.run(name, plan, "plan")

    for case in get(data, "plan_errors"):
        name = rep.name_of(case)

        def plan_err(case: dict = case, name: str = name) -> None:
            require_exact_keys(case, {"name", "crew_key", "options", "expect_error"}, name)
            code = get(case, "expect_error")
            if code not in ("missingPin", "badPin", "badOwnerName"):
                raise FormatError(f"expect_error must be missingPin, badPin or badOwnerName, got {code!r}")
            key, options = crew_key_of(case), options_of(case)
            expect_error(rep, name, nc.NodeConfigError, code, lambda: nc.build_plan(key, options))

        rep.run(name, plan_err, "plan_errors")

    for case in get(data, "diff"):
        name = rep.name_of(case)

        def diff(case: dict = case, name: str = name) -> None:
            require_exact_keys(case, {"name", "crew_key", "options", "node", "differs", "writes"}, name)
            key, options, node = crew_key_of(case), options_of(case), get(case, "node")
            exp_differs = get(case, "differs")
            if not isinstance(exp_differs, list) or not all(isinstance(s, str) for s in exp_differs):
                raise FormatError("differs must be an array of setting ids")
            exp_writes = ops_of(get(case, "writes"), "writes")
            if bool(exp_differs) != bool(exp_writes):
                raise FormatError("differs empty iff writes empty")

            differs, writes = nc.diff(key, options, node)
            expect_eq(rep, name, "differs", exp_differs, differs)
            expect_ops(rep, name, "write", exp_writes, writes)
            if bool(differs) != bool(writes):
                rep.fail(name, "differs empty iff writes empty", True, (differs, writes))
            after = nc.diff(key, options, apply_node_writes(node, writes))
            expect_eq(rep, name, "readback", ([], []), after)

        rep.run(name, diff, "diff")

    for case in get(data, "connect"):
        name = rep.name_of(case)

        def connect(case: dict = case, name: str = name) -> None:
            require_exact_keys(case, {"name", "crew_key", "node", "crew_match", "writes"}, name)
            key, node = crew_key_of(case), get(case, "node")
            exp_match = get(case, "crew_match")
            if not isinstance(exp_match, bool):
                raise FormatError("crew_match must be a bool")
            exp_writes = ops_of(get(case, "writes"), "writes")
            got_match, got_writes = nc.connect_guard_writes(key, node)
            expect_eq(rep, name, "crew_match", exp_match, got_match)
            expect_ops(rep, name, "write", exp_writes, got_writes)

        rep.run(name, connect, "connect")

    for case in get(data, "send_gate"):
        name = rep.name_of(case)

        def gate(case: dict = case, name: str = name) -> None:
            # `node_restarting` is optional; absent means false (spec 10).
            require_exact_keys({k: v for k, v in case.items() if k != "node_restarting"},
                               {"name", "crew_key", "node", "packet", "refusal"}, name)
            # Draft 10 (spec 10): `crew_key` may be null, a client with no personal key of its own.
            key = None if get(case, "crew_key") is None else crew_key_of(case)
            node, packet = get(case, "node"), get(case, "packet")
            restarting = case.get("node_restarting", False)
            if not isinstance(restarting, bool):
                raise FormatError(f"node_restarting must be a bool, got {restarting!r}")
            refusal = get(case, "refusal")
            if refusal not in (None, "notConfiguredForCrew", "notCrewChannel", "extraChannelEnabled", "nodeRestarting"):
                raise FormatError("refusal must be null, notConfiguredForCrew, notCrewChannel, "
                                  f"extraChannelEnabled or nodeRestarting, got {refusal!r}")
            expect_eq(rep, name, "refusal", refusal, nc.send_gate(key, node, packet, restarting))

        rep.run(name, gate, "send_gate")

    for case in get(data, "sos_precondition"):
        name = rep.name_of(case)

        def sos_pre(case: dict = case, name: str = name) -> None:
            require_exact_keys(case, {"name", "crew_key", "node", "precondition"}, name)
            crew_key_of(case)  # present and well formed, but the crew match does not change the result
            expected = get(case, "precondition")
            if expected not in ("ok", "extraChannelsPresent"):
                raise FormatError(f"precondition must be ok or extraChannelsPresent, got {expected!r}")
            expect_eq(rep, name, "precondition", expected, nc.sos_precondition(get(case, "node")))

        rep.run(name, sos_pre, "sos_precondition")

    for case in get(data, "transaction_abort"):
        name = rep.name_of(case)

        def abort(case: dict = case, name: str = name) -> None:
            # `outcome` is optional and its only value is "unknown", only with fail_at at the commit.
            require_exact_keys({k: v for k, v in case.items() if k != "outcome"},
                               {"name", "crew_key", "options", "node", "fail_at", "sent"}, name)
            key, options, node = crew_key_of(case), options_of(case), get(case, "node")
            fail_at = jint(get(case, "fail_at"), "fail_at")
            outcome = case.get("outcome")
            if "outcome" in case and outcome != "unknown":
                raise FormatError(f"outcome must be 'unknown' when present, got {outcome!r}")
            exp_sent = ops_of(get(case, "sent"), "sent")
            try:
                got_sent = nc.transaction_abort_sent(key, options, node, fail_at, outcome)
            except ValueError as e:  # an invalid combination makes the vector invalid, not the client wrong
                raise FormatError(str(e)) from e
            expect_ops(rep, name, "sent", exp_sent, got_sent)

        rep.run(name, abort, "transaction_abort")

    for case in get(data, "commit_outcome"):
        name = rep.name_of(case)

        def commit_outcome(case: dict = case, name: str = name) -> None:
            require_exact_keys(case, {"name", "answer", "link_lost_at_ms", "outcome"}, name)
            answer, lost = get(case, "answer"), get(case, "link_lost_at_ms")
            if answer is not None:
                require_exact_keys(answer, {"at_ms", "res"}, f"{name} answer")
                jint(answer["at_ms"], "at_ms")
                jint(answer["res"], "res")
            if lost is not None:
                jint(lost, "link_lost_at_ms")
            expected = get(case, "outcome")
            if expected not in ("delivered", "failed", "unknown"):
                raise FormatError(f"outcome must be delivered, failed or unknown, got {expected!r}")
            try:
                got = nc.commit_outcome(answer, lost)
            except ValueError as e:
                raise FormatError(str(e)) from e
            expect_eq(rep, name, "outcome", expected, got)

        rep.run(name, commit_outcome, "commit_outcome")

    def sos() -> None:
        ops = get(data, "sos")
        expect_ops(rep, "sos", "add", [get(ops, "add")], [nc.sos_add_op()])
        expect_ops(rep, "sos", "remove", [get(ops, "remove")], [nc.sos_remove_op()])

    rep.run("sos", sos, "sos")


def hash_byte(v: Any, field: str = "hash") -> int:
    return jint(v, field, 8)


def portnum_json(portnum: int) -> int | str:
    """Spec 10: a JSON integer, or 16 hex digits from 2^53 up."""
    return portnum if portnum < (1 << 53) else f"{portnum:016x}"


def keyring_orders(entries: list) -> list[list]:
    """Every order for up to 6 keys; otherwise the given order, its reverse and all rotations."""
    if len(entries) <= 6:
        return [list(p) for p in itertools.permutations(entries)]
    orders = [list(entries), list(reversed(entries))]
    orders += [entries[i:] + entries[:i] for i in range(1, len(entries))]
    return orders


def check_channel(data: dict, rep: Reporter) -> None:
    require_top_level_keys(data, {"format", "hash", "key_hash", "cipher", "data", "select"}, rep.fname)
    for case in get(data, "hash"):
        name = rep.name_of(case)

        def one_hash(case: dict = case, name: str = name) -> None:
            require_exact_keys(case, {"name", "channel_name", "psk", "hash"}, name)
            channel_name = get(case, "channel_name")
            if not isinstance(channel_name, str):
                raise FormatError("channel_name must be a string")
            psk = hexbytes(get(case, "psk"), "psk")
            exp = hash_byte(get(case, "hash"))
            expect_eq(rep, name, "hash", exp, chan.channel_hash(channel_name.encode("utf-8"), psk))

        rep.run(name, one_hash, "hash")

    for case in get(data, "key_hash"):
        name = rep.name_of(case)

        def one_key_hash(case: dict = case, name: str = name) -> None:
            require_exact_keys(case, {"name", "key", "key_id", "channel_name", "hash"}, name)
            key = CrewKey(hexbytes(get(case, "key"), "key", 32))
            key_id_int(get(case, "key_id"))
            expect_eq(rep, name, "key_id", case["key_id"], key.key_id_hex)
            expect_eq(rep, name, "channel_name", get(case, "channel_name"), key.channel_name)
            expect_eq(rep, name, "hash", hash_byte(get(case, "hash")), chan.key_channel_hash(key))

        rep.run(name, one_key_hash, "key_hash")

    for case in get(data, "cipher"):
        name = rep.name_of(case)

        def one_cipher(case: dict = case, name: str = name) -> None:
            require_exact_keys(case, {"name", "psk", "packet_id", "from_node", "plaintext", "ciphertext"}, name)
            psk = hexbytes(get(case, "psk"), "psk", 32)
            packet_id = jint(get(case, "packet_id"), "packet_id", 32)
            from_node = jint(get(case, "from_node"), "from_node", 32)
            plaintext = hexbytes(get(case, "plaintext"), "plaintext")
            ciphertext = hexbytes(get(case, "ciphertext"), "ciphertext")
            if len(plaintext) > 239:
                raise FormatError("plaintext longer than 239 bytes")
            expect_eq(rep, name, "length", len(plaintext), len(ciphertext))
            expect_eq(rep, name, "encrypt", ciphertext.hex(), chan.ctr_crypt(psk, packet_id, from_node, plaintext).hex())
            expect_eq(rep, name, "decrypt", plaintext.hex(), chan.ctr_crypt(psk, packet_id, from_node, ciphertext).hex())

        rep.run(name, one_cipher, "cipher")

    for case in get(data, "data"):
        name = rep.name_of(case)

        def one_data(case: dict = case, name: str = name) -> None:
            valid = get(case, "valid")
            if not isinstance(valid, bool):
                raise FormatError("valid must be a JSON bool")
            required = {"name", "plaintext", "valid"} | ({"portnum", "payload"} if valid else set())
            require_exact_keys(case, required, name)
            fields = chan.parse_data(hexbytes(get(case, "plaintext"), "plaintext"))
            expect_eq(rep, name, "valid", valid, fields is not None)
            if valid and fields is not None:
                expect_eq(rep, name, "portnum", get(case, "portnum"), portnum_json(fields.portnum))
                expect_eq(rep, name, "payload", hexbytes(get(case, "payload"), "payload").hex(), fields.payload.hex())

        rep.run(name, one_data, "data")

    for case in get(data, "select"):
        name = rep.name_of(case)

        def one_select(case: dict = case, name: str = name) -> None:
            result = get(case, "result")
            if result not in ("ok", "noKey", "unboundNode"):
                raise FormatError(f"result must be ok, noKey or unboundNode, got {result!r}")
            required = {"name", "keyring", "registry", "packet", "result"} | ({"owner", "plaintext"} if result == "ok" else set())
            require_exact_keys(case, required, name)
            entries = []
            for e in get(case, "keyring"):
                require_exact_keys(e, {"owner", "key"}, f"{name} keyring entry")
                if not isinstance(e["owner"], str):
                    raise FormatError("owner must be a string")
                entries.append(chan.KeyringEntry(e["owner"], CrewKey(hexbytes(e["key"], "key", 32))))
            if len({e.owner for e in entries}) != len(entries):
                raise FormatError("keyring owners must be unique within a case")
            registry = []
            for r in get(case, "registry"):
                require_exact_keys(r, {"node_num", "owner"}, f"{name} registry entry")
                if not isinstance(r["owner"], str):
                    raise FormatError("owner must be a string")
                registry.append((jint(r["node_num"], "node_num", 32), r["owner"]))
            pkt = get(case, "packet")
            require_exact_keys(pkt, {"from_node", "packet_id", "channel", "encrypted"}, f"{name} packet")
            from_node = jint(pkt["from_node"], "from_node", 32)
            packet_id = jint(pkt["packet_id"], "packet_id", 32)
            channel = jint(pkt["channel"], "channel")
            encrypted = hexbytes(pkt["encrypted"], "encrypted")
            exp_owner = case.get("owner")
            exp_plain = hexbytes(case["plaintext"], "plaintext").hex() if result == "ok" else None
            # spec 10: the same result for every order of the keyring (and of the registry)
            for ring in keyring_orders(entries):
                for reg in (registry, list(reversed(registry))):
                    sel = chan.select_key(ring, reg, from_node, packet_id, channel, encrypted)
                    order = [e.owner for e in ring]
                    expect_eq(rep, name, f"result (keyring order {order})", result, sel.result)
                    if result == "ok":
                        expect_eq(rep, name, f"owner (keyring order {order})", exp_owner, sel.owner)
                        expect_eq(rep, name, f"plaintext (keyring order {order})", exp_plain,
                                  sel.plaintext.hex() if sel.plaintext is not None else None)
                    elif sel.owner is not None or sel.plaintext is not None:
                        rep.fail(name, "owner/plaintext", "absent", (sel.owner, sel.plaintext))

        rep.run(name, one_select, "select")


def check_person(data: dict, rep: Reporter) -> None:
    require_top_level_keys(data, {"format", "encode", "decode_ok", "decode_errors"}, rep.fname)
    for case in get(data, "encode"):
        name = rep.name_of(case)

        def enc(case: dict = case, name: str = name) -> None:
            require_exact_keys(case, {"name", "key", "uid", "display_name", "invite"}, name)
            key = CrewKey(hexbytes(get(case, "key"), "key", 32))
            expect_eq(rep, name, "invite", get(case, "invite"),
                      friend.encode_invite(key, get(case, "uid"), get(case, "display_name")))

        rep.run(name, enc, "encode")

    for case in get(data, "decode_ok"):
        name = rep.name_of(case)

        def dec(case: dict = case, name: str = name) -> None:
            require_exact_keys(case, {"name", "invite", "key", "key_id", "uid", "display_name"}, name)
            key, uid, display_name = friend.decode_invite(get(case, "invite"))
            expect_eq(rep, name, "key", get(case, "key"), key.key_bytes.hex())
            key_id_int(get(case, "key_id"))
            expect_eq(rep, name, "key_id", case["key_id"], key.key_id_hex)
            # compared as UTF-8 bytes (spec 10)
            expect_eq(rep, name, "uid", get(case, "uid").encode("utf-8"), uid.encode("utf-8"))
            expect_eq(rep, name, "display_name", get(case, "display_name").encode("utf-8"),
                      display_name.encode("utf-8"))

        rep.run(name, dec, "decode_ok")

    for case in get(data, "decode_errors"):
        name = rep.name_of(case)

        def dec_err(case: dict = case, name: str = name) -> None:
            require_exact_keys(case, {"name", "invite", "expect_error"}, name)
            expect_error(rep, name, friend.FriendInviteError, get(case, "expect_error"),
                         lambda: friend.decode_invite(get(case, "invite")))

        rep.run(name, dec_err, "decode_errors")


def check_audience(data: dict, rep: Reporter) -> None:
    require_top_level_keys(data, {"format", "audience_gate", "open_as", "attribute"}, rep.fname)
    for case in get(data, "audience_gate"):
        name = rep.name_of(case)

        def one_gate(case: dict = case, name: str = name) -> None:
            require_exact_keys(case, {"name", "role", "type", "result"}, name)
            role = get(case, "role")
            if role not in aud.ROLES:
                raise FormatError(f"role must be 'personal' or 'crew', got {role!r}")
            type_id = jint(get(case, "type"), "type")
            if not 1 <= type_id <= 4:
                raise FormatError(f"type must be 1 to 4, got {type_id}")
            result = get(case, "result")
            if result not in ("ok", "wrongAudience"):
                raise FormatError(f"result must be ok or wrongAudience, got {result!r}")
            expect_eq(rep, name, "result", result, aud.audience_gate(role, type_id))
            # the sender's check before Seal uses the same table
            type_name = env.TYPE_NAMES[type_id]
            if result == "ok":
                aud.check_seal_audience(role, type_name)
            else:
                expect_error(rep, name, aud.AudienceError, "wrongAudience",
                             lambda: aud.check_seal_audience(role, type_name))

        rep.run(name, one_gate, "audience_gate")

    open_errors = {"unsupportedVersion", "malformed", "unknownType", "badNonceLength", "keyIdMismatch",
                   "ciphertextTooShort", "authFailed", "malformedBody", "invalidBody"}
    for case in get(data, "open_as"):
        name = rep.name_of(case)

        def one_open(case: dict = case, name: str = name) -> None:
            result = get(case, "result")
            if result not in open_errors | {"ok", "wrongAudience"}:
                raise FormatError(f"unknown result {result!r}")
            required = {"name", "person_key", "own_key", "crew_keys", "other_personal_keys", "from_node",
                        "envelope", "result"} | ({"key_role", "type", "msg_id"} if result == "ok" else set())
            require_exact_keys(case, required, name)
            person = CrewKey(hexbytes(get(case, "person_key"), "person_key", 32))
            own = CrewKey(hexbytes(get(case, "own_key"), "own_key", 32))
            lists = {}
            for field in ("crew_keys", "other_personal_keys"):
                raw = get(case, field)
                if not isinstance(raw, list):
                    raise FormatError(f"{field} must be an array")
                lists[field] = [CrewKey(hexbytes(h, field, 32)) for h in raw]
            crew, others = lists["crew_keys"], lists["other_personal_keys"]
            personal = [person] + ([] if own.key_bytes == person.key_bytes else [own]) + others
            if len({k.key_bytes for k in personal + crew}) != len(personal) + len(crew):
                raise FormatError("keys of a case must be pairwise different (person_key may equal own_key)")
            # no two keys of one role share a keyId (16.1)
            if len({k.key_id for k in personal}) != len(personal) or len({k.key_id for k in crew}) != len(crew):
                raise FormatError("two keys of one role share a keyId")
            from_node = jint(get(case, "from_node"), "from_node", 32)
            envelope = hexbytes(get(case, "envelope"), "envelope")
            exp = {"result": result}
            if result == "ok":
                role = get(case, "key_role")
                if role not in aud.ROLES:
                    raise FormatError(f"key_role must be 'personal' or 'crew', got {role!r}")
                type_id = jint(get(case, "type"), "type")
                exp.update(key_role=role, type_id=type_id, msg_id=msg_id_int(get(case, "msg_id")))
            # spec 10: the same result for every order of crew_keys and of other_personal_keys
            orders = [(c, others) for c in keyring_orders(crew)] + [(crew, o) for o in keyring_orders(others)]
            for c_order, o_order in orders:
                got = aud.open_as(person, own, c_order, o_order, from_node, envelope)
                label = f"crew order {[k.key_id_hex for k in c_order]}, others {[k.key_id_hex for k in o_order]}"
                expect_eq(rep, name, f"result ({label})", result, got.result)
                if result == "ok":
                    expect_eq(rep, name, f"key_role ({label})", exp["key_role"], got.key_role)
                    expect_eq(rep, name, f"type ({label})", exp["type_id"], got.type_id)
                    expect_eq(rep, name, f"msg_id ({label})", f"{exp['msg_id']:016x}",
                              None if got.msg_id is None else f"{got.msg_id:016x}")

        rep.run(name, one_open, "open_as")

    for case in get(data, "attribute"):
        name = rep.name_of(case)

        def one_attribute(case: dict = case, name: str = name) -> None:
            result = get(case, "result")
            if result not in ("owner", "unboundNode", "notAttributed"):
                raise FormatError(f"result must be owner, unboundNode or notAttributed, got {result!r}")
            require_exact_keys(case, {"name", "own_node", "own_uid", "registry", "personal_match", "packet",
                                      "result"} | ({"owner"} if result == "owner" else set()), name)
            own_node = jint(get(case, "own_node"), "own_node", 32)
            own_uid = get(case, "own_uid")
            if not isinstance(own_uid, str):
                raise FormatError("own_uid must be a string")
            registry = []
            for r in get(case, "registry"):
                require_exact_keys(r, {"node_num", "owner"}, f"{name} registry entry")
                if not isinstance(r["owner"], str):
                    raise FormatError("owner must be a string")
                registry.append((jint(r["node_num"], "node_num", 32), r["owner"]))
            match = get(case, "personal_match")
            if not isinstance(match, bool):
                raise FormatError("personal_match must be a JSON bool")
            pkt = get(case, "packet")
            require_exact_keys(pkt, {"from_node", "decoded", "channel", "pki_encrypted"}, f"{name} packet")
            for flag in ("decoded", "pki_encrypted"):
                if not isinstance(pkt[flag], bool):
                    raise FormatError(f"{flag} must be a JSON bool")
            if not (pkt["decoded"] or pkt["pki_encrypted"]):
                raise FormatError("an attribute case has decoded or pki_encrypted true (15.4 cases a to c)")
            from_node, channel = jint(pkt["from_node"], "from_node", 32), jint(pkt["channel"], "channel", 32)
            for reg in (registry, list(reversed(registry))):
                got = aud.attribute(own_node, own_uid, reg, match, from_node, pkt["decoded"], channel,
                                    pkt["pki_encrypted"])
                expect_eq(rep, name, "result", result, got.result)
                if result == "owner":
                    if not isinstance(case["owner"], str):
                        raise FormatError("owner must be a string")
                    expect_eq(rep, name, "owner", case["owner"].encode("utf-8"),
                              None if got.owner is None else got.owner.encode("utf-8"))
                elif got.owner is not None:
                    rep.fail(name, "owner", "absent", got.owner)

        rep.run(name, one_attribute, "attribute")


# Anti-vacuity floor: a vector file that shrinks (or a group that silently
# disappears) must fail, not pass with zero cases.
MINIMUMS: dict[str, dict[str, int]] = {
    "crew_key.json": {"cases": 11},
    "envelope.json": {"seal_open": 68, "open_ok": 90, "open_errors": 238, "seal_errors": 69},
    "qr.json": {"encode": 17, "decode_ok": 38, "decode_errors": 97},
    "replay.json": {"scenarios": 19},
    "replay_keyed.json": {"scenarios": 10},
    "channel.json": {"hash": 15, "key_hash": 10, "cipher": 17, "data": 64, "select": 31},
    "person.json": {"encode": 14, "decode_ok": 37, "decode_errors": 76},
    "audience.json": {"audience_gate": 8, "open_as": 64, "attribute": 33},
    "node_config.json": {"plan": 23, "plan_errors": 34, "diff": 59, "connect": 27, "transaction_abort": 25,
                         "send_gate": 350, "commit_outcome": 38, "sos": 1, "sos_precondition": 74},
}

CHECKERS: dict[str, Callable[[dict, Reporter], None]] = {
    "crew_key.json": check_crew_key,
    "envelope.json": check_envelope,
    "qr.json": check_qr,
    "replay.json": check_replay,
    "replay_keyed.json": check_replay_keyed,
    "node_config.json": check_node_config,
    "channel.json": check_channel,
    "person.json": check_person,
    "audience.json": check_audience,
}


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--dir", type=Path, default=HERE.parent.parent / "spec" / "vectors",
                    help="vector directory (default: <repo>/spec/vectors)")
    ap.add_argument("--allow-missing", action="store_true", help="a missing vector file is not a failure")
    args = ap.parse_args(argv)

    ok = True
    missing: list[str] = []
    total_cases = 0
    for fname in FILES:
        path = args.dir / fname
        if not path.is_file():
            missing.append(fname)
            print(f"{fname}: MISSING ({path})")
            continue
        rep = Reporter(fname)
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
            if data.get("format") != 1:
                rep.fail("file", "format", 1, data.get("format"))
            else:
                CHECKERS[fname](data, rep)
        except (OSError, ValueError, FormatError, AttributeError, TypeError) as e:
            rep.fail("file", "load/parse", "valid vector file", f"{type(e).__name__}: {e}")
        for group, minimum in MINIMUMS[fname].items():
            if rep.groups.get(group, 0) < minimum:
                rep.fail(group, "case count", f">= {minimum}", rep.groups.get(group, 0))
        total_cases += rep.cases
        for line in rep.failures:
            print(line)
        status = "OK" if not rep.failures else f"FAILED ({len(rep.failures)} mismatches)"
        counts = ", ".join(f"{g}={n}" for g, n in rep.groups.items() if g != "constants")
        print(f"{fname}: {rep.cases} cases checked ({counts}), {status}")
        ok &= not rep.failures

    if missing:
        if args.allow_missing:
            print(f"NOTE: {len(missing)} vector file(s) missing (allowed by --allow-missing): {', '.join(missing)}")
        else:
            print(f"FAIL: {len(missing)} vector file(s) missing: {', '.join(missing)}")
            ok = False
    print(f"{'PASS' if ok else 'FAIL'}: {total_cases} cases checked in {len(FILES) - len(missing)} file(s)")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
