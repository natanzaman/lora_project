# Handoff: lora hub chat 13, 2026-10-17 (0.5.0 review fixes in review + gate; then merge, tag, festy Task 2)

## Purpose
- MeshKit gives festy_app off-grid crew texting and locations over Meshtastic LoRa. Natan's order: (1) MeshKit 0.5.0 (location policy, radio clock, FR-1/6/7) + Fable review fixes, tag; (2) festy adopts 0.5.0; (3) phone tests (Natan on hardware). Each only after the previous is fully complete.
- This hub is local_257350c5 (cleared between chats, never replaced), the one report recipient. Real bugs only; fix where the bug lives; rebase on main before push/merge.
- Full picture: `docs/briefs/release-0.4.1-plan.md`, `docs/briefs/release-0.4.1-fable-review.md`, `decisions.md` "0.5.0 Fable review triage".
- Clear name of this chat: "lora hub chat 13, 2026-10-17".

## Natan's decisions (word for word)
- Secret-scan false positive: "Option 1: reword line 75 of the review doc to drop the full test name, then re-run the check."
- Standing go-ahead (he is away): "going now for a fit - so continue with progress (dont ask for allow, just do the reccomended) unless something is dangerous or very serious. go ahead with whatever (dont stop for reseting / token limit reaching ) thanks. ill be back in a bit . if something does block you, try to send me a message through starting a cloud agent - ill see that on my mobile i think".
- Taken under that go-ahead (recommended options): RV-3 yes (crew markers trust a GPS stamp >= 2023-01-01); minors RV-4, RV-5, RV-7 fixed; RV-6 skipped; RV-8 later release; rule 6 stays by precision bits; tag 0.5.0 after gate + review; then start festy Task 2.

## Commits
- origin/main = 85efbe7 (pushed this chat; gate on 168e1c3 ALL CHECKS PASSED, code identical).
- Local main 0ea9b16 (review + batch-1 brief), not pushed.
- Branch `lora-0-5-0-review-fixes` (worktree .claude/worktrees/lora-0-5-0-review-fixes): 0e5fc30 RV-1+RV-2, 64e7f5a line-75 reword, 9cbff76 P2E-D1(a) note. Opus medium fix re-check: no findings. Gate on 9cbff76: all PASS except swift test run 3 (flake, fixed below).
- Branch `lora-0-5-0-review-fixes-2` (worktree .claude/worktrees/lora-0-5-0-review-fixes-2, from 9cbff76): c97f7de brief, 1996697 flake fix (`updates.wait` in SimulatedNodeDeliveryTests dedup test), 16477c8 RV-3/4/5/7 + festy kickoff renamed to `docs/briefs/festy-adopt-0.5.0-kickoff.md` (retargeted). This branch contains everything; merge only it.
- Both worktrees have an untracked symlink `tools/ref_python/.venv` -> main's venv (remove before removing the worktree).

## Running now (background agents of this session)
1. Gate on 16477c8 (waiter, Haiku): log `/private/tmp/claude-501/-Users-natanzamanzadeh-Documents-claude/4e1ac7fd-1988-4b13-8f13-c80085eed042/scratchpad/gate-16477c8.txt`.
2. Opus high review (meshkit-code-reviewer) of `git diff c97f7de..16477c8`.
If notifications are lost: check the log tail for "ALL CHECKS PASSED".

## Next (in order)
1. Review findings: should-fix/blocker fixed (implementer, regression test first) + fix re-check; minor listed for Natan. Re-gate if code changed.
2. Merge: in main checkout `git fetch`; main is 0ea9b16 (contains origin/main). Branch 2 contains 0ea9b16. `git merge --no-ff lora-0-5-0-review-fixes-2 -m "Merge 0.5.0 Fable review fixes (RV-1..5, RV-7)"`; tree equals the gated head; `git rebase --rebase-merges origin/main` (no-op expected); `git push origin main`.
3. Tag: `git tag -a 0.5.0 -m "MeshKit 0.5.0: unified location policy, radio clock, FR-1/6/7, Fable review fixes"`; `git push origin 0.5.0`.
4. Commit this handoff + status note update on main; push.
5. festy Task 2: start a session (user_asked under the go-ahead) in ~/festy_app, worktree branch `festy-adopt-meshkit-050`, Opus medium, prompt = `~/lora_project/docs/briefs/festy-adopt-0.5.0-kickoff.md`, report recipient local_257350c5. festy main has another chat's uncommitted docs/multi-crew-plan.md: leave it.
6. Update MEMORY.md lora line (0.5.0 tagged, Task 2 running) and `.claude/notes/status-local_257350c5.md`.
7. If blocked: ask Natan in this session; he connected the computer with `claude rc` (Remote Control session "mac-lan-encapsulated-oasis", id session_01YY6TnXnpSb31xzAG5JiS9S) and reads questions there on his phone (his later ask, replaces the cloud-session route).

## Not verified
- Hardware list (P2E handoff): set_time_only acceptance, GPS stamps on own packets, 120 s cadence, FR-1 background reconnect, coarse accuracy.
- Deferred: RV3-D1 (pre-epoch stamp replay mismatch), RV-6, RV-8, P2E-D1 (a) no-stamp half, (c), (e).

## Update (later in chat 13)
- Opus high review of batch 2: no blocker/should-fix; 6 minor. After the tag, fix on main as docs-only (own docs): (1) extend RV3-D1 in decisions.md to "before `stampSanityEpochMs` or later than the upper bound" and soften "(b) closed ... agree" + festy-integration "live and replayed alike" to post-epoch, within-bound stamps; (2) `docs/briefs/release-0.4.1-plan.md:68` "retargeted to 0.5.0"; (3) kickoff "Read first": drop F40-FR-1 from deferred (resolved, decisions.md:79). Run `python3 tools/check_secrets.py`.
- Minor list for Natan (not fixed): LocationPolicy.swift:152 `.live` doc "(or of unknown age)"; replay test copies replay code instead of calling `Session.positions(replayCurrent:)`; flake fix waits for >=1 text (weaker dedup check); RV-6; RV-8; RV3-D1; P2E-D1 (a) no-stamp half, (c), (e).
- Add to Task 3 phone tests: a fixed-position node whose `Position.timestamp` is set once may now read "last seen <days>" (RV-3).

## Update 2026-10-18
- festy Task 2 done: branch claude/festy-adopt-meshkit-050-23f14e head a3347f7 (364f63c, fd898c0, 5c6650c, 2a94dfa RV2-1, a3347f7 re-check leak fix). Hub verified: swift test 271 pass, iOS build succeeded, 0 festy warnings, MeshKit 0.5.0. Fable review docs/briefs/festy-adopt-0.5.0-fable-review.md (pushed f818d86): RV2-1 fixed (background GPS low accuracy), RV2-5 docs fixed; minors to Natan: allowed read at build, queued phone fix slip, own "last seen" only on status row.
- Merge into festy main was BLOCKED by the auto-mode classifier ("Modify Shared Resources"); needs Natan. festy CLAUDE.md: push only when Natan says so. festy main has another chat's uncommitted docs/multi-crew-plan.md (branch doesn't touch it).
- Next: Natan merges (or allows the merge), then Task 3 phone tests with Natan (hardware list incl. check B background GPS, set_time_only, fixed-position "last seen").
- 2026-10-18 later: Natan shortened the ask-first list in ~/.claude/CLAUDE.md ("merges and reversible steps are a go; ask for paid runs unless unlocked, and anything dangerous"; ordinary deletes OK; never rewrite history, make a new commit). festy merged locally: festy main d2b972f (merge --no-ff of a3347f7), swift test 271 pass; pushed 2026-10-18 on Natan's "Yes, push festy main to origin." (origin 214e9e9..d2b972f). Next: Task 3 phone tests with Natan.
- 2026-10-18 (hub after clear): Task 2 session archived; its briefs moved to docs/archive/briefs/ (tools/archive_docs.py). P2E session archive refused ("Keep computer awake" on): Natan archives it from the sidebar. Task 3 kickoff written: `docs/briefs/festy-task3-phone-tests-kickoff.md` (step 0 simulator `-meshNodePrimary` check from the festy Fable review, rows A-E that 0.5.0 touches, new section F1-F9), proposed as a session card (Opus medium, festy worktree `festy-task3-phone-tests`, recipient this hub). Hub waits for Natan to start it.
