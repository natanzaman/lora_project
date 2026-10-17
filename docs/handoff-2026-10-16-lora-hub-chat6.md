# Handoff: lora hub chat 6, 2026-10-16 (2A merged locally, gate flake, 2D rebased)

## Purpose
- MeshKit gives festy_app off-grid crew texting and locations over Meshtastic LoRa. fable-40 Phase 2 reshapes MeshKit's API and adds `MeshClient` (tag `0.4.0`). This hub (local_257350c5, cleared, never replaced) merges the groups and runs the waves.
- Plan: `docs/briefs/fable40-p2.md` (sections 4-6). 2B design: `docs/archive/briefs/fable40-p2b-design.md` (Outline, section 9, section 12 + "Natan's answers").
- Steering (Natan): wrap up existing work, real bugs only; parallelize where correct; fix a bug where it lives; always rebase on main before pushing to or merging into main (global hooks enforce).
- This conversation's clear name: "lora hub chat 6, 2026-10-16".

## Commits and tree
- Pushed to origin/main this chat: `eccb804` (2B answers 2-4), `c369e05` (LIC1 open item), `a48d355` (secret-scan allow markers on 4 path lines of the 2B design; main's scan failed without them).
- Local main, NOT pushed: `bd85956` "Merge fable-40 2A" (2A rebased on `a48d355`, code identical to the gated `07e6d88` tree) + this handoff's commit.
- 2D branch `claude/lora-fable40-p2d-store-sim-508171` rebased on `bd85956` = `50cf122` (doc conflicts in decisions.md and plan.md resolved by keeping both sides; DeliveryStore.swift auto-merged). NOT gated after the rebase, NOT merged.
- Untracked `tools/ref_python/.venv` symlinks (to the main checkout's venv) in BOTH worktrees (2A's made by 2A, 2D's by me): delete after the gates (`rm <worktree>/tools/ref_python/.venv`).
- ~/.claude/CLAUDE.md: other chats' edits, not mine; leave.

## Checks (copied)
- 2A worktree gate after first rebase (`07e6d88`): all PASS except secret scan (4 findings in `docs/archive/briefs/fable40-p2b-design.md` lines 158, 171, 220, 226: "32-byte base64 value next to a key word", file paths). Fixed by `a48d355`; scan rerun on rebased 2A: "895 tracked files, 0 finding(s)".
- Main gate on `bd85956`: build PASS 0 warnings; iOS + demo builds PASS; xcodegen PASS; vectors 1224 PASS; Python 294 PASS; field report 34 PASS; secret scan PASS; **swift test FAIL**: run 1 "Executed 1920 tests, with 2 tests skipped and 0 failures", run 2 "Executed 1919 tests ... 0 failures", run 3 "Executed 1919 tests, with 2 tests skipped and 1 failure". Failure: `SessionConnectErrorTests.swift:92: testFailedConnectIsKeptUntilAConnectSucceeds : XCTAssertTrue failed - timed out waiting for a condition` (3.98 s). Logs `.build-check/logs/test-3.log`. (Run 1's extra test is `IntegrationSoakSweepTests.testThirtyPercentLossAggregateDeliveryRate`, apparently randomized selection; not investigated.)
- Diagnosis (hub, not verified): new 2A test. Line 91 `clock.advance(byMs: 600_000)` can run before the session registers its reconnect sleep after `.waitingToReconnect`, so the sleep never fires and the wait for `.ready` times out (ManualClock race, T1 family). Test-only; production code not implicated.

## D1-D7 (2B section 9) checked against 2A code: ALL HOLD
- D1 `lastConnectError() -> Error?` set in connect catch before `endOfLink()`/`.waitingToReconnect` (Session.swift ~631), cleared on successful connect (~620), not cleared by stop(). D2 `DeliveryUpdate.record(DeliveryRecord)`, `MessagePayload`; `outbound()`/`outboundEvents()` kept separate. D3 `send(event kind:ref:code:etaMin:sentAtMs:)` unchanged shape. D4 `AnnounceResult.cancelled`. D5 position still emitted after `.nodeUpdated` (Session.swift ~1182-1188; only num==0 edge, pre-existing). D6 `handleInbound` drops after stop (before and after load). D7 `DeliverySnapshot.currentVersion = 4`.
- Not yet written into the design doc: add a line under section 9 "Checked 2026-10-16 on bd85956: D1-D7 hold, no 2A follow-ups" after the merges.

## Natan's decisions this chat (word for word)
- 2B Q2 "okay", Q3 "okay sounds optimal", Q4 "sounds good" (in the doc). Q1 asked what MeshClient / the location selector are; then: "how are they safety first? honestly, after going over the diffs i wanna make a revision to both using a combination+Changes of the two policies we've made".
- Branch protection: "okay skip for now" (GitHub shows rules are not enforced on private repos outside a Team/Enterprise org; nothing created).
- GPL: "yes please add to open items" -> LIC1 in decisions.md (pushed `c369e05`).
- Asked "do we own meshkit?": answered (his private repo, no LICENSE; swift-protobuf Apache 2.0; Meshtastic protos GPL-3.0 -> LIC1).

## Pending from Natan
1. His changes to the combined location policy draft (table in chat 6's last long message: phone default; phone->node needs connected + crew match + fresh fix (<=5 min, maybe ~4) + 60 s since switch + accuracy check (new, F40-2A-1); node->phone at once, keep last node fix shown as aging until the phone's first fix (new); phone while arrow/finder open; 30 s reconnect grace; one pure policy in MeshKit used by demo and festy).
2. Placement: hub recommends group **2E** (unified location policy, `Sources/MeshKit/Location/*`) in Wave 2 alongside 2B (disjoint files); write a 2E brief from his revised table for approval. 2B Q1 (selector out of MeshClient) still stands either way; F40-2A-1/2 go to 2E/2B.

## Sessions (report recipient for all: this hub)
- 2A local_89d26369 "(fable-40) P2A: API reshape": DONE, report received (handoff `docs/archive/handoff-2026-10-16-p2a-final.md`, on main now). Archivable after main is pushed (worktree has the .venv symlink: delete first).
- 2D local_ac63269c "(fable-40) P2D: store and simulator": DONE, report received (handoff `docs/archive/handoff-2026-10-16-fable40-p2d.md` on its branch). Archivable after its merge is pushed.
- local_e9292e0d (festy bump) and local_4c0ee412 (rule fork): done; archivable on Natan's yes.

## Next hub chat (in order)
1. Read this file only (plus the files it names, sections named).
2. Fix the flaky test in `Tests/MeshKitTests/Session/SessionConnectErrorTests.swift` (wait until the clock has a pending sleeper, or advance inside the wait loop; check what `SessionRig`/ManualClock offer, as other Session tests do). Prove it: `swift test --scratch-path .build-check --filter SessionConnectErrorTests` repeated ~20x (waiter agent or background). Small: do directly or Sonnet implementer; commit on main.
3. Full gate on main: `tools/check.sh` (background). PASS -> push: `git fetch`, `git merge-base --is-ancestor origin/main main`, `git rebase --rebase-merges origin/main` if needed, `git push origin main`.
4. 2D: in its worktree `git rebase --rebase-merges main`, `tools/check.sh`; then in ~/lora_project `git merge --no-ff claude/lora-fable40-p2d-store-sim-508171`, `tools/check.sh`, push as in 3. Delete both .venv symlinks.
5. Write the D1-D7 line into the 2B design doc; commit, push.
6. Relay Natan's location-policy answers; write the 2E brief; after his yes start Wave 2 (2B per plan section 4, 2E if approved), report recipient local_257350c5.
7. Log this clear in memory `context-switch-comparison`.

## Not verified
- The flake diagnosis (read from the test, not reproduced). On a phone: festy invite/PIN after the store swap; receipt want_ack under load; coarse accuracy vs firmware.
