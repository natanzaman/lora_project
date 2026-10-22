# Decision 3: ask Meshtastic to keep forwarding undecryptable packets (2026-10-21)

Status: DRAFT, nothing posted. Belongs to `docs/per-person-broadcast.md` section 4, decision 3. Natan asked for this to be written down whatever he decides (2026-10-21: "document this anyways please").

## Update 2026-10-22: the 2.8 line has already removed it
- Source read (not tested on air): since upstream #10967 (`d6b12ea`), firmware `v2.8.0`, `v2.8.1.8e6a88d` (alpha) and `develop` (2.8.2) relay a packet for an unknown channel opaquely and release it before any module runs (`Router.cpp` at `v2.8.1.8e6a88d` 1756-1765), so the phone never sees it. `master` (2.7.27) still has the 2.7.26 behaviour: `RoutingModule.cpp` is byte-identical to `v2.7.26.54e0d8d`, so the line numbers in the draft below are right for 2.7.x.
- Related: PR #11844 (merged into `develop` 2026-09-16) describes the same change ("encrypted packets no longer reach modules"); an earlier, reverted version of that PR restored phone delivery for unknown-channel broadcasts. Its final diff only adds `CORE_PORTNUMS_ONLY` to the opaque-relay modes.
- Duplicate search: GitHub issue search is blocked from the cloud container (HTTP 403); a web search found no issue asking for this. Natan should search issues for "opaque", "promiscuous" and "encrypted FromRadio" before posting.
- So the ask changes from "please keep this" to "please restore this as a client opt-in". 2.8 is alpha now; once it is the stable release, new nodes ship with it and design D stops working on them. That argues for posting before 2.8 goes stable, not only after the festival. Revised draft at the end of this file.

## What design D depends on
- When the node hears a broadcast it cannot decrypt, it still passes it to the connected phone, encrypted contents intact, with `from`, `id` and the 1-byte channel hash in `channel`. The phone then decrypts friends' packets with their keys (design D). Confirmed on air: `docs/hardware.md` step 9, bench step 3.
- Meshtastic does not document this as client behaviour. It is a side effect of the routing module, and the code flags it for a possible move (`src/modules/RoutingModule.cpp`, tag `v2.7.26.54e0d8d`):
  - line 34: `// FIXME - move this to a non promsicious PhoneAPI module?`
  - lines 36-38: a broadcast, or a packet addressed to us, goes to `service->handleFromRadio(&mp)`
  - lines 88 and 93: `isPromiscuous = true`, `encryptedOk = true`, so the module also sees packets it could not decrypt.
- **New constraint from the same file (source read, not tested on air):** lines 14-20 return before the forwarding for an encrypted, non-PKI packet when `device.rebroadcast_mode` is `LOCAL_ONLY` or `KNOWN_ONLY`. So design D works only with `rebroadcast_mode` `ALL`. Our node plan already writes `ALL` (spec 13.3, operation 4); the spec draft for D must state this requirement and keep it in the configuration check.

## The two options
**(a) Ask upstream (recommended), plus everything in (b).**
1. I draft the post (below). Natan reviews it.
2. Natan posts it to `meshtastic/firmware`, as an issue or a discussion, from his own GitHub account. It is a public post, so it is his call. This session cannot post it: its GitHub access covers only Natan's three repositories, and the GitHub tools did not connect in this session. Reading public files works (that is how the source above was checked).
3. Upstream may answer, ignore it, or ask for a pull request. No lora or festy work waits on the answer.

**(b) Pin and re-check only.**
- Stay on firmware `v2.7.26.54e0d8d`.
- Before any firmware bump, rerun bench step 3 (`docs/per-person-broadcast.md` section 3) on the new firmware: FSTB's packets must still reach FSTA's client and decrypt.
- Design B (one shared festy channel) stays the documented fallback if a release removes the forwarding.

## Costs and risks of asking
- About half an hour to draft and review, plus following the thread if they reply.
- The post draws attention to the FIXME. A maintainer could do the move in a way that breaks us. That is why the post asks for the behaviour to stay available (documented, or behind a client setting), not only "please do not change it".
- The post describes the idea (phones decrypt channels their node does not have) but holds no keys, invites or festy details.
- Benefit: we learn upstream's intent before a firmware bump, not at one.

## Draft post (not posted)

> **Title:** Keep forwarding undecryptable broadcasts to the client (FromRadio.packet with encrypted payload)
>
> On 2.7.26, `RoutingModule` delivers every broadcast the node hears to the connected client, including packets the node has no channel key for. Those arrive as `FromRadio.packet` with the `encrypted` payload intact, `from`, `id`, and the channel hash in `channel` (`RoutingModule.cpp` 34-38, `isPromiscuous` and `encryptedOk`; `Router.cpp` decrypts into a scratch copy, so a failed decode leaves `encrypted` untouched).
>
> We are building a client that relies on this: each person has their own channel PSK, and a person's friends hold that PSK on their phones, not on their nodes. The client decrypts the friend's packet itself (AES-CTR, nonce from packet id and sender as in `CryptoEngine`). This removes the 8-slot limit on how many people a user can follow, and costs no extra airtime: each update is still a single broadcast. We have tested it on two nodes with stock 2.7.26 and it works.
>
> The code carries `// FIXME - move this to a non promsicious PhoneAPI module?`. Could this forwarding be either:
> 1. documented as part of the client API, so clients can rely on it, or
> 2. if it moves, kept available behind a client-side option (for example a PhoneAPI or config flag that asks for undecoded packets)?
>
> We noticed it already depends on `rebroadcast_mode` `ALL` (`LOCAL_ONLY` and `KNOWN_ONLY` drop these packets before delivery), which is fine for us. Happy to help with a PR if one of these directions is acceptable.

Before posting: check the line numbers against the latest firmware `master` (they are from `v2.7.26.54e0d8d`), and search existing issues and discussions for "promiscuous" and "encrypted FromRadio" to avoid a duplicate.

## Revised draft post (2026-10-22, not posted)

> **Title:** 2.8: broadcasts for unknown channels no longer reach the client; could this be a client opt-in?
>
> On 2.7.x, `RoutingModule` delivers every broadcast the node hears to the connected client, including packets for channels the node has no key for: `FromRadio.packet` with the `encrypted` payload intact, `from`, `id`, and the channel hash in `channel` (`RoutingModule.cpp` 34-38, `isPromiscuous`, `encryptedOk`). Since #10967, in 2.8.0, 2.8.1 and `develop`, such a packet gets `OPAQUE_RELAY_ONLY` in `Router::handleReceived` and is relayed and released before any module runs, so the client never sees it.
>
> We build a client that relies on the 2.7 behaviour: each person has their own channel PSK, and their friends hold that PSK on their phones, not on their nodes. The phone decrypts the friend's packet itself (AES-CTR, nonce from packet id and sender as in `CryptoEngine`). This removes the 8-slot limit on how many people a user can follow and costs no extra airtime. Tested on two nodes with stock 2.7.26.
>
> Would you accept an opt-in that delivers opaque broadcasts to the client again, for example a PhoneAPI or config flag, optionally limited to channel hashes the client lists (the to-phone queue is only 32 packets on nRF52, and strangers' traffic fills it)? We are happy to open the PR.
