# Kickoff: P3-17 follow-up (exit review, interop (a), read toggle, failure cards)

Phase 3 demo app, `~/lora_project`. The chat UI batch P3-17 was built in `62809b5` (2026-10-09) and has never had an exit review. The user decided three follow-ups on 2026-10-12 (decisions.md P3-17): interop option (a), a read-receipt toggle, and the old failure blocks as cards. Everything here is software and iOS Simulator only; hardware acceptance comes in a later chat. Follow `CLAUDE.md` for agents, models, gate and commit rules.

Preconditions: HEAD at or after the P3-18 Map wording commit (2026-10-12); tree clean apart from files another chat names.

## Step 0: read, then wait for my go
- `CLAUDE.md`; `decisions.md` P3-17 (and P3-15, P3-16 for card style); `plan.md` Progress entry 2026-10-09 (P3-17); `docs/briefs/phase3-chat-ui.md`.
- `spec/PROTOCOL.md` sections 3.2, 5 and 11 only.
- Report in a short list: the plan below, adjusted to what you found, and which P3-15 items (1), (3) to (7) are still open in the code (do not build them without my go).

## Step 1: exit review of 62809b5
- `meshkit-code-reviewer`, Opus, effort **xhigh** (the commit touched `Sources/MeshKit/Crew/` and the wire format).
- Write the brief to `docs/briefs/phase3-chat-ui-exit-review.md` first: scope `git diff 62809b5^ 62809b5`, leaving out `spec/vectors/`, `Sources/MeshProto/`, `docs/`, `plan.md` and `decisions.md`. Focus: `CrewCipher` / `EnvelopeBody` size caps (reply 144 bytes, envelope at most 212, at most 10 receipt plus read entries), `DeliveryEngine` read and receipt flush (the Upgrade path), `DeliveryStore` persistence of read state, `ConversationTimeline` reply and quote resolution, and the meshctl changes.
- Triage every finding with me (confirm, reject with reason, or needs decision), as in the P3-18 review (`decisions.md` P3-18).

## Step 2: interop option (a), spec first
- Spec 11 (and 5 if it states the Draft 7 / Draft 8 incompatibility): a read that meets a pending delivery receipt for the same text is sent in BOTH `receipts` and `reads` of the same envelope. The 10-entry cap counts both lists. No wire or vector change is expected; if vectors do change, run `meshkit-python-reference` (Sonnet, medium) from the spec alone.
- Spec adversary: skip unless the wording change turns out larger than one rule. Say which in the handoff.

## Step 3: implementation (meshkit-implementer, Sonnet, high: the delivery flush is state logic)
One implementer for MeshKit, then one for the App (different files, run in order). Write each brief to `docs/briefs/` first. Each test is written first and run red.
- MeshKit: the confirmed review findings; the (a) flush in `DeliveryEngine`; the toggle as a persisted setting (`AppState`) that, when off, sends no read entries and sends re-receipts as plain receipts. Locally received texts still show as read on this phone.
- App: the toggle UI (Crew or Status tab, one line of privacy text: "Crew members can see when you read a text."); the old pairing-failure and Crew-section failure blocks as P3-16-style expandable cards (`decisions.md` P3-16 has the style rules); `-Sim*` launch arguments if the Simulator check needs them.

## Step 4: Simulator checks (you, iOS Simulator tool)
Reply, Message info, ticks through Sent / Delivered / Read with the toggle on and off, the failure cards. Screenshot each.

## Step 5: gate, then ask me before committing
`tools/check.sh`. If a fix was contract-breaking or security, send a fix re-check to `meshkit-code-reviewer` (effort medium, `high` for security in `Crew/`) before committing. Log the cost with `agent_usage.py` in the Progress entry.

## Step 6: handoff, then STOP
Handoff report per `CLAUDE.md`. Next chats after this one, in order:
1. P3-14 phone logs (privacy line confirmed in `decisions.md` P3-14). Plan and brief first, then build.
2. Hardware acceptance session: P3-17 H1 to H8 and P3-18 Step 8 (`docs/next-chat-prompt-gps-status.md`, and the UNVERIFIED lists in `docs/handoff-2026-10-12.md` and the P3-18 exit-review handoff). Each old node needs one Apply for 120 s; charge node A first.
