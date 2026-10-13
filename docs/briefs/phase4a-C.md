# Brief 4a-C: app wiring for the field tests (2026-10-13)

Agent: `meshkit-implementer`, Sonnet, effort high. Build folder: `.build-impl-1/` (checkpoint `.build-impl-1/checkpoint.md`) and `.build-xcode` for the app. Starts after 4a-A is done (it uses A's new MeshKit API). Plan: `docs/briefs/phase4a-field-instrumentation.md` part C; this brief replaces it where they differ. User decisions: `decisions.md` P4-1 (accuracy is a node-to-phone distance only, never coordinates).

No change to what is sent over the air, no spec change, no new permission. Never touch real Bluetooth or the real Keychain in a test.

## Context (read once)
- 4a-A's API (read the code, not the brief): `Sources/MeshKit/Diagnostics/DiagnosticFieldTracker.swift` (`kinds(for:nowMs:)`, `flush(nowMs:)`, `hasPendingQueue`, `phoneBattery(level:charging:nowMs:)`), `Sources/MeshKit/Location/PositionAccuracySampler.swift` (`sample(node:phone:nowMs:)`).
- `App/Model/MeshRuntime.swift` (stored state, tasks), `MeshRuntime+Events.swift` (`handle(_ event: SessionEvent, …)`: the `log.record(DiagnosticMapper.kinds(…))` line; `makeSelector`, `restartLocation`), `MeshRuntime+Actions.swift` (`leaveCrew`, `static func state(…)`), `App/Model/AppServices.swift` (real and simulated services; `phone:`), `App/Model/AppModel.swift` and `AppModelTypes.swift` (what views read), `App/Views/LogsViews.swift` (`LogsSection`) and `StatusTab.swift`.
- `App/Platform/CoreLocationProvider.swift` ("when in use" only), `App/Debug/SimulatedPhoneLocationProvider.swift` (fixed phone fix every 5 s, accuracy 8 m), `App/Debug/SimulatedWorld.swift`, `SimulationDriver.swift`.
- `Sources/MeshKit/AppSupport/AppState.swift` (custom `Codable`, `CodingKeys`, `currentVersion`) and its tests (`AppStateTests.swift` in the AppSupport test folder).

## Files you may create or edit
- `App/Model/MeshRuntime.swift`, `MeshRuntime+Events.swift`, `MeshRuntime+Actions.swift`, `AppModel.swift`, `AppModelTypes.swift`, `AppServices.swift`
- `App/Views/LogsViews.swift`, `App/Views/StatusTab.swift`
- `App/Debug/*.swift`, only for the simulated run (see 4)
- `App/Platform/CoreLocationProvider.swift`, only if a second instance cannot work as it is (say why)
- `Sources/MeshKit/AppSupport/AppState.swift`, `Tests/MeshKitTests/AppSupport/AppStateTests.swift`
- New pure helpers in `Sources/MeshKit/AppSupport/` with tests in `Tests/MeshKitTests/AppSupport/` if you want logic out of the app (the convention: testable logic lives in MeshKit)
Nothing else; never hand-edit the Xcode project (run `xcodegen generate` if you add a file under `App/`). If something else needs changing, stop and report it.

## 1. Diagnostics from the session
- One `DiagnosticFieldTracker` per runtime. In `handle(_ event: SessionEvent, …)`, next to the mapper line, record `tracker.kinds(for: event, nowMs: clock.nowMs())`.
- When `hasPendingQueue` is true after a call, schedule one flush about 1.1 s later (one pending task at most; cancel it on stop); the flush records `tracker.flush(nowMs:)`.
- `incomingText` hops come from A's mapper change; nothing to do here.

## 2. Phone battery
- Turn on `UIDevice` battery monitoring at runtime start (real and simulated); read level and state at start and on the battery level and state notifications; feed `tracker.phoneBattery(level: Int(level * 100), charging: state == .charging || state == .full, nowMs:)`. A level below 0 (unknown, the Simulator) is not fed.

## 3. Field-test mode
- `AppState.fieldTestMode: Bool`, default false, decoded with a default when the key is missing (no version bump; an older file loads with it off). Leaving a crew turns it off (`leaveCrew` / `state(…)`). Tests in `AppStateTests`: round trip, missing key decodes false, leave-crew builder clears it.
- Switch in the Status tab's Logs section: "Field-test mode", off by default, with one secondary line under it: "Runs the phone's GPS next to the node to measure its accuracy. Uses more phone battery; works only while the app is open."
- When on, a node is connected (session ready) and the scene is active: run a second phone location provider, separate from the one `LocationSourceSelector` owns (add it to `AppServices`: `CoreLocationProvider()` for real runs, `SimulatedPhoneLocationProvider()` for simulated runs), so the selector's start and stop never fight with it. Its fixes go only to a `PositionAccuracySampler`; nothing else reads them. The map, `myLocation` and the selector keep working exactly as now.
- The sampler gets my node's latest position (from `.position` events whose node is my node number, or the session's positions) and each phone fix; call `sample` on every phone fix and every new own-node position; record what it returns.
- Stop the field-test provider at once when the switch goes off, the link leaves ready, the scene leaves active, or the crew is left; start it again when all conditions hold. Never ask for a new permission kind; if location is denied, the switch still works but logs nothing and the secondary line says "Location is off for this app."
- No coordinate leaves the sampler: do not store the phone fixes or log them.

## 4. Simulated run
- The Simulator check runs `-SimulatedNode -SimReset -SimQuickJoin 1 -SimAutoScript 1` with field-test mode on and expects `position_accuracy` lines. If the simulated own node's position is older than 60 s most of the time (so the sampler never fires), make the simulated node send its own position more often in `App/Debug/` (Debug only) and say what you changed. If the simulated run cannot turn on field-test mode without a tap, add a launch argument `-SimFieldTest 1` (Debug only, `LaunchOptions` is in `App/Model/`: you may edit `App/Model/LaunchOptions.swift` for this).

## Done when
- `swift test --scratch-path .build-impl-1 -Xswiftc -warnings-as-errors` passes with zero warnings (last full run, trimmed output in the report).
- `xcodebuild -project MeshKitDemo.xcodeproj -scheme MeshKitDemo -destination 'generic/platform=iOS Simulator' -derivedDataPath .build-xcode CODE_SIGNING_ALLOWED=NO build 2>&1 | grep -E "error:|warning:|BUILD" | tail -20` shows BUILD SUCCEEDED and no warnings in `App/` or `Sources/`.
- Report: files changed, tests added, how each stop condition in 3 is wired (file and function), what you checked by reading (SwiftUI has no unit tests here), the launch argument if added, open questions. Do not run the app in a Simulator; the orchestrator does.
