# Agent brief: P3-18 Parts 1 and 2, app side (GPS line on Crew, Status, Map; Fix GPS)

Written 2026-10-12 by the orchestrator for one `meshkit-implementer` (build folder `.build-impl-2`, checkpoint `.build-impl-2/checkpoint.md`). Batch brief: `docs/briefs/phase3-gps-node-status.md` (Parts 1 and 2 only). The MeshKit side is done and accepted (Step 2, `docs/briefs/phase3-gps-step2-meshkit.md`); use its public API, do not change it. Secrets rules: `docs/hardware.md`. No spec change; do not read `spec/`.

## MeshKit API you use (read `Sources/MeshKit/AppSupport/NodeGpsState.swift` once)
- `NodeGpsState.make(rawGpsMode:ownPosition:nowMs:)`, `.crewCardLine`, `.mapLine`, `.statusValue`, `.isWarning`, `NodeGpsState.sharingNote()`.
- `FixGpsGate.evaluate(state:linkReady:crewPresent:pinSaved:nodeMarked:busy:) -> (visible, enabled, caption)`.
- `Session.nodeGpsModeRaw() -> Int?` (nil unless ready and the dump had a position section).
- Simulator: `SimulatedNode.setGpsMode(_:)`, `setOwnPosition(lat:lng:altitudeM:satsInView:)`, `clearOwnPosition()`, `gpsMode`. The session ignores a 0/0 broadcast and sees a new gps mode only at the next handshake, so set the GPS scenario BEFORE the session connects.

## Code map (verified 2026-10-12)
- `App/Model/MeshRuntime+Events.swift` `refreshStatus()` (~336): runs on every session event and every 2 s while a screen uses `.refreshesAges(model)`. It finds `me` (own `MeshNode`; `me.position` is the own `NodePosition`) and has `ctx.session`. Compute the GPS state here and publish it to the model.
- `App/Model/MeshRuntime+Actions.swift`: `checkNode()` (~171) sets `model.setup` to `.differences(ids)`, `.done`, `.needsRestart`, `.failed`; `applyNode(confirmed:)` (~209) applies only when `model.setup == .differences(ids)` and `ids` equals what is shown.
- `App/Views/Crew/SetupSection.swift`: the Apply confirmation dialog is `@State confirmApply` on the Apply button in the `.differences` branch (title "Apply N setting(s) to the node?", button "Apply and restart the node", message "The node saves the change and restarts ..."). `SetupCheckGate` greys Check node.
- `App/Views/Crew/NodeSection.swift` `PairedNode`: the node card (name, link summary, reconnecting, cards, Unpair).
- `App/Views/Crew/CrewTab.swift`: `ScrollViewReader`; `consumeRequests` scrolls to `"setup"` / `"crew"` ids and clears `setupRequested` / `joinRequested`. `App/Views/RootView.swift`: switches to the Crew tab on those flags.
- `App/Views/StatusTab.swift` `rows(_:)`: has `row("GPS fix", status.gpsFix)`.
- `App/Views/MapTab.swift` `sourceSection`: the "My position: from the node ..." / `MapPositionText.noFix` line, the preference picker, "Source in use".
- `App/Model/AppModel.swift` (state + intents, the header comment lists them: keep it current), `App/Model/AppModelTypes.swift` (`SimScenarioName`), `App/Model/LaunchOptions.swift` (Debug-only flags), `App/Debug/SimulationDriver.swift` (`paired(nodeID:)` runs in `startContext` BEFORE the session starts; `play` and `startTelemetry` call `setOwnPosition` for the auto script).

## What to build
1. **Model state.** `AppModel.gps: NodeGpsState = .unknown`, set in `refreshStatus()` from `nodeGpsModeRaw()` and `me?.position` (`.unknown` when there is no context). No PIN needed for any of it.
2. **Crew card (NodeSection `PairedNode`).** Under the link row, when `gps.crewCardLine` is non-nil: one line with a symbol (`isWarning` gets the warning colour the file already uses for warnings, or `.orange`; others secondary). When the state is `.onFix` or `.onNoFix`, the sharing note once, below it, footnote and secondary. Then, when `FixGpsGate` says visible: a **Fix GPS** button (bordered), disabled when not enabled, with the caption as one footnote line under it, the same way `CrewTab` shows the Restart caption. Inputs: `linkReady: model.link == .ready`, `crewPresent: model.crew != nil && model.crew?.keyLost != true`, `pinSaved: model.pinSaved`, `nodeMarked: model.pairedNodeMarked`, `busy: model.setupBusy`. Give the node section an id (e.g. `"node"`) in `CrewTab` for scrolling.
3. **Fix GPS flow (no new write).** The button calls a new intent, e.g. `AppModel.fixGps()`: it sets a memory-only flag `fixGpsRequested = true`, asks the Crew tab to scroll to the setup section (`setupRequested = true`), and runs the EXISTING `checkNode()`. `SetupSection` (wiring only) watches `model.setup`: when `fixGpsRequested` is true and the state becomes `.differences(ids)` with `ids` non-empty, it clears the flag and sets `confirmApply = true`, so the SAME dialog appears with the same title, button and restart wording. Any other outcome (`.done`, `.failed`, `.needsRestart`) clears the flag and shows as today. Cancel in the dialog leaves the differences on screen as today. Apply goes through the existing `applyNode(confirming:)` only. The flag is also cleared by `resetSetup()` and on unpair. Make sure the dialog actually presents when the setup section was off screen (a `List` builds rows lazily): scroll first, then present; if SwiftUI needs a short delay, use one and say so.
4. **Status tab.** Replace the `"GPS fix"` row with `row("GPS", model.gps.statusValue)`. Do not edit `StatusSummary`.
5. **Map tab.** In `sourceSection`, directly under the "My position" line, when `gps.mapLine` is non-nil: ONE tappable row (a `Button` styled as a plain footnote `Label`, warning colour when `isWarning`; a chevron is fine). No new card style, no close button. A tap sets a new model flag `nodeCardRequested = true`.
6. **Opening the node card.** `RootView` switches to the Crew tab on `nodeCardRequested` (as for `setupRequested`); `CrewTab.consumeRequests` scrolls to `"node"` and clears the flag. Add the flag to the `AppModel` header comment.
7. **Simulator `-SimGps off|nofix|fix`** (Debug only). `LaunchOptions.simGps: SimGpsName?` (enum in `AppModelTypes.swift`, parsed like `-SimScenario`). `SimulationDriver` reads `LaunchOptions.current.simGps` (do NOT edit `AppServices.swift`) and in `paired(nodeID:)`, before the session connects:
   - `off`: `setGpsMode(.disabled)`, `clearOwnPosition()`.
   - `nofix`: `setGpsMode(.enabled)`, `clearOwnPosition()`.
   - `fix`: `setGpsMode(.enabled)`, `setOwnPosition(lat: 37.7749, lng: -122.4194, satsInView: 7)`, and keep it fresh every 15 s (reuse the telemetry loop or a small task of its own, stopped by `stopAll()`).
   - With `off` or `nofix` the auto script and the telemetry loop must not set the own position. With no `-SimGps`, behaviour is unchanged.
   - After Fix GPS in the `off` run (Apply writes ENABLED, the node reboots), the next handshake shows `onNoFix`: that is correct; do not fake a fix.

## Files you may edit (nothing else; no new files expected)
`App/Views/Crew/NodeSection.swift`, `App/Views/Crew/SetupSection.swift` (wiring only), `App/Views/Crew/CrewTab.swift` (the `"node"` id and the scroll), `App/Views/RootView.swift` (the tab switch), `App/Views/StatusTab.swift`, `App/Views/MapTab.swift`, `App/Model/AppModel.swift`, `App/Model/AppModelTypes.swift`, `App/Model/MeshRuntime+Events.swift`, `App/Model/MeshRuntime+Actions.swift`, `App/Model/LaunchOptions.swift`, `App/Debug/SimulationDriver.swift`.
Not: anything in `Sources/`, `Tests/`, `spec/`, `proto/`, `tools/`, `Package.swift`, `project.yml`, `plan.md`, `decisions.md`, `docs/`; and not the P3-16 card files (`App/Views/Common.swift`, `App/Views/BannerView.swift`, `Sources/MeshKit/AppSupport/SetupFlow.swift`). If you must add a file, run `xcodegen generate` and say so.

## Rules
- No new write path: no new `AdminMessage`, executor call or `session.send`. Fix GPS uses only `checkNode()` and the existing dialog -> `applyNode(confirming:)`.
- Do not launch the Simulator or install the app; the orchestrator does the screen checks. Never print or log a PIN, key, invite or message text.

## Done criteria and commands
- `xcodegen generate` (only if files were added), then a zero-warning build: `xcodebuild -project MeshKitDemo.xcodeproj -scheme MeshKitDemo -destination 'generic/platform=iOS Simulator' -derivedDataPath .build-impl-2 CODE_SIGNING_ALLOWED=NO build 2>&1 | grep -E 'warning:|error:|BUILD'` must show `BUILD SUCCEEDED` and no warning or error lines from `App/`.
- Report: files changed with one line each, the new model properties and intents, how the dialog is presented after the check (and any delay used), the `-SimGps` launch line to use, and open questions. Do not commit or stage.
