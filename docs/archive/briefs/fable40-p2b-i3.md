# P2B I-3: BLENodeDiscovery into MeshKit and `restored(central:) async`

Model: Opus, high. Build folder `.build-impl-3`. Rules: `docs/archive/briefs/fable40-p2b-common.md` (read first). Design: `docs/archive/briefs/fable40-p2b-design.md` sections 4, 5, 8 "BLE" tests, section 10 I-3.

## Goal
Move the BLE discovery class into MeshKit with one central per process, and make `BLETransport.restored(central:)` async and testable.

## Already in place (step 0, do not edit)
`Sources/MeshKit/AppSupport/NodeDiscovery.swift`: public `DiscoveredNode` and `NodeDiscovery` (same shape as the demo's `App/Model/NodeDiscovery.swift`, which still exists and shadows MeshKit's inside the App module until I-5).

## Files you may create or edit (nothing else)
- New `Sources/MeshKit/AppSupport/BLENodeDiscovery.swift`.
- `Sources/MeshKit/Transport/BLE/BLETransport.swift`: the restore extension only (around lines 671-688; do not touch the rest).
- `Tests/MeshKitTests/BLE/FakeBLE.swift`: a settable `restoredPeripheralIDs` (and anything strictly needed to drive `stateUpdates()` from `.unknown` to a settled state in the fake; report if more is needed) only.
- New `Tests/MeshKitTests/BLE/BLETransportRestoreTests.swift`, `Tests/MeshKitTests/AppSupport/BLENodeDiscoveryTests.swift`.
- `App/Model/NodeDiscovery.swift`: the restore wait in the demo's `BLENodeDiscovery.restoredTransport(matching:)` becomes `await BLETransport.restored(central:)` (the task group goes away); nothing else in that file.

## Behaviour
- `BLETransport.restored(central:config:clock:waitMs: Int64 = 5_000) async -> BLETransport?`: waits for the first `stateUpdates()` element other than `.unknown` or `waitMs` on `clock` (whichever first; cancellation returns promptly), then returns a transport for `restoredPeripheralIDs.first` or nil, as the demo's task group does today. The sync form is removed; `#if os(iOS)` around it is removed (the protocol property exists on every platform and is empty on macOS), so it builds and is tested on macOS. Check how `restoredPeripheralIDs` is declared on `BLECentral` and the real `CoreBluetoothCentral`; if it is iOS-only on the protocol, report it instead of widening other files.
- `public final class BLENodeDiscovery: NodeDiscovery` with `public init(central: any BLECentral)` and `public static func shared(restoreIdentifier: String) -> BLENodeDiscovery`: a process-wide, lock-protected cache keyed by identifier that builds `CoreBluetoothCentral(restoreIdentifier:)` once; an internal `shared(restoreIdentifier:make:)` lets tests use `FakeBLECentral`, so no test touches CoreBluetooth. Transports are plain `BLETransport` (first pairing `BLETransportConfig()`, reconnect `connectTimeoutMs: nil`); no `ProbingTransport` (it is deleted with the demo's file later); `restoredTransport(matching:)` is `await BLETransport.restored(central:)` plus the id match. Keep `bluetoothStates`, `waitUntilReady` (30 s), `scan`, `release` as the demo's class has them today (read `App/Model/NodeDiscovery.swift` once). The class must also build for macOS (`swift build`); `CoreBluetoothCentral` may be Apple-only: check for an existing `#if canImport(CoreBluetooth)` pattern and follow it.

## Tests first (design section 8, "BLE")
`restored` returns the restored id's transport once the fake leaves `.unknown`; returns nil after `waitMs` on `ManualClock` with no id; cancellation returns at once. Discovery: scan maps advertisements; first pairing bounded, reconnect unbounded (by behaviour on the fake or an internal accessor); bad id gives nil; `restoredTransport(matching:)` nil for another id; `shared(restoreIdentifier:make:)` builds one central per identifier.

## Done
BLE tests pass; all existing BLE tests green; no CoreBluetooth in any test; whole package green with `-warnings-as-errors`. The demo app source compiles is checked by the orchestrator's iOS build (you cannot build it); keep your App edit minimal and note it in the report.
