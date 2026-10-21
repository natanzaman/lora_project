# Fable review of festy Task 3 (phone tests) and its MeshKit findings

Reviewed 2026-10-21 by Fable 5.1, effort high (read-only `code-reviewer` subagent of the lora hub) from `docs/briefs/task3-fable-review-brief.md`. festy diff `d2b972f..60d84b0` (branch `claude/festy-task3-phone-tests-8032f5`); MeshKit read at tag 0.5.0. Saved by the hub from the agent's report.

Findings: 8 (contract-breaking 0, security 0, data-loss 0, bug 3, minor 5)

**Verdict.** The Task 3 diff (code in 8c1e454) is safe to merge: no secret, free text or coordinate can reach the log, every write is behind the context guard, nothing heavy runs on the main actor, and the 11 new formatter tests pass (`swift test --scratch-path .build-review`: 282 tests, 0 failures; was 271). MK-1, MK-2 and MK-3 are all confirmed against MeshKit 0.5.0 source. MK-2 is the serious one: without `Position.timestamp`, every GPS-stamp guard in 0.5.0 (RV-2, RV-3, `myFixTimeMs`) is dead code, and a node that lost lock can read live for hours. It is a policy decision for Natan (recommend yes, bench first). "You're here" on a 21-min-old fix is a should-fix in festy; the member-sheet wording and the rest are minor.

The lora working tree (HEAD `cf83615`) had uncommitted changes from another chat (`App/Model/MeshRuntime+Events.swift`, `Sources/MeshKit/AppSupport/*`), so all MeshKit reads are at tag `0.5.0`, which is what festy pins (`Package.resolved` revision `a8954f9`).

## Findings

### T3R-1 · bug / should-fix · MeshKit (policy) · MK-2 confirmed and wider than reported
- **Where:** lora 0.5.0 `Sources/MeshKit/Location/NodePosition.swift:103-141` (`checkedFixTimeMs`, `myFixTimeMs`), `Sources/MeshKit/NodeConfig/NodeConfigPlan.swift:463-468` (position section: five fields, no `position_flags`), `proto/meshtastic/meshtastic/config.proto:313,323` (`SATINVIEW = 0x20`, `TIMESTAMP = 0x80`).
- **Scenario:** own packets log `gps=none fix=0..12s sats=15..17`. `sats` present means `position_flags` carry SATINVIEW; `gps=none` means TIMESTAMP is not set. That matches the firmware default flags (811 = ALTITUDE|ALTITUDE_MSL|DOP|SATINVIEW|HEADING|SPEED, from memory, UNVERIFIED), and the plan never writes the field, so every crew node is in this state. Consequences in 0.5.0 code, all traced:
  1. `checkedFixTimeMs` `.packet` branch (108-112): with no GPS stamp, the send time `fixTimeMs` is used when within [arrival − 15 min, arrival + 60 s]. A node that lost lock and keeps rebroadcasting its last fix with a fresh `Position.time` (the scenario the doc at 122-124 names) reads "via mesh · 6 s" on every crew marker, for hours. Rule 10's clamp catches only a wrong clock, never a stale fix.
  2. `myFixTimeMs` `.packet` (131-136): same fallback, so condition E ("fresh ≤ 5 min") holds and the selector keeps "my location" on the stale node position.
  3. RV-3 (`stampSanityEpochMs`), RV-2 (future GPS stamp → nil) and RV3-D1 never execute on this config.
  4. F7 as written ("fixed-position node reads last seen <days>") will fail: a fixed position goes out with a fresh `time` on each broadcast.
  So "rule 10 must stay" is right and understated: with no stamp, rule 10 is the only guard, and it is weaker than the policy table assumes. Whether the firmware keeps broadcasting after lock loss on these nodes is UNVERIFIED (F2's second half); if it stops, or sends `time = 0`, the marker ages correctly anyway.
- **Confirmed by:** code read of `NodePosition.swift`, `NodeConfigPlan.swift` and the proto; log lines in the findings note and `docs/mesh-acceptance.md` F2; `decisions.md` P3-18 ("sats_in_view needs a position_flags bit the plan does not set", contradicted by `sats=15`: the flags are the firmware defaults, not zero).
- **Policy question for Natan: yes.** Should `NodeConfigPlan` set TIMESTAMP in `position.position_flags`? Recommendation: yes, bench first, two steps. (1) Bench on node A only: set the flag by hand (Meshtastic app) and check that own `origin=packet` lines show `gps=`; then block the GPS (metal box) and confirm `gps=` keeps the old stamp while `fix=` refreshes, and whether packets keep coming. That answers F2 and whether `timestamp` really is the fix time in firmware 2.7.26 (UNVERIFIED). (2) If yes: spec `PROTOCOL.md` 13.3 row for `position.position_flags` (fixed value 811|128 = 939, since the plan compares exact values and writes whole sections, `NodeConfigPlan.swift:645`), vectors, Python reference, Swift, `configure-node.sh`. Every node set up before shows one differing setting and needs one Apply with a restart (P3-18 Part 4 precedent). Airtime: `timestamp` is `fixed32`, so +5 bytes per position packet per 120 s, negligible. Rule 10 stays regardless (Natan, 2026-10-17).
- **Fix lives:** MeshKit (spec first). **Regression test:** `NodeConfigPlanTests` plan/diff vector with `position_flags`; the hardware F2 lock-loss run is the real acceptance.

### T3R-2 · bug / should-fix · festy · "You're here" on an old fix
- **Where:** festy `App/CrewModel.swift:34` (`NavState.arrived` = distance only), `App/NavViews.swift:61,76` (green check + "You're here"), `App/NavViews.swift:89-92` (`via` caption).
- **Scenario:** F6 (2026-10-20): the card read "You're here" with "via mesh · 21 min ago" beneath. `arrived` ignores `theirFixAgeMs` and `theirSource`, so within `Navigation.arrivedMeters` of a stale position the card announces arrival. It also hits a cloud entry whose owner went offline (same age field). At a festival that is wrong guidance: you are where they were. `checkArrival` (CrewModel.swift:743, my own arrival at pins) is unaffected.
- **Confirmed by:** code read; observed on hardware.
- **Policy question for Natan: no** (wording only). **Fix lives:** festy. Fix: a pure FestyCore predicate, e.g. `Navigation.arrived(distance:, theirFixAgeMs:)`, false when `theirFixAgeMs > LastSeen.afterMs` (15 min, rule 15's threshold); `NavState.arrived` calls it; within range but old, the detail reads "They were here · <age> ago" (or "Last seen here 3:21 PM") with a grey marker instead of the green check.
- **Regression test:** `NavigationTests`: 5 m + 21 min → not arrived; 5 m + 2 min → arrived; 5 m + age nil → arrived; 50 m + 2 min → not arrived.

### T3R-3 · bug / should-fix · MeshKit (policy) · MK-3 confirmed; festy effect is one caption
- **Where:** lora 0.5.0 `Sources/MeshKit/Location/LocationPolicy.swift:120-128` (`fixState`: `.lastSeen` for any fix over 15 min "whatever its source"); festy `App/LocationManager.swift:18` (`distanceFilter = 5`); festy `App/Mesh/Views/MeshStatusRow.swift:30` (the only consumer of `myShownFix.state == .lastSeen`).
- **Scenario:** a still phone gets no new Core Location fix (festy knows: `CrewModel.swift:760`, with a 60 s cloud heartbeat that keeps presence apart from `fixTs`). MeshKit labels my own live phone fix `.lastSeen` after 15 min, and the status row reads "Location: phone · last seen 1:02pm". Blast radius is small: `myShownFix` does not draw my dot, the cloud `live/` entry is unaffected (`LastSeen.applies` excludes `.cloud`, `Sources/FestyCore/Presence.swift:33`), and others see my node's position over the mesh. One sibling: a `RelayedFix` carries my phone fix's `fixTs`, so an offline friend who gets me relayed still sees "Last seen" after 15 min (static reading only).
- **Confirmed by:** code read; observed on hardware.
- **Policy question for Natan: yes.** Should my own phone fix ever read "last seen" while the phone's provider is running and authorized? Recommend no. **Fix lives:** MeshKit. Fix: in `fixState`, `.lastSeen` applies to a `.node` fix or to a fix whose source is not the one feeding; a `.phone` fix while `.phone` feeds stays `.live`. Update the policy draft's rule 15 row. (A host heartbeat into `PhoneLocationSource` would need new API and is the worse option.)
- **Regression test:** `LocationPolicyTests`: phone fix 20 min, source `.phone` → `.live`; node fix 20 min, source `.node` → `.lastSeen`; phone fix 20 min, source `.node` → `.lastSeen`.

### T3R-4 · minor · MeshKit · MK-1 confirmed; later, not now
- lora 0.5.0 `Sources/MeshKit/Session/Session.swift:885,893,898`: the three radio-clock outcomes call `log()` only, with no `note()` twin (contrary to `SessionTypes.swift:210` "emitted next to every one"), and success emits nothing. festy's prefix match (`MeshRuntime+Events.swift:65-70`) is safe: fixed words only, and a text change in MeshKit silently drops the line (no leak). Typed codes (`radioClockSent`, `radioClockWaiting`, `radioClockFailed(error)`) are additive for festy but need the enum-cases greps for the demo app; do it with the next Session change. For F1: a radio with no GPS time sends `Position.time` from its RTC, so after a successful `set_time_only` the own `fix=` should drop to about 0-2 s; whether a net-set RTC is good enough for the firmware to stamp `time` is UNVERIFIED (meshctl `watch` bench on a GPS-off node). Test: `SessionTests` asserting a note per outcome. **Policy question: no.**

### T3R-5 · minor · festy · log window under a long outage
- `App/DiagnosticsLog.swift:7-8` caps at 600 KB and keeps 300 KB. With reconnect backoff up to 30 s, a node off for hours writes about 1 MB/day; 300 KB is about 7 h, so an overnight node-off run pushes the evening's F lines out before the morning read. Fix: log `reconnecting` for attempts 1-5 then every 10th, or raise `keepBytes` for the test period. **Policy question: no.**

### T3R-6 · minor · festy · one test checks nothing; one formatter asymmetry
- `Tests/FestyCoreTests/MeshDiagnosticsTests.swift:83-98` `testNoCoordinatesInAnyLine` asserts no "lat"/"lng" substring, which passes on any output. Replace with a shape assertion on every line (regex `^mesh [a-z_]+( [a-z_]+=[-0-9a-z._]+)*$`). `MeshDiagnostics.positionLine` (`Sources/FestyCore/MeshDiagnostics.swift:38`) prints `gps=<1970 age>s` for `gpsTimestampMs == 0` while `fix`/`rx` treat 0 as `none`; unreachable today, tighten for symmetry and test `gps 0 → none`. **Policy question: no.**

### T3R-7 · minor · festy · member sheet wording
- `App/RosterView.swift:62`: a mesh or relayed fix under 15 min reads "Live, last fix N min ago"; "Live" is the cloud presence word. Say "Via mesh · last fix N min ago" (from `loc.source`). **Policy question: no.**

### T3R-8 · minor · festy (pre-existing) · unified-log mirror
- `App/DiagnosticsLog.swift:20` `NSLog`s every line, so the mesh lines also land in the unified log / sysdiagnose, outside "Delete logs". Nothing secret; lora's P3-14 removed the demo's `os.Logger` mirror for this reason. **Policy question for Natan: yes** (keep the mirror or drop it for release builds).

## Checked and fine
- Secrets and precision: every line is built from closed inputs (state names, `SessionNote.Code.rawValue`, `DiagnosticCode.rawValue`, node tag, ages, flags, fixed radio-clock words); `DiagnosticCode(describing:)` never carries a message; `.log`/`.debugText` never written; `failPairing` omits the reason; `nodeTag` is the low 16 bits; `MeshDiagnostics` has no lat/lng/alt parameter.
- Ordering: `.handshakeComplete` before `.ready` (`Session.swift:827-828`); the own NodeDB position comes before `.handshakeComplete`, so it is logged once with `own=1`; no duplicate line on first pairing or reconnect; `unpair()` clears `pairedNodeNum`.
- `guard context === ctx` precedes every write in `handle(_:_:)` and `handle(position:_:)`.
- Main actor: stamp + `NSLog` on the caller, append and trim on a serial queue. No stall path.
- Volume: friend positions bounded by crew size × 120 s; noisy notes excluded; reconnect rate bounded by backoff (window in T3R-5).
- Tests: exact-string assertions for every line shape and edge; 282 pass in `.build-review`.
- Acceptance doc consistent with how the lines are produced; follow-ups routed to festy. festy pin unchanged at 0.5.0; diff touches only the files its brief allows plus docs.

## Not checked
- `xcodebuild` and the simulator run; anything on hardware (firmware behaviour after lock loss and with TIMESTAMP set, default `position_flags`, net-set RTC stamping).
- `LocationSourceSelector` internals beyond the `fixState` call sites; `CrewModel+Mesh` merge and `LocationMerge.maxAgeMs`; the `RelayedFix` path beyond `LastSeen.applies`.
- `DiagnosticsLog.trim` cutting mid-line (pre-existing); the uncommitted lora working-tree changes (another chat's).
