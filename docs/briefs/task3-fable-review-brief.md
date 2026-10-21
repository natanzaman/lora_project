# Brief: Fable review of Task 3 (festy phone tests) changes and its MeshKit findings

Read-only review, fresh context. Edit nothing; return the report as your final message (the hub saves it to `~/lora_project/docs/briefs/task3-fable-review.md`).

Since the last Fable reviews (MeshKit 0.5.0; festy Task 2, `docs/briefs/festy-adopt-0.5.0-fable-review.md`), the only code change is festy Task 3's. lora main since de162dc has only agent and CLAUDE.md docs: out of scope.

## Scope
1. **festy Task 3 diff.** Worktree `/Users/natanzamanzadeh/festy_app/.claude/worktrees/festy-mesh-0-3-0-bump-69a89d`, branch `claude/festy-task3-phone-tests-8032f5`, head 60d84b0. Diff: `git diff d2b972f..60d84b0` (base = festy main at Task 3 start). Code: commit 8c1e454 (secret-free mesh lines in the diagnostics log: `Sources/FestyCore/MeshDiagnostics.swift`, `App/Mesh/MeshRuntime*.swift`, tests `Tests/FestyCoreTests/MeshDiagnosticsTests.swift`); its brief `docs/briefs/task3-mesh-diagnostics.md`. Docs: `docs/mesh-acceptance.md` (results).
2. **Task 3's MeshKit findings**, to confirm or refute against MeshKit 0.5.0 source (`~/lora_project/Sources/MeshKit`, `~/lora_project/docs/briefs/location-policy-draft.md` rules 1-17, `~/lora_project/decisions.md`): `/Users/natanzamanzadeh/Library/Application Support/Claude/side-session-notes/local_257350c5-88a4-4ace-b175-6f245b315498/task3-meshkit-findings.md` (MK-1 radio clock has no typed result; MK-2 own packets carry no GPS `Position.timestamp`, likely `position_flags` lacks TIMESTAMP, so rule 10 must stay; MK-3 a still phone's own fix reads "last seen" after 15 min because of festy's 5 m distance filter plus rule 15). Also the two follow-ups at the end of `docs/mesh-acceptance.md` ("You're here" on an old fix; member sheet hides "via mesh").

## Look for
1. Diagnostics lines: nothing secret or precise ever logged (no invite, PSK, PIN, key, node private data, coordinates beyond what the brief allows); log volume bounded (reconnect storms, per-packet lines); no work on the main actor that can stall; the radio-clock prefix match is safe if MeshKit's free text changes.
2. MK-2: does any 0.5.0 rule (crew markers, RV-3 stamp sanity, rule 10, `checkedFixTimeMs`) assume a GPS stamp that this firmware config never sends? What do crew markers show today with only `Position.time`? Is setting the TIMESTAMP flag in `NodeConfigPlan` the right fix (airtime, firmware default, existing nodes need re-apply)? Policy question for Natan: yes/no.
3. MK-3: real bug? Where should the fix live (MeshKit `PhoneLocationSource`/rule 15 vs host heartbeat)? Does it also hit `live/` uploads or other crew members' view of me?
4. MK-1: worth a typed `SessionNote.Code` now or later?
5. Follow-ups: is "You're here" on a 21-min-old mesh fix a should-fix (wrong guidance at a festival), and where does it belong?
6. Tests: do the new tests assert the right thing.

## Output
A 3-line verdict, then findings T3R-n with severity (blocker / should-fix / minor), repo and file:line, scenario, how confirmed (code read / traced / test run), "policy question for Natan: yes/no", where the fix lives (festy or MeshKit), fix, regression test. Then "Checked and fine" and "Not checked". You may run `swift test --scratch-path .build-review` in the festy worktree; no xcodebuild, nothing on hardware, no git writes.
