# Brief: Map "no position" line when the node's GPS is off (P3-18 follow-up)

Agent: `meshkit-implementer`, Sonnet, effort medium (one small wording change).

## Goal
User decision 2026-10-12: when the paired node's GPS is off, the Map's "no position" line says so instead of "Your node needs a GPS fix, which usually means being outdoors." All other states keep their current text.

## Change
- `Sources/MeshKit/AppSupport/ReconnectPolicy.swift`, `MapPositionText.noFix`: add a parameter `nodeGpsOff: Bool = false`. When `nodePaired` and `nodeGpsOff`, return exactly:
  "No position yet. Your node's GPS is off; open the node card to turn it on."
  Every other combination returns what it returns today. When no node is paired, `nodeGpsOff` is ignored.
- `App/Views/MapTab.swift` line 68: pass `nodeGpsOff: model.gps == .off`.

## Test first
`Tests/MeshKitTests/AppSupport/ReconnectPolicyTests.swift`: add cases for paired + GPS off (the new text, with phoneDenied true and false), and not paired + `nodeGpsOff: true` (unchanged text). The existing four cases stay as they are. Run the new test red, then make it pass.

## Files you may edit
Only these: `Sources/MeshKit/AppSupport/ReconnectPolicy.swift`, `App/Views/MapTab.swift`, `Tests/MeshKitTests/AppSupport/ReconnectPolicyTests.swift`. Never commit.

## Done when
`tools/check.sh --quick ReconnectPolicy` passes, and the App builds for the iOS Simulator with 0 warnings (`xcodebuild -project MeshKitDemo.xcodeproj -scheme MeshKitDemo -destination 'generic/platform=iOS Simulator' -derivedDataPath .build-impl-1 CODE_SIGNING_ALLOWED=NO build`). Report the files changed, the test names, the red run, and your model and tokens.
