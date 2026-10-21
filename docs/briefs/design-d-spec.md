# Brief: design D, phase D1 (spec Draft 10, vectors, Python reference)

## Purpose
Each person broadcasts on their own channel, and any number of friends and crews receive them: the receiving phone decrypts the channel layer itself (`docs/per-person-broadcast.md`, design D; on-air proof `docs/hardware.md` step 9). Natan, 2026-10-21: build design D on stock firmware ("option 1") on this branch; do not merge into main or tag a release before the festival (end of the week of 2026-10-26); decide after the festival with field data (`docs/festival-measurement-checklist.md`). Option 3 (our own firmware) stays the alternative; Natan: "if we were to do option 2, we might as well do option 3".

## Where
- Repo `lora_project`, branch `claude/individual-node-messaging-nvksk6` (the design D branch). Never merge to main, never tag `0.x.y`. A pre-release tag (`0.6.0-d.1`) only if Natan asks for one.
- Do not edit `festy_app` (festy work is phase D3, its own chat).

## Read first
- `docs/per-person-broadcast.md` (all of it, especially 1, 2 "D in more detail", 3 Results, 3b Fable review).
- `spec/PROTOCOL.md` sections 1, 2, 5, 7, 8, 9, 11, 12, 13.1, 13.5. Grep the headers, then read by offset.
- `decisions.md` N22 and N75.

## Process (lora CLAUDE.md "Orchestrating a session", "Spec changes")
Orchestrator on Sonnet 5.5, high effort. The spec is written by the orchestrator. Then `meshkit-spec-adversary` (Opus) runs once on the changed sections, before any Python or Swift. Settle its findings: fix the spec, or turn them into decisions for Natan. Then regenerate vectors with `tools/vectors/generate.py`. Then `meshkit-python-reference` (from the spec alone). `tools/check.sh` must pass (the Swift side is unchanged in D1, so the existing vectors must still pass).

## What Draft 10 must settle (from the Fable review, section 3b)
1. **Personal key.** A person key replaces the crew key as the source of `channelPSK`, `envelopeKey` and `keyId` (section 2 derivation unchanged). Say how a crew key and a personal key are told apart, if they need to be. Invite and QR for a personal key (section 8).
2. **Client-side channel decryption (new section, normative, with vectors).**
   - AES-CTR under a 32-byte PSK. Nonce = packet id as u64 LE, then `from` as u32 LE, then 4 zero bytes; 4-byte counter.
   - Channel hash = xor of the name bytes, then xor of the PSK bytes.
   - Key selection is hash-first with trial decryption; `from` is only a cache. Validate the decoded `meshtastic.Data`: it must parse and `portnum` must not be 0.
   - Vectors: plaintext, PSK, id, from, ciphertext and hash, including a hash collision and a wrong-key case.
   - Firmware sources: `docs/per-person-broadcast.md` section 1.
3. **Node-binding rule (MUST).** A packet or envelope that opens with person P's keys is accepted as from P only if its `from` is a node registered to P. The registry comes from the host (Firebase), never from a mesh message. Define the result for an unregistered node.
4. **Audience model.** Which key seals which body type:
   - Personal key: positions, events "to all friends", roster.
   - Crew key: crew-only texts and events, carried on the sender's own channel.
   - Readers need both keys (the sender's personal key for the channel layer, the crew key for the envelope).
   - One send reaches one audience.
   - Joining a crew does not distribute personal keys unless the member opts in.
5. **Receipts and retries with N receivers (section 11).**
   - Who receipts (crew-scoped texts only? none for events to all friends?).
   - What "delivered" means ("delivered to someone").
   - Retries for broadcast events.
   - A bound on receipt airtime with 50 friends in range.
   - Note N75 (losses while disconnected) and that Firebase is the repair path.
6. **Send gate and layout (13.1, 13.5).** The crew match becomes a personal-channel match. Keep `crew-only` as the node layout, with the personal key as its input.
7. **Threat model (section 12).**
   - Forgery widens to everyone who holds my key, accepted for v1; signatures are planned for v2.
   - Leaked phone or key: exposure and rotation procedure.
   - Unfriending: rotate my personal key; what an offline friend sees meanwhile.
   - Metadata visible to friends.
8. **Compatibility.** Draft 9 and Draft 10 clients cannot read each other's traffic, because their nodes hold different channels. State it, and bump the version line.

## Out of scope for D1
Swift (D2: MeshKit `PersonKey`, a `ChannelDecryptor`, a keyring by hash, the node-binding check, meshctl `--key-file` for personal keys). festy (D3). Signatures. Firmware changes.

## Done when
- Draft 10 is committed with the sections above.
- The adversary findings are settled (spec fixes or numbered decisions for Natan).
- Vectors are regenerated, and the Python reference passes them, including the new channel-decryption vectors.
- `tools/check.sh` passes on the committed tree.
- A handoff report in lora's format; `docs/progress-per-person-broadcast.md` is appended; the branch is pushed.

## Report to
Session `session_01Pn59mVmsVmnfsfZz2zY2re` (Natan's research chat in the cloud). If you cannot reach it, print the report for Natan to paste.
