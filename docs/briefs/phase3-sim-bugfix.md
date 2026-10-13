# Brief: Simulator pass bug fixes (2026-10-13)

Agent: `meshkit-implementer`, Sonnet, effort medium (both items are bugs, each with its fix and test listed). Build folder: `.build-impl-1/` (checkpoint `.build-impl-1/checkpoint.md`). HEAD ec9e594.

Found in the Simulator pass of 2026-10-13 (`-SimulatedNode -SimReset -SimQuickJoin 1 -SimAutoScript 1`).

## Context (read once)
- `Sources/MeshKit/Diagnostics/` (DiagnosticMapper, DiagnosticEvent level rule, DiagnosticFormat, ExpectedRestartWindow) and `Tests/MeshKitTests/Diagnostics/`.
- `App/Views/TextsTab.swift`, `App/Views/Texts/MessageBubble.swift`, `App/Views/Texts/InfoSlideContainer.swift`, `App/Views/LogsViews.swift`.
- No spec sections (no wire change).

## Files you may create or edit
- `Sources/MeshKit/Diagnostics/*.swift`
- `Tests/MeshKitTests/Diagnostics/*.swift`
- `App/Views/TextsTab.swift`, `App/Views/Texts/MessageBubble.swift`, `App/Views/Texts/InfoSlideContainer.swift`, `App/Views/LogsViews.swift`
- New: `Sources/MeshKit/AppSupport/AutoScrollGate.swift`, `Tests/MeshKitTests/AppSupport/AutoScrollGateTests.swift` (fix 2B).

Nothing else. If a fix needs another file, stop and report it as an open question.

## Fix 1. Bug: a planned restart still opens an error snapshot (`connect_failed`)
During Apply the node reboots; `Session` retries and notes `.connectFailed` (level error) for each failed reconnect, which opens a snapshot `incident-…-connect_failed` (seen in both fresh runs). `DiagnosticMapper.kinds(for:expectedRestart:)` (DiagnosticMapper.swift:36) rewrites only `.linkDown`.

Fix (orchestrator's choice):
- Inside an open window (`expectedRestart != nil`), `.linkDown` keeps mapping to `.expectedNodeRestart(stage:)` as now.
- The other session-note error codes (`.connectFailed`, `.handshakeTimeout`, `.wantConfigWriteFailed`, `.handshakeWithoutMyInfo`) map to a NEW kind `case sessionNoteDuringRestart(stage: DiagnosticSetupStage, code: SessionNote.Code, node: NodeTag?, error: DiagnosticCode?)`, level **warning** (not error, so no snapshot), same area as `.sessionNote`. Format: name = `code.rawValue` (like `.sessionNote`), fields = `stage=<stage>` then the same fields `.sessionNote` writes. So the line reads like the normal note but with `W` and `stage=apply`.
- Notes that are not errors are unchanged inside the window. Outside the window nothing changes.
- Update the level-rule doc comment and the comments in DiagnosticMapper and ExpectedRestartWindow ("every other error still opens a snapshot" is no longer true; a failed stage still records its error `setupResult`, which opens one).
- Add the new kind to every exhaustive switch (DiagnosticEvent area/level, DiagnosticFormat name/fields) and to the leak test's list of all kinds and the format test table.

Tests (in `ExpectedRestartWindowTests.swift`):
- Change `testALinkDownInsideTheWindowIsAnInfoKindOutsideItIsAnError`: `connectFailed` inside the window is now `.sessionNoteDuringRestart(stage: .apply, code: .connectFailed, …)` at level warning; outside it stays `.sessionNote` at error.
- New: each of the four codes inside the window is warning; outside, error.
- New: an Apply window with a link-down followed by 5 `connectFailed` notes and 1 `handshakeTimeout` opens NO snapshot and records no error event; after `end()` + `sessionReady()`, one `connectFailed` opens exactly one snapshot with trigger `connect_failed`.
- Format test row for the new kind, e.g. `(.sessionNoteDuringRestart(stage: .apply, code: .connectFailed, node: nil, error: DiagnosticCode("transport.connect_failed")), "link connect_failed stage=apply …", .warning, <area>)` — match the real `.sessionNote` field output.

## Fix 1b. Minor: a manual snapshot is listed under "Error snapshots"
`App/Views/LogsViews.swift:92` and `:191`: rename "Error snapshots" to "Snapshots" (link label and navigation title). The trigger shown per row already says `manual`.

## Fix 2. Bug: main-thread hang in the hidden Texts tab's LazyVStack
One-off: main thread at 100%, never drawing, SwiftUI looping in the Texts tab's LazyVStack while the user was on Status, ~10 s after an incoming text (sample `.build-orch/hang-2026-10-13-texts-lazyvstack.txt`, gitignored). Reviewer's diagnosis (meshkit-code-reviewer, Opus): the only app code in the loop is `BubbleRow .onAppear` → `TextsTab.rowAppeared` → `visibleIds.insert` → `@State` setter → async transaction → another layout pass → rows flip visible/invisible again. A `@State` `Set` write calls the setter even when nothing changes; `disappeared` writes for outbound rows too. Likely seed (inference): `proxy.scrollTo` with animation from `.onChange(of: items.last?.id)` while the tab is hidden. Amplifier: `TimelineView(.periodic(from: .now, by: 2))` gets a new start date on every body run.

Fixes, all in `TextsTab.swift` unless noted:
- **A (main).** Keep row visibility out of SwiftUI state: a small `@MainActor final class VisibleRows { var ids: Set<String> = [] }` held in `@State private var visible = VisibleRows()` (not observed), replacing `visibleIds`. `rowAppeared` inserts, `disappeared` removes, `markVisibleRead` reads it. Comment why (row callbacks run during layout; a state write there queues another layout).
- **B.** Scroll only when the user can see the list. `isShowing = selectedTab == .texts && scenePhase == .active`. On a new last id: if showing, animated `scrollTo(.bottom)` as now; else set `@State scrollPending = true` (written only from `onChange`, never from row callbacks). When `isShowing` becomes true and a scroll is pending: one `scrollTo` to the newest id, without animation. Put the decision in a pure MeshKit type `AutoScrollGate` in `Sources/MeshKit/AppSupport/AutoScrollGate.swift` (e.g. `mutating func lastIdChanged(_ id: String?, showing: Bool) -> String?` returns the id to scroll to now; `mutating func becameVisible(lastId: String?) -> String?` returns the id for the one deferred scroll), and test it in `Tests/MeshKitTests/AppSupport/AutoScrollGateTests.swift`: new id while hidden → nil; first `becameVisible` → exactly the newest id; second `becameVisible` → nil; new id while showing → that id at once; nil id → nil. Also `guard selectedTab == .texts` at the top of `jump(to:)`.
- **C.** Stable timeline start: `@State private var timelineStart = Date()`, `TimelineView(.periodic(from: timelineStart, by: 2))`.
- **D. Bug (read receipts for rows the user never saw; reviewer, inference).** Rows in the hidden tab still get `onAppear`, so the visible set can hold rows from the hidden layout, and `onChange(of: selectedTab)` → `markVisibleRead()` then marks them read and sends receipts. Fix: when the tab becomes visible, run `markVisibleRead()` one turn later (`Task { @MainActor in await Task.yield(); markVisibleRead() }`), after the deferred scroll of B has re-placed the rows, instead of synchronously. Keep the scene-phase and info-page-closed paths as they are unless the same reasoning applies; say what you chose.
- **E. DEBUG tripwire.** In `#if DEBUG` only: count row appear/disappear callbacks per second in `TextsTab`; above 200 in one second, `print("TextsTab: row callback storm, N/s")` once per second (no `assertionFailure`, no message text or ids in the print). This lets a Simulator run (`simctl launch --console`) show a loop that otherwise needs `sample`.

Not in scope (do not change): new `BubbleActions` closures every tick; auto-scroll to the bottom while the user reads older texts.

Tests: the hang itself cannot be unit-tested (MeshKit has no SwiftUI); `AutoScrollGateTests` covers B's policy. Add `AutoScrollGateTests` to the test filter below. After adding the new MeshKit file, the app picks it up through the package; no `xcodegen` needed unless the build says otherwise.

## Done when
- `swift build --build-tests --scratch-path .build-impl-1 -Xswiftc -warnings-as-errors` is clean, and `swift test --scratch-path .build-impl-1 -Xswiftc -warnings-as-errors --filter 'ExpectedRestartWindowTests|DiagnosticFormatTests|DiagnosticLeakTests|DiagnosticMapperTests|DiagnosticLogTests'` passes (add any new test class to the filter). Do not run `tools/check.sh` (it uses the orchestrator's build folder).
- The app builds for the Simulator (`xcodebuild … -derivedDataPath .build-impl-1/xcode CODE_SIGNING_ALLOWED=NO build` with the command from CLAUDE.md, zero warnings in the files you touched).
- Report: files changed, tests added, anything you could not do, open questions. Do not commit.
