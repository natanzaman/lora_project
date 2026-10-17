# P2B I-1: MeshClientRig and MeshClient

Model: Opus, high. Build folder `.build-impl-1`. Rules: `docs/archive/briefs/fable40-p2b-common.md` (read first). Design: `docs/archive/briefs/fable40-p2b-design.md` sections 2 (all), 3 (only the `PairingState`/`PairingStateStore` types, already declared), 4 (the `NodeDiscovery` protocol, already declared), 7 (rig), 8 (MeshClient tests 1 to 15), 9 (dependencies on 2A, all hold).

## Goal
Build `MeshClient`, the phone-host facade, test first, on top of a rig that first pins today's hand wiring of Session + engine + executor.

## Already in place (step 0, do not edit)
`Sources/MeshKit/AppSupport/NodeDiscovery.swift` (`DiscoveredNode`, `NodeDiscovery`) and `Sources/MeshKit/AppSupport/PairingStateStore.swift` (`PairingState`, `PairingStateStore`, `InMemoryPairingStateStore`). `PairingState` gets `Codable` and the file store from I-2 in parallel in `PairingState.swift`; you only use `PairingStateStore` and the in-memory store. Another implementer (I-2) edits `AppState.swift`, `PairingState.swift`; I-3 edits `BLENodeDiscovery.swift`, `BLETransport.swift`; neither touches your files.

## Files you may create or edit (nothing else)
- New `Sources/MeshKit/AppSupport/MeshClient.swift`, `Sources/MeshKit/AppSupport/MeshClientTypes.swift`.
- New `Tests/MeshKitTests/MeshClient/MeshClientRig.swift`, `MeshClientRigTests.swift`, `MeshClientPairingTests.swift`, `MeshClientCrewTests.swift`, `MeshClientLifecycleTests.swift`. <!-- check-secrets: allow (file paths, not a key) -->

## What to build
Design section 2 as written: `public actor MeshClient` (API in 2.1, `MeshClientStorage`, `MeshClientConfig`, `MeshClientError`), `MeshClientEvent`/`MeshClientLink`/`MeshClientSnapshot`/`MeshPairingFailure` (2.2), lifecycle rules (2.3), the private fanout (Session's is private and must not be edited), generation-tagged pumps so an old pairing's events never leak, `MeshClientLink.derive(state:linkDownSinceMs:lastAttempt:)` as a pure static function (rule: today's `publishLink` in `App/Model/MeshRuntime+Events.swift` around lines 104-113; read it and the code it sits in), the node table kept from `.nodeUpdated`/`.nodesReloaded` events (R5, no `nodes()` call per position). Today's behaviour you are moving lives in `App/Model/MeshRuntime.swift` (`loadInvite`, `startContext`, `attachCrew`, `startEngine`, `detachCrew`, `stopContext`, `resumePairing`, `failPairing`, `reconnect`, line ranges in design 2.3) and `App/Model/MeshRuntime+Events.swift`; read those once and copy their ordering. Do NOT edit them (I-5 ports the demo later).

`public init(discovery:storage:clock:config:)` plus an `internal init` that also takes `makeSession: (MeshTransport) -> Session` for tests (scripted ids and random, heartbeat 0, as `SimRig` does in `Tests/MeshKitTests`; find it with grep). Rework signatures to the merged code (`engine.outbound()` returns non-event records only; `outboundEvents()` is separate; the client's `outbound()` should return what a host needs: records of text messages; decide to also expose events only if trivial and report it).

## Rig (design 7)
`MeshClientRig` with `primitives()` (hand wiring exactly as `docs/festy-integration.md` "Subscribe, then start") and `client()`, a `RigDiscovery: NodeDiscovery` that records `transport(for:)`, `release`, `crewChanged` calls and scripts `restoredTransport` (return one, nil, or suspend until released), `ManualClock`, `SimulatedNode`s with friends, `SimulatedLink`, temp dir with `FileDeliveryStore` URLs per key id and a `FileNodeMarkStore`, `InMemoryPairingStateStore`, `SimRig.crewKey`. Reuse `SessionCollector` and `eventually`.
Order: rig + rig tests (design 7, "Rig tests first": green on day one, they use primitives only), then the client tests 1 to 15 of design section 8 (each seen failing before the client code exists, i.e. write them against a stub or let the first run fail to compile and then add the types), then the client.

## Done
Tests 1 to 15 and the rig tests pass; whole package green with `-warnings-as-errors`; no edit outside the list. Report as in the common file; list in item 3 anything in the design you could not follow with the merged 2A code.
