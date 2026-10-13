# Kickoff: Texts "New messages" button, N43 flake, N42, open Simulator checks

Phase 3 demo app, `~/lora_project`. Software and iOS Simulator only (hardware is not ready). No spec or wire change.

Preconditions: HEAD at or after the commit that added this file (2026-10-13); tree clean.

## Step 0: read, then wait for my go
- `CLAUDE.md`; `decisions.md` P3-17 (last part: "Auto-scroll decision (user, 2026-10-13)"), N42, N43; `plan.md` Progress entry 2026-10-13 (Simulator pass and its fixes); `docs/briefs/phase3-sim-bugfix.md` (fix 2: why row callbacks must not write `@State`).
- Code: `App/Views/TextsTab.swift`, `Sources/MeshKit/AppSupport/AutoScrollGate.swift` and its tests.
- Confirm with me the orchestrator's reading of the decision before building (below), then report the plan in a short list.

## Step 1: "New messages" button (user decision 2026-10-13)
- A new text never auto-scrolls the list while the user is not at the bottom. A "New messages" button (small capsule above the composer) appears instead; tapping it scrolls to the newest text and hides it. It also hides when the user scrolls to the bottom themselves.
- Reading to confirm with the user: at the bottom, the list follows new texts (stays at the bottom); the user's own sent text always scrolls to the bottom; returning to the tab after texts arrived while it was hidden: follow if the user was at the bottom when they left, otherwise show the button.
- Policy in MeshKit (replace or extend `AutoScrollGate`; pure, tested: at bottom / not at bottom / hidden / own send / button tap / scrolled to bottom by hand). "At bottom" must come from scroll geometry (`onScrollGeometryChange` is iOS 18; the app targets iOS 17: use the last row's onAppear/onDisappear or a bottom sentinel, writing state only on a real change, never inside a layout loop; see the 2026-10-13 hang).
- Mark-read stays as is: rows the user never scrolled to stay unread.
- `meshkit-implementer` (Sonnet, medium); brief in `docs/briefs/phase3-new-messages.md`.

## Step 2: N43 and N42 (same implementer, separate files)
- N43: `NodeConfigDiscardTests.testLinkLossASecondAfterTheAnswerConfirms`: drive the 1 s boundary from the test clock, not wall time. Soak it (`CHECK_TEST_RUNS=10` through `meshkit-verifier`, or a filtered loop) before and after.
- N42: keep the GPS line and Fix GPS button (showing the last known state, greyed) during Check node instead of removing them, so the node card does not shrink.

## Step 3: gate, Simulator, exit review
- `tools/check.sh`; Simulator (iPhone 16, `-SimulatedNode -SimReset -SimQuickJoin 1 -SimAutoScript 1`; the autoscript sends an inbound text about every 21 s): button appears when scrolled up, no jump, tap goes to the bottom; at the bottom the list follows; Status -> Texts return. Also the checks still open from 2026-10-13: Read receipts toggle by plain tap, coloured read tick, closing the snapshot viewer while an export runs, the "Last 48 hours" viewer. Tool note: plain `tap` rarely registers; zero-length `swipe` (0.15 s) works; screenshots lag one action.
- Exit review: `meshkit-code-reviewer`, Opus, high, on the batch diff (brief `docs/briefs/phase3-new-messages-exit-review.md`). Fix, gate, commit, Progress log, handoff.
