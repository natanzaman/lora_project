# Phase 3 supervised hardware session

Owner: the Phase 3 hardware chat (2026-10-08, Sonnet 5.5). Conductor and recorder: Claude; the user held the phone and nodes and did every physical action. Statuses: **VERIFIED** (observed, evidence given), **FAILED**, **UNVERIFIED** (not run or not provable). Raw evidence: `~/lora_hw_private/phase3/` (outside the repo, mode 700).

Tree: `0652acd`. Build: Debug, signed (team passed on the command line, not committed), no simulated-node launch arguments (real BLE, Keychain, CoreLocation). Phone: iPhone 16 Pro, iOS 26.7.1, Developer Mode. Mac: macOS 15.7.3, Xcode 16.4. Nodes: A `!f1b1cefe` (FSTA), B `!0a655e95` (FSTB), fw 2.7.26.54e0d8d. R / FSTR never touched.

Placement (user, 2026-10-08): spot A = Mac room with node B; spot B = another room with the phone and node A. Phone off USB during the BLE steps (no live logs; container pull and logs only while it is on the cable).

## Step 0: preconditions

| # | Step | Expected | Observed | Status | Evidence |
| --- | --- | --- | --- | --- | --- |
| 0.1 | Identify A over USB, factory reset (`--factory-reset-device`) | region UNSET, default name, new key pair later | 16:42:36 A `!f1b1cefe` fw 2.7.26 owner FSTA, region US before; after reset region UNSET, "Meshtastic cefe", back on USB in about 13 s | VERIFIED | `A-info-pre-reset.raw.txt`, `A-info-after-reset.raw.txt` |
| 0.2 | Same for B | same | 16:43:14 B `!0a655e95` before: region US; after: UNSET, "Meshtastic 5e95" | VERIFIED | `B-info-*-reset.raw.txt` |
| 0.3 | Final reboot over USB, unplug, reboot with the cable out (F5) | BLE pairing possible | A: reboot sent 16:43:47, unplugged and rebooted by the user (about 16:49). B: same, user reboot after unplug (about 16:50) | VERIFIED | user report |
| 0.4 | macOS Bluetooth: old A/B pairings forgotten | no stale bonds | user removed all node devices from macOS Bluetooth before the resets | VERIFIED | user report |
| 0.5 | Signed Debug build for the phone | builds, installs, launches | first attempt exit 70 (CoreDevice id is not an xcodebuild destination; used the UDID); second build exit 0; installed and launched 16:50:38 | VERIFIED | `xcodebuild-device.log` |

## Step 1: pair A, create crew, set up (phone iPhone 16 Pro, node A)

| # | Step | Expected | Observed (times approximate, from the user's stopwatch unless noted) | Status | Evidence |
| --- | --- | --- | --- | --- | --- |
| 1.1 | Pair A from the app (iOS PIN prompt, factory default PIN) | prompt, bond | Paired in about 1 s after the PIN, about 3 s total | VERIFIED | user report |
| 1.2 | Create crew; card "this node is not set up for your crew yet" with a "Set up this node" button | card | Card appeared after creating the crew; the button scrolled to the setup section | VERIFIED | user report |
| 1.3 | Generate PIN (never shown in this file), Check node | differences listed | "9 settings differ" (same 9 as meshctl `--check-only` on B: channel name/psk/precision, region, channel_num, broadcast secs, smart distance, fixed_pin, telemetry interval) | VERIFIED | user report; B list in `B-configure-node-outputs.txt` |
| 1.4 | Apply and restart; new-PIN prompt on `bluetooth.fixed_pin` change | prompt within about 90 s | Restart about 60 s. **No iOS prompt appeared** (bond made at first pairing survived the PIN change). The app ended on "Done. The node is set up for your crew". The user had already tapped Apply before the warning, so the 90 s abandon path was not exercised. Whether the generated PIN works for a FRESH pairing was not tested | VERIFIED (no re-prompt); new PIN on a fresh pairing UNVERIFIED | user report |
| 1.5 | Reconnect card (N23) | offered when the handshake shows not configured right after setup | Not distinguishable from the "set up this node" card in this run | UNVERIFIED | |

## Step 2: persistence (P3-2)

| # | Step | Expected | Observed | Status | Evidence |
| --- | --- | --- | --- | --- | --- |
| 2.1 | Background 10 s, foreground | same state | Back where it was, still connected, no prompt | VERIFIED | user report |
| 2.2 | Swipe-quit, relaunch | crew, pairing persist; reconnect without prompt | Reconnected to A by itself, settings check ran, "connected", no prompt | VERIFIED | user report |
| 2.3 | Pull the debug container over USB (`devicectl`, app-state.json, node-marks.json) and scan for secrets | no key, PIN or invite | Both files hold only crew key id, crew name length 11, paired node number and peripheral id, location preference and `incoming: 0`; `nodes: []`; no 64-hex, no long base64, no 6-digit number, no "invite/key/pin/psk" text. `delivery-*.json` absent (no texts sent yet). Splash-screen snapshots in the container were NOT pulled (they may contain screen content; see F-snapshot) | VERIFIED (state files); delivery file checked later | `container-2/`, `container-3/` |

## Step 3: node B on the same crew, texts both ways

| # | Step | Expected | Observed | Status | Evidence |
| --- | --- | --- | --- | --- | --- |
| 3.1 | The app has no way to copy or share the invite (QR and unselectable text only) | copy/share | No copy button; tapping or holding the QR or link does nothing. User: the link should be copyable/shareable, the QR for camera only | FINDING F-copy | user report |
| 3.2 | Workaround: Leave crew on the phone, join the throwaway crew `fm2bf661da` (from `lora_hw_private/live/other-crew.invite`) by QR scan of a code the Mac displayed (CoreImage tool, image deleted after) | join | Universal Clipboard paste into the secure field did NOT work; QR scan joined the crew. A then needed 3 settings (channel name, psk, fixed PIN), restart, no PIN prompt, Done. Camera permission wording not captured | VERIFIED (QR scan, leave+join, second setup of A); camera prompt wording UNVERIFIED | user report; `app-state.json` crew id matches |
| 3.3 | B joined via `meshctl configure-node` from the Mac (`--ble <id>` by explicit id; macOS dialog with the factory PIN) | 9 differences, then clean | check-only: 9 differences; apply: 7 writes, "commit: no answer from the node; a discard reboot was confirmed, so the readback is the saved configuration", "readback: configured"; second check-only on a fresh connection: "everything matches", no dialog | VERIFIED (B state); wording FINDING F-commit-wording | `B-configure-node-outputs.txt` |
| 3.4 | Phone to B text `p2b-1` (broadcast; the app offers no direct send) | all states | User: whole delivery in 5 to 10 s. B decoded it at 17:59:42.79 from A, 0 hops, SNR 6.0 | VERIFIED | `B-watch.log` |
| 3.5 | B to phone `b2p-1` (meshctl crew text) | all states | queued 18:04:36.85; handed to node +0.17 s; heard on mesh +4.0 s; delivered to A +6.5 s, attempt 1. Phone showed it in under 5 s | VERIFIED | `B-send-1.log` |
| 3.6 | Through one extra wall or floor | | Nodes were in different rooms (about 5 to 10 m, one or two walls) for all of the above. A deliberate floor test was not run | UNVERIFIED (extra wall/floor) | |

Placement note: during 3.4/3.5 the nodes were physically swapped relative to the plan (B with the phone, A on the Mac table, the phone linked to A and the Mac to B across a wall). The radio path between the nodes was the same. They were swapped back before step 4.

## Step 4: map and "Where are you?"

| # | Step | Expected | Observed | Status | Evidence |
| --- | --- | --- | --- | --- | --- |
| 4.1 | Map, "Node" source for A (indoors) | dot only with a fix | "my position: none; go outside for GPS". Indoor GPS on A: no fix. B had an indoor fix (about 1 min after boot: yes) | VERIFIED | user report, `B-watch.log` |
| 4.2 | Map, "Phone" source | phone and node dots | Two dots (phone and the connected node); "location updated now" | VERIFIED | user report |
| 4.3 | B's dot before the first ping | appears after B's position broadcast | Absent about 10 min after B's setup (before the placement was corrected) | observation | user report |
| 4.4 | First "Where are you?" (A to B) | reply in under about 5 s | B received the direct request at 18:19:47.83 (0 hops, SNR 12.0); B's dot appeared in "less than a few seconds" | VERIFIED | `B-watch-2.log` |
| 4.5 | Second tap | refused inside the app gate | User waited 3 min 44 s, so the refusal inside 3 min was not seen. After the second tap (B received it 18:23:31.57) the app said "wait 30s before asking again" and greyed the button; the second reply updated the node on the map | VERIFIED (30 s gate, second reply after 3 min 44 s); refusal inside 3 min UNVERIFIED; firmware 3 min throttle UNVERIFIED on air | `B-watch-2.log` |

## Step 5: locked phone, notifications, force-quit

| # | Step | Expected | Observed | Status | Evidence |
| --- | --- | --- | --- | --- | --- |
| 5.1 | Phone locked 8 min in the house; B sends `lock-1`, `lock-2` | arrive; receipts return | lock-1: queued 18:26:12.74, handed +0.17 s, heard +2.9 s, delivered +5.7 s (receipt sent while locked). lock-2: handed +0.17 s, heard +12.4 s, delivered +13.5 s. Both appeared in the app (0 hops) | VERIFIED | `B-send-locked.log` |
| 5.2 | Notifications while locked | | None; the app has no notification code (only `bluetooth-central`) | NOT IMPLEMENTED | code grep; user: nothing on the lock screen |
| 5.3 | Informal range run: the user took the phone and A half a mile away (suburban street) while lock-3 was sent | | lock-3 (18:29:10): handed, heard on mesh at attempt 2 (+20 s), no delivery within 45 s (meshctl then stopped). Not shown on unlock at home; the app said (user, unsure) connected. It appeared after the force-quit and reopen, together with fq-1. Not a controlled test | UNVERIFIED (range); finding F-late-drain | `B-send-locked.log` |
| 5.4 | Force-quit the app, B sends `fq-1`, reopen | text waits on the node and shows after the next handshake | fq-1: queued 18:40:35.99, handed +0.29 s, heard +11.1 s (and attempt 2), no delivery while the app was closed (expected). On reopen the app reconnected by itself and showed `lock-3` and `fq-1` | VERIFIED | `B-send-forcequit.log` |

## Step 6: reconnect (short range only)

| # | Step | Expected | Observed | Status | Evidence |
| --- | --- | --- | --- | --- | --- |
| 6a | Node A power cycle, app open | automatic reconnect | App stayed on "Connecting" with the card "Could not connect to the node. The connection did not come up" for more than 1 min. After A was switched on again it reconnected "after a few seconds" by itself, no prompt, no relaunch | VERIFIED | screenshot 1 (user), not stored in the repo |
| 6b | Phone Bluetooth off 15 s, then on | automatic reconnect | While off: "Connection lost, reconnecting (attempt 4)" with the same generic card (no "Bluetooth is off" text). After turning it on it reconnected by itself | VERIFIED; finding F-bt-off-wording | screenshot 2 |
| 6c | Link broken by foil around A for about 60 s | automatic reconnect | "Connecting" with the same card as 6a. Out of the foil it reconnected by itself | VERIFIED | screenshot 3 |
| 6d | The Reconnect action after stop()/start() | works | Not reachable from the UI in this run (the card with Reconnect only showed for the not-configured case, step 9) | UNVERIFIED | |

## Step 7: permissions

| # | Step | Expected | Observed | Status | Evidence |
| --- | --- | --- | --- | --- | --- |
| 7.1 | Location "Never" | no crash, message | Map still works; banner "No position fix yet. The node needs a GPS fix outdoors, or allow the phone's location when no node is paired"; "Source in use: phone" stays selected; "Where are you?" still available. Banner never says location is denied | VERIFIED (no crash); finding F-denied-wording | screenshot 4 |
| 7.2 | Back to "While Using the App" | dot returns | "My position: from the phone, 1 s ago", dot back on opening the Map | VERIFIED | screenshot 5 |
| 7.3 | QR scan (allow path) | scan joins | Done in step 3.2 (scan joined the crew). Camera prompt wording not captured; camera deny path not run | VERIFIED (allow); UNVERIFIED (deny, prompt wording) | |

## Step 8: marked-node recovery on a real node (the exit-review fix)

| # | Step | Expected | Observed | Status | Evidence |
| --- | --- | --- | --- | --- | --- |
| 8.1 | Force-quit during "Applying", relaunch | persistent "may hold an unsaved change" card | After relaunch the red card was on screen (headline "This node may hold an unsaved change: power-cycle it"). The node line said "Reading the node's settings" for about 3 minutes (6:59 to 7:02 phone clock) with the setup section hidden ("Connect to a node first"), then "Connected". Which Apply stage the kill hit was not recorded | VERIFIED (card persists); finding F-slow-read-after-kill | screenshots 6 to 8 |
| 8.2 | Check node | reports the unconfirmed state | "The node did not confirm an earlier change. An earlier change may be half-saved: power-cycle the node." plus a bullet pointing at "Restart the node and set it up". The row "This node is set up for your crew" stayed above it (F-stale-status). The red card text did not mention the Restart button (F-mark-card-wording) | VERIFIED | screenshots 9, 10 |
| 8.3 | "Restart the node and set it up" | Done, mark cleared | Dialog "Restart Meshtastic_cefe and set it up? The node restarts, which takes about a minute. Keep the phone close." then a stage "Node restarting, about a minute. iOS may ask for the node's NEW six-digit Bluetooth PIN: enter the one you set." No iOS prompt. Done ("This node is set up for your crew") about 5 s after the user confirmed (user estimate); red card gone. `node-marks.json` pulled over USB afterwards: `nodes: 0` | VERIFIED | screenshots 11, 12; `container-4/` |
| 8.4 | On-node truth afterwards | | Only the app's own Check node/Done (the Mac never connects to A). No independent node-side read | UNVERIFIED (independent) | |

## Step 9: leave the crew and re-create

| # | Step | Expected | Observed | Status | Evidence |
| --- | --- | --- | --- | --- | --- |
| 9.1 | Leave crew (dialog: "Leave this crew? This removes the invite, the saved Bluetooth PIN and the crew's texts from this phone") | old delivery file removed, no old texts | Chats gone in the UI. Over USB: `delivery-2bf661da.json` absent, `app-state.json` has the NEW key id and `incoming: 0`, `node-marks.json` empty, no 64-hex | VERIFIED | `container-4/`, `container-5/` |
| 9.2 | Create a new crew | card that node A is not set up for it | The N23 card appeared: "This node is not set up for your crew yet ... If you just set this node up, try Reconnect first: its settings may have been read incompletely" with Reconnect and "Set up this node" buttons | VERIFIED (card and wording); Reconnect itself not tapped | screenshot 14 |
| 9.3 | Delivery file contents (checked before leaving) | no key, PIN or invite | `delivery-2bf661da.json`: 2 outbound entries, keys are message fields only, no 64-hex, no long base64, no 6-digit number, no invite/psk text | VERIFIED | `container-4/` |

## Timings (approximate, user stopwatch unless a log is named)

- Apply on node A: restart about 60 s (first setup); the second setup (3 settings) similar. Time from tapping Apply to the restart message and the commit itself were not timed.
- New-PIN iOS prompt: never appeared (3 setups, plus the restart recovery).
- Texts, B to phone (log): queued to handed 0.17 s, heard 4.0 s, delivered 6.5 s (b2p-1); locked phone: heard 2.9 s and delivered 5.7 s, and 12.4 s and 13.5 s.
- Phone to B: whole delivery in 5 to 10 s (user); B decoded it 17:59:42.
- Position reply: B received the request at 18:19:47.83; the dot appeared in "less than a few seconds" (user).
- Reconnect after node power cycle: "a few seconds" after power-on (user); after Bluetooth toggle and foil: automatic, not timed.

## Findings

Classes: app, library (Sources/MeshKit or meshctl), firmware, spec ambiguity, test procedure. "Fixed in the working tree" means the follow-up brief `docs/briefs/phase3-hw-fixes.md` (gate result in the handoff).

| id | class | severity | finding | action |
| --- | --- | --- | --- | --- |
| F-copy | app, product | decision | The invite link cannot be copied or shared (QR and unselectable text only). User wants a copyable/shareable link, QR for the camera only | needs the user's design decision (clipboard expiry, ShareLink); not fixed |
| F-timestamps | app, product | feature | Texts have no timestamps. User wants them hidden at the right and shown on a left swipe | not fixed; next app chat |
| F-keyboard | app | minor | The keyboard could not be dismissed and the tab bar was unreachable (Texts); app restart needed | best-effort fix in the working tree (`scrollDismissesKeyboard`, keyboard Done button); UNVERIFIED, not reproduced |
| F-blank-text | app | minor | A space-only text is sent and retried | fixed in the working tree (`DraftText`) |
| F-commit-wording | library (meshctl) | minor | "a discard reboot was confirmed" printed for a commit with no answer but a restart seen (`commitEvidence verifiedByRestart`); data was right | fixed in the working tree (wording only); N14 stays open |
| F-mark-card-wording | app | minor | The red card says "power-cycle it" and never points to the Restart button | fixed in the working tree |
| F-stale-status | app | minor | "This node is set up for your crew" stays above the unconfirmed-change warning | fixed in the working tree |
| F-slow-read-after-kill | app or node | minor to moderate | After a force-quit during Apply the app stayed in "Reading the node's settings" for about 3 minutes with the Restart button unreachable | OPEN: needs a repeat with logs (phone on USB) to tell node from app; no fix |
| F-late-drain | app | moderate | `lock-3` reached the mesh but showed in the app only after a force-quit and reopen, although the app looked connected. Cause not isolated (node held it, or the link had been dropped) | OPEN; needs a controlled test with timestamps (see F-timestamps) |
| F-bt-off-wording | app | minor | With the phone's Bluetooth off the card still talks about the node, USB and PIN; it never says Bluetooth is off | not fixed (needs a Bluetooth-state signal from the transport); decisions.md |
| F-denied-wording | app | minor | With location denied the banner does not say denied or point to Settings, and "Source in use: phone" stays | not fixed; decisions.md |
| F-no-reprompt | observation | none | A changed `bluetooth.fixed_pin` never made iOS ask for a PIN (bond kept) | the "new PIN prompt within 90 s" path of step 1 is unreachable this way; step 8's abandoned-prompt case is covered by force-quit instead |
| F-pin-lost | app, design | minor | Leaving a crew deletes the saved PIN while the node keeps it; a fresh pairing (forgotten bond) would then need a PIN the app no longer has | decisions.md (user decision: keep, or tell the user to factory reset) |
| F-snapshot | app | to check | iOS app-switcher snapshots in the container can contain whatever was on screen; only the invite text is `privacySensitive()` | UNVERIFIED (snapshots not pulled) |
| F-A-gps | hardware | none | A (T1000-E) had no GPS fix indoors, so its own position stayed empty; B had an indoor fix about 1 min after boot | none |
| Tool | procedure | none | `xcodebuild -destination id=` needs the hardware UDID (not the CoreDevice id); `timeout` is absent on macOS | noted |

## Not tested (UNVERIFIED), and deferred to Phase 4

UNVERIFIED in this session: a fresh BLE pairing with the generated PIN (the bond was never forgotten); the 90 s abandoned new-PIN prompt; the Reconnect action after stop()/start() (N23's button was shown but not tapped); camera permission wording and the camera deny path; the SOS flow (never confirmed, by rule); the firmware's 3-minute position-reply throttle on air; a refusal of a second "Where are you?" inside the app's 30 s gate other than the greyed button; independent node-side read of A after recovery (the Mac never connects to A); an extra wall or floor; outdoor GPS on A; F-snapshot.

Deferred to Phase 4 (not tested): long range, outdoor, multi-hop. (An informal half-mile walk with the phone and A happened; it is logged as UNVERIFIED for range.)

## Final state

Nodes A and B are both configured for the throwaway crew `fm2bf661da` (crew-only plan); the phone is in a NEW crew (key id differs) so A no longer matches the app's crew; A's saved PIN on the phone was deleted by leaving the crew. B's BLE PIN file: `lora_hw_private/phase3/ble-pin-B.txt` (mode 600). The Mac is paired with B only. R untouched.
