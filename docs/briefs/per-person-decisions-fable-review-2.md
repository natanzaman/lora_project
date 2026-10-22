# Brief: Fable review 2, the nine revised per-person-broadcast decisions (2026-10-22)

Goal: an independent check of nine decisions Natan must make, each with the recommendation given. They revise an earlier list after a first Fable review (summary: /home/user/lora_project/docs/briefs/per-person-decisions-fable-review.report.md). Judge each recommendation on its own merits from the files; do not assume the first review was right. Per decision: agree / agree with changes / disagree, 1 to 4 lines of reason with file:line where it matters, and the change you would make. Then: decisions still missing, and any that are not really Natan's. Read-only: edit nothing, no git writes, no device commands. Report under about 60 lines; no keys, PINs or invites.

Read (grep first, sections only):
- /home/user/lora_project/docs/festival-measurement-checklist.md (short, whole)
- /home/user/lora_project/docs/per-person-broadcast.md sections 1, 3 Results, 3b, 3c, 4
- /home/user/lora_project/docs/upstream-forwarding-ask.md
- /home/user/lora_project/docs/progress-per-person-broadcast.md, last 15 lines (D2 chat 3: D2 done, e456ad1 pushed, gate passed)
- /home/user/lora_project/decisions.md: N75, N76, N78-N80, D2-R11, D2-R12, P4-18
- /home/user/lora_project/spec/PROTOCOL.md section 15 (native data / position stale rule) for decision 9
- Task 3 material on lora main only: `git -C /home/user/lora_project show origin/main:docs/briefs/task3-fable-review.md` and `...:docs/briefs/task3-decisions-fable-review-brief.md`
- /home/user/festy_app/project.yml (MeshKit pin, `info:` block), festy `git log origin/main`

Checked facts: festy main d2b972f pins MeshKit 0.5.0; lora main has no Sources/ or Package.swift change since 0.5.0; festy app version is 1.0 (1), never bumped, and Info.plist is XcodeGen output; the festy Task 3 branch (claude/festy-task3-phone-tests-8032f5) is NOT on festy's origin (`git ls-remote` 2026-10-22), so it may exist only on Natan's Mac; D2 is complete and pushed on claude/individual-node-messaging-nvksk6; the festival is at the end of the week of 2026-10-26; no merge to main before it; option 1 = stock firmware (design D), option 3 = own firmware, decided after the festival with field data.

The decisions (recommendation first):
1. Crew build: the Task 3 head with the T3R-2 fix ("You're here" on an old fix), merged to festy main after its festy gate, if the hub finishes it before departure; else festy main d2b972f. T3R-1 (TIMESTAMP position flag) and T3R-3 stay deferred.
2. festy app version 1.1 build 2, set in project.yml `info.properties`, in a festy chat; no MeshKit tag.
3. No pre-release tag; the festival laptop runs the pushed design D branch head, and its `git rev-parse HEAD` goes into the capture notes.
4. D3 (festy on design D) waits until after the festival.
5. Post the upstream ask only after the option 1/3 decision, and only if option 1.
6. Receipt load (3 nodes) and phone-pre-encrypted send air test after the festival; before it, a firmware source read (v2.7.26) of whether a ToRadio packet whose payload is already encrypted is passed through or re-encrypted/dropped. Done in the cloud research chat.
7. Keep receipt want_ack on at the festival (P4-18: untested under load; fallback receiptWantAck = false).
8. The research chat fixes the checklist (M3 rework: the recording node has BLE off while serial is connected, the demo app has no friends; notes that M2, M4 and pings do not separate option 1 from 3) and drafts numeric thresholds for option 1 vs 3 (e.g. queue-fill time = 32 / stranger rate; fraction of D2 beacons kept through a 15-min absence) for Natan to approve.
9. D2-R11: add one sentence to spec section 15 so it states the cap MeshKit implements (a stored position baseline is capped at its arrival time, plus the 60 s ahead guard), spec first per lora rules.
