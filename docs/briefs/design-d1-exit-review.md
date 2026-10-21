# Brief: design D phase D1 exit review (meshkit-code-reviewer, Opus, effort xhigh)

## Goal
Bug and security review of phase D1 (spec Draft 10: personal keys, Meshtastic channel decryption, node binding, audiences) as committed in 26bf98e on branch claude/individual-node-messaging-nvksk6. The spec is normative: report where the Python reference or the vector generator disagrees with the spec, where the spec is ambiguous or self-contradictory, and where a rule is unsafe.

## Read (once each, then report)
- Parent brief: docs/briefs/design-d-spec.md (scope and done criteria of D1).
- The diff: `git diff a8565eb..26bf98e -- spec/PROTOCOL.md tools/ decisions.md`. Skip spec/vectors/*.json except where a finding needs a specific case (grep it by name).
- spec/PROTOCOL.md: new sections 15 and 16 in full; the Draft 10 parts of 1, 2, 7, 8.1, 9, 10, 11, 12, 13, 14 (they are in the diff). Read surrounding Draft 9 text only where a Draft 10 note claims to change or keep it.
- tools/ref_python/festy_mesh/channel.py, friend.py, check_vectors.py; tools/vectors/vecgen/channel.py, person.py, generate.py; the three new test files.
- Settled adversary findings (do not re-raise unless the settlement is wrong): docs/design-d1-adversary/cases.md, docs/briefs/design-d1-agents.md "settlement".

## Focus
1. Sections 15/16 against the Python reference and the generator: hash, AES-CTR nonce/counter layout, valid Data, key selection order, registry and binding, opening an envelope, wrongAudience on Open and Seal, unboundNode, PKI attribution.
2. Security of binding and audience rules: can a stranger, a former friend, or a friend holding one key get a message attributed to the wrong person, open what they should not, or replay across keys or audiences? Key reuse across roles (A1 settlement), uid claim handling in 8.1, rotation (12).
3. Consistency of the Draft 10 notes with the Draft 9 text they amend (section numbers 1-14 kept).
4. Vector coverage: do the vectors pin each MUST in 15/16? The vecgen agent added one `select` case to stay at the checker's count floor (31) after dropping an empty-ciphertext case: check it is meaningful and that the floor logic in check_vectors.py is sound.

## Rules
- Do not edit any file. Do not run tools/check.sh. You may run: `tools/ref_python/.venv/bin/python tools/ref_python/check_vectors.py`, the Python unit tests (`cd tools/ref_python && .venv/bin/python -m unittest discover -s tests -t .`), and small throwaway Python in /tmp-free form via `python3 -c` to confirm a finding.
- Report numbered findings: severity (contract-breaking / security / data-loss / bug / minor), file:line or spec section, how you confirmed it, a fix, and a regression test or vector. Say which findings need a spec change.
