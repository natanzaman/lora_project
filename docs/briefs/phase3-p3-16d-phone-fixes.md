# Brief: P3-16d fixes from the phone test (implementer, Sonnet, effort medium)

From the on-phone acceptance of commit 0a52196 (2026-10-09). Already done and in the tree, unstaged: the card expand animation rewrite in `StatusCardView` and `refreshPinState()` at app start. Same rules as the earlier P3-16 briefs: no commit, no staging, no hardware, files `App/Views/Crew/SetupSection.swift`, `App/Views/Common.swift`, `App/Model/*` and tests as needed; never print or log keys, invites, PINs or message text. Where unclear, do not decide: list under "Questions".

## 1. "Check node" greyed out while an unsaved change exists (user choice, 2026-10-09)
While `model.pairedNodeMarked` is true (the unsaved-change card is showing) and no setup run is busy: the "Check node" button in the Setup section is shown but DISABLED (grey), with one grey footnote line under it: "Restart the node first (card above), then check." It becomes enabled again as soon as the mark is gone. Keep every other state of the Setup section as it is (the `.differences` and `.needsRestart` rows keep their own buttons). If `Check node` is also disabled because no PIN is saved, keep the existing caption for that and do not show two lines.

## 2. Notice after "Generate" (user request)
After the user taps "Generate" in the PIN rows, show one small footnote line under the PIN buttons: `New PIN generated. Use "Check node" (below) to check and apply the new changes.` It goes away when the user taps Check node, saves a different PIN action, leaves the Setup section's `.notStarted` state, or after about 20 s, whichever comes first (memory only, no persistence). Never show the PIN in this line.

## 3. Tests and report
Pure logic goes in `Sources/MeshKit/AppSupport/SetupFlow.swift` where practical (for example a small `SetupCheckGate` function: marked, busy, pinSaved -> enabled or not and which caption) with tests in `SetupFlowTests.swift`. `swift build -Xswiftc -warnings-as-errors` 0 warnings if you touch MeshKit; targeted tests; demo-app `xcodebuild` for the generic iOS Simulator (derived data in your scratchpad), grep warnings in Sources/ and App/. Report: files changed, old and new text, commands with results, what you could not verify, Questions.
