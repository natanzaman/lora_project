# Brief: fable-40 2A review fixes (two bugs, tests first)

Implementer: `meshkit-implementer`, Sonnet, effort medium. Work in this worktree (branch `claude/lora-fable40-p2a-api-reshape-d40009`), build folder `.build-impl-1`. Do not commit, do not touch docs.

You may edit only: `Sources/MeshKit/Delivery/DeliveryEngine.swift`, `Sources/MeshKit/Location/NodePosition.swift`, `Tests/MeshKitTests/Delivery/DeliveryStoppedInboundTests.swift`, `Tests/MeshKitTests/Location/NodePositionOriginTests.swift`.

## Fix 1 (bug, privacy-flavoured): R1 hole in three more engine entry points
`handleInbound` already re-checks `stopped` after `await ensureLoaded()` (see `testStopDuringTheLoadDropsTheSuspendedPacket` in `DeliveryStoppedInboundTests.swift`, which uses `DeliveryFlakyStore.holdLoads`). `send(text:replyTo:)` (~line 170), `send(event:...)` (~line 202) and `markReadOutcome` (~line 1138) check `!stopped` only BEFORE the load. Trigger: the first load is slow or failed (locked device) so `loaded` is false; the call suspends in `store.load()`; `leaveCrew` runs `stop()` and then deletes `delivery-<keyId>.json`; the load finishes and the suspended call enqueues and `persist()`s, recreating the file for the crew the user left.

Fix: right after `ensureLoaded()` succeeds, `guard !stopped else { throw DeliveryError.stopped }` in both `send` overloads, and `guard !stopped else { return .notRecorded }` in `markReadOutcome`. Nothing may suspend between that guard and the existing atomic section.

Tests first (copy the `holdLoads` pattern): for `send(text:)`, `send(event:)` and `markReadOutcome`: hold the load, start the call in a Task, `stop()`, release the load; assert the call throws `.stopped` (or returns `.notRecorded`), the store's `saveCount == 0`, and no `.record` update was emitted. Each test must fail on the current code (show the failing run) and pass after.

## Fix 2 (minor): lenient `origin` decode
`NodePosition.init(from:)` throws on an `origin` string it does not know, so a future build adding a case would make this build unable to read its own stored `NodePosition`/`MeshNode` JSON after a downgrade. Decode it as `(try? c.decodeIfPresent(PositionOrigin.self, forKey: .origin)) ?? .nodeInfo` (an unknown or absent origin is `.nodeInfo`, the existing rule for JSON without it). Test in `NodePositionOriginTests.swift`: JSON with `"origin":"future"` decodes with origin `.nodeInfo` and every other field intact.

## Commands
`swift build --build-tests --scratch-path .build-impl-1`; targeted: `swift test --scratch-path .build-impl-1 --filter DeliveryStoppedInboundTests` and `--filter NodePositionOriginTests`; then one full run piped to a file: `swift test --scratch-path .build-impl-1 -Xswiftc -warnings-as-errors > .build-impl-1/full-test.log 2>&1`. Report: files changed, the failing-before output summary, the full-run line (`Executed N tests ... failures`), grep counts of `error:`/`warning:`, and any open question. Do not decide design questions.
