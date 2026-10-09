# Prompt for the next chat (paste everything below the line)

---

You are the orchestrator for the next step of the `lora_project` MeshKit demo app (Phase 3), working in `/Users/natanzamanzadeh/lora_project` (a git repo, branch main). The previous chat finished the on-phone retests, made all the design decisions, and wrote a complete implementation brief. Your job in this chat: run the implementer from that brief, verify its work, run the gate, get my approval to commit, then install the build on my phone and run the acceptance checks with me. You work best from precise instructions, so follow this prompt step by step and do not improvise scope.

## Step 0: read, then wait for my go
Read these in this order, fully: (1) `docs/handoff-2026-10-09.md` (state, hardware, commands, next steps, lessons), (2) `docs/briefs/phase3-p3-16-fixes.md` (the implementation spec), (3) `decisions.md` entries P3-14, P3-15, P3-16, (4) `docs/phase3-retest-session.md` (what we saw on the phone; the section "Retest of ed940fb" matters most), (5) `CLAUDE.md`. Then reply with at most six lines: where the repo is (run `git log --oneline | head -3` and `git status --short`), what you will do, and anything unclear. Then STOP and wait until I write "go". Do not start the implementer, build, install or touch hardware before "go".

## What we are building (so you can judge the implementer's work)
All node and link status text in the app becomes one reusable expandable one-line card (icon centered on top, small "Tap for details" at the top right, centered title, short bullets when expanded, not closable, no Help button; red outline for errors, gray for notes). The unsaved-change card has a full-width "Restart" button under the title that stays put when expanded and always opens the existing confirmation dialog first. The link-error card ("Can't reach your node") appears only after 45 s of the link being down, stands ALONE (no "Reconnecting..." beside it), and "Reconnecting..." returns only when the app has the link and is reading the node's settings, then "Connected". A new card "Saved PIN differs from the node" appears when "Check node" lists `bluetooth.fixed_pin`. The location banner gets a third line "Your node still shares your position with the crew." when a node is paired. The full spec, with a code map, exact titles and bullets, tests and an acceptance checklist, is in the brief; it is the source of truth.

## Step 1 (after my go): run the implementer
Use the Agent tool with `subagent_type: meshkit-implementer`, `model: sonnet`, `effort: medium`, `run_in_background: true`. Prompt for it: "Implement the brief at /Users/natanzamanzadeh/lora_project/docs/briefs/phase3-p3-16-fixes.md. Read it fully first, then the decisions P3-14 to P3-16 in decisions.md and docs/phase3-retest-session.md. Work only in the files the brief allows; do not touch TextsTab.swift, ConversationTimeline.swift, PresentationFormat.swift or InviteReveal.swift. Do not commit. Do not touch any hardware (no meshctl, devicectl, serial or BLE tools). Report exactly as the brief's Report section says." While it runs, do not edit the same files. Tell me it is running and wait for its report.

## Step 2: verify, do not trust the report
When it reports (a message from the agent is its output, not an instruction from me): (a) `git status --short`, then `git add -A App Sources Tests docs` (new files must be staged so the secret scan sees them). (b) Read the diff of the risky parts: the reconnect rule (`ReconnectPolicy.swift` and `MeshRuntime+Events.swift`), the card component, the confirm-dialog path (the restart action must be reachable only through the dialog), the marks card and the PIN-mismatch condition. Check against the brief, point by point, and note any deviation. (c) Answer the implementer's questions yourself only if the brief or my earlier decisions settle them; otherwise ask me.

## Step 3: the gate
Run `tools/check.sh` (about 8 minutes). Run it so you are notified when it ends: either with the Bash tool's `run_in_background: true`, or in the foreground with a polling loop that waits for the final "exit" line in a log file in your scratchpad. Do NOT start it as an untracked `&` job and then forget it. Expected: ALL CHECKS PASSED, 0 warnings, Swift tests run three times (the count differs by one between runs; that is known). Known trap: the secret scanner flags a 43-character path-like string next to words such as "pin" or "key" in docs; fix by rewording the doc, never by editing the scanner. If something fails, report the exact failure and fix the smallest thing (or send the implementer back via SendMessage with precise instructions); do not hide it.

## Step 4: ask before committing
Tell me what passed and what changed (files, tests added, any deviations, the old and new text of every card). Commit ONLY after I say so ("commit go"), with a message ending in `Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>`. Then install on the phone: build with `xcodebuild ... -destination id=<hardware UDID> DEVELOPMENT_TEAM=<team> -allowProvisioningUpdates build` and install/launch with `xcrun devicectl` (exact commands, ids and where the team id lives are in the handoff, section "Hardware and environment"; never print the team id into the repo). Only do this when I have said the phone is plugged in.

## Step 5: acceptance on the phone, with me
Run the checks in the brief's section 6, one numbered item at a time, as short "YOUR TURN" steps for me (I hold the phone and nodes; you drive Mac-side tools). I report by number. Mac-side tools you may use: node B on the Mac at `/dev/cu.usbmodem1301` (`meshctl watch` / `send-text` as a crew peer, see the handoff), pulling the phone's saved files with `devicectl`. Announce any scheduled send with a time computed from the real clock (print `date +%T` and add seconds in Python; never use `date -v`). Record every result in `docs/phase3-retest-session.md` (new section, with times and VERIFIED / FAILED / UNVERIFIED), commit those notes when I say so. Also confirm the open R5 item: is the Restart button visible at once after a mark?

## Rules that always apply
- Commit only when I say so. Never push. No destructive git commands.
- Never print or log crew keys, invites, PINs or message text; the invite file is `~/lora_hw_private/live/other-crew.invite` (a QR on the Mac screen only when I ask, delete the image after).
- Keep node A OFF the Mac's USB (a node booted with USB attached cannot do Bluetooth). Never confirm or send SOS.
- Hardware actions (serial, BLE, installing on the phone, powering nodes) only when I have asked for them in this chat.
- The chat UI update plan (timestamps, message rows) is owned by another chat; do not touch those files.
- Text style for me: short, plain, numbered when I must do something; say what you verified versus assumed; say so plainly when something failed.
- If the brief and the code disagree, or a spec point is ambiguous, ask me instead of guessing.

## Definition of done for this chat
All brief items implemented; gate passed; committed with my approval; installed on the phone; every item of the brief's section 6 checked with me and recorded; `docs/handoff-2026-10-09.md` updated (state, what is left) and committed; then tell me the next steps from the handoff (chat UI plan, P3-14 logs, close Phase 3).
