# Handoff: lora hub chat 11, 2026-10-17 (location policy settled with Natan; 0.4.1 waits on his "ready")

## Purpose
- MeshKit gives festy_app off-grid crew texting and locations over Meshtastic LoRa. 0.4.0 is tagged. Next, in Natan's order: (1) MeshKit 0.4.1 = 2E location policy + radio clock + FR-1/FR-6/FR-7 + flake fix, then a Fable review, then the tag; (2) festy adopts 0.4.1; (3) phone tests. Each task starts only when the one before is fully complete.
- This hub (local_257350c5, cleared between chats, never replaced) is the one report recipient. Steering: real bugs only; fix where the bug lives; rebase on main before push/merge; the hub merges, gates, pushes, tags.
- Full picture: `docs/briefs/release-0.4.1-plan.md` (all three tasks, Fable review step, version rule), `docs/briefs/location-policy-draft.md` (17 rules, festy vs MeshKit vs recommended, with why).
- This conversation's clear name: "lora hub chat 11, 2026-10-17".

## Natan's decisions (word for word, chat 11)
- Rule 15: "we want to keep people's old locations even if they're old ... just after 15 minutes, then make it like maybe a little bit obvious ... say like last seen at blah, blah, blah ... definitely want to keep showing people's locations even if they're aged".
- Rule 17 (radio clock) + rule 10: "I'm okay with doing both." Then, on keeping rule 10 for now and deleting it if phone tests show stamps are always GPS time: "all of that sounds pretty good".
- Fable review and triage: "add a Fable review after task one ... anything that's labeled as should fix probably should just be automatically fixed as long as it's not a real like policy question or something like that, that really I should go over. Otherwise, just do them. And then the not so should fixes or the nits, like give them back to me. We'll review them before we, we should fix them or not. And then ... if we're good, we'll go on to ... making the tag and then moving it to Festi. But only task one, once task one is ... fully complete. And then we'll go to the next task from there."
- Accepted the other recommendations in the draft ("all of these sound pretty good").
- Still standing from chat 10: festy goes 0.3.0 → 0.4.1 directly; 0.4.1 vs 0.5.0 rule in the plan.

## Commits (all on main, all pushed)
- `521dc11` location policy draft rewritten as festy vs MeshKit comparison (diagram, rules 1–16, to add, to remove/improve).
- `dc0a0aa` rule 15: old positions stay, "last seen <time>" after 15 min.
- `6a50778` rule 17: set the radio's clock on connect, keep rule 10.
- `ddcaed9` rule 10 kept for 0.4.1; 0.4.1 plan gains the radio-clock item and three phone-test items.
- Plus this handoff's commit (plan: Fable review step and triage rule). Tree clean after it.

## Checks
- `python3 tools/check_secrets.py`: "check_secrets: 950 tracked files, 0 finding(s)" (on 521dc11). Docs-only since the 0.4.0 gate; no full gate run this chat.

## What the code reading found (sources: festy main 214e9e9, MeshKit main 03adffc)
- festy ships phone-GPS-only (`mesh.nodeIsPrimaryLocation` off by default). MeshKit's selector uses the radio whenever connected, with no age/crew/accuracy check.
- MeshKit bug: a connected radio with no GPS lock keeps "my location" on the radio forever, phone GPS off. Fixed by 2E rule 4.
- MeshKit clears `latest()` on every switch (map blank). Fixed by 2E rule 12.
- festy's 30 s connect grace (rule 9) almost never applies; removed.
- festy publishes radio fixes with accuracy -1 (`CrewModel.publishNodeFix`); festy fix in Task 2.
- MeshKit never sets the radio's clock; `set_time_only` is in `Sources/MeshProto`, unused (rule 17).
- Radio config by MeshKit: GPS fix and broadcast every 120 s, smart broadcast 25 m, crew channel precision 32.

## Decisions needed from Natan
1. Say the location policy draft is ready (Status `ready`). Blocks Task 1.
2. Hub layout. Recommendation: **one hub (this one) + one session per task**, each session using subagents for its work. Why: one report recipient and one place that merges, gates, pushes and tags; ~USD 0.9 per extra hub start avoided; the hub stays small by clearing between tasks; matches the global rule "a project hub stays one session across the plan". Hub-per-task would need hub-to-hub handoffs and split who owns main.
3. Archive the rules fork (local_4c0ee412) from the sidebar (still open from chat 10).

## Next hub chat (in order)
1. Read this file and `docs/briefs/release-0.4.1-plan.md`.
2. On Natan's "ready": read `docs/briefs/location-policy-draft.md` and its `git log`; write `docs/briefs/fable40-p2e.md` from the plan's Task 1 (location rules 1–17, radio clock, FR-1, FR-6, FR-7, flake, docs; version rule); send Natan a short outline for a yes; propose the session "(fable-40) P2E: unified location policy (0.4.1)", worktree `lora-fable40-p2e-location-policy`, Opus medium orchestrator, Opus high implementer and exit review, report to local_257350c5.
3. On its report: rebase its branch on main in its worktree, `tools/check.sh`; in ~/lora_project `git merge --no-ff <branch>`, `tools/check.sh` (check `ps aux | grep "[c]heck.sh"` first), push (`git fetch`; `git rebase --rebase-merges origin/main`; `git push origin main`). No tag.
4. Fable review per the plan's "Fable review" section: brief, Fable high read-only subagent, triage (blocker/should-fix fixed unless a policy question; minor/nits to Natan), fixes merged and gated, report to Natan.
5. On Natan's go: `git tag -a 0.4.1 -m "MeshKit 0.4.1: ..."`, `git push origin 0.4.1`. Then Task 2 (festy, kickoff `docs/briefs/festy-adopt-0.4.1-kickoff.md`, add: rule 15 "last seen" for crew markers, publish ± instead of -1), then Task 3 (phone tests).

## Not verified
- On hardware: does the radio send its own position on every 120 s fix; are position stamps always GPS time (decides rule 10); does firmware accept the phone's time while it has GPS time (rule 17). Plus the chat 10 list: festy invite/PIN after the store swap, receipt want_ack under load, coarse accuracy vs firmware, real BLE restore, FR-1 background stall.
- `tools/archive_docs.py` has no tests here.
