# Fable review of the fable-40 split (2026-10-15)

Reviewer: Agent general-purpose, model fable, effort high, read-only (191k tokens, 32 tool uses). Reviewed `docs/briefs/fable40-plan.md` (first draft) against `main` `efedf11`. Hub spot-checked findings 1, 2 and 9 in the code before taking them.

## Findings and what the hub did

| # | Sev. | Item | Finding (short) | Evidence | Hub |
|---|---|---|---|---|---|
| 1 | should-fix | #39 | Already documented; no demo caller of `receiveRosterAnnounce`, demo never uses `RosterAnnouncePolicy` | `SimulatedNode.swift:257-261`; only `RosterAnnounceTests.swift:129-130` calls it | taken: #39 → partly, phase none (one doc line in P1-G); `SimulatedWorld.swift` dropped from P1-D |
| 2 | should-fix | #29 | New kinds need `tools/field_report.py` `APP_KINDS` (else counted as skipped); list the exhaustive switches; `.outboundEvent` needs the mapper's `previous` dedupe | `field_report.py:20-29, 112-118`; `field_report_test.py:67-76`; `DiagnosticEvent.swift:185, 228`; `DiagnosticFormat.swift:5-45, 70+`; `DiagnosticFormatTests.swift:67, 92, 146`; `DiagnosticLeakTests.swift:104-110`; `DiagnosticMapper.swift:203` | taken (option A): P1-C may add the two names to `APP_KINDS` plus one test row; switches and dedupe named in the batch; merge checklist notes it |
| 3 | should-fix | #30 | `DeliveryTestSupport.swift:216` uses `DeliveryConfig()` defaults, so 4c-3 (S3) likely edits it | as cited | taken: new file `DeliveryEventTestSupport.swift`, only delete `DeliveryEventTests.swift:671-676` |
| 4 | should-fix | #9 | Constructed in `App/Model/AppServices.swift:21,27,59` and matched in `App/Debug/SimulatedSecretStore.swift:11,15,41` (`errSecMissingEntitlement`); needs public error with `status` and `removeEverything()`; query attributes must equal the demo's | `App/Platform/KeychainSecretStore.swift:23-27, 51, 60-68` | taken: file list and API requirements fixed; device readability UNVERIFIED |
| 5 | should-fix | #6 | Three real differences: NodeMarks quarantine has no chmod 0600; version policies differ per store; NodeMarks "quarantined file but no file → corrupt" | `NodeMarkStore.swift:61-80, 142-158`; `AppState.swift:270-287, 354`; `DeliveryStore.swift:180-185, 261` | taken: helper does atomic write + quarantine only, each store keeps its own version/validate policy via a hook; 0600 on NodeMarks' quarantine stated as intended hardening; existing store tests are the oracle |
| 6 | should-fix | #7 | Gitlink → plain files breaks merges into checkouts with a populated submodule; new worktree has an empty `proto/meshtastic`; `nanopb.proto` needed; doc lines `plan.md:109`, `decisions.md:26`; byte-identical only with same protoc versions | `tools/gen-proto.sh:16` | taken: source = main checkout's submodule at its pinned commit; `nanopb.proto` vendored; merge checklist with `submodule deinit` steps; `diff -r` instead of regenerating unless versions match; spec line left alone |
| 7 | nit | #38 | festy uses `if case .sent`, no exhaustive switch: a new case is additive; Phase 2 only because `DeliveryEngine.swift` is P4 set | `MeshAnnounceDriver.swift:55` | taken: reason fixed |
| 8 | nit | #36 | Additive design fixes festy's trap; `onReadyIfNeeded` must leave `nextPeriodicAtMs` alone; changing `onReady` is not an option (pinned by a test) | festy `MeshRuntime+Events.swift:210-213`; `RosterAnnouncePolicyTests.swift:55-57` | taken: stated in P1-C; decision 5 dropped (no real alternative) |
| 9 | nit | orchestration | `meshkit-*` agents exist in `.claude/agents/`; start the P1 session with cwd = the lora worktree so they load. Opus implementers outside `Crew/` override project CLAUDE.md "Models" | `.claude/agents/` | taken: section 3 and decision 5 (old 6) name the overridden rule |
| 10 | nit | #13/#22 | `FailureExplainer` is static; pick the hook shape in the brief (parameter, not global state) | `FailureExplainer.swift:30`; festy `MeshWording.swift:14-18` | taken: hook is an optional parameter on `explain` |

Also from the review (sequencing): 4c touched files outside the listed P4 set (`App/Debug/SimulationDriver.swift`, `AppModel+Simulation.swift`, `App/Views/DebugPanel.swift`, `AppSupport/ConversationTimeline.swift`, `ReceiptKnobs.swift`, `Diagnostics/*`, `tools/field_report*.py`, `docs/festy-integration.md`): added to plan section 2 as "4c touched; re-check before merge". Merge point recommendation judged sound.

## Not taken
None. Finding 2 offered two options; the hub took A (allow the `APP_KINDS` edit) because 4c batch E is finished and 4c-3 is engine work, so a conflict is unlikely, and the bench's "skipped" count stays honest.

## Reviewer agreed with (checked)
Counts 15 + 17 + 9 = 41; all "done" and "partly" statuses; every "not done" at its cited line; Phase 2 placement of #15, #16, #18, #19, #20, #27 by P4-set file; #6's DeliveryStore split; P1 batches file-disjoint; P1-E/P1-F no festy impact; festy uses `FileAppStateStore(url:clock:)`, `FileNodeMarkStore(url:)`, `FileDeliveryStore(url:)` (`festy_app/App/Mesh/MeshRuntime.swift:127-128, 320`): keep those inits.
