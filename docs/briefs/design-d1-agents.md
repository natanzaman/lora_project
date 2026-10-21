# Briefs: design D phase D1 subagents (spec Draft 10)

Parent brief: `docs/briefs/design-d-spec.md`. Branch `claude/individual-node-messaging-nvksk6`. Orchestrator: the D1 chat (2026-10-21).

## 1. meshkit-spec-adversary (Opus, high), once, before any code

Scope: the Draft 10 changes in `spec/PROTOCOL.md` only:
- the Status paragraph (Draft 10 part);
- section 1, the "Draft 10" paragraph; section 2, "Personal key (Draft 10)"; section 7, the "Draft 10" paragraph;
- section 8.1 (friend invite), read with section 8;
- section 10: the "Draft 10 note", `channel.json` and `person.json`;
- section 11, "Draft 10: audiences and many receivers";
- section 12, "Draft 10: personal keys";
- section 13: the "Draft 10" paragraph at the top, and the Draft 10 notes in 13.1, 13.2 and 13.5;
- section 14, the four new bullets; sections 15 and 16 in full.
Read the rest of the spec (notably 3.2 rules 1 to 9, sections 4, 8, 9) only to understand these. There are no vectors for `channel.json` or `person.json` yet: propose them.

Focus: anything an independent Android client would implement differently (channel hash, the CTR counter block, the valid-`Data` rule, key selection and its order independence, the binding rule's inputs, the audience table, the friend invite grammar and check order, the all-friends event schedule, receipt suppression), contradictions between the Draft 10 text and the Draft 9 text it amends, and security gaps of the binding and audience rules.

Scratch folder: `/Users/natanzamanzadeh/lora_project/.build-orch/adversary-d1/` (gitignored). Write `cases.md`, `checklist.md` and proposed vectors there. Report the ambiguities with proposed wording, the counts, and the paths.

## 2. Vector generator (implementer, Sonnet, high), after the adversary is settled

Goal: generate `spec/vectors/channel.json` and `spec/vectors/person.json` from the spec, deterministically, independently of `tools/ref_python/` and of Swift.

Read: `spec/PROTOCOL.md` sections 0, 2, 3.2 (rules 1 to 9), 8, 8.1, 10 (the Draft 10 note, `channel.json`, `person.json`; and `qr.json` for style), 15, 16.1 and 16.3. Then `tools/vectors/generate.py`, `tools/vectors/vecgen/common.py` (helpers: `det`, `hkdf`, `channel_psk`, `key_id`, `varint`, `tag`, `f_*`, `hx`), and `tools/vectors/vecgen/qr.py` (percent-encoding and base64url style). Do NOT read `tools/ref_python/`, `Sources/`, `Tests/`, `tools/bench/`.

May create: `tools/vectors/vecgen/channel.py`, `tools/vectors/vecgen/person.py`. May edit: `tools/vectors/generate.py` (register the two files, print their counts). Nothing else. Use `cryptography`'s AES CTR directly (`Cipher(algorithms.AES(psk), modes.CTR(block))`).

Cases (at least):
- `hash`: LongFast with the expanded default key `d4f1bb3a20290759f0bcffabcf4e6901` (hash must come out 8; assert it); an empty name; a non-ASCII name; a few `fm<keyId>` names.
- `key_hash`: 4+ keys from `det(...)`, including two keys found by deterministic search whose channel hashes collide.
- `cipher`: empty plaintext; 1 byte; 16 and 17 bytes (block edge); 239 bytes (15 blocks); `packet_id` 0 and 0xffffffff; `from_node` 0xffffffff; a real-shaped `Data` (portnum 256 + envelope-sized payload).
- `data`: per spec 15.3: minimal valid (`08 01`); empty; portnum 0 explicit; portnum absent with payload; repeated portnum (last wins, both orders); portnum 2^32+1 and a 10-byte varint value >= 2^53 (hex string form); unknown field skipped; each known field with a wrong wire type (at least payload as varint, dest as varint, portnum as LEN); truncated value; group wire type 3; field number 0; trailing partial tag; overlong 11-byte varint.
- `select`: ok single key; stranger (no hash match) `noKey`; right hash, wrong key, invalid Data `noKey`; valid key but `from` unregistered `unboundNode`; `from` registered to another person `unboundNode`; node listed under two owners `unboundNode`; hash collision where the first key fails and the second is ok; hash collision where BOTH keys yield valid Data (find a packet id by deterministic search) and binding picks the right one; `channel` above 255 `noKey`; portnum 0 under the right key `noKey`; empty registry.
- `person.json`: per 8.1: encode cases (ASCII, non-ASCII, reserved characters in uid and name); decode_ok (parameters reordered, uppercase id, `+` literal, unknown parameter); decode_errors: a `join` URI `badScheme`, missing `u` `missingField`, empty `u`, 65-byte `u`, control character in `u` and bad `%` escape in `u` (`badUid`), bad name (`badName`) before bad uid (check order), bad key, keyId mismatch, duplicate `u`.

Done when: `tools/ref_python/.venv/bin/python tools/vectors/generate.py` runs twice with identical output; `git diff --stat spec/vectors` shows only the two new files changed (the five existing files byte-identical); case names unique per file. Report: case counts, every place the spec was ambiguous to you (with section), and anything you had to choose.

## 3. meshkit-python-reference (Sonnet, high), after the adversary is settled

Goal: implement Draft 10's new pure functions in the reference, from the spec alone, and check them against the new vectors.

Read: `spec/PROTOCOL.md` sections 0, 2, 3.2, 8, 8.1, 10, 15, 16 (and what they cite); `spec/vectors/channel.json` and `person.json` once they exist (the generator runs in parallel; if they are not there yet, write the code and tests first and check the vectors at the end); existing `tools/ref_python/festy_mesh/` (`crew.py`, `qr.py`, `protobuf_min.py`), `check_vectors.py`, `tests/`.

May create: `tools/ref_python/festy_mesh/channel.py` (hash, cipher, valid-Data, key selection), `tools/ref_python/festy_mesh/friend.py` (friend invite encode/decode), `tools/ref_python/tests/test_channel.py`, `tools/ref_python/tests/test_friend.py`. May edit: `tools/ref_python/check_vectors.py` (add both files to `FILES`, add their checkers in the existing strict style, including running `select` cases with the keyring in every order or at least reversed), `tools/ref_python/tests/test_check_vectors.py` if needed. Do not touch `tools/vectors/` or `spec/`.

Done when: `tools/ref_python/.venv/bin/python tools/ref_python/check_vectors.py` passes all files; `cd tools/ref_python && .venv/bin/python -m unittest discover -s tests -t .` passes. Report: every ambiguity you resolved (section, your reading), case counts, test counts.

## Adversary result (settled 2026-10-21)
25 findings; A1-A3, A5, A6, A8-A21, A23-A25 applied to the spec as proposed (lightly reworded); A4 (CAPACITY 16384, one shared window) and A7 (suppression only when the host says the sender holds the suppressor's key) applied and listed as decisions for Natan; A22 partly: `data` cases gain `payload`; the formats `audience_gate`, `open_as`, `attribute` are deferred to D2 (decisions.md). Proposed cases: `.build-orch/adversary-d1/proposed_channel.json` (88), `proposed_person.json` (59, exact), `proposed_qr_additions.json` (3, not used: qr.json is unchanged in D1). The generator (section 2) SHOULD take its case list from proposed_channel.json and proposed_person.json, computing every value itself (AES/HKDF placeholders, and the 5 hand-computed hashes must be recomputed); it skips proposed_audience.json.
