# Brief: design D phase D2 exit review (meshkit-code-reviewer, Opus, effort xhigh)

## Goal
Bug and security review of phase D2 (MeshKit implements spec Draft 10: personal keys, client-side channel decryption, node binding, audiences, keyed replay window, Draft 10 send gate and receipts) as committed in f836d45 on branch claude/individual-node-messaging-nvksk6. The spec is normative: where Swift disagrees with `spec/PROTOCOL.md`, say whether the code or the spec looks wrong and quote the section. This phase touched `Crew/` and the wire format.

## Read (once each, then report)
- Phase brief: docs/briefs/design-d2-swift.md ("Done when"). Part briefs only where a judgment call below needs them: docs/briefs/design-d2-a.md, design-d2-b.md (Decisions 1-7 and parts; skip its "Part X report" coverage table unless checking test coverage), design-d2-c.md.
- spec/PROTOCOL.md sections 2, 8.1, 9, 10 (audience.json formats only), 11, 12, 13.5, 15, 16 (the Draft 10 parts).
- The diff: `git diff --stat cf83615 f836d45 -- . ':!spec/vectors' ':!Sources/MeshProto' ':!docs/briefs/task3-*'` (f1cb021, the task3 docs, is another chat's and not D2). Read `spec/vectors/` only when a finding needs a specific case.
- Production code first, in this order: `Sources/MeshKit/Crew/` (new files whole: FriendInvite, Keyring, ChannelLayer, NodeRegistry, KeySelection, KeyedReplayWindow, EnvelopeOpening, Attribution; CrewInvite diff), `Sources/MeshKit/Session/Session.swift` + `SessionTypes.swift`, `Sources/MeshKit/Delivery/` (DeliveryEngine whole: it is a state machine), `Sources/MeshKit/AppSupport/MeshClient.swift` + `MeshClientTypes.swift` + `KeyringArchive.swift` + `RosterAnnouncePolicy.swift`, `NodeConfig/NodeConfigPlan.swift`, `Delivery/PacketSender.swift`, then `Sources/meshctl/CLIKeyFiles.swift` + CLI diffs, then `Simulation/`.
- Tests: read only to check that a property test really checks something, or to settle a finding. Coverage table P1-P46: docs/briefs/design-d2-b.md "Part X report"; property list: docs/design-d1-adversary/checklist.md.
- Settled D1 findings (do not re-raise unless the settlement is wrong): docs/design-d1-exit-review-findings.md. Decisions N76-N80 in decisions.md (N78 rotation, N79 multi-crew MeshClient, N80 unbound warning are deliberately out of D2).

## Focus
1. Crew/ against spec 2, 8.1, 9, 15, 16: AES-CTR nonce/counter layout and channel hash, valid-Data check, trial order and the `from` cache, key selection order (16.4: P's key + crew keys only), binding and the own-node rule, PKI never attributed, `open_as` error order, wrongAudience on Open and Seal, keyed replay window bounds and load validation, constant-time compares, key bytes in errors/logs/descriptions/archives.
2. Security of attribution and audiences: can a stranger, a former friend, a friend holding one key, or an unbound/relayed node get a message attributed to the wrong person, open what it should not, replay across keys or audiences, or suppress/forge a receipt under another crew key?
3. DeliveryEngine state machine: per-crew-key receipts and batches, `.sent` for friends events (2 writes, refund/late-refusal paths, load refund), purge on updateKeys and on load, snapshot v5 migration (version < 5, legacyCrewKeyId), superseding per audience, records whose key is gone, actor reentrancy across `await`s.
4. MeshClient key plumbing: own-key refusal, replaced-key log, setCrew with a refused key, delivery file move from deliveryURL(crewKeyId), engine reuse on crew switch, update pump epoch, KeyringArchive redaction.
5. Session receive attribution: recent cache bounds, native-port filter, ROUTING_APP skip, stale position drop, port > Int32.max.
6. Tests that pass without checking anything, especially the timing-hardened DeliveryDraft10ReceiptTests helper and Draft10LoopbackTests (no mutation check).

## Judgment calls made by implementers (review each; say agree / disagree with reason)
- A1a: 16.1 check order (collision before confirmation); host re-send of held key confirms it; confirm call names the shown keyId; host-refused key not added to the replaced list; old own key not remembered after rotation.
- A1b: own-node rule of 16.3 in KeySelection (optional own node+uid; nil keeps the select vectors); broken envelope gives no unbound warning (MAY rule); one key per owner is the Keyring's job.
- A2: own node bound only to own person even if the registry lists it under a friend; first authenticated key's body error wins on a cross-role keyId tie.
- B2: recent cache 64 ids/node, 15 min, max 256 nodes LRU, only channel-decrypted packets cached; decoded non-PKI ROUTING_APP skips attribution; native-port filter also drops decoded own-node TEXT_MESSAGE_APP under a context; ownUid nil -> channel-0 decoded = unboundNode; stale position (GPS stamp else fix time strictly older) dropped entirely; port > Int32.max dropped.
- B3: v5 keeps legacy replayWindow beside keyedReplayWindow; window re-key via JSON shape; migration keyed on version < 5, not on id 0.
- E1: requireCrew stays in PacketSender (legacy); Draft 10 saves legacy replayWindow empty; v1-4 migrated only when legacyCrewKeyId given; roster newest sent_at_ms in memory only, equal does not replace; attempt with no key for its audience waits 5 s; announce without own key -> .gated(.notConfiguredForCrew); removingEntries(of:) JSON round-trip helper.
- E2: persisted readPairs carry no crew key (a loaded pair matches any key); unsuppressible set memory-only (a pending re-receipt could be suppressed after restart); hold-off per crew key; refusal cancels only the same key's in-flight send.
- E3: check order noCrewKey/ambiguousCrew/wrongAudience before noPersonalKey; runtime retryLimits cap also lowers friends-event attempts; linkLost on last copy refunds; on load an unfinished friends event with attempts >= 2 is refunded to 1 and rewritten (5 s watch memory only).
- M1/M2: Draft 10 crew switch keeps the engine + updateKeys; second own key refused by the client (.ownKeyAlreadySet), not by Keyring.setOwnKey; refused crew key at setCrew changes nothing and returns the current epoch (cannot signal the refusal); client keeps its own replaced-key log; setOwnIdentity with another uid only when no friends held; with an engine, engine errors pass through; no engine + no own key -> noPersonalKey; load purge not saved at load.
- C1: friend/registry files require --key-file; only watch takes them; --crew-file + --key-file applies Draft 10 binding to crew traffic (undocumented); files capped 1 MiB.
- C2: nodes without a personal channel hear and send nothing on the simulated air; no range/loss/delay.

## Rules
- Do not edit any file. Do not run tools/check.sh. The gate is not running. You may run filtered tests in `.build-review/` (cold: expect a full build first) only to settle an ordering, race, retry or timing claim, one filtered test per such finding.
- Report format, severities and the counts line as your agent file says. Say which findings need a spec change.
