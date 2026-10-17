# P2B I-5: port the demo app onto MeshClient

Model: Opus, high. Build folder `.build-impl-1`. Rules: `docs/archive/briefs/fable40-p2b-common.md` (read first). Design: `docs/archive/briefs/fable40-p2b-design.md` sections 2 (MeshClient, events, lifecycle, 2.4 what stays in the host), 3 (demo bridge), 4, 6 and 10 "Round 3". Round 1 and 2 are committed: `MeshClient`, `MeshClientEvent`, `MeshClientSnapshot`, `MeshPairingFailure`, `PairingState`, `PairingStateStore`, `BLENodeDiscovery`, `SimulatedWorld` (MeshKit) all exist; read their code (`Sources/MeshKit/AppSupport/MeshClient*.swift`, `PairingState.swift`, `BLENodeDiscovery.swift`, `Sources/MeshKit/Simulation/SimulatedWorld.swift`) for signatures.

## Goal
`MeshRuntime` (the demo's model glue) stops owning the pairing/session/engine/executor plumbing and drives a `MeshClient` instead. User-visible behaviour is unchanged. This is a port, not a redesign: wording, banners, PINs, setup, governor, field test, location wiring and logging stay where they are.

## Files you may create or edit
<!-- check-secrets: allow (file paths, not a key) -->
- Edit: `App/Model/*.swift` (AppModel, AppModelTypes, AppServices, LaunchOptions, MeshRuntime, MeshRuntime+Actions, MeshRuntime+Events), `App/Debug/*.swift`, `App/MeshKitDemoApp.swift`, `App/Platform/AppStorage.swift`, `App/Views/*` only where a type or call you changed forces it (report each), `Sources/MeshKit/AppSupport/AppState.swift` (remove the forwarding properties and, if nothing else uses it, the old field-by-field init; nothing else), `Tests/MeshKitTests/AppSupport/AppStateTests.swift` (follow that removal only).
- Create: `App/Model/DemoPairingStore.swift`.
- Delete: `App/Model/NodeDiscovery.swift` (the demo's `NodeDiscovery`, `DiscoveredNode`, `ProbingTransport`, `BLENodeDiscovery`). Delete it with `rm` on that one path (not `git rm`; the orchestrator does the git work).
- `App/Debug/SimulatedWorld.swift` becomes a factory (see below). Do not edit anything under `Sources/MeshKit/Location/`, `Session/`, `Delivery/DeliveryEngine.swift`, `Sources/meshctl/`, the Xcode project, `docs/`, `plan.md`, `decisions.md`.
- Location wiring (`LocationSourceSelector`, `CoreLocationProvider`, phone-location tasks) stays behaviourally unchanged: the runtime builds the selector from `await client.currentSession()` on `.link(.connecting)` exactly where it does today.

## What to do
1. `DemoPairingStore` (`PairingStateStore`): `load()` returns `appState.pairing` as loaded by the runtime's existing state load; `save(_:)` sets `appState.pairing` and calls the runtime's existing `persistState()` so one writer owns `app-state.json` (design section 3 "Demo bridge"). Keep the demo's `stateWritable` semantics: a `newerVersion` load error must still disable saving and surface as today.
2. `MeshRuntime` builds one `MeshClient(discovery:storage:clock:config:)` per launch: discovery is `BLENodeDiscovery.shared(restoreIdentifier: "com.natanzaman.meshkitdemo.central")` normally, or the simulated world's `NodeDiscovery` for `-SimulatedNode`; storage = `DemoPairingStore`, the existing `FileNodeMarkStore`, `deliveryURL` from `AppStorage`. Single use: stop it and build a new one only where today's code recreates the runtime context.
3. Replace the `RuntimeContext` session/engine/executor plumbing with calls to the client and a single event pump over `client.events()` that updates the same `AppModel` published state the views already read. Map `MeshClientEvent` onto the existing handlers: `.snapshot`, `.link` (`publishLink` rule now lives in `MeshClientLink.derive`; keep the host wording/Explanation/LinkRowPolicy), `.pairingFailed` (use `MeshPairingFailure.code` as the log code and its flags instead of matching log text), `.pairingChanged`, `.crewKeyLost`, `.storageFailed`, `.session`, `.sender`, `.delivery`, `.nodeConfig`, `.connectGuard`. The node table comes from `client.nodes()`/the snapshot; `nodesChanged(refetch:)` goes away (design R5).
4. Keep in the host: AirtimeGovernor (calls `client.setRetryLimits`), `setSendsReads`, `RosterAnnouncePolicy` timers (call `client.announce`), PINs and `AppSecrets`, the unfinished-texts confirmation before a crew switch, FailureExplainer, field test, diagnostics logging, the location selector, the demo's conversation state, `ping` (use `currentSession()`), setup/check/apply/SOS (use `currentExecutor()`; never start or stop the executor or guard yourself).
5. Delete: `startContext`, `attachCrew`, `startEngine`, `detachCrew`, `stopContext`, `spawn`, `resumePairing`, `failPairing`, `pairingFailureCode`, `refreshNodes`, `loadStoredQueue`, the delivery-file removal in `adopt`/`leaveCrew`/`loadInvite` (the client does it on `setCrew`/`start`), and everything that only existed for them. `outbound()` while unpaired comes from `client.outbound()`.
6. `AppState`: remove the five forwarding properties and fix call sites to `appState.pairing.*`. Keep every demo field and its logic.
7. `App/Debug/SimulatedWorld.swift`: replace the class with a factory (for example `enum DemoWorld { static func make(scenario:clock:) -> MeshKit.SimulatedWorld }`) that keeps the three nodes, friends Ari/Bo/Cy and the `factory`/`configured`/`othercrew` mapping exactly. Fix `App/Debug/*` and `AppModel+Simulation.swift` call sites. `#if DEBUG` as today.
8. `xcodegen generate` after adding/removing files; the generated project stays gitignored. `App/Info.plist` is committed: only change it if xcodegen regenerates it (report).

## Tests
Logic that can be tested lives in MeshKit and is already tested in rounds 1 and 2. For the port: keep every existing test green (`AppStateTests` etc.); add a small test only where you move logic that has none. The app target has no unit tests: the proof is the iOS build and the simulated run.

## Done
- `swift test --scratch-path .build-impl-1 -Xswiftc -warnings-as-errors` green (whole package, zero warnings).
- Demo app builds for the iOS Simulator with zero warnings in `App/`: `xcodegen generate`, then `xcodebuild -project MeshKitDemo.xcodeproj -scheme MeshKitDemo -destination 'generic/platform=iOS Simulator' -derivedDataPath .build-xcode CODE_SIGNING_ALLOWED=NO build`. Run it only if `.build-xcode` is not in use by the orchestrator; otherwise report that the iOS build is left to the gate. Do not run `tools/check.sh`.
- `grep -rn "ProbingTransport\|refetch:" App Sources` is empty.
- No edit outside the list above (`git status`).
- Simulated run (optional for you, the orchestrator does it if you cannot): `-SimulatedNode -SimScenario configured -SimAutoScript 1` on a booted simulator, no SOS confirm, never screenshot or print an invite, PIN or key. Say in the report whether you ran it.

## Report
As in the common file, plus: the list of `MeshRuntime` members you deleted, any behaviour you could not preserve (with the reason), every `App/Views` edit, and each place the old `RuntimeContext` carried state the client does not (so the orchestrator can check it).
