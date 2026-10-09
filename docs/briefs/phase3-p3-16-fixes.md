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

## 2. Card style (decided by the user, 2026-10-09: expandable one-liners)

One component for every status card (red errors and gray notes): a one-line card that expands.
- **Collapsed (default).** Top row in three equal columns: empty | icon centered | "Tap for details" right-aligned (11 pt, secondary color). Below it the title, centered, headline weight (15 pt). Optional full-width button under the title. Red cards: red outline (about 1 pt) on a red-tinted background; gray notes: gray outline and background. Same corner radius and padding as the other cards.
- **Expanded.** Tap anywhere on the card except the button: the details appear below the button as a short bullet list (a divider line above it), and the hint reads "Tap to hide". Tap again collapses it. A small animation is fine. Not closable: no close button, no dismissal, no "Help" button. Expansion state lives in memory only (collapsed again after a relaunch).
- **Button.** Full width, directly under the title, and it does NOT move when the card expands (the bullets go below it). Tapping it never acts at once: it opens the confirmation dialog (below).
- Accessibility: the card is one element with the button trait for expanding, an accessibility hint "Shows or hides details", and the button separate. Dynamic Type must not clip the top row.

Cards (title; bullets; button):
- **Unsaved change (replaces the red marks card and the card "The node did not confirm an earlier change": keep one card per mark).** Icon: warning triangle. Title "Unsaved change on this node". Bullets: "An earlier change may be half-saved on the node"; "Restart clears it, then sets the node up again"; "Or switch the node off and on yourself, then set it up". Button "Restart", shown as soon as a node mark exists, without "Check node". In the Setup section hide its own copy of the restart button while this card shows one; keep the progress and result rows.
- **Link error (replaces the "Could not connect to the node" block).** Shown by section 1 only. Icon: a plug symbol. Title "Can't reach your node". Bullets: "Check it's switched on and nearby"; "If it was plugged in by USB since it last started, switch it off and on"; "Check the saved six-digit Bluetooth PIN is the node's current one". No button. Sits inside the node card between the node name and Unpair, replacing the status row while it shows.
- **Restarting note (gray).** Icon: refresh. Title "Node restarting, about a minute". Bullets: "The node saves the change and restarts"; "The app reconnects by itself"; "iOS may ask for the node's new six-digit Bluetooth PIN: enter the one you set". No button. Shown only while an apply or restart-and-set-up is running.
- **Other status cards in the Crew and Setup sections** (setup results, Check node results): same component with a short title and bullets; keep their meaning; list old and new text of each in your report. Do not shorten anything that carries a safety meaning without keeping it.

**Confirm popup.** The card's Restart button opens the existing confirmation dialog ("Restart <node name> and set it up?", message "The node restarts, which takes about a minute. Keep the phone close.", buttons "Restart and set up" and Cancel). Cancel does nothing. The restart-and-set-up action must be reachable only through that confirmation: add a test or a code-level guarantee (one entry point) and say which.

## 2b. Location banner: keep the crew-sharing line (decided by the user, 2026-10-09)
The closable "Phone location is off" banner (done in P3-15, keep its layout) gets a third short line in the two variants where a node is paired (node feeding the dot, and node not feeding): "Your node still shares your position with the crew." (drop the earlier "whenever it has a GPS fix" tail to keep it short; the exact line is in `FailureExplainer`). Not in the no-node variant. Update the tests that pin the banner text.

## 3. Report (for R5 on the phone)
Say in the report whether the Restart button is now visible without "Check node" after a mark, and whether the "set up for your crew" row is hidden.

## Done when
`swift build` 0 warnings, targeted tests pass, the demo app builds for the iOS Simulator with 0 warnings in `App/` and `Sources/`, and you report: files changed, tests added, old and new text of every card you changed, what you could not verify on a device, and any question for the orchestrator. Do not decide questions yourself.
