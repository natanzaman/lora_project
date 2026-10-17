# Brief: fable-40 final docs pass before tag 0.4.0 (review FR-2 to FR-7, docs check)

Written by the lora hub (local_257350c5), 2026-10-17. Worktree `.claude/worktrees/lora-fable40-final-docs`, branch `lora-fable40-final-docs` from main `7d9a2ea`. Implementer: Sonnet. Build folder: `.build-impl-1` only.

## Goal
MeshKit `0.4.0` (fable-40 Phase 2: 2A API reshape, 2D store and simulator, 2B `MeshClient`, F40-2B-6, flake fix) is merged on main and about to be tagged. Festy codes against `docs/festy-integration.md`, so it must be finished and correct. The final Fable review (`docs/briefs/fable40-final-review.md`, read FR-2 to FR-7 and the "Checked and fine" list) found doc gaps; this pass closes them with doc text only (no behaviour change) and turns "Coming in 0.4.0" into a finished list.

## Read (once each, only the parts named)
1. `docs/briefs/fable40-final-review.md` FR-2 to FR-7.
2. `docs/festy-integration.md` whole (it is the main edit target).
3. `decisions.md` lines 35-124 (Fable-40 Phase 1 decisions and Deferred findings).
4. `plan.md`: only the status table at the top (grep `fable-40`) and Progress lines 313-317. Do not read the rest (76k chars).
5. `Sources/MeshKit/AppSupport/MeshClient.swift`: only the doc comments of `events()`, `start(crew:)`, `send`, `outbound()` (grep them), plus lines the review cites when you need to check a claim.
6. `Tests/MeshKitTests/MeshClient/MeshClientTeardownTests.swift`: `assertStopWaitsForTheEngineStartOf` only.

## Files you may edit (nothing else)
- `docs/festy-integration.md`
- `decisions.md`
- `plan.md` (status row and one Progress line only)
- `Sources/MeshKit/AppSupport/MeshClient.swift`: doc comments (`///`) only, no code
- `Tests/MeshKitTests/MeshClient/MeshClientTeardownTests.swift`: the one assertion below

## Changes
1. **FR-2** in the 2B part of festy-integration.md (near line 156, "FilePairingStateStore on the SAME url"): say the store writes only the pairing keys, so pointing it at a file that also holds other state the host still reads drops that state on the first save; a host that keeps other state there keeps one writer (wrap its own store as the demo's `DemoPairingStore` does) or gives the pairing its own URL. No code change.
2. **FR-3** in the crew epoch paragraph (near line 163) and the `events()` doc comment: open `events()` and seed `CrewEpochGate(crewKeyId:)` from the stored pairing before `start(crew:)`; the start-time reconcile's `.pairingChanged` is the only switch point for a crew that changed while the app was closed, and a snapshot is never a switch.
3. **FR-4** on `send`'s doc comment and in the 2B section: `noCrew` is also thrown for a moment while `setCrew` switches crews and after a failed pairing before its teardown ends; treat it as "retry", not as a node or crew problem.
4. **FR-5** line 17: replace the sync `BLETransport.restored(central:)` wording with `await BLETransport.restored(central:matching:)` (it waits for the central state itself).
5. **FR-6** on `outbound()`'s doc comment: with no engine (unpaired) it reads the stored file directly; once `unpair()` has returned the stored queue is final. Defer the silent-quarantine part (a) as a new decisions.md entry **F40-FR-6** (minor; owner: next MeshClient change).
6. **FR-7** in the Location section and the 0.4.0 list: a replayed packet position (`positions(replayCurrent: true)`) loses its receive-time trust (`trustedFixTimeMs` nil); use `nodes()` for its age. Defer the code fix as **F40-FR-7** (owner: 2E location policy, the next release).
7. **FR-4 code alternative** (`MeshClientError.crewSwitching`): deferred entry **F40-FR-4** (minor; owner: next MeshClient change).
8. **Docs check**: rename "Coming in 0.4.0" to "0.4.0 breaking changes" and make it a finished list covering 2A, 2B (`MeshClient`, `PairingState`, crew epoch rule, `CrewEpochGate`, async `restored(central:matching:)`), the F40-2B-6 `stop()` guarantee (waits for teardowns started by intents) and pre-start no-ops, and 2D. Remove "coming"/"will" wording for 0.4.0 elsewhere in the file (e.g. line 115). Leave the UNVERIFIED section as is.
9. **decisions.md deferred list**: check F40-2B-5, F40-2B-7, F40-D1, F40-2B-6's deferred part (late `session.stop()`/`stopConnectGuard`) and LIC1 ("before festy release") are present and each names an owner; add only what is missing.
10. **plan.md**: status row says fable-40 Phase 2 merged, tag 0.4.0 pending the final gate; one Progress line for 2026-10-17 (F40-2B-6 merged `8efdb64`, flake fix `94a4a43`, final Fable review 0 blocker / 3 should-fix / 4 minor, docs pass).
11. **Test gap**: in `assertStopWaitsForTheEngineStartOf`, add `XCTAssertTrue(log.contains("save \(rig.deliveryURL(crew.crewKey.keyId).lastPathComponent)"))` (adapt names to what the function has) so the test cannot pass without the late save.

Do not touch FR-1 (the hub decides it with Natan).

## Done criteria and commands
- `swift build --scratch-path .build-impl-1 -Xswiftc -warnings-as-errors` passes.
- `swift test --scratch-path .build-impl-1 --filter MeshClientTeardownTests` passes.
- `python3 tools/check_secrets.py` shows 0 findings (paths of 43 characters trip it; add `<!-- check-secrets: allow (a file path) -->` on such a line).
- Do not run `tools/check.sh` (the hub runs it). Do not commit. Report: files changed, a short summary per change number, command results copied, open questions.
