# Progress: per-person broadcast
2026-10-21T01:50Z chat 1 end: commits 1bd46f3, f6354e4 (pushed). Bench test kickoff given to Natan for a Mac session. State: waiting for the bench report. Next: fold results into docs/per-person-broadcast.md, then propose the spec phase.

## 2026-10-21 bench chat (design D test, Mac, FSTA usbmodem1301, FSTB usbmodem1401)
- Before: both nodes on channel fmf8d437aa (no crew file on the Mac matches; set by the festy app), default owner names, BLE PINs that match no PIN file. PINs saved unprinted to lora_hw_private/designd-2026-10-20/pin-A.txt, pin-B.txt; restore target = test-crew.invite + FSTA/FSTB names (Natan "go" on the recommendation).
- decrypt_foreign.py --self-test: "self-test PASS" (meshctl rebuilt from this branch first; the old binary was from Oct 14).
- Step 1: keyA fm45f5818a, keyB fm76f4c155 (invites, private dir). configure + --check-only on both: "already configured, nothing written".
- Step 3 (15 min, 02:34-02:50Z): "summary: decoded by the node 23, decrypted NODEINFO_APP 1, decrypted POSITION_APP 8, decrypted TELEMETRY_APP 1, undecoded, no key 34". All 10 FSTB packets decrypted; 34 from 25 strangers stay undecoded. PASS.
- Step 4 (02:55-03:00Z): "summary: decoded by the node 7, decrypted POSITION_APP 3, decrypted PRIVATE_APP 11"; 5 of 5 texts opened (11 envelopes incl. meshctl retries), 0 envelope failures. PASS.
- Step 5 run 1 (03:00:30-03:10:22Z): 2 of 40 arrived (q 18/40, q 38/40). INVALID: firmware keeps a serial client "connected" 15 min after last contact (SerialConsole.cpp SERIAL_CONNECTION_TIMEOUT) and StreamAPI::writeStream drains the queue to the closed port. Rerun with FSTA idle >15 min started (burst 03:29:30Z).
- Step 5 run 2 (no serial contact with FSTA from 03:13:27Z; burst 03:29:32-03:39:24Z): 3 of 40 arrived (17, 18, 38). "summary: decoded by the node 7, decrypted POSITION_APP 6, decrypted PRIVATE_APP 3, undecoded, no key 23". Queue drained ~34 packets in 0.2 s (strangers, positions), texts after at 1 s intervals. Sender: 36 of 40 handed to node (134 hand-offs), 4 never left meshctl, 1 heard relayed.
- Step 6 skipped (UNVERIFIED). Step 7: both nodes on test-crew.invite (fm24e06ac2), FSTA/FSTB, PINs unchanged; --check-only "already configured, nothing written". keyA/keyB deleted.
- Written: docs/hardware.md results row 9 + "Step 9" section + UNVERIFIED line; decisions.md N75 bench numbers. check_secrets: "973 tracked files, 0 finding(s)". Handoff: docs/handoff-2026-10-21-design-d-bench.md.
- tools/check.sh: "ALL CHECKS PASSED" (Python unit tests 294, field report 34, secret scan) before commit.
2026-10-21 chat 1 (cloud): folded the bench results (c48acd5) into docs/per-person-broadcast.md section 3 Results; design D passes steps 3 and 4 on air; N75 confirmed (3 of 40). Next: Natan's decisions (D, crews a/b, upstream ask), then propose the spec phase.
