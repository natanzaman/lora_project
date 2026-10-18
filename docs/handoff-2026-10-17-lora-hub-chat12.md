# Handoff: lora hub chat 12, 2026-10-17 (P2E merged locally as 0.5.0; gate and Fable review running)

## Purpose
- MeshKit gives festy_app off-grid crew texting and locations over Meshtastic LoRa. Natan's order: (1) MeshKit Task 1 (location policy + radio clock + FR-1/6/7 + flake), Fable review, tag; (2) festy adopts it; (3) phone tests. Each starts only when the previous is fully complete.
- This hub (local_257350c5, cleared between chats, never replaced) is the one report recipient. Steering: real bugs only; fix where the bug lives; rebase on main before push/merge; the hub merges, gates, pushes, tags.
- Full picture: `docs/briefs/release-0.4.1-plan.md`, `docs/briefs/location-policy-draft.md`, `docs/handoff-2026-10-17-fable40-p2e.md` (what P2E built).
- This conversation's clear name: "lora hub chat 12, 2026-10-17".

## Natan's decisions (word for word, chat 12)
- "The location policy draft is ready."
- On the API rule (festy is the only host; drop the compatibility rule for the location code, delete the 15 s setting; a break makes it 0.5.0): "okay sounds good. lets do it". Also: "only festy is reliant on our meshkit plugin ... this whole thing is basically being built FOR festy's use. it just felt like it would be easier and more efficient to build and test independantly then stick it into festy".
- Rule 6 question (60 m vs "under 19 bits") was asked; **not answered**. P2E's exit-review fix chose bits (rule 6 judged by precision bits when present, 60 m only without bits; reverse: compare `accuracyM` only). Tell Natan this in the review report; it is reversible.

## Commits
- Pushed: `64cb3e9` draft ready + P2E brief; `9ccd802` API rule (0.5.0 if it breaks).
- Local main, **not pushed**: `168e1c3` merge --no-ff of `lora-fable40-p2e-location-policy` (head 6c87dcb; tree identical to the branch head; branch was already on origin/main). Plus this chat's commit of the Fable review brief + this handoff.
- P2E branch commits: 80a407b FR-1, 67e3526 rule 17, a442677 policy, 8faf0a1 FR-6/7, 4b9ce63 review fixes 1-7, docs.

## Checks
- P2E's gate on 3ad67a8 (code identical to 168e1c3; later commits docs only): "ALL CHECKS PASSED" (2111/2110/2110 tests, 2 skipped, 0 failures, 0 warnings; vectors 1224; Python 294; field report 34; secret scan 960 files 0 findings).
- Hub gate on main 168e1c3: **running** (Haiku waiter, started in chat 12), log `.build-check/gate-main-168e1c3.txt`.

## Running now (background agents of this session)
1. Gate on main (waiter, Haiku). Result: tail of `.build-check/gate-main-168e1c3.txt` (look for "ALL CHECKS PASSED").
2. Fable review (general-purpose, Fable high, read-only), brief `docs/briefs/release-0.4.1-fable-review-brief.md`, output `docs/briefs/release-0.4.1-fable-review.md` (findings RV-n, severity, "policy question for Natan" marked).
If notifications don't arrive after the clear, check those two files (`ps aux | grep "[c]heck.sh"` shows whether the gate still runs).

## Next hub chat (in order)
1. Read this file. Check the gate log. If ALL CHECKS PASSED: `git fetch`; `git rebase --rebase-merges origin/main` (expect no-op); `git push origin main`. If it failed: send `meshkit-verifier` (Haiku) to read the log; fix via the P2E branch or a fix worktree.
2. When `docs/briefs/release-0.4.1-fable-review.md` exists: triage per the plan's "Fable review" section and Natan's rule (memory "review-triage"): blocker and should-fix are fixed without asking unless a policy/product question (those go to Natan); minor and nits are listed to Natan, not fixed. Fixes: one `implementer`/`meshkit-implementer` (Opus high for selector, time trust, transport, session state; Sonnet for docs) in worktree `lora-0-5-0-review-fixes`, regression test first; Opus medium fix re-check for blockers/serious should-fix; hub rebases, gates (Haiku), merges --no-ff, pushes.
3. Report to Natan: review passed or not, fixes (commits), policy questions, the minor list, and the rule 6 choice (bits). On his go: `git tag -a 0.5.0 -m "MeshKit 0.5.0: unified location policy, radio clock, FR-1/6/7"`, `git push origin 0.5.0`.
4. Then Task 2: festy adopts 0.5.0. Kickoff `docs/briefs/festy-adopt-0.4.1-kickoff.md` must be retargeted to 0.5.0 and to `docs/festy-integration.md` "0.5.0 changes" (What festy must do in Task 2) before the festy session starts; Fable review after Task 2; then Task 3 phone tests.
5. Housekeeping on Natan's yes: archive P2E session local_d50ec9ad-2691-48bc-8f67-4dd3b0cc6d42 once main is pushed (its note says done; worktree clean; branch merged); archive the rules fork local_4c0ee412 (Natan from the sidebar). Update `.claude/notes/status-local_257350c5.md`. Memory line for lora_project in MEMORY.md says "0.4.1"; update to 0.5.0 when tagged.

## Not verified
- Hub gate on 168e1c3 (running). Hardware list from the P2E handoff: firmware accepts `set_time_only` (no passkey, in an edit transaction, with GPS time); position packets always carry GPS stamps; radio sends own position every 120 s; FR-1 background reconnect on iOS; coarse accuracy vs firmware.
- Deferred: P2E-D1 (a)-(e), F40-2B-6 deferred part.
