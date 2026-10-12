# Brief B: P3-14 logs, App part

Agent: `meshkit-implementer`, Sonnet, effort medium (glue and UI; the logic and the privacy rules live in MeshKit). Build folder `.build-impl-2`, checkpoint `.build-impl-2/checkpoint.md`. Do not commit. Runs after Brief A, whose MeshKit work is in the working tree, uncommitted; its implementer's API notes are pasted at the end of this brief (check them against `git diff -- Sources/MeshKit`).

## Read first
- `docs/briefs/phase3-logs.md` (the plan; its privacy rules apply to the App too: the App never builds an event from a `String` it got from MeshKit, a node, a peer or the user).
- `CLAUDE.md` Conventions (the app uses only MeshKit's public API).
- `git diff --stat` then `git diff -- Sources/MeshKit/Diagnostics Sources/MeshKit/Session/SessionTypes.swift`.

## Files you may edit or create
`App/Platform/AppStorage.swift`, `App/Model/AppServices.swift`, `App/Model/MeshRuntime.swift`, `App/Model/MeshRuntime+Events.swift`, `App/Model/MeshRuntime+Actions.swift`, `App/Model/AppModel.swift`, `App/Model/AppModelTypes.swift`, `App/MeshKitDemoApp.swift`, `App/Views/RootView.swift`, `App/Views/StatusTab.swift`, `App/Views/Common.swift`, `App/Views/Crew/InviteReveal.swift` (only to move `ActivitySheet` to `Common.swift`), `App/Views/DebugPanel.swift`, `App/Debug/*` (only if the Simulator check needs it); new files `App/Platform/DiagnosticsMirror.swift` and `App/Views/LogsViews.swift`. Nothing in `Sources/` or `Tests/`: if MeshKit needs a change, stop and report it.

## Work items

### 1. Folder and recorder
- `AppStorage`: a logs folder next to the data folder (`MeshKitDemo-Logs`, `MeshKitDemo-Simulated-Logs`), prepared like `prepare()` (`0700`, protection `completeUntilFirstUserAuthentication`, excluded from backup). `wipe()` (leave crew) does NOT touch it; `-SimReset` wipes the simulated logs folder too (`AppServices.makeSimulated`).
- Create one `DiagnosticLog` per app run in `AppServices` (real and simulated), on `FileDiagnosticStore`, with the services' clock, and add it to `MeshRuntime.Services`. Record the app launch event (version, build, OS version) first.
- `App/Platform/DiagnosticsMirror.swift`: the mirror sink: `os.Logger(subsystem: "com.natanzaman.meshkitdemo", category: <area>)`, the formatted line with `privacy: .public` (it is already redacted), `.error` for error level, `.info` otherwise.
- `flush()` when the scene goes to the background (`RootView` `scenePhase`) and before the runtime stops.

### 2. Hook points (map through MeshKit's mapper; never build a field from a `String`)
- `MeshRuntime+Events.swift`: `handle(_ event: SessionEvent, ...)` (all cases through the mapper, including the new `.note`), `handle(_ update: DeliveryUpdate, ...)`, `handle(senderEvent:)`, `handle(executorStatus:)`, `handle(guardEvent:)`, `failPairing` (pairing failed, with the code), `applyLocationPermission` (permission state).
- `MeshRuntime.swift`: `pair(_:name:)` (pairing started; do NOT log the name or the peripheral id), the Bluetooth state change (about line 472), `persistState()` and every other load or save `catch` that today drops or shows an error (storage event with the file kind and the code).
- `MeshRuntime+Actions.swift`: `checkNode`, `applyNode`, `applyUnconfirmedNode`, restart and set up, Fix GPS, leave crew, SOS (state only: started, sent, cancelled; never its text): start and result.
- `RootView` scene phase: scene phase event.

### 3. Status tab: Logs section (`App/Views/LogsViews.swift`, linked from `StatusTab`)
A section "Logs" after "Stored on this phone", before SOS:
- Button "Save snapshot now" (records the manual event and calls `saveSnapshot()`; a short confirmation line "Snapshot saved" for 3 s).
- NavigationLink "Error snapshots (N)" -> a list, newest first: local date and time, trigger code, event count, "incomplete" when so. Tap -> the snapshot's lines (`DiagnosticFormat.line`), monospaced, small, selectable, newest at the bottom, with a Share toolbar button.
- NavigationLink "Last 48 hours" -> the same viewer over the rolling log (load lazily; show at most the newest 2000 lines with a note if there are more), with a Share button that exports the whole 48 h.
- Button "Delete logs" (destructive, confirmation dialog "Delete all logs and snapshots on this phone?"), then records the deleted event in the new log.
- Footnote: "Logs stay on this phone until you share them. They never hold message text, keys, PINs or locations." When write failures or drops are non-zero, a second footnote with the counts.
- Share: export to a temporary file (`FileManager.default.temporaryDirectory`, name `meshkit-log-<yyyyMMdd-HHmm>.jsonl`), present `ActivitySheet` (moved from `InviteReveal.swift` to `Common.swift`, unchanged), delete the temporary file when the sheet finishes, and record the shared event (what was shared: snapshot or 48 h; never a recipient).

### 4. Debug panel
In `DebugPanel` (DEBUG, simulated only): a button "Record a test error" that records an error-level event with code `debug.test_error`, so the Simulator can show a snapshot.

## Done when
- `xcodegen generate` (new files), then a zero-warning build: `xcodebuild -project MeshKitDemo.xcodeproj -scheme MeshKitDemo -destination 'generic/platform=iOS Simulator' -derivedDataPath .build-impl-2 CODE_SIGNING_ALLOWED=NO build`; `swift build --build-path .build-impl-2` still clean.
- Report: each item, every file changed, every hook point you added (file and function), anything skipped, open questions. Do not decide what this brief leaves open.

## MeshKit API (from Brief A's report)
- Event model: `DiagnosticKind` (typed enum; cases in `DiagnosticEvent.swift`; computed `.level`, `.area`, `.name`, `.fields`, `.triggerCode`), `DiagnosticEvent` (`seq`, `wallMs`, `monoMs`, `launch`, `level`, `area`, `kind`), enums `DiagnosticLevel`, `DiagnosticArea`, `DiagnosticScenePhase`, `DiagnosticLocationPermission`, `DiagnosticLinkState`, `DiagnosticDirection`, `DiagnosticSetupStage`, `DiagnosticStorageFile`, `DiagnosticStorageOperation`.
- Redaction: `NodeTag(UInt32)`, `DiagnosticMsgId(UInt64)`, `DiagnosticCode` (from a `StaticString` literal, or `DiagnosticCode(describing: Error)`; `DiagnosticCode.isValid(_:)`), `DiagnosticVersion(String)` (app and OS version only).
- Mapper: `DiagnosticMapper.kinds(for:)` for `SessionEvent`, `DeliveryUpdate` (`previous:`, `memberCount:`), `PacketSenderEvent`, `NodeConfigGuardEvent`; `kind(for: NodeConfigStatus)`, `outboundKind`, `code(for: DeliveryFailure)`, `code(for: PacketOutcome)`, `dropCode`, `linkState`. The mapper is stateless: for `DeliveryUpdate` keep one `DiagnosticOutboundTracker(capacity:)` in the runtime and call its `mutating kinds(for:memberCount:)`, so only real state changes are logged.
- Session: `SessionEvent.note(SessionNote)` (`SessionNote(code:node:error:)`, `SessionNote.Code`).
- Recorder: `public actor DiagnosticLog(store:clock:monotonicMs:config:appInfo:timeZone:mirror:launchId:)`; `nonisolated record(_ kind)` and `record(_ kinds:)`; `launchId`; `static continuousMonotonicMs()`; async `flush()`, `saveSnapshot() -> DiagnosticSnapshotInfo?`, `deleteAll()`, `counters()`, `snapshots()` (newest first), `events(inSnapshot:) -> DiagnosticReadResult?`, `rollingEvents(limit:)`, `export(_ source: .rolling | .snapshot(id), to: URL) throws -> DiagnosticExportResult`. Types `DiagnosticLogConfig`, `DiagnosticAppInfo`, `DiagnosticSnapshotInfo` (id, wallMs, trigger, eventCount, complete), `DiagnosticReadResult` (events, skippedLines), `DiagnosticCounters` (written, dropped, writeFailures), `DiagnosticExportSource`, `DiagnosticExportResult`.
- Stores: protocol `DiagnosticStore`, `FileDiagnosticStore(directory:)`, `InMemoryDiagnosticStore`, `DiagnosticFileInfo`, `DiagnosticStoreError`.
- Format: `DiagnosticFormat.line(_:timeZone:)`, `DiagnosticFormat.letter(_:)`.
- `DiagnosticKind` has a receipts-envelope case that no MeshKit event feeds. Do not record it and do not invent a source for it.
- A parallel MeshKit fix (snapshot cap, rolling cap) changes `DiagnosticLog.swift` internals only; the API above does not change.
