# Brief: P3-14 phone logs, exit review fixes + N44

Agent: `meshkit-implementer`, Sonnet, effort medium (every item is bug or minor; each has its fix and test listed). Build folder: `.build-impl-1/` (checkpoint `.build-impl-1/checkpoint.md`).

## Context (read once)
- Plan: `docs/briefs/phase3-logs.md` (privacy rule, storage and limits). Exit review brief: `docs/briefs/phase3-logs-exit-review.md`.
- `decisions.md`: the P3-14 entry and N44.
- The code under `Sources/MeshKit/Diagnostics/`, the files below, and the tests in `Tests/MeshKitTests/Diagnostics/`.
- No spec sections (no wire change).

## Files you may create or edit
- `Sources/MeshKit/Diagnostics/*.swift` (any file there; new files there are fine)
- `Tests/MeshKitTests/Diagnostics/*.swift` (any file there; new files there are fine)
- `App/Model/AppServices.swift`, `App/Model/AppModel.swift`, `App/Model/MeshRuntime.swift`, `App/Model/MeshRuntime+Actions.swift`, `App/Model/MeshRuntime+Events.swift`
- `App/Views/LogsViews.swift`
- `App/Platform/DiagnosticsMirror.swift` (delete it; then run `xcodegen generate`)

Nothing else. If a fix needs another file (for example `Session.swift` or `NodeConfigExecutor.swift`), stop and report it as an open question.

## User decisions for this batch (2026-10-12)
- **Remove the `os.Logger` mirror entirely.** Logs live only in the app's own folder, so "Delete logs" removes everything and the footer "Logs stay on this phone until you share them" stays true. Delete `DiagnosticsMirror.swift` and its wiring. Remove the `mirror` sink from `DiagnosticLog` too unless something other than the app needs it; update the tests that use it.
- `tools/check.sh` now accepts skipped tests ("(with|and) 0 failures"). Put the benchmark back on `XCTSkip` (`DiagnosticBenchmarkTests.swift`; remove the "plain return" comment).

## Fixes (reviewer's findings, numbered as in the review)
**1. Bug: a planned node restart records an error and opens a "link_down" snapshot.** `Session.swift:527-528` notes `.linkDown` on any disconnect while `linkUp`; the level rule (`DiagnosticEvent.swift:159-162,179`) makes it an error, so every Apply, Restart and set up, or Fix GPS opens a 6-minute snapshot and pushes real incidents out of the newest 10.
Orchestrator's fix choice (no Session change): add a small MeshKit type (in `Diagnostics/`) that holds an "expected restart" window. The app opens it when a setup stage that can restart the node starts (`apply`, `restartAndSetUp`, `fixGps`; not `check`), and it closes at the first session `ready` after that stage's result, or 3 minutes after the result, whichever is first. While the window is open, Session's `.note(.linkDown)` maps to a new kind `.expectedNodeRestart(stage:)`, area `nodeConfig`, level info, which opens no snapshot. Every other error still opens one (a failed Apply still records its error `setupResult`). Wire it in `MeshRuntime` where setup stages start and end and where session events are mapped.
Test: unit tests for the window (open, close on ready, close on timeout, `check` does not open it), plus a mapper/`DiagnosticLog` test that a link-down inside the window opens no snapshot and is not level E, and one outside the window still does.

**2. Bug: a wall clock set back makes new snapshots disappear and can stop the rolling log for days.** `DiagnosticLog.swift:432-440` (`pruneSnapshots`), `:417-424`, `:513-516`, `:559-569`.
Fix: (a) `pruneSnapshots` never deletes the snapshot it has just written; it removes the oldest of the others by name. (b) In the 4 MB cap path every non-current segment is a candidate, oldest name first (not only names earlier than the current one). (c) `persist`/`saveSnapshot()` return nil if the write failed.
Test: `ManualClock` with 10 snapshots and a full rolling log; set the clock back 2 days, record an error and `saveSnapshot()`; expect both new snapshots listed and rolling writes resuming.

**3. Bug: "Delete logs" does not remove everything.** `LogsViews.swift:17-31,256-269,35-44`, `DiagnosticStore.swift:120-121,163-166`.
Fix: write exports into a dedicated folder (`tmp/meshkit-log-exports/`) and remove that folder in "Delete logs" and at launch. Make `FileDiagnosticStore.removeAll()` remove the whole folder's contents including hidden files (do not use `.skipsHiddenFiles` there); the folder is recreated with its protection and backup exclusion before the next write. Make sure the Share export cannot leave a file behind when the viewer goes away before the sheet shows.
Test: `FileDiagnosticStore`: a hidden file in the folder, `removeAll()`, the folder is empty and the next write works. App level: report what you checked by hand.

**4. Bug (low impact): `flush()` and `rollingEvents()` can return before in-flight writes land.** `DiagnosticLog.swift:457-464,579-583,395-401`.
Fix: end `flush()` and `rollingEvents()` with an empty `await withGate {}` (the gate is FIFO).
Test: an in-memory store whose `append` and `replace` block on a latch; start a timer batch, call `flush()`, assert `flush()` does not return before the latch is released.

**5. Minor: `DiagnosticLeakTests` would miss likely regressions.** `DiagnosticLeakTests.swift:12,121-134`.
Fix: add the decimal forms of `alexNum`, `boNum` and the own node number; use a marker of only `[a-z0-9]` (for example `zzmarkerq7x3`) inside each text; add the sanitised (`[a-z0-9_.]`, lowercase, separators to `_`) forms of the text needles. (The mirror is removed, so there is no mirror to scan.)

**6. Minor: `DiagnosticVersion.init(_ text: String)` is public.** `DiagnosticRedaction.swift:246-249`.
Fix: add `DiagnosticAppInfo.current()` in MeshKit (from `Bundle.main` and `ProcessInfo`), use it in `AppServices.swift` (`makeLog`), and make `DiagnosticVersion.init(String)` internal. Leave `DiagnosticCode`'s `init(from: Decoder)` as it is (reading logs back needs it).

**Minor items**
- a. (N44) Give the "rolling log full" warning its own kind `.rollingLogPaused`, area `app`, level warning, replacing the stand-in `.packetResult(packetId: 0, outcome: "log.rolling_full")` at `DiagnosticLog.swift:533-537`. It cannot reach the paused rolling log; that is accepted (the Logs view's dropped count covers it). Replace the always-true assertion at `DiagnosticLogTests.swift:316-317` with one that checks the event reaches an open snapshot.
- b. `AppModel.swift:242`: end the background task synchronously in the expiration handler (`MainActor.assumeIsolated { … }`), not through `Task { @MainActor … }`.
- c. `LogsViews.swift:249,193-197`: show the lines in a `LazyVStack` (one `Text` per line) instead of one large `Text` in a non-lazy `ScrollView`. Keep line selection or copy if it stays simple; otherwise report.
- d. `MeshRuntime+Events.swift:452-455`: `logLocationPermission()` must not create a `CLLocationManager` on every `refreshStatus()`; use the permission the location provider already reports, and log only on change.
- e. `DiagnosticLog.swift:601-614`: `deleteAll()` resets `written`, `writeFailures` and `rollingDropped`.
- f. `MeshRuntime+Events.swift:270`: the roster announce's `memberCount` must be the announce's own member count (nil if the update does not carry one), not `appState.memberLastHeard.count`.

**N44 (deferred finding, decisions.md)**
- Add kinds for SOS: started, sent, cancelled (never its text, nothing about its content beyond what the closed-type rule allows), and for leave crew. Hook them in `MeshRuntime+Actions.swift` (`sendSOS` at about line 405, `leaveCrew` at about line 70, and wherever SOS is started or cancelled).
- Log the early returns of `checkNode` (no PIN, nothing to check) and `runApply`'s missing-PIN return (`MeshRuntime+Actions.swift:243`), for example `.setupSkipped(stage:reason:)` with a `DiagnosticCode` literal, level info.
- Every new kind follows the rule at the top of `DiagnosticKind`: closed types only, no `String`, `Data`, coordinate or full node number. Add each new kind to the leak test's run where the SimRig can produce it, and to the format tests.

## Done when
- Every item above is fixed with its test, or reported as an open question with the reason.
- `tools/check.sh --quick Diagnostic` passes, then `tools/check.sh --quick` (all suites) passes (the quick gate uses `.build-check/`; nobody else runs it while you work). Iterate with `swift test --scratch-path .build-impl-1 --filter …`.
- `xcodegen generate` and the unsigned Simulator build from `CLAUDE.md` Commands (`-derivedDataPath .build-impl-1/xcode`) succeed with 0 warnings in `Sources/` and `App/`.
- Report: for each item, files changed, the test name, and whether you saw the test fail before the fix. Open questions are listed separately. Do not commit. Do not edit `plan.md`, `decisions.md`, `CLAUDE.md`, `tools/` or anything outside the list.

## Follow-up (after the first implementer's report)
Agent: `meshkit-implementer`, Sonnet, effort medium, build folder `.build-impl-1/`. Edit only `App/Views/StatusTab.swift` and delete `App/Model/LocationPermission.swift`.
1. SOS cancel: in `StatusTab.swift`, the SOS sheet's toolbar button (`Button(submitted ? "Close" : "Cancel") { dismiss() }`) calls the existing `model.sosCancelled()` before `dismiss()` when `!submitted` (Cancel), not on Close. Also when the sheet is swiped down before submitting, if that is simple (`onDisappear` with `!submitted`, guarding against a double record); otherwise report.
2. `App/Model/LocationPermission.swift` is unused after minor d: delete it, then run `xcodegen generate`.
Done when: the unsigned Simulator build (`-derivedDataPath .build-impl-1/xcode`) succeeds with 0 warnings in `App/`. Do not run `tools/check.sh` (the orchestrator runs the full gate next). Do not commit.
