# Brief: N48 Check node and the executor turn, N49 GPS off by hand is no setup difference (2026-10-13)

Agent: `meshkit-implementer`, Sonnet, effort medium (two listed fixes, bug and minor). Build folder: `.build-impl-1/` (checkpoint `.build-impl-1/checkpoint.md`). HEAD: the commit that added this file (or `b3d0bea` plus this file, uncommitted).

## Context (read once)
- `decisions.md`: N48, N49 (with the user decisions of 2026-10-13), N45 (what the re-read does), N39 (d) only if you touch the restart hold.
- `spec/PROTOCOL.md` section 13.4, only the paragraphs on check-only and on re-sending `want_config_id`. No wire or spec change in this batch: nothing in `spec/` changes, and the plan's diff (`NodeConfigPlan.diff`) still lists `position.gps_mode`.
- N48: `Sources/MeshKit/NodeConfig/NodeConfigExecutor.swift`: `Timeouts` (~132), `check` (~373), `readyState` / `completeState` (~1181), `refresh` (~1265), `exclusive` / `acquire` / `release` (~1296), and how `sos` and `apply` start (`readyState()` at the top of their bodies). `NodeConfigWatcher` for waiting on session state. Existing tests: `Tests/MeshKitTests/NodeConfig/NodeConfigCheckRereadTests.swift`.
- N49: `App/Views/Crew/SetupSection.swift` (`matchRow`, `setupRows`, the Apply `confirmationDialog`, `presentFixGpsApply`), `App/Views/Crew/NodeSection.swift` (`gpsRows`, `fixGate`), `App/Model/AppModel.swift` `fixGps` (~305), `Sources/MeshKit/AppSupport/FixGpsRequest.swift`, `Sources/MeshKit/AppSupport/NodeGpsState.swift` (`crewCardLine`, `FixGpsGate`), `Sources/MeshKit/AppSupport/SetupFlow.swift` (`SetupCheckOutcome`). Do not change `App/Model/MeshRuntime+Actions.swift`: the setup state stays `.differences(["position.gps_mode"])` (Apply and Fix GPS still confirm exactly those ids), only the card's rendering changes.

## Files you may create or edit
- `Sources/MeshKit/NodeConfig/NodeConfigExecutor.swift`
- `Sources/MeshKit/AppSupport/FixGpsRequest.swift`, `Sources/MeshKit/AppSupport/NodeGpsState.swift`
- `App/Views/Crew/SetupSection.swift`, `App/Views/Crew/NodeSection.swift`, `App/Model/AppModel.swift` (only if `fixGps` needs it)
- Tests: `Tests/MeshKitTests/NodeConfig/*.swift`, `Tests/MeshKitTests/AppSupport/FixGpsRequestTests.swift`, `Tests/MeshKitTests/AppSupport/NodeGpsStateTests.swift`; new test files in those folders are fine.
Nothing else. If a fix needs another file, stop and report it as an open question.

## 1. N48: a check must not hand the turn on while the session is still re-reading
Today `check` holds the executor turn for its re-read (about 3 s on the phone, up to `refreshMs` = 30 s if the node stalls). If the re-read is cancelled or times out, the turn is released while the session is still `.handshaking`, and the next run (an SOS, an Apply) calls `readyState()` and throws `notReady` at once: an SOS fails "not ready" instead of waiting.
Changes (orchestrator's decision; do not widen them):
- a) New `Timeouts.checkRefreshMs` (default 15_000, public init parameter with that default, short `///` comment: a check's re-read gives up sooner than other re-reads so a queued SOS waits at most this long). `check` uses it for its own re-read (the one before the diff and the 13.4 one re-read of an incomplete dump inside `check`). Every other `refresh` keeps `refreshMs`. Simplest shape: give `refresh(watcher:)` a `timeoutMs` parameter defaulting to `timeouts.refreshMs`.
- b) When `check`'s re-read throws (timeout, `notReady` from `refreshConfig`, or cancellation), before the error leaves the `exclusive` body, wait until the session is no longer `.handshaking` (ready, or the link went down/stopped), bounded by `checkRefreshMs`. This wait must not end early because the task is cancelled (a cancelled check still must not release the turn mid-handshake); then rethrow the original error (a cancelled check still throws `CancellationError`).
- Do NOT change `readyState()` or how `sos` / `apply` start; no new waiting at their entry.
- Keep `guardRereads` correct on every path you touch (the existing timeout path zeroes it; keep that).
- A check that is NOT cancelled and whose re-read succeeds behaves exactly as today.

Tests (use the existing re-read test rig and clock):
- a check whose re-read stalls fails with `timedOut` after `checkRefreshMs`, not `refreshMs` (custom small values)
- an SOS queued behind a check whose task is cancelled during the re-read: the SOS waits for the handshake to finish and runs (no `notReady`); the check throws `CancellationError`
- the same with the re-read timing out while the handshake later completes: the queued run sees `.ready`
- a re-read where the link goes down: the wait ends at once (no extra delay), the check throws as today
- the guard counter after a cancelled check's re-read (extend an existing guard assertion)

## 2. N49: GPS turned off on the node is a notice, not a setup difference (user decisions 2026-10-13)
When the ONLY differing id is `position.gps_mode` (a button toggle on the node), Check node must not offer Apply: Apply would turn GPS back on and restart the node, while the button does it with no restart. When other ids differ too, nothing changes (all ids listed, Apply writes them all, `gps_mode` included: the node restarts anyway).
- MeshKit, pure (`FixGpsRequest.swift`): `public static func isGpsOnly(_ ids: [String]) -> Bool` (exactly `[gpsModeId]`). Tests.
- MeshKit text (`NodeGpsState.swift`): one constant for the button hint, model-neutral with the T1000-E example: `"Turn it on with the node's button (on a T1000-E, press it 3 times). No restart needed."` Tests only that it exists where used if the file's tests check texts; no node-model logic in code.
- Set up card (`SetupSection.swift`), case `.differences(ids)` with `isGpsOnly(ids)`: show `Label("The node matches the crew setup.", systemImage: "checkmark.circle")`, then a footnote `"Its GPS is off. " + hint + " Fix GPS on the Node card turns it on from the phone; the node restarts."`, then the Check node button. No "1 setting differs", no id list, no Apply button. `matchRow` treats this case like a match (`setupRowSaysMatch` true when `crewMatch == true`, `setupFoundDifferences` false).
- Fix GPS keeps working (user: "Hint first, keep Fix GPS"): Fix GPS still runs the check and, when it finds `gps_mode`, shows the existing Apply confirmation dialog with the restart wording. Today that dialog is attached to the Apply button, which the GPS-only case no longer renders: move the `confirmationDialog` to a view that is always present in the section (e.g. the `Section` itself) so both the Apply button and `presentFixGpsApply` open it, with the same title, button and message as today. A manual Check node with the GPS-only result must NOT open the dialog.
- Node card (`NodeSection.swift` `gpsRows`): while the GPS is off, show the hint as a footnote above the Fix GPS button (one line, secondary style); the button and its gate are unchanged.
- The Map line ("Node GPS is off. Tap to fix.") and the Status tab stay as they are.

Tests: `isGpsOnly` (only gps; gps plus another id; empty; another id only); existing `FixGpsRequestTests` still pass unchanged. SwiftUI views have no unit tests here; say in the report what you checked by reading.

## Done when
- `swift test --scratch-path .build-impl-1 -Xswiftc -warnings-as-errors` passes with zero warnings (last full run, trimmed output in the report).
- The App builds: `xcodebuild -project MeshKitDemo.xcodeproj -scheme MeshKitDemo -destination 'generic/platform=iOS Simulator' -derivedDataPath .build-xcode CODE_SIGNING_ALLOWED=NO build 2>&1 | grep -E "error:|warning:|BUILD" | tail -20` (run `xcodegen generate` first only if the project file is missing).
- Report: what changed per file, the tests added and adjusted, how the N48 wait avoids ending on cancellation, and open questions.
