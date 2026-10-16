# Plan: festy "Fable-40" lora notes (fable-40), 1 plan, 2 phases

Hub: the fable-40 hub chat (brief `docs/briefs/fable40-plan-brief.md`). Source list: `/Users/natanzamanzadeh/festy_app/build/handoff/lora-improvement-notes.md` (read only). Status checked against `main` `efedf11` on 2026-10-15 by the hub (grep and read; every "done" was read in the code, not taken from the brief). **Status: approved by the user 2026-10-15** (reviewed by Fable first: `docs/briefs/fable40-plan-review.md`, all 10 findings taken). Answers in section 5.

## 1. Status table (all 41 against `efedf11`)

Phase: **1** = now, in its own worktree; **2** = after 4c-3, `0.3.0` and the post-Phase-4 Fable review; **none** = no work, reason given. "P4 set" = a file Phase 4 still changes (section 2).

| # | Item (short) | Status on `efedf11` | Evidence | Phase |
|---|---|---|---|---|
| 1 | `MeshClient` facade over Session/Engine/Executor/Selector | not done | no `MeshClient` in `Sources/`; `App/Model/MeshRuntime*.swift` 1918 lines | 2 (2B) |
| 2 | `positions()` does not replay the NodeDB; staleness undocumented | partly | `docs/festy-integration.md:114` says seed from `nodes()` then `positions()`; nothing says a dump position's `receivedAtMs` is the handshake time; `Session.swift:342` doc silent | 1 (doc line in festy-integration.md; the API is #18) |
| 3 | Engine generalised to "body + delivery class" | partly | events go through the record path (`DeliveryEngine.swift:901-909` `body(of:)`); announce is a separate path (`:307`); no table | 2 (2A, with #28, #34) |
| 4 | `validate()` lacks node context | done | `EnvelopeBody.swift:158` `validate(fromNode:)`, run by Seal and Open | none |
| 5 | `altitudeM` Int32 vs Double; no node accuracy | not done | `NodePosition.swift:10` `Int32?`, `LocationSource.swift:15,17` `Double?`; `NodeLocationSource.swift:70` sets no `accuracyM` | 2 (2A; type change breaks festy) |
| 6 | `AtomicJSONFile` instead of 3 copies | not done | quarantine/atomic copies in `AppState.swift:342-362`, `NodeMarkStore.swift:145-165`, `DeliveryStore.swift:247-270` | 1 (helper + AppState + NodeMarks); DeliveryStore in 2 (2D) |
| 7 | Consumers clone `proto/meshtastic` submodule | not done | `.gitmodules`; `tools/gen-proto.sh:13-16`; `decisions.md:26` | 1 (decision 3) |
| 8 | `check.sh` coupled to festy | done | `tools/check.sh:98-99, 234-236` SKIP line | none |
| 9 | Default Keychain `SecretStore` in MeshKit | not done | only `App/Platform/KeychainSecretStore.swift` (69 lines); festy has its own copy | 1 |
| 10 | Scripted world helper in `MeshKit/Simulation` | not done | `App/Debug/SimulatedWorld.swift:11` conforms to the App's `NodeDiscovery` | 2 (2B, needs #12) |
| 11 | Data-driven per-kind validation tables | not done | `EnvelopeBody.swift:164` hand-written per-kind table; spec 5 table at `PROTOCOL.md:132` | none: spec-process redesign; revisit when the next body type is planned |
| 12 | `NodeDiscovery`/`ProbingTransport` into AppSupport | not done | `App/Model/NodeDiscovery.swift:13,41` | 2 (2B) |
| 13 | `FailureExplainer` advice hook | not done | demo wording at `FailureExplainer.swift:217, 290` | 1 |
| 14 | Non-throwing `CrewKey` init | not done | `CrewKey.swift:25` `init(bytes:) throws` | none: `try? CrewKey(bytes:)` is already the failable form; a same-label `init?(bytes:)` is an invalid redeclaration in Swift, and any `Crew/` edit raises the exit review to xhigh (decision 2) |
| 15 | `Friend.positionTimeMs` for dump seeding | not done | `SimulatedNode.swift:61-73` (no time); dump time stamped `now` in `SimulatedNode+Firmware.swift:417, 428` | 2 (2D): needs `SimulatedNode+Firmware.swift` (P4 set) |
| 16 | `positions()` sync vs async siblings | not done | `Session.swift:343` vs `:329, :336, :359` | 2 (2A; Session.swift, breaking) |
| 17 | `AppState` carries demo-only fields | not done | `AppState.swift:66, 71, 79` | 2 (2B, with #23; festy uses `AppState`/`AppStateStore`) |
| 18 | Tag positions with origin (dump vs packet) | not done | `Session.swift:343`; no origin field in `NodePosition.swift` | 2 (2A) |
| 19 | `BLETransport.restored(central:) async` waits itself | not done | `BLETransport.swift:682` | 2 (2B; Transport/BLE is P4 set) |
| 20 | Listen-only connect guard | not done | `NodeConfigExecutor.swift:479` always enqueues removal checks | 2 (2C; spec 13.5 security behaviour, needs a design call) |
| 21 | Engine needed just for crew gating | done in code | `Session.requireCrew` is public (`Session.swift:372`); `docs/festy-integration.md:22` names it | 1 (one doc sentence: gating without an engine) |
| 22 | `FailureExplainer` hook for app errors | not done | `FailureExplainer.swift:30-45` folds others to "Something went wrong" | 1 (with #13) |
| 23 | Split demo state from reusable `AppState` | not done | same as #17 | 2 (2B) |
| 24 | One process-wide `NodeDiscovery`/central | not done | discovery is per host (`App/Model/NodeDiscovery.swift`); central in `Transport/BLE` | 2 (2B) |
| 25 | Split `tools/vectors/generate.py` | not done | one file, 3526 lines | 1 (vectors byte-identical) |
| 26 | Body cases break exhaustive switches | not done | no checklist in `CLAUDE.md` or briefs | 1 (checklist doc, with #33) |
| 27 | Roster vectors need `from_node 0` | not done | spec Seal step 1 `PROTOCOL.md:216`; section 10 note | 2 (2D; `spec/vectors` is P4 set) |
| 28 | `OutboundMessage` holds `text` and `event` | not done | `DeliveryTypes.swift:61-85`; `DeliveryEngine.swift:903` | 2 (2A) |
| 29 | No diagnostic kinds for events | not done | `DiagnosticMapper.swift:102-104` returns `[]` | 1 |
| 30 | `sealEvent` in a test file | not done | `Tests/MeshKitTests/Delivery/DeliveryEventTests.swift:672` | 1 |
| 31 | `markRead` cannot tell an event | done | `DeliveryEngine.swift:39` (64 pairs), `:1086` `isInboundEvent` returns `.notSent` | none |
| 32 | Simulated friends do not receipt events | done | `SimulatedNode+Firmware.swift:142-156` `friendResponse` (`.event`: receipt) | none |
| 33 | Briefs must list every exhaustive switch | not done | as #26 | 1 (with #26) |
| 34 | One `.record` case instead of four | partly | `DeliveryTypes.swift:219-224` still four record cases (receipt cases reshaped in P4-14) | 2 (2A) |
| 35 | Receipt decision in two simulator places | done | `SimulatedNode+Firmware.swift:142-156`, one `friendResponse` | none |
| 36 | `RosterAnnouncePolicy.onReady` not idempotent | not done | `RosterAnnouncePolicy.swift:48-52` always returns true and re-arms | 1 (additive `onReadyIfNeeded`; changing `onReady` is ruled out by `RosterAnnouncePolicyTests.swift:55-57`) |
| 37 | `.memberHeard` only for envelopes | not done (doc) | `docs/festy-integration.md:37` says "envelope of any type", not that positions never count | 1 (doc line) |
| 38 | `announce` maps cancel to `.notReady` | not done | `DeliveryEngine.swift:340-342`; festy only uses `if case .sent` (`MeshAnnounceDriver.swift:55`), so a new case is additive | 2 (2A; `DeliveryEngine.swift` is P4 set) |
| 39 | `receiveRosterAnnounce` silent without crew | partly | doc already says nil without a crew (`SimulatedNode.swift:257-261`); no demo caller (only `RosterAnnounceTests.swift:129-130`) | none (one line in festy-integration.md, P1-G: log the nil in your own world) |
| 40 | `NIDiscoveryToken` 297 bytes | done | `decisions.md` "Festy #40" (Phase 4c section) | none |
| 41 | Multiple crews per phone and node | design item | notes #41 | none: a later design chat (spec Draft 10 question) |

Counts: done 6 (#4, #8, #31, #32, #35, #40), done in code with a doc gap 1 (#21), partly 4 (#2, #3, #34, #39), not done 29, design 1. Phase 1: 14 items (#2, #6 part, #7, #9, #13, #21, #22, #25, #26, #29, #30, #33, #36, #37). Phase 2: 17 items (#1, #3, #5, #10, #12, #15-#20, #23, #24, #27, #28, #34, #38; plus #6's DeliveryStore part). None: 10 (#4, #8, #11, #14, #31, #32, #35, #39, #40, #41).

## 2. Phase 4 file set (Phase 1 must not edit)

From `docs/briefs/phase4c-plan.md` sections 2, 5, 6 and `docs/handoff-2026-10-15-phase4c-chat2.md` (no bench handoff exists yet): `spec/PROTOCOL.md` section 11 and `spec/vectors/`, `Sources/MeshKit/Delivery/DeliveryTypes.swift`, `DeliveryEngine.swift`, `PacketSender.swift`, `Sources/MeshKit/Session/Session.swift`, `SessionTypes.swift`, `Sources/MeshKit/Simulation/SimulatedNode+Firmware.swift`, `Sources/MeshKit/AppSupport/AirtimePolicy.swift`, `Sources/meshctl/CLI*.swift`, `App/Model/LaunchOptions.swift`, `App/Model/MeshRuntime*.swift`, `Sources/MeshKit/Transport/BLE/*`. Also treated as Phase 4's for safety: `tools/field_report.py` and its test (4c bench reads its output; P1-C's one exception is below), `Tests/MeshKitTests/{Session,Delivery,CLI,BLE}/*` except what #30 needs. Touched by 4c outside that list (re-check before merge): `App/Debug/SimulationDriver.swift`, `App/Debug/AppModel+Simulation.swift`, `App/Views/DebugPanel.swift`, `AppSupport/ConversationTimeline.swift`, `AppSupport/ReceiptKnobs.swift`, `Diagnostics/*`, `tools/field_report*.py`. `Tests/MeshKitTests/Delivery/DeliveryTestSupport.swift` is P4 set too (4c-3's S3 default change likely pins `quietConfig`, line 216). Shared docs that 4c-3 may also edit (merge by hand, no conflict expected beyond adjacent lines): `docs/festy-integration.md`, `docs/testing-map.md`, `plan.md`, `decisions.md`.

Re-check before Phase 1 starts: if the 4c bench handoff exists by then, its "4c-3 scope" line wins over this list; the Phase 1 orchestrator diffs `main` against `efedf11` for the P4 set and stops if Phase 1's files moved.

## 3. Phase 1 (now)

**Worktree:** own worktree from `main` `efedf11`, branch `lora-fable40-p1-additive` (session name `lora-fable40-p1-additive`). Session title `(fable-40) P1: additive helpers and docs`. Orchestrator: Sonnet 5.5, high (project `CLAUDE.md`); Opus implementers where noted (decision 5). The session starts with cwd = its lora worktree, so `CLAUDE.md` and the project agents (`.claude/agents/meshkit-*.md`) load; use `meshkit-implementer`, `meshkit-code-reviewer`, `meshkit-verifier` by type. Brief: `docs/briefs/fable40-p1.md` (written after approval).

**Batches** (no two implementers on one file):

| Batch | Items | Files it may edit | API impact (festy) | Agent, model, effort |
|---|---|---|---|---|
| P1-A | #6 `AtomicJSONFile` (public, AppSupport): atomic 0600 write and quarantine (`.corrupt-<ms>` naming, 0600, pruning) only; each store keeps its own version/validate policy through a hook (AppState: `newerVersion`, never quarantines or overwrites a newer file, `AppState.swift:270-287`; NodeMarks: fail closed on newer, quarantine other mismatches, quarantined-file-but-no-file = corrupt, `NodeMarkStore.swift:61-80`). `AppStateStore` and `NodeMarkStore` move onto it; the one intended change is 0600 on NodeMarks' quarantined copy (`:142-158` lacked it). Keep `FileAppStateStore(url:clock:)` and `FileNodeMarkStore(url:)` (festy uses them). Existing store tests are the oracle | new `Sources/MeshKit/AppSupport/AtomicJSONFile.swift`, `AppSupport/AppState.swift` (store part only), `NodeConfig/NodeMarkStore.swift`, new `Tests/MeshKitTests/AppSupport/AtomicJSONFileTests.swift`, existing AppState/NodeMark store tests | additive | implementer, **Opus, high** (data-loss class) |
| P1-B | #9 Keychain store in MeshKit: `SystemKeychainSecretStore` (distinct name so festy's own `KeychainSecretStore` keeps compiling); queries identical to the demo's (`kSecClassGenericPassword`, `service`, `account`, `AfterFirstUnlockThisDeviceOnly` on add; `App/Platform/KeychainSecretStore.swift:23-27, 51`) so stored invites stay readable (UNVERIFIED on a device); public error carrying `status: OSStatus`; `removeEverything()` (`:60-68`, used by `-SimReset`); a `KeychainAPI` seam for tests; one opt-in live test behind `MESHKIT_KEYCHAIN_TESTS=1`, off in the gate. The demo switches to it; the App file is deleted (the gate reruns `xcodegen`) | new `AppSupport/SystemKeychainSecretStore.swift`, new tests, `App/Platform/KeychainSecretStore.swift` (delete), `App/Model/AppServices.swift` (`:21, 27, 59`), `App/Debug/SimulatedSecretStore.swift` (`:11, 15, 41`, the `errSecMissingEntitlement` match) | additive | implementer, **Opus, high** (secrets) |
| P1-C | #13 + #22 `FailureExplainer`: an optional parameter on the static `explain` (`appExplanation: ((Error) -> Explanation?)?` tried first, plus injectable crew-setup advice), defaults = today's wording; no global state. #36 `RosterAnnouncePolicy`: additive `onReadyIfNeeded(nowMs:) -> Bool` (true once per connection; repeats while connected return false and leave `nextPeriodicAtMs` alone); `onReady` unchanged (pinned by `RosterAnnouncePolicyTests.swift:55-57`). #29 diagnostic kinds `outboundEvent`/`incomingEvent` (msg id, kind number, state; never `ref` text): every exhaustive switch (`DiagnosticEvent.swift:185, 228`, `DiagnosticFormat.swift:5-45, 70+`), version-pin tests (`DiagnosticFormatTests.swift:67, 92, 146`, `DiagnosticLeakTests.swift:104-110`), the mapper's `previous` dedupe for events (`DiagnosticMapper.swift:203`), and the two names in `tools/field_report.py` `APP_KINDS` (`:20-29`) with one test row (the one P4-adjacent edit, allowed: 4c batch E is done) | `AppSupport/FailureExplainer.swift`, `AppSupport/RosterAnnouncePolicy.swift`, `Diagnostics/DiagnosticEvent.swift`, `DiagnosticMapper.swift`, `DiagnosticFormat.swift`, `DiagnosticRedaction.swift`, `tools/field_report.py` (`APP_KINDS` only), `tools/field_report_test.py` (one row), tests in `AppSupport/`, `Diagnostics/` | additive (festy has no switch on `DiagnosticKind`: grep 2026-10-15) | implementer, Sonnet, high |
| P1-D | #30 move `sealEvent` into a new shared file (not `DeliveryTestSupport.swift`, which 4c-3 likely edits); delete `DeliveryEventTests.swift:671-676` (two copies would be a redeclaration) | new `Tests/MeshKitTests/Delivery/DeliveryEventTestSupport.swift`, `DeliveryEventTests.swift` (helper lines only) | none | implementer, Sonnet, medium |
| P1-E | #25 split `generate.py` into a package (one module per vector file plus a shared helper module, `generate.py` stays the entry point); `spec/vectors/*.json` byte-identical (`git diff --exit-code spec/vectors`) | `tools/vectors/*` | none | implementer, Sonnet, medium (mechanical moves by script where possible) |
| P1-F | #7 vendor the Meshtastic `.proto` files at `v2.7.26` into `proto/meshtastic/` as plain files (`meshtastic/*.proto`, `nanopb.proto` at its root, LICENSE, a `VERSION` line with the pinned commit), drop the submodule; source = the main checkout's populated submodule (the new worktree's is empty); `tools/gen-proto.sh` paths unchanged. Check with `diff -r` against the submodule checkout; rerun `gen-proto.sh` only if `protoc`/`protoc-gen-swift` versions match the committed output, then `Sources/MeshProto/` must be byte-identical. Spec line `PROTOCOL.md:14` left alone | `.gitmodules`, `proto/meshtastic/**`, `tools/gen-proto.sh` (comment only), `CLAUDE.md` layout line, `plan.md:109`, `decisions.md:26` | none (consumers stop cloning a submodule) | orchestrator + Haiku script run; only if decision 3 is yes |
| P1-G | Docs: #2 staleness rule, #21 gating-without-engine and #39 (a simulated node without a crew returns nil: log it in your world) in `docs/festy-integration.md`; #37 `.memberHeard` never fires for plain position packets; #26/#33 "adding an enum case" checklist (EnvelopeBody, DeliveryUpdate, DiagnosticKind, AnnounceResult: every exhaustive switch by file, found with a grep command) in new `docs/briefs/checklist-enum-cases.md`, linked from `CLAUDE.md` "Orchestrating" | `docs/festy-integration.md`, new checklist file, `CLAUDE.md` (one line) | none | orchestrator |

Merge checklist (main checkout and every other worktree, P1-F): `git submodule deinit -f proto/meshtastic`, remove `.git/modules/proto/meshtastic`, then merge or check out; the bench worktree does the same when it next takes main. P1-C's `APP_KINDS` edit: re-check `tools/field_report.py` against main before merge. A rebuilt demo app carries P1-B (Keychain readability on the phone UNVERIFIED).

Order: P1-A, P1-B, P1-C, P1-D, P1-E in parallel (disjoint files, build folders `.build-impl-1..3`, at most three at once); P1-F and P1-G by the orchestrator meanwhile.

**Tests:** each batch writes its tests first: AtomicJSONFile (atomic replace, 0600, corrupt file quarantined and pruned, version mismatch path, existing AppState/NodeMark fixture files still load); Keychain store (query dictionaries per call through the seam, not-found vs error, delete idempotent; live test opt-in); FailureExplainer hook precedence and default wording unchanged; `onReadyIfNeeded` (first true, repeats false and the timer unchanged, true again after `onDisconnect`); event diagnostics (mapper, JSON format, redaction never logs `ref`); vectors byte-identical; MeshProto byte-identical.

**Gate and review:** `tools/check.sh` on the staged tree (full, once per batch round and on the final tree). Exit review: `meshkit-code-reviewer` method, Opus, high, over `git diff efedf11..HEAD` minus vectors/MeshProto; not xhigh (no `Crew/`, no wire format). Fix re-check (Opus medium) for any security or data-loss fix. Handoff per project `CLAUDE.md`; `plan.md` Progress log and `decisions.md` entries (F40-n ids) in the worktree.

**Done when:** all P1 items in, gate ALL CHECKS PASSED, exit review triaged and fixed, `git diff --exit-code spec/vectors Sources/MeshProto` clean, no file of the P4 set in `git diff --stat efedf11..HEAD`, committed on the branch (on the user's ask), handoff written. Merge only on the user's go.

**Merge point (decision 1):** recommended **after the 4c bench ends and before 4c-3 starts**: 4c-3 runs its gate on top, and `0.3.0` carries Phase 1 (one festy bump). The bench's binaries are not rebuilt under it. If 4c-3 starts first, Phase 1 waits and ships after the tag as `0.3.1`. The hub merges with `git merge --no-ff` into `main` only on the user's go, after rerunning the gate on the merge.

## 4. Phase 2 (after Phase 4)

**Start conditions:** 4c-3 committed, `0.3.0` tagged and pushed, the post-Phase-4 Fable review of lora done and its findings file named by the lora hub, Phase 1 merged (or explicitly dropped), festy on `0.3.0` or later. The hub then rewrites this section into `docs/briefs/fable40-p2.md` against the new `main`, re-runs the status column for every Phase 2 item, and gets the user's approval before any Phase 2 session starts.

**Taking in the Fable review:** each finding is triaged into one of the groups below (or a new group 2E), marked "drop" with a reason, or handed back to the lora hub when it is Phase 4 or wire-format work. Findings that overlap an item here merge into that item (the finding's wording wins on scope). The Phase 2 plan lists every finding with its triage.

**Groups** (each a separate session in its own worktree; one festy bump at the end, tag `0.4.0`, because 2A breaks festy's API):
- **2A API reshape (breaking):** #3 + #28 + #34 (payload enum in `OutboundMessage`, one record update case, body table in `attempt()`), #38 (`AnnounceResult.cancelled`, additive for festy), #16 + #18 (async `positions(replayCurrent:)` with an origin tag; closes #2's API half), #5 (altitude type, coarse accuracy from `precision_bits`). Opus high implementer (delivery state machine), Opus high review. Files: Delivery/*, Session/*, Location/*.
- **2B Host glue:** #1 + #12 + #10 + #24 + #17 + #23 + #19 (`MeshClient` in AppSupport owning Session, engine, executor, selector, one event stream; `NodeDiscovery` + `ProbingTransport` + scripted world in MeshKit; one shared central; lean pairing state; `restored(central:) async`). Biggest item: needs a design pass (Plan agent or hub) before implementation. Opus high.
- **2C NodeConfig:** #20 listen-only guard, after a spec 13.5 read of what listen-only may skip. Opus high (security behaviour).
- **2D Simulator, spec, store:** #15 `Friend.positionTimeMs`, #27 roster vector without `from_node 0` (spec + vectors + Python reference; spec adversary on that paragraph), `DeliveryStore` onto `AtomicJSONFile` (#6 rest). Sonnet high; Opus for the store move.

## 5. Decisions (user, 2026-10-15)

Answers, word for word: "1. do recc 2. drop? if its not neccessary? 3. yes 4. two now 5. as written (probably wanna run a simple good fable reviewer after all 40 are done ?"
- 1: merge after the 4c bench, before 4c-3 (fallback `0.3.1`). 2: #14 dropped (not necessary: `try?` already gives the optional). 3: vendor the protos in Phase 1. 4: AppState and NodeMarks now, DeliveryStore in Phase 2. 5: models as written.
- Added from answer 5: **a final Fable review** after Phase 2 (all items done): one read-only Agent, model fable, effort high, over the whole fable-40 diff (`efedf11..` the Phase 2 merge) against the notes file; findings saved to `docs/briefs/fable40-final-review.md` and triaged by the hub (fix chat or deferred findings). Phase 2's plan gets this as its last step.

Original questions, kept for reference:

1. **Phase 1 merge point:** after the 4c bench, before 4c-3 (`0.3.0` carries it) vs after the tag as `0.3.1`. *Recommend: before 4c-3*, falling back to `0.3.1` if 4c-3 starts first.
2. **#14 (`CrewKey init?`):** drop vs add a differently named failable init. *Recommend: drop* (`try?` already does it; avoids a `Crew/` edit and an xhigh review).
3. **#7 vendor the `.proto` files in Phase 1:** yes vs leave the submodule. *Recommend: yes* (festy's resolve no longer clones from GitHub; generated code unchanged; GPL license file kept with the protos).
4. **#6 scope:** Phase 1 migrates `AppStateStore` and `NodeMarkStore`, `DeliveryStore` waits for Phase 2 vs all three now vs helper only. *Recommend: two now, DeliveryStore in Phase 2* (it sits next to the Phase 4 delivery code).
5. **Phase 1 models:** Sonnet high orchestrator with Opus high implementers for P1-A (data-loss class) and P1-B (secrets), Sonnet for the rest, Opus high exit review. This overrides project `CLAUDE.md` "Models" (Opus implementer only for `Crew/`), as P4-17 did. *Recommend: as written.* Alternative: Sonnet implements everything.

## 6. Festy follow-ups (listed only; made in a festy phase)

- After Phase 1 (with the `0.3.0` or `0.3.1` bump): replace `App/Mesh/Platform/KeychainSecretStore.swift` with `SystemKeychainSecretStore` (same service string); write `roster.json` through `AtomicJSONFile`; drop the `crewReadyAnnounced` gate for `onReadyIfNeeded`; move `MeshWording.swift`'s error wording into the `FailureExplainer` hook; seed positions per the new staleness doc line; any `try! CrewKey(bytes:)` in `MockMeshWorld.swift` becomes `try?` (no lora change).
- After Phase 2 (`0.4.0`): adopt `MeshClient` and delete the ported `MeshRuntime*`, `NodeDiscovery`, `ProbingTransport`; adopt the new `DeliveryUpdate`/`OutboundMessage`/`AnnounceResult` shapes; `positions(replayCurrent:)` with origin instead of the dump workaround; `restored(central:) async` instead of the task-group wait; replace `MockMeshWorld` with the MeshKit scripted world and `Friend.positionTimeMs`; lean pairing state migration of the stored file.

## 7. Reporting

The hub messages the lora hub once Phase 1 has started (plan approved, session id) and once Phase 1 is merged (merge commit, gate line). Phase 2 is proposed by the hub only after the lora hub reports `0.3.0` tagged and the Fable review done.
