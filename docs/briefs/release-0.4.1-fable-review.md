# Fable review of MeshKit 0.5.0 (0.4.0..168e1c3)

Read-only review of `git diff 0.4.0..main -- Sources App Tests` against `docs/briefs/location-policy-draft.md` (rules 1-17), the P2E brief and handoff, the exit-review fixes (`4b9ce63`) and festy `main` (`MyLocationPolicy`, `MeshFix`, `MeshSupport`, `MyLocationDirector`, `App/Mesh/MeshRuntime.swift`). No blocker: the policy does what the draft says, the selector has no race I could trace to a frozen or blank "my location", rule 17 and FR-1 are ordered right. Three should-fix items: the festy Task 2 list misses that festy builds `Session` itself (rule 17 silently off) and does not use the selector yet; one narrow rule 4 freeze path in `myFixTimeMs` (P2E-D1 (a), festy's `isFresh` would reject it); and the crew-marker clamp, which is a policy question for Natan. Six minor items, none blocking the tag.

Reviewer: Fable 5.1, fresh context, 2026-10-17. Nothing built or run (a gate was running); code read, with traces noted per finding.

## Findings

### RV-1 should-fix (docs, not code): `docs/festy-integration.md` "What festy must do in Task 2" is written for a host that already uses the selector and `MeshClient`; festy is neither
- Where: `docs/festy-integration.md` lines "What festy must do in Task 2" items 1-3; festy `App/Mesh/MeshRuntime.swift:270` (`Session(transport:clock:config:)`), festy `App/Mesh/MyLocationDirector.swift` (its own `MyLocationPolicy`, no `LocationSourceSelector`, `NodeLocationSource`, `LocationSource` or `LocationFix` anywhere in festy `Sources`/`App`).
- What goes wrong: Task 2's brief is written from this list. (a) Rule 17 is on only through `MeshClient` (`Session.init(..., setsRadioClock: Bool = false)`, `MeshClient.swift:118`). festy builds its own `Session` and does not use `MeshClient`, so after Task 2 as listed the radio clock is never set from festy, and rule 10 is then the only guard against wrong stamps (the draft's rule 17 "fixes the cause" does not happen for the only real host). The 0.5.0 section says "`MeshClient` passes true" in the rule 17 line but the to-do list has no step for it. (b) Item 1 says "pass its flag ... to the selector setters; drop `handoverDelayMs`", item 3 "adapt to the changed type": festy has no selector call to adapt. Task 2 must build the selector from its session (`NodeLocationSource(positions:myNodeNum:clock:)`, `LocationSourceSelector.availability(from:)`), wrap its `LocationManager` as a `LocationSource` (`.phone` fixes with `fixTimeMs` set), subscribe to `shownFixChanges()` and `myLocation()`, and replace `MyLocationDirector`'s switching.
- Confirmed: grep of festy `Sources` and `App` (code read).
- Policy question: no.
- Fix: add to the Task 2 list "pass `setsRadioClock: true` to `Session.init` (or adopt `MeshClient`), else rule 17 does not run"; reword items 1-3 as "build the selector ..." as above; name the phone `LocationSource` contract (`fixTimeMs` never 0, `source == .phone`).
- Regression test: none (docs). The Task 2 brief should list `setsRadioClock: true` as a done criterion.

### RV-2 should-fix: my own live packet whose GPS stamp is ahead of the upper bound falls back to the send time, then the arrival, and reads fresh (P2E-D1 (a))
- Where: `Sources/MeshKit/Location/NodePosition.swift:120-127` (`myFixTimeMs`, `.packet`): `if let gps, gps > 0, gps <= upper { return gps }` then `return checkedFixTimeMs(nowMs:)`, whose `.packet` branch ends in `return arrival` (:105).
- Scenario: my radio took its last fix while its RTC was fast by more than 60 s (time taken from the mesh, `RTCQualityFromNet`, before any phone set it), then lost lock indoors. Rule 17 corrects the RTC on connect, so each 120 s packet now carries a correct `time` and the old, future-dated `timestamp`. `myFixTimeMs` rejects the stamp and returns `fixTimeMs` (the send time, plausible): E holds, the phone's GPS stays off, "my location" freezes on the radio, the rule 4 bug that exit-review item 1 closed for the *old*-stamp case. festy's `MeshSeedPolicy.isFresh` (the rule the draft says to port, `MeshSupport.swift:27-31`) returns false here: a present GPS stamp decides alone, in both directions.
- Confirmed: code read and traced; `NodePositionTrustTests.testRule10MyOwnLivePacketIsTheClampedTime` (:103) asserts the current behaviour for `fix: now + future + 1` without a GPS stamp, so the test would need the GPS-stamp case added, not changed. How often a fast RTC occurs at fix time is UNVERIFIED on hardware (handoff), hence should-fix, not blocker; the fix is one line and strictly safer (a rejected stamp sends "my location" to the phone, never freezes it).
- Policy question: no (the draft's rule 10 is festy's `isFresh` for my own node).
- Fix: in `myFixTimeMs` `.packet`, when `gpsTimestampMs > 0` return the stamp if `<= upper`, else nil (never fall through to `checkedFixTimeMs`). Keep the no-stamp path as is.
- Regression test: `NodePositionTrustTests`: `.packet`, `gps = now + 2 min`, `fix = now - 1 s`, `arrival = now` → `myFixTimeMs` nil; selector test like `testRule04AnOldGpsStampOnALivePacketKeepsThePhone` with the future stamp → stays `.phone`.

### RV-3 should-fix, policy question for Natan: crew markers show a live packet with a genuinely old GPS stamp as "now" at a stale position (the handoff's challenge; also P2E-D1 (b))
- Where: `Sources/MeshKit/Location/NodePosition.swift:100-105` (`checkedFixTimeMs`, `.packet`: a GPS stamp below `arrival - 15 min` is implausible, then `fixTimeMs` (the send time) is taken, else arrival).
- Scenario: a crew member's radio lost lock indoors two hours ago and still broadcasts its last fix every 120 s with a correct send time (rule 17 or GPS set its clock) and the two-hour-old `timestamp`. festy's map (Task 2 item 4 uses this helper) labels the marker "just now" at the outdoor position; after a replay (`positions(replayCurrent: true)`) the same position reads "last seen 2 h ago" because `.replayed` has no lower bound (P2E-D1 (b)). Rule 15's goal ("nobody mistakes it for a live one") is missed exactly in the one realistic case. Not a regression: festy's `MeshFixTime.resolve` clamps the same way today.
- Confirmed: code read; `testRule10MyOwnLivePacketWithAnOldGpsStampIsNotFresh` asserts "crew markers keep the clamp".
- Policy question: yes. The 15 min lower bound exists for a sender clock that is *slow*; with rule 17 on every festy radio and GPS time on any radio with lock, a plausible-but-old GPS stamp is far more likely genuine age than a slow clock. Recommended: for `.packet`, trust a GPS stamp older than the lower bound when it is above a sanity epoch (for example 2024-01-01, or the oldest firmware build the crew channel allows); keep the clamp for `fixTimeMs` (the send time can be a slow clock). That makes `checkedFixTimeMs` agree with `myFixTimeMs` and with the replayed reading, and closes P2E-D1 (b). Alternative: keep as is and record it as the known limitation for the phone tests (the hub's current position).
- Fix (if yes): one branch in `checkedFixTimeMs` `.packet` plus a static `stampSanityEpochMs`.
- Regression test: `.packet`, `gps = now - 2 h`, `fix = now - 1 s` → `checkedFixTimeMs == now - 2 h`; `gps = 2000-01-01` → clamp as today.

### RV-4 minor: the owed clock write is dropped for the link when its retry meets a restart hold (P2E-D1 (d))
- Where: `Sources/MeshKit/Session/Session.swift:882` (`if !isRetry, ... nodeRestarting`), `:917` (`isRetry: true`).
- Scenario: the handshake's write is refused `notReady` by the connect guard's re-read, is owed, and the retry after `handleConfigComplete` lands after a commit set a restart hold (`holdsNodeOnWrite`, `:1744`): `nodeRestarting` with `isRetry` true falls to the log line, `radioClockEpoch == linkEpoch`, so this link never sets the clock (the next link does). Needs a re-read and a commit to overlap, as P2E-D1 says.
- Confirmed: code read, not traced in a test. Agree minor.
- Fix: drop the `!isRetry` condition. The owed path is already bounded by `epoch == linkEpoch` and each `nodeRestarting` waits for the hold's end before one more try, so it cannot spin; `isRetry` can then go.
- Regression test: `SessionRadioClockTests`: refuse the first write `notReady` (re-read), set an untimed hold before the retry, release it → exactly one `set_time_only`.

### RV-5 minor: a shown fix with `fixTimeMs == 0` reads "last seen 1970"
- Where: `Sources/MeshKit/Location/LocationPolicy.swift:122` (`nowMs - fix.fixTimeMs > lastSeenAfterMs` with no `> 0` guard); demo `App/Model/MeshRuntime+Events.swift:767` still guards `.live` for `fixTimeMs > 0 ? ... : "unknown"`, which the state now pre-empts.
- Scenario: a host `LocationSource` that yields a fix without a time (the `LocationFix.fixTimeMs` doc allows "the receive time when the source had no better", so 0 is outside the contract, but nothing enforces it). The demo's two providers always set it; festy's `LocationManager` wrapper is new code in Task 2.
- Confirmed: plausible, not traced to a real provider.
- Policy question: no.
- Fix: `fixState` returns `.live`/`.aging` by source when `fix.fixTimeMs <= 0` (age unknown), or document "never 0" on `LocationSource.fixes()` and drop the demo guard. The first is safer for Task 2.
- Regression test: `LocationPolicyTests`: `fixTimeMs: 0`, same source → `.live`.

### RV-6 minor (demo only): "my location" goes blank on every selector rebuild
- Where: `App/Model/MeshRuntime+Events.swift:625-626` (`shownFix = nil; model.myLocation = nil` in `restartLocation()`), called from a new pairing context (:83), pairing failed (:142), unpair and context drop (`MeshRuntime.swift:234, 331, 351`).
- Scenario: the dot disappears until the phone's first fix after a re-pair, an unpair or a failed pairing. Rule 12 is about source switches inside one selector, which the selector gets right; this is the demo's rebuild, so it is not festy's problem and the P2E brief did not ask for it. Listed because the brief asks whether "my location" can go blank.
- Confirmed: code read.
- Fix (optional): keep the previous `shownFix` as `.aging` across the rebuild until the new selector's first value.
- Regression test: none needed for 0.5.0.

### RV-7 minor: doc comments that disagree with the code
- `Sources/MeshKit/Location/LocationSource.swift:16`: `accuracyM` "(the node does not report it)"; `NodeLocationSource.swift:80` fills it from `coarseAccuracyM` since 0.4.0, and the 0.5.0 notes tell festy to publish it.
- `Sources/MeshKit/Location/LocationPolicy.swift:41-42`: `Inputs.nodeFix` "trusted per rule 10 (`NodePosition.checkedFixTimeMs(nowMs:)`)"; the source that fills it uses `myFixTimeMs(nowMs:)` (`NodeLocationSource.swift:74`), which is stricter (10 min own-seed rule, old own stamp decides).
- `Sources/MeshKit/Location/LocationPolicy.swift:4`: "rules 1-15" is right for the type, but rule 17 lives in `Session`; a pointer there would save the next reader a search.
- Confirmed: code read. Fix: three comment edits. No test.

### RV-8 minor, policy/doc question: rules 10 and 17 are host behaviours not in `spec/PROTOCOL.md`
- `spec/PROTOCOL.md` has no mention of `set_time_only`, the clock write, or position-stamp trust (grep). An Android client that skips rule 17 leaves its radio's clock wrong, which rule 10 on every other phone then has to absorb. Agree with the handoff: a later release, before a second client exists; not for 0.5.0.

### RV-9 minor: P2E-D1 (c) and (e), agree as recorded
- (c) no deterministic test for "first write of a new link caught by a re-read": agree; `testAConfigurationRunOnConnectAndTheClockWriteBothComplete` and the owed-on-`notReady` branch cover the behaviour. Minor.
- (e) a clock write parked on the write lock across a link drop and reconnect may go out beside the new link's write: two harmless time sets; `send` re-checks `expectingNode` at the write, so a different node cannot receive it. Minor, not P2E. Whether `acquireWriteLock` releases on link reset is still unchecked (not in this diff).

## P2E handoff challenges, verdicts
- Crew markers clamp old GPS stamps: RV-3, should-fix as a policy question (recommend trusting an old stamp above a sanity epoch).
- Spec gap rules 10/17: RV-8, minor, later release.
- P2E-D1 (a) RV-2 should-fix; (b) closed by RV-3's fix if taken, else minor; (c) minor, agree; (d) RV-4 minor with a one-line fix; (e) minor, agree.

## Checked and fine
- Rules 1-9, 11-15 against the draft (`LocationPolicy.swift`): A-G in `unmet`, launch on the phone, 60 s hold phone→radio only with "no switch yet" settled, radio→phone at once, no connect grace, 5 min fresh, rule 6 by bits ≥ 19 when present else `accuracyM` ≤ 60 (nil and negative pass, NaN fails), G skipped only when `phoneDenied`, 15 s re-check, aging/last-seen states. One test per rule exists and names it.
- Rule 10 split as the handoff says: `checkedFixTimeMs` (crew, NodeDB copies keep any age, never the arrival), `myFixTimeMs` (own seed ≤ 10 min, own old GPS stamp decides alone, own stamp-less packet nil). `NodeLocationSource` dedupes by the rule 10 time, so a radio repeating its last fix cannot refresh E; the fix ages out through the 15 s timer and the phone takes over (`testRule04AnOldGpsStampOnALivePacketKeepsThePhone`, `testRule11AStaleRadioFixIsNoticedOnTheTimer`).
- Selector state machine: `run` token guards every task after `stop()`; transitions are serialised on `LocationSerialQueue` and `applyDecision` loops until the policy and `currentActive` agree, so a flip during `stopPhone()` restarts the phone (the abandoned-switch case); the phone's GPS stops before `.node` is published and phone fixes are dropped as soon as the policy leaves the phone (`phoneAcceptToken`, `policy.source == .phone`); node fixes pass only while `policy.source == .node && currentActive == .node`; `start()` interrupted by `stop()` returns at the `run` check; setters during `start()` are harmless; the hold wake is armed only when A-G hold and only the hold keeps the phone, is deadline-matched in `holdEnded`, re-arms if it wakes early (`holdWakeMs` cleared first), and is cancelled in `stop()`. `shown` survives switches, is marked `.aging` on the decide that leaves a source and `.lastSeen` on the timer, and is cleared only by `stop()`.
- FR-7 replay: a stored `.packet` gets its arrival-time rule 10 reading as `fixTimeMs` before relabelling, so it is not "last seen" after a replay; `.nodeInfo` copies are untouched.
- Rule 17 ordering: `scheduleRadioClock` runs after `setState(.ready)` and `wakeSlotWaiters()` in `handleConfigComplete`, in its own task through the normal `send` (slot, write lock, `expectingNode`), once per `linkEpoch` (a re-read on the same link does not resend; `handleRebooted` bumps the epoch and does); refused by a hold or `notReady` it is owed and resumed from the hold's `didSet`, a timed hold's timer, or the next `handleConfigComplete`; `resetLinkState` drops the owed write and timer with the link; a failed send never touches the link. `wantAck: false`, `channel: 0`, to own node, as `NodeConfigExecutor` writes. Off unless `MeshClient` builds the session (see RV-1 for festy).
- FR-1: `hadLink` is set under the lock when a link comes up and only the first connect of a transport is bounded; `BLENodeDiscovery.config(firstPairing:)` already gave resumed and restored pairings `connectTimeoutMs: nil`, so the change only affects a first-pairing transport's reconnects, which now wait like every other reconnect. `MeshClient.reconnect()` and festy's `reconnect()` reuse the transport (stop/start the same session), so no new path hangs where it used to fail; a first pairing that never links keeps failing at 20 s with backoff, as before.
- FR-6: the event fires only when this read added a `.corrupt-` copy (set difference), once; `removeDeliveryFile` reuses the same listing.
- Demo wiring: `allowed` follows the preference without a rebuild (hold carried over), `crewMatch` follows `crewMatchHolds()` in `refreshStatus`, `phoneDenied` is pushed on change, `nodePaired` is `session != nil`; `setNavigating` is unused because the demo has no arrow or finder.
- 0.5.0 breaking list is complete against tag 0.4.0: the only removed or changed public symbols are `LocationSourceSelector.init` (`handoverDelayMs`) and `latest()`'s type; everything else is additive with defaults (`LocationFix.precisionBits`, `NodeLocationSource.init(clock:)`, `Session.init(setsRadioClock:)`, `LocationPolicy`, `LocationFixState`, `ShownLocationFix`, setters, `checkedFixTimeMs`, `myFixTimeMs`, tolerance statics, `SimulatedNode.radioClockSets`). No persisted format changed (`LocationFix`'s new optional key decodes as absent in an older build).

## Not checked
- Anything on hardware: whether firmware sends `Position.timestamp` on every own-position packet (RV-2 and item 1 rely on it; without it a radio that lost lock freezes "my location" on the send time, the pre-0.5.0 bug), whether it keeps the old stamp after losing lock, whether it accepts `set_time_only` from a local client, inside an open edit transaction, or while it has GPS time, and the 120 s own-position cadence (all on the handoff's UNVERIFIED list).
- Test bodies beyond the names and the four read (`LocationSourceSelectorTests:321-346`, `NodePositionTrustTests:103-130`, `IntegrationLocationTests:124-200`, `SessionRadioClockTests` names); the gate's result (not run here).
- `StatusSummary`, `LocationSourceText`, `PermissionPresentation` and the demo views (not in the diff).
- festy's `LocationManager` and `CrewModel` beyond the grep for MeshKit location types and `resolvedTimeMs` (`CrewModel.swift:786`).
- `Session.acquireWriteLock` behaviour across a link reset (P2E-D1 (e), outside this diff).
- `tools/ref_python`, `spec/vectors` (no spec change in P2E).
