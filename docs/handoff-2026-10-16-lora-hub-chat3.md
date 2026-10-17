# Handoff: lora hub chat 3, 2026-10-16 (0.3.0 release, cleanup, fable-40 Phase 2 start)

## Purpose
- MeshKit gives festy_app off-grid crew texting and locations over Meshtastic LoRa nodes; festy pins it to a tag. Phase 4 (field reliability) is closed by tag `0.3.0`, which also carries fable-40 Phase 1.
- This hub (session local_257350c5, cleared, not replaced) now steers fable-40 Phase 2 (API reshape and host glue for festy, tag `0.4.0`). The fable-40 hub (local_b654b821) is archived, so the lora hub does its section 4 rewrite.
- Steering rule (Natan): wrap up and clean up existing work, add only real bugs; new ideas become separate initiatives.
- Full picture: CLAUDE.md, plan.md (Status + Progress), decisions.md, docs/briefs/fable40-plan.md (sections 1, 4 to 7), festy_app/docs/mesh-integration-plan.md.
- Conversation name before the clear: "lora hub chat 3, 2026-10-16".

## Commits and tree
- main `036dfc8`, pushed (origin/main = main). Tag `0.3.0` (annotated) on `5e7085d`, pushed.
  - 036dfc8 Docs: 0.3.0 tagged, worktree cleanup, sleep-until proof handoff archived
  - 5e7085d Docs: lora hub handoff (Phase 4 wrap-up chat 2)
  - 108109a Merge lora-4c3-receipt-default-timers (4c-3 + exit-review fixes)
- Untracked (this chat's, commit them with explicit `git add`): this handoff, `docs/briefs/fable40-post-p4-review.md` (review brief), and later `docs/briefs/fable40-post-p4-review-findings.md` (written by the review agent).
- Worktrees: only main. Branches: only main.

## Checks (tools/check.sh, full gate)
- Merged tree (108109a + hub handoff): ALL CHECKS PASSED (swift build 0 warnings, swift test x3: 1875/1874/1874, 2 skipped, 0 failures; iOS Simulator builds 0 warnings; xcodegen reproducible; vectors 1224; Python unit 294; field report 34; secret scan; festy SKIP).
- 036dfc8 (staged docs): ALL CHECKS PASSED, same lines.

## What changed
- 4c-3 merged after a hub read of its diff (459 lines source/spec, matches its handoff; already Opus high exit-reviewed + fix re-check).
- plan.md: Phase 4 status row says merged, tagged, pushed; one hub Progress entry for this chat.
- Cleanup: worktrees + branches removed (all fully merged): lora-4c-flake-hardening, lora-4c-flake-root-cause, lora-ensureloaded-stale-load, lora-4c-sleep-until-proof, claude/lora-fable40-p1-additive-c40994, lora-4c3-receipt-default-timers.
- Sleep-until proof: handoff now `docs/handoff-2026-10-15-sleep-until-proof.md` (archive note on top, log paths repointed); its superseded uncommitted prototype diff, test file and 7.6 MB raw logs are in `.build-orch/archive/sleep-until-proof/` (gitignored, main checkout only).
- Sessions archived: 4c bench chats 2 to 4 (local_a59de698, local_73ab7e18, local_de3dbe44), 4c-3 (local_283a06d6, local_133783aa). Refused because pinned (Natan can archive from the sidebar): 4c bench local_289ffc3a, fable-40 P1 local_1508ce18.
- Memory: index lora line updated; context-switch-comparison has its first entry (this hub's clear at 213k: worked well, nothing re-derived).

## Decisions (Natan, this chat)
- "1. yes tag and push 2. yes pelase 3. which option is the best?" -> tagged and pushed 0.3.0; cleanup done; for the sleep-until leftovers the hub picked a third option (keep everything in a gitignored archive, handoff into docs). Reverse: the archive folder can be deleted, or its diff applied with `git apply`.
- "1. yes please. 2. yes please. 3. i wish we had made the folder a git repo , so we couldve tracked the changes. but thats fine. lets do it now please" -> 1: 036dfc8 pushed. 2: Phase 2 start begun (below). 3: OPEN, see Decisions needed.

## Fable-40 Phase 2: where it stands
- Start conditions (fable40-plan.md section 4): 4c-3 committed DONE; 0.3.0 tagged and pushed DONE; Phase 1 merged DONE; post-Phase-4 Fable review RUNNING; festy on 0.3.0 or later NOT DONE (a festy phase bumps `exactVersion`; Phase 1 festy follow-ups are in fable40-plan.md section 6).
- The review: a background Agent (general-purpose, model fable, effort high, read-only) launched by this session from brief `docs/briefs/fable40-post-p4-review.md`. It writes `docs/briefs/fable40-post-p4-review-findings.md` and replies in at most 15 lines. Its completion notification arrives in this session after the clear. Check that the findings file exists and `git status` shows nothing else changed.

## Later in this chat
- Natan: "1. okay great. link the chats too please 2. yes please". 1: `~/.claude` committed as 8e2c985 with explicit paths, each change's chat named in the message (CLAUDE.md: fork local_4c0ee412; Documents-claude memory: this hub + local_4c0ee412; torahai report-only-to-hub: local_1231cbf0). 2: festy bump session "(festy mesh) bump MeshKit to 0.3.0 + P1 follow-ups" (name festy-mesh-0-3-0-bump, worktree branch festy-mesh-0-3-0-bump, Opus high, reports here) STARTED after Natan trusted festy_app: local_e9292e0d-276a-4164-9bde-5a2be6ce8ad2 (reports here; check its handoff, commit and gate before telling Natan). Original brief (brief = the scope below in decision 2 plus the 0.3.0 section of docs/festy-integration.md and fable40-plan.md section 6 bullet 1; never edit lora; commit per festy's CLAUDE.md, never push; one SendMessage back to local_257350c5).

- Fable review DONE (general-purpose agent, Fable 5.1, effort high, 243k tokens, 51 tool uses, read-only; git status afterwards showed only its findings file). Findings: `fable40-post-p4-review-findings.md` (in docs/briefs) (untracked; read at main 036dfc8). Its summary: Table 1, 18 Phase 2 items: 15 still needed, #5 partly done, #24 done in the demo only (merge into #12), drop recommended for #20 and #27; groups 2A to 2D stand. Table 2: R1 to R15 (2 minor bugs, 2 data-loss done criteria, 1 doc, 1 host, 1 test gap, 8 design). Top: R1 `DeliveryEngine.handleInbound` not gated on `stopped` (a late inbound can recreate a left crew's delivery file), fix in 2A test-first; R7 `OutboundMessage` persisted verbatim, #28 must decode v1 to v3 snapshots; R14 no Session+engine+executor rig over SimulatedNode, 2B needs a MeshClientRig first. Order: 2A, then 2B; 2D parallel with 2A; 2C after Q1. R2: festy-integration.md:67 still says 60 s re-receipt (one-line hub doc fix). Its questions for Natan (recommendation first): 1 drop #20; 2 drop #27; 3 #12: Session keeps the last connect Error, delete ProbingTransport; 4 run 2D parallel with 2A; 5 fix R1 in 2A (or a hub fix before 0.3.1). Next hub chat: read the findings file itself, ask Natan these 5, then write fable40-p2.md.

## Decisions needed from Natan (both answered, see above)
1. Item 3, "make the folder a git repo": which folder is unclear. Findings: `~/.claude` IS already a git repo (allowlist .gitignore: CLAUDE.md, settings.json, agents/, hooks/, projects/*/memory/), with today's edits uncommitted: CLAUDE.md (the fork's rule change), the Documents-claude and torahai MEMORY.md files, new context-switch-comparison.md and torahai report-only-to-hub.md. `~/Documents/claude` (the sessions' working folder) is not a repo but holds only `.claude/settings.local.json`. `.build-orch/archive/` is gitignored inside lora. Recommendation: he most likely means `~/.claude` (the CLAUDE.md and memory edits); commit its pending changes there now with explicit paths (several chats own them, so list them for him first).
2. Festy bump to 0.3.0: a festy phase in its own session under festy's gate (never edited from a lora chat). Recommendation: start it now in parallel with the Phase 2 planning; it is a start condition and also lands the Phase 1 festy follow-ups.

## Not verified
- On air: want_ack receipts at festival load, the timers on a phone (see 4c-3 handoff UNVERIFIED).
- No Cursor meshkit-cross-reviewer run on 4c-3 yet (optional).

## Next hub chat
1. Kickoff: read this file (Purpose first), then continue. The hub stays local_257350c5.
2. Ask Natan decisions 1 and 2 above (plain numbered questions, recommendation first).
3. When the review reports: read the findings file, then rewrite fable40-plan.md section 4 into `docs/briefs/fable40-p2.md` against main `036dfc8` (re-run the status of every Phase 2 item, triage every review finding into 2A to 2E, drop, or back to the lora hub), and get Natan's approval before any Phase 2 session starts. Commit the brief, the findings and this handoff with explicit paths.
4. After approval: propose the Phase 2 group sessions per the plan (one worktree each, groups that share files never in parallel; models as in section 4: Opus high for 2A, 2B, 2C; Sonnet high for 2D, Opus for the store move). End of Phase 2: the final Fable review (fable40-plan.md section 5), then tag 0.4.0 on Natan's go.

## Deferred (not Phase 2 unless the review says so)
- B14 background reconnect (with FR1), FR2, T1, AL1, N72, N74; multi-crew brainstorm (three questions open).
