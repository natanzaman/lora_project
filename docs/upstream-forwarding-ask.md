# Decision 3: ask Meshtastic to keep forwarding undecryptable packets (2026-10-21)

Status: DRAFT, nothing posted. Belongs to `docs/per-person-broadcast.md` section 4, decision 3. Natan asked for this to be written down whatever he decides (2026-10-21: "document this anyways please").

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
