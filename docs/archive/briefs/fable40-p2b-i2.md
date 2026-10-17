# P2B I-2: lean pairing state

Model: Opus, high (data-loss class: the on-disk `app-state.json` must not change). Build folder `.build-impl-2`. Rules: `docs/archive/briefs/fable40-p2b-common.md` (read first). Design: `docs/archive/briefs/fable40-p2b-design.md` section 3 (all), section 8 "Pairing state" tests, section 10 I-2, section 11 risks.

## Goal
`PairingState` becomes `Codable` with a file store; the demo's `AppState` embeds it and keeps its exact JSON.

## Already in place (step 0, do not edit)
`Sources/MeshKit/AppSupport/PairingStateStore.swift` declares `PairingState` (five optional fields, `currentVersion = 1`, no `Codable`), the `PairingStateStore` protocol and `InMemoryPairingStateStore`.

## Files you may create or edit (nothing else)
- New `Sources/MeshKit/AppSupport/PairingState.swift`: `Codable` conformance for `PairingState` (an extension), `FilePairingStateStore(url:clock:)`.
- `Sources/MeshKit/AppSupport/AppState.swift`: replace the five pairing fields (`crewName`, `crewKeyId`, `pairedPeripheralId`, `pairedNodeName`, `pairedNodeNum`) with `public var pairing: PairingState`; keep get/set forwarding properties for the five old names so `App/` and festy-style callers compile until the demo port (I-5 removes them); the memberwise init takes `pairing:` (keep the five old init parameters too if that keeps existing call sites compiling; decide the least invasive way and report it); `leavingCrew` and `leavingCrew`-style helpers keep behaving.
- New `Tests/MeshKitTests/AppSupport/PairingStateTests.swift`, `PairingStateFixtures.swift`; `Tests/MeshKitTests/AppSupport/AppStateTests.swift` (init call sites only, if the init changed).
Another implementer (I-1) uses `PairingStateStore`/`InMemoryPairingStateStore` from step 0; do not change those declarations.

## Behaviour (design section 3)
- `PairingState`: encodes `version` plus its five keys (omit nil keys, like `AppState` does with `encodeIfPresent`), `.sortedKeys` in the store; decodes any v1 file and ignores the other keys; a version outside `1...currentVersion` throws.
- `FilePairingStateStore`: `FileAppStateStore`'s policy word for word (`AppState.swift`, the `FileAppStateStore` actor): newer version throws `AppStateError.newerVersion` on load and save and the file is never moved or overwritten; undecodable is quarantined via `AtomicJSONFile.quarantine()` and loads nil; unreadable throws; `{"version":1}` loads as an empty `PairingState`. Re-check the version on every save.
- `AppState` encodes flat with the SAME keys and the same bytes as today; decodes the same file to the same values. Its demo fields (`incoming`, `memberLastHeard`, `sendReadReceipts`, `fieldTestMode`, `locationPreference`, `displayName`, `simulated`) and their logic and tests do not change.

## Tests first (design section 8, "Pairing state")
The fixture is today's full `app-state.json` as produced by TODAY's `AppState` encoder (capture it from the unmodified code before you change `AppState`: write the test that builds a full `AppState`, encodes it with `.sortedKeys`, and pin the bytes as a Swift string literal in `PairingStateFixtures.swift`; fake values only, no key, no PIN, no 6-digit number near the word PIN). Test target has no resources: string literal only. Cases: (a) `FilePairingStateStore` loads the five fields from the fixture; (b) the new `AppState` decodes the fixture to the same values and re-encodes it byte-identical (write and run this before touching `AppState`: it must be green against the old code, and stay green); (c) a lean save writes `version` plus the five keys only, and `AppState` decodes that file with demo defaults; (d) newer version: load and save throw and the file bytes are unchanged; undecodable: quarantined, nil; unreadable: throws; `{"version":1}` loads empty. Every existing AppState and AtomicJSONFile test stays unchanged and green.

## Done
(a) to (d) pass; existing tests green; whole package green with `-warnings-as-errors`; the fixture holds no secret (the gate's secret scan will check). Report as in the common file; item 3 states how you changed the `AppState` init.
