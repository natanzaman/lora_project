# Phase 3 retest checklist (build a382ae0)

Covers: the new app behaviour of a382ae0 (P3-10, P3-11, P3-12 and the node fallback) and the P3-13 retest (F-slow-read-after-kill, F-late-drain). Conductor: Claude (records, runs Mac-side commands); the user does every physical action. Record results in `docs/phase3-hardware-session.md` as a new section, with the statuses VERIFIED / FAILED / UNVERIFIED. Raw evidence goes in `~/lora_hw_private/phase3b/` (outside the repo).

**There is no app logging.** Nothing under `App/` writes a log line, so a phone on USB gives container files only. The two clocks for P3-13 are the phone's swipe-left timestamps and, on the Mac, `meshctl watch` on a node plugged in over USB (what the mesh heard). Note the Mac's wall time at every action. If P3-13 is still unexplained after this run, the next step is a small `os.Logger` pass (link state, drain, no text content, no secrets); that needs a decision first.

## Preconditions
- Both nodes charged, set up on crew `fm2bf661da` (node A with the phone, node B on the Mac over USB for `meshctl watch`).
- Build: `xcodebuild -project MeshKitDemo.xcodeproj -scheme MeshKitDemo -configuration Debug -destination id=<hardware UDID> -derivedDataPath .build-xcode DEVELOPMENT_TEAM=<team> -allowProvisioningUpdates build`, then install and launch with `xcrun devicectl device install app` / `device process launch`. The destination needs the hardware UDID (`xcrun devicectl device info details --device <name>`), not the CoreDevice id; the team id is not committed. Bundle id `com.natanzaman.meshkitdemo`.
- Phone in a different crew now: use Leave, then join `fm2bf661da`.

## Part 1: new behaviour (a382ae0)

| # | Step | Expected | Status |
| --- | --- | --- | --- |
| 1.1 | Leave the phone's current crew, then join `fm2bf661da` by scanning the Mac-held invite's QR (as in the first run) | joined | |
| 1.2 | Open the invite on the phone; tap Share | share sheet offers AirDrop; the Mac receives the link | |
| 1.3 | Tap Copy link, paste into Notes on the phone within 60 s; again after 70 s | first pastes the link, second nothing | |
| 1.4 | Copy link, then paste on the Mac within 60 s (Universal Clipboard) | does NOT paste (local-only) | |
| 1.5 | Texts tab: swipe a received and a sent message left | received: Sent and Received times; sent: Sent time; nothing shown by default | |
| 1.6 | Leave crew: read the dialog | says the saved node PIN stays on the phone and the node keeps its PIN | |
| 1.7 | After Leave, pull the container over USB (`devicectl device copy from`) | no key, PIN or invite in plain text (as in step 2.3 of the first run); the PIN is in the Keychain only, so it cannot be inspected: UNVERIFIED | |
| 1.8 | Join again; node card | no new PIN prompt needed for a bonded node; if the app offers "PIN saved", that is the Keychain item surviving | |
| 1.9 | Turn phone Bluetooth off (Control Center) | banner "Bluetooth is off on this phone", the node card says so, not node/USB/PIN | |
| 1.10 | Turn Bluetooth on | banner gone, node reconnects by itself ("a few seconds") | |
| 1.11 | Settings > Privacy > Location Services > this app: Never. Map: "My position from" Phone | banner "Phone location is off ..." with the node-still-shares line; "Source in use: node"; dot from the node if it has a fix (needs a window or outdoors; indoors the dot may be absent, which is fine: record it) | |
| 1.12 | Set location back to While Using | banner gone; with Phone chosen, "Source in use: phone" and the dot returns (rebuild path; UNVERIFIED until seen) | |
| 1.13 | Node powered off or out of range, location Never, preference Phone | banner variant "...to see yourself on the map without the node" | |

## Part 2: F-slow-read-after-kill (P3-13)

Node A on the phone, phone near it. Mac: `meshctl watch` on B (log to `~/lora_hw_private/phase3b/`).

1. Crew screen: start "Set up this node" (a change that needs an Apply, for example a changed PIN), tap Apply.
2. About 5 s into Apply, force-quit the app (note the Mac time).
3. Reopen at once. Note the Mac time when the card shows "Reading the node's settings", and when it leaves that state or the Restart button becomes reachable.
4. Expect (from the first run): about 3 minutes in "Reading". Record the real figure. If B is also reachable, check on the Mac (`meshctl nodes` against A is not possible while A is on BLE) whether A rebooted by itself in that time; otherwise note that node-side cause stays unproven.
5. Repeat once with a 30 s wait before reopening, to see whether the delay depends on the wait.

Result to record: time stuck, whether Restart became reachable on its own, whether the node had restarted.

## Part 3: F-late-drain (P3-13)

1. Phone paired and connected, app in the foreground, B on `meshctl watch`.
2. From B (`meshctl send-text`) send three texts 20 s apart, noting the Mac time of each. Watch the phone without touching it.
3. For each text, read the phone's swipe-left time and compare it to the Mac send time.
4. Repeat with the phone locked, then with the app backgrounded for 2 minutes, then (the first-run case) after the phone's Bluetooth was toggled and the link came back.
5. If a text is late, force-quit and reopen and see whether it appears then. Record: send time, node-heard time (B log), phone shown time (timestamp), link state seen on the card at that moment.

A text that is delivered to the phone only after a relaunch, with the card showing "Connected", is a real bug; stop and write it up.

## Not covered here (still UNVERIFIED)
Fresh pairing with the generated PIN, abandoned new-PIN prompt, SOS, camera deny path, firmware 3 min throttle, outdoor GPS, long range and multi-hop (Phase 4), app-switcher snapshots (F-snapshot).

## Check closure (2026-12-03)

| Check (file:line) | State | Evidence or reason |
|---|---|---|
| docs/phase3-retest-checklist.md:22 step 1.7, container has no key/PIN/invite in plain text | PASS | docs/phase3-retest-session.md:32 (VERIFIED files, 2026-10-13 session) |
| docs/phase3-retest-checklist.md:22 step 1.7, Keychain PIN cannot be inspected | WAIVED (Natan 2026-12-03, not validated in real life) | Keychain contents not inspected |
| docs/phase3-retest-checklist.md:27 step 1.12, location back to While Using, banner, Source in use: phone | PASS | docs/phase3-retest-session.md:22 (VERIFIED) |
| docs/phase3-retest-checklist.md Part 1 other steps, Parts 2 and 3, empty result column | PASS or FAIL as recorded per step; not re-run | results live in docs/phase3-retest-session.md:5-34 (Part 1; 1.2, 1.13b, 3.1 FAILED), :30 and :46-50 (P3-13); the open remainder is closed in its own section at :165-180 |
| docs/phase3-retest-checklist.md:52 fresh pairing with generated PIN | WAIVED (Natan 2026-12-03, not validated in real life) | fresh pairing not run |
| docs/phase3-retest-checklist.md:52 abandoned new-PIN prompt | WAIVED (Natan 2026-12-03, not validated in real life) | abandoned PIN prompt not run |
| docs/phase3-retest-checklist.md:52 SOS | WAIVED (Natan 2026-12-03, not validated in real life) | SOS not run (docs/phase3-retest-session.md:155) |
| docs/phase3-retest-checklist.md:52 camera deny path | WAIVED (Natan 2026-12-03, not validated in real life) | camera deny not run |
| docs/phase3-retest-checklist.md:52 firmware 3 min throttle | WAIVED (Natan 2026-12-03, not validated in real life) | throttle not measured |
| docs/phase3-retest-checklist.md:52 outdoor GPS first fix | WAIVED (Natan 2026-12-03, not validated in real life) | outdoor fix not run (session.md:155) |
| docs/phase3-retest-checklist.md:52 long range and multi-hop | WAIVED (Natan 2026-12-03, not validated in real life) | Phase 4 field test, not run |
| docs/phase3-retest-checklist.md:52 app-switcher snapshots (F-snapshot) | WAIVED (Natan 2026-12-03, not validated in real life) | app-switcher snapshot not checked |
