# Fable review 2 report: nine per-person-broadcast decisions (2026-10-22)
Plan agent on Fable; brief docs/briefs/per-person-decisions-fable-review-2.md. Summary (full text in the research chat):
1. Crew build: agree with changes. Task 3 head also adds the diagnostics log (the only crew-side field data). Push the Task 3 branch to festy origin now (3987a4f not in the cloud clone); hard cutoff the evening before departure; count phones needing a cable reinstall; T3R-8 as settled; T3R-1/T3R-3 deferred.
2. Version: agree with changes. Bump only CFBundleVersion to 2 (keep 1.0), in project.yml info.properties with the regenerated Info.plist, and only if decision 1 yields a new build.
3. No tag, record laptop hash: agree. Also record `git status --short` (must be empty; else a worktree at a fixed commit) and the decrypt_foreign.py --self-test line.
4. D3 after the festival: agree.
5. Upstream ask after the option decision, only if option 1: agree with changes. Do the read-only pre-post checks (line numbers on master, duplicate search) now.
6. Source read now, air tests after: agree with changes. Answer three things at v2.7.26.54e0d8d: encrypted ToRadio payload re-encrypted/dropped/passed; whether perhapsEncode's channel index-to-hash rewrite still runs (else no receiver matches, spec 15.4 step 1); `from` rewritten to the node's number (nonce, 15.2).
7. want_ack: agree, not a live decision (festy 0.5.0 has no knob, MeshKit default true; design D nodes send no envelopes). Record in the checklist.
8. Checklist rewrite + thresholds: agree with changes. M3 via `meshctl record --ble` on D1 (nothing on USB), 15-min disconnect, reconnect. Queue-fill time = 32 / rate of all forwarded non-text packets; D2-beacon fraction counts only beacons D1 cannot decode.
9. D2-R11: already done (04b39f8, spec section 12 Draft 10 paragraph, PROTOCOL.md:475).
Missing: nodes for the festival (two design D nodes, only R spare: take A or B, or no carried beacon); push festy Task 3 now; M3 BLE client device; hard cutoff for decision 1.
