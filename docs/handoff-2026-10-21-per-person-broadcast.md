# Handoff: per-person broadcast research, chat 1, 2026-10-21

## Purpose
Natan wants each person to broadcast their own location and events so that any number of friends and crews can receive them, with no friend cap (Natan, 2026-10-20: "i would prefer not limiting users to a cap of friends"). This research picks the mesh design before any spec work. The candidate is design D: each person has their own channel, and the receiving phone decrypts the channel layer itself. Full picture: `docs/per-person-broadcast.md`. lora rules apply (spec is normative; real-device steps need Natan).

## Git state (2026-10-21T01:50Z)
- /home/user/lora_project, branch `claude/individual-node-messaging-nvksk6`, HEAD `f6354e4` (plus this handoff's commit), status clean, pushed.
- /home/user/festy_app and /home/user/claude-config: no changes.

## Commits
- `1bd46f3` Docs: per-person broadcast research, bench test plan, N75 to-phone queue loss
- `f6354e4` Bench: decrypt_foreign.py for the design D test; restore step in the test plan

## Checks
- `python3 tools/check_secrets.py`: "970 tracked files, 0 finding(s)" at 1bd46f3; "971 tracked files, 0 finding(s)" at f6354e4.
- `python3 tools/bench/decrypt_foreign.py --self-test`: PASS (plumbing only: it encrypts and decrypts with the same function).
- `tools/check.sh`: NOT run (no Swift in the cloud container); docs and a Python tool only.

## What was established (sources in docs/per-person-broadcast.md section 1)
- Firmware v2.7.26 forwards to the phone every broadcast, decoded or not, with the ciphertext intact (read: RoutingModule.cpp, Router.cpp 478-505; already measured in hardware.md:203). My first answer said the node filters by channel; that was wrong, and Fable corrected it.
- The channel cipher is AES-CTR, nonce = id u64 LE + from u32 LE + 0 (CryptoEngine.cpp).
- N75 (decisions.md): the to-phone queue is 32 packets (8 on ESP32) and drops non-text packets when full.
- Battery: wake-ups are the same in every design, because strangers' packets are forwarded too. Phone battery cost UNVERIFIED.
- Fable (Plan agent, 197k tokens, 36 tool calls), run without reading the multi-crew plan: designs A to C, the queue finding, a NodeInfo exchange that grows with the square of app users under design B. Design D came after it.

## Decisions
- Natan: no friend cap, so design A is out. Run the bench test (now design D, not A's two-slot test; A is out). Record N75. All done.
- Pending for Natan: (1) D as the direction (recommended); (2) crews: (a) people who hold each other's personal keys plus a crew key for crew chat, unlimited (recommended), or (b) crew channels in node slots 1 to 5; (3) whether to ask upstream Meshtastic to keep forwarding undecryptable packets as a stable behaviour.
- Answered for Natan: the phone needs Bluetooth and the app running in the background (not swiped away); it does not need internet, an unlocked screen or the app on screen. Locked-screen receive is festy acceptance check A4, UNVERIFIED.

## Waiting on
A session on Natan's Mac runs the bench test (doc section 3, steps 1 to 7) and reports to this session (`session_01Pn59mVmsVmnfsfZz2zY2re`), or Natan pastes the report.
When it arrives:
- Check the step 3 and 4 summary lines: decrypted POSITION_APP precision 32 and 5 of 5 envelopes means D works on air.
- Fold the results and the queue numbers into `docs/per-person-broadcast.md` (sections 1 and 2, and mark the test done).
- Answer Natan's open decisions, then propose the next phase: a spec draft for design D (new section: client-side channel decryption with vectors, per-person key, crews), run through the lora spec process.

## Files
- /home/user/lora_project/docs/per-person-broadcast.md (design, test steps)
- /home/user/lora_project/tools/bench/decrypt_foreign.py
- /home/user/lora_project/decisions.md (N75, after N73)
- /home/user/lora_project/docs/progress-per-person-broadcast.md (append-only log)
- Firmware source copies (temporary): /tmp/claude-0/-home-user/5a121446-9540-5acc-8f35-46d7beb04028/scratchpad/fw/

## Not verified
Everything on air; phone battery; locked-screen receive; whether the cipher in decrypt_foreign.py matches the firmware (the bench run proves it).

## Next chat
Same session, after `/clear`. Read this file and the progress log, then wait for the bench report. Report recipient: none above this session (a top-level chat from Natan).
