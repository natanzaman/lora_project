# Fable review report: six per-person-broadcast decisions (2026-10-22)
Plan agent on Fable, 144k tokens, 26 tool calls; brief docs/briefs/per-person-decisions-fable-review.md. Summary (full text in the research chat):
1. Crew on the release: agree with changes. Name the crew build commit: festy main d2b972f predates the Task 3 phone-test branch (claude/festy-task3-phone-tests-8032f5, head 3987a4f per the lora-main Task 3 brief), which carries the T3R-2 fix ("You're here" on a 21-min-old fix). Not on festy origin when checked 2026-10-22 (Mac only?). T3R-1, T3R-3 stay deferred.
2. Festy version bump: agree with changes. Put CFBundleShortVersionString/CFBundleVersion in project.yml `info.properties` (Info.plist is XcodeGen output); festy phase.
3. Pre-release tag 0.6.0-d.1: disagree. The festival decode uses meshctl record (unchanged) and decrypt_foreign.py (unchanged since c48acd5); record the laptop's `git rev-parse HEAD` in the capture notes instead.
4. D3 after the festival: agree.
5. Upstream ask: agree with changes. Post only after the option 1/3 decision, and only if option 1.
6. Bench items after: agree with changes. Read the firmware source for the pre-encrypted send (pings) before the festival (no hardware); the decision note must carry pings as open.
Missing decisions: crew build commit; which lora commit the laptop runs (D2 chat 2 edits the Mac tree: push first or a separate worktree at a fixed hash); receipt want_ack at festival load (P4-18; recommend keep on).
Checklist gaps: M3 simple version cannot run as written (D1 records over USB, T1000-E BLE off while serial is connected, demo app has no friends); no decision thresholds for option 1 vs 3 (queue-fill time = 32 / stranger rate, D2 beacons kept through a 15-min absence); M2 does not discriminate between options; M4 measures option 1 only; pings not measurable.
