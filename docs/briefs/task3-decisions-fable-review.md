# Fable second opinion: the four Task 3 decisions

Reviewed 2026-10-21 by Fable 5.1, effort high (read-only subagent of the lora hub) from `docs/briefs/task3-decisions-fable-review-brief.md`. MeshKit and spec read at tag 0.5.0, festy at 3987a4f, firmware at meshtastic/firmware `v2.7.26.54e0d8d`. Saved by the hub, condensed from the agent's report; file:line evidence kept.

## Summary
1. **T3R-1 (TIMESTAMP flag): agree with changes.** Set it (value 939, bench first), but the harm is bounded at about 15 min per lock loss (firmware stops broadcasting after a failed search), not hours. Reword the bench plan and F7.
2. **T3R-3 (own phone fix never "last seen"): agree with changes.** Shield the phone fix only while `.phone` feeds AND `phoneDenied` is false (rule 14's input), so a revoked permission still ages the fix.
3. **T3R-8 (NSLog mirror): agree.** Wrap it in `#if DEBUG`; phone tests run debug builds, release builds get no mirror.
4. **Minors: agree, one addition.** Fix T3R-5/6/7 now (T3R-7 must cover `.live` too, not only `.faded`); T3R-4 waits; F1 success is visible without it (`fix=` near 0 on a GPS-off node).

## 1. T3R-1: set TIMESTAMP (0x80) in `position.position_flags`
- Default flags 811 VERIFIED (`NodeDB.cpp:742-746`). The findings note's "0x100" is wrong (that is HEADING); TIMESTAMP is 0x80.
- After lock loss the node keeps broadcasting the last fix with a fresh `time` and the old `timestamp` (`PositionModule.cpp:205-214, 248-249, 417-433`; `GPS.cpp:1721`) until the search is declared failed: 15 min max, 5 min after an earlier failure (`GPSUpdateScheduling.cpp:99-123`). Then it zeroes the position (`GPS.cpp:1177-1186`, `MeshService.cpp:423-446`) and goes silent until the next lock (`PositionModule.cpp:426`, `NodeDB.cpp:2146-2149`). So without the flag the stale-live window is ~15 min (markers read "via mesh · 6 s"; "my location" stays on the stale node fix), not hours.
- With the flag: real age from the first stale packet; condition E drops the node 5 min after the real fix; RV-2/RV-3/RV3-D1 execute; festy needs no change. Rule 10 stays (nodes not re-applied send no stamp).
- `fixed_position` nodes send no `timestamp` even with the flag (`MeshService.cpp:433-436`, `TypeConversions.cpp:62-78`): F7 fails either way; reword it to "node with no lock for over 15 min goes silent; marker ages from its last packet".
- Airtime +5 bytes per position packet per 120 s.
- Change: (1) bench on node A: set flags 939 by hand; festy Check node must show no difference (plan does not name the field). With a lock, own lines show `gps=`; in a metal box for 25+ min, `fix=` stays near 0, `gps=` grows for up to ~15 min, then own packets stop; they resume with a fresh `gps=` after the lock returns; a second box run should end after ~5 min. (2) If `gps=` is non-zero: spec 13.3 row (exact value 939), 13.4 check id, vectors, Python reference, Swift (`NodeConfigPlan.swift:463-468`), `configure-node.sh`, tests. Optional separately: drop SPEED|HEADING (value 171). (3) Reword F7. (4) Keep rule 10.
- Risks: GNSS may give `timestamp` 0 (bench finds out); user-set flags get overwritten to 939; `MeshFixRecording.shouldReplace` with equal checked times not checked; one Apply with restart on A, B, R.

## 2. T3R-3: own phone fix and "last seen"
- A running Core Location session that delivers nothing with `distanceFilter = 5` means the phone has not moved; the fix is current. But festy's `phoneDenied` (`App/CrewModel.swift:212-216` → `selector.setPhoneDenied`, `LocationSourceSelector.swift:205`) can leave the source at `.phone` with a dead provider; that fix should still age.
- Change: `LocationPolicy.fixState(of:source:nowMs:phoneDenied: Bool = false)` (`LocationPolicy.swift:120-128`): `.phone` fix, `.phone` source, not denied → `.live` before the age check; selector passes `inputs.phoneDenied` at `:388`, `:398`. Tests: phone 20 min `.phone` → live; same denied → lastSeen; node 20 min `.node` → lastSeen; phone 20 min `.node` → lastSeen. Update rule 15 row and the doc comment.
- festy follow-up: `LocationManager` ignores `didFailWithError` (`App/LocationManager.swift:109`); map `kCLErrorDenied` to denied.
- Not now: a provider-health API. Leave the `RelayedFix` sibling (receiver cannot see the sender's provider).
- Not checked: whether festy can stop `LocationManager` while the selector source is `.phone`.

## 3. T3R-8: NSLog mirror
- Agree: `#if DEBUG` around `NSLog` in `DiagnosticsLog.write` (`App/DiagnosticsLog.swift:20`); P3-14 precedent (`decisions.md:153`). Nothing lost for tests (debug builds; the file survives a crash).
- Follow-up, not Task 3: ten other `NSLog("[Festy] …")` calls, several with Firebase `error.localizedDescription` (`App/CrewModel+Mesh.swift:320,351,400`, `App/Mesh/MeshEvents.swift:121,134,146`, `App/CrewModel.swift:298,840`, `App/Mesh/MeshRuntime+Events.swift:203`).

## 4. Minors
- T3R-5: fix now with the rate limit (log reconnect attempts 1-5, then every 10th). MeshKit's backoff ceiling (30 s vs 60 s at `Session.swift:172`) not verified.
- T3R-6: fix now: shape regex over every line; `gps` 0 → `none` (`Sources/FestyCore/MeshDiagnostics.swift:40-42`).
- T3R-7: widen: `RosterView.statusText` (`App/RosterView.swift:55-67`) says "Live" for `.live` and "Live, last fix N min ago" for `.faded` whatever the source; for a non-cloud source say "Via mesh" / "Via mesh · last fix N min ago".
- T3R-4: wait. `set_time_only` sets the RTC at NTP quality (`AdminModule.cpp:442-449`), and `time` is stamped at ≥ NTP (`PositionModule.cpp:206-207`); NTP does not replace GPS quality (`RTC.cpp:229-271`). So run F1 with the node's GPS off (triple press): success shows as own `fix=` dropping to ~0-2 s. Fix the `SessionTypes.swift:210` comment (contradicted by `Session.swift:885-898`) when T3R-4 lands.

## Firmware facts (v2.7.26.54e0d8d)
- VERIFIED (source): default flags 811; `timestamp` set only with 0x80, from the GPS solution time; `time` = RTC at send when quality ≥ NTP; phone `set_time_only` gives NTP quality and does not override GPS quality; broadcasting stops after a failed search (≤15 min, then 5 min); `fixed_position` sends `timestamp` 0 always.
- UNVERIFIED (on air): all of the above on T1000-E and T-Echo Plus; non-zero `timestamp` from the T1000-E GNSS; field search-timeout values; `RTC.cpp:265-268` refresh branch.

## Not checked
- Setting `position_flags` by hand via CLI/app; BLE single-client during the bench; `MeshFixRecording.shouldReplace` with equal checked times; MeshKit backoff ceiling; festy stopping Core Location while source is `.phone`; selector internals beyond `fixState` and `phoneDenied`; the lora working tree (another chat's Draft 10); hardware, Xcode.
