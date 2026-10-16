# Exit review brief: Phase 4c-3 (receipt default, timer fix, N71) (2026-10-16)

Reviewer: `meshkit-code-reviewer`, Opus, effort high (no `Crew/` change; the only wire-visible change is the receipt `want_ack` default, a radio flag, not envelope encoding). Build folder `.build-review/` (cold). Read each named file once, then report. Do not edit the repo.

## Scope
Worktree `/Users/natanzamanzadeh/lora_project/.claude/worktrees/lora-4c3-receipt-default-timers`, branch `lora-4c3-receipt-default-timers`, commit b1d068b (tree clean apart from an untracked `tools/ref_python/.venv` symlink). Diff: `git diff 4177a7e b1d068b -- Sources Tests` (17 files, about 560 lines). Run `git diff --stat` first. Leave out `spec/` and `docs/` except where named below.

What the batch should do: `docs/briefs/phase4c-3.md` (items A, B, C). Spec: `spec/PROTOCOL.md` section 11, the **Receipts.** paragraph only (normative for the default, the refusal hold-off and "oldest first"). Decisions: `decisions.md` T2, N71, N72, N74, P4-17, P4-18 (grep for them; read only those entries).

Read whole (they hold state): `Sources/MeshKit/Delivery/DeliveryEngine.swift` and `Sources/MeshKit/Session/Session.swift`. For `NodeConfigExecutor.swift`, read the changed hunks and the timers around them.

Already known, do not report again:
1. N72 (config re-read drops refusal tracking): deferred, needs a public `PacketSender` signal.
2. N74 (development-only receipt repeat can be written inside a hold-off): deferred minor.
3. No test for the NodeConfigExecutor discard cutoff (`max(deadline, now + 1)`) or for the meshctl ack window.
4. The flush loop's guard that keeps `flushAllAfterHoldOff` when a hold-off starts during the write is untested.

## Focus
1. **N71 fix (highest):** the receipts send as a cancellable child task, cancelled in `restore` when a hold-off starts. Check every path: cancel landing before the write, during the slot wait, and after the packet id came back (must count as written). A cancelled send must leave entries pending (no seal kept, still in `pending`, `inFlightReceipts` cleared, `sendsInFlight` balanced), must not set the 5 s `receiptBlockedUntilMs` block, and everything flushes together when the hold-off ends. Look for actor reentrancy across the `await`: a second flush, a link loss (`endConnection`), a stop or a second refusal arriving while the child task runs; a stale handle cancelling a newer send; a leaked or never-cleared handle.
2. **T2 timers:** each `sleep(untilMs:)` site computes the absolute deadline in the arming actor turn. `endOfLink()` returning the reconnect time read after `setState(.waitingToReconnect)`, and `nextReconnectAtMs` staying consistent with what the supervisor sleeps on. `armUnansweredExpiry`: the right oldest entry, re-arming when the queue changes, cancellation of an older timer. The discard cutoff's behaviour is unchanged. The protocol-extension default for `sleep(untilMs:)` (returns at once when the deadline is past; a consumer's own `MeshClock` still compiles; no overflow on a huge or negative deadline). Plain relative timers (handshake, heartbeat, slot wait and the others listed in the brief) were meant to stay unchanged: report any that changed.
3. **Receipt default (A):** `receiptWantAck` true by default reaches every receipt write path; meshctl `--receipt-want-ack` / `--receipt-no-want-ack` parse, conflict error, and that omitting both leaves the library default (nil means "not overridden").
4. **Test support:** `ManualClock` additions (`sleep(untilMs:)`, `beforeNextSleep`, `jumpAtFirstTouch`, `jumpBeforeEachSleep`, `waitForSleeper(after:)`) are race-free under parallel test load and cannot hang a test; the fake sender's `setSlotWait(afterWrites:)`. Do the 8 `SleepUntilProofTests` and the N71 regression test check the rule they name, or would they pass on the old code?
5. **Triage the chat 1 implementer's open notes; give a verdict on each (real bug, minor, or not a bug) with the spec text:**
   - (4) `Sources/meshctl/CLISendTextCommand.swift` around line 403: the burst spacing (`--every`) is a relative timer and was left alone. Is it a T2 site (late by a clock move) or a "from registration" timer?
   - (5) `restore` puts a restored entry after pending entries of the same age; does spec 11 "oldest first" require anything for ties, and can the order change what goes in a chunk in a way that matters?
