# Brief: P3-16 status cards and reconnect behavior (implementer, Sonnet, effort medium)

You are changing how the SwiftUI demo app shows node and link problems. Everything here was decided by the user after testing on a real phone; the screenshots are described in `docs/phase3-retest-session.md` ("Retest of ed940fb": R4, R5). Build exactly this; where something is unclear, do not decide: list it under "Questions" in your report.

Read first: this brief, `decisions.md` P3-15 and P3-16, `docs/phase3-retest-session.md`, `CLAUDE.md`. Rules: no commit, no hardware (no meshctl, devicectl, serial, BLE tools), build folder `.build-impl-1`, do not edit `spec/`, `Package.swift`, `proto/`, `plan.md`, `decisions.md`. Never print or log keys, invites, PINs or message text. Do not run the full gate (the orchestrator does); run `swift build`, targeted tests and `xcodebuild` for the demo app scheme (generic iOS Simulator destination, derived data in your scratchpad).

**Do not touch:** `TextsTab.swift`, `ConversationTimeline.swift`, `PresentationFormat.swift`, anything about message rows or timestamps (another plan owns them), `InviteReveal.swift`, and the 45 s / 10 s constants in `LinkErrorGate` (confirmed by the user).

## Code map (verified in the current tree)
- Link state and the error gate: `App/Model/MeshRuntime+Events.swift` (around lines 40 to 100: `model.linkProblem`, `LinkErrorGate.msUntilDue`, `failureExplanation(ctx)`, `SetupText.restartingLink`), `Sources/MeshKit/AppSupport/ReconnectPolicy.swift` (`LinkErrorGate`, `LinkLostText`, `LocationBannerDismissal`, `InviteHidePolicy`, `MapPositionText`), `App/Views/Common.swift` (`LinkState.summary`, the link icon), session states in `App/Model/AppModelTypes.swift` (`LinkState`: notPaired, connecting, handshaking, ready, reconnecting(attempt), failed).
- The node card: `App/Views/Crew/NodeSection.swift`, `PairedNode` (around line 93; it shows `linkProblem` around lines 122 to 131).
- Setup section and its buttons: `App/Views/Crew/SetupSection.swift` ("Restart and set up" button around line 167, `.needsRestart` card around line 212, progress rows around line 205); the setup state machine is `SetupState` in `AppModelTypes.swift` (`differences([String])` holds setting ids, never values; `needsRestart`, `restarting`, `done`, `failed`).
- Setup text constants: `SetupText` in `AppModelTypes.swift` (around line 179: `restarting`, `restartingLink`).
- The unsaved-change (marks) card: `MarksWarning` in `Sources/MeshKit/AppSupport/SetupFlow.swift` (`card`, `pairedNodeMarked`), set in `App/Model/MeshRuntime.swift` around line 633 (`model.unsavedTransactionWarning`, `model.pairedNodeMarked`), shown from `App/Views/Crew/CrewTab.swift`.
- Restart action: `AppModel.applyUnconfirmedNode()` (`AppModel.swift` around line 213) calls the runtime; it already has a confirmation dialog in the view layer. Find it (search for `confirmationDialog` in `SetupSection.swift` / `CrewTab.swift`).
- Wording and tests: `Sources/MeshKit/AppSupport/FailureExplainer.swift`, tests in `Tests/MeshKitTests/AppSupport/` (`FailureExplainerTests`, `SetupFlowTests`, `ReconnectPolicyTests`).
- The PIN setting id is `bluetooth.fixed_pin` (`NodeConfigPlan.swift`, field `bluetoothFixedPin`); "Save PIN" and "Generate" are existing buttons in the Setup section.

## 1. Reconnect and error behavior (decided)
For the node card. Inputs: time since the link went down, Bluetooth-settle, session state.
- Link down for less than 45 s (and 10 s after Bluetooth returns): the card shows "Reconnecting..." (as today).
- Down for 45 s or more: the red "Can't reach your node" card (section 3) shows ALONE; "Reconnecting..." is not shown beside it.
- While the error card shows, ordinary background connect attempts do NOT bring "Reconnecting..." back. It returns only when the session has the link and is reading the node's settings (handshake state). Then "Connected" when ready.
- A new link loss restarts the 45 s clock.
- The setup-restart text (the "Node restarting" note) appears only during a real apply or restart-and-set-up (already so; keep).
Put the rule in one pure, tested function in `ReconnectPolicy.swift` (output: connecting row, error card, or connected). Tests: under 45 s; exactly 45 s; retry during the error; handshake during the error; ready; a second loss; Bluetooth settle. The Status tab link row says "Reconnecting..." until ready (already so).

## 2. The card component (decided: expandable one-liners)
One reusable SwiftUI view for every status card below.
- **Collapsed (default).** Top row in three equal columns: empty | icon centered | "Tap for details" right-aligned (11 pt, secondary color). Below: the title, centered, headline weight (about 15 pt). Optional full-width button under the title. Red cards: system-red outline about 1 pt on a red-tinted background; gray notes: gray outline and background. Reuse the corner radius and padding of the existing cards in `Common.swift`.
- **Expanded.** A tap anywhere on the card except the button shows the details BELOW the button as a short bullet list with a divider line above it; the hint reads "Tap to hide". Another tap collapses it. A short animation is fine. Not closable: no close button, no dismissal, no "Help" button. Expansion state is in memory only.
- **Button.** Full width, directly under the title, and it does NOT move when the card expands. It never acts at once: it opens the existing confirmation dialog ("Restart <node name> and set it up?", message "The node restarts, which takes about a minute. Keep the phone close.", buttons "Restart and set up" and Cancel). The restart-and-set-up action must be reachable only through that dialog: add a test or a code-level guarantee (one entry point) and say which.
- **Accessibility and layout.** The card is one accessibility element with the button trait for expanding, hint "Shows or hides details"; the button is separate. Dynamic Type must not clip or overlap the top row (let the hint wrap under the icon at large sizes). Works in light and dark.
- Add SwiftUI `#Preview`s for each card (collapsed, expanded, dark) so the user can look at them in Xcode.
- Keep the toggle logic in a small pure type (testable): `isExpanded`, `toggle()`.

## 3. The cards (titles and bullets are final; wording is the user's)
1. **Unsaved change** (red; replaces the red marks card AND the card "The node did not confirm an earlier change": one card per mark). Icon: warning triangle. Title "Unsaved change on this node". Bullets: "An earlier change may be half-saved on the node"; "Restart clears it, then sets the node up again"; "Or switch the node off and on yourself, then set it up". Button "Restart" (confirm dialog first). Shown as soon as a node mark exists, without tapping "Check node". In the Setup section, hide its own copy of the restart button while this card shows one; keep the progress and result rows. Also hide the row "This node is set up for your crew" while a mark exists (already done; keep).
2. **Can't reach your node** (red; replaces the "Could not connect to the node" block; shown by section 1 only). Icon: plug symbol. Title "Can't reach your node". Bullets: "Check it's switched on and nearby"; "If it was plugged in by USB since it last started, switch it off and on". No button. It sits inside the node card, between the node name and Unpair, replacing the status row while it shows.
3. **Node restarting** (gray). Icon: refresh. Title "Node restarting, about a minute". Bullets: "The node saves the change and restarts"; "The app reconnects by itself"; "iOS may ask for the node's new six-digit Bluetooth PIN: enter the one you set". No button. Only while an apply or restart-and-set-up runs.
4. **Saved PIN differs from the node** (gray or amber; NEW, user request: the PIN saved on the phone and the one on the node can be out of sync, and the user should be told). Shown when the latest "Check node" result (`SetupState.differences`) contains `bluetooth.fixed_pin`. Icon: key or lock symbol. Title "Saved PIN differs from the node". Bullets: "The PIN saved on this phone isn't the one on the node yet"; "Tap Set up to write the saved PIN to the node"; "Or enter the node's current PIN and tap Save PIN". No button. Never show or log a PIN value. Clears when a later check no longer lists it. Report how the "Set up"/Apply control is named in the current UI so the bullet matches the real button label.
5. **Other status cards in the Crew and Setup sections** (setup results, Check node results): use the same component with a short title and at most three bullets; keep their meaning. List the old and new text of each in your report. Do not shorten anything that carries a safety meaning (marks, power-cycle advice) without keeping the meaning.

## 4. Location banner: keep the crew-sharing line (decided)
The closable "Phone location is off" banner (P3-15; keep its layout and close behavior) gets a third short line in the two variants where a node is paired (node feeding the dot, and node not feeding): "Your node still shares your position with the crew." Not in the no-node variant. Text lives in `FailureExplainer`; update the tests that pin the banner text.

## 5. Tests required
Reconnect rule cases (section 1); card toggle logic; confirm-dialog guarantee; the PIN-mismatch card condition (differences with and without `bluetooth.fixed_pin`); the unsaved-change card appears from a mark without a check and replaces the "did not confirm" card; banner third line per variant; every changed string. `swift build` must have 0 warnings (`-Xswiftc -warnings-as-errors`).

## 6. Acceptance checklist (the orchestrator checks these on the phone)
- Node switched off: "Reconnecting..." at 10 s; at 45 s or more the red "Can't reach your node" card stands alone (no "Reconnecting..." beside it); power on: "Reconnecting..." only at the handshake, then "Connected".
- Tap a card: bullets show; tap again: they hide; the hint text flips; Restart does not move.
- After a force-quit during Apply: one red "Unsaved change" card with a full-width Restart under the title, visible at once; Restart opens the confirm dialog; Cancel does nothing.
- Generate a new PIN, Check node: the "Saved PIN differs from the node" card shows.
- Location off with a node paired: the banner has the crew-sharing line.

## Report (do this at the end)
Files changed (and anything you created, so it can be staged), tests added, the old and new text of every card you changed or shortened, how the Apply/Set up control is labeled (section 3, card 4), whether the Restart button is now visible without "Check node" after a mark, what you could not verify on a device, and Questions. Commands run with results: `swift build`, targeted tests, the full `swift test` count, and the demo app `xcodebuild` result.
