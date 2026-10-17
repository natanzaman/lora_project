# Handoff: fable-40 Phase 2 group 2D (store and simulator)

- Purpose: Phase 2 reshapes MeshKit for tag 0.4.0 (plan `docs/briefs/fable40-p2.md`). 2D is two small leftovers: item 6 rest (the delivery store shares the one atomic-file helper) and item 15 (simulated friends report when their position was taken). Group 2A edits `DeliverySnapshot` and `NodePosition` in parallel; the hub merges 2A first, then rebases this branch.
- Commit(s): see the hub's `git log` of branch `claude/lora-fable40-p2d-store-sim-508171` (cut from `main` `4292c94`); one commit on top of it. Working tree clean after the commit.
- Report recipient: lora hub, session local_257350c5-88a4-4ace-b175-6f245b315498.

## Gate (tools/check.sh on the staged tree, before plan.md was appended)
- swift build 0 warnings; swift test x3: 1889, 1888, 1888 tests, 0 failures, 2 skipped (DiagnosticBenchmark fifty-thousand-events, Keychain live round trip; both pre-existing opt-ins)
- iOS Simulator build 0 warnings; xcodegen reproducible; demo app build 0 warnings; field report tests 34 OK; secret scan 882 files, 0 findings
- Python vector checker: the gate step FAILED only because this worktree has no `tools/ref_python/.venv` (gitignored). I linked the main checkout's venv temporarily and ran the two commands by hand: `PASS: 1224 cases checked in 5 file(s)`; `Ran 294 tests ... OK`. Symlink removed again. A full gate re-run on the merged tree (the hub's) will cover it. `plan.md` (progress entry) was appended after the gate; docs only.

## What changed
- `Sources/MeshKit/Delivery/DeliveryStore.swift`: `FileDeliveryStore` only. It holds an `AtomicJSONFile` (kept 3). The private write, quarantine and prune copies are gone. Public API, `.sortedKeys` encoding and the version policy are unchanged (1...current loads; newer or other version and decode errors are quarantined and read as empty; a read error throws without quarantine). `DeliverySnapshot` untouched.
- `Sources/MeshKit/Simulation/SimulatedNode.swift`: `Friend.positionTimeMs: Int64?` (trailing init parameter, default nil); `moveFriend` records the time. `SimulatedNode+Firmware.swift`: `nodeInfo` uses it for `lastHeard` and `Position.time` when the friend has a position. `positionPacket` and every `NodePosition` construction untouched.
- Tests: new `DeliveryFileStoreAtomicTests.swift` (v1, v2, v3 files load; newer, zero and negative versions quarantined byte-identical and 0600, later save leaves the copy alone; read errors throw and do not quarantine; failed saves keep the old file; failed rename removes its temp file), new `SimulatedNodeFriendTimeTests.swift` (4 tests).
- Docs: `decisions.md` F40-2D-1, F40-2D-2, F40-D3, F40-D1 owner line; `plan.md` Progress entry; briefs `fable40-p2d.md`, `fable40-p2d-fixes.md`. Not edited: `docs/festy-integration.md` (no festy-visible change), `AtomicJSONFile`.

## Decisions I made
- F40-D1 (stale temp files, clock-set-back quarantine names, `fsync` vs `F_FULLFSYNC`) stays deferred: `AtomicJSONFile` was outside 2D's file list and is shared with `AppStateStore`; the move makes none worse (reviewer compared the write path byte for byte). Its owner line now says "none yet". Reverse: have a later chat fix the helper.
- `moveFriend` stamps `positionTimeMs` with the clock; friends built without a time keep "now" in the dump (no change for the demo world).

## Exit review (meshkit-code-reviewer, Opus high, static) and triage
| Finding | Severity | Verdict | Fixed |
|---|---|---|---|
| 1 failed-save tests' "no temp file" assertion cannot fail | minor | confirmed | yes (reworded, plus a failed-rename test) |
| 2 newer-version test lacks a control; 0 and negative versions unpinned | minor | confirmed | yes |
| 3 `moveFriend` reads the clock inside the node lock | minor | confirmed | yes |
| 4 friend `lastHeard` means position time; texts do not refresh it | minor, design | accepted, brief-conform | deferred as F40-D3 |
| 5 two tests borrow a second `ManualClock` | minor | confirmed | yes |
No fix re-check: no data-loss or contract fix (production change is one line in the simulator).

## Subagents
- meshkit-implementer, Opus, piece S: 65k tokens; store move + 8 tests, no open questions.
- meshkit-implementer, Sonnet, piece F: 48k tokens; Friend time + 4 tests, tests (a) and (c) failed before the change.
- meshkit-code-reviewer, Opus high: 75k tokens; 0 serious, 5 minor (all real).
- meshkit-implementer, Sonnet medium, fixes: 40k tokens.
- Haiku waiter x2 (one stopped when the fixes changed the tree).

## Not verified
- Piece S tests that pin old behaviour were green before the change, so they cannot show a regression-by-fix; the reviewer compared against the old code by hand.
- No on-device check that a delivery file written by a real earlier build loads (hand-written v1/v2/v3 files only).
- Finding-1's new failed-rename test "fails without the unlink" is reasoned, not run.

## Next
- Hub: merge 2A first, then `git rebase --rebase-merges main` this branch (only `DeliveryStore.swift` overlaps, disjoint regions), rerun the full gate (the worktree needs a `.venv` for the Python step), merge `--no-ff`. Docs overlap: `decisions.md` (my ids are `F40-2D-*`, `F40-D3` may clash with 2A's numbering), `plan.md` Progress log.
