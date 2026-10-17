# Handoff: lora hub chat 4, 2026-10-16 (Phase 2 plan written, festy on 0.3.0)

## Purpose
- MeshKit gives festy_app off-grid crew texting and locations over Meshtastic LoRa. fable-40 Phase 2 reshapes MeshKit's API and adds `MeshClient` host glue for festy (tag `0.4.0`). This hub (local_257350c5, cleared, not replaced) plans and merges it.
- Steering rules (Natan): wrap up existing work, only real bugs, new ideas are separate initiatives; parallelize as much as stays correct ("the more paraleling we can do the better, while staying efficient and accurate/correct. (automation is amazing too)"); fix a bug where it lives (now in lora and festy CLAUDE.md, memory `fix-where-bug-lives`).
- Full picture: `docs/briefs/fable40-p2.md` (the plan, read first), `docs/briefs/fable40-post-p4-review-findings.md`, `docs/briefs/fable40-plan.md` sections 5-6, CLAUDE.md.
- Conversation name before the clear: "lora hub chat 4, 2026-10-16".

## Commits and tree
- lora main `0fd79e8` (NOT pushed; origin/main is `036dfc8`): "Docs: fable-40 Phase 2 plan draft, post-Phase-4 Fable review, hub handoff". Tree clean apart from this file (commit it with an explicit `git add`).
- festy main `214e9e9` (merge of Phase 10: MeshKit 0.3.0 + Phase 1 follow-ups + `a2d1eba` CLAUDE.md rule), NOT pushed (6 ahead of origin). festy main checkout has another chat's uncommitted `docs/multi-crew-plan.md`: never touch it.

## Checks (copied)
- lora `tools/check.sh` on the staged tree (before one doc-line fix): every check PASS (swift build 0 warnings; swift test x3 1875/1874/1874, 0 failures; iOS + demo builds 0 warnings; xcodegen reproducible; vectors 1224; Python unit 294; field report 34) except `FAIL secret scan`: "SECRET? docs/handoff-2026-10-16-lora-hub-chat3.md:41: 32-byte base64 value next to a key word". False positive: the 43-character findings-file path (folder plus name, no extension) near the word "key". Fixed by rewording that line; then `python3 -I tools/check_secrets.py`: "877 tracked files, 0 finding(s)". The full gate was not rerun after the docs-only fix.
- festy, re-run by the hub on branch `d96b53f`: "Executed 260 tests, with 0 failures (0 unexpected)"; "** BUILD SUCCEEDED **"; tree clean. On the merge `214e9e9`, festy session's report: 260 tests 0 failures, BUILD SUCCEEDED.

## What changed
- `docs/briefs/fable40-p2.md`: Phase 2 plan: Wave 1 = 2A session (two Opus high implementers: 2A-del and 2A-pos) + 2D session (store move Opus high, #15 Sonnet high) + a hub 2B design Agent (Opus high, read-only, writes `docs/archive/briefs/fable40-p2b-design.md`); Wave 2 = 2B session; Wave 3 = final Fable review, tag 0.4.0, festy 0.4.0 phase. Every item and R1-R15 triaged. `DeliveryStore.swift` is shared by 2A (DeliverySnapshot only) and 2D (FileDeliveryStore only): merge 2A first.
- `docs/festy-integration.md:67` re-receipt 60 s to 20 s (R2). lora `CLAUDE.md` working rule "Fix a bug where it lives".
- Memory: `fix-where-bug-lives.md` + index line. Hub status note: side-session-notes/local_257350c5-.../status-local_257350c5-....md.

## Decisions (Natan, this chat, word for word)
- On the review questions: "1. okay sounds good. 2. okay 3. okay 4. okay sound good. the more paraleling we can do the better , while staying efficient and accurate/correct. (automation is amazing too) 5. okay great fix. i think if this is a fix that can slide into our plugin, then yeah probably. that should be our MO most of the time anyways I'd say. unless its better put in festy alone?" -> #20 and #27 dropped (no 2C); Session keeps last connect Error, ProbingTransport deleted; 2D parallel with 2A; R1 fixed in MeshKit 2A.
- "ill wait on #5 then yes to #6 after thats done and decided and whatever decision is made, a note is made for our projects too so they know that for the future" -> R1 placed in MeshKit; rule written to lora + festy CLAUDE.md and memory; festy merged (no push). Reverse: `git revert -m 1 214e9e9` in festy.
- Roster file (festy question 7): answered; festy session had already deferred the roster-overwrite fix to the festy 0.4.0 phase (festy `4ab467b`); hub recommends keeping it there, done as "re-read and merge before first save". Natan has not replied to that.

## Decisions needed from Natan (asked, unanswered; recommendation first)
1. Standing go-ahead: hub merges each Phase 2 group into lora main (no push) after its gate, exit review and the hub's gate on the merge pass, and starts the next wave without asking; tag and push stay with Natan.
2. Natan approves the 2B design doc before 2B starts (alternative: hub approves under the go-ahead).
3. (Not yet asked) Push lora main `0fd79e8` and festy main `214e9e9`: Natan pushes, or says so.

## Sessions
- festy bump local_e9292e0d-276a-4164-9bde-5a2be6ce8ad2: done, merged, nothing archived. Archivable on Natan's yes once its worktree branch is confirmed merged (it is, in 214e9e9).
- local_4c0ee412 (rule-change fork): idle, done.

## Subagents this chat
- waiter Haiku, ~15k: festy gate re-run (above). waiter Haiku, ~25k: lora gate (above).

## Not verified
- On a phone: existing festy invite/PIN readable from the Keychain after the store swap; receipt want_ack under festival load. Full lora gate after the one-line handoff fix (secret scan rerun only).

## Next hub chat
1. Kickoff: read this file, then `docs/briefs/fable40-p2.md`. Hub stays local_257350c5.
2. Get Natan's answers to decisions 1-3. Then propose (or, with the go-ahead, start) Wave 1: 2A and 2D sessions via start_session (fresh, own worktrees, names `lora-fable40-p2a-api-reshape`, `lora-fable40-p2d-store-sim`, report recipient local_257350c5, prompt = the group section of fable40-p2.md), and launch the 2B design Agent (Opus, high, read-only, background).
3. Commit this handoff with an explicit `git add`.
