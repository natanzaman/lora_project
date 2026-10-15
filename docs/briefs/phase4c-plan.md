# Phase 4c plan: the receipt path (B1, B5, B12 and friends), burst limits, meshctl harness

Planning chat 2026-10-14, read-only on code. Plans against `main` at 77f10f0 (Spec Draft 9, engine events, roster announce, MeshKit 0.2.0). Every bench number below is from build a857d77 (`docs/phase4-bench-session.md`, `docs/handoff-2026-10-14-phase4b.md`; both are uncommitted in the main checkout `/Users/natanzamanzadeh/lora_project/docs/`; the bench record is read-only for 4c, the F4 close-out still appends to it).

**Status: approved by the user 2026-10-14** (decisions in section 8, all recommendations taken; models changed: every Fable role runs on Opus). Nothing here is implemented.

## 1. What changed since the bench build (a857d77 → 77f10f0)

- The receipt path is unchanged in substance: `DeliveryEngine` flush loop, `queueReReceipt`, `applyReceipts`, `DeliveryConfig` receipt values and `Session` slot gating are the same code. Events (type 4) reuse it: an accepted event is receipted in the same batches and re-receipted under the same rule, so every finding below applies to events too.
- New automatic sends that compete for the node's 16 TX slots and the channel, **in festy only** (the demo app and `meshctl` never call `announce`; checked by grep): roster announces (on every `ready`, every 24 to 36 min, and the stranger rule 2 to 10 s after a newcomer is heard, at most once per 5 min) and tracked events (3 attempts, `want_ack`). Both go through `acquireQueueSlot` like texts and receipts. A reconnect in festy therefore adds one announce to the burst of held texts, their receipts and the senders' retries (B9).
- Festy backlog overlap (`festy_app/build/handoff/lora-improvement-notes.md`): #29 (no diagnostic kinds for events; receipt lines count events), #32 (simulated friends do not receipt the phone's events), #35 (receipt decision by body type in two simulator places). #32 is taken into batch C; #40 (NIDiscoveryToken 297 bytes) is a one-line note for `decisions.md` in 4c chat 1 (housekeeping, asked for by festy). Nothing else there touches the receipt path or delivery states.

## 2. Findings: cause, fix, files, tests, spec impact, risk

Severity words follow the agent files. "Confirmed" means by code or log reading in this chat; anything that needs firmware or air is a hypothesis until D1 or the bench says otherwise.

### B12 (main open question): receipts lost about two thirds of the time

- **Confirmed by reading (new):** receipts are one-shot packets. Spec 11 "Receipts" sets `want_ack = false`; `DeliveryEngine.swift:1171` writes them so, and `Session.swift` gives them `priority = .default`. Texts and events go with `want_ack = true` (`DeliveryEngine.swift:816`), so the firmware retransmits them until it hears a rebroadcast. That alone explains "texts B to A work first time, receipts A to B do not", and it matches F1(b), where receipts in the other direction (B to the phone) were lost too: the loss is **symmetric for receipts**, not an A-to-B weakness, which argues against candidate (b) (antenna).
- **Hypothesis (new, to test):** the receipt goes out 3 s after the text arrives (`receiptDebounceMs` 3000), which is exactly when the text's own relays are on air: with `hop_limit` 3 and about 50 strangers in rebroadcast-ALL mode, the second and third hop copies of the sender's text land near the sender in the 1 to 8 s after it was sent. Hidden-node collisions at the sender would hit the receipt, and every re-receipt also goes out 3 s after a retry, inside that retry's relay flood. Want_ack alone may not help: a broadcast's implicit ack is any rebroadcast, so a stranger relaying the receipt stops the firmware's retries whether or not the sender got it.
- **Still open:** candidate (c), a drop on B's side (replay window, `meshctl` crew mode). H5 tells (c) from air loss.
- **Fix (two steps):**
  1. 4c chat 1 adds the diagnosis tooling (H5, phone receipt ids in C5) and **receipt experiment knobs** in `DeliveryConfig`, default = today's spec values: `receiptJitterMs` (uniform extra delay added to the flush time, default 0), `receiptWantAck` (default false), `receiptRepeatAfterMs` (re-send the same entries once in a freshly sealed envelope after this delay, untracked, default nil = off). Exposed as development-only `meshctl` flags and Debug launch arguments in the app.
  2. The 4c bench chat runs the arms (section 6, R2) and picks one. A small follow-up chat (4c-3) then changes the spec 11 reference default and the config default, with the spec-adversary run scoped to that paragraph.
- **Files:** `Sources/MeshKit/Delivery/DeliveryTypes.swift`, `DeliveryEngine.swift` (batch C); `Sources/meshctl/CLISendTextCommand.swift`, `CLIWatchCommand.swift`, `CLIArguments.swift` (batch A2); `App/Model/LaunchOptions.swift`, `App/Model/MeshRuntime.swift` (batch D).
- **Tests first:** jitter stays inside its bounds and still respects the 10 s first-entry cap plus jitter; `receiptWantAck` sets `want_ack` (and `.reliable` priority) on receipt packets only; a repeat goes out once, freshly sealed (new nonce, new packet id), with the same entries, never repeats a repeat, and is dropped when the link is down instead of queued forever.
- **Spec impact:** none in chat 1 (knobs default to the spec; `want_ack` on receipts is not a MUST rule, so an experiment does not break interop). The default change in 4c-3 is a section 11 change.
- **Risk:** low. The knobs are additive; the real risk is choosing a default without bench data, which this plan avoids.

### B1: the phone wrote nothing to A for 7.5 min while holding receipts

- **Confirmed by reading:** `Session.swift:1173-1196` (`acquireQueueSlot`) waits while `freeSlots == 0`. `freeSlots` is changed only by a `QueueStatus` (`handle(queueStatus:)`, line 1030), by `releaseSlot`, and by `expireUnanswered` (5 s, line 1076) for writes the node never answered. `armUnansweredExpiry` (line 1089) runs only while there are unanswered writes. So once a `QueueStatus` with `free = 0` has answered the last write, **nothing in MeshKit ever re-checks**: senders wait 30 s (`queueWaitTimeoutMs`), fail with "node queue full", retry, and wait again. Heartbeats (`writeControl`, every 300 s, line 767) bypass the gate but do not register as unanswered.
- **Log reading (structure only, `jewsy-1045`):** last write 10:28:35 (a receipt, `rejected.32`), last `txQueue` line 10:28:47 `free 0`, then no `txQueue` line, no write and no handshake until 10:36:21 `free 15` and four receipt envelopes in the same second. The `txQueue` diagnostic is limited to one line per second with a flush, so any changed `free` would have been logged. Heartbeats were due at 10:28:42 and 10:33:42 (ready at 10:08:42) and released nothing, and 10:36:21 is not on that schedule: **what produced the 10:36:21 status is unknown**.
- **Two readings, D1 decides:** (i) firmware 2.7.26 pushes an unprompted `QueueStatus` when its queue leaves `free = 0` (I believe `MeshService::loop` does this; UNVERIFIED): then A's queue really was full for 7.5 min (relays at 34 to 57 % channel utilization plus A's own retransmissions of the phone's `want_ack` packets), the app was right to wait, and the real fix is keeping the queue from filling (slot reserve below, B13, B12). (ii) The firmware never pushes: then the app deadlocks and only a write ends it.
- **Fix, valid for both readings:**
  1. **Stale-zero probe.** When senders wait, `freeSlots == 0` and nothing is unanswered, send one zero-airtime probe after `queueProbeAfterMs` (proposed 15 s), backing off 15, 30, 60 s while the answer stays 0. Probe choice from D1: a heartbeat if 2.7.26 answers it with a `QueueStatus`; otherwise a local admin get request to our own node (packets to the local node get a `QueueStatus` and never enter the TX queue; plan.md "Firmware facts"), with its admin reply ignored. Never probe with a receipt or text: a refused receipt is lost today (S2).
  2. **Slot reserve for tracked sends** (decision 4): `OutgoingPacket.slotReserve` (default 0). Texts, events and announces wait while the node has 4 or fewer free; receipts may use the last slots, and an eligible waiter may pass an ineligible one (FIFO within each class). Receipts end retries, so they should never wait behind them.
- **Files:** `Sources/MeshKit/Session/Session.swift`, `SessionTypes.swift`, `Sources/MeshKit/Delivery/PacketSender.swift` (batch B; batch C then sets the reserve on its packets).
- **Tests first** (Session tests with `MockTransport` and a test clock): queue held at 0, then silence: a probe goes out after 15 s, a `free 15` answer releases every waiter in order; a probe answered 0 backs off 15/30/60 s and never sends more than one probe at a time; an unprompted id-0 `QueueStatus` with `free > 0` wakes waiters at once (covers reading i); with `free 3` and reserve 4 a receipt writes while a text waits, and the text writes once `free` reaches 5; no starvation: a waiting text still writes within `queueWaitTimeoutMs` when receipts keep arriving at `free 5`; probes stop on link down and on `stop()`.
- **Spec impact:** none (slot gating is client-internal; Android does not have to match it). Mentioned in `docs/festy-integration.md` only.
- **Risk:** medium. This is the most delicate state machine in Session (FIFO wake chain, `wakeInFlight`, cancellation). High effort, state-machine review.

### B5: a duplicate of an already receipted text drew no receipt

- **Confirmed by spec and code reading:** the re-receipt limit (spec 11 "Re-receipts", `reReceiptIntervalMs` 60 000, `DeliveryEngine.swift:1072-1099`) is longer than the gap between a sender's 2nd and 3rd attempts (`delay(2) = 40 s x J`, 30 to 50 s). The re-receipt for attempt 2 starts the 60 s clock, so attempt 3 is always absorbed. Trace `b1 3`: attempts 10:57:20, 10:57:37, 10:58:14; B re-receipted 10:57:42 and 10:57:45, and the 10:58:14 copy fell 29 s into the window. With the app's raised airtime level (B13) a text has only 2 attempts, so it gets two receipt chances in total.
- **Fix (S1, spec change, decision 1):** `reReceiptIntervalMs` 60 s → **20 s**. The smallest gap between two consecutive retries of the reference schedule is 30 s (attempts 2 to 3 at J = 0.75), so no genuine retry is ever absorbed, and a replayed envelope can still force at most 3 receipts per minute per pair. Alternative: one re-receipt per distinct `MeshPacket.id` with a 10 s floor (more exact, but ties a policy rule to a field outside the envelope).
- **Files:** `spec/PROTOCOL.md` section 11 (orchestrator), `Sources/MeshKit/Delivery/DeliveryTypes.swift` (batch C).
- **Tests first:** with J at 0.75 and 1.25, every one of attempts 2 to 5 of a sender produces a re-receipt; a duplicate 19 s after a re-receipt is absorbed, one at 20 s is not; the events schedule (3 attempts) likewise.
- **Spec impact:** section 11, one number and one sentence; no vectors (section 11 is not wire format), so no Python reference run; spec adversary on the changed paragraphs.
- **Risk:** low. More receipts on a busy channel (at most one per sender retry), which is what the rule is for.

### S2 (new, from B1): a refused receipt envelope loses its entries

- **Confirmed by spec reading:** spec 11 says a written `Receipts` envelope "is not tracked or retried, even if the node then refuses it". The bench had three receipt envelopes refused with `rejected.32` (10:26:48, 10:27:44, 10:28:35); their receipts were lost and only the senders' retries could repair them. A refusal means the packet never left the node, so re-queuing costs no airtime.
- **Fix (decision 1):** a `QueueStatus` with `res != 0` (other than 7) for a receipt envelope puts its entries back as pending (each as a receipt or a read, keeping its age), to be sealed afresh after `rejectedRetryDelayMs`. They still drop at 30 min. A `res` 7 or a Routing failure changes nothing (unchanged).
- **Where the resend goes:** to the same place as every receipt: the entries rejoin the phone's own pending receipt list, and the next batch seals them into a new `Receipts` envelope (fresh nonce, fresh packet id, together with any other pending entries) and writes it to the phone's own node, which broadcasts it on the crew channel. Nothing is sent through another node, another channel or the cloud. The slot reserve (decision 4) lets that write use the node's last free slots.
- **Files:** spec section 11 (orchestrator); `DeliveryEngine.swift` (batch C: track the packet id of each written receipt envelope until its `QueueStatus` or `pendingResultExpiryMs`).
- **Tests first:** refused with 32: entries pending again, the next envelope has a new nonce and packet id; read flags and ages kept; an entry older than 30 min is dropped; handed to node: nothing re-queued; a late refusal after the entries were re-receipted by a duplicate does not double them.
- **Risk:** low to medium (new bookkeeping in the flush path; data-loss class, so high effort).

### B6: a late receipt must move failed to delivered

- **Rejected as a code bug by reading, kept as a test:** `applyReceipts` (`DeliveryEngine.swift:631-680`) turns any `failed` record into `delivered` and clears `failure`, as spec 11 requires. The 11:01:02 receipt most likely named another text (H3 gap: B's `watch` logs counts only). Orchestrator check in chat 1 (structure only, `jewsy-1107`): which outbound record changed state at 11:01:02.
- **Tests first (batch C):** `failed(noReceipt)` then a receipt → `delivered`; the same after the raised-level verdict (B13); the same after a relaunch from the store; `ConversationTimeline` shows "Delivered" for it (batch D).

### B13 (new): the raised airtime level fails texts that arrived

- **Confirmed by reading and log:** above 25 % channel utilization `AirtimeGovernor` sets `raisedMaxAttempts = 2` and `raisedRetryDelayFactor = 3` (`AirtimePolicy.swift:17-18`). `housekeep` (`DeliveryEngine.swift:727`) then fails every text with 2 or more attempts at its next due time. `b1 3` had 3 attempts and its 4th due at 10:59:17; utilization rose to 34 % at 10:59:04 and the text failed `noReceipt` at 10:59:17 instead of being retried. The bench ran at 20 to 60 %, so most texts had 2 attempts, i.e. two one-shot receipt chances.
- **Fix (decision 3):** `raisedMaxAttempts` 2 → 4 and `raisedRetryDelayFactor` 3 → 2. Retries are the only repair for a lost receipt, and a text that arrived but shows "failed" makes the user re-send it (a new text, full airtime, shown twice). Position and ping limits stay.
- **Files:** `Sources/MeshKit/AppSupport/AirtimePolicy.swift` (batch D).
- **Tests first:** the raised decision carries 4 attempts and factor 2; a text with 3 attempts is retried, not failed, when the level rises; `ConversationTimeline` "attempt x of y" follows.
- **Risk:** low; app policy, reversible.

### B2, B7, B9: batching, jitter, one envelope after a reconnect

- **B2 is mostly in place:** receipts are already batched (3 s after the last arrival, at most 10 s after the first, 10 entries per envelope; spec 11). The burst numbers show it (5 to 9 receipts per envelope once released).
- **B9 explained by reading:** the 11 receipts in 5 envelopes after F13's reconnect are 6 receipts plus their reads (the app was open, and a pair counts twice against the 10-entry cap under the Upgrade rule), then re-receipts for B's retries arriving as duplicates. That is the repair working. No separate fix: B12's choice and the slot reserve cover it. In festy the reconnect also adds one announce.
- **B7** is B12's timing hypothesis; the jitter knob tests it.
- **Spec impact:** whatever 4c-3 picks for the receipt timing default.

### N50 target (4-text burst delivered within 30 s, 3 of 3) and F2 (12 of 12)

- **What it needs:** with texts at `want_ack` and receipts one-shot, a 4-text burst needs every receipt through on the first or second try. The pieces: B12 (a receipt mode that survives the relay flood), B5 (every retry re-receipted), B13 (enough retries), B1 slot reserve (receipts never wait behind retries; matters for 8-text bursts and for festy's announces and events). No sender pacing beyond the reserve: in F1(b) 4-text bursts never took A below 11 free, so the queue is not the limit at 4.
- **F2:** with 5 attempts and B5 fixed, a text fails only if all 5 receipt chances are lost. At today's measured loss (about 2/3 per envelope) that is about 13 % per text, so 12 of 12 would pass about 1 time in 5. F2 needs B12 fixed, not only B5.
- **Reachable?** On the bench's busy channel (20 to 60 %, about 50 strangers, B3) the 30 s target is uncertain even with all fixes: the second receipt chance comes after the sender's first retry at 15 to 25 s, plus 3 s, plus airtime. Plan: keep the target for the 4c bench retest; if it fails while A's channel utilization is above 30 %, adopt the decided limit in decision 6.

### B4, B8, B11 (app)

- **B4:** `ConversationTimeline.swift:62` already says "Failed: no receipt / It may still have arrived". What the user saw at 10:28 is unclear. Batch D checks the Simulator render of a `failed(noReceipt)` bubble (`-SimulatedNode` with a friend that never receipts) and adds a visible mark on the bubble if the state shows only in the details. Never claims "not delivered".
- **B8:** `BLETransport.connect` waits `bluetoothReadyTimeoutMs` (5 s) for `poweredOn` (`BLECentral.swift:192-214`) and then fails, so Session's reconnect backoff keeps cycling (16 attempts in 7 min). Fix: while the central reports `poweredOff`, `connect` waits for `poweredOn` without a timeout (cancellable; `unknown`/`resetting` keep the 5 s). Files: `Sources/MeshKit/Transport/BLE/BLETransport.swift` (and `BLETransportConfig.swift` if a knob is needed). If the fix needs `Session.swift`, the implementer stops and reports (batch B owns that file). Tests: fake central powered off, `connect` neither fails nor returns until powered on; cancel while waiting throws `CancellationError`; reconnect after power-on unchanged.
- **B11:** `ConversationTimeline.swift:177` uses `receivedAtMs` for an inbound bubble. Fix (decision 9): the bubble shows the sender's time, plus "arrived HH:MM" when the phone got it more than 60 s later (the details already show both). Ordering is unchanged (rows are ordered by `sentAtMs`). Clock skew (accepted ±10 min) can make the sent time look odd; the "arrived" part keeps it honest. Files: `ConversationTimeline.swift`, `App/Views/Texts/*` (batch D).

### B10: a text sent while the app was force-quit was lost once in two runs

Investigation only; no fix unless reading finds the cause.
1. D1 reads firmware 2.7.26 `PhoneAPI` close and the to-phone queue (`MeshService` to-phone queue size and drop policy while no client is connected; whether `PhoneAPI::close` discards queued packets).
2. Orchestrator, structure only: count the packets the phone received in the first 30 s after `ready` in run 1 (`jewsy-1135`/`jewsy-1140`) and run 2 (`jewsy-1220`). If run 1's hand-over was a full queue's worth of other packets, a to-phone queue overflow (oldest dropped) is the likely cause; festy hand-over item 5 stays either way.
3. Read `CoreBluetoothCentral` state restoration: iOS does not relaunch a force-quit app for Bluetooth events, so restoration is not in play after a force-quit; confirm the code does not assume otherwise.
4. Bench repeat (section 6, R5).

### Harness H1 to H5 (meshctl, batch A1)

- **H1:** `send-text --no-resume`: texts already in the state dir stay there untouched and are not sent; the summary says how many were skipped. Bench scripts also use a fresh `--state-dir` per run.
- **H2:** `nodes --json` adds `channelUtilization` and `airUtilTx` (from the NodeDB device metrics) for every node that has them, own node included.
- **H3:** `watch --json` receipt lines list the msg ids (16 hex digits, as the phone log) and the receipt envelope's packet id, both directions.
- **H4:** `send-text --json` writes and flushes one line per state change as it happens, not at the end. Long runs are started from the Terminal tab with `nohup` (bench chat; scripts live in `~/lora_hw_private/phase4c/`, not in the repo).
- **H5:** `send-text --log-packets FILE`: every packet B hears while sending, in `watch --json`'s format, including undecodable port-256 packets from A with their packet id, so "B's radio never got it" can be told from "B got it and dropped it".
- **Files:** `Sources/meshctl/CLISendTextCommand.swift`, `CLIWatchCommand.swift`, `CLINodesCommand.swift`, `CLIFormat.swift`, `CLIArguments.swift`, `CLIIO.swift`, `CLISession.swift` as needed; tests in `Tests/MeshKitTests/CLI/`.
- **Phone side (batch C, item C5):** the `receiptsEnvelope` diagnostic gets the envelope's packet id and the msg ids it carries, so the phone log joins B's packet log. This reverses the "counts, never the pairs" choice in `DiagnosticEvent.swift:104` (decision 8); msg ids are already logged on `outbound` and `incomingText` lines. `DeliveryUpdate.receiptsSent/.receiptsReceived` change shape, which is a public API change for festy (note in `docs/festy-integration.md`). `tools/field_report.py` learns the new fields (batch E).

### Unknown firmware facts (D1, read-only source reading)

Firmware tag `v2.7.26.54e0d8d` on GitHub (read-only web fetch; no hardware). Questions, each answered with file and line:
- Q1 Does `MeshService` push a `QueueStatus` when the TX queue leaves `free = 0` (B1 reading i)?
- Q2 What is `QueueStatus.res` 32? (Believed `ERRNO_UNKNOWN` from a failed `txQueue.enqueue`, i.e. queue full.)
- Q3 For a client broadcast with `want_ack`: how many retransmissions, at what spacing, and does any rebroadcast count as the implicit ack? What Routing result reaches the phone?
- Q4 `MeshPacketQueue` when full: does a higher-priority packet replace a lower one? Which priority do relayed packets get vs a phone packet with `.default` and `.reliable`?
- Q5 Does a `Heartbeat` get a `QueueStatus`? Does a local admin get request get one, and does it stay out of the TX queue?
- Q6 To-phone queue size and drop policy without a client; `PhoneAPI::close` (B10).
- Q7 Rebroadcast timing (contention window) for relays, to size the receipt jitter range.

Output: `docs/briefs/phase4c-firmware-notes.md` (committed with chat 1).

## 3. Spec changes (to the user; follows CLAUDE.md "Spec changes")

| Id | Section 11 change | When |
| --- | --- | --- |
| S1 | Re-receipt limit 60 s → 20 s (B5) | 4c chat 1, before any code |
| S2 | A refused `Receipts` envelope keeps its entries, sealed afresh (B1) | 4c chat 1, before any code |
| S3 | Receipt timing / `want_ack` / repeat reference default (B12, B7) | 4c-3, after the bench arms |

Draft number: the orchestrator follows the spec's own revision convention (Draft 10 if section 11 edits bump it). No vector changes (section 11 is not wire format), so no `tools/vectors` or Python reference work; `meshkit-spec-adversary` runs once on the changed paragraphs before batch C starts, and its checklist goes to batch C's implementer.

## 4. Batches (no two implementers on one file)

| Batch | Scope | Agent, model, effort | Files it may edit | Starts after |
| --- | --- | --- | --- | --- |
| S | S1 + S2 in `spec/PROTOCOL.md` section 11 | orchestrator; then `meshkit-spec-adversary`, Opus, high (scoped to the two paragraphs) | `spec/PROTOCOL.md` | approval |
| D1 | Firmware notes Q1 to Q7 | general-purpose, Sonnet, medium (read-only, web) | `docs/briefs/phase4c-firmware-notes.md` (new) | approval; parallel with S and A1 |
| A1 | H1 to H5 | `meshkit-implementer`, Sonnet, medium | `Sources/meshctl/*` listed above, `Tests/MeshKitTests/CLI/*` | approval; parallel |
| B | B1 probe + slot reserve | `meshkit-implementer`, **Opus**, high (state machine) | `Session/Session.swift`, `Session/SessionTypes.swift`, `Delivery/PacketSender.swift`, `Tests/MeshKitTests/Session/*` | D1 (probe choice) |
| C | S1, S2, receipt knobs, B6 tests, C5 receipt ids, festy #32 | `meshkit-implementer`, **Opus**, high (S2 is data-loss class) | `Delivery/DeliveryEngine.swift`, `DeliveryTypes.swift`, `DeliveryStore.swift` (only if needed), `Diagnostics/DiagnosticEvent.swift`, `DiagnosticMapper.swift`, `DiagnosticFormat.swift`, `DiagnosticRedaction.swift`, `Simulation/SimulatedNode+Firmware.swift`, `Tests/MeshKitTests/Delivery/*`, `Diagnostics/*`, `Simulation/*` | S settled, B committed to the tree (uses `slotReserve`) |
| A2 | meshctl receipt knob flags (development only, warn) | `meshkit-implementer`, Sonnet, medium | `Sources/meshctl/CLISendTextCommand.swift`, `CLIWatchCommand.swift`, `CLIArguments.swift`, CLI tests | C |
| D | B4, B8, B11, B13, Debug launch args for the knobs, B6 render test | `meshkit-implementer`, Sonnet, high | `AppSupport/AirtimePolicy.swift`, `AppSupport/ConversationTimeline.swift`, `Transport/BLE/BLETransport.swift`, `BLETransportConfig.swift`, `App/Model/LaunchOptions.swift`, `App/Model/MeshRuntime.swift`, `App/Views/Texts/*`, `App/Views/TextsTab.swift`, tests in `AppSupport/`, `BLE/` | C (knob names); parallel with A2 and E |
| E | `field_report.py` reads the new receipt fields | `implementer`, Sonnet, medium | `tools/field_report.py`, `tools/field_report_test.py` | C |

Orchestrator-only: `spec/`, `plan.md`, `decisions.md` (N-ids for B1 to B13 and H1 to H5, S1/S2, the festy #40 note), `docs/festy-integration.md` (API change, slot reserve, hand-over update), `docs/testing-map.md`, briefs in `docs/briefs/phase4c-<batch>.md`, structure-only log checks (B6, B10, N55 `packet_heard` per hour).

Two chats (large phase, CLAUDE.md "Context"): **chat 1** runs S, D1, A1, B, C, A2, D, E, the gate, and writes a handoff; **chat 2** runs the exit review and fixes, the gate, updates `plan.md`, commits.

## 5. Exit review (chat 2)

All reviewers run on Opus 5.5 (user, 2026-10-14). Two runs, split by area so each stays inside a reasonable context:
- **Review 1, `meshkit-code-reviewer`, Opus, high:** batches B and C (Session slot gate and probe, receipt re-queue, knobs, receipt ids), the spec diff (S), and the risky parts of D (`BLETransport.swift`, `AirtimePolicy.swift`). Not `xhigh`: no `Crew/` or wire-format change. B and C are Opus-written, so author and reviewer share a model; say so in the handoff.
- **Review 2, `meshkit-code-reviewer`, Opus, medium:** A1, A2 (meshctl tooling), E (`field_report.py`), and the rest of D (`ConversationTimeline.swift`, views, launch arguments). Medium deviates from CLAUDE.md's "high" for the exit review; this code is test tooling and display only. Reverse: run it at high.
- `meshkit-cross-reviewer` is never launched by Claude Code; skip while `.cursor/MODEL_RESTORE.md` is in effect.
- Fixes: one `meshkit-implementer` per file set (Opus for B/C files, Sonnet for the rest); effort medium for bug/minor findings, high for data-loss or state-machine findings; regression test first. Fix re-check by `meshkit-code-reviewer`, Opus, medium, for each serious finding.
- List spec-adversary checklist properties that did not become tests in the handoff.

## 6. Hardware retest (4c bench chat, with the user, after chat 2)

Preconditions: F4 closed out; app and `meshctl` built from the 4c commit (`.build-hw` or `.build-orch`); every run with a fresh `--state-dir` and `--no-resume`; raw output to `~/lora_hw_private/phase4c/`; scripts there, started by the user in the Terminal tab with `nohup` (H4), results written line by line; `meshctl nodes --json` on B before and after each run (H2). Ask before every connection; standing rules in `docs/hardware.md`.

- **R1 Diagnosis (B12):** B sends 12 texts, one per 60 s, `--log-packets`; phone locked, baseline receipt mode. Join B's packet log with the phone's `receiptsEnvelope` packet ids: per envelope "B's radio never heard it" / "heard, not applied". If any were heard and not applied, stop and treat it as a B-side bug.
- **R2 Arms** (phone as receiver, knobs set by Debug launch arguments through `devicectl`, ask first; 12 texts per arm, one per 60 s, fresh state dir): (a) baseline, (b) jitter 0 to 9 s on top of the 3 s debounce (range from D1 Q7), (c) `want_ack`, (d) repeat after 8 s. Record per arm: first-receipt success, delivered within 30 s, A's channel utilization. Pick the best first-receipt rate; on a tie, the least airtime. The user approves the pick.
- **R3 F1 rerun** with the picked arm: (a) `meshctl send-text --count N --every 2` for N = 1, 4, 8, 3 runs each, 3 min apart, `--log-packets`; (b) 4-text bursts typed on the phone, 3 runs, B on `watch` with the same arm flags.
- **R4 F2 rerun:** 12 texts, one per 5 min, phone locked 60 min, picked arm.
- **R5 B10 repeat:** force-quit with the time noted to the second; B sends at 1, 3 and 6 min after; timestamps on both sides; relaunch after 10 min.
- **Pass criteria:** F1: 4 of 4 within 30 s in 3 of 3 runs (or decision 6's limit, with A's channel utilization per run); 8-text runs: no phone hold longer than 30 s while A reports a free slot, no refused receipt lost. F2: 12 of 12 delivered on B; the phone log shows each received and receipted while locked. B5: no `failed: no receipt` on the sender for a text the receiver logged. B1: the probe line appears whenever the phone holds writes at `free 0` for 15 s.

Then 4c-3 (small software chat): S3 spec default, config default, spec adversary on that paragraph, gate, commit, tag (decision 10).

## 7. Deferred, with reasons

- **B3** (busy bench, about 50 strangers): environment, not code; it sets the conditions for decision 6 and F10.
- **N54** (node stats held inside 60 s): harmless for %/h; F4 uses minute samples.
- **N55** (`packet_heard` volume): orchestrator computes lines per hour from the bench logs in chat 1 (the 10:00 hour had 149 in 45 min, far below the 2000-event cap); close it if every hour is similar, else keep.
- **B10 fix:** only after a cause is found (investigation above).
- **Festy backlog** items other than #32 and #40 (facade, positions replay, AtomicJSONFile, multi-crew design #41 and so on): not the receipt path; a festy-integration lora phase.
- **A receipt for each pair until the sender confirms (receipt acks):** a protocol change with more airtime; only if R2 shows every arm fails.

## 8. Decisions (user, 2026-10-14)

Answered: 1 yes (20 s; S2 resend explained in section 2, S2), 2 knobs and bench arms, 3 yes, 4 yes (reserve 4), 5 yes, 6 yes, 7 changed: **every Fable role runs on Opus** (implementers of B and C at high, spec adversary at high, both exit reviews per section 5), Sonnet keeps A1, A2, D, E, D1; 8 to 10 yes ("sounds good" for the rest). The orchestrator records these as decisions in `decisions.md` in chat 1, each with how to reverse it. The list below is the original wording, kept for reference.

1. **S1 and S2 (spec 11):** re-receipt limit 60 s → 20 s, and a refused receipt envelope keeps its entries. *Recommend: approve both* (both are confirmed causes of lost confirmations; neither costs airtime that the rule does not already intend).
2. **How to fix B12:** knobs plus a bench comparison of four arms before choosing, vs choosing `want_ack` on receipts now. *Recommend: knobs and bench arms* (a stranger's rebroadcast can satisfy the implicit ack, so `want_ack` may not help; the relay-flood timing is just as likely).
3. **B13:** raised airtime level keeps 4 attempts and delay factor 2 (today 2 and 3). *Recommend: yes.* Reverse: restore the two numbers in `AirtimePolicy`.
4. **Slot reserve:** texts, events and announces wait while the node has 4 or fewer free slots; receipts may use them. *Recommend: yes, reserve 4.* Reverse: reserve 0.
5. **B1 probe:** a zero-airtime probe after 15 s at `free 0` with nothing unanswered, backing off 15/30/60 s. *Recommend: yes*, whatever D1 finds (it costs no airtime and removes the deadlock reading).
6. **N50:** keep "4 of 4 within 30 s, 3 of 3" for the retest; if it fails while A's channel utilization is above 30 %, adopt the limit "4 of 4 within 60 s, 3 of 3, at utilization up to 40 %; above that, report only; and never `failed: no receipt` for a text that arrived (F2 12 of 12)". *Recommend: yes.*
7. **Models** (CLAUDE.md vs the user's 2026-10-14 guidance): Fable implements B and C (Session state machine, receipt data path); Sonnet implements A1, A2, D, E; Opus reviews Fable's code; Fable reviews Sonnet's code and runs the spec adversary (CLAUDE.md says Opus for the adversary; the newer guidance says Fable reviews non-Fable work, and the spec text is the orchestrator's). Orchestrator Sonnet 5.5 high per CLAUDE.md, or the user's pick. *Recommend: as written.* Reverse: Sonnet implements everything, Opus reviews and runs the adversary.
8. **Receipt ids in the phone log** (reverses "counts, never the pairs"): *Recommend: yes*, msg ids are already in the log, and the bench cannot trace a lost receipt without them.
9. **B11:** the bubble shows the sent time plus "arrived HH:MM" when more than 60 s later. *Recommend: yes.*
10. **Tag:** tag `0.3.0` and push after 4c-3 (receipt defaults final, one festy bump), not after chat 2. *Recommend: after 4c-3*, unless festy needs B5/B13 sooner.
