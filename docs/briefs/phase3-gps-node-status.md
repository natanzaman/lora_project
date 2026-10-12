# Brief: show the node's GPS state in the app, and a "Fix GPS" shortcut (P3-18)

Written 2026-10-11 after the first festival test of the P3-17 build (commit `62809b5`). Scope widened the same day by the user's answers (see "User answers" at the end): Map tab placement, a shorter position broadcast, and a one-field GPS write are all IN scope. Executor: a NEW chat, Sonnet orchestrator, using the project agents in `.claude/agents/`. Paste-ready kickoff: `docs/next-chat-prompt-gps-status.md`. Follow `CLAUDE.md` (gate, agents, commit rules). Sources of truth in order: this brief, `spec/PROTOCOL.md` (section 13), `CLAUDE.md`.

## Why (user's words, 2026-10-10/11)
At the festival the two T1000-E nodes "never seemed to find their own location unless I pressed their buttons". The user asked for the app to **show the node's current GPS mode so users know to turn it on, and maybe turn it on from the app** (it should also help with other LoRa devices that behave differently). The user decided: do NOT build it in the festival chat; write this brief for a new chat.

## What we know (all UNVERIFIED as a cause)
- Our node config already sets `position.gps_mode ENABLED`, `gps_update_interval 120`, `position_broadcast_secs 600`, smart broadcast on, `broadcast_smart_minimum_distance 25` (`spec/PROTOCOL.md` 13.3 row 6; `NodeConfigPlan.swift` ~line 464). `meshctl configure-node --check-only` on node B said "everything matches" on 2026-10-10 at 20:06, so the setup was right at that time.
- Meshtastic docs: on these trackers a **double press sends a position now** and a **triple press toggles the GPS on or off** ([Seeed T1000-E intro](https://wiki.seeedstudio.com/t1000_e_intro/), [position settings](https://meshtastic.org/docs/configuration/radio/position/)). Nothing found says broadcasts wait for a press.
- Three candidate causes, none tested: (1) by design the node sends a position only every 600 s or after moving 25 m, so a fix can exist while the other phone's map shows nothing for up to 10 min; (2) the GPS was switched off by a triple press and stays off; (3) cold start after the power cycles (5 to 15 min outdoors with sky view).
- The phone saved files hold no position data (`app-state.json` has no positions), so they cannot explain it. The app has no logs (P3-14).
- Festival delivery evidence (from Jewsy's saved files, `docs/handoff-2026-10-11.md`): texts, receipts and reads worked; some texts needed 2 to 3 attempts and one arrived 15 min late (P3-13 family).

## Existing code to build on (verify each name; the tree is the truth)
- `Sources/MeshKit/Session/Session.swift` ~line 833: `case .position(let c)?: updateConfigState { $0.position = c }`. The session already keeps the node's `Config.PositionConfig` (so `gpsMode`) from the handshake dump. Find the accessor the executor uses (`NodeConfigExecutor`, `readNode`/config state); expose a read-only view if none is public.
- `Sources/MeshKit/Location/NodePosition.swift`: `NodePosition(nodeNum:position:receivedAtMs:)` returns nil for 0/0 (the firmware sends 0/0 before its first fix); `satsInView`, `fixTimeMs`, `receivedAtMs`, `orderingTimeMs`.
- `Sources/MeshKit/AppSupport/StatusSummary.swift` (`CrewMemberRow`, own-node row), `Sources/MeshKit/NodeConfig/NodeConfigPlan.swift` (`positionGpsMode` setting id `position.gps_mode`), `NodeConfigExecutor.swift` (`NodeConfigStatus`, check and apply).
- App: `App/Views/Crew/NodeSection.swift` (`PairedNode` card), `App/Views/Crew/SetupSection.swift` (Check node, Apply, Restart and set up; PIN gating and confirmation dialog), `App/Views/MapTab.swift`, `App/Model/AppModel.swift`, `MeshRuntime+Events.swift`.
- Simulator: `SimulatedFirmware.swift` has `position = Config.PositionConfig()`; `SimulatedNode.swift` has `position: Fix?`.

## Scope

### Part 1: GPS state, read-only (no spec change)
- New pure type in MeshKit, e.g. `NodeGpsState`: `.off`, `.onNoFix`, `.onFix(sats: UInt32?, fixAgeMs: Int64?)`, `.notPresent` (gps_mode NOT_PRESENT, as some other devices report), `.unknown` (no config yet, or a mode we do not recognise). Derived from the node's `position.gps_mode` and its own newest `NodePosition` (nil while 0/0). Unit-test every branch, including an unrecognised raw value.
- Show it where the user already looks at their node: a line on the paired-node card in `NodeSection` ("GPS on, fix, 7 satellites" / "GPS on, no fix yet (needs open sky, can take several minutes)" / "GPS is off"), and the same state in the Status tab if there is a natural row. Plain words, no jargon. `.notPresent` and `.unknown` show a neutral line or nothing, never an alarm.
- Also state, once, in plain words that the node only shares its position every few minutes (600 s or 25 m), so a crew member can be missing from the map for a while even with a fix. Use `AirtimePolicy.positionBroadcastSecs` if it fits.
- The line must update live (the existing 2 s refresh or the session events), and must not need the node PIN.
- **Also on the Map tab** (user, 2026-10-11): a small, closable-free status near the user's own dot or in the existing location banner area, using the same `NodeGpsState` text. Reuse the banner/card components from P3-16 (do not restyle them). It must not repeat the Crew-tab wording at full length: one short line, tap opens the Crew tab.

### Part 2: "Fix GPS" shortcut (no protocol change)
- When the state is `.off`, show a button **Fix GPS**. It runs the EXISTING Check node then Apply flow (same confirmation dialog, same PIN gating, same restart wording; it writes only what differs, which should be `position.gps_mode`). Do not add a new write operation.
- If Apply is not possible (no saved PIN, node not connected, unconfirmed change pending), the button is greyed with one line saying why, as the Restart button already does.
- Part 2 ships first and needs no spec change. The one-field write is Part 3.

### Part 3: one-field "GPS on" write (SPEC CHANGE; do after Parts 1 and 2 are gated)
User wants "Fix GPS" without the full Apply. A one-field write of `position.gps_mode = ENABLED`.
- **First, find out if "no restart" is possible.** Read the Meshtastic firmware v2.7.26 AdminModule `handleSetConfig` for the position section: does a `set_config(position)` reboot the node, with or without the begin/commit edit transaction? If the firmware reboots anyway, the write still saves the user the nine-step Apply, but the UI must say the node restarts; report this to the user, do not promise "no restart".
- Spec first: `spec/PROTOCOL.md` section 13 gets a new, named, narrow operation (the "GPS repair": when the check finds `position.gps_mode` differs and nothing else is being applied). It must keep every guard of 13.4/13.5: connect guard, crew match, the transaction rules, readback, and the rule that the client writes only what it names. Then vectors in `tools/vectors/generate.py` (`node_config.json`, regenerate; old cases byte-identical), then `meshkit-spec-adversary` (once, scoped to the changed sections), then `meshkit-python-reference` (Python independent of Swift), then the Swift code, the app button wiring and tests.
- Exit review for this part: `meshkit-code-reviewer` (Opus, xhigh) in a NEW chat, because it touches `NodeConfig/` (data paths and the discard/commit rules).

### Part 4: shorter position broadcast for festivals (SPEC AND DECISION CHANGE; separate step after Part 3)
User said yes to a shorter broadcast. Value **120 s** for `position.position_broadcast_secs` (today 600). CONFIRMED by the user 2026-10-11; do not ask again.
- It changes the normative plan row (spec 13.3 row 6), `node_config.json` vectors (`plan` and `diff` cases), the Python reference and Swift plan/tests, `docs/hardware.md`, `tools/configure-node.sh` (it hard-codes 600), `AirtimePolicy`'s node-interval assumption, and decisions P3-1 (the airtime policy was written for 600 s).
- Every node already set up will report "differs" and need an Apply (a restart each). State that in the handoff and in the app's Check node text if needed.
- Do the airtime arithmetic for the crew sizes in `plan.md` (2 to 5 nodes, LONG_FAST) and put it in the decisions entry. Keep the 25 m smart distance.
- Firmware coercion trap (spec 13.3 order rule): channels MUST still be written before position config.

### Out of scope
P3-14 logs; anything in `festy_app`; the Text tab and its files; restyling the P3-16 cards (use the existing card components).

## Tests and checks
- Swift: unit tests for `NodeGpsState`; app-support tests for the text of each state; a simulated-node scenario for each state (e.g. a launch argument such as `-SimGps off|nofix|fix`, added to `LaunchOptions` and `SimulationDriver`), so the Simulator shows all three.
- For Parts 3 and 4 also: new vector cases with the old ones byte-identical (`git diff --stat spec/vectors`), `python tools/ref_python/check_vectors.py` and the Python unit tests green, the spec adversary checklist turned into tests where practical.
- Gate: `tools/check.sh` ALL CHECKS PASSED, 0 warnings. Stage new files first (`git add <paths>`, never `git add -A`).
- Simulator: screenshot each state; tap Fix GPS and see the confirmation dialog (never confirm anything that sends SOS; never print invites, PINs or keys).
- Phone (only when the user says the phone is plugged in; follow `docs/handoff-2026-10-11.md` for the install commands): with a real node, check the line shows the real state; triple-press the node to toggle its GPS and see the line change (UNVERIFIED until done); outdoors, watch "no fix yet" turn into a fix and note how long it took.

## User answers (2026-10-11, binding)
1. Show the status on the Map tab too: YES.
2. Shorter position broadcast for festivals (example 120 s) as a separate follow-up with a spec change: YES.
3. A one-field "GPS on" write, knowing it needs a spec change: YES.

4. Broadcast value 120 s: CONFIRMED.
5. Ship Parts 1 and 2 first, gate and commit them, THEN start the spec work (Parts 3 and 4): CONFIRMED (two gates). Nothing is left to confirm at the start; ask only about something new.

## Handoff
Order: Parts 1 and 2 (gate, Simulator, commit on the user's word), then Part 3 and Part 4 each with the spec-first order above (a gate and a commit each). When done and gated: update `decisions.md` (P3-18 result, P3-1 note for Part 4), `plan.md` Progress log, write the handoff report block per `CLAUDE.md`, commit only on the user's word, never push, then STOP. The exit review is a new chat.
