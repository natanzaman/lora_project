# Brief: fable-40 P2E, unified location policy (MeshKit 0.4.1 or 0.5.0, Task 1)

Hub: lora hub, local_257350c5 (the one report recipient). Written 2026-10-17 by lora hub chat 12 against `main` after `51dbf86`. Status: **approved by Natan 2026-10-17** ("okay sounds good. lets do it"), with the API rule below.

## Purpose
festy and the demo get "my location" from either the phone's GPS or the paired radio's GPS. Today MeshKit's `LocationSourceSelector` takes the radio whenever it is connected and checks nothing else (a radio with no GPS lock freezes "my location"; the map goes blank on every switch), while festy ships its own phone-only policy. P2E puts one shared, tested policy in MeshKit, so festy can delete its own in Task 2. Steering: real bugs only; fix where the bug lives; the simplest API for festy (rule below).

**API rule (Natan, 2026-10-17):** festy is MeshKit's only host, and festy does not use `LocationSourceSelector` yet (it runs its own `MyLocationPolicy` until Task 2). So the location API may change freely where that makes it simpler for festy: no dead parameters kept for source compatibility. Any public break makes the release **0.5.0** (the plan's version rule stays honest); the hub tags and renames the plan wording then.

Read first, in this order: `docs/briefs/location-policy-draft.md` (the 17 rules, Natan's decisions; **the policy of record**), `docs/briefs/release-0.4.1-plan.md` (Task 1: scope, version rule, model table), `decisions.md` entries F40-2A-1, F40-FR-1, F40-FR-6, F40-FR-7, the `MeshClientCrewTests` flake, F40-2B-6 deferred part. Reference only (do not edit): festy `~/festy_app/Sources/FestyCore/MyLocationPolicy.swift`, `MeshFix.swift` (`MeshFixTime`), `MeshSupport.swift` (`MeshSeedPolicy`), `App/Mesh/MyLocationDirector.swift`.

## Session
- Title "(fable-40) P2E: unified location policy", worktree branch `lora-fable40-p2e-location-policy` from main. Orchestrator Opus medium. Model per part: the plan's "Session" table (location policy and FR-1 Opus high; radio clock Opus medium; FR-6 + FR-7 + flake one Sonnet medium batch; docs Sonnet medium; gate, soak runs and failed-log reading on Haiku `waiter` / `meshkit-verifier`; exit review Opus high `meshkit-code-reviewer` in a fresh context with this brief and the diff; fix re-check Opus medium).
- Build folders: only those in `CLAUDE.md` (`.build-orch`, `.build-impl-1..3`, `.build-review`, `.build-verify`, `.build-check`). Never two agents on the same file. Parallel parts: policy (Location/), FR-1 (Transport/), radio clock (Session/), the Sonnet batch (Session.swift replay lines, MeshClient, tests): the orchestrator orders any two that touch the same file (Session.swift: radio clock and FR-7).

## Work items

### A. Location policy (Opus high implementer)
Files: new `Sources/MeshKit/Location/LocationPolicy.swift` (name may differ), `LocationSourceSelector.swift`, `NodeLocationSource.swift`, `NodePosition.swift` (time helper only), `LocationSource.swift` if a type is added there; tests in `Tests/MeshKitTests/Location/`; `IntegrationLocationTests.swift` and `StatusSummary`/`PermissionPresentation` only if they stop compiling or their meaning changes. Demo wiring: `App/Model/MeshRuntime+Events.swift` (`makeSelector`) and `App/Model/MeshRuntime.swift` (pass the new inputs; keep the demo's `locationPreference` working).

1. **One pure policy value type** (no actors, no clock reads; `nowMs` is an input). Inputs: allowed (rule 1), radio paired, connected, crew match, the radio's latest own fix (trusted time per rule 10, accuracy), time of the last switch, arrow/finder open (rule 8), phone permission denied or location off (rule 14), `nowMs`. Output: source (`.phone` / `.node`) and the shown fix's state (live, aging during a switch, "last seen" after 15 min). Constants as named statics: fresh fix 5 min (rule 4), accuracy limit 60 m (rule 6), switch hold 60 s phone → radio only (rule 7), last-seen 15 min (rule 15), re-check 15 s (rule 11). **One test per rule row** (1–17 where it applies to MeshKit; name the rule in the test name), plus the switching diagram's A–G each failing alone.
2. **Rules, as the draft says** (the draft wins over this summary): launch on the phone (2); phone → radio only when A–G all hold and ≥ 60 s since the last switch, none at launch counts as settled (3, 7); radio → phone at once when any fails (5); no 30 s connect grace (9, removed); a radio fix with `accuracyM` > 60 m is not usable, nil (full precision) passes (6); with phone permission denied or location off, G is skipped (14); never both sources at once (13).
3. **The radio's own fix is watched while on the phone.** To know A–G (E, F) while the phone feeds "my location", the selector must see my node's positions all the time (they arrive from the session anyway; the radio's GPS runs regardless). Whether "the node source running" then only means "feeding my location" is the implementer's design; state it in the doc comment.
4. **Rule 10, timestamp trust, in MeshKit.** Port festy's clamp (`MeshFixTime.resolve`: stamp trusted only within arrival − 15 min … min(arrival, now) + 60 s, GPS stamp first) and its NodeDB rule (`MeshSeedPolicy.isFresh`: a `.nodeInfo` / `.replayed` own position needs a plausible stamp ≤ 10 min old, never `receivedAtMs`). Expose it as a public pure helper (festy uses it for crew markers in Task 2); keep `trustedFixTimeMs`'s current meaning unless the change is strictly safer, and say which in the report.
5. **Rule 12 and 15: the map never goes blank.** `beginTransition()` no longer clears `latest()`: the last fix stays, marked aging, until the new source's first fix; any shown fix older than 15 min reads "last seen". Where the state lives (part of `Active`, or its own property and stream) is the implementer's call: the simplest for festy to draw. A public break is allowed (API rule).
6. **Rule 11:** re-check on every input change and on a 15 s `MeshClock` timer (tests use the manual clock).
7. **Inputs at runtime:** setters (e.g. `setAllowed`, `setNavigating`, `setCrewMatch`, `setPhoneDenied`) or one `update(...)`; required or defaulted, whichever is clearer (API rule). Where defaults exist they keep the demo's behaviour as far as the draft allows: allowed true, crew match true, navigating false, phone not denied.
8. **Delete `handoverDelayMs`** (and the 15 s handover task): rule 5 replaces it. `nodePaired` stays (or becomes a runtime input) and feeds B. Update the demo and tests that pass it.
9. Closes F40-2A-1 (accuracy).

### B. Radio clock on connect, rule 17 (Opus medium implementer)
Files: `Sources/MeshKit/Session/Session.swift` (or a small new file in `Session/`), `Sources/MeshKit/Simulation/SimulatedNode+Firmware.swift` (accept and record `set_time_only`), tests in `Tests/MeshKitTests/Session/`.
- After every completed handshake (each connect and reconnect), send my own node an `AdminMessage` with `setTimeOnly = UInt32(phone UTC seconds)` on the admin port, `wantAck: false`, the way `NodeConfigExecutor` sends admin writes (it sends no session passkey; check the firmware rule for a local client and note it). Phone clock from the session's `MeshClock`, never the network.
- Order: only after `.handshakeComplete` (never inside the config dump); not while a `NodeConfigExecutor` transaction is open if that is cheap to know, else note it. A failed send is logged and ignored (never fails the connect). Tests: sent once per handshake, after it completes, with the clock's seconds; a reconnect sends again; a failed send does not affect the link.
- UNVERIFIED on hardware (phone-test list): whether firmware takes it while it has GPS time.

### C. F40-FR-1, reconnect connect bound (Opus high implementer)
Files: `Sources/MeshKit/Transport/BLETransport.swift` (~276), `BLENodeDiscovery.swift` (~75-84) only if needed, `Tests/MeshKitTests/BLE/BLETransportLinkTests.swift` (or a new file in `Tests/MeshKitTests/BLE/`), `Tests/MeshKitTests/MeshClient/MeshClientPairingTests.swift`. The 20 s bound covers only a transport's first connect (no link has come up yet); later connects are pending without a bound. Tests from decisions.md (second connect still pending at 21 s; pair, drop, +25 s still connecting). Keep `connectTimeoutMs` as is unless a change is simpler. Own commit. Optional own worktree `lora-fable40-fr1-reconnect-bound` (orchestrator's call).

### D. Sonnet batch: F40-FR-6, F40-FR-7, parallel flake (Sonnet medium implementer, one run)
- FR-6: `MeshClient.outbound()` / `outboundEvents()` with no engine emit `.storageFailed(file: .deliveryQueue, operation: .load, code: "quarantined")` when `load()` returns nil and `AtomicJSONFile.hasQuarantinedFile()` is true. Test it.
- FR-7: `Session.positions(replayCurrent: true)` keeps the stored origin's trusted time (`Session.swift` ~356-366, `NodePosition.swift` ~58-66); test in `Tests/MeshKitTests/Session/SessionPositionOriginTests.swift`. Coordinate with A (both touch `NodePosition.swift`: A's helper, D's replay) and B (Session.swift): the orchestrator runs them in order.
- Flake: `Tests/MeshKitTests/MeshClient/MeshClientCrewTests.swift` per-test temp directory (test only); prove with `swift test --parallel --filter MeshClientCrewTests` 18 runs on Haiku.

### E. Optional (orchestrator's call; say which in the report)
F40-2B-6 deferred part (late `session.stop()` / `stopConnectGuard()` after `stop()`), only if `MeshClient` is open anyway for D. (F40-2A-2 is already fixed.)

### F. Docs (Sonnet medium, from the diff)
`docs/festy-integration.md`: a release section (what changed per item, behaviour changes of rules 2–7 and 12, the new inputs and fix-state API, what festy must do in Task 2: pass its flag/crew/navigating/denied, delete `MyLocationPolicy`, use the rule 10 helper for crew markers, "last seen" on crew markers, publish radio fixes with their ± not -1); remove the F40-FR-1 known-issue line. `decisions.md`: close F40-2A-1, FR-1, FR-6, FR-7, the flake (and 2B-6 if done), each with its commit; add a P2E entry (the policy, how to reverse). Mark `location-policy-draft.md` Status "implemented (P2E)". Name the section by the version verdict (0.4.1 or 0.5.0).

## Version check (before the exit review)
List every public API change against tag `0.4.0` (removed or renamed symbols, new cases on public enums, new required init parameters, persisted formats). Any break → the release is 0.5.0; none → 0.4.1. State the verdict and the list in the report (festy's Task 2 brief is written from it). Persisted data is the one hard limit: a file an older build wrote must still load (delivery queue, pairing, positions); if that must break, stop and ask the hub.

## Not in scope
festy (Task 2), F40-FR-4 as code (its own decision, not part of this API cleanup), LIC1, meshctl / NodeConfig / spec items, a richer "last seen" style, shortening the radio's 120 s fix interval (rule 16), deleting rule 10.

## Done
- `tools/check.sh` ALL CHECKS PASSED on the branch rebased on main (`git fetch; git rebase --rebase-merges origin/main`), run through Haiku; demo app builds (part of the gate).
- Exit review (Opus high, fresh context, this brief + `git diff main...HEAD`) findings fixed, each with a regression test first; fix re-check for serious ones.
- Version verdict stated. UNVERIFIED items listed (hardware: rule 17 acceptance, stamps always GPS time, radio sends own position every 120 s, FR-1 background).
- Handoff in `docs/handoff-<date>-fable40-p2e.md` (CLAUDE.md format), commits on the branch, `git status` clean; one report to local_257350c5 (handoff path + 3-5 lines). No merge, push to main or tag: the hub does those, then the Fable review.
