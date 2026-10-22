# Festival measurement checklist (design D field data, festival end of week of 2026-10-26)

Goal: real-crowd numbers that decide between option 1 (stock firmware, the phone decrypts) and option 3 (our own firmware): how much stranger traffic there is, how well design D packets get through, losses while a phone is away, and battery. The crew keeps using the current festy release. Nothing here touches the crew's phones or nodes. Revised 2026-10-22 after two Fable reviews (`docs/briefs/per-person-decisions-fable-review*.report.md`); Natan: "go with the fable decisions".

Standing rules (`docs/hardware.md`):
- Never print, screenshot or commit a key, PSK, invite or PIN.
- Captures and coordinates stay in `~/lora_hw_private/festival-<date>/`, never in the repo.
- Never send anything to strangers.
- **Do not update the firmware on any node before or at the festival.** Every node stays on `v2.7.26.54e0d8d`. The 2.8 line (alpha) no longer passes undecryptable packets to the phone, so design D does not work on it (`docs/per-person-broadcast.md` section 1, N81).

## What decides option 1 or 3 (draft thresholds, Natan to approve before the festival)
Set before the data, so the data cannot be read either way.
- **T1, queue-fill time at peak:** `Q = 32 / r`, where `r` is the rate of all packets the node forwards to the phone that are not texts (strangers plus decoded positions and telemetry), from M1's `meshctl decode <dir> | wc -l` over the session length, evening peak session. Q is how long a phone can be disconnected before friends' updates start being dropped (N75). Option 1 is fine if Q >= 120 s; option 3 is favoured if Q < 30 s; in between, decide with T2 and T3.
- **T2, losses across a 15-min Bluetooth disconnect (M3):** the fraction of D2's beacons sent during the disconnect that reach the laptop on reconnect. Only D2's packets that D1 cannot decode count (D1 never holds keyD2): that is the case option 3 would keep in the node's database and option 1 loses from the queue. About 7 beacons per 15 min is a small sample: report it as "k of n". Option 1 is fine if at least half arrive; option 3 is favoured if none or one arrives.
- **T3, how often the crew's phones lose their node:** from the crew build's diagnostics log (decision 1, Task 3 build), count Bluetooth disconnects per phone per day and their length. If almost all disconnects are shorter than Q, T2 matters little.
- **Not decided by the festival (carry into the decision note):** whether 2.8 firmware restores the forwarding (N81, upstream ask); whether pings work by a phone-encrypted send (source read 2026-10-22: the node passes it through on 2.7.26, air test still needed); receipt load with 3 nodes.

## Before leaving
- [ ] Crew build (decision 1): the festy Task 3 build if it passed its gate and is merged by the evening before departure, else festy main `d2b972f`. Count the crew phones that need a reinstall over a cable; reinstall all of them or none. If a new build goes on, its `CFBundleVersion` is 2 (version stays 1.0) so phones can be told apart.
- [ ] Crew nodes back on the app crew (`fmf8d437aa`); FSTA and FSTB were left on `test-crew.invite`. Re-join from festy, and check that festy shows them configured.
- [ ] Design D nodes: D1 = spare R (`!5c276bfd`, T-Echo Plus), D2 = node A or B taken from the crew (recommended: without D2, M2 and T2 give nothing). If the crew keeps both, skip M2 and M3 and say so in the results.
- [ ] Throwaway keys `keyD1`, `keyD2` in `~/lora_hw_private/festival-<date>/`. Configure with `tools/configure-node.sh --layout crew-only --crew-file keyD1 --ble-pin-file <pin>` (and `keyD2`), then `--check-only`. Note each node's crew file first, for restoring later. D1 never gets keyD2.
- [ ] Both D nodes: `rebroadcast_mode` `ALL` (the crew-only layout writes it; `--check-only` confirms).
- [ ] Laptop: lora repo on branch `claude/individual-node-messaging-nvksk6` at a pushed commit, `git status --short` empty (otherwise use a separate worktree at that commit), `swift build` done, `tools/ref_python/.venv` present. Write into `~/lora_hw_private/festival-<date>/notes.md`: the `git rev-parse HEAD` line, the empty `git status --short`, and the `tools/ref_python/.venv/bin/python tools/bench/decrypt_foreign.py --self-test` line. Charger or power bank.
- [ ] All nodes fully charged. Write down the start battery of each node and each crew phone.

## M1. Air traffic at the site (most important; gives T1)
D1 on USB at camp: `meshctl record --port <D1 port> --out ~/lora_hw_private/festival-<date>/m1-<time> --duration 7200`. Run at least 3 sessions: day, evening peak, night.
Record each session's start, end and location (camp, near a stage). Afterwards, `meshctl decode <dir> | wc -l` gives the packets per session (all forwarded packets: use this for T1), and `decrypt_foreign.py <dir> --key-file keyD2 --show-strangers` counts the strangers. Expectation: the firmware's 25% channel-use limit caps the rate at about 1 packet per 3 to 4 s, so Q is likely near 100 s.

## M2. Design D reception in a crowd (context only)
Someone carries D2 on battery with no phone attached (it beacons every 120 s), and walks away from camp and back. Note the times and rough distances. D1 records as in M1.
Afterwards, `decrypt_foreign.py <dir> --key-file keyD2` gives the D2 positions received. Compare with the beacons expected (duration / 120 s). Report as a fraction, and the furthest point heard (rough, not coordinates). M2 does not separate option 1 from option 3: the radio path is the same in both.

## M3. Losses across a Bluetooth disconnect (N75; gives T2)
Over Bluetooth, not USB: the T1000-E turns Bluetooth off while a USB serial client is connected (`docs/hardware.md` 307, 423), so nothing may be on D1's USB during M3. D2 beacons within range of D1 throughout (at camp is fine).
1. Unplug D1's USB. `meshctl record --ble <D1> --out ~/lora_hw_private/festival-<date>/m3a-<time> --duration 600` (10 min connected, as a baseline).
2. When it ends, the laptop is disconnected. Wait 15 min; note the start and end times.
3. `meshctl record --ble <D1> --out ~/lora_hw_private/festival-<date>/m3b-<time> --duration 300`. The first frames are what the queue kept (at most 32 packets).
4. Afterwards: `decrypt_foreign.py m3b-<time> --key-file keyD2` and count D2's beacons stamped inside the 15-min gap: "k of n" for T2.
This opens a Bluetooth connection to a real node: Natan runs it. If time allows, repeat at the evening peak. The older serial variant is not used: it measures the serial 15-min "still connected" timeout, not a Bluetooth disconnect.

## M4. Battery (option 1 only)
- Crew phones (festy in the background as normal): battery % at the start, every few hours, and at the end. Note whether mesh was on.
- Nodes: battery at the start and end (`meshctl nodes`, or festy's node row).
- The release already receives every stranger packet over Bluetooth, so this is roughly option 1's phone cost. There is no option 3 comparison; read it as pass or fail for option 1 (does a phone last the day).

## Also note (crew, current release)
Any missed messages, a phone showing a stale friend, Bluetooth drops, and app restarts, with times. This is the release's first field test. Delivery receipts (`want_ack`) stay on: festy at MeshKit 0.5.0 has no switch for it and MeshKit's default is on; the design D nodes send no messages, so the crew's own texts are the only receipt-load data (P4-18). With the Task 3 build, its diagnostics log records these; copy it off each phone afterwards.

## After
- [ ] Copy every capture and the crew diagnostics logs to `~/lora_hw_private/festival-<date>/`. Delete `keyD1` and `keyD2` only AFTER the decrypts (captures cannot be decrypted without them).
- [ ] Restore the spare nodes to their crew files (`configure-node.sh`, then `--check-only`); D2 back to the crew.
- [ ] Write the numbers (counts and fractions only, no coordinates) into `docs/hardware.md` as a new step, and the M3 numbers into N75.
- [ ] Check T1 to T3, and list the open items above (2.8 firmware, pings, receipt load) in the decision note.
- [ ] Decide option 1 or option 3 with this data.
