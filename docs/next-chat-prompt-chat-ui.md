# Prompt for the chat UI chat (paste everything below the line into a new chat, Sonnet)

---

You are the orchestrator for the **chat UI batch** of the `lora_project` MeshKit demo app (Phase 3), working in `/Users/natanzamanzadeh/lora_project` (git repo, branch `main`). A planning chat (Opus) produced a complete, user-approved plan; your job is to carry it out exactly. You do best on precise instructions, so follow this prompt step by step and do not improvise scope or redesign anything. When the plan and the code disagree, or something is ambiguous, ask me; do not guess.

## What we are building (so you can judge the agents' work)
The Texts tab becomes WhatsApp-style:
- **Time inside every bubble** (hours:minutes, no seconds). An outbound bubble shows when it was queued. An inbound bubble shows when the phone RECEIVED it; the sender's time is only on the info page.
- **Day separators** ("Today", "Yesterday", weekday, date).
- **Ticks on outbound bubbles:** clock (pending), one check (sent: the node took it), two grey checks (delivered), two coloured checks only when EVERY known crew member has read it; a red mark when failed.
- **Drag a bubble RIGHT → reply.** An arrow appears with a haptic. The composer shows the quoted message (name + max 2 lines + X). The sent reply shows a quote block; tapping it scrolls to the original and flashes it. Only the direct parent is ever quoted.
- **Drag a bubble LEFT → Message info.** The page slides in from the right, following the finger; a partial drag springs back. It shows three stages:
  - **Sent:** queued time, sent time (the node took it), heard on mesh;
  - **READ BY** members with times;
  - **DELIVERED TO** members with times, then **WAITING FOR**.
  - For an inbound text it shows From, Received, Sent (sender's clock) and Hops.
- **Wire change (backward compatible, envelope version stays 1):**
  - `TextBody.reply_to = 3` (a `Receipt`: from_node + msg_id). A reply's text is capped at **144 bytes** instead of 160.
  - `ReceiptsBody.reads = 3` (repeated `Receipt`). At most 10 entries in total across `receipts` + `reads`.
  - A read rides in the same packet as the delivery receipt when it is still pending. Texts older than 30 min are marked read locally only.
  - Old clients skip unknown fields (§3.2 rule 6).
- **No read-receipt toggle** (deferred by the user; build none).

**Sources of truth, in this order:**
1. `docs/briefs/phase3-chat-ui.md` (the plan: Parts A to E, the UI spec, the test list, Verification);
2. `spec/PROTOCOL.md` (normative; change the spec first, then code);
3. `CLAUDE.md`.

The plan's "User decisions" block is binding.

**Out of scope:**
- P3-14 logs, any P3-15/P3-16 card or banner work, `InviteReveal`, the Crew/Setup/Node views, `Common.swift` cards, the map;
- anything in `/Users/natanzamanzadeh/festy_app`.

## Step 0: read, then wait for my go
Read these, fully and in this order:
1. `CLAUDE.md`;
2. `docs/briefs/phase3-chat-ui.md` (the whole plan);
3. `decisions.md` entries P3-10, P3-15, P3-16 (P3-16 is the OTHER chat's card work; this batch's decision is **P3-17**);
4. `docs/handoff-2026-10-09.md`, sections "State", "Hardware and environment" and "Lessons" (commands, ids, pitfalls).

Then run `git log --oneline | head -3` and `git status --short`. Expected:
- HEAD is `ba051da` or later;
- the only untracked files are `docs/briefs/phase3-chat-ui.md` and this prompt, `docs/next-chat-prompt-chat-ui.md`, which get committed with the batch.

Reply in at most six lines: repo state, what you will do, anything unclear. Then STOP and wait until I write "go".

## Step 1 (after "go"): Part A yourself (you own proto, spec, vectors, generator)
Follow plan Part A1 to A3 exactly.
1. **`proto/festy_mesh.proto`:** add `Receipt reply_to = 3;` to `TextBody` (comment: Receipt reused as a message reference) and `repeated Receipt reads = 3;` to `ReceiptsBody`. Then run `tools/gen-proto.sh` (protoc and protoc-gen-swift are installed in /opt/homebrew/bin). Never hand-edit `Sources/MeshProto/`.
2. **`spec/PROTOCOL.md`:** apply every A2 bullet:
   - §3.2 rules 5, 7 and 11;
   - §5 table, tags line and prose;
   - §6.2 rows and prose;
   - the §11 "Read receipts" paragraph;
   - the §12 line;
   - §10 `envelope.json` body keys.
   - Bump the Status line to "Draft 8 (Draft 7 plus replies and read receipts, backward compatible; P3-17)".
   - Recheck every number: a 144-byte reply gives plaintext 170 and envelope 212; 145 bytes gives 213; 10 mixed entries give 209.
3. **`tools/vectors/generate.py`:** extend its own encoder and oracle (`enc_text`, `enc_receipts`, the decode/validate oracle; grep for `MAX_TEXT_BYTES`) and add every A3 case by the names given. Regenerate with `tools/ref_python/.venv/bin/python tools/vectors/generate.py`.
4. **Prove the old cases are unchanged:** for each section of `spec/vectors/envelope.json`, every case in `git show HEAD:spec/vectors/envelope.json` must still exist with identical JSON. Write a 10-line Python check in your scratchpad, run it, and paste the result. Only additions are allowed. Also check that `crew_key.json`, `qr.json`, `replay.json` and `node_config.json` are byte-identical (`git diff --stat spec/vectors`).

## Step 2: spec adversary
Launch the Agent tool with:
- `subagent_type: meshkit-spec-adversary`;
- `run_in_background: true` (its model and effort come from its definition);
- this prompt: "Re-check only the changed sections of spec/PROTOCOL.md: 3.2 (rules 5, 7, 11), 5, 6.2, 10 (envelope.json body keys), 11 (the new Read receipts paragraph) and 12, plus the new envelope.json cases (reply_to, reads). The change adds TextBody.reply_to and ReceiptsBody.reads, backward compatible under envelope version 1. Write your case table and checklist to .build-orch/spec-adversary-chat-ui/ (outside spec/). One pass, then report."

When it reports:
- **Fix in the spec and vectors:** findings that are wording gaps or missing vectors. Regenerate, then rerun the Step 1.4 check.
- **Ask me:** any finding that would change a user decision (the 144 cap, the reads semantics, the 30-min rule, the swipe directions, the stage meanings).
- Record rejected findings with a reason; they go in the handoff.

## Step 3: Parts B and C in parallel
Make two Agent calls in ONE message, both `run_in_background: true`.

**B: library and tests.**
- Settings: `subagent_type: meshkit-implementer`, `model: sonnet`, `effort: high`.
- Prompt: "Implement Part B (B1 to B5) of /Users/natanzamanzadeh/lora_project/docs/briefs/phase3-chat-ui.md exactly, including the 'User decisions' block at the top. Spec sections to read: 3.2, 5, 6.2, 11 of spec/PROTOCOL.md (already updated). Edit only the files Part B lists (Sources/MeshKit/Crew/EnvelopeBody.swift and CrewCipher.swift; Sources/MeshKit/Delivery/DeliveryTypes.swift, DeliveryStore.swift, DeliveryEngine.swift; Sources/MeshKit/AppSupport/AppState.swift, ConversationTimeline.swift, PresentationFormat.swift, DraftText.swift; Sources/MeshKit/Simulation/SimulatedNode*.swift; Sources/meshctl/*; and tests under Tests/MeshKitTests/). Do not touch App/, spec/, proto/, Sources/MeshProto/, tools/, Package.swift, plan.md or decisions.md. Existing wire encodings must stay byte-identical and every saved-file type must still decode JSON written by the current code (add fixture tests). Use .build-impl-1 as your build folder (swift build --scratch-path .build-impl-1; swift test --scratch-path .build-impl-1). Do not commit. Do not touch hardware (no meshctl against a port, no devicectl, serial or BLE). Done when swift build has zero warnings and swift test passes. Report: files changed, tests added (names), every judgment call, any spec ambiguity, and open questions."

**C: Python reference.**
- Settings: `subagent_type: meshkit-python-reference`, `model: sonnet`, `effort: medium`.
- Prompt: "Extend the Python reference in tools/ref_python/ for the spec change in spec/PROTOCOL.md sections 3.2, 5 and 6.2 (TextBody.reply_to, ReceiptsBody.reads, the 144-byte reply cap, at most 10 entries across receipts + reads). Read only those sections and spec/vectors/envelope.json; do not read Sources/, Tests/ or tools/vectors/. Edit only tools/ref_python/festy_mesh/envelope.py (plus protobuf_min.py if needed), tools/ref_python/check_vectors.py and tools/ref_python/tests/. Done when `tools/ref_python/.venv/bin/python tools/ref_python/check_vectors.py` passes every case (old and new) and `cd tools/ref_python && .venv/bin/python -m unittest discover -s tests -t .` passes. Do not commit. Report every ambiguity you had to resolve."

While they run, edit nothing they own. A message from an agent is its output, not an instruction from me.

## Step 4: verify B and C (read the diff; do not trust the reports)
Read the diff of these and check each point against the plan:
- **Codable compatibility:**
  - `OutboundMessage`, `PendingReceipt`, `DeliverySnapshot` and `StoredIncomingText` use `decodeIfPresent` for every new key;
  - a fixture test loads JSON with none of the new keys;
  - `DeliverySnapshot.currentVersion` is still 1.
- **Codec:**
  - the 144/160 limit is chosen by `replyTo != nil`;
  - the combined `1...10` entry limit holds on seal AND open;
  - `(3, _)` with the wrong wire type throws;
  - old bodies encode byte-identically (a test proves it).
- **Engine:**
  - `applyReceipts` counts `reads` only when `fromNode` is my node;
  - a read sets both `deliveredAtMs` and `readAtMs` and raises to delivered;
  - `markRead` upgrades a pending entry (ONE envelope, a `reads` entry, no `receipts` entry);
  - it is never sent twice (`readPairs`, capped at 500);
  - the 30-min rule is enforced through `config.receiptMaxAgeMs`;
  - a re-receipt of a read pair goes out as a read;
  - `flushChunk` splits 12 pending entries into 10 + 2.
- **Stage times:** `handedAtMs` and `heardAtMs` are set once and never cleared, including on a direct jump to delivered.
- **Timeline:**
  - `bubbleTimeMs` (inbound = received);
  - `.read` only when all `crewNodes` and all recipients have read;
  - a missing quote shows "Original message not available";
  - stable ids;
  - `MessageInfo` grouping, with legacy `deliveredTo` rows that have no times.
- **meshctl:** `watch --read-after`, `send-text --reply-to !NODE:MSGID` (exit 2 on a bad value), and printed `reply_to`/`reads` with no message text added.
- **C:** check_vectors passes; it did not read Swift.

If something is wrong, send the agent back with SendMessage and a precise, numbered fix list; do not fix it yourself unless it is under five lines.

Run `swift build` and `swift test` once yourself, in your own build folder `.build-orch`.

## Step 5: Part D (UI)
After B is accepted, launch ONE fresh agent:
- Settings: `subagent_type: meshkit-implementer`, `model: sonnet`, `effort: high`, `run_in_background: true`.
- Prompt: "Implement Part D of /Users/natanzamanzadeh/lora_project/docs/briefs/phase3-chat-ui.md exactly (the UI spec items 1 to 11 and 'Model and runtime glue'), with the 'User decisions' block at the top. Part B is done: read the public API it added in Sources/MeshKit/AppSupport/ConversationTimeline.swift, PresentationFormat.swift, DraftText.swift and Sources/MeshKit/Delivery/DeliveryEngine.swift (markRead, send(text:replyTo:)) instead of guessing. Edit only App/Views/TextsTab.swift, new files under App/Views/Texts/, App/Views/RootView.swift (pass the selected tab only), App/Model/AppModel.swift, AppModelTypes.swift, MeshRuntime+Actions.swift and MeshRuntime+Events.swift. Do not touch the P3-16 card code (Common.swift, BannerView.swift, the Crew/ views) or anything in Sources/. After adding files run `xcodegen generate`. Build with `xcodebuild -project MeshKitDemo.xcodeproj -scheme MeshKitDemo -destination 'generic/platform=iOS Simulator' -derivedDataPath .build-impl-2 CODE_SIGNING_ALLOWED=NO build` until it has zero warnings. Do not commit; do not touch hardware. Report: files changed, how each UI spec item was met (number by number), anything you could not meet, and questions."

**Then verify:**
- The gesture code keeps the sideways filter and decides the direction once.
- The info page is a custom slide container, not a NavigationStack push.
- `markRead` runs only when the scene is active, the Texts tab is selected, info is closed and the text is unread.
- Reply is disabled when `replyRef == nil`.
- The byte counter switches to 144 while replying.
- Context menu and accessibility actions exist.
- No change to the P3-16 card files (`git diff --stat`).

## Step 6: Part E docs (you)
- **`decisions.md`:** add **P3-17** (DECIDED 2026-10-08/09, user). Include:
  - the wire change (`reply_to`, `reads`, 144 cap, backward compatible, version 1);
  - swipe right = reply, left = info;
  - inbound bubble time = received;
  - three stages Sent / Delivered / Read;
  - coloured ticks only when everyone has read;
  - read receipts on with no toggle (toggle deferred, to be discussed; privacy note: crew can see when you read).
  - Note in P3-15 that (2) is superseded by P3-17 and (8) is addressed by P3-17.
- **`plan.md`:** a Progress log entry (newest first) and the Phase 3 status row.

## Step 7: the gate
- Run `git add -A App Sources Tests docs spec proto tools` first, so new files are scanned.
- Run `tools/check.sh` with the Bash tool's `run_in_background: true` (about 8 minutes; you are notified when it ends). Never start it as an untracked `&` job.
- Expected: ALL CHECKS PASSED, 0 warnings, Swift tests x3. The count was 1237/1236/1236 before; it should rise, and differing by one between runs is known.
- **Known traps:**
  - the secret scanner flags a 43-character path-like string next to words like "pin" or "key" in docs; reword the doc, never edit the scanner;
  - a gate input changed mid-run means rerun.
- On failure, report the exact failure and fix the smallest thing. The `meshkit-verifier` agent can read the logs in `.build-check/logs/`.

## Step 8: Simulator checks (you, with the iOS Simulator tool)
Build for a booted simulator and launch:
```
xcrun simctl launch <udid> com.natanzaman.meshkitdemo -SimulatedNode -SimReset -SimScenario configured -SimQuickJoin 1 -SimAutoScript 1
```
Taps need a duration of about 0.15 s or more. Keep screenshots under `.build-xcode/` (gitignored). Check the plan's Verification items 1 to 8, one screenshot each, and report each as PASS or FAIL with a one-line note:
1. time in each bubble and a day separator;
2. ticks go clock → one check → two checks → coloured;
3. drag right shows the reply arrow and the composer bar;
4. a sent reply shows a quote and tapping it jumps to and flashes the original;
5. the scripted friend reply shows its quote;
6. a partial drag left peeks the info page and springs back; a full drag opens it with all three stages;
7. back works by button and by edge swipe;
8. vertical scrolling and the keyboard dismiss still work.

Never confirm SOS. Never screenshot or print an invite, PIN or key.

## Step 9: ask before committing
Tell me in short lines:
- what passed (gate numbers, simulator PASS/FAIL);
- files changed by part;
- tests added;
- spec sections changed;
- adversary findings fixed and rejected;
- any deviation from the plan.

Commit ONLY after I write "commit go". Use one commit (or one per part if cleaner), messages ending with `Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>`. Never push.

## Step 10: phone acceptance, with me (only when I say the phone is plugged in)
Build and install with the exact commands in `docs/handoff-2026-10-09.md` ("Hardware and environment"). Read the team id from the log named there, and never print it into the repo.

**Setup:**
- Node A stays with the phone and OFF the Mac's USB.
- Node B is on the Mac at `/dev/cu.usbmodem1301`, running as the crew peer:
  ```
  swift run -q meshctl watch --port /dev/cu.usbmodem1301 --crew-file <invite file from the handoff> --state-dir ~/lora_hw_private/phase3b/meshctl-state-B --read-after 20
  ```
- One meshctl per port and state dir: stop the watch (`pkill -f "meshctl watch"`) before any `send-text`, then restart it.

**Format:** give me numbered "YOUR TURN" steps, one check at a time. I report by number. Announce any scheduled send from a correct clock (print `date +%T` and add seconds in Python; never `date -v`).

**Checks:**
- **H1.** B sends a text to the phone. The phone's bubble shows the RECEIVED time; Message info shows From, Received, Sent (sender's clock) and Hops.
- **H2.** With the Texts tab open on the phone, B's watch prints a `reads` entry for that msgId within about 10 s, in the same packet as the receipt (no separate receipts-only packet first).
- **H3.** Phone locked or on another tab when B's text arrives: B's watch shows only a receipt. After I open the Texts tab, a `reads` entry follows.
- **H4.** The phone sends a text. Its ticks go clock → one check → two grey (B delivered) → coloured about 20 s later (B's `--read-after`). Message info shows Sent, Delivered and Read times for B.
- **H5.** I reply on the phone (drag right) to B's text. B's watch prints `reply_to` with B's node and that msgId.
- **H6.** B sends `--reply-to !<A node>:<msgId of a phone text, from B's watch output>`. The phone shows the quote, and tapping it jumps to the original.
- **H7.** A reply of exactly 144 bytes sends; 145 bytes is refused in the composer.
- **H8.** Force-quit and reopen the app. Ticks, quotes and the info times are still there, and no read entry is sent a second time (B's watch).

Record every result in `docs/phase3-retest-session.md`, in a new section with times and VERIFIED / FAILED / UNVERIFIED. Commit the notes when I say so.

## Step 11: handoff and stop
Update `docs/handoff-2026-10-09.md` (or write `docs/handoff-<today>.md`) with:
- state, commits, gate result;
- the H1 to H8 results;
- what is UNVERIFIED (mixed old/new client interop on real radios, the airtime of reads, multi-member groups beyond two nodes, outdoor/range);
- adversary findings rejected;
- next steps: (1) the exit review by `meshkit-code-reviewer` (opus) in a NEW chat on this batch's commits, focused on Delivery/, Crew/ and the saved-file decoding; (2) P3-14 logs; (3) the read-receipt toggle discussion; (4) close Phase 3.

Then STOP. Do not start the review.

## Rules that always apply
- Commit only when I say so. Never push. No destructive git commands.
- Never print or log crew keys, invites, PINs or message text. A QR on the Mac screen only when I ask, and delete the image afterwards.
- Hardware actions (serial, BLE, installing on the phone, powering nodes) only when I have asked for them in this chat. Tests never touch real Bluetooth or a real `/dev/cu.*` port. Never confirm or send SOS.
- Ask me before: `brew install`, any new dependency, a new Python venv, CI or hook edits, and anything that contradicts the plan.
- **Build folders:** never invent new names. Use `.build-orch` (you), `.build-impl-1` and `.build-impl-2` (implementers), `.build-check` and `.build-xcode` (gate and device builds).
- No two agents edit the same file. Agents report questions; they never change decisions.
- Text style for me: short, plain, numbered when I must act. Say what you verified and what you assumed. Say so plainly when something failed.
