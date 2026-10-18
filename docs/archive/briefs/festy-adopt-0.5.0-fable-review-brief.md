# Brief: Fable review of festy Task 2 (festy adopts MeshKit 0.5.0)

Read-only review, fresh context. Write findings only to the output file below; edit nothing else.

- festy worktree: `/Users/natanzamanzadeh/festy_app/.claude/worktrees/festy-mesh-0-3-0-bump-69a89d` (branch `claude/festy-adopt-meshkit-050-23f14e`, head 5c6650c). Diff: `git diff main..HEAD` (festy main 214e9e9). Skip generated files (`*.xcodeproj`, `Package.resolved` beyond the version line).
- The brief Task 2 followed: `~/lora_project/docs/briefs/festy-adopt-0.5.0-kickoff.md`. What festy must do: `~/lora_project/docs/festy-integration.md` "0.4.0 breaking changes" and "0.5.0 changes" (items 0-5). Policy rules: `~/lora_project/docs/briefs/location-policy-draft.md` (rules 1-17). Task 2's own handoff: `/Users/natanzamanzadeh/Library/Application Support/Claude/side-session-notes/local_257350c5-88a4-4ace-b175-6f245b315498/handoff-festy-adopt-0.5.0.md` (its decisions D1.., deferred items).
- MeshKit 0.5.0 source for API truth: `~/lora_project/Sources/MeshKit` (tag 0.5.0).

## Look for
1. Correctness of the location wiring: selector built per session, every setter pushed on every change (allowed, crew match, navigating, phone denied, node paired), phone `LocationSource` contract (`.phone`, `fixTimeMs` never 0), "my location" never blank or frozen across pairing, unpairing, crew switch, app background/foreground, permission change. Judge the Task 2 deferral "the allowed flag is read only at build": is it a real bug (the user toggles the setting and nothing changes until a rebuild)? If so, should-fix.
2. `setsRadioClock: true` on every `Session` festy builds.
3. Crew markers: `checkedFixTimeMs`, "last seen" after 15 min, never hidden; node fixes publish `accuracyM`.
4. 0.4.0 changes: crew epoch switching, `noCrew` retry (FR-4), `events()` before `start()`, pairing storage: `FilePairingStateStore` on the same URL as anything else festy writes (two writers on one URL quarantine each other): confirm nothing else writes that file.
5. Lifecycle: Session/transport rebuilds use a new transport (FR2), tasks cancelled on stop, no retain cycles holding a Session.
6. Deleted festy code (`MyLocationPolicy`, `MeshSeedPolicy`): nothing still depends on what it did that the selector does not cover (e.g. seeding from NodeDB on connect: Task 2's choice is recorded in its handoff).
7. Tests: do festy's tests cover the new wiring, and do they assert the right thing.

## Output
`~/lora_project/docs/briefs/festy-adopt-0.5.0-fable-review.md`: a 3-line verdict, then findings RV2-n with severity (blocker / should-fix / minor), file:line, scenario, how confirmed (code read / traced / test run), "policy question for Natan: yes/no", fix, regression test. Then "Checked and fine" and "Not checked". You may run `swift test` in the festy worktree with `--scratch-path .build-review`; do not run xcodebuild (another job builds the app).
