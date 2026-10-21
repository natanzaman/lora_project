```markdown
# Handoff: design D phase D1 (spec Draft 10, vectors, Python reference)

## Purpose
Design D: each person broadcasts on a personal channel; friends' phones decrypt the Meshtastic channel layer themselves (docs/per-person-broadcast.md). D1 writes spec Draft 10 with vectors and the Python reference; Swift is D2, festy D3. Natan 2026-10-21: option 1 (stock firmware) on branch claude/individual-node-messaging-nvksk6, never merge to main or tag before the festival (week of 2026-10-26). Steering rule: lora CLAUDE.md "Orchestrating a session" + "Spec changes"; the spec is normative. Parent brief: docs/briefs/design-d-spec.md. Progress log: docs/progress-per-person-broadcast.md (append-only).

## Git state (2026-10-21, after chat 1)
- /Users/natanzamanzadeh/lora_project, branch claude/individual-node-messaging-nvksk6 (pushed), commits: 26bf98e (Draft 10 + vectors + Python reference, the gated tree), then a docs commit (this handoff, progress, N77); git status clean except untracked noise, if any.

## What changed (commit 26bf98e)
- spec/PROTOCOL.md Draft 10: Status; 1 (Draft 10 notes); 2 Personal key; 7 note; 8.1 friend invite (v,id,k,u,n; badUid); 9/12 CAPACITY 16384 + one shared window; 10 (channel.json, person.json formats); 11 "Draft 10: audiences and many receivers"; 12 "Draft 10: personal keys"; 13 Draft 10 notes (13, 13.1, 13.2, 13.5); 14 bullets; new 15 (hash, AES-CTR, valid Data, key selection) and 16 (keys and friends, audiences, registry + binding, opening an envelope, compatibility). Section numbers 1-14 kept.
- spec/vectors/channel.json (137 cases), person.json (127); five existing vector files byte-identical.
- tools/vectors/vecgen/channel.py, person.py, generate.py; tools/ref_python/festy_mesh/channel.py, friend.py, check_vectors.py, tests/test_channel.py, test_friend.py, test_check_vectors.py.
- decisions.md N76 (audience vector formats deferred to D2), N77 (flaky MeshClientCrewEpochTests).
- docs/design-d1-adversary/ (cases.md, checklist.md 46 properties, proposed_audience.json); docs/briefs/design-d1-agents.md (all agent briefs + the adversary settlement).

## Checks (copied)
- Gate on the staged tree that became 26bf98e: "ALL CHECKS PASSED": swift build 0 warnings; swift test x3; iOS + demo app builds; "PASS: 1488 cases checked in 7 file(s)"; "Ran 343 tests ... OK"; "check_secrets: 988 tracked files, 0 finding(s)".
- An earlier gate run on the same tree failed only swift test run 2 of 3 (N77 flake).

## Decisions made (all in spec text; reverse by editing the section)
1. Personal key = crew-key derivation; role from how it was received; no key bytes held twice (2, 16.1).
2. Friend invite carries uid `u`; scanned uid is only a claim (host replaces, scan needs empty slot or user confirmation); own uid refused (8.1, 16.1).
3. Texts crew-only; personal key opens only 3 and 4, crew key 1, 2, 4; else wrongAudience on Open and Seal (16.2, 16.4).
4. unboundNode dropped before Open; own node always own person while the personal-channel match holds; PKI packets attributed by registry, never opened (16.3).
5. All-friends events: no receipts, 2 counted attempts (2nd at 30 s x J), finished state `sent` (11).
6. Receipt suppression SHOULD, only for first receipts, only when the host says the sender holds the suppressor's key; quiet delay 3-8 s random (11).
7. Roster stranger rule off; registry decides ownership; announce only refreshes the display name (11).
8. Rotation fails unfinished old-key events as failed(rotated) (12).

## Decisions needed from Natan (recommendation first)
1. Replay CAPACITY 16384 with one shared window (adversary A4): keep (recommended; costs memory only) or keep 4096 and accept a shorter horizon above ~80 friends.
2. Receipt suppression precondition (A7): keep "only when the host says the sender holds the suppressor's key" (recommended, safe) or drop suppression entirely and accept (C-1) receipts per crew text.
3. Texts to all friends: keep crew-only (recommended, per the D1 brief) or allow texts under the personal key.
4. All-friends events: 2 transmissions (recommended) or 1 / 3.

## Subagents (chat 1)
- meshkit-spec-adversary, Opus high, 189k tokens: 25 findings (1 contract-breaking A1, 3 security A2-A4, 9 bug, 12 minor), all settled; 227 cases, 46 properties.
- implementer (vecgen), Sonnet high, 122k: two generators, deterministic, matched the adversary's hand hashes; noted 10 readings, folded into the spec where needed.
- meshkit-python-reference, Sonnet high, 111k: passes all vectors, every keyring order; 39 new tests.
- meshkit-verifier, Haiku, 35k: located the N77 flake.
- Note: the vecgen agent added a select case to stay at the checker's count floor (31) after dropping an empty-ciphertext case; harmless but review it.

## Next steps (chat 2)
1. Exit review: meshkit-code-reviewer, Opus, effort xhigh (wire format), fresh context, given the parent brief docs/briefs/design-d-spec.md and `git diff a8565eb..26bf98e` (skip spec/vectors/*.json except where a finding needs them). Focus: spec 15/16 vs the Python reference and the generator; security of binding and audience rules; consistency of the Draft 10 notes with Draft 9 text.
2. Triage; fixes to implementer (spec fixes by the orchestrator); fix re-check for contract-breaking or security fixes (code-reviewer, medium; high for security).
3. Rerun tools/check.sh on the final tree; commit; push the branch (never main, no tag).
4. Run python3 tools/agent_usage.py --logs ~/.claude/projects/-Users-natanzamanzadeh-lora-hw-private --since 2026-10-21 --total and log per-agent tokens in the progress log.
5. Append docs/progress-per-person-broadcast.md; update plan.md Progress log (one line: D1 done on the branch).
6. Final handoff report in lora's format (CLAUDE.md "Orchestrating a session"), ONE fenced block; send it to session_01Pn59mVmsVmnfsfZz2zY2re with SendMessage (cloud session: it cannot reply); if that fails, print it for Natan to paste.

## Commands
- tools/check.sh   (full gate, ~10 min; run in background; logs .build-check/logs/)
- tools/ref_python/.venv/bin/python tools/vectors/generate.py
- tools/ref_python/.venv/bin/python tools/ref_python/check_vectors.py
- cd tools/ref_python && .venv/bin/python -m unittest discover -s tests -t .

## Not verified
- Everything in Draft 10 except what docs/hardware.md step 9 measured on air (forwarding of undecryptable packets, the cipher, hash lookup). Receipt airtime is an estimate. No Swift implements Draft 10 yet (D2).

## Next chat
D1 is DONE (chat 2, 2026-10-21): exit review fixes committed 47fa07a, gate passed; findings docs/design-d1-exit-review-findings.md; progress log has the final state. No D1 chat follows. D2 (Swift) is proposed by the hub (session_01Pn59mVmsVmnfsfZz2zY2re); its exit criteria include decisions.md N76 (attribute/open_as/audience vectors, PKI and ciphertextTooShort cases, crew-key-only send gate, keyed replay window).
```
