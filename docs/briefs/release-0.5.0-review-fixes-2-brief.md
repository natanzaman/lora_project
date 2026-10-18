# Brief: MeshKit 0.5.0 Fable review fixes, batch 2 (RV-3, RV-4, RV-5, RV-7)

Goal: last fixes before the 0.5.0 tag. Findings in full: `docs/briefs/release-0.4.1-fable-review.md` (RV-3, RV-4, RV-5, RV-7). Natan, 2026-10-17, standing go-ahead: "continue with progress (dont ask for allow, just do the reccomended)", so each finding takes the review's recommended fix. RV-6 (demo only), RV-8 (spec, later release) and RV-9 are not fixed. Batch 1 (RV-1, RV-2) is already on this branch's base (9cbff76).

Worktree: `/Users/natanzamanzadeh/lora_project/.claude/worktrees/lora-0-5-0-review-fixes-2` (branch `lora-0-5-0-review-fixes-2`, from 9cbff76 + this brief). Build folder `.build-impl-2`. Never commit. Write each regression test first and record that it fails on the unfixed code.

## RV-3 (policy, recommended option taken): crew markers trust an old GPS stamp
- `Sources/MeshKit/Location/NodePosition.swift` `checkedFixTimeMs(nowMs:)`, `.packet`: a GPS stamp no later than the upper bound and not earlier than a new `public static let stampSanityEpochMs: Int64 = 1_672_531_200_000` (2023-01-01T00:00:00Z: earlier than any MeshKit build, so an earlier stamp is an unset or garbage clock) is returned however old. The 15 min lower bound (`stampPastToleranceMs`) then applies only to the node's send time (`fixTimeMs`), which can be a slow clock. Order: GPS stamp (sanity epoch ≤ gps ≤ upper) → send time (plausible as today) → arrival. A GPS stamp below the epoch or above the upper bound is skipped as today. `.nodeInfo`/`.replayed` unchanged. Note: test clocks run at about 1_700_000_000_000 (2023-11), above the epoch.
- Doc comments on `checkedFixTimeMs`, `stampPastToleranceMs` and the new static say why (rule 17 sets every festy radio's clock; a GPS stamp is real fix time; a live packet and its replay now agree, closing P2E-D1 (b)).
- `myFixTimeMs` unchanged.
- Tests (`Tests/MeshKitTests/Location/NodePositionTrustTests.swift`): new: `.packet`, gps = now - 2 h, fix = now - 1 s, arrival = now → `checkedFixTimeMs == now - 2 h`; gps below the epoch (2000-01-01) with a plausible send time → the send time; the same packet live and after replay (`.replayed` copy as FR-7 builds it) gives the same time. Rework `testRule10AStampMoreThanFifteenMinutesBeforeTheArrivalIsNotTrusted` so it covers the send time (no GPS stamp) and keep its intent; update the "crew markers keep the clamp" assertion in `testRule10MyOwnLivePacketWithAnOldGpsStampIsNotFresh` and in `testRule10MyOwnLivePacketWithAFutureGpsStampIsNil` only where the new rule changes the expected value (a future stamp is still skipped). Grep `Tests/` for other `checkedFixTimeMs` expectations (FR-7 replay tests in `Session`/integration tests) and adjust only those the new rule changes; list each changed expectation in the report.

## RV-4: owed clock write survives a restart hold on its retry
- `Sources/MeshKit/Session/Session.swift` `sendRadioClock`: drop the `!isRetry` condition on the `nodeRestarting` branch; remove the `isRetry` parameter if nothing else uses it. It cannot spin: the owed path is bounded by `epoch == linkEpoch` and waits for the hold's end before each try.
- Test (`Tests/MeshKitTests/Session/SessionRadioClockTests.swift`): refuse the first write `notReady` (config re-read), set an untimed restart hold on our node before the retry, release it → exactly one `set_time_only` reaches the node. Use the file's existing helpers.

## RV-5: a shown fix with no time is not "last seen 1970"
- `Sources/MeshKit/Location/LocationPolicy.swift` `fixState(of:source:nowMs:)`: when `fix.fixTimeMs <= 0` (age unknown), skip the last-seen check and return `.live`/`.aging` by source. Doc comment says so.
- Test (`Tests/MeshKitTests/Location/LocationPolicyTests.swift`): `fixTimeMs: 0`, same source → `.live`; other source → `.aging`.

## RV-7: doc comments that disagree with the code
- `Sources/MeshKit/Location/LocationSource.swift:16`: `accuracyM` is filled from the node's coarse accuracy (`NodeLocationSource`), not "the node does not report it".
- `Sources/MeshKit/Location/LocationPolicy.swift` ~41-42 (`Inputs.nodeFix`): trusted per rule 10 via `NodePosition.myFixTimeMs(nowMs:)` (what `NodeLocationSource` uses), not `checkedFixTimeMs`.
- `Sources/MeshKit/Location/LocationPolicy.swift:4`: add that rule 17 (radio clock) lives in `Session` (`setsRadioClock`).

## Docs
- `docs/festy-integration.md`, section "0.5.0 changes": update the rule 10 line (crew markers: a GPS stamp from 2023 on is trusted however old; the 15 min bound covers only the send time), Task 2 item 4 (unchanged API, note the marker now shows the real age), and add RV-3/RV-4/RV-5 to the Fixes line in one short clause each.
- `decisions.md`: in P2E-D1 mark (b) closed by RV-3 and (d) closed by RV-4. Add one entry after P2E-D1: "**0.5.0 Fable review triage** (2026-10-17, `docs/briefs/release-0.4.1-fable-review.md`): RV-1, RV-2 fixed (0e5fc30); RV-3 crew markers trust an old GPS stamp above `stampSanityEpochMs` (Natan's standing go-ahead to take the recommended option; reverse: restore the 15 min lower bound for the GPS stamp in `checkedFixTimeMs`); RV-4, RV-5, RV-7 fixed; RV-6 not fixed (demo only); RV-8 deferred to a later release, before a second client (rules 10 and 17 into `spec/PROTOCOL.md`); RV-9 agreed as recorded. Rule 6 stays judged by precision bits when present (reverse: compare `accuracyM` only)."
- `docs/briefs/location-policy-draft.md`: if its rule 10 text states the 15 min bound for GPS stamps on crew packets, add one sentence for RV-3; else leave it.

## Files you may edit
`Sources/MeshKit/Location/NodePosition.swift`, `Sources/MeshKit/Location/LocationPolicy.swift`, `Sources/MeshKit/Location/LocationSource.swift`, `Sources/MeshKit/Session/Session.swift`, `Tests/MeshKitTests/Location/NodePositionTrustTests.swift`, `Tests/MeshKitTests/Location/LocationPolicyTests.swift`, `Tests/MeshKitTests/Session/SessionRadioClockTests.swift`, any other test file whose `checkedFixTimeMs` expectation RV-3 changes (list them), `docs/festy-integration.md`, `decisions.md`, `docs/briefs/location-policy-draft.md`. Nothing else; report anything else as an open question. Do not touch `spec/` or `tools/`.

## Done criteria and commands
- Each new test fails before its fix and passes after (`swift test --scratch-path .build-impl-2 --filter ...`; record both).
- Full suite: `swift test --scratch-path .build-impl-2 -Xswiftc -warnings-as-errors` → 0 failures, no warnings. The hub runs `tools/check.sh`.
- Report: per-file diff summary, tests added or changed (with old and new expectations), test outputs, open questions.
