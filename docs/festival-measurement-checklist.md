# Festival measurement checklist (design D field data, festival end of week of 2026-10-26)

Goal: real-crowd numbers that decide between option 1 (stock firmware, the phone decrypts) and option 3 (our own firmware): how much stranger traffic there is, how well design D packets get through, losses while a phone is away, and battery. The crew keeps using the current festy release. Nothing here touches the crew's phones or nodes.

Standing rules (`docs/hardware.md`):
- Never print, screenshot or commit a key, PSK, invite or PIN.
- Captures and coordinates stay in `~/lora_hw_private/festival-<date>/`, never in the repo.
- Never send anything to strangers.

## Before leaving
- [ ] Crew nodes back on the app crew (`fmf8d437aa`); FSTA and FSTB were left on `test-crew.invite`. Re-join from festy, and check that festy shows them configured.
- [ ] Spare node for design D: R (`!5c276bfd`, T-Echo Plus), or one of A or B if the crew does not need it. Two design D nodes are best: D1 on the laptop, D2 carried.
- [ ] Throwaway keys `keyD1`, `keyD2` in `~/lora_hw_private/festival-<date>/`. Configure with `tools/configure-node.sh --layout crew-only --crew-file keyD1 --ble-pin-file <pin>` (and `keyD2`), then `--check-only`. Note each node's crew file first, for restoring later.
- [ ] Laptop: lora repo on this branch, `swift build` done, `tools/ref_python/.venv` present, and `tools/ref_python/.venv/bin/python tools/bench/decrypt_foreign.py --self-test` passes. Charger or power bank.
- [ ] All nodes fully charged. Write down the start battery of each node and each crew phone.

## M1. Air traffic at the site (most important)
D1 on USB at camp: `meshctl record --port <D1 port> --out ~/lora_hw_private/festival-<date>/m1-<time> --duration 7200`. Run at least 3 sessions: day, evening peak, night.
Record each session's start, end and location (camp, near a stage). Afterwards, `meshctl decode <dir> | wc -l` gives the packets per session, and `decrypt_foreign.py <dir> --key-file keyD2 --show-strangers` counts the strangers. Expectation: the firmware's 25% channel-use limit caps the rate at about 1 packet per 3 to 4 s.

## M2. Design D reception in a crowd
Someone carries D2 on battery with no phone attached (it beacons every 120 s), and walks away from camp and back. Note the times and rough distances. D1 records as in M1.
Afterwards, `decrypt_foreign.py <dir> --key-file keyD2` gives the D2 positions received. Compare with the beacons expected (duration / 120 s). Report as a fraction, and the furthest point heard (rough, not coordinates).

## M3. Losses while away (N75, BLE matters most)
- Simple version: if a spare iPhone with the MeshKit demo app is along, connect it to D1 over Bluetooth, background it, lock it for 30 min, then open it. Note whether the feed stalled or shows gaps.
- Serial version: stop D1's `record`, wait at least 16 min (the firmware keeps a serial client "connected" for 15 min), keep D1 unconnected for 15 more min, then `record` again. The first frames show what the queue kept (at most 32 packets).

## M4. Battery
- Crew phones (festy in the background as normal): battery % at the start, every few hours, and at the end. Note whether mesh was on.
- Nodes: battery at the start and end (`meshctl nodes`, or festy's node row).

## Also note (crew, current release)
Any missed messages, a phone showing a stale friend, Bluetooth drops, and app restarts, with times. This is the current release's first field test.

## After
- [ ] Copy every capture to `~/lora_hw_private/festival-<date>/`. Delete `keyD1` and `keyD2` only AFTER the decrypts (captures cannot be decrypted without them).
- [ ] Restore the spare nodes to their crew files (`configure-node.sh`, then `--check-only`).
- [ ] Write the numbers (counts and fractions only, no coordinates) into `docs/hardware.md` as a new step, and the M3 numbers into N75.
- [ ] Decide option 1 or option 3 with this data.
