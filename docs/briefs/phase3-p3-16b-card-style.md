# Brief: P3-16b status card style and unsaved-change wording (implementer, Sonnet, effort medium)

Follow-up to `docs/briefs/phase3-p3-16-fixes.md` (already implemented, staged, gate passed). The user looked at the cards and decided the changes below. Same rules as the first brief: no commit, no hardware, build folder `.build-impl-1`, do not edit `spec/`, `Package.swift`, `proto/`, `plan.md`, `decisions.md`; never print or log keys, invites, PINs or message text. Do not run the full gate (the orchestrator does). Where something is unclear, do not decide: list it under "Questions".

**Files you may change:** `App/Views/Common.swift` (`StatusCardView`, previews), `App/Views/Crew/CrewTab.swift`, `App/Model/MeshRuntime.swift` (only the one call to `StatusCards.unsavedChange`, around line 633), `Sources/MeshKit/AppSupport/SetupFlow.swift` (`StatusCards`), `Tests/MeshKitTests/AppSupport/SetupFlowTests.swift`. Nothing else. Do not touch `TextsTab.swift`, `ConversationTimeline.swift`, `PresentationFormat.swift`, `InviteReveal.swift`.

## 1. Style of the RED cards (user's screenshot, dark mode, sampled colors)
Applies to every `tone == .error` card (unsaved change, can't reach node, setup failed, PIN problem). Gray `.note` cards stay as they are.
- Use iOS semantic colors so light mode adapts. Outline 1 pt `Color.red` (`#ff453a` in dark), background `Color.red` at about 0.13 opacity (renders `#3a1f1f` over dark), icon `Color.red`, divider above the bullets `Color.red` at about 0.30 opacity. Same radius as now. (Source: the mockups in the "Phase 3 hardware run handoff" chat; the user's screenshot of them sampled slightly off because of image compression.)
- Title: the primary label color (white in dark mode), headline weight, centered (as now).
- Bullet text on red cards: pale pink `#f2d4d2` in dark mode, dark red-brown about `#5a2a26` in light mode (`@Environment(\.colorScheme)`).
- The button on a red card is **blue**, not red: `Color.blue` (`#0a84ff` in dark), white text, full width, rounded, in both modes.
- Gray note cards: system gray, unchanged layout. Define the red-card colors in one small place (a private palette in `Common.swift`).
- "Tap for details" / "Tap to hide" stays at the top right, 11 pt, secondary color, icon centered; unchanged layout.
- Update the `#Preview`s so dark mode shows the new look.

## 2. Unsaved-change card: one-line bullets
New bullets for the standard card (paired node marked), each must fit on one line at the default text size on a 393 pt wide iPhone, so keep each at 50 characters or fewer:
1. "An earlier change may be half-saved on the node"
2. "Restart clears it, then sets the node up again"
3. "Or restart the node yourself, then redo the setup"
Button stays "Restart" (opens the existing confirmation dialog first; unchanged). Add a test that every bullet of every unsaved-change card variant is 50 characters or fewer.

## 3. Unsaved-change card: say which node(s)
The marks are stored as node numbers (`Set<UInt32>`); only the paired node's name is known (`appState.pairedNodeName`). Change `StatusCards.unsavedChange(...)` to also take `pairedNodeName: String?` and build the title like this (keep it a pure function, with tests for each row):
| Marked nodes | Title | Button | Bullets |
|---|---|---|---|
| only the paired node | "Unsaved change on this node" | Restart | the three above |
| paired node plus others | "Unsaved change on <paired name> and node <xxxx>" (several others: "node <xxxx>, <yyyy>"), falls back to "this node" if the name is nil | Restart (restarts the paired node only) | the three above, but bullet 1 ends "on these nodes" and bullet 3 reads "Or restart the node yourself, then redo the setup" (unchanged) |
| only other nodes (paired node not marked) | "Unsaved change on node <xxxx>" or "nodes <xxxx>, <yyyy>" | none | 1. "An earlier change may be half-saved on the node" (plural: "on these nodes") 2. "Restart it yourself, then set it up again" 3. "Your paired node is not affected" |
| marks exist, no node paired | same title as the row above | none | bullet 1, bullet 2 of the row above |
| marks unreadable (`unknown`) | "Some nodes may hold an unsaved change" | Restart | 1. "The phone can't tell which nodes were mid-change" 2. "Restart clears it, then sets the node up again" 3. "Or restart the node yourself, then redo the setup" |
`<xxxx>` is the LAST 4 hex digits of the node number, lowercase, zero padded (for example `0xf1b1cefe` gives `cefe`), sorted ascending, at most 3 listed, then "and N more". Never show a full node number. Make the formatting a small pure function and test it (zero padding, sorting, more than 3).
`CrewTab.unsavedCard` falls back to `StatusCards.thisNodeUnsaved` when `.needsRestart`; update `thisNodeUnsaved` to the new bullets. Keep the call chain in `MeshRuntime.swift` (pass `appState.pairedNodeName`). `MarksWarning.card` and `MarksCard` stay untouched (old tests use them).

## 4. Tests and report
Update every test that pins the old unsaved-change strings; add the tests named above. `swift build -Xswiftc -warnings-as-errors` 0 warnings; targeted tests (`ReconnectPolicyTests`, `SetupFlowTests`, `FailureExplainerTests`); the demo-app `xcodebuild` for the generic iOS Simulator destination (derived data in your scratchpad). Report: files changed, old and new text of every unsaved-change variant, commands with results, what you could not verify (layout on a device, the one-line fit), and Questions.
