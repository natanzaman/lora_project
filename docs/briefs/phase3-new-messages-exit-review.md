# Exit review brief: Texts "New messages" button, N42, N43 (2026-10-13)

Reviewer: `meshkit-code-reviewer`, Opus, effort high (no `Crew/` or wire change). Build folder `.build-review/`. Read each named file once, then report. Do not edit the repo.

## Scope
`git diff HEAD -- App/ Sources/ Tests/` on the working tree (uncommitted; base HEAD 065eb74). Files:
- the new scroll policy in MeshKit AppSupport (`ChatScrollPolicy.swift`, replaces `AutoScrollGate`) and its tests
- `App/Views/TextsTab.swift`, `App/Views/Crew/NodeSection.swift`, `App/Model/MeshRuntime+Events.swift`
- `NodeGpsState.swift` and `NodeGpsStateTests.swift` (AppSupport)
- `NodeConfigDiscardTests.swift`

What the batch should do: `docs/briefs/phase3-new-messages.md` (read it). User decisions: `decisions.md` P3-17 last part ("Auto-scroll decision"), N42, N43.

## Focus
1. **Hang risk (highest):** on 2026-10-13 a `@State` write from row `onAppear` during LazyVStack layout caused an endless layout loop (`docs/briefs/phase3-sim-bugfix.md` fix 2). Check that the bottom sentinel, the button overlay, the first-appear scroll and every row/sentinel callback cannot write state that changes the list's layout or re-trigger themselves, including while the tab is hidden.
2. The policy matches the user's rules in every case: at bottom follows; not at bottom shows the button with no scroll; own send always scrolls; hidden then shown follows only if left at the bottom; first appear at the bottom; button hides on tap and on reaching the bottom. Edge cases: rapid arrivals during an animated scroll, a send while scrolled up, the info page open, the keyboard up, conversation emptied (leave crew), id reordering (a held text sorted above newer ones).
3. Mark-read: rows the user never saw must stay unread (no receipts for them); the button and the first-appear scroll must not mark rows read before they are on screen.
4. N42: the held GPS state and interval never show a marked or restarting node's unsaved values (P3-18 exit review rule); `rereading` ends when the check ends, also on failure or cancel; the Fix GPS gate captions are right.
5. N43: is the test change sound (1 500 ms restart, 50 ms steps), does it still test the 1 000 ms rule's boundary meaningfully, and is the implementer's cause (answer stamped when processed, not when sent) a production bug worth a deferred finding.
