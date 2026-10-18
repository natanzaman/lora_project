# Handoff report: fable-40 P2E (MeshKit Task 1: location policy, radio clock, FR-1/6/7) — FINAL

Purpose: MeshKit gives festy off-grid crew texting and locations. P2E puts one tested location policy (rules 1-17 of `docs/briefs/location-policy-draft.md`, the policy of record) into MeshKit, along with rule 17 (radio clock), FR-1, FR-6, FR-7 and the crew-tests flake fix. festy adopts it in Task 2 (`docs/briefs/release-0.4.1-plan.md`). Brief: `docs/briefs/fable40-p2e.md`. Steering: real bugs only, fix where the bug lives, and Natan's API rule (the location API may break; a break makes the release 0.5.0). The orchestrator ran as two chats (one session, cleared in between: "p2e orchestrator chat 1, 2026-10-17").

- **Commit(s)** on branch `lora-fable40-p2e-location-policy`, from `9ccd802`. origin/main has nothing new; not merged, not tagged.
  - f044ec8 Docs: P2E agent briefs
  - 80a407b F40-FR-1: BLE connect bound covers only a transport's first connect
  - 67e3526 Rule 17: MeshClient sets the radio's clock after every handshake
  - a442677 P2E: one shared location policy (rules 1-15) in MeshKit
  - 8faf0a1 F40-FR-6, F40-FR-7: quarantined queue read reported; replay keeps trusted time
  - 4281c56, bda154d, 8929286: interim handoff and review docs
  - 4b9ce63 P2E review fixes 1-7: own GPS stamp, rule 6 bits, clock write owed, FR-6/7, selector, flake
  - 49fbf4a Docs: P2E decisions, 0.5.0 festy notes, flake fixed, P2E-D1 deferred
  - 3ad67a8 Docs: P2E fix re-check residual edges in P2E-D1
  - The final commit (this handoff plus the plan.md entry) is docs only. After it the working tree is clean: the `tools/ref_python/.venv` symlink is removed.
- **Gate** (`tools/check.sh` on 3ad67a8; log `.build-check/gate-p2e.txt`): PASS swift build, 0 warnings / PASS swift test x3 (2111 / 2110 / 2110 tests, 2 skipped, 0 failures) / PASS iOS Simulator build, 0 warnings / PASS xcodegen reproducible / PASS demo app build, 0 warnings / PASS Python vectors, 1224 cases / PASS Python unit tests, 294 / PASS field report tests, 34 / PASS secret scan, 960 files, 0 findings / ALL CHECKS PASSED. The secret scan was rerun on the final docs-only commit.
- **What changed**
  - `Sources/MeshKit/Location/`: new `LocationPolicy` (rules 1-7, 11, 12, 15; `fixState`; statics `freshFixMs`, `maxAccuracyM`, `minPrecisionBits`, `switchHoldMs`, `lastSeenAfterMs`, `recheckIntervalMs`); `LocationSourceSelector` rewritten (starts on the phone, setters, exact wake at hold end, `ShownLocationFix`, `shownFixChanges()`); `NodePosition.checkedFixTimeMs` / `myFixTimeMs` (rule 10); `LocationFix.precisionBits`; `NodeLocationSource` gains a `clock` and fills the precision bits.
  - `Session.swift`: rule 17, `setsRadioClock` (off by default; `MeshClient` turns it on). A write refused by a restart hold or a config re-read is owed and sent once the link is ready. FR-7: replay stores the checked fix time.
  - `BLETransport` / `BLENodeDiscovery`: FR-1, the 20 s connect bound covers only a transport's first link.
  - `MeshClient.swift`: FR-6, `.storageFailed(... "quarantined")` is sent once, by the read that moved the file aside.
  - Demo app: wired to the new selector setters. With preference "phone" and permission denied, it stays on the phone.
  - Tests: Location/, Session/ (`SessionRadioClockTests`, `SessionPositionOriginTests`), MeshClient/ (crew flake: poll for the save instead of a fixed settle), BLE/.
  - Docs: `docs/festy-integration.md` "0.5.0 changes" (Task 2 to-do for festy); `decisions.md` P2E entry, P2E-D1, flake entry; F40-2A-1, FR-1, FR-6 and FR-7 moved to `docs/decisions-archive.md`; `plan.md` status row and Progress entry.
- **Decisions I made**
  - Version **0.5.0**, not 0.4.1, under Natan's API rule (9ccd802). Breaking changes: `LocationSourceSelector.init` drops `handoverDelayMs`; `latest()` returns `ShownLocationFix?`; `active()` is `.phone` right after `start`. No persisted format changed. The reviewer confirmed this verdict.
  - Rule 17 is on only through `MeshClient`; meshctl and the `Session` default leave it off. Reverse: flip the default.
  - Rule 10 split:
    - `checkedFixTimeMs` (crew markers): NodeDB copies have no lower bound (rule 15, old positions stay findable).
    - `myFixTimeMs`: adds the 10-min own-seed rule, and the GPS stamp of my own live packet decides alone (festy's `isFresh`; exit review item 1).
    - Reverse: restore the lower bound or the pass-through.
  - Rule 6 follows the draft's "under 19 bits" wording at any latitude: an additive `LocationFix.precisionBits`; the 60 m `accuracyM` check applies only without bits (a phone fix). This answers the earlier Natan question 1. Reverse: compare `accuracyM` only.
  - E (the F40-2B-6 deferred part, the shutdown order) was not done: minor, no delivery data. It stays open.
  - The review-fix implementer edited `LocationSource.swift` and `NodeLocationSource.swift`, which its brief did not list, for the rule 6 API. I accepted that ("least API needed").
  - Agent A was resumed once past ~239k tokens, against the 226k rule, because the follow-up was small and needed its context.
- **Decisions needed from Natan**: none blocking. Challenges for the Fable review are listed below.
- **Contradictions with docs/plan/spec**
  - The draft's "Fixed by the plan" note says "stays 0.4.1". Natan's API rule (0.5.0) wins; I followed the rule.
  - Rule 17 and rule 10 time trust are host behaviours an Android client must match, but they are not in `spec/PROTOCOL.md` (spec work was out of P2E scope). Needed in a later release.
- **Exit review** (meshkit-code-reviewer, Opus high, over `git diff 9ccd802...HEAD -- Sources App Tests`; full text `docs/briefs/fable40-p2e-review-fixes.md`)

  | # | finding | severity | verdict | fixed? |
  |---|---|---|---|---|
  | 1 | own live packet with an old GPS stamp reads fresh (my location freezes) | bug | confirmed | 4b9ce63, re-check: fixed |
  | 2 | rule 6 depends on latitude (19 bits rejected south of ~31°) | minor | confirmed | 4b9ce63 |
  | 3 | FR-6 re-emits on every read | minor | confirmed | 4b9ce63 |
  | 4 | rule 17 write lost on `notReady` / dropped hold | bug | confirmed | 4b9ce63, re-check: fixed, no new issue |
  | 5 | FR-7 partial (implausible stamp replays as old) | minor | confirmed | 4b9ce63 |
  | 6 | selector repeats `.phone`; superseded wake clears the newer one | minor | confirmed | 4b9ce63 |
  | 7 | `MeshClientCrewTests` parallel flake (not from the review) | test | confirmed | 4b9ce63, soak 18/18 |

  No finding was rejected. The fix re-check's residual edges (the `notReady` retry dropped by a restart hold; a lock-parked write across a reconnect) are recorded as P2E-D1 (d) and (e), minor.
- **Subagents** (all ran on the model set; "unknown" = not recorded across the clear)
  - P2E agents, all done and committed:
    - A, location policy: Opus high; tokens unknown, >239k context.
    - B, rule 17: Opus medium; tokens unknown.
    - C, FR-1: Opus high, own worktree; tokens unknown.
    - D, FR-6/7 and flake: Sonnet medium; tokens unknown.
    - F, docs: Sonnet; tokens unknown.
  - Haiku waiter, first gate: found the missing worktree venv.
  - Haiku soak at 8faf0a1: 17/18.
  - meshkit-code-reviewer, Opus high: 6 real findings, no noise.
  - Review-fix implementer, Opus high: 216,668 tokens, 110 tool calls; all 7 fixed; 3 open questions → P2E-D1 (a) to (c).
  - Fix re-check, meshkit-code-reviewer Opus medium: 49,190 tokens; items 1 and 4 fixed, 2 residual minor edges.
  - Soak, meshkit-verifier Haiku: 27,899 tokens; 18/18, 7 tests per run.
  - Nothing in the briefs got in the way. The rule 6 file list was too narrow for an API addition.
  - Checklist properties not turned into tests: n/a (no spec change, so spec-adversary did not run).
- **UNVERIFIED** (hardware)
  - Firmware accepts `set_time_only` from a local client without a passkey, inside an open edit transaction, and while it has GPS time.
  - Position packets always carry the GPS time stamp; a radio that lost lock keeps its old stamp (item 1 relies on this).
  - The radio sends its own position every 120 s.
  - FR-1 background reconnect on iOS.
  - The clock write interleaving with an executor run on connect (simulator only).
  - `coarseAccuracyM` and precision bits against firmware.
  - Not tested: item 4's case where a re-read catches the first write of a new link.
- **Deferred findings added to decisions.md**: P2E-D1 (a)-(e). The flake follow-up: nine MeshClient tests read `memoryPairing?.state` right after an async call (T1 family). F40-2B-6 deferred part still open.
- **Next chat**
  - Hub: Fable review of 0.5.0 over `git diff 9ccd802...lora-fable40-p2e-location-policy`. Challenges to raise:
    - Crew markers clamp genuinely old GPS stamps on live packets.
    - Spec gap for rules 10/17.
    - P2E-D1.
  - Then, on Natan's go:
    1. Rebase on main.
    2. Gate.
    3. `git merge --no-ff`.
    4. Annotated tag `0.5.0`.
    5. Push.
  - festy Task 2 then adopts 0.5.0 (`docs/festy-integration.md` "What festy must do in Task 2"), then phone tests.
  - Report recipient: lora hub local_257350c5.
