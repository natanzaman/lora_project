# Phase 3 retest session (build a382ae0, 2026-10-08)

Conductor: Claude; the user held the phone and did every physical action. Checklist: `docs/phase3-retest-checklist.md`. Raw logs: `~/lora_hw_private/phase3b/` (B on USB `/dev/cu.usbmodem1301`, A with the phone). Statuses: VERIFIED / FAILED / UNVERIFIED. Times are Mac wall time unless stated. Crew `fm2bf661da` (throwaway), joined from a Mac-shown QR (deleted after).

## Part 1 so far

| # | Step | Observed | Status |
| --- | --- | --- | --- |
| 1.1 | Leave old crew, join `fm2bf661da` by QR | joined | VERIFIED |
| (setup) | Node card | "This node is set up for your crew", but "Check node" greyed: no saved PIN on the phone (lost on the first run's leave). Generated a new PIN: 1 difference, restart, back to Done. No iOS PIN prompt and no notice after the PIN change (again) | VERIFIED; F-check-disabled-no-reason |
| 1.2 | Share | Button highlights like pressed; no share sheet, nothing opens, invite stays visible | FAILED; F-share-nothing |
| 1.3 | Copy link, paste on phone | pasted within 60 s; nothing after 70 s | VERIFIED |
| 1.4 | Paste on the Mac after Copy | did not paste (local-only) | VERIFIED |
| 1.5 | Swipe-left timestamps | Hidden until swiped. Received text: "Sent 9:07 PM / Received 9:07 PM". Sent text: "Sent 8:50 PM" (B heard it at 20:50:24). Minute resolution only | VERIFIED; F-minute-resolution, F-swipe-anywhere |
| (text) | A to B (phone text, B as crew peer) | B heard 2 packets from A at 20:50:24 and 20:50:48; text shows Delivered | VERIFIED |
| (text) | B to phone "retest-1 from B" | B: queued 21:07:55, handedToNode 21:07:55, attempt 2 at 21:08:15, heardOnMesh 21:08:32, delivered 21:08:33 (38 s). Phone: received within 21:07 ("pretty quick", user) | VERIFIED; the 38 s to B's "delivered" is the phone's receipt, not the text |
| 1.9 | Bluetooth off (Control Center) | Banner at top and node card both: "Bluetooth is off on this phone / Turn it on in Control Center or Settings." No node/USB/PIN text | VERIFIED |
| 1.10 | Bluetooth on | Reconnect fast the first time (user: "fixed pretty fast"); longer the second time (60 s off). In between the card showed a red "Could not connect to the node. The connection did not come up" with the USB and PIN advice, then Connected | VERIFIED (reconnect); F-transient-connect-error |
| (text) | B to phone while phone Bluetooth off, "btoff-1 from B" | B: queued 21:25:21, attempt 2 at 21:25:47, delivered 21:25:55; text appeared on the phone (user) | VERIFIED |
| (text) | Same with 60 s off, "btoff-2 from B" | B: queued 21:27:41, attempts at 21:28:04 and 21:28:54, delivered 21:29:08 (14 s after attempt 3; user turned Bluetooth on about 21:28:40, reconnect took longer). Nothing lost; no relaunch needed | VERIFIED |
| 1.11 | Location Never (Map picker was on **Node**, not Phone) | Banner (all tabs) "Phone location is off / Your map position comes from your node. Your node still shares ... Turn on the phone's location in Settings > Privacy to use it instead."; Map "My position: from the node, 4 min ago", "Source in use: node"; Status "Location source: node", GPS fix "4 min ago, 13 satellites" (A has an indoor fix this time); all of B's texts present. The phone-chosen fallback was NOT exercised | VERIFIED (wording, node source); fallback UNVERIFIED |

## Findings

- **F-share-nothing** (app, bug): `ShareLink` in `InviteReveal` does nothing on the phone (not a hide-on-inactive problem). Fix: present `UIActivityViewController` through UIKit; try in the Simulator first.
- **F-check-disabled-no-reason** (app, minor): "Check node" is disabled with no saved PIN and says nothing about why.
- **F-minute-resolution** (app, minor): DECIDED by the user: no seconds, keep minute resolution. Finer timing for P3-13 comes from the Mac-side logs and from P3-14 (logs). Sent texts still have no delivered time (delivery store keeps sent and updated times only).
- **Message updates** (user, 2026-10-08): the user wants some changes to the messages, to be specified after the Part 1 to 3 tests; not started.
- **F-swipe-anywhere** (app, UX, user): the user wants iMessage-style reveal: drag left anywhere on the chat screen to show every message's time at once, not a per-message swipe.
- **F-transient-connect-error** (app, UX, user): after Bluetooth comes back the card flashes "Could not connect to the node: the connection did not come up" with USB/PIN advice, then recovers by itself. It is misleading (the node is fine). The user also finds "attempting to reconnect" too small and the "could not reconnect" wording alarming. Fix for the app chat: no error card while a reconnect is still being retried or Bluetooth is just starting; show a clear, larger "Reconnecting..." state; show an error only if the link stays down after a set time, with wording that does not blame the node.
- **F-banner-too-big** (app, UX, user): the location banner fills the screen on every tab and cannot be closed, which hurts users who do not want to share location with the app. Wanted: closable (remembered until the permission changes), one title line "Phone location is off" in the current font and size, then two short separate lines. Proposed text: "Your map position is still shown from your node." / "Turn on location in Settings to use your phone's GPS instead." (the user's wording said "phone location sharing"; the app never sends the phone's GPS to the crew, so that wording was not used). The earlier "node still shares your position with the crew" line is dropped unless the user wants it behind a "More" link.
