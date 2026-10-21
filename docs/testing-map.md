# Testing map

Where tests and their helpers live (`Tests/MeshKitTests/`), so an agent can pick a `--filter` and reuse a helper instead of searching. Filters take the XCTest class name, which is the file name here.

| Area | Tests | Helpers |
|---|---|---|
| Crew crypto, envelope, QR, replay, size limits | `Crew/` (`VectorTests` replays `spec/vectors/`; `EventBodyTests` is the spec 5 event table and the roster node rule) | none needed; pure functions |
| Session (handshake, send, receive, echo, restart hold; TX slot gate, slot reserve and stale-zero probe in `SessionQueueProbeTests`; a refusal after a `Routing` failure (N69) in `SessionRoutingThenQueueStatusTests`) | `Session/` | `SessionRig`, `SessionCollector` in `Session/SessionTestSupport.swift` |
| Delivery (retry, expiry, persistence, ordering; events in `DeliveryEventTests`, roster announce in `RosterAnnounceTests`; receipts: refused envelopes in `DeliveryReceiptRefusalTests`, the 20 s limit in `DeliveryReReceiptLimitTests`, bench knobs in `DeliveryReceiptKnobTests`, late receipts in `DeliveryLateReceiptTests`, spec 11 checklist gaps in `DeliveryReceiptChecklistTests` (map: `docs/briefs/phase4c-S-map.md`), refusals through a real `Session` in `DeliverySessionRefusalTests`) | `Delivery/` | `DeliveryHarness`, `DeliveryFakeSender`, `DeliveryFlakyStore` in `Delivery/DeliveryTestSupport.swift` |
| NodeConfig (plan, executor, SOS, discard, restart, send gate) | `NodeConfig/` (`NodeConfigVectorTests`, `SendGateTests`) | `MockFirmware` (incl. `MockAdminFaults`) and `MockNode` in `Fixtures/`, extensions in `NodeConfig/NodeConfigTestSupport.swift` |
| Location | `Location/` | `LocationFakeSource`, `LocationFakeProvider` in `Location/LocationTestSupport.swift` |
| BLE transport (Bluetooth-off wait in `BLETransportPowerWaitTests`) | `BLE/` | `FakeBLEPeripheral`, `FakeBLECentral` in `BLE/FakeBLE.swift`; `BLERig`, `FakeMeshtasticNode` in `BLE/BLETestSupport.swift` |
| Serial transport, framing, capture redaction | `Transport/` | `MockTransport`, `RecordingTransport` (in `Sources/MeshKit/Transport/`) |
| `meshctl` (bench harness flags, `--log-packets`, receipt knob flags in `CLIBenchHarnessTests` and `CLISendBurstTests`) | `CLI/` | `CLIPty` and `CLINodeDriver` in `CLI/CLINodeDriver.swift` (a pty plays the node; never a real port) |
| Several layers together, soak | `Integration/` | `IntegrationMesh`; the 200-seed sweep is `IntegrationSoakSweepTests` |
| Demo-app helpers (airtime, app state and secrets, timeline, explanations, status, roster announce timing in `RosterAnnouncePolicyTests`, app receipt knobs in `ReceiptKnobsTests`, raised airtime level in `AirtimeRaisedLevelTests`) | `AppSupport/`, `Delivery/DeliveryAirtimeLimitTests` | none needed; pure or in-memory stores |
| Phone logs (P3-14: redaction, mapper, recorder, snapshots, retention, leak test; benchmark only with `MESHKIT_BENCH=1`) | `Diagnostics/` | `InMemoryDiagnosticStore` (in `Sources/`), helpers in `Diagnostics/DiagnosticTestSupport.swift` |
| Simulated node (the app's no-hardware mode); scripted world (`SimulatedWorldTests`) | `Simulation/` | `SimRig` in `Simulation/SimulatedNodeTestSupport.swift` |
| `MeshClient` (pairing, crew switch, lifecycle; `MeshClientRigTests` pin the hand-wired primitives) | `MeshClient/` | `MeshClientRig` (`RigDiscovery`, `primitives()`, `client()`) in `MeshClient/MeshClientRig.swift` |
| Pairing state (`PairingStateTests`, fixture in `PairingStateFixtures.swift`), discovery (`BLENodeDiscoveryTests`), restored transport (`BLE/BLETransportRestoreTests`) | `AppSupport/`, `BLE/` | `FakeBLECentral` (settable `restoredPeripheralIDs`), `InMemoryPairingStateStore` |
| Executor marks and status, position request, peripheral cache | `NodeConfig/NodeConfigMarkStoreTests`, `NodeConfigStatusTests`, `Session/SessionPositionRequestTests`, `BLE/PeripheralCacheTests` | `InMemoryNodeMarkStore`, `FakeBLE` types |
| Draft 10 (personal keys, friends, attribution): keys and invites `Crew/` (`FriendInvite`, `Keyring`, `ChannelLayer`, `NodeRegistry`, `KeySelection`, `KeyedReplayWindow`, `Audience`); receive path `Session/SessionReceiveAttributionTests`; send gate `NodeConfig/SendGateTests`; engine `Delivery/DeliveryDraft10*` (inbound, receipts, send, friend events, load purge) and `DeliverySnapshotMigrationTests`; client `MeshClient/MeshClientKeysTests`, `MeshClientDraft10Tests`; whole stack `Draft10/Draft10LoopbackTests` (property table at the end of `docs/briefs/design-d2-b.md`) | `Crew/`, `Session/`, `NodeConfig/`, `Delivery/`, `MeshClient/`, `Draft10/` | `Draft10Harness` in `Delivery/DeliveryTestSupport.swift` (engine with keyring and registry); `MeshClientRig.readyKeyedClient`; the loopback re-seals a carried packet under the node number the receiver knows the sender by (simulated nodes share one) |
| Real captures | `Tests/Fixtures/real/`, replayed by `NodeConfig/NodeConfigRealCaptureTests` | redacted; see `Tests/Fixtures/real/README.md` |

Time in tests: use `ManualClock` (`Support/ManualClock.swift`) and no sleeps. Wait for a condition (`eventually`, a state, `clock.waitForSleeper(at:)`) before you move the clock; a fixed sleep or yield count (`settle()`) flakes under load. Many older tests still use `settle()`: see **T1** in `decisions.md`.

Python side: `tools/ref_python/check_vectors.py` (all vector families) and `tools/ref_python/tests/` (unit tests, one file per area). Vectors are generated by `tools/vectors/generate.py` into `spec/vectors/`.

Commands (repo root):
- One class: `swift test --scratch-path <folder> --filter SendGateTests`
- Quick loop: `tools/check.sh --quick [TestFilter…]` (not the commit gate)
- Commit gate: `tools/check.sh`
