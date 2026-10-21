# Brief: design D, phase D2 (MeshKit implements spec Draft 10)

## Purpose
Phase D1 specified design D in Draft 10: personal channels, the receiving phone decrypts friends' channel layer, node binding, and audiences. D2 makes MeshKit implement it, so that D3 (festy) and the post-festival decision can use real code. Direction (Natan, 2026-10-21; `docs/per-person-broadcast.md` section 3c): stay on the branch `claude/individual-node-messaging-nvksk6`. Do not merge into main and do not tag `0.x.y` before the festival (week of 2026-10-26). The festival measurements (`docs/festival-measurement-checklist.md`) do not depend on D2.

## Read first
- The D1 handoff report (pasted into the research chat; summary in `docs/progress-per-person-broadcast.md`).
- `spec/PROTOCOL.md` Draft 10: sections 2, 8.1, 9, 11, 12, 13.5, 15 and 16 (the Draft 10 parts).
- `decisions.md` N76 (D2 exit criteria) and N77.
- `docs/design-d1-exit-review-findings.md`
- `docs/design-d1-adversary/checklist.md`: turn its properties into tests where practical.

## Process (lora CLAUDE.md)
- Orchestrator on Sonnet 5.5, high effort. Two chats: chat 1 implements and gates; chat 2 runs the exit review and the fixes.
- D1's orchestrator averaged 191k context per call. Keep this one lean: delegate, write batch briefs to `docs/briefs/design-d2-<part>.md`, and hand off at the threshold.
- Implementer briefs over about 40 tool calls are split into parts.
- `meshkit-implementer` on Opus for anything in `Crew/` (crypto), Sonnet high elsewhere.
- Separate build folders for parallel implementers. Never two agents on one file.
- Exit review: `meshkit-code-reviewer` at xhigh (this touches `Crew/` and the wire format). Fix re-checks as the rules say.
- Adding enum cases: list every exhaustive `switch` (`docs/briefs/checklist-enum-cases.md`).

## Suggested parts (the orchestrator may re-cut them)
1. **D2a `Crew/` (Opus):**
   - Personal key and friend invite (sections 2 and 8.1).
   - Channel-layer decryption (section 15): AES-CTR, the channel hash, hash-first trial decrypt with a `from` cache, the `meshtastic.Data` check.
   - A keyring by role and key id.
   - The keyed replay window (section 9).
   - The `channel.json`, `person.json` and `replay_keyed.json` vectors pass in Swift.
2. **D2b `Session/`, `Delivery/`, `AppSupport/`:**
   - Node binding against a host-supplied registry (section 16), with the PKI never-attribute rule.
   - Audiences: which key seals which body.
   - The Draft 10 send gate (13.5), including a client that holds only a crew key.
   - Receipts only from crew-key holders (section 11).
   - `MeshClient` API for festy: register friends and nodes, then receive attributed events.
3. **D2c tools:**
   - `meshctl` personal-key support (`--key-file`, friend keys) and live decryption in `watch`.
   - `SimulatedNode` / `SimulatedWorld` with two personal channels.
   - `tools/bench/decrypt_foreign.py` either stays as is or moves onto the reference's `channel.py`; the orchestrator decides and records it.

## Done when
- N76's D2 exit criteria all pass: the PKI attribute cases, the `open_as` error order, the send-gate case for a client with only a crew key, and the keyed window in Swift.
- All Draft 10 vectors pass in Swift.
- `tools/check.sh` passes on the committed tree.
- The exit review is triaged and fixed.
- A handoff report in lora's format, the progress log appended, and the branch pushed.
- Not merged, no release tag.

## Report to
Print the handoff report for Natan to paste into the research chat (session `session_01Pn59mVmsVmnfsfZz2zY2re`). A session on his Mac cannot message it.
