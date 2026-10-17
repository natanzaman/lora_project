# fable-40 P2B: rules for every implementer brief

Read this first, then your own brief (`fable40-p2b-iN.md`), then the sections of `docs/archive/briefs/fable40-p2b-design.md` your brief names. The design is approved; do not re-decide it. Questions and ambiguities go in your report.

## Where you work
- The ONLY checkout you may edit is the P2B worktree: `/Users/natanzamanzadeh/lora_project/.claude/worktrees/lora-fable40-p2b-meshclient` (branch `lora-fable40-p2b-meshclient`). Use absolute paths under it. Never edit `/Users/natanzamanzadeh/lora_project` itself (that is `main`, owned by the hub) or another worktree. The agent file's "/Users/natanzamanzadeh/lora_project" path means this worktree for you.
- Build folder: the `.build-impl-N` your brief names, inside the worktree. Never make up another folder name. Commands, from the worktree root: `swift test --scratch-path .build-impl-N --filter <Name>` while iterating; before reporting, one whole-package run: `swift test --scratch-path .build-impl-N -Xswiftc -warnings-as-errors 2>&1 | tail -30` and grep its log for `error:` and `failed`. Zero warnings. Never run `tools/check.sh`; never use `.build-check`, `.build-orch` or another implementer's folder.
- Up to two other implementers run in the same worktree at the same time on other files. Their half-finished files may break the whole-package build for a moment. If the build fails in a file that is not yours, wait a minute and retry; if it persists, report it and do not touch that file.
- Never `git add`, commit, stash, reset, checkout or otherwise change git state. The orchestrator does all git work.

## Hard boundaries (all briefs)
- Never edit `Sources/MeshKit/Location/*` or its tests (group 2E owns them), `Sources/MeshKit/Delivery/DeliveryEngine.swift`, `Sources/MeshKit/Session/*`, `Package.swift`, `proto/`, `spec/`, `Sources/MeshProto/`, `Sources/meshctl/`, the Xcode project, `plan.md`, `decisions.md`, `docs/`, and nothing under `/Users/natanzamanzadeh/festy_app`. If you need a change in one of them, report it as a question.
- Edit only the files your brief lists. Creating a new file is allowed only where your brief says.
- Tests first for every behaviour: write the test, run it, see it fail (or, for a pin of existing behaviour, see it pass against today's code), then write the code.
- Tests never touch real Bluetooth or a real `/dev/cu.*` port; they use the fakes in `Tests/MeshKitTests/BLE/` and `SimulatedNode`/`SimulatedLink`. Deterministic: `ManualClock` (`Tests/MeshKitTests/Support/ManualClock.swift`), no sleeps. `NSLock.lock()` in async code warns: use `withLock`.
- Only obviously fake keys and PINs in code, tests and fixtures (the secret scan flags 32-byte values next to key words and 6-digit values next to PIN words). Do not read or print real secrets.
- Conventions: short `///` comments saying why; public types `Sendable` and `Codable`/`Equatable` where sensible with a public memberwise init; timestamps `Int64` ms; Swift 5 mode; no new dependencies.

## 2A/2D shapes you can rely on (merged on this branch)
`Session.lastConnectError() -> Error?`; `Session.positions(replayCurrent:) async`; `DeliveryUpdate.record(DeliveryRecord)` with `MessagePayload`; `AnnounceResult.cancelled`; `DeliverySnapshot.currentVersion = 4`; `handleInbound` drops packets after `stop()`; `FileDeliveryStore` on `AtomicJSONFile`. Read the code, not these notes, when a signature matters.

## Report (in this order)
1. Files created or changed. 2. What you implemented, and anything in the brief you did not do, with the reason. 3. Questions and ambiguities. 4. The commands you ran with results copied exactly (test counts, failing test names, warnings). Prose about 400 words. On a long job keep `<build folder>/checkpoint.md`.
