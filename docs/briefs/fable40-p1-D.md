# Brief P1-D: sealEvent into a shared test-support file (fable-40 Phase 1, #30)

Implementer: Sonnet, medium. Build folder `.build-impl-3` . Never commit or stage.

## Goal
`DeliveryHarness.sealEvent(_:from:msgId:)` is defined in the test file `Tests/MeshKitTests/Delivery/DeliveryEventTests.swift` (an `extension DeliveryHarness` at ~lines 671-676) but is used by `DeliveryReceiptChecklistTests.swift`, `DeliveryReReceiptLimitTests.swift` and `DeliveryEventTests.swift`. Move it into a NEW shared file so it does not live in a test file. Do NOT put it in `DeliveryTestSupport.swift` (a Phase 4 file that 4c-3 will edit; leave it untouched).

## Edits
- NEW `Tests/MeshKitTests/Delivery/DeliveryEventTestSupport.swift`: `import Foundation`/`@testable import MeshKit` as the siblings do; the `extension DeliveryHarness { static func sealEvent(...) }` moved verbatim, with its `///` comment.
- `Tests/MeshKitTests/Delivery/DeliveryEventTests.swift`: delete ONLY the extension block (the two copies would be a redeclaration). No other change to that file.
- No other file. (Do not edit the two other users; they keep calling `DeliveryHarness.sealEvent`.)

## Done
`swift build --scratch-path .build-impl-3` and `swift test --scratch-path .build-impl-3 --filter DeliveryEventTests` plus `--filter DeliveryReceiptChecklistTests` and `--filter DeliveryReReceiptLimitTests` pass, no warnings; finish with the full `swift test --scratch-path .build-impl-3 -Xswiftc -warnings-as-errors 2>&1 | tail -30`. `git diff --stat` shows only the two files. Report files and results.
