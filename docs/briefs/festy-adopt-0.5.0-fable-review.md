# Fable review: festy Task 2 (festy adopts MeshKit 0.5.0)

Reviewed 2026-10-18 by Fable 5.1 (read-only) from `docs/archive/briefs/festy-adopt-0.5.0-fable-review-brief.md`. festy worktree
`/Users/natanzamanzadeh/festy_app/.claude/worktrees/festy-mesh-0-3-0-bump-69a89d`, branch `claude/festy-adopt-meshkit-050-23f14e`,
head `5c6650c`, diff `main..HEAD` (festy main `214e9e9`). MeshKit API read at tag `0.5.0` (`aa48162`).

## Verdict

No blocker. One should-fix (a policy question, not a code defect of this diff: the phone GPS stopped while the node feeds cannot be
relied on to restart from the background with When In Use, so "my location" can freeze in the background once the flag is on; gated
by the flag, default off). Four minors. The location wiring, `setsRadioClock: true`, the checked crew-marker times, "last seen", the
accuracy publish and the 0.4.0 changes are correct as read; `swift test --scratch-path .build-review`: 263 tests, 0 failures.

## Findings

### RV2-1 (should-fix, gated by the flag; policy question for Natan: YES) Background: phone GPS off while the node feeds may not come back until the app is in the foreground
- Files: `App/CrewModel.swift:807` (`setPhoneGPS`), `App/LocationManager.swift:34` (`stop()`), `App/Mesh/MyLocationDirector.swift:93`.
- Scenario (flag `mesh.nodeIsPrimaryLocation` on): app goes to the background with the node feeding (rule 8 lifts: `navigatingInForeground`
  false, so the selector may switch to the node in the background too). The selector's phone source stops festy's `LocationManager`
  (`stopUpdatingLocation()`), which ends the location background mode's hold on the app. When the node's fix goes stale (rule 4), or the
  link drops (rule 5), the selector switches back and calls `locationManager.start()` from the background. With When In Use
  authorization, Core Location only continues updates that were started while the app was in use; a start from the background is
  not guaranteed to deliver. Result: "my location" (and `live/`) frozen on the node's last fix until the user opens the app. Same
  shape as festy main's director (not a regression of this diff); recorded by Task 2 as open item (a) in `plan.md` and the handoff.
- How confirmed: code read (`LocationManager`, `setPhoneGPS`, `LocationSourceSelector.switchToPhone`); the iOS behaviour is from Apple's
  Core Location docs and is UNVERIFIED on hardware (hardware check B is exactly this).
- Fix (choose one; policy): (i) while `isForeground == false`, do not stop Core Location when the node feeds; drop to
  `kCLLocationAccuracyThreeKilometers` with a large distance filter instead (keeps the app's location session alive; most of the
  battery saving stays), restore accuracy on `setPhoneGPS(true)`; (ii) `CLBackgroundActivitySession` (iOS 17) held while the mesh runs;
  (iii) accept and keep the flag off until check B says otherwise. Recommendation: (i), it is ~10 lines in `LocationManager`/`CrewModel`
  and needs no new entitlement.
- Regression test: none possible in FestyCore; hardware check B step: flag on, node ready, background the app, let the node lose its
  fix (or power it off) for 6 min, confirm `live/` and the phone's `my location source=phone` log line resume without foregrounding.

### RV2-2 (minor; policy question: no) The `allowed` input is read once, when the selector is built
- File: `App/Mesh/MyLocationDirector.swift:110` (`allowed: Self.flagOn`); no `setAllowed` call anywhere in festy.
- Scenario: the flag changes while a session exists → the selector keeps the old value until the next session (pair, unpair,
  relaunch). Judgement on Task 2's deferral: NOT a real bug today. There is no toggle in the app: the only writers are the DEBUG launch
  argument `-meshNodePrimary` (fixed for the run) and an external `defaults write` (takes effect at the next launch, which rebuilds the
  selector). It becomes a should-fix the moment a UI toggle lands.
- How confirmed: grep of the repo for `nodeIsPrimaryLocation`/`flagKey` (only `MyLocationDirector` reads it; no Settings.bundle).
- Fix (when the toggle comes, or now for safety): a `var allowed: Bool { didSet { push { await $0.setAllowed(value) } } }` on the director
  fed by the toggle, or observe `UserDefaults.didChangeNotification` and push when `flagOn` changes.
- Regression test: with a toggle, a FestyCore-free check is a `-mockMesh` run flipping the default mid-run and reading
  `my location source=` in the diagnostics log.

### RV2-3 (minor; policy question: no) Phone fixes bypass the selector on the way to `publish`
- File: `App/CrewModel.swift:198` (`locationManager.onFix` → `publish(fix)` unconditionally, then `director.phoneFix`).
- Scenario: the selector decides what feeds "my location", but festy still publishes every Core Location fix itself. While the node
  feeds, the phone GPS is stopped, so in practice only a fix Core Location had already queued when `stopUpdatingLocation()` ran can
  slip through; it overwrites `myLocation`/`live/` with the phone's fix until the node's next one (≤ 120 s). Rule 13 holds for the GPS
  hardware, not strictly for what is published. Pre-existing shape (festy main did the same); cosmetic flicker at most.
- How confirmed: code read (`publish`, `PhoneLocationAdapter.deliver`, `PhoneLocationSource.forward`).
- Fix: in `onFix`, publish only when `mesh?.myLocationSource != .node` (or route the phone's publish through the selector's
  `myLocation()` stream and keep `onFix` for speed/course only).
- Regression test: FestyCore cannot see it; a `-mockMesh -meshNodePrimary` run should show no `src: phone` write after `source=node`.

### RV2-4 (minor; policy question: no) Rule 15 label for my own location is on the status row only
- File: `App/Mesh/Views/MeshStatusRow.swift:30`; `App/CrewMapView.swift:136` draws me from `model.myLocation` with no age label.
- Scenario: my shown fix goes `.lastSeen` (phone denied and the node stale for 15 min): the Mesh sheet's status row says "last seen
  14:05"; the map's "me" dot (MapKit's or the node dot) carries no label. Never blank, so rule 12/15's hard requirement holds; the
  "label it plainly" part is met only inside the Mesh sheet. Crew markers are fine (roster and user card say "Last seen <time>",
  map marker grey, never hidden before the 24 h cap).
- How confirmed: code read (`CrewMapView.snapshot`, `Markers.swift`, `RosterView.statusText`).
- Fix: optional; a caption under the locate button or on the "me" dot when `mesh?.myShownFix?.state == .lastSeen`.
- Regression test: n/a (view).

### RV2-5 (minor, docs) Two plan lines describe the old behaviour
- File: `docs/mesh-integration-plan.md:96` ("never trust a NodeDB-dump position older than 10 min": now every NodeDB position with a
  checked time is kept, rule 15) and `:122` ("`myLocation` (synthesized `CLLocation`, accuracy −1)": now the coarse accuracy or the
  estimate). Phase-history lines, but a reader of the Code map will be misled.
- Fix: one clause each, pointing at the 0.5.0 entry.

## Checked and fine

1. Location wiring. A new `LocationSourceSelector` per session: `MeshRuntime.context.didSet` fires `onSessionChanged` synchronously on
   every identity change (nil→ctx, ctx→nil, ctx→ctx2 via unpair+pair), before the new session starts and before the old one stops;
   `MyLocationDirector.sessionChanged` retires the old one (generation bump, tasks cancelled, adapter detached first, `stop()` in the
   background) and turns the phone GPS on before building the next (rule 2). Setters: `navigating` (from `navigationChanged`,
   `setForeground`, deleted-pin path), `phoneDenied` (from `onAuthorizationChange`), `crewMatch` (observation of `runtime.crewMatch`,
   coalesced correctly) all pushed in order through `inputTail`; values at build time are read synchronously right before
   `self.selector = selector`, so a push can neither be lost nor reach the wrong selector; `nodePaired: true` is right because a selector
   exists only with a session. The selector tolerates setters before `start()` and a `stop()` during `start()` (checked in
   `LocationSourceSelector`: `started`/`run` guards). `init`'s `didSet`s do not fire (Swift), harmless.
2. Phone `LocationSource` contract: `PhoneLocationAdapter.deliver` builds `.phone`, no `nodeNum`, `accuracyM` nil when CL says invalid,
   `fixTimeMs` via `PhoneFixFields.fixTimeMs` (never ≤ 0; tested). Detach is synchronous before the async stop; a late `start/stop`
   from a retired selector is a no-op; `setRunning` also checks the generation.
3. "My location" never blank: `myLocation` is never cleared on a switch, pairing, unpairing, failed pairing, crew switch (session kept),
   or runtime teardown (`director.stop()` then `setPhoneGPS(true)`). Node fixes come from `myLocation()` filtered to `.node`, so
   the de-dup and rule 10 (`myFixTimeMs`) are MeshKit's.
4. `setsRadioClock: true` on the only `Session(` festy builds (`App/Mesh/MeshRuntime.swift:285`); the mock uses the same `startContext`.
5. Crew markers: `record` uses `checkedFixTimeMs(nowMs:)` at arrival into `MeshFix.checkedTimeMs`; `resolvedTimeMs` prefers it (tested);
   positions MeshKit cannot date are skipped and an older fix stays (`MeshFixRecording`, tested); NodeDB positions no longer dropped for
   age; `LastSeen.applies` after 15 min, constant pinned by a test; `LocationMerge.maxAgeMs` 24 h is the only cap; `MarkerState.stale`
   draws grey, never hides. `publishNodeFix` uses `MeshAccuracy.forNodeFix` (coarse accuracy else estimate, never -1; tested).
6. 0.4.0: `.record(DeliveryRecord)` matched (`incomingEvent` routed; outbound/incomingText ignored as before); `events()`,
   `sessionEvents()`, `statusChanges()`, `positions()` all awaited before `session.start()`; `lastConnectError()` replaces
   `ProbingTransport`. Crew epoch and `noCrew` (FR-4) do not apply: festy keeps its own synchronous `adoptInvite` → `detachCrew` /
   `attachCurrentCrew` (D1), old delivery file removed, crew tasks cancelled. Pairing storage: `FilePairingStateStore` on
   `app-state.json`; the only other writer is `MockMeshWorld.makeServices` (DEBUG), same store type, awaited before `MeshRuntime` is
   created, so never two live writers; festy read nothing but the five pairing keys (the mock's old `simulated: true` key is read
   nowhere); festy's 0.3.0 file is `AppState` version 1 = `PairingState.currentVersion`, unknown keys ignored, so it loads.
7. Lifecycle: every new `Session` gets a fresh transport from discovery (`pair`, `resumePairing`); `reconnect()` stops and starts the
   same session on its transport (FR2 is about rebuilds, so not violated); `stopContext` cancels `tasks` and `crewTasks`, stops guard,
   engine, session; director tasks cancelled in `retire`, read loops end on cancellation (AsyncStream honours it) and unsubscribe. No
   retain cycle: `onSessionChanged`, adapter and task closures capture `self` weakly; the selector (and through it the session) is held
   only until its `stop()` completes. `failPairing` and `resumePairing` ownership re-checks after awaits are right.
8. D3 (own seed) checked against Session 0.5.0: handshake completion sets `mySummary`, then emits my NodeDB position as `.position`
   (`Session.swift:826`), so `NodeLocationSource` accepts it when already subscribed; when the selector subscribes later than the
   handshake, `positions(replayCurrent: true)` replays it. Both paths apply `myFixTimeMs` (10 min own-seed bound). Not a harmless
   guard only: the replay covers the race between the selector's async build and a fast handshake.
9. Availability: `Session.events()` yields the current state first and `Session.stop()` does not finish its fan-outs, so the
   selector learns "connected" across `reconnect()` and whenever it subscribes.
10. Tests: new pure helpers each have tests asserting the stated rule (`PhoneFixFields`, `MeshAccuracy.forNodeFix`, `MeshFixRecording`,
    `LastSeen`, `MeshFix.checkedTimeMs` codable + `resolvedTimeMs`, old mesh fix kept until the cap). Deleted `MyLocationPolicy`/
    `MeshSeedPolicy` tests are replaced by MeshKit's policy tests; nothing in FestyCore still depends on either.

## Not checked

- The App-target wiring (`MyLocationDirector`, `PhoneLocationAdapter`, `MeshRuntime`) has no tests (festy's gate is FestyCore `swift test`);
  the only run recorded by Task 2 is `-mock -mockCrew -mockMesh` (ready mesh). Recommend, before Task 3: a `-mock -mockCrew -mockMesh
  -meshNodePrimary` run and `my location source=node` in the diagnostics log (checks the selector's switch end to end; the mock node
  must send a stamped own position for it to pass).
- xcodebuild not run here (brief); Task 2 reports BUILD SUCCEEDED with 0 warnings.
- Anything on hardware: radio clock write, BLE restore through MeshKit's discovery, background behaviour (RV2-1), own-position cadence.
- `MockMeshWorld` internals beyond the pairing-state write.
