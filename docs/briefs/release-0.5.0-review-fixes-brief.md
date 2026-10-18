# Brief: MeshKit 0.5.0 Fable review fixes, batch 1 (RV-1, RV-2)

Goal: fix the two should-fix findings of the Fable review that are not policy questions, before the 0.5.0 tag. Findings in full: `docs/briefs/release-0.4.1-fable-review.md` (RV-1, RV-2). Rules: `docs/briefs/location-policy-draft.md` (rules 4, 10, 17). RV-3 (crew-marker clamp) is a policy question for Natan and is NOT in this batch; do not touch `checkedFixTimeMs`.

Worktree: `/Users/natanzamanzadeh/lora_project/.claude/worktrees/lora-0-5-0-review-fixes` (branch `lora-0-5-0-review-fixes`, from main 85efbe7 + this brief). Build folder `.build-impl-1`. Never commit.

## RV-2 (code): own live packet with a future GPS stamp must not read fresh
- In `Sources/MeshKit/Location/NodePosition.swift` `myFixTimeMs(nowMs:)`, `.packet`: when a GPS stamp is present (`gpsTimestampMs > 0`), return it if `<= upper`, else return nil. Never fall through to `checkedFixTimeMs` when a stamp is present. Keep the no-stamp path exactly as is (send time present → `checkedFixTimeMs`; nothing → nil). Update the doc comment to say a present stamp decides alone in both directions.
- Regression tests first (they must fail before the fix):
  - `Tests/.../NodePositionTrustTests.swift`: `.packet`, `gps = now + 2 min`, `fix = now - 1 s`, `arrival = now` → `myFixTimeMs == nil`. Keep `testRule10MyOwnLivePacketIsTheClampedTime` unchanged (no-stamp case).
  - `LocationSourceSelectorTests`: like `testRule04AnOldGpsStampOnALivePacketKeepsThePhone`, but with the future stamp → the shown source stays `.phone`.
- Test names follow the existing `testRuleNN...` style.

## RV-1 (docs): festy Task 2 list in `docs/festy-integration.md`, section "0.5.0 changes", "What festy must do in Task 2"
festy builds its own `Session` (festy `App/Mesh/MeshRuntime.swift`, `Session(transport:clock:config:)`), does not use `MeshClient`, and has no `LocationSourceSelector` yet (its own `MyLocationDirector`/`MyLocationPolicy`). Rewrite the list so it is correct for that host:
- Add: pass `setsRadioClock: true` to `Session.init` (or adopt `MeshClient`); without it rule 17 never runs. Make it a done criterion.
- Reword items 1-3 from "adapt" to "build": build the selector from the session (`NodeLocationSource(positions:myNodeNum:clock:)`, `LocationSourceSelector.availability(from:)`), wrap festy's `LocationManager` as a `LocationSource` (`.phone` fixes, `fixTimeMs` always set and never 0), subscribe to `shownFixChanges()` and `myLocation()`, push the setters (allowed, crew match, phone denied, navigating), and replace `MyLocationDirector`'s switching with the selector.
- Keep every other item and the breaking-change list as they are. Check each symbol you name against `Sources/` (grep); do not invent API.

## Files you may edit
- `Sources/MeshKit/Location/NodePosition.swift`
- `Tests/MeshKitTests/**/NodePositionTrustTests.swift`, `Tests/MeshKitTests/**/LocationSourceSelectorTests.swift` (find the real paths)
- `docs/festy-integration.md`
Nothing else. Report anything else you think needs changing as an open question.

## Done criteria and commands
- New tests fail on the unfixed code, pass after (`tools/check.sh --quick NodePositionTrustTests LocationSourceSelectorTests`, record both outputs).
- Then the full gate once in the worktree: `tools/check.sh` → ALL CHECKS PASSED; copy the summary lines into your report.
- Report: diff summary per file, test names added, gate summary, open questions.
