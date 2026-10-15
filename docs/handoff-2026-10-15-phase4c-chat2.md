# Handoff: Phase 4c chat 2 (exit review and fixes)

- **Tree:** worktree `.claude/worktrees/lora-phase4c-chat2-review`, branch `claude/lora-phase4c-chat2-review`, cut from `main` `53c7d2c` by this chat (the app made no worktree for it; the main checkout stayed on `main` for the hub). `525d402` = `git merge --no-ff claude/relaxed-swirles-d871e4` (chat 1's `2201a8b`, clean). Chat 2's work: one commit on top of `525d402`, "Phase 4c chat 2: exit review fixes (N69, N70, probe backoff, hold-off flush, bench join)" (hash in `git log`). An earlier gate run failed only the secret scan on a path in `docs/briefs/phase4c-R2.md` (false positive, line reworded). Unstaged: only `tools/ref_python/.venv` (symlink to the main checkout's venv). **Never commit it.**
- **Gate** (`tools/check.sh` on the staged tree):
  ```
  PASS  swift build, 0 warnings
  PASS  swift test x3   (run 1: 1803 tests, 1 skipped, 0 failures; runs 2-3: 1802, 1 skipped, 0 failures)
  PASS  iOS Simulator build, 0 warnings in Sources/
  PASS  xcodegen output reproducible
  PASS  demo app iOS Simulator build, 0 warnings in Sources/ and App/
  PASS  Python vectors: PASS: 1224 cases checked in 5 file(s)
  PASS  Python unit tests: Ran 294 tests
  PASS  field report tests: Ran 33 tests
  PASS  secret scan   (802 tracked files, 0 findings; rerun after this handoff's gate lines were filled in)
  SKIP  festy_app untouched (dropped 2026-10-14)
  ALL CHECKS PASSED
  ```
  Baseline gate on `525d402` before any fix: ALL CHECKS PASSED (1775 tests).

## Exit review (plan section 5; outcomes in `decisions.md` "4c chat 2 exit review", N69 to N73)
`meshkit-*` agent types are not loadable from a session whose cwd is `~/Documents/claude`, so every agent ran as the generic type (`code-reviewer`, `implementer`) briefed to follow `.claude/agents/meshkit-*.md` as its method. Briefs: `docs/briefs/phase4c-R1.md`, `-R2.md`, `-F1.md`, `-F2.md`, `-F3.md`.

| Finding | Severity | Reviewer | Verdict | Fixed |
|---|---|---|---|---|
| R1-1 refusal restoring 0 entries cleared the flush-all flag in the hold-off | bug | R1 Opus high | confirmed | F1 |
| R1-2 queued receipts chunk written inside the hold-off (≤1 envelope, >10 entries + res 32) | minor | R1 | confirmed | deferred N71 |
| R1-3 `refreshConfig` drops refusal tracking | minor | R1 | confirmed | deferred N72 |
| R1-4 probe backoff never reached 60 s (P4-12) | minor (vs decision) | R1 | confirmed | F1 |
| R1-5 `positionRequest` had no slot reserve | minor | R1 | confirmed | F1 |
| R1-6 BLECentral doc comment stale | minor | R1 | confirmed | F1 |
| R1-7 `queue_probe` noted before the write | minor | R1 | confirmed | F1 |
| N69 refusal after a Routing failure lost | bug | chat 1 / R1 view | fix | F1 (+F3) |
| N70 repeats re-sent reads | note | chat 1 / R2 | fix | F1 |
| R2-1 bench R1 join always "applied 0" (+ E over-count) | bug | R2 Opus medium | confirmed | F2 |
| R2-2 repeat 0 = "now" in meshctl, "off" in app | bug | R2 | confirmed | F2 |
| R2-3 `--no-resume` discards earlier no-resume state | minor | R2 | confirmed | F2 (usage text) |
| R2 minors: doc of unreadable count, packet-log write errors, duplicate `packet` key | minor | R2 | confirmed | F2 |
| R2 `ConversationItem.init` lost `bubbleTimeMs:` | minor | R2 | confirmed | festy note |
| R2 later-day "arrived" label | minor | R2 | confirmed | deferred N73 |
| R2 `analyse_receipts` repeats `analyse_texts` | minor | R2 | rejected: works, tested, refactor is churn | – |
| Re-check a: res 7 after Routing failure emits `.tooLarge` | minor | re-check Opus medium | rejected: spec 6.3 forbids retrying res 7; comment fixed | F3 |
| Re-check b: 2nd Routing reply counted unknown | minor | re-check | confirmed | F3 |

- Nothing contract-breaking, security or data-loss. **B and C were Opus-written, so author and reviewer 1 share a model** (P4-17).
- Fix re-check (Opus medium, diff + findings only) on the Session/DeliveryEngine diff: R1-1, N69, probe backoff, N70 all fixed.

## Decisions made in chat 2 (reverse in `decisions.md`)
- **N69 fixed** (cheap, also closes a text's missed refund). Reverse: drop the entry on Routing failure.
- **N70: repeats carry receipts only**, no spec change. Reverse: repeat reads and add the exception to spec 11 in 4c-3.
- **E over-count:** applied = `receiptsReceived` lines with a packet id (after Open and the replay window). Reverse: count raw `receiptEnvelope` lines.
- **Probe backoff (R1-4)** treated as a bug against P4-12, not a decision change: it restarts only when a waiter is written or a QueueStatus shows room above every reserve. Reverse: restart when the line empties (old test pinned that).
- **Meshctl repeat 0 = off** (matches the app). Own worktree for this chat (see Tree).
- Decisions needed from the user: none blocking. Optional: N71 (fix in 4c-3, recommended, or note the gap in spec 11).

## Checklist (spec 11, P1 to P30)
All 30 mapped: `docs/briefs/phase4c-S-map.md`. 9 gap tests added (`DeliveryReceiptChecklistTests`: P5, P6, P8, P12, P16, P21, P23). No property is left without a test; P29's roster case rests on the generic kind switch.

## What changed (chat 2)
- `Session.swift` (N69, backoff, probe note), `DeliveryEngine.swift` (hold-off flag, repeats), `PacketSender.swift`, `BLECentral.swift` (doc), `DeliveryTypes.swift` (doc).
- meshctl `CLIArguments/CLIFormat/CLIIO/CLISendTextCommand/CLIWatchCommand` (`CLIReceiptKnobs`, `receiptsReceived` with `packetId`, packet-log warning).
- `tools/field_report.py` (+ tests: 33).
- New tests: `SessionRoutingThenQueueStatusTests`, `DeliverySessionRefusalTests`, `DeliveryReceiptChecklistTests`; updated Session/Delivery/CLI tests.
- Docs: `decisions.md`, `plan.md` (status row, Progress log + cost line), `docs/testing-map.md`, `docs/festy-integration.md` (`ConversationItem.init`), briefs R1, R2, F1 to F3, S-map.

## Subagents (model it ran on; tokens from the result notices)
- Review 1 `code-reviewer`, Opus 5.5 high: 242k; 2 bugs + 5 minors, all real; no tests run (cold build).
- Review 2 `code-reviewer`, Opus 5.5 medium: 114k; 2 bugs + 1 minor + 5 small, all real.
- F1 `implementer`, Opus 5.5 high: 283k; 8 items + 9 gap tests; full suite 1802/0 failures in `.build-impl-1`.
- F2 `implementer`, Sonnet 5.5 medium: 60k; 6 findings; full suite 1779/0 failures in `.build-impl-2`.
- Fix re-check `code-reviewer`, Opus 5.5 medium: 46k; 2 follow-ups (1 real, 1 rejected).
- F3 `implementer`, Opus 5.5 medium: 74k; follow-up b fixed, correctly pushed back on a.
- Cost line (`agent_usage.py --since 2026-10-14`, includes the 4b bench and festy phases): 383M weighted, orchestrators 73%, subagents 27%.

## UNVERIFIED (needs a phone, node or air)
The B1 probe and its new backoff on firmware; every receipt arm (jitter, want_ack, repeat, priority); B8 on a real phone; B10; the slot reserve under relay load; N50; whether firmware 2.7.26 ever sends the Routing NAK before the QueueStatus (N69's trigger); the R1 bench join on real logs.

## Next chat: 4c bench (plan section 6), after the hub's F4 close-out
- Preconditions: this branch merged into `main` (or the bench runs from it); the hub's F4 close-out in `docs/phase4-bench-session.md` done; nodes A/B/R, phone, `lora_hw_private`.
- Scope: R1 diagnosis (B sends with `--log-packets`, join with `field_report.py --meshctl ... --meshctl-packets ...`; "applied" now comes from `receiptsReceived` lines), receipt arms R2, F1 rerun R3, F2 rerun R4, B10 repeat R5, pass criteria and N50 per P4-13. Then 4c-3 picks the receipt default (S3), considers N71/N72, tags `0.3.0` (P4-16).
