# Brief: P3-17 follow-up, App part (read-receipt toggle, known members, review fixes, failure cards)

Agent: `meshkit-implementer`, Sonnet, effort medium (UI and glue; the state logic is in MeshKit). Build folder `.build-impl-2`, checkpoint `.build-impl-2/checkpoint.md`. Do not commit. Runs after the MeshKit part (`docs/briefs/phase3-chat-ui-followup-meshkit.md`), which is in the working tree, uncommitted. Read its implementer's API notes in the "MeshKit API" section below.

## Read first
- `CLAUDE.md` (conventions; the app uses only MeshKit's public API; logic that can be tested lives in MeshKit).
- `decisions.md` P3-16 (card style) and P3-17 (the 2026-10-12 entries: toggle, known crew members, failure cards).
- `git diff -- Sources/MeshKit` for the new MeshKit API.

## Files you may edit
`App/Model/AppModel.swift`, `App/Model/MeshRuntime.swift`, `App/Model/MeshRuntime+Events.swift`, `App/Model/MeshRuntime+Actions.swift`, `App/Model/LaunchOptions.swift` and `App/Debug/*` (only if a Simulator check needs it), `App/Views/TextsTab.swift`, `App/Views/Texts/*`, `App/Views/Crew/CrewTab.swift`, `CrewSection.swift`, `NodeSection.swift`, `App/Views/DebugPanel.swift`. Nothing in `Sources/` or `Tests/`: if MeshKit needs a change, stop and report it.

## Work items

### 1. Read-receipt toggle (decisions.md P3-17, 2026-10-12)
- A `Toggle("Read receipts", ...)` in the Crew tab's Crew section, shown while a crew exists, with one footnote line under it: "Crew members can see when you read a text."
- Backed by `AppState.sendReadReceipts` (persisted). On change: save the state, update the model, and tell the engine (the MeshKit setter). When the engine is created or restarted (crew switch, relaunch), give it the stored value before it flushes anything.
- Texts still show as read on this phone when the toggle is off.

### 2. Finding 3 glue: mark read only when the engine took it
`MeshRuntime+Actions.swift` `markRead(fromNode:msgId:)` (about line 306) marks `AppState` before the engine. Call the engine's `markRead` first and mark `AppState` read only when it returns true (the engine returns true also when it sends nothing: old text, toggle off). Keep the main-actor ordering so a second call for the same row cannot queue twice.

### 3. Known crew members (finding 2)
- Handle the new member event: `appState.recordMember(...)`; persist when the node is new or its stored time moved by 60 s or more (not on every receipt).
- `timeline(nowMs:)` and `info(for:nowMs:)` (`MeshRuntime+Events.swift` about lines 316-330) use the MeshKit known-member helper (12 h window) instead of `crewRows(nowMs:)`. Names still come from `nameFor`.
- When the app switches or leaves a crew and rebuilds `AppState` (`MeshRuntime+Actions.swift` about line 101, where `incoming` is cleared), the member table starts empty for the new crew.

### 4. Texts tab minor findings
- m2 (`TextsTab.swift:73-74,94-99`): day separators use `bubbleTimeMs` (receive time) while rows are ordered by `sentAtMs`; a text the node held overnight gives "Yesterday / Today / Yesterday". Take the separator's day from the same key the rows are ordered by, so separators are monotonic. Keep the in-bubble time as it is (receive time for inbound, P3-17).
- m3 (`TextsTab.swift:131-142`): `visibleIds` is never pruned, and `onAppear` in a `LazyVStack` fires for prefetched rows; remove ids in `onDisappear` so only rows actually on screen are marked read when the scene/tab/info condition flips.

### 5. Failure blocks as P3-16 cards (decisions.md P3-16 style; user 2026-10-12)
Use `StatusCardView` with `StatusCards.card(for:tone:symbol:)` or `StatusCard(...)`; red (`.error`) outline for errors, not closable, no button:
- `NodeSection.swift:40` scan unavailable (`ExplanationView(explanation:)`).
- `CrewSection.swift:45` the Crew-section failure (`ExplanationView(explanation: failure)`).
- `CrewSection.swift:37` "Crew key lost" (`WarningCard`): title "Crew key lost", bullet "This phone no longer has the invite. Join again with the invite link or QR code."
Leave the Texts send problem, the Status tab blocks and the SOS block as they are.
- Add the three cards to the card list in `DebugPanel.swift` so the Simulator can show them without a real failure.

### 6. Simulator support
If it is cheap, show in `DebugPanel` (DEBUG only) the counts of the last receipts envelope the phone wrote (receipts / reads), from what the simulated node already sees; if that needs a MeshKit change, skip it and say so.

## Done when
- `xcodegen generate` (only if files were added), then a zero-warning build: `xcodebuild -project MeshKitDemo.xcodeproj -scheme MeshKitDemo -destination 'generic/platform=iOS Simulator' -derivedDataPath .build-impl-2 CODE_SIGNING_ALLOWED=NO build`; `swift build --build-path .build-impl-2` still clean.
- Report: each item, every file changed, anything skipped, open questions. Do not decide what this brief leaves open.

## MeshKit API
From the MeshKit implementer's report (verify against `git diff -- Sources/MeshKit`):
- `DeliveryEngine.markRead(...) -> Bool` (`@discardableResult`): false when the engine is stopped or its store is not loaded. `markReadOutcome(...)` exists for the CLI; the App uses `markRead`.
- `DeliveryEngine.setSendsReads(_:)`: call it at start (before the first flush) and on every toggle change.
- `DeliveryUpdate.memberHeard(node:atMs:)`: new case; the exhaustive `DeliveryUpdate` switch in `MeshRuntime+Events.swift` needs it. Fires only for new accepted envelopes (not duplicates).
- `AppState.sendReadReceipts`, `memberLastHeard` (`private(set)`), `recordMember(node:atMs:) -> Bool`, `maxKnownMembers`; two new `AppState` init parameters.
- `ConversationTimeline.knownMembers(lastHeard:myNodeNum:nowMs:windowMs:)`, `knownMemberWindowMs`.
- `ConversationTimeline.info(...)` now takes `knownMembers: Set<UInt32>` instead of `crew: [CrewMemberRow]`; `items(... crewNodes:)` is unchanged (pass the known-member set).
- `MeshRuntime+Actions.swift:97` (`MeshRuntime.state(...)`) rebuilds `AppState` field by field: carry `sendReadReceipts` over, and pass `memberLastHeard: clearIncoming ? [:] : s.memberLastHeard`.
