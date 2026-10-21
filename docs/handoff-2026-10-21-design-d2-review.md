```markdown
# Handoff: lora D2 chat 2 (design D phase D2, exit review and fixes), 2026-10-21

## Purpose
D2 makes MeshKit implement spec Draft 10 (personal keys, client-side channel decryption, node binding, audiences) so D3 (festy) and the post-festival decision run on real code. Chat 1 implemented and gated all of D2a/D2b/D2c; chat 2 runs the exit review and the fixes (lora CLAUDE.md two-chat process). Phase brief: docs/briefs/design-d2-swift.md ("Done when"). Stay on branch claude/individual-node-messaging-nvksk6: no merge to main, no tag before the festival (week of 2026-10-26).

## Git state
- /Users/natanzamanzadeh/lora_project, branch claude/individual-node-messaging-nvksk6, D2 commit f836d45 on top of f1cb021 (another chat's docs commit, Fable review of festy Task 3; not D2). Pushed to origin with f27ad5f (docs: progress log + this handoff); the push also carried f1cb021, which was local only. `git status --short` at commit time: clean.

## Checks (on the committed tree)
- tools/check.sh: ALL CHECKS PASSED on the staged tree committed as f836d45 (swift build 0 warnings; swift test x3: "Executed 2371 tests, with 2 tests skipped and 0 failures", runs 2 and 3 "Executed 2370 tests" (one test fewer counted, unexplained); iOS + demo app builds 0 warnings; xcodegen reproducible; "PASS: 1676 cases checked in 9 file(s)"; Python "Ran 393 tests"; field report "Ran 34 tests"; secret scan PASS)
- First gate run on the same tree failed only the secret scan: 3 false positives (43-char identifiers read as 32-byte base64) in docs/briefs/design-d2-b.md:68,126 and tools/ref_python/tests/test_audience.py:98; fixed with `check-secrets: allow` markers, then the gate was rerun.

## What changed (spec sections by number)
- spec/PROTOCOL.md section 10 only: `audience.json` formats (audience_gate, open_as, attribute) and Draft 10 `send_gate` cases (`crew_key: null`); no rule change (N76). Vectors: spec/vectors/audience.json (new), node_config.json (+68). Python reference: festy_mesh/audience.py, node_config.py, check_vectors.py.
- D2a Crew/ (Opus): FriendInvite, Keyring, ChannelLayer, NodeRegistry, KeySelection, KeyedReplayWindow, EnvelopeOpening (Audience, openAs), Attribution (sections 2, 8.1, 9, 15, 16.1-16.4).
- D2b: B1 send gate (13.5, SendGateIdentity, PacketSender.requireGate); B2 Session receive attribution (15.4, 16.3, 12); B3 delivery types, snapshot v5 + migration (9, 11, 16.2); E1-E3 DeliveryEngine keys/inbound/keyed window, receipts per crew key + suppression, outbound audiences + `.sent` + roster (7, 9, 11, 16.2-16.4); M1/M2 MeshClient key plumbing, KeyringArchive, sends, RosterAnnouncePolicy.draft10, load purge of crews no longer held.
- D2c: meshctl watch --key-file/--friend-file/--registry-file (CLIKeyFiles.swift); SimulatedNode/World personal channels.
- Docs: docs/festy-integration.md Draft 10 section (festy follow-ups), docs/testing-map.md, coverage table appended to docs/briefs/design-d2-b.md ("Part X report"), decisions.md N78-N80 + N77 root cause, plan.md status + Progress.

## Files the review reads
- Briefs: docs/briefs/design-d2-swift.md, design-d2-a.md, design-d2-b.md (Decisions 1-7, parts, coverage table), design-d2-c.md
- Every part's API, test result lines and judgment calls: docs/progress-per-person-broadcast.md, block "2026-10-21 phase D2 chat 1" (from line 50 to the end). The review brief should copy the "Judgment calls for review" lists from there.
- Diff: `git diff --stat cf83615 f836d45 -- . ':!spec/vectors' ':!Sources/MeshProto'` (cf83615 = D1 end; f1cb021 is unrelated docs).
- Property checklist: docs/design-d1-adversary/checklist.md; D1 findings: docs/design-d1-exit-review-findings.md.

## Decisions made in chat 1 (orchestrator, reversible; list in the D2 handoff report)
1. design-d2-b.md Decisions 1-7: option (a) for all (one engine per node, legacy init(cipher:) kept until a cleanup before any merge, host persists keys, one delivery file per client + snapshot v5, additive host API, noPersonalKey throws at once, NodePosition.attributedTo). Reverse: per decision text in the brief.
2. Out of D2, deferred: N78 (rotation), N79 (multi-crew MeshClient; IncomingText/Event lack crew key id), N80 (unbound warning event).
3. tools/bench/decrypt_foreign.py stays as is (design-d2-c.md).
4. No engine + no own key: MeshClient throws noPersonalKey (not noCrewKey); with an engine, engine errors pass through.
5. E1 tries only P's key + crew keys (spec 16.4/P18), not "other friends' keys" (the brief's wording was wrong).
6. Receipt-test flakes fixed test-only (local advance helper); structural fix in Draft10Harness.advance optional.

## Candidate review focus (from implementers' judgment calls)
- B2: ROUTING_APP skips attribution; native-port filter drops decoded own-node TEXT_MESSAGE_APP under a context; recent cache 64/15 min/256 nodes.
- E2: persisted readPairs carry no crew key; unsuppressible set memory-only (re-receipt could be suppressed after restart).
- E3: friends event refund on load; retryLimits cap lowers friends attempts; check order.
- M1: own-key rotation refused in the client, not Keyring; replaced-key log kept by the client (Keyring hides bytes); setCrew cannot signal a refused key.
- C1: --crew-file + --key-file applies Draft 10 binding to crew traffic (undocumented).
- C2: legacy (no personal channel) nodes hear nothing on the simulated air.
- A1a/A2 judgment calls (16.1 check order etc.) listed in the progress log.

## Subagents (chat 1, all meshkit-implementer unless noted; tokens from results)
V Sonnet 126k; P python-reference Sonnet 125k; A1a Opus 126k; A1b Opus 103k; D2b planner general-purpose Sonnet 260k; A2 Opus; B1 Sonnet; B2 Sonnet 144k; B3 Sonnet 173k; E1 Sonnet 227k; E2 Sonnet 177k; M1 Sonnet 210k; E3 Sonnet 188k; M2 Sonnet 185k; X Sonnet 178k; C1 Sonnet 127k; C2 Sonnet 118k. No sessions started.

## Chat 2 procedure (lora CLAUDE.md "Exit review")
1. Read this handoff and the progress log's D2 block.
2. Write docs/briefs/design-d2-review.md (scope: the diff above minus vectors/MeshProto; the judgment calls; Crew/ and wire format touched).
3. meshkit-code-reviewer, effort xhigh (Opus). Triage every finding (confirm / reject with reason / needs Natan).
4. Confirmed fixes to one meshkit-implementer (Sonnet; Opus for Crew/), regression test first; fix re-check by meshkit-code-reviewer (medium; high for Crew/ security).
5. tools/check.sh, commit, push; append to the progress log; plan.md status + Progress; the lora handoff report (CLAUDE.md format) printed for Natan.
6. Cost line: `python3 tools/agent_usage.py --logs ~/.claude/projects/-Users-natanzamanzadeh-lora-project --since 2026-10-21 --total` (path to check; CLAUDE.md names the Documents-claude log folder).

## Not verified
Everything on real nodes and phones (Draft 10 on air beyond docs/hardware.md step 9); SimulatedNode against real firmware; demo app does not use personal channels; meshctl key options against a real node.

## Next chat
Scope: D2 chat 2 exit review and fixes as above. Read first: this file, docs/progress-per-person-broadcast.md (D2 block). Report recipient: Natan pastes the handoff report into research chat session_01Pn59mVmsVmnfsfZz2zY2re (not reachable from the Mac).
```
