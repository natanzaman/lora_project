# Brief: Texts "New messages" button, N42, N43 (2026-10-13)

Agent: `meshkit-implementer`, Sonnet, effort high (a new small state machine for scrolling). Build folder: `.build-impl-1/` (checkpoint `.build-impl-1/checkpoint.md`). HEAD: the commit that added this file.

## Context (read once)
- `decisions.md`: P3-17 (last part, "Auto-scroll decision (user, 2026-10-13)"), N42, N43.
- `docs/briefs/phase3-sim-bugfix.md` fix 2: a SwiftUI row callback (`onAppear`/`onDisappear`) must never write view state in a way that changes layout; that caused a main-thread hang on 2026-10-13.
- `App/Views/TextsTab.swift`, `Sources/MeshKit/AppSupport/AutoScrollGate.swift` and `Tests/MeshKitTests/AppSupport/AutoScrollGateTests.swift`.
- N42: `App/Views/Crew/NodeSection.swift` (`gpsRows`), `App/Model/MeshRuntime+Events.swift` (`refreshStatus`, ~line 369), `App/Model/MeshRuntime+Actions.swift` (Check node / Fix GPS), `Sources/MeshKit/AppSupport/NodeGpsState.swift` (`make`, `FixGpsGate`).
- N43: `Tests/MeshKitTests/NodeConfig/NodeConfigDiscardTests.swift:178` and its rig helpers.
- No spec sections (no wire change).

## Files you may create or edit
- `Sources/MeshKit/AppSupport/AutoScrollGate.swift` (replace it with the new policy below; rename the file and type if you like, e.g. `ChatScrollPolicy.swift`, and delete the old one), its test file in `Tests/MeshKitTests/AppSupport/`
- `App/Views/TextsTab.swift`
- `Sources/MeshKit/AppSupport/NodeGpsState.swift`, `Tests/MeshKitTests/AppSupport/NodeGpsState*Tests.swift` (whichever exists), `App/Model/MeshRuntime+Events.swift`, `App/Model/MeshRuntime+Actions.swift`, `App/Model/AppModel.swift`, `App/Views/Crew/NodeSection.swift`
- `Tests/MeshKitTests/NodeConfig/NodeConfigDiscardTests.swift` and the NodeConfig test helpers it uses
Nothing else. If a fix needs another file (for example production code in `Sources/MeshKit/NodeConfig/` for N43), stop and report it as an open question. If you rename or delete a file under `Sources/` or `Tests/`, that is fine (SwiftPM picks it up); do not touch the Xcode project.

## 1. "New messages" button (user decision, confirmed 2026-10-13)
Behaviour:
- A new inbound text while the user is **at the bottom** (and the list is showing): the list follows it (animated scroll to the bottom), as now.
- A new inbound text while the user is **not at the bottom**: no scroll. A "New messages" capsule button appears just above the composer (overlay on the list, bottom centre, `arrow.down` icon). Tapping it scrolls (animated) to the newest text and hides the button. It also hides when the user reaches the bottom by scrolling.
- The user's **own sent text** (the newest row is outbound and its id is new) always scrolls to the bottom and hides the button.
- Texts arriving while the tab is **hidden** (another tab, or app in the background): if the user left the list at the bottom, it shows the bottom (one unanimated scroll) when the tab shows again; otherwise the button is showing when they come back.
- **First appearance** of the list: start at the bottom (one unanimated scroll to the newest), whatever arrived before. (Today the first visit can open at the top.)
- Mark-read does not change: rows the user never scrolled to stay unread.

Policy in MeshKit, pure and `Sendable`/`Equatable` (replaces `AutoScrollGate`): it holds `atBottom` (starts true), `showing`, `newestId`, a pending follow-on-show flag and `buttonVisible`. Inputs, each returning what to do (`.none`, `.scroll(id, animated: Bool)`), with `buttonVisible` readable after each call:
- `newestChanged(id: String?, isOwn: Bool)`
- `showingChanged(Bool)`
- `atBottomChanged(Bool)` (hides the button when true)
- `buttonTapped()`
- `firstAppear()`
Tests for every bullet above, plus: nil id does nothing; the same id twice does nothing; an own send while hidden scrolls on show; button tapped with nothing new still scrolls to the newest; atBottom false then a new text then atBottom true hides the button without a scroll.

View wiring (TextsTab), with the hang in mind:
- "At bottom" comes from a 1-pt bottom sentinel after the `ForEach` inside the `LazyVStack` (`onAppear` = at bottom, `onDisappear` = not). The app targets iOS 17, so no `onScrollGeometryChange`.
- Hold the policy in an unobserved reference (like `VisibleRows`), and mirror ONLY `buttonVisible` into a `@State Bool`, written only when it actually changes. The button is an `.overlay` on the scroll view so its appearing never changes the list's layout.
- Sentinel callbacks while the tab is hidden must not show the button or scroll (the policy's `showing` covers it; make sure).
- `isOwn` = the newest row's direction is outbound.
- Keep the DEBUG row-callback storm print; count sentinel callbacks too.
- Accessibility: the button's label is "New messages, go to the newest".

## 2. N42 (minor, cosmetic)
During Check node the GPS line and the Fix GPS button disappear (`refreshConfig` puts the session into `.handshaking`, `nodeGpsModeRaw()` returns nil, so the state becomes `.unknown`), and the node card shrinks. Fix: while a Check node (or Fix GPS's check) re-reads a node that is not marked and not restarting, keep showing the last known GPS state and broadcast interval instead of `.unknown`; the Fix GPS button stays visible but disabled while the check runs (the gate's `busy`). Marked or restarting nodes keep the current rule (unknown; P3-18 exit review). Put the "hold the previous value while re-reading" decision in MeshKit (e.g. a `previous:` and `rereading:` input to `NodeGpsState.make`, or a small helper) with tests: re-reading with a previous state keeps it; re-reading and unsettled gives unknown; not re-reading and nil raw gives unknown.

## 3. N43 (test flake)
`NodeConfigDiscardTests.testLinkLossASecondAfterTheAnswerConfirms` failed once in six gate runs on 2026-10-12 (`reboots.count` 2 vs 1, `connectCount` 3 vs 2, lines 184-185). Suspected: timing under load around the 1 000 ms link-loss rule (spec 13.4). First run it 30 times in a loop (`swift test --scratch-path .build-impl-1 --filter NodeConfigDiscardTests/testLinkLossASecondAfterTheAnswerConfirms`, under `CHECK`-like load if you can: run two loops at once) and report how often it fails. Find where wall time or scheduling decides the outcome (`waitReal`, the discard helper's stepping, `restartAfterMs: 1200`) and drive it from the test clock. Do not change production code; if the cause is there, stop and report. After the fix, 30 runs again, 0 failures.

## Done when
- `swift build --build-tests --scratch-path .build-impl-1 -Xswiftc -warnings-as-errors` is clean.
- `swift test --scratch-path .build-impl-1 -Xswiftc -warnings-as-errors --filter '<your policy tests>|NodeGps|FixGps|NodeConfigDiscardTests'` passes.
- The app builds for the Simulator: `xcodebuild -project MeshKitDemo.xcodeproj -scheme MeshKitDemo -destination 'generic/platform=iOS Simulator' -derivedDataPath .build-impl-1/xcode CODE_SIGNING_ALLOWED=NO build`.
- Do not run `tools/check.sh`. Do not commit.
- Report: files changed, tests added (and which ran red before the fix), N43 failure counts before and after, anything you could not do, open questions.

## Exit review fixes (meshkit-code-reviewer, Opus, high; all confirmed by the orchestrator)
Same agent rules, same files plus `App/Model/MeshRuntime+Actions.swift`. Effort high (changes the scroll state machine). Each finding as the reviewer wrote it, shortened:

**R1. Bug: "at bottom" depends on LazyVStack's margin, because every programmatic scroll stops 8 pt short of the sentinel.** `scrollTo(id, anchor: .bottom)` aligns the last row; the sentinel sits one spacing (8 pt) below, so after a follow it may never `onAppear`; following then works for one text only, and on first appear the sentinel may never be realised (atBottom stays true, a scrolled-up user gets yanked). Fix: give the sentinel an id and make every `.scroll` from the policy go to it (`proxy.scrollTo(bottomId, anchor: .bottom)`); the policy may keep returning the newest id. DEBUG-print sentinel appear/disappear (no ids or text) so the Simulator run can see it.

**R2. Bug: a second text arriving during a follow animation shows the button and the list stops short.** The follow's own insertion pushes the sentinel out (`atBottomChanged(false)`) while the animation runs; text B then gets `.none` and the button. Fix: a `followInFlight` latch set when a follow or button scroll is issued while showing; while set, `atBottomChanged(false)` is ignored and a new text follows; it clears on `atBottomChanged(true)`. Test: `newestChanged("b")` → scroll; `atBottomChanged(false)`; `newestChanged("c", isOwn: false)` → `.scroll(c, animated: true)`, `buttonVisible == false`; same after `buttonTapped()`. Also: a hidden-then-shown transition or the user scrolling up after the latch cleared still behaves as before (test).

**R3. Bug (mark-read): on first appear the oldest rows are marked read and send receipts before the deferred scroll moves the list.** Fix (option a): a `settled` flag in `VisibleRows`, false until the first-appear scroll has run; while false, `rowAppeared` only records ids (no `markRead`) and `markVisibleRead` does nothing; after the first-appear scroll, `markVisibleReadNextTurn()`. Do not use `.defaultScrollAnchor`.

**R4. Minor/bug (N42): the held GPS state outlives a check that fails or is cancelled.** `checkNode` (`MeshRuntime+Actions.swift:178-223`) never calls `refreshStatus()` at the end. Fix: `await refreshStatus()` after `await syncMarks(ctx)` in `checkNode` (all exit paths that ran the check).

**R5. Minor (N43): the fix widens the margin; it does not make the test deterministic.** Fix as N43 prescribed if possible: after `startApply`, wait (real time, clock not moving) until the reboot answer has been processed (an executor status or watcher event, if observable from the test), then advance the test clock exactly 999 ms (must not confirm) and 1 000 ms (must confirm), with `restartAfterMs` scripted so the drop lands there; rename the test for what it checks. If nothing observable exists without production changes, keep the current change, rename the test to say 1.5 s, and report it.

**Minors to fix:**
- m1: `newestChanged(nil)` (conversation emptied, e.g. leave crew) clears `newestId` and `buttonVisible` and sets `atBottom = true` (test).
- m3: keyboard: when the composer gains focus and the policy says at bottom (before the keyboard shrinks the list), scroll to the bottom after the keyboard appears, so typing at the bottom keeps following. Put the decision in the policy (`composerFocused()`), test it; UNVERIFIED until the Simulator run.
- m4: the first-appear scroll re-reads the policy's newest id inside its task instead of capturing `items.last?.id` before the yield.
- m5: move the button into a small child view that takes a binding, so its show/hide invalidates only the overlay, not the `TimelineView` body.

Not fixing (note only): m2 ordering by `sentAtMs` (a future-dated inbound kept last, a held inbound sorted above newer rows).

Done when: as above (build clean, filtered tests incl. the new ones and `NodeConfigDiscardTests` pass, Simulator build). Report per finding what you did.

## Follow-up fix R2b (orchestrator, from the implementer's open question)
**Bug: the follow latch can stay set forever.** It clears only on `atBottomChanged(true)`. When the sentinel never leaves the screen (short conversation), no such event comes after a follow; later, when the list is longer and the user scrolls up, `atBottomChanged(false)` is ignored and a new text yanks them to the bottom (breaks the user's rule).
Fix: the policy always records the raw sentinel visibility (`sentinelVisible`, updated by every `atBottomChanged`, latch or not); "at bottom" = `followInFlight || sentinelVisible`. The latch clears on `atBottomChanged(true)`, on `showingChanged`, and on a new `followSettled()` input that the view calls about 0.6 s after it issues any scroll (a cancellable task; a newer scroll restarts it). After the latch clears, "at bottom" is the raw visibility.
Tests (red first): follow with the sentinel never leaving, then `followSettled()`, then `atBottomChanged(false)`, then a new inbound text → `.none` and the button shows; follow, `atBottomChanged(false)` during the latch, `followSettled()` with no reappear → at bottom is false (stopped short) so the next text shows the button; the existing R2 tests still pass.
Effort medium. Same files (`ChatScrollPolicy.swift`, its tests, `TextsTab.swift`).

## Fix re-check follow-ups F1, F2 (meshkit-code-reviewer re-check, Opus, medium; confirmed by the orchestrator)
Files: `App/Views/TextsTab.swift` only (and `ChatScrollPolicy.swift` + its tests only if a decision moves there). Effort medium.

**F1. Bug (wrong read receipts): marking after the first-appear scroll can still mark the oldest rows.** `settleRows()` runs right after `proxy.scrollTo` and marks after one `Task.yield()`, which can run before SwiftUI's next layout pass, while the oldest rows (recorded before the scroll) are still in `visible.ids` because their `onDisappear` has not arrived. Same on the hidden-first-appear path that scrolls on show. Fix: after the first scroll, set a "mark pending" flag in the unobserved box; run `markVisibleReadNextTurn()` on the sentinel's next `onAppear` (the scroll has landed and the layout pass that removed the old rows is done), or after 400 ms if the sentinel does not appear (short content: it was already on screen, so every row is visible and marking all is right), whichever comes first, once. No `@State` writes.

**F2. Minor: the 350 ms keyboard task does not re-check anything.** It runs the action captured at focus time, so a scroll-up, opening Message info or leaving the tab within 350 ms still scrolls to the bottom; a leftover settle task can also clear the latch in that window. Fix: keep the task in the unobserved box, cancel it on blur and on any newer scroll; inside it, after the sleep, re-check `!Task.isCancelled && scroll.policy.showing && scroll.policy.atBottom` before scrolling; and do not let an older `followSettled` task clear the latch set by `composerFocused()` (cancel the pending settle task when the latch is set at focus).

Done when: build clean, `--filter ChatScrollPolicy` passes, Simulator build succeeds (commands as above, `.build-impl-1/`). No commit, no `tools/check.sh`.
