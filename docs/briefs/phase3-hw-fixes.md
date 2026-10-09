# Brief: Phase 3 hardware-session minor fixes (implementer, Sonnet, effort medium)

Context: the supervised hardware run (`docs/phase3-hardware-session.md`, findings section) found five small issues. Fix exactly these, nothing else. Standing rules (secrets, SOS never confirmed, no festy_app edits) are in `CLAUDE.md` and `docs/hardware.md`; do not touch `spec/`, `Package.swift`, `proto/`, `decisions.md`, `plan.md`. Do not commit. Use build folder `.build-impl-1`. Do not run the full gate; run `swift build` and the targeted tests listed below (`tools/check.sh --quick <Filter>` is fine), and the orchestrator runs the gate.

Files you may create or edit:
- `App/Views/TextsTab.swift`, `App/Views/Crew/CrewTab.swift`, `App/Views/Crew/SetupSection.swift`
- `App/Model/MeshRuntime+Actions.swift` (the send guard only)
- `Sources/MeshKit/AppSupport/SetupFlow.swift`, new `Sources/MeshKit/AppSupport/DraftText.swift`, new `Tests/MeshKitTests/AppSupport/DraftTextTests.swift`
- `Sources/meshctl/CLIConfigureNodeCommand.swift`, and only the existing tests that pin the strings you change (`Tests/MeshKitTests/CLI/CLIConfigureNodeDiscardTests.swift`, `Tests/MeshKitTests/AppSupport/FailureExplainerTests.swift` if needed)

## Fixes

1. **F-blank-text.** A space-only text was sent, with retries. Add a pure helper `DraftText.isSendable(_ draft: String) -> Bool` (false for empty or whitespace/newline-only; do not alter the text that is sent otherwise) with unit tests, use it to disable the Send button in `TextsTab` and as a guard at the top of `MeshRuntime.send(text:)` (return the existing "not sent" style result if the enum has one; otherwise report the smallest addition and stop).
2. **F-mark-card-wording.** The persistent red card on the Crew screen says "power-cycle it" and never mentions the "Restart the node and set it up" button in the "Set up this node" section. Reword the card's headline and body (`CrewTab.swift`, `SetupFlow.restartAdvice` / `MarksWarning.text` as needed) so it points at that button first ("Use "Restart the node and set it up" below, or switch it off and on yourself, then set it up again"). Keep the sentence short; update any test that pins the old text.
3. **F-stale-status.** In `SetupSection`, while the setup state is `.needsRestart`, the row "This node is set up for your crew" is still shown above the warning and contradicts it. Hide the match row in that state only.
4. **F-keyboard (could not be reproduced; best effort, mark UNVERIFIED).** On the Texts tab the user could not dismiss the keyboard or reach the tab bar. Add `.scrollDismissesKeyboard(.interactively)` to the message list and a keyboard toolbar "Done" button that dismisses the keyboard (`@FocusState`). Do not restructure the view.
5. **F-commit-wording (meshctl).** `Sources/meshctl/CLIConfigureNodeCommand.swift` prints "commit: no answer from the node; a discard reboot was confirmed, so the readback is the saved configuration" for `commitEvidence == .verifiedByRestart`. No discard reboot happened; the commit itself restarts the node. Change the text to say that: "commit: no answer from the node, but it restarted afterwards; the readback below is what the node saved". Update the tests that pin the old string. Do not change any logic.

## Done when
`swift build` succeeds with 0 warnings, the targeted tests pass (`DraftTextTests`, the CLI discard tests, FailureExplainer tests, anything you changed), and you report: files changed, tests added, anything you could not do, and any question for the orchestrator. Do not decide questions yourself.
