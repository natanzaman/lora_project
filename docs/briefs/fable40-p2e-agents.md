# P2E agent briefs (orchestrator, 2026-10-17)

Parent brief: `docs/briefs/fable40-p2e.md` (approved by Natan; its "Work items" section is the spec for each part below). Policy of record: `docs/briefs/location-policy-draft.md` (17 rules; the draft wins over any summary). Repo: the P2E worktree, branch `lora-fable40-p2e-location-policy`. Every agent reads the Conventions and Working rules in `CLAUDE.md`, then only its own part of the parent brief and the files it names.

Shared rules for every part:
- Edit only the files listed for your part. Another implementer edits other files in the same tree at the same time: if the build breaks in a file you do not own, wait a minute and rebuild; never edit it. Report anything you needed from a file you do not own.
- API rule (Natan, 2026-10-17): the location API may change freely where that is simpler for festy (no dead parameters kept for source compatibility). List every public symbol you remove, rename or change, or public enum case you add, in your report. Persisted data is the hard limit: any file an older build wrote (delivery queue, pairing, `AppState`, positions) must still load. If your change would break that, stop and report.
- Deterministic tests with `ManualClock`, no sleeps. Each new test fails without your change.
- Never commit; never run `tools/check.sh`.

## A. Location policy + selector + demo wiring (meshkit-implementer, Opus high, `.build-impl-1`)
Scope: parent brief item A, points 1-9. Rules 1-15 (the MeshKit parts) from the draft.
May edit/create: `Sources/MeshKit/Location/` (new `LocationPolicy.swift` or similar; `LocationSourceSelector.swift`, `NodeLocationSource.swift`, `LocationSource.swift`, `NodePosition.swift` (the rule-10 time helper only; part D edits the replay lines after you)), `Tests/MeshKitTests/Location/` (any file, new ones allowed), `Tests/MeshKitTests/Integration/IntegrationLocationTests.swift` (or wherever it lives) and `StatusSummary` / `PermissionPresentation` and their tests only if they stop compiling or their meaning changes, `App/Model/MeshRuntime+Events.swift`, `App/Model/MeshRuntime.swift` (and `App/Model/AppModel.swift` / `App/Views/MapTab.swift` only if needed to show the aging / last-seen state compiles; keep it minimal).
Not: `Session.swift`, `MeshClient*`, `AppState.swift` (persisted; keep `locationPreference` as is).
Notes:
- The demo's `locationPreference` maps naturally to rule 1's "allowed" (`.node` = allowed, `.phone` = not allowed); keep the demo's "phone denied → radio even if preference is phone" behaviour only if the draft allows it (rule 14 says A–F still apply, so it may not: say what you chose).
- Port festy's rule-10 logic by reading festy's `~/festy_app/Sources/FestyCore/MeshFix.swift` (`MeshFixTime.resolve`), `MeshSupport.swift` (`MeshSeedPolicy.isFresh`) and `MyLocationPolicy.swift` (read only; never edit festy). Write MeshKit's own version with tests.
- State in your report: where the fix state (live / aging / last seen) lives and why it is the simplest for festy to draw; whether `trustedFixTimeMs` changed meaning; the public API change list.
- Run `xcodegen generate` is not needed (no new App files); if you add an App file, report it instead.
- Demo build check: `xcodebuild -project MeshKitDemo.xcodeproj -scheme MeshKitDemo -destination 'generic/platform=iOS Simulator' -derivedDataPath .build-xcode CODE_SIGNING_ALLOWED=NO build 2>&1 | tail -5` after `xcodegen generate` (the project is gitignored, generate it once).

## B. Radio clock on connect, rule 17 (meshkit-implementer, Opus medium, `.build-impl-2`)
Scope: parent brief item B.
May edit/create: `Sources/MeshKit/Session/Session.swift` (or a new small file in `Sources/MeshKit/Session/`), `Sources/MeshKit/Simulation/SimulatedNode+Firmware.swift` (accept and record `set_time_only`; a small accessor in another `SimulatedNode*.swift` file if the recording needs one), tests in `Tests/MeshKitTests/Session/` (new file preferred, e.g. `SessionRadioClockTests.swift`).
Not: `NodePosition.swift`, the `positions(replayCurrent:)` lines in `Session.swift` (part D, after you), `NodeConfigExecutor` (read it for how admin writes are sent).
Report the firmware rule you found or assumed for an admin message from a local client without a session passkey, and mark it UNVERIFIED.

## C. F40-FR-1 reconnect connect bound (meshkit-implementer, Opus high, own worktree, `.build-impl-3`)
Scope: parent brief item C and `decisions.md` entry F40-FR-1 (read that entry).
May edit/create: `Sources/MeshKit/Transport/BLE/BLETransport.swift`, `Sources/MeshKit/AppSupport/BLENodeDiscovery.swift` only if needed, `Tests/MeshKitTests/BLE/` (existing link tests or a new file), `Tests/MeshKitTests/MeshClient/MeshClientPairingTests.swift`.
Tests: a transport whose first link came up and dropped has its second connect still pending at 21 s; `MeshClient` pair, drop, +25 s, still connecting (not failed). Keep `connectTimeoutMs` as is unless a change is simpler.

## D. FR-6 + FR-7 + parallel flake (meshkit-implementer, Sonnet medium, `.build-impl-2`; runs after A and B)
Scope: parent brief item D and `decisions.md` entries F40-FR-6, F40-FR-7 and the `MeshClientCrewTests` flake.
May edit: `Sources/MeshKit/AppSupport/MeshClient.swift` (FR-6 only), `Sources/MeshKit/Session/Session.swift` (the `positions(replayCurrent:)` replay lines only), `Sources/MeshKit/Location/NodePosition.swift` (FR-7 only), `Tests/MeshKitTests/Session/SessionPositionOriginTests.swift` (create if missing), a MeshClient test file for FR-6, `Tests/MeshKitTests/MeshClient/MeshClientCrewTests.swift` (flake: per-test temp directory, test only).
Do not loop tests for the flake: the orchestrator proves it with 18 parallel runs.

## F. Docs (Sonnet medium, from the diff; after the code is final)
Scope: parent brief item F. Edits `docs/festy-integration.md`, `decisions.md`, the Status line of `docs/briefs/location-policy-draft.md`. The orchestrator gives the version verdict and the commit hashes.
