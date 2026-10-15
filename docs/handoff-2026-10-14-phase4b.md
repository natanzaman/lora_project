# Handoff report: Phase 4b bench session (2026-10-14)

- **Commit(s):** none. Working tree: `docs/phase4-bench-session.md` and this file are new and uncommitted; other chats have unrelated uncommitted changes in `Sources/`, `App/` and `docs/`, so commit only these two by explicit path. The app and `.build-orch/debug/meshctl` were built from a857d77 and not rebuilt; every result is for a857d77.
- **Checks run:** none (no code changed). xcodebuild for the device: BUILD SUCCEEDED, 2 known warnings (AppIntents metadata, interface orientations). meshctl build for a857d77 succeeded.
- **What was done:** F1, F13 (adapted, one phone), F3, F8, F2 (twice) run on real hardware; F4 started 16:05. Full numbers, tables and findings B1 to B12, H1 to H5 are in `docs/phase4-bench-session.md`. Raw logs: `~/lora_hw_private/phase4b/` (outside the repo).

## Results

| Test | Result |
| --- | --- |
| F1 burst | Measured (no pass/fail): 1 text 5 to 36 s; 4 texts 65 to 128 s (typed bursts of 4: 0 of 3 within 30 s); 8 texts saturate A's 16-slot TX queue, then the phone held receipts for 7.5 min |
| F13 phone away | A held 6 of 6 texts and handed them over in 7 s: PASS. Delivered 98 s after reconnect: FAIL vs 60 s |
| F3 | A answered position requests with the app killed and with the phone off: PASS. Phone-off text delivered 6 s after reopening: PASS. Force-quit text: 1 of 2 lost (B10, not reproduced) |
| F8 | Reconnect by itself and both texts delivered: PASS (in-range time not measured) |
| F2 | Phone side PASS 12 of 12 locked 56 min. Delivered on B: FAIL 9 of 12 |
| F4 | Running, ends 2026-10-15 |

## Decisions
- Made: F13 adapted (B on the Mac sends, Jewsy's Bluetooth off), because only Jewsy was available. Reverse: repeat with the iPhone 13 paired to B.
- Made: F2 rerun started from the Terminal tab so it survives a session end. Reverse: n/a.
- Needed from the user: none now. Recommendation for 4c: fix the receipt path first (B1, B5, B6, B7, B9, B12), not only the sender's pacing.

## Open findings, in 4c order (details in the session record)
1. **B12/H5** A to B receipts lost about two thirds of the time while B to A texts are not. Add `--log-packets` to `meshctl send-text`, then repeat 12 texts to tell air loss from a B-side drop.
2. **B1** after the phone sees A's queue at 0 free, it wrote nothing for 7.5 min (hypothesis; read `Session.swift` slot gating: `freeSlots`, `SlotWaiter`, `unanswered`).
3. **B5/B6** a duplicate of an already receipted text must re-trigger its receipt; a late receipt must revive a "failed" text.
4. **B2/B7/B9** batch and jitter receipts, one envelope for everything handed over at a reconnect.
5. **B10** force-quit text lost once in two runs; read the firmware phone-queue handling and the app's state restoration.
6. **H1** meshctl resumes unfinished texts from earlier runs; use a fresh `--state-dir` per run or add a skip flag. **H2/H3** `nodes --json` lacks channel utilization and airUtilTx; `watch --json` receipts have no msg ids.
7. Smaller: B3 (bench is busy: about 50 strangers in 25 min), B4 (check the "no receipt" UI), B8 (app cycles reconnect while Bluetooth is off), B11 (bubble shows arrival time, details show both).
8. Festy hand-over list (7 items) is in the session record, section "For the festy integration".

## Not verified
- B's side of the delivered tick in F3 and F8 (listener not running then); F13 "heard while away" for a longer gap; F1 with a quiet channel; the meaning of `packet.rejected.32` (probably firmware queue full).
- N50 fix target (4 texts delivered within 30 s, 3 of 3) has no passing run yet.
- F5, F6, F7, F9 to F12 not started (outdoor or day tests).

## Next chat
- **Tomorrow, F4 close-out:** ask the user to plug B into the Mac and unlock Jewsy, ask before `meshctl nodes` on B, pull the phone log with `devicectl` (container "Library/Application Support"), run `tools/field_report.py`, add the %/h numbers to the session record, then commit the two docs when the user says so.
- **Then 4c (software):** the receipt-path batch above. Brief to `docs/briefs/phase4c-*.md`, implementer on Sonnet per CLAUDE.md, tests first for B1, B5 and B6, exit review, then repeat F1 and F2 on hardware.
