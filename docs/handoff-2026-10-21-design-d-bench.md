```markdown
# Handoff: design D bench test, 2026-10-21 (done)

## Purpose
Proves design D (own channel per person, the receiving phone decrypts the channel layer) on real radios before any spec work, and measures N75 (to-phone queue loss). Plan: `docs/per-person-broadcast.md` section 3. Results: `docs/hardware.md` step 9; queue numbers in `decisions.md` N75. Progress log: `docs/progress-per-person-broadcast.md` (2026-10-21 bench block). Report recipient: session_01Pn59mVmsVmnfsfZz2zY2re.

## Git state
- /Users/natanzamanzadeh/lora_project, branch `claude/individual-node-messaging-nvksk6`, base `42e8acf`; the commit hash of this work is in the final report and the progress log.

## Results
- Step 3: `summary: decoded by the node 23, decrypted NODEINFO_APP 1, decrypted POSITION_APP 8, decrypted TELEMETRY_APP 1, undecoded, no key 34` (all 10 FSTB packets).
- Step 4: `summary: decoded by the node 7, decrypted POSITION_APP 3, decrypted PRIVATE_APP 11` (5 of 5 texts, 0 envelope failures).
- Pass criterion met.
- Step 5: 3 of 40 texts arrived (17, 18, 38); the queue was full of strangers and positions. Run 1 was invalid: the serial client counts as connected for 15 min after the port closes, and the queue drained into it.
- Step 6 UNVERIFIED (no request tool). Step 7 done: both nodes on `test-crew.invite` (`fm24e06ac2`), FSTA/FSTB, PINs unchanged.

## Checks
- `decrypt_foreign.py --self-test`: `self-test PASS`.
- `tools/check_secrets.py`: `973 tracked files, 0 finding(s)` (before commit).
- `tools/check.sh`: result in the progress log.

## Decisions
- Restore target `test-crew.invite` with names FSTA/FSTB, not the app crew `fmf8d437aa` (its key is not on the Mac). Natan said "go" on this recommendation. To reverse: re-join the crew from the festy app on each node.
- Kept each node's existing BLE PIN (saved unprinted to `lora_hw_private/designd-2026-10-20/pin-A.txt`, `pin-B.txt`), since neither PIN file matched.
- Step 5 rerun after a 16 min idle, with the procedure otherwise unchanged (free, inside the test).

## Not verified
- How many of the 36 queue texts handed to FSTB's node went on air; why 17, 18 and 38 survived; BLE disconnect versus serial; position request to a friend's node.

## Next
- Natan: re-join the app crew on FSTA/FSTB from the phone if the app tests need it.
- Optional N75 rerun over BLE, or with a third listener (R) to count what FSTB sends on air.
- Design decisions pending for Natan: `docs/handoff-2026-10-21-per-person-broadcast.md` "Decisions".
```
