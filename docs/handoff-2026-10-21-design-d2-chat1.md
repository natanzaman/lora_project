```markdown
# Handoff: lora D2 chat 1 (design D phase D2, implementation), 2026-10-21

## Purpose
D2 makes MeshKit implement spec Draft 10 (personal keys, client-side channel decryption, node binding, audiences) so D3 (festy) and the post-festival decision run on real code. Phase brief: docs/briefs/design-d2-swift.md. Rules: lora CLAUDE.md two-chat process (chat 1 implements + gates; chat 2 = exit review meshkit-code-reviewer Opus xhigh + fixes + handoff report). Stay on branch claude/individual-node-messaging-nvksk6; no merge to main, no tag before the festival (week of 2026-10-26). Chat 1 was cleared once at the X-1 threshold (222k) mid-implementation: the next chat is still chat 1 (implementation), not the review chat.

## Git state (2026-10-21T20:05Z)
- /Users/natanzamanzadeh/lora_project, branch claude/individual-node-messaging-nvksk6, HEAD cf83615 (nothing committed this chat).
- Uncommitted: M Sources/MeshKit/Crew/CrewInvite.swift, docs/progress-per-person-broadcast.md, spec/PROTOCOL.md, spec/vectors/node_config.json, tools/ref_python/check_vectors.py, tools/ref_python/festy_mesh/node_config.py, tools/vectors/generate.py, tools/vectors/vecgen/node_config.py. New (stage before the gate): Sources/MeshKit/Crew/{Attribution,ChannelLayer,EnvelopeOpening,FriendInvite,KeySelection,KeyedReplayWindow,Keyring,NodeRegistry}.swift; Tests/MeshKitTests/Crew/{Audience,ChannelLayer,FriendInvite,KeySelection,KeyedReplayWindow,Keyring}Tests.swift; docs/briefs/design-d2-a.md, design-d2-b.md; spec/vectors/audience.json; tools/ref_python/festy_mesh/audience.py; tools/ref_python/tests/test_audience.py; tools/vectors/vecgen/audience.py. Agents may have added files since: run `git status --short`.

## Checks run
- `tools/ref_python/.venv/bin/python tools/ref_python/check_vectors.py` (uncommitted tree, ~19:40Z): "PASS: 1676 cases checked in 9 file(s)"; audience.json 105 (gate 8, open_as 64, attribute 33); node_config send_gate 350.
- Python unit tests (Part P): "Ran 393 tests ... OK".
- Swift full suite (A1a, .build-impl-1): "Executed 2168 tests, with 2 tests skipped and 2 failures"; both failures NodeConfigVectorTests.testSendGate / testSendGateThroughTheSession "missing string crew_key" (null-key vectors) -> Part B1 fixes them.
- Full gate tools/check.sh: NOT run yet.

## What changed (this chat)
- spec/PROTOCOL.md section 10: `audience.json` formats (audience_gate, open_as, attribute) + "Draft 10 `send_gate` cases" (`crew_key: null`); Status line notes "Phase D2 ... no rule change". Spec adversary not rerun (formats are its own A22 proposal; recorded in the progress log).
- Vectors + generator (Part V), Python reference (Part P), Crew/ A1a (FriendInvite, Keyring), A1b (ChannelLayer, NodeRegistry, KeySelection). Details and judgment calls: docs/progress-per-person-broadcast.md, "phase D2 chat 1" block.
- In flight at clear time: Part A2 (Opus high, .build-impl-1: KeyedReplayWindow, EnvelopeOpening/openAs, Attribution, Audience, own-node rule in KeySelection) and Part B1 (Sonnet high, .build-impl-2: Draft 10 send gate, null-key vectors). Their reports arrive in this session as agent messages after the clear: log each in the progress log.

## Files the next step reads or edits
- docs/briefs/design-d2-b.md (D2b parts B1, B2, B3, E1, E2, E3, M1, M2, X with files, order, parallelism, done commands; Decisions section settled)
- docs/briefs/design-d2-a.md (Part A2 section: A2's planned API)
- docs/briefs/design-d2-swift.md (phase brief: D2c tools list, done criteria)
- docs/progress-per-person-broadcast.md (append-only log; last block = this chat)
- decisions.md N76 (exit criteria), N77 (flaky crew-epoch test, M2 hardens it)
- docs/briefs/checklist-enum-cases.md (new enum cases: B3 adds DeliveryState.sent, DeliveryUpdate.friendProfile, DeliveryError cases, SessionNote codes)

## Decisions made (orchestrator, reversible; list in the D2 handoff report)
1. D2b design options: (a) for all seven in design-d2-b.md: one engine per node whenever any key is held, single-crew MeshClient API (dissolves N22); keep init(cipher:)/requireCrew as legacy single-key mode; the host persists keys/friends/registry (MeshKit takes Keyring/NodeRegistry values + Codable KeyringArchive); one delivery file per client, snapshot v5 with v1-4 migration; additive host API; send before own personal key -> throw noPersonalKey; friends' positions via NodeDB with NodePosition.attributedTo. Reverse: edit design-d2-b.md Decisions before the affected part runs.
2. Out of D2 (deferred, add an N-id to decisions.md): 13.5 rotation exception and personal-key rotation (failed(rotated)); multi-crew MeshClient; unboundNode user warning (counted only).
3. A1b: own-node rule added to KeySelection in A2 (nil keeps select vectors); broken envelope -> no unbound warning.
4. A1a judgment calls (16.1 check order etc.): see progress log; for the exit review.
5. tools/bench/decrypt_foreign.py: decision still open for D2c (brief says orchestrator decides; recommend: leave as is, it has its own self-test and is a bench tool).

## Subagents (this chat)
- Part V implementer Sonnet high 126k; Part P python-reference Sonnet high 125k; A1a implementer Opus high 126k; A1b implementer Opus high 103k; D2b planner general-purpose Sonnet high 260k (wrote design-d2-b.md). A2 (Opus) and B1 (Sonnet) running at clear.

## Next chat (still chat 1)
1. Wait for A2 and B1 reports (agent messages); log them. Then follow design-d2-b.md "Order and parallelism": B2 (.build-impl-1) and B3 (.build-impl-2) in parallel; then E1; then E2, E3 sequential with M1 in parallel (.build-impl-2); then M2; then X. Then D2c (meshctl --key-file/friend keys + watch decryption; SimulatedNode/World with two personal channels; decrypt_foreign.py decision), brief docs/briefs/design-d2-c.md.
2. Launch each part as meshkit-implementer (Sonnet high; Opus only for Crew/) with: "Do Part X of docs/briefs/design-d2-b.md; read header, Decisions and Part X; report files, API, test result line, properties, open questions."
3. Add the deferred N-id(s) to decisions.md; update plan.md status + Progress.
4. `git add` own files, `tools/check.sh` (background), commit, push the branch. Then hand off to chat 2 (exit review) with a new handoff.
- Report recipient: Natan prints/pastes into research chat session_01Pn59mVmsVmnfsfZz2zY2re (not reachable from the Mac).
```
