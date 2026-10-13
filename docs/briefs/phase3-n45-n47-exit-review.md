# Exit review brief: N45 + N47 (2026-10-13)

Agent: `meshkit-code-reviewer`, effort high (no `Crew/` or wire change). Build folder `.build-review/`. Read each named file once, then report.

## Scope
The staged diff on top of `ca9a4fd` (`git diff --cached -- Sources App Tests`). Implementation brief: `docs/briefs/phase3-n45-n47.md` (the intent and the user decisions; read it first).
- N45: `Sources/MeshKit/NodeConfig/NodeConfigExecutor.swift` `check` and `completeState(alreadyFresh:)`; tests `Tests/MeshKitTests/NodeConfig/NodeConfigCheckRereadTests.swift` and the adjusted `NodeConfigExecutorTests` / `NodeConfigMarkStoreTests` / `NodeConfigRestartTests`.
- N47: `DeliveryUpdate.receiptsSent` / `.receiptsReceived` (`Sources/MeshKit/Delivery/DeliveryTypes.swift`, `DeliveryEngine.swift` inbound receipts branch and `flushChunk`), `DiagnosticMapper`, `Sources/meshctl/CLIFormat.swift`, `App/Model/MeshRuntime+Events.swift`; tests `Tests/MeshKitTests/Delivery/DeliveryReceiptEventsTests.swift`, `DiagnosticMapperTests`, `DiagnosticLeakTests`.
- Spec: `spec/PROTOCOL.md` section 13.4 only (node state / `want_config` re-read, check-only never waits, restart hold, connect-guard re-reads) as far as `check` touches it. `decisions.md` N39 (d), N45, N47 and the P3-14 privacy line.

## Focus
- `check`'s re-read against the executor's other state: the connect guard (`guardRereads`, `dumpReadAtDiscards`), the restart hold check (`activeSendHold()` read before `refresh`: can a hold start in between, and does it matter?), a check queued behind an apply, cancellation during the re-read, a link drop during the re-read.
- Side effects of a mid-session `want_config` on the rest of the app: the delivery engine and packet sender (sender state leaving `.ready` while the re-read runs; texts or receipts in flight), the session's NodeDB reload, the App's runtime handlers for `handshakeComplete` / `nodesReloaded`, the N42 GPS-line hold during Check node.
- `completeState(alreadyFresh:)`: is failing at once on an incomplete fresh dump right, compared with the old path (one re-read then fail)?
- N47: are the events emitted exactly once per handed-over / accepted envelope, and never for duplicates, drops or failed sends; nothing private reaches the log or meshctl output.
- Tests: do the new tests fail without the fix (the implementer says 4 of 5 check tests do; the hold test does not), and are any timing-sensitive?
