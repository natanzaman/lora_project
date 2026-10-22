# Design D phase D2 exit review findings (meshkit-code-reviewer, Opus 5.5, effort xhigh, on f836d45, 2026-10-21)

Brief: docs/briefs/design-d2-review.md. Counts: `Findings: 8 (contract-breaking 0, security 1, data-loss 2, bug 0, minor 5)`. No finding needs a spec change. Reviewer report as written (formatting condensed), then the orchestrator's triage.

## 1. data-loss: a version 5 file written in legacy mode is never migrated, so switching to Draft 10 drops the whole queue
- Where: `Sources/MeshKit/Delivery/DeliveryStore.swift:89` (`version` defaults to `currentVersion` = 5) and `:152` (`guard version < 5 else { return self }`); `Sources/MeshKit/Delivery/DeliveryEngine.swift:244` (legacy audience `.crew(keyId: 0)`), `:838-841` (legacy pending `crewKeyId` 0), `:945` (migration only when `version < 5`), `:966-977` (load purge).
- What happens: a host on `start(crew:)` runs the legacy engine, which rewrites the crew's Draft 9 file as version 5 with placeholder data (records `.crew(keyId: 0)`, pending receipts `crewKeyId 0`, empty `keyedReplayWindow`). When the host later calls `start(crew:keyring:registry:)`, `prepareKeyedDeliveryFile` moves that file into place, `performLoad` skips migration (already version 5), and the load purge treats key id 0 as a departed crew: `purgeCrews({0})` deletes every unfinished text and event and every pending receipt, silently; the next save makes it permanent.
- Why: decision 4a and docs/festy-integration.md promise these files are read once and re-keyed. Bump-then-switch loses unsent messages and owed receipts.
- Fix: the legacy engine keeps writing version 4, or migrate by content (legacyCrewKeyId given and any record/pending still holds the `.crew(0)`/0 placeholder while key 0 is not held), or an explicit "keyed" marker in the snapshot.
- Test: `DeliveryEngine(cipher:)` on a `FileDeliveryStore`, queue a text, stop (file is v5). Start `DeliveryEngine(keyring: [crew key], ..., legacyCrewKeyId: crew.keyId)` on the same URL; assert `outbound()` holds the text as `.crew(crew.keyId)` and it is retried.

## 2. data-loss: a Draft 10 crew switch drops updates the engine has already accepted and receipted
- Where: `Sources/MeshKit/AppSupport/MeshClient.swift:1067-1074` (`updatesOpenFor = -1`, old pump cancelled), `:1103-1111` (new pump subscribed; gate reopens only after `await engine.updateKeys`), `:1115-1119` (`forwardUpdate` drops while closed), `:1156-1162` (inbound pipe keeps running); `DeliveryEngine.swift:315-334` (`updateKeys` swaps keys, then suspends at `requireGate` and `persist()`).
- What happens: while the gate is closed, the inbound pump still delivers packets to `engine.handleInbound`, which opens the envelope, windows and persists it, queues a receipt and emits `.record(.incomingText/.incomingEvent)`. The new pump hands it to `forwardUpdate`, which drops it (`updatesOpenFor == -1`); before the new pump subscribes the update has no subscriber at all. Example: crew A has queued data so the purge saves; during the ~10-100 ms save a crew-B text or a friend's event arrives: accepted, windowed, receipted, never shown; the sender's retries are duplicates. Friends traffic and outbound record changes (a friends event reaching `sent`) are lost the same way. Draft 9 mode does not have this (old engine stopped, packet dropped before the window).
- Fix: do not gate by time. Keep one update pump for the engine's lifetime; drop only updates that belong to the departed crew (records `.crew(oldKeyId)`, incoming items opened under the old crew key); never drop personal-key updates. (Reviewer's variant: the engine stamps updates with a keys generation bumped synchronously in `updateKeys`.)
- Test: in `MeshClientDraft10Tests`, a `makeDeliveryStore` that can hold `save`. Own key, friend P, crew A with a queued text. Start `setCrew(B)` without awaiting; once the purge save is held, inject a friends event from P through the simulated node, release, await. Assert the host stream has `.delivery(.record(.incomingEvent), crewEpoch: N+1)`.

## 3. security: the stale-position rule has no upper bound and also compares against unattributed data
- Where: `Sources/MeshKit/Session/Session.swift:1369-1373` and `:1423-1427` (`isOlder`), `:1283-1296` (PKI and non-zero-channel packets, never attributed per spec, still go through `process`), `:1401-1410` (which writes them into `nodeTable[from].position`, `user`, metrics).
- What happens: an attributed position is dropped whenever its GPS stamp or fix time is older than `nodeTable[from].position`, which is never checked against the clock and can come from an earlier attributed packet, the handshake NodeDB dump, or a `.notAttributed` packet (PKI or the SOS channel; spec 15.4 a/c, 16.3). One position with a far-future time freezes the node's genuine positions for the connection (each counted `stalePosition`, dropped before `lastHeard`). Triggers: (a) outsider replays a recorded packet of P's with the high bit of fixed32 `time` flipped (AES-CTR malleable, spec 12 Draft 10) after the 15-min cache; (b) a friend plants a NodeInfo public key for P's node number and sends a PKI position from it (shown under P's node number in `positions()`/`nodes()` with only `attributedTo == nil`; firmware NodeDB persistence UNVERIFIED); (c) a node whose clock once jumped ahead.
- Why: the spec's SHOULD ("prefer the newest timestamp") meant to blunt replays; as implemented one packet freezes a friend's marker. The location policy already rejects future stamps (P2E-D1(a)/RV-2).
- Fix: compare only against a stored position attributed to the same owner; under a receive context do not write `.notAttributed` packets into `position`/`user`/metrics of `nodeTable` (keep apart or emit without storing); ignore stamps more than `MAX_FUTURE_MS` (10 min) ahead of now on both sides. Optional spec 12 clarification.
- Test: in `SessionReceiveAttributionTests`, P's attributed position with `time` = now + 10 years, then a genuine one at now: second emitted, `stalePosition == 0`. Repeat with the first sent as a PKI decoded packet from P's node number.

## Minor
4. `DeliveryEngine.swift:887-891`: `acceptPersonalBody` never calls `recordInboundEventPair`, so `markRead` on a friends event's pair (`:1725-1745`) queues a read under the sole crew key; spec 11 Draft 10 says a receiver MUST NOT, and it tells crew members the client received P's friends event. Fix: record personal-event pairs (any key) and refuse them.
5. `DeliveryEngine.swift:1939-1941`: a crew-keys-only client queues receipts; the flush loop polls `sendRefusal` every 5 s and re-saves for up to 30 min per batch, against 13.5's "SHOULD NOT retry ... until it has its own personal key". Fix: skip the flush while `ownCipher == nil`, as `canSeal` does.
6. `Sources/meshctl/CLIWatchCommand.swift:94-98`, `:174-180`: with `--crew-file` and `--key-file`, the legacy engine's `start()` calls `requireCrew(crewKey)` and overrides the personal gate (Draft 10 node: receipts gated forever, own-channel decoded packets `unboundNode`; Draft 9 node: crew mates' channel-0 texts `unboundNode`). Fix: refuse the combination as a usage error.
7. `MeshClient.swift:556`, `:935-942`: on the first Draft 10 start after the crew changed while the app was closed, `reconcileCrew` already moved `pairing.crewKeyId` and skips `removeDeliveryFile` in keyring mode; `prepareKeyedDeliveryFile` looks for `deliveryURL(newKeyId)`, so the old crew's v4 file (queued texts in plaintext) stays on disk forever.
8. `DeliveryEngine.swift:823`: `.memberHeard` is also emitted for personal-key envelopes (friends events, announces); a host building crew presence from it counts friends as members; spec 11 Draft 10: membership comes from the host.

## Judgment calls (reviewer)
- Agrees with A1a (except: mildly disagrees with not remembering a host-refused key; re-scanning the same false invite uses it unverified until the next host check; not a spec violation), A1b, A2, B2 (except the stale-position rule, finding 3), B3 (version < 5 is what finding 1 breaks), E1 (roster newest in memory only: an older announce can refresh the name once after restart, cosmetic; the 5 s no-key wait sets the global `sendBlockedUntilMs`, race only), M1/M2 (crew-switch gating = finding 2; a key refused at `setCrew` returns the same epoch as "nothing changed", minor; festy note: in Draft 10 mode a lost crew key purges that crew's queue at load, Draft 9 kept the file), C1 (except finding 6), C2.
- E2: the unsuppressible set is memory-only, so a pending re-receipt loaded after restart can be suppressed, against spec 11 "never suppressed: a re-receipt"; a persisted flag on `PendingReceipt` closes it (minor).
- E3: mildly disagrees with the runtime cap lowering friends events: spec 11 Draft 10 says "writes twice"; a cap of 1 ends `sent` after one copy.

## Challenges to decisions.md
- N22 (one crew per Session, last `requireCrew` wins): finding 6.
- F40-2B-3 / I-8 crew epoch: the Draft 10 extension closes forwarding by time and drops non-crew traffic (finding 2); filter by which crew an update belongs to.

## Checked, no problem (reviewer)
Channel layer (counter block, 128-bit BE increment, CTR on ECB, hash, 32-bit compare, validData table), key selection, NodeRegistry, Attribution (PKI first), EnvelopeOpening order, KeyedReplayWindow, Keyring vs 16.1, FriendInvite, InviteCoding refactor, redaction (CrewKey, ChannelKey, Keyring, KeyringArchive, SendGateIdentity, CrewChannelIdentity, CLI), the gate's three states, personal vs crew keys kept apart, engine receipts per crew key, friends events, purge, MeshClient own-key refusal / receive context before start / stop waits, KeyringArchive.restore, msgIds >= 2^63 JSON round trip (scratch program), DeliveryDraft10ReceiptTests and Draft10LoopbackTests assertions (no mutation checks).

## Triage (orchestrator, chat 2)
| # | Severity | Verdict | Fix |
|---|---|---|---|
| 1 | data-loss | confirmed (static; DeliveryStore.swift:152 guard) | part F-A, regression test |
| 2 | data-loss | confirmed (static; MeshClient.swift updatesOpenFor = -1 before updateKeys) | part F-B, regression test, fix re-check |
| 3 | security | confirmed: baseline from any stored position, no future bound | part F-C (attributed baseline + 10 min future bound); not storing `.notAttributed` packets in nodeTable deferred (D2-R3b) |
| 4 | minor | confirmed (spec 11 MUST NOT) | F-A |
| 5 | minor | confirmed (13.5 SHOULD NOT) | F-A |
| 6 | minor | confirmed | F-C (usage error) |
| 7 | minor | confirmed | F-B |
| 8 | minor | confirmed | F-A |
| E2 re-receipt after restart | minor | confirmed (spec 11 "never suppressed") | F-A (persisted optional flag) |
| E3 cap on friends events | minor | confirmed: spec 11 "writes twice" is normative | F-A (friends events keep 2 writes under any cap) |
| A1a refused key not remembered | — | not a spec rule | deferred (D2-R9) |
| setCrew refusal not signalled | minor | known (M1) | deferred (D2-R10) |

## F-F fix re-check (meshkit-code-reviewer Opus medium, 2026-10-22)
"Findings: 2 (contract-breaking 0, security 0, data-loss 0, bug 0, minor 2)". R1b fixed (traced: one packet a minute no longer freezes P; units ms on the phone clock; fix-time cap correct; equal-to-arrival stamp accepted, harmless). Minor 1: residual freeze when genuine stamps lag their arrival (limit of a stamp-only rule on a malleable cipher, not a regression) -> decisions.md D2-R12, accepted limit. Minor 2: the cap is not in the native-data SHOULD (spec 12 Draft 10, cited by 15) -> D2-R11; resolved 2026-10-22 with Natan's go (spec sentence added; archived in docs/decisions-archive.md).
