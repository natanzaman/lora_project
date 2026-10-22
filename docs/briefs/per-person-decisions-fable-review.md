# Brief: Fable review of the six open per-person-broadcast decisions (2026-10-22)

Goal: an independent second opinion on six decisions Natan must make, and on the recommendation given for each. For each one, say whether you agree, agree with changes, or disagree, with a reason grounded in the files. Also name any decision that is missing from the list, or one that is not really Natan's to make. Read-only: edit nothing, commit nothing, run no device commands.

Context (read these, grep first, sections only):
- /home/user/lora_project/docs/per-person-broadcast.md: sections 1, 3 Results, 3b, 3c, 4.
- /home/user/lora_project/docs/festival-measurement-checklist.md (whole file, short).
- /home/user/lora_project/docs/upstream-forwarding-ask.md (whole file).
- /home/user/lora_project/docs/progress-per-person-broadcast.md: the last 25 lines (D2 state).
- /home/user/lora_project/docs/handoff-2026-10-21-design-d2-review.md (D2 exit review chat, still running on Natan's Mac).
- /home/user/lora_project/decisions.md: N75, N76, N78-N80.
- /home/user/festy_app/project.yml (MeshKit pin) and /home/user/festy_app/Info.plist (app version).

Facts already checked: festy main d2b972f pins MeshKit `exactVersion: 0.5.0`; lora main has no Sources/ or Package.swift change since tag 0.5.0 (docs only); festy's Info.plist is CFBundleShortVersionString 1.0, CFBundleVersion 1 and has never been bumped; design D (stock firmware, "option 1") is on branch claude/individual-node-messaging-nvksk6, no merge to main and no release tag before the festival (end of the week of 2026-10-26); option 3 (own firmware) is the fallback after the festival; option 2 was dropped.

The decisions and the recommendation given:
1. Crew at the festival stays on the current release (festy main + MeshKit 0.5.0, one crew channel per node); design D only on spare nodes and the laptop with throwaway keys.
2. Bump the festy app version (e.g. 1.1 build 2) on festy main before installing on the crew phones, so the field build is identifiable; no MeshKit tag (0.5.1 would be identical code).
3. Tag the design D branch as pre-release 0.6.0-d.1 once the D2 exit-review fixes land, and decode the festival captures with that tag.
4. D3 (festy integration of design D) waits until after the festival (not on spare phones before it).
5. Natan reviews and posts the upstream ask (option a in upstream-forwarding-ask.md) from his own account; meanwhile pin v2.7.26 and re-run bench step 3 before any firmware bump.
6. The two remaining Fable pre-spec bench items not in the checklist (receipt load with 3 nodes; phone-pre-encrypted send for pings) run after the festival.

Report (under about 60 lines): per decision, verdict + 1 to 4 lines of reason (file:line where it matters) + any change you would make; then missing decisions; then anything in the checklist that would make the festival data fail to answer "option 1 or option 3". No keys, PINs or invites in the report.
