# Brief: P3-16 error cards and reconnect behavior (implementer, Sonnet, effort medium)

Read first: `decisions.md` P3-15 and P3-16, `docs/phase3-retest-session.md` (section "Retest of ed940fb": R4, R5 and the two findings F-error-and-reconnecting-together, F-card-formatting), `docs/handoff-2026-10-09.md`. Standing rules (secrets, SOS never confirmed, no festy_app edits, everything on the phone and offline) are in `CLAUDE.md` and `docs/hardware.md`; do not touch `spec/`, `Package.swift`, `proto/`, `plan.md`, `decisions.md`. Do not commit. Use build folder `.build-impl-1`. Do not run the full gate; run `swift build`, targeted tests and `xcodebuild` for the demo app scheme (generic iOS Simulator destination, derived data in your scratchpad); the orchestrator runs the gate. No hardware, no meshctl, no devicectl.

**Do not touch** `TextsTab.swift`, `ConversationTimeline.swift`, `PresentationFormat.swift` or anything about message rows and timestamps (the chat UI plan owns them). Stop and report if a fix needs them.

Files you may edit: the Crew tab views (InviteReveal excluded), `BannerView.swift`, `Common.swift`, `App/Model/*` except chat code, `ReconnectPolicy.swift`, `FailureExplainer.swift`, `SetupFlow.swift`, and the tests that pin changed strings or cover new helpers.

## 1. Reconnect and error behavior (decided by the user)

State rule for the node card, in terms of the existing link state and the 45 s gate (`LinkErrorGate`):
- Link down for less than 45 s (and 10 s after Bluetooth returns): the card shows "Reconnecting..." (as today).
- Down for 45 s or more: the red error card (section 2) shows ALONE. "Reconnecting..." is not shown beside it.
- While the error card shows, ordinary background connect attempts do not bring "Reconnecting..." back. It returns only when the session has the link and is reading the node's settings (the handshake state). Then "Connected" when ready.
- A new link loss starts the 45 s clock again.
Make the rule a pure, tested function (inputs: time since link down, Bluetooth settle, session state; output: connecting row, error card or connected) in `ReconnectPolicy.swift`, with tests for: under 45 s, at 45 s, retry during the error, handshake during the error, ready, a second loss. The Status tab link row keeps the single text "Reconnecting..." until ready.

## 2. Card style (decided by the user: option B, title centered)

Mockup, dark mode, all red cards: red outline (about 1 pt, the system red) on a red-tinted background, rounded like the other cards, 12 pt padding, 8 pt between items. Layout, top to bottom:
1. Header row, centered: a small warning icon beside the title (title in the headline weight, 15 pt).
2. One body line (at most two lines on a narrow phone), centered, secondary-red text.
3. Optional full-width button inside the card.

Two cards:
- **Unsaved change (replaces the red marks card).** Icon: warning triangle. Title: "Unsaved change on this node". Body: "Restart it to clear the change, then set it up again." Button inside the card: "Restart and set up" (same action and the same confirm dialog as today's "Restart the node and set it up"). It shows as soon as a node mark exists, without "Check node". Remove the duplicate sentence from the old card. In the Setup section, hide its own copy of the restart button while this card shows one, and keep the progress and result rows. Also: when a mark exists, only this card is shown for it (the card "The node did not confirm an earlier change" says the same thing; merge them, keep one).
- **Link error (replaces the "Could not connect to the node" block).** Shown by section 1 only. Icon: a plug symbol. Title: "Can't reach your node". Body: "Check it's on and nearby. If it was plugged in by USB, switch it off and on." No button. It sits inside the node card between the node name and Unpair, replacing the status row while it shows.

Other text cards (restarting note, setup results, Check node results): keep their current alignment, shorten each to a title plus at most one short line where possible; do not use the red style except for errors. List the old and new text of every card you shorten in your report; do not shorten anything that carries a safety meaning (marks, power-cycle advice) without keeping the meaning. Update tests that pin changed strings.

## 3. Report (for R5 on the phone)
Say in the report whether the Restart button is now visible without "Check node" after a mark, and whether the "set up for your crew" row is hidden.

## Done when
`swift build` 0 warnings, targeted tests pass, the demo app builds for the iOS Simulator with 0 warnings in `App/` and `Sources/`, and you report: files changed, tests added, old and new text of every card you changed, what you could not verify on a device, and any question for the orchestrator. Do not decide questions yourself.
