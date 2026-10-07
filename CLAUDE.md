# MeshKit (lora_project)

Standalone Swift package plus a disposable demo app that talks to Meshtastic LoRa nodes over BLE: off-grid crew location and text messaging. Built to move into `festy_app` later (do **not** modify `festy_app` from here). **`plan.md` is the roadmap; update its Progress log after every session.**

## Layout
- `Sources/MeshProto/`: generated SwiftProtobuf code (Meshtastic protobufs plus `festy_mesh.proto`). Never hand-edit; run `tools/gen-proto.sh`. Generated files are committed.
- `Sources/MeshKit/`: UI-agnostic library (no SwiftUI). `Crew/` holds the crew key, QR payload, envelope crypto and replay window. `Transport/` (`MeshTransport` protocol, `StreamFramer`, `SerialTransport`, `MockTransport`, `RecordingTransport`; `BLE/`: `BLECentral`/`BLEPeripheral` seam, `CoreBluetoothCentral`, `BLETransport`), `Session/` (handshake, NodeDB, acks, reconnect), `Delivery/` (`DeliveryEngine`: queue, retry, receipts), `Location/` (node/phone sources and selector). Later: `NodeConfig.swift`.
- `Sources/meshctl/`: macOS CLI for desktop tests (`ports`, `ble-scan`, `nodes`, `send-text`, `watch`, `record`, `decode`, `channel-psk`, `channel-name`; node commands take `--port PATH` or `--ble auto|ID|NAME`). Its Info.plist (Bluetooth usage string) is linked into the binary from `Package.swift`. Pass the crew link with `--crew-file PATH|-`; `--crew` is development only and warns. Never point tests at a real `/dev/cu.*` port (use ptys) or real Bluetooth (use the fakes in `Tests/MeshKitTests/BLE/`); ask the user before any connection to a real device.
- `proto/meshtastic/`: git submodule pinned to Meshtastic protobufs `v2.7.26` (the stable firmware on the nodes; re-pinned from `v2.8.1` on 2026-10-07). `proto/festy_mesh.proto`: our schema.
- `spec/PROTOCOL.md` + `spec/vectors/*.json`: the over-the-air contract an Android client implements. **The spec is normative; fix the spec first, then the code.**
- `tools/ref_python/`: independent Python reference implementation and vector checker (venv in `.venv`, gitignored). `tools/vectors/generate.py` writes `spec/vectors/` from the spec.
- `App/` + `project.yml`: demo app (XcodeGen), added in Phase 3.

## Commands
- Full gate (run before every commit): `tools/check.sh` (zero-warning build incl. tests, `swift test` x3, iOS Simulator build, Python vectors + unit tests, secret scan, festy_app untouched; `CHECK_TEST_RUNS=N` for more runs)
- Build and test: `swift build`, `swift test`
- Regenerate MeshProto: `tools/gen-proto.sh` (needs `brew install protobuf swift-protobuf`)
- Python checker: `tools/ref_python/.venv/bin/python tools/ref_python/check_vectors.py` (run from the repo root); Python unit tests: `cd tools/ref_python && .venv/bin/python -m unittest discover -s tests -t .`
- Regenerate vectors (deterministic; independent of both implementations): `tools/ref_python/.venv/bin/python tools/vectors/generate.py`. Swift reads them from `spec/vectors/` (override with `MESHKIT_VECTOR_DIR`).
- Regenerate the demo Xcode project (Phase 3 on): `xcodegen generate`

## Conventions (mirrors festy_app)
- Short `///` comments that say *why*. Match the surrounding density and idiom.
- Public types are `Sendable`, and `Codable`/`Equatable` where sensible, with a memberwise `public init` and defaults.
- Timestamps are `Int64` ms since epoch; coordinates are WGS84 `lat`/`lng` doubles.
- Swift 5 language mode (tools-version 5.10; `SWIFT_VERSION: "5.0"` in the app). The only third-party dependency is SwiftProtobuf; ask before adding anything else.
- Never hand-edit the Xcode project; run `xcodegen generate`.
- Keep the contract platform-neutral: no wire behaviour may depend on an Apple API. Anything Android must replicate goes in `spec/`, with vectors.
- Code must not depend on a specific node model (T1000-E, T-Echo Plus, MeshTracker X1 ...).
- A phase is done only when `swift test` passes, the app builds, and its checks pass. Anything that needs a real phone, a real node or an outdoor test is logged as **UNVERIFIED**, never claimed.
