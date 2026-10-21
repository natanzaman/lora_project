```markdown
# Handoff: design D phase D1 (spec Draft 10, vectors, Python reference)

## Purpose
Design D: each person broadcasts on a personal channel; friends' phones decrypt the Meshtastic channel layer themselves (docs/per-person-broadcast.md). D1 writes spec Draft 10 with vectors and the Python reference; Swift is D2, festy D3. Natan 2026-10-21: option 1 (stock firmware) on branch claude/individual-node-messaging-nvksk6, never merge to main or tag before the festival (week of 2026-10-26). Steering rule: lora CLAUDE.md "Orchestrating a session" + "Spec changes"; the spec is normative. Parent brief: docs/briefs/design-d-spec.md. Progress log: docs/progress-per-person-broadcast.md (append-only).

## Git state (2026-10-21 06:41Z)
- /Users/natanzamanzadeh/lora_project, branch claude/individual-node-messaging-nvksk6, HEAD a8565eb
- git status --short:
   M docs/progress-per-person-broadcast.md
   M spec/PROTOCOL.md
  ?? docs/briefs/design-d1-agents.md
  ?? docs/handoff-2026-10-21-design-d1.md (this file)
- Nothing committed yet in D1.

## What changed (uncommitted)
- spec/PROTOCOL.md Draft 10: Status paragraph; 1 (Draft 10 note); 2 (Personal key); 7 (Draft 10 note); 8.1 friend invite (festymesh://friend?v&id&k&u&n, badUid); 10 (Draft 10 note, channel.json: hash/key_hash/cipher/data/select, person.json: encode/decode_ok/decode_errors); 11 "Draft 10: audiences and many receivers"; 12 "Draft 10: personal keys"; 13 Draft 10 paragraph + notes in 13.1/13.2/13.5; 14 four bullets; new 15 (channel hash, AES-CTR, valid Data, key selection: noKey/unboundNode/ok) and 16 (keys and friends, audience table, node registry + binding rule, opening an envelope with wrongAudience, compatibility). Section numbers 1-14 unchanged on purpose (code comments cite them).
- docs/briefs/design-d1-agents.md: agent briefs (section 1 adversary written; 2 vecgen and 3 pyref to be added).

## Judgment calls made in Draft 10 (each reversible by editing the spec section)
1. Personal key = same derivation and info strings as a crew key; role known only from how the key was received (2, 16.1).
2. Friend invite carries the uid `u` (1-64 bytes) so the registry can bind; order v,id,k,u,n; `badUid` last (8.1).
3. Texts are crew-only; personal key opens only roster (3) and event (4), crew key only 1, 2, 4; else `wrongAudience` (16.2, 16.4).
4. Unbound node: dropped before Open, no window touch; MAY show a diagnostic (16.3).
5. All-friends events: no receipts; 2 transmissions (2nd at 30 s x J), terminal state `sent` (11 Draft 10).
6. Receipt suppression SHOULD (first receipt only, never re-receipts or reads) + quiet delay 3-8 s random (11 Draft 10).
7. Roster stranger rule off in Draft 10 (would draw an announce from every friend) (11 Draft 10).
8. Keyring: at most one key per person; registry: a node under two persons is registered to none; so key selection is order independent (15.4, 16.1, 16.3).
9. Data validation: all 9 meshtastic.Data fields known with wire types; portnum full 64-bit, non-zero (15.3).

## Subagents
- meshkit-spec-adversary (Opus high), launched 06:40Z, scratch /Users/natanzamanzadeh/lora_project/.build-orch/adversary-d1/ (cases.md, checklist.md, proposed vectors). Result pending at the time of writing.

## Next steps (in order)
1. Settle adversary findings: fix spec/PROTOCOL.md, or list as numbered decisions for Natan.
2. Write sections 2 and 3 of docs/briefs/design-d1-agents.md; launch in parallel:
   - implementer (Sonnet high): tools/vectors/vecgen/channel.py + person.py (new), tools/vectors/generate.py (register files); from spec 2, 8, 8.1, 10, 15 only; deterministic (det() in vecgen/common.py); include a hash-collision pair, wrong key, unbound node, node under two owners, portnum 0, the LongFast hash-8 cross-check, a 239-byte cipher case, and a select case where both colliding keys give valid Data and binding decides. May NOT touch tools/ref_python.
   - meshkit-python-reference (Sonnet high): festy_mesh/channel.py + friend invite (new module), check_vectors.py (FILES + checkers), tests/; from spec alone.
3. Run tools/ref_python/.venv/bin/python tools/vectors/generate.py; check that the 5 existing files are byte-identical (git diff --stat spec/vectors); then tools/check.sh (full gate). Swift is untouched, so it must pass as is.
4. Exit review: meshkit-code-reviewer (Opus, xhigh: wire format) over the spec diff + new Python. Fixes via implementer.
5. Commit with explicit git add, push the branch (never main), append progress log, print the handoff report (lora format) and send it to session_01Pn59mVmsVmnfsfZz2zY2re (cloud; if send fails, print for Natan to paste).

## Commands
- tools/ref_python/.venv/bin/python tools/vectors/generate.py
- tools/ref_python/.venv/bin/python tools/ref_python/check_vectors.py
- cd tools/ref_python && .venv/bin/python -m unittest discover -s tests -t .
- tools/check.sh   (full gate; logs in .build-check/logs/)

## Not verified
- Everything in Draft 10 except what docs/hardware.md step 9 measured (forwarding, cipher, hash lookup on air). Receipt airtime numbers are estimates.

## Next chat
Report recipient: session_01Pn59mVmsVmnfsfZz2zY2re. Read this file and the tail of docs/progress-per-person-broadcast.md, then continue at the first unfinished "Next steps" item.
```
