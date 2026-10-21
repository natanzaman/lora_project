"""Produces channel.json (spec 15: channel hash, cipher, valid Data, key selection; spec 16.3 binding).

Every value is computed here from the spec text alone: the hash is section 15.1, the cipher is 15.2
(the counter block is built by hand and checked against a hand-rolled ECB counter loop), the valid-Data
oracle is 15.3 over rules 1 to 4 and 6 of 3.2, and selection is 15.4 with the registry of 16.3.
Case inventory: the adversary's proposal (.build-orch/adversary-d1/proposed_channel.json), with every
expectation re-derived; a case whose declared expectation disagrees with the oracle stops the run.
"""
import itertools
import struct

from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

from .common import *  # noqa: F401,F403

MAX_PLAINTEXT = 239  # 15 blocks (spec 15.2)
PRIVATE_APP = 256


# ---------------------------------------------------------------- 15.1 hash


def xor_all(b: bytes) -> int:
    x = 0
    for v in b:
        x ^= v
    return x


def chan_hash(name: bytes, psk: bytes) -> int:
    return xor_all(name) ^ xor_all(psk)


def chan_name(key: bytes) -> str:
    return f"fm{key_id(key):08x}"


def key_chan_hash(key: bytes) -> int:
    return chan_hash(chan_name(key).encode(), channel_psk(key))


# ---------------------------------------------------------------- 15.2 cipher


def counter_block(packet_id: int, from_node: int) -> bytes:
    assert 0 <= packet_id < 1 << 32 and 0 <= from_node < 1 << 32
    return struct.pack("<Q", packet_id) + struct.pack("<I", from_node) + bytes(4)


def ctr(psk: bytes, packet_id: int, from_node: int, data: bytes) -> bytes:
    assert len(psk) == 32 and len(data) <= MAX_PLAINTEXT
    block = counter_block(packet_id, from_node)
    c = Cipher(algorithms.AES(psk), modes.CTR(block)).encryptor()
    out = c.update(data) + c.finalize()
    # Cross-check with an explicit counter loop (big-endian increment of the whole block).
    ecb = Cipher(algorithms.AES(psk), modes.ECB()).encryptor()
    ctr_int = int.from_bytes(block, "big")
    ks = b""
    for _ in range((len(data) + 15) // 16):
        ks += ecb.update(ctr_int.to_bytes(16, "big"))
        ctr_int += 1
    assert out == bytes(a ^ b for a, b in zip(data, ks)), "CTR cross-check"
    return out


# ---------------------------------------------------------------- 15.3 valid Data


class Bad(Exception):
    pass


def _varint(b, i):
    val = 0
    for n in range(10):
        if i >= len(b):
            raise Bad("truncated varint")
        byte = b[i]
        i += 1
        val |= (byte & 0x7F) << (7 * n)
        if not byte & 0x80:
            if val >= 1 << 64:
                raise Bad("varint overflow")
            return val, i
    raise Bad("varint unfinished after 10 bytes")


# meshtastic.Data known fields: number -> wire type (spec 15.3 rule 2)
DATA_FIELDS = {1: 0, 2: 2, 3: 0, 4: 5, 5: 5, 6: 5, 7: 5, 8: 5, 9: 0}


def o_data(pt: bytes):
    """Returns (portnum, payload) when pt is a valid Data (spec 15.3), else None."""
    try:
        i, portnum, payload = 0, 0, b""
        while i < len(pt):
            t, i = _varint(pt, i)
            if t >= 1 << 32:
                raise Bad("tag too large")
            fnum, wt = t >> 3, t & 7
            if fnum == 0:
                raise Bad("field 0")
            if wt in (3, 4, 6, 7):
                raise Bad("wire type")
            if wt == 0:
                v, i = _varint(pt, i)
            elif wt == 1:
                if i + 8 > len(pt):
                    raise Bad("truncated")
                v, i = pt[i : i + 8], i + 8
            elif wt == 5:
                if i + 4 > len(pt):
                    raise Bad("truncated")
                v, i = pt[i : i + 4], i + 4
            else:
                L, i = _varint(pt, i)
                if L > len(pt) - i:
                    raise Bad("length")
                v, i = pt[i : i + L], i + L
            if fnum in DATA_FIELDS and DATA_FIELDS[fnum] != wt:
                raise Bad("known field, wrong wire type")
            if fnum == 1:
                portnum = v
            elif fnum == 2:
                payload = v
        if portnum == 0:
            raise Bad("portnum 0")
        return portnum, payload
    except Bad:
        return None


def jint(n: int):
    """A JSON integer, or a 16-digit hex string from 2^53 up (spec 10, channel.json `data`)."""
    return n if n < 1 << 53 else f"{n:016x}"


# ---------------------------------------------------------------- 15.4 selection


def o_select(keyring, registry, from_node, packet_id, channel, encrypted):
    """keyring [(owner, key)], registry [(node, owner)] -> ('ok', owner, plaintext) | ('noKey',) | ('unboundNode',)."""
    owners = {}
    for node, owner in registry:
        owners.setdefault(node, set()).add(owner)  # two persons: registered to none
    valid, bound = [], []
    for owner, key in keyring:
        if key_chan_hash(key) != channel:  # full 32-bit comparison
            continue
        pt = ctr(channel_psk(key), packet_id, from_node, encrypted)
        if o_data(pt) is None:
            continue
        valid.append(owner)
        if owners.get(from_node) == {owner}:
            bound.append((owner, pt))
    if bound:
        assert len(bound) == 1
        return ("ok", bound[0][0], bound[0][1])
    return ("unboundNode",) if valid else ("noKey",)


# ---------------------------------------------------------------- deterministic searches


def find_hash_collision_pair():
    """First i < j with equal channel hash among SHA-256('festy-vec/collide/<n>') keys."""
    seen = {}
    for n in itertools.count():
        k = hashlib.sha256(f"festy-vec/collide/{n}".encode()).digest()
        h = key_chan_hash(k)
        if h in seen:
            return seen[h], k
        seen[h] = k


def find_key_with_hash(target: int):
    """First key 'ca' * 28 || BE32(counter) whose channel hash is `target`."""
    for n in itertools.count():
        k = b"\xca" * 28 + n.to_bytes(4, "big")
        if key_chan_hash(k) == target and k != K1:
            return k


def data_2byte(portnum_value=1):
    return f_varint(1, portnum_value)


# ---------------------------------------------------------------- generator


def gen_channel():
    doc = {"format": 1, "hash": [], "key_hash": [], "cipher": [], "data": [], "select": []}
    gen_hash(doc)
    gen_key_hash(doc)
    gen_cipher(doc)
    gen_data(doc)
    gen_select(doc)
    assert_unique_names("channel", [doc[k] for k in ("hash", "key_hash", "cipher", "data", "select")])
    return doc


def gen_hash(doc):
    out = doc["hash"]

    def h(name, channel_name, psk, expect=None):
        got = chan_hash(channel_name.encode(), psk)
        if expect is not None:
            assert got == expect, (name, got, expect)
        out.append({"name": name, "channel_name": channel_name, "psk": hx(psk), "hash": got})

    longfast = bytes.fromhex("d4f1bb3a20290759f0bcffabcf4e6901")
    h("longfast_public_default", "LongFast", longfast, 8)
    h("empty_name_empty_psk", "", b"", 0)
    h("empty_name_not_substituted", "", bytes.fromhex("0102"), 3)
    h("one_byte_psk_not_expanded", "fm", bytes.fromhex("01"), 10)
    h("non_ascii_name_bytes", "é", b"", 106)
    h("non_ascii_name_with_key", "日本", channel_psk(K1))
    h("hash_255", "A", bytes.fromhex("be"), 255)
    h("hash_0_nonempty", "A", bytes.fromhex("41"), 0)
    h("psk_16_zero_bytes", "x", bytes(16), 0x78)
    for label, key in (("key1", K1), ("key2", K2), ("key3", K3), ("all_zero_key", K4), ("key_id_zero", K0), ("key_id_two_leading_zero_bytes", KZ4)):
        h(f"fm_name_{label}", chan_name(key), channel_psk(key))


def gen_key_hash(doc):
    out = doc["key_hash"]

    def kh(name, key, expect=None):
        got = key_chan_hash(key)
        if expect is not None:
            assert got == expect, (name, got, expect)
        out.append({"name": name, "key": hx(key), "key_id": f"{key_id(key):08x}", "channel_name": chan_name(key), "hash": got})

    kh("key1", K1, 114)
    kh("key2", K2)
    kh("key3", K3)
    kh("all_zero_key", K4, 79)
    kh("key_id_zero_name_zero_padded", K0, 204)
    kh("key_id_two_leading_zero_bytes", KZ4)
    kh("key_id_one_leading_zero_byte", KZ2)
    a, b = find_hash_collision_pair()
    assert a != b and key_chan_hash(a) == key_chan_hash(b)
    kh("search_collision_a", a)
    kh("search_collision_b", b)
    kc = find_key_with_hash(key_chan_hash(K1))
    kh("search_collides_with_key1", kc, 114)
    # An implementation that drops the zero padding of keyId in the channel name hashes 'fm0' and gets another value.
    # (only an odd number of dropped '0' digits changes the xor: K0 drops 7, the others an even number)
    unpadded = ("fm" + format(key_id(K0), "x")).encode()
    assert chan_hash(unpadded, channel_psk(K0)) != key_chan_hash(K0)


def gen_cipher(doc):
    out = doc["cipher"]
    psk = channel_psk(K1)

    def c(name, packet_id, from_node, plaintext, key_psk=psk):
        ct = ctr(key_psk, packet_id, from_node, plaintext)
        assert ctr(key_psk, packet_id, from_node, ct) == plaintext and len(ct) == len(plaintext)
        out.append({"name": name, "psk": hx(key_psk), "packet_id": packet_id, "from_node": from_node, "plaintext": hx(plaintext), "ciphertext": hx(ct)})

    seq = bytes(range(256))
    c("empty_plaintext", 1, 2, b"")
    c("one_byte", 0x01020304, 0x05060708, b"\x08")
    c("id_and_from_swapped", 0x05060708, 0x01020304, b"\x08")
    c("valid_private_app_data", 0x12345678, 0xABCDEF01, bytes.fromhex("0880021203616263"))
    c("exactly_one_block_16", 7, 9, seq[:16])
    c("seventeen_bytes_counter_increments", 7, 9, seq[:17])
    c("two_blocks_32", 7, 9, seq[:32])
    c("max_239_bytes_15_blocks", 7, 9, seq[:239])
    c("packet_id_high_bit_no_sign_extension", 0xFFFFFFFF, 1, seq[:17])
    c("packet_id_max_from_zero", 0xFFFFFFFF, 0, b"\x08\x01")
    c("packet_id_and_from_2_31", 1 << 31, 1 << 31, b"\x08\x01")
    c("from_node_max", 0, 0xFFFFFFFF, b"\x08\x01")
    c("packet_id_and_from_max", 0xFFFFFFFF, 0xFFFFFFFF, seq[:16])
    c("zero_id_zero_from", 0, 0, b"\x08\x01", channel_psk(K2))
    c("other_key_one_byte", 5, 6, b"\x08", channel_psk(K3))
    # A real-shaped Data: PRIVATE_APP (256) with an envelope-sized (212 bytes) payload, 218 bytes in all.
    env = det("channel/envelope-sized-payload", 212)
    data = f_varint(1, PRIVATE_APP) + f_ld(2, env)
    assert len(data) == 218 and o_data(data) == (256, env)
    c("real_shaped_private_app_data", 0x7A5C0011, 0x0F1E2D3C, data)
    # keystream is independent of the data: a 239 byte all-zero plaintext shows the keystream itself
    c("max_239_zero_bytes_shows_keystream", 0x00FF00FF, 0xFF00FF00, bytes(239))


def gen_data(doc):
    out = doc["data"]

    def d(name, hexstr, valid, portnum=None):
        pt = bytes.fromhex(hexstr)
        got = o_data(pt)
        assert (got is not None) == valid, (name, got)
        entry = {"name": name, "plaintext": hexstr, "valid": valid}
        if valid:
            assert got[0] == portnum, (name, got[0], portnum)
            entry["portnum"] = jint(got[0])
            entry["payload"] = hx(got[1])
        out.append(entry)

    V = lambda n, h, p: d(n, h, True, p)
    X = lambda n, h: d(n, h, False)
    V("portnum_1_minimal", "0801", 1)
    V("private_app_with_payload", "0880021203616263", 256)
    X("empty", "")
    X("portnum_absent", "1203616263")
    X("portnum_zero_explicit", "0800")
    X("portnum_last_occurrence_zero", "08010800")
    V("portnum_last_occurrence_nonzero", "08000803", 3)
    V("portnum_after_payload", "12036162630803", 3)
    V("portnum_nonminimal_varint", "088100", 1)
    V("nonminimal_tag", "880001", 1)
    V("portnum_2_32_low_bits_zero", "088080808010", 1 << 32)
    V("portnum_2_32_plus_1", "088180808010", (1 << 32) + 1)
    V("portnum_2_32_plus_256", "088082808010", (1 << 32) + 256)
    V("portnum_2_53_minus_1", "08ffffffffffffff0f", (1 << 53) - 1)
    V("portnum_2_53", "08" + "80" * 7 + "10", 1 << 53)
    V("portnum_max_u64", "08ffffffffffffffffff01", (1 << 64) - 1)
    X("portnum_varint_10th_byte_02", "08ffffffffffffffffff02")
    X("portnum_varint_11_bytes", "08ffffffffffffffffffff01")
    X("portnum_wire_type_fixed32", "0d01000000")
    X("portnum_wire_type_length_delimited", "0a0101")
    X("portnum_wire_type_fixed64", "09" + "0100000000000000")
    X("payload_wire_type_varint", "08011005")
    V("want_response_varint_ok", "08011801", 1)
    X("want_response_wire_type_2", "08011a00")
    V("dest_fixed32_ok", "08012501000000", 1)
    X("dest_wire_type_varint", "08012001")
    V("source_and_request_id_fixed32_ok", "08012d010000003501000000", 1)
    V("reply_id_and_emoji_fixed32_ok", "08013d010000004501000000", 1)
    X("emoji_wire_type_varint", "08014001")
    X("request_id_wire_type_2", "08013200")
    X("source_wire_type_varint", "08012801")
    X("reply_id_wire_type_2", "08013a00")
    V("bitfield_varint_ok", "08014801", 1)
    V("bitfield_above_32_bits_not_checked", "080148ffffffffffffffffff01", 1)
    X("bitfield_wire_type_fixed32", "08014d01000000")
    V("unknown_field_length_delimited_garbage", "08015202ffff", 1)
    V("unknown_field_fixed64", "0801790102030405060708", 1)
    X("unknown_field_group_start", "080153")
    X("unknown_field_group_end", "080154")
    X("known_field_group_start", "0b" + "0801")
    X("wire_type_6", "080156")
    X("wire_type_7", "080157")
    X("field_number_zero", "08010001")
    X("field_number_zero_length_delimited", "080102" + "00" + "00")
    V("max_field_number_ok", "0801f8ffffff0f00", 1)
    X("field_number_2_29", "0801808080801000")
    X("tag_above_2_32", "08018080808020" + "00")
    X("only_unknown_field", "5000")
    X("truncated_tag", "080180")
    X("trailing_partial_tag_after_unknown_field", "08015000" + "ff")
    X("truncated_varint_value", "0880")
    X("truncated_length_delimited", "0801120561626364")
    X("truncated_length_varint", "080112" + "80")
    X("truncated_fixed32", "0801250100")
    X("truncated_fixed64_unknown", "080179010203")
    X("length_u64_max", "080112ffffffffffffffffff01")
    X("length_2_63_signed_trap", "08011280808080808080808001")
    V("length_nonminimal", "0801128300616263", 1)
    V("empty_payload", "08011200", 1)
    V("payload_repeated_last_wins", "088002120161120162", 256)
    V("payload_repeated_last_empty", "08800212016212" + "00", 256)
    V("payload_invalid_utf8_not_checked", "08800212" + "02" + "c328", 256)
    V("payload_before_portnum", "120161" + "088002", 256)
    X("valid_fields_then_wrong_wire_type_late", "0801120161" + "2001")


def gen_select(doc):
    out = doc["select"]
    kc = find_key_with_hash(key_chan_hash(K1))
    H1 = key_chan_hash(K1)
    HC = key_chan_hash(kc)
    assert H1 == HC
    VALID = bytes.fromhex("0801")

    def mk(name, keyring, registry, from_node, packet_id, channel, encrypted, expect, plaintext=None):
        kr = [(o, k) for o, k in keyring]
        reg = [(n, o) for n, o in registry]
        got = o_select(kr, reg, from_node, packet_id, channel, encrypted)
        assert got[0] == expect, (name, got, expect)
        # order independence (spec 15.4): every permutation of the keyring gives the same answer
        for perm in itertools.permutations(kr):
            assert o_select(list(perm), reg, from_node, packet_id, channel, encrypted) == got, name
        entry = {
            "name": name,
            "keyring": [{"owner": o, "key": hx(k)} for o, k in kr],
            "registry": [{"node_num": n, "owner": o} for n, o in reg],
            "packet": {"from_node": from_node, "packet_id": packet_id, "channel": channel, "encrypted": hx(encrypted)},
            "result": expect,
        }
        if expect == "ok":
            entry["owner"] = got[1]
            entry["plaintext"] = hx(got[2])
            if plaintext is not None:
                assert got[2] == plaintext, name
        out.append(entry)

    def enc(key, packet_id, from_node, plaintext=VALID):
        return ctr(channel_psk(key), packet_id, from_node, plaintext)

    alice = [("alice", K1)]
    reg_a = [(1000001, "alice")]

    mk("ok_single_key", alice, reg_a, 1000001, 4660, H1, enc(K1, 4660, 1000001, bytes.fromhex("0880021203616263")), "ok", bytes.fromhex("0880021203616263"))
    mk("ok_among_three_keys_order_independent", [("bob", K2), ("alice", K1), ("zed", K0)], [(1000001, "alice"), (1000002, "bob")], 1000001, 4661, H1, enc(K1, 4661, 1000001), "ok", VALID)
    # a stranger: no held key has the packet's hash
    h_other = next(h for h in range(256) if h != H1)
    mk("no_candidate_hash", alice, reg_a, 1000001, 4662, h_other, enc(K1, 4662, 1000001), "noKey")
    mk("stranger_key_hash_not_held", alice, reg_a, 1000001, 4674, key_chan_hash(K2), enc(K2, 4674, 1000001), "noKey")
    assert key_chan_hash(K2) != H1
    mk("empty_keyring", [], reg_a, 1000001, 4675, H1, enc(K1, 4675, 1000001), "noKey")
    mk("channel_hash_off_by_one_bit", alice, reg_a, 1000001, 4677, H1 ^ 1, enc(K1, 4677, 1000001), "noKey")
    mk("channel_above_255_matches_nothing", alice, reg_a, 1000001, 4663, H1 + 256, enc(K1, 4663, 1000001), "noKey")
    mk("channel_2_32_minus_256_plus_hash", alice, reg_a, 1000001, 4676, H1 + (1 << 32) - 256, enc(K1, 4676, 1000001), "noKey")
    # the packet decrypts under K1's hash but is not a valid Data: portnum 0, or random bytes from a wrong key
    mk("candidate_portnum_zero_invalid", alice, reg_a, 1000001, 4664, H1, enc(K1, 4664, 1000001, bytes.fromhex("0800")), "noKey")
    pid = next(p for p in itertools.count(4678) if o_data(ctr(channel_psk(K1), p, 1000001, enc(kc, p, 1000001))) is None)
    mk("right_hash_wrong_key_invalid_data", alice, reg_a, 1000001, pid, H1, enc(kc, pid, 1000001), "noKey")
    mk("valid_but_from_unregistered", alice, reg_a, 1000099, 4665, H1, enc(K1, 4665, 1000099), "unboundNode")
    mk("valid_but_from_registered_to_other_person", [("alice", K1), ("bob", K2)], [(1000001, "alice"), (1000002, "bob")], 1000002, 4666, H1, enc(K1, 4666, 1000002), "unboundNode")
    mk("node_listed_under_two_owners", alice, [(1000001, "alice"), (1000001, "bob")], 1000001, 4667, H1, enc(K1, 4667, 1000001), "unboundNode")
    mk("node_listed_twice_same_owner", alice, [(1000001, "alice"), (1000001, "alice")], 1000001, 4668, H1, enc(K1, 4668, 1000001), "ok", VALID)
    mk("person_with_two_nodes", alice, [(1000001, "alice"), (1000011, "alice")], 1000011, 4669, H1, enc(K1, 4669, 1000011), "ok", VALID)
    mk("owner_compared_as_bytes", [("Alice", K1)], reg_a, 1000001, 4673, H1, enc(K1, 4673, 1000001), "unboundNode")
    mk("owner_non_ascii_ok", [("zoë", K1)], [(1000001, "zoë")], 1000001, 4679, H1, enc(K1, 4679, 1000001), "ok", VALID)
    mk("empty_registry", alice, [], 1000001, 4680, H1, enc(K1, 4680, 1000001), "unboundNode")
    mk("empty_registry_and_keyring", [], [], 1000001, 4681, H1, enc(K1, 4681, 1000001), "noKey")
    mk("from_zero_unbound", alice, reg_a, 0, 4672, H1, enc(K1, 4672, 0), "unboundNode")
    # exit review M3: encrypted with from X, delivered with from Y (Y is registered to the key's owner). The counter block
    # uses the delivered from, so the decryption is wrong-counter garbage; the packet id is chosen so that garbage is not a valid Data.
    X_ENC, Y_DELIVERED = 1000001, 1000011
    pid = next(p for p in itertools.count(4682) if o_data(ctr(channel_psk(K1), p, Y_DELIVERED, enc(K1, p, X_ENC))) is None)
    assert o_data(ctr(channel_psk(K1), pid, X_ENC, enc(K1, pid, X_ENC))) == (1, b"")  # under X it would have been a valid Data
    mk("from_bound_in_counter_nokey", alice, [(X_ENC, "alice"), (Y_DELIVERED, "alice")], Y_DELIVERED, pid, H1, enc(K1, pid, X_ENC), "noKey")
    mk("from_near_max_registered_ok", alice, [(0xFFFFFFFE, "alice")], 0xFFFFFFFE, 0xFFFFFFFF, H1, enc(K1, 0xFFFFFFFF, 0xFFFFFFFE), "ok", VALID)
    mk("own_key_in_keyring_ok", [("me", K0), ("alice", K1)], [(1000005, "me"), (1000001, "alice")], 1000005, 4671, key_chan_hash(K0), enc(K0, 4671, 1000005), "ok", VALID)

    # --- hash collisions: K1 (alice) and kc (carol) share the channel hash
    car = [("carol", kc), ("alice", K1)]
    reg_ac = [(1000001, "alice"), (1000003, "carol")]
    # first key (carol) fails, second (alice) is ok
    pid = next(p for p in itertools.count(4690) if o_data(ctr(channel_psk(kc), p, 1000001, enc(K1, p, 1000001))) is None)
    mk("hash_collision_first_invalid_second_ok", car, reg_ac, 1000001, pid, H1, enc(K1, pid, 1000001), "ok", VALID)
    # the other way round: alice's key is the invalid one, carol's node is the sender
    pid = next(p for p in itertools.count(4700) if o_data(ctr(channel_psk(K1), p, 1000003, enc(kc, p, 1000003))) is None)
    mk("hash_collision_second_invalid_first_ok", car, reg_ac, 1000003, pid, H1, enc(kc, pid, 1000003), "ok", VALID)
    # BOTH keys decrypt to a valid Data; the registry decides (found by search over packet_id)
    pid = next(p for p in itertools.count(4710) if o_data(ctr(channel_psk(kc), p, 1000001, enc(K1, p, 1000001))) is not None)
    mk("hash_collision_both_valid_bound_key_wins", car, reg_ac, 1000001, pid, H1, enc(K1, pid, 1000001), "ok", VALID)
    pid2 = next(p for p in itertools.count(pid + 1) if o_data(ctr(channel_psk(K1), p, 1000003, enc(kc, p, 1000003))) is not None)
    mk("hash_collision_both_valid_other_key_wins", car, reg_ac, 1000003, pid2, H1, enc(kc, pid2, 1000003), "ok", VALID)
    # both valid, but the sender's node is registered to neither (or to a third person): unboundNode
    pid = next(p for p in itertools.count(4720) if o_data(ctr(channel_psk(kc), p, 1000099, enc(K1, p, 1000099))) is not None)
    mk("hash_collision_both_valid_neither_bound", car, [(1000003, "carol")], 1000099, pid, H1, enc(K1, pid, 1000099), "unboundNode")
    # carol's key is valid, alice's is not, and the sender is alice's node: carol is not the owner
    pid = next(p for p in itertools.count(4730) if o_data(ctr(channel_psk(K1), p, 1000001, enc(kc, p, 1000001))) is None)
    mk("hash_collision_other_key_valid_sender_is_owner_of_invalid", car, reg_ac, 1000001, pid, H1, enc(kc, pid, 1000001), "unboundNode")
    # both invalid
    pid = next(
        p for p in itertools.count(4740)
        if o_data(ctr(channel_psk(K1), p, 1000001, bytes.fromhex("5000"))) is None and o_data(ctr(channel_psk(kc), p, 1000001, bytes.fromhex("5000"))) is None
    )
    mk("hash_collision_neither_valid", car, reg_ac, 1000001, pid, H1, bytes.fromhex("5000"), "noKey")
    # three keys on one channel hash do not exist here; a third key with another hash stays out of it
    mk("collision_with_unrelated_third_key", [("bob", K2), ("carol", kc), ("alice", K1)], reg_ac + [(1000002, "bob")], 1000001, 4750, H1, enc(K1, 4750, 1000001), "ok", VALID)
