# Brief 4c-D: app, BLE and airtime fixes B4, B8, B11, B13 (2026-10-14)

Agent: `meshkit-implementer` method (`.claude/agents/meshkit-implementer.md`), Sonnet, effort high. Build folder: `.build-impl-3/` (`swift build --build-path .build-impl-3`, `swift test --build-path .build-impl-3 --filter <suite>`; app build: `xcodegen generate` only if you add a file to `App/`, then `xcodebuild -project MeshKitDemo.xcodeproj -scheme MeshKitDemo -destination 'generic/platform=iOS Simulator' -derivedDataPath .build-impl-3/xcode CODE_SIGNING_ALLOWED=NO build`; checkpoint `.build-impl-3/checkpoint.md`). Batch B (Session, `.build-impl-2/`) runs at the same time, and batch C (DeliveryEngine, diagnostics, simulator) after it; never touch their files. Plan: `docs/briefs/phase4c-plan.md` sections "B13", "B4, B8, B11", "B6"; this brief replaces it where they differ. Decisions: `decisions.md` P4-10 (B13), P4-15 (B11).

**Part 2 comes later.** When batch C has landed, the hub will message this session with the receipt knob names, and you add Debug launch arguments for them in `App/Model/LaunchOptions.swift` and `App/Model/MeshRuntime.swift`. Do not touch those two files before that message.

No spec or wire change; nothing in `Crew/`. Software only: BLE fakes in `Tests/MeshKitTests/BLE/`, the Simulator with `-SimulatedNode`; no real Bluetooth, no device. Standing rules: `docs/hardware.md` (never print or screenshot an invite, PIN or key; never confirm the SOS sheet).

## Read once
- `Sources/MeshKit/AppSupport/AirtimePolicy.swift` (`raisedMaxAttempts`, `raisedRetryDelayFactor`, the governor and how the raised decision reaches delivery), and where `DeliveryEngine.housekeep` applies max attempts (`Sources/MeshKit/Delivery/DeliveryEngine.swift` ~727, read only).
- `Sources/MeshKit/AppSupport/ConversationTimeline.swift` (`DeliveryPresentation`, `failure(_:attempts:)` ~59, `bubbleTimeMs` ~177, "attempt x of y" text), `App/Views/Texts/MessageBubble.swift`, `MessageInfoView.swift`, `App/Views/TextsTab.swift`.
- `Sources/MeshKit/Transport/BLE/BLETransport.swift` (~231 `waitUntilPoweredOn`), `BLETransportConfig.swift`, `BLECentral.swift` (~192-214, the wait), the BLE fakes and tests in `Tests/MeshKitTests/BLE/`.
- `docs/testing-map.md` rows for AppSupport and BLE.

## Files you may create or edit
- `Sources/MeshKit/AppSupport/AirtimePolicy.swift`, `Sources/MeshKit/AppSupport/ConversationTimeline.swift`
- `Sources/MeshKit/Transport/BLE/BLETransport.swift`, `BLETransportConfig.swift`, `BLECentral.swift` (the seam and its fake only as needed for B8)
- `App/Views/Texts/*`, `App/Views/TextsTab.swift`
- Tests: `Tests/MeshKitTests/AppSupport/*`, `Tests/MeshKitTests/BLE/*` (new files allowed)
- Later (part 2 only): `App/Model/LaunchOptions.swift`, `App/Model/MeshRuntime.swift`
Nothing else. If B8 needs `Session.swift` (batch B owns it), stop and report.

## Changes (tests first for each)
1. **B13 raised airtime level** (P4-10): `raisedMaxAttempts` 2 → 4, `raisedRetryDelayFactor` 3 → 2, with a short `///` why (a text that arrived must not be failed while its receipt can still be repaired; bench 2026-10-14). Tests: the raised decision carries 4 and 2; a text with 3 attempts is retried, not failed, when the level rises (use the existing airtime/delivery test helpers; if this needs a `DeliveryEngine` change, report instead); "attempt x of y" in `ConversationTimeline` follows the raised max.
2. **B4 failed-no-receipt bubble:** the wording exists ("Failed: no receipt", "It may still have arrived"). Check how a `failed(noReceipt)` outbound bubble renders in `MessageBubble` without opening the details: if the state shows only in details, add a visible mark on the bubble (a small failed indicator plus the short label), never "not delivered". A later receipt turns it to delivered (B6): add a `ConversationTimeline` test that a `failed(noReceipt)` row then a receipt shows "Delivered".
3. **B11 bubble time** (P4-15): an inbound bubble shows the sender's time (`sentAtMs`), plus "arrived HH:MM" when the phone got it (`receivedAtMs`) more than 60 s later. Ordering unchanged (rows ordered by `sentAtMs`). Put the logic in `ConversationTimeline` (testable: e.g. `bubbleTimeMs` becomes the sent time and a new `arrivedLabelMs: Int64?` set only when received − sent > 60 000), the view only renders it. Tests: 30 s late, no arrived label; 11 min late, label with the received time; outbound unchanged; received earlier than sent (clock skew) never shows an arrived label.
4. **B8 Bluetooth off:** while the central reports `poweredOff`, `BLETransport.connect` waits for `poweredOn` without the 5 s timeout (cancellable); `unknown`/`resetting` keep `bluetoothReadyTimeoutMs`; `unauthorized`/`unsupported` fail as today. Tests with the fake central: powered off, `connect` neither fails nor returns until powered on, then connects; cancel while waiting throws `CancellationError` promptly; resetting still times out after 5 s; existing BLE tests unchanged.

## Done when
- New tests pass; `swift build --build-path .build-impl-3` zero warnings; `swift test --build-path .build-impl-3 --filter AppSupport` and `--filter BLE` green, then the full suite once; the app builds with the xcodebuild line above. Do not run `tools/check.sh`.
- Simulator look (optional if a booted simulator exists; report if skipped): `xcrun simctl launch <udid> com.natanzaman.meshkitdemo -SimulatedNode -SimReset -SimQuickJoin 1`, a failed-no-receipt bubble and an "arrived" label; never screenshot an invite, PIN or key; never confirm SOS. The hub does the final Simulator check.
- `git status --short` shows only files this brief allows among your changes (other batches' files will also show; leave them).
- Report part 1: files changed, tests added (names), what B4 needed, the B11 API, B8 approach, open questions. Then stop and wait for part 2. Do not commit; never run `git add`, `git stash`, `git checkout`.
