# Brief: design D phase D1 exit review fixes (vectors and Python reference)

Branch claude/individual-node-messaging-nvksk6, repo /Users/natanzamanzadeh/lora_project. The orchestrator has already edited spec/PROTOCOL.md (uncommitted) for the exit review findings in docs/design-d1-exit-review-findings.md (Natan approved all fixes 2026-10-21). Two agents run in parallel on separate files; neither reads the other's files (the vectors check the reference only if the two are written independently). Never commit. Python: `tools/ref_python/.venv/bin/python`.

Spec sections to read: section 9 in full including the new paragraph "Draft 10: one window, entries keyed by key"; section 10 the `replay.json` and new `replay_keyed.json` paragraphs and the `channel.json` `select` paragraph; section 15.2 and 15.4.

## Part A: vector generator (agent `implementer`, Sonnet, effort high)

May edit or create only: tools/vectors/vecgen/replay_keyed.py (new), tools/vectors/vecgen/channel.py, tools/vectors/generate.py, spec/vectors/replay_keyed.json (generated), spec/vectors/channel.json (generated). Do not read tools/ref_python/.

1. **`replay_keyed.json`** (section 10 format): generate from your own implementation of the Draft 10 window in vecgen (entry identity `(role, keyId, fromNode, msgId)`, eviction over all entries together, everything else as section 9). At least 10 scenarios, among them: the same `(fromNode, msgId)` under two keys, both `accept`, then a repeat under the first key `duplicate`; the same `keyId` under the two roles is two entries; eviction across keys at a small capacity (key B's inserts evict key A's oldest entry, after which A's replay is `accept` again); `stale`, `future` and the boundaries unchanged under keys; a single-key scenario that mirrors a Draft 9 one exactly; the pre-emption attack (personal-key envelope first, then the crew envelope with the same pair: both `accept`). Use small capacities for eviction; `expect_size` on every step.
2. **`channel.json` select (exit review M3):** replace `from_zero_registered_ok` with a case named `from_bound_in_counter_nokey`: encrypted with from X, delivered with from Y (Y registered to the key's owner). Compute its expected result by running your selection, and choose the packet id so that the wrong-counter decryption is not a valid `Data` (assert it), so the result is `noKey`. Change `from_max_registered_ok` to use from 0xFFFFFFFE (renamed `from_near_max_registered_ok`). Keep `empty_registry_and_keyring` (harmless). The select count stays 31.
3. Run `tools/ref_python/.venv/bin/python tools/vectors/generate.py` twice; the output must be byte-identical between runs, and every other vector file byte-identical to HEAD (`git diff --stat spec/vectors/` shows only channel.json and the new file).

Done: generator deterministic; report the scenario list and the M3 case's chosen packet id.

## Part B: Python reference (agent `meshkit-python-reference`, Sonnet, effort high)

May edit or create only: tools/ref_python/festy_mesh/replay.py, tools/ref_python/check_vectors.py, tools/ref_python/tests/test_replay.py, tools/ref_python/tests/test_channel.py, tools/ref_python/tests/test_check_vectors.py. Do not read tools/vectors/.

1. **Keyed window (section 9, Draft 10):** add the Draft 10 window to replay.py (a keyed check taking `role` and `key_id`, or a separate class), leaving the Draft 9 `check` behaviour and signature unchanged. Unit tests for: two keys same pair, role distinguishes, eviction across keys, a single-key run equals the Draft 9 window, and the persisted-window validation rule ("no two entries share an identity") if the reference models persistence.
2. **check_vectors.py:** add `replay_keyed.json` to FILES, a checker (verdict and `expect_size` per step), and a MINIMUMS entry `{"scenarios": 10}`. Part A generates the file in parallel: do not wait for it. Test your checker with a small hand-written scenario file in a unit test; if `spec/vectors/replay_keyed.json` is missing when you finish, report the check_vectors.py run as expected-missing (the orchestrator runs it after both parts).
3. **test_channel.py cleanups (M3):** line ~204 `self.PLAIN and enc` is just `enc`; the `skipTest` calls around lines 165-172 and 201-205 must become assertions (a fixture change should fail, not skip). Update test_check_vectors.py for the new file.
4. Run `tools/ref_python/.venv/bin/python tools/ref_python/check_vectors.py` and `cd tools/ref_python && .venv/bin/python -m unittest discover -s tests -t .`; copy the result lines.

Both parts: report every spec ambiguity you hit instead of deciding it; report files changed and the commands' result lines.
