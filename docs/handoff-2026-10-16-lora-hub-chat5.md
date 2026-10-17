# Handoff: lora hub chat 5, 2026-10-16 (Wave 1 running, 2B design written, rebase hooks on)

## Purpose
- MeshKit gives festy_app off-grid crew texting and locations over Meshtastic LoRa. fable-40 Phase 2 reshapes MeshKit's API and adds `MeshClient` host glue (tag `0.4.0`). This hub (local_257350c5, cleared, not replaced) merges the groups and runs the waves.
- Plan of record: `docs/briefs/fable40-p2.md` (approved; section 6 holds Natan's answers word for word). 2B design: `docs/archive/briefs/fable40-p2b-design.md`.
- Steering rules (Natan): wrap up existing work, only real bugs; parallelize as much as stays correct; fix a bug where it lives; always rebase on main before pushing to or merging into main (global CLAUDE.md Git section, enforced by global git hooks).
- Conversation name before the clear: "lora hub chat 4, 2026-10-16" was the previous one; this one is "lora hub chat 5, 2026-10-16".

## Commits and tree
- lora main: `4292c94` "Docs: fable-40 Phase 2 plan approved", pushed (origin/main = 4292c94). Then this chat's commit with the 2B design doc and this handoff (hash in git log; not pushed: push after `git fetch` + ancestry check).
- festy main `214e9e9` pushed (was 6 ahead, fast-forward). festy checkout still has another chat's uncommitted `docs/multi-crew-plan.md` and `.claude/`: never touch.
- ~/.claude: `b034696` (hooks), `0ddb1c3` (review fixes). `~/.claude/CLAUDE.md` has my rebase-rule bullet in Git PLUS another chat's uncommitted Context/Git/handoff edits: left uncommitted on purpose (not mine to commit whole).
- Global git config set this chat: `core.hooksPath=~/.claude/hooks/git`; `pull.rebase=merges` (was `true`; Natan: "yes sounds good"). Reverse: `git config --global --unset core.hooksPath`; `git config --global pull.rebase true`.

## Checks (copied)
- `~/.claude/hooks/git/test.sh`: 21 cases, "0 failure(s)" (push ff/non-ff/delete, pull --no-rebase refused, merge unrebased refused incl. --no-verify and conflicted, rebased merge ok, unrebased merge fast-forwarded via another branch refused at push, squash unrebased refused / rebased ok, tag named main, pass-through of repo hooks).
- Hook review: code-reviewer Opus high, ~49k tokens, ~30 scenarios. Fixed: #1 merge via another branch then ff (pre-push first-parent merge check), #3 tag named main (full ref), #4 squash, minor empty stdin, pull advice, pass-through hooks (`_chain` for 15 other hook names). Not fixable in hooks, documented in CLAUDE.md: #2 `--mirror` deletions, #5 `git push --no-verify`, #6 husky repos (`apps/samplecore`) and GitHub-side merges. Recommendation pending to Natan: GitHub branch protection on lora and festy main (no force push, no deletion, up to date before merge).

## Sessions (report recipient for all: this hub)
- 2A local_89d26369-5a9e-4de4-a969-6b734281109e "(fable-40) P2A: API reshape", branch lora-fable40-p2a-api-reshape (app adds prefix/suffix; see `git worktree list`). At ~200k; handoff `docs/archive/handoff-2026-10-16-p2a-chat1.md` committed `989854b` on its branch. Its del and pos implementers run in harness worktrees cut from main (a hook blocks subagent writes to other worktrees). Natan cleared it at ~20:05 before the implementers finished. At 20:06 both were still alive: del in `.claude/worktrees/agent-a2269f1a9d60e80dd` (locked; DeliveryEngine.swift edited, R1 test + delivery fixtures added, `swift-test --scratch-path .build-impl-1` running), pos in `.claude/worktrees/agent-a4131d00c486b05c8` (locked; NodePosition.swift edited, location fixtures added). If their reports do not reach the cleared 2A chat, it collects the work from these worktrees. Flagged: `LocationSourceSelector` ignores `accuracyM` (2B design keeps the selector in the host).
- 2D local_ac63269c-1fac-491d-8d72-4e8ea667640f "(fable-40) P2D: store and simulator", branch lora-fable40-p2d-store-sim: piece F done, waiting on its gate and exit review.
- local_e9292e0d (festy bump): done, merged, pushed; archivable on Natan's yes. local_4c0ee412 (rule fork): idle, done.

## 2B design (Agent Opus high, ~241k tokens; doc 243 lines, committed this chat)
- Outline for Natan is the doc's top section. Open questions (rec first): 1 location selector stays in the host; 2 demo keeps one state file, `AppState` embeds `PairingState` under the same keys; 3 replace sync `restored(central:)` with async; 4 MeshClient removes the old crew's delivery file on crew switch.
- 2A follow-ups (doc section 9): D1 `Session.lastConnectError()` set in the connect catch before `.waitingToReconnect`, cleared on success, readable after stop; D5 every `SessionEvent.position` still comes after its `.nodeUpdated`/`.nodesReloaded` after the origin tag change. D2-D4, D6, D7: shapes to check on 2A's merged code.
- Natan sees the outline and answers the 4 questions; 2B starts only after his yes AND after the hub checks D1-D7 against 2A's merged result.

## Merge procedure (plan section 5, verbatim intent)
1. Read the group's diff and handoff. 2. In the group's worktree: `git rebase --rebase-merges main` (2D after 2A is merged), rerun `tools/check.sh` there. 3. In ~/lora_project on main: `git merge --no-ff <branch>`; rerun `tools/check.sh`. 4. Push: `git fetch`, `git merge-base --is-ancestor origin/main main`, `git push origin main`. Standing go-ahead: no ask per merge; tag 0.4.0 still with Natan.

## Decisions (Natan, word for word)
- "1. ... yes please" (standing merge go-ahead). "give me a brief outline maybe of the simple things and a simple (tiny more informative than brief) of more complicated things, but report what was done/chosen" (2B design). "make sure to rebase on main before pushing to main (always rebase on main before pushing to main, same with merging always. if this isnt enforced ,it should be.)". "yes hooks 15m". "2. yes sounds good. this sounds like the safest and best practice approach" (pull.rebase=merges).

## Not verified
- On a phone: festy invite/PIN from Keychain after the store swap; receipt want_ack under load. Whether 2A's implementer results survive a `/clear` of the 2A session.

## Next hub chat
1. Kickoff: read this file, then `docs/briefs/fable40-p2.md` section 4-6 and the 2B design's Outline + section 9 only.
2. Wait for 2A/2D reports. Merge 2A first, then 2D, per the procedure above. Check D1-D7 on the 2A merge.
3. Relay Natan's answers on the 2B design questions into the doc; then start 2B (Wave 2) per plan section 4, report recipient local_257350c5.
4. Log this clear in memory `context-switch-comparison`.
