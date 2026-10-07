"""Independent implementation of spec/PROTOCOL.md, written from the spec only.

Stdlib + cryptography. Used to (a) cross-check the shared vectors and
(b) compute bytes for vector proposals.
"""
import base64
import hashlib
import hmac
import struct

from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF
from cryptography.hazmat.primitives import hashes
from cryptography.exceptions import InvalidTag

MAX_PAYLOAD = 233


# ---------------------------------------------------------------- section 2
def hkdf(ikm, info, length):
    return HKDF(algorithm=hashes.SHA256(), length=length, salt=None, info=info).derive(ikm)


def hkdf_manual(ikm, info, length, salt=b""):
    prk = hmac.new(salt, ikm, hashlib.sha256).digest()
    out, t, i = b"", b"", 1
    while len(out) < length:
        t = hmac.new(prk, t + info + bytes([i]), hashlib.sha256).digest()
        out += t
        i += 1
    return out[:length]


def derive(crew_key):
    assert len(crew_key) == 32
    ek = hkdf(crew_key, b"festy-mesh/v1/envelope-key", 32)
    kid = int.from_bytes(hkdf(crew_key, b"festy-mesh/v1/key-id", 4), "big")
    # empty salt == 32 zero bytes
    assert ek == hkdf_manual(crew_key, b"festy-mesh/v1/envelope-key", 32, b"\x00" * 32)
    return ek, kid


def channel_name(kid):
    return "fm%08x" % kid


# ---------------------------------------------------------------- protobuf
class Malformed(Exception):
    pass


def enc_varint(v):
    assert 0 <= v < 1 << 64
    out = bytearray()
    while True:
        b = v & 0x7F
        v >>= 7
        if v:
            out.append(b | 0x80)
        else:
            out.append(b)
            return bytes(out)


def enc_varint_padded(v, nbytes):
    """Non-minimal varint of exactly nbytes."""
    out = bytearray()
    for i in range(nbytes):
        b = (v >> (7 * i)) & 0x7F
        if i < nbytes - 1:
            b |= 0x80
        out.append(b)
    assert dec_varint(bytes(out), 0) == (v, nbytes), (v, nbytes)
    return bytes(out)


def dec_varint(buf, pos):
    """Spec 3.2: up to 10 bytes, value is the full (64-bit) varint value.
    Bits beyond 64 in the 10th byte: AMBIGUOUS in spec; we raise Overflow."""
    v = 0
    for i in range(10):
        if pos + i >= len(buf):
            raise Malformed("truncated varint")
        b = buf[pos + i]
        v |= (b & 0x7F) << (7 * i)
        if not b & 0x80:
            if v >= 1 << 64:
                raise VarintOverflow("varint > 64 bits")
            return v, pos + i + 1
    raise Malformed("varint longer than 10 bytes")


class VarintOverflow(Malformed):
    pass


def parse_fields(buf):
    """Yield (field, wiretype, value) with strict rules of spec 3.2."""
    pos = 0
    out = []
    while pos < len(buf):
        tag, pos = dec_varint(buf, pos)
        field, wt = tag >> 3, tag & 7
        if field == 0:
            raise Malformed("field 0")
        if wt == 0:
            v, pos = dec_varint(buf, pos)
        elif wt == 1:
            if pos + 8 > len(buf):
                raise Malformed("truncated fixed64")
            v = buf[pos:pos + 8]
            pos += 8
        elif wt == 2:
            ln, pos = dec_varint(buf, pos)
            if pos + ln > len(buf):
                raise Malformed("length past end")
            v = buf[pos:pos + ln]
            pos += ln
        elif wt == 5:
            if pos + 4 > len(buf):
                raise Malformed("truncated fixed32")
            v = buf[pos:pos + 4]
            pos += 4
        else:
            raise Malformed("wire type %d" % wt)
        out.append((field, wt, v))
    return out


def take(fields, schema):
    """schema: {field: (wiretype, repeated)} -> dict; last wins; unknown skipped."""
    res = {}
    for f, wt, v in fields:
        if f in schema:
            want, rep = schema[f]
            if wt != want:
                raise Malformed("wire type mismatch on field %d" % f)
            if rep:
                res.setdefault(f, []).append(v)
            else:
                res[f] = v
    return res


def utf8(b):
    try:
        return b.decode("utf-8", "strict")  # Python rejects overlong, surrogates, >10FFFF
    except UnicodeDecodeError:
        raise Malformed("invalid utf-8")


def to_int64(u):
    return u - (1 << 64) if u >= 1 << 63 else u


# ---------------------------------------------------------------- section 5
def enc_tag(field, wt):
    return enc_varint((field << 3) | wt)


def enc_ld(field, data):
    return enc_tag(field, 2) + enc_varint(len(data)) + data


def enc_body(type_, body):
    out = b""
    ts = body["sent_at_ms"]
    if ts:
        out += enc_tag(1, 0) + enc_varint(ts & ((1 << 64) - 1))
    if type_ == "text":
        if body["text"]:
            out += enc_ld(2, body["text"].encode("utf-8"))
    elif type_ == "receipts":
        for r in body["receipts"]:
            e = b""
            if r["from_node"]:
                e += enc_tag(1, 5) + struct.pack("<I", r["from_node"])
            mid = int(r["msg_id"], 16)
            if mid:
                e += enc_tag(2, 1) + struct.pack("<Q", mid)
            out += enc_ld(2, e)
    elif type_ == "roster_announce":
        if body["uid"]:
            out += enc_ld(2, body["uid"].encode("utf-8"))
        if body["display_name"]:
            out += enc_ld(3, body["display_name"].encode("utf-8"))
        if body["node_num"]:
            out += enc_tag(4, 5) + struct.pack("<I", body["node_num"])
    return out


def check_body(type_, body):
    ts = body["sent_at_ms"]
    if not (0 <= ts < 1 << 42):
        return False
    if type_ == "text":
        n = len(body["text"].encode("utf-8"))
        return 1 <= n <= 180
    if type_ == "receipts":
        return 1 <= len(body["receipts"]) <= 10
    if type_ == "roster_announce":
        return (1 <= len(body["uid"].encode()) <= 64 and 1 <= len(body["display_name"].encode()) <= 32
                and body["node_num"] != 0)
    raise ValueError(type_)


def dec_body(type_, pt):
    fields = parse_fields(pt)
    if type_ == "text":
        d = take(fields, {1: (0, False), 2: (2, False)})
        return {"sent_at_ms": to_int64(d.get(1, 0)), "text": utf8(d.get(2, b""))}
    if type_ == "receipts":
        d = take(fields, {1: (0, False), 2: (2, True)})
        rs = []
        for e in d.get(2, []):
            rd = take(parse_fields(e), {1: (5, False), 2: (1, False)})
            rs.append({"from_node": struct.unpack("<I", rd.get(1, b"\0" * 4))[0],
                       "msg_id": "%016x" % struct.unpack("<Q", rd.get(2, b"\0" * 8))[0]})
        return {"sent_at_ms": to_int64(d.get(1, 0)), "receipts": rs}
    if type_ == "roster_announce":
        d = take(fields, {1: (0, False), 2: (2, False), 3: (2, False), 4: (5, False)})
        return {"sent_at_ms": to_int64(d.get(1, 0)), "uid": utf8(d.get(2, b"")),
                "display_name": utf8(d.get(3, b"")),
                "node_num": struct.unpack("<I", d.get(4, b"\0" * 4))[0]}


TYPES = {"text": 1, "receipts": 2, "roster_announce": 3}
TYPE_NAMES = {v: k for k, v in TYPES.items()}


class SpecError(Exception):
    def __init__(self, code, detail=""):
        super().__init__(code + (": " + detail if detail else ""))
        self.code = code


# ---------------------------------------------------------------- section 4/7
def aad(version, type_num, kid, from_node):
    return bytes([version, type_num]) + struct.pack(">II", kid, from_node)


def seal(crew_key, from_node, type_, body, nonce, *, return_parts=False):
    if not check_body(type_, body):
        raise SpecError("invalidBody")
    if len(nonce) != 12:
        raise SpecError("badNonceLength")
    ek, kid = derive(crew_key)
    pt = enc_body(type_, body)
    t = TYPES[type_]
    a = aad(1, t, kid, from_node)
    ct = AESGCM(ek).encrypt(nonce, pt, a)
    env = canonical_envelope(1, t, kid, nonce, ct)
    if len(env) > MAX_PAYLOAD:
        raise SpecError("payloadTooLarge")
    if return_parts:
        return dict(body_plaintext=pt, aad=a, ciphertext=ct, envelope=env)
    return env


def seal_raw_plaintext(crew_key, from_node, type_num, pt, nonce):
    """Encrypt an arbitrary plaintext (for adversarial bodies)."""
    ek, kid = derive(crew_key)
    ct = AESGCM(ek).encrypt(nonce, pt, aad(1, type_num, kid, from_node))
    return canonical_envelope(1, type_num, kid, nonce, ct), ct


def canonical_envelope(version, t, kid, nonce, ct):
    out = enc_tag(1, 0) + enc_varint(version) + enc_tag(2, 0) + enc_varint(t)
    if kid:
        out += enc_tag(3, 5) + struct.pack("<I", kid)
    out += enc_ld(4, nonce) + enc_ld(5, ct)
    return out


def open_(crew_key, from_node, env):
    try:
        fields = parse_fields(env)
        d = take(fields, {1: (0, False), 2: (0, False), 3: (5, False), 4: (2, False), 5: (2, False)})
    except Malformed as e:
        raise SpecError("malformed", str(e))
    version = d.get(1, 0)
    if version != 1:
        raise SpecError("unsupportedVersion")
    t = d.get(2, 0)
    if t not in (1, 2, 3):
        raise SpecError("unknownType")
    nonce = d.get(4, b"")
    if len(nonce) != 12:
        raise SpecError("badNonceLength")
    ek, kid = derive(crew_key)
    env_kid = struct.unpack("<I", d[3])[0] if 3 in d else 0
    if env_kid != kid:
        raise SpecError("keyIdMismatch")
    ct = d.get(5, b"")
    if len(ct) < 17:
        raise SpecError("ciphertextTooShort")
    try:
        pt = AESGCM(ek).decrypt(nonce, ct, aad(version, t, env_kid, from_node))
    except InvalidTag:
        raise SpecError("authFailed")
    tn = TYPE_NAMES[t]
    try:
        body = dec_body(tn, pt)
    except Malformed as e:
        raise SpecError("malformedBody", str(e))
    if not check_body(tn, body):
        raise SpecError("invalidBody")
    msg_id = "%016x" % int.from_bytes(nonce[:8], "big")
    return tn, msg_id, body, pt


# ---------------------------------------------------------------- section 8
UNRESERVED = set(b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
B64URL = set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
HEX = set("0123456789abcdefABCDEF")
PREFIX = "festymesh://join?"


def qr_encode(crew_key, name):
    nb = name.encode("utf-8")
    assert 1 <= len(nb) <= 32 and not any(c < 0x20 or c == 0x7F for c in nb)
    _, kid = derive(crew_key)
    k = base64.urlsafe_b64encode(crew_key).decode().rstrip("=")
    n = "".join(chr(c) if c in UNRESERVED else "%%%02X" % c for c in nb)
    return "%sv=1&id=%08x&k=%s&n=%s" % (PREFIX, kid, k, n)


def b64url_decode_strict(s):
    if not s or any(c not in B64URL for c in s):
        return None
    if len(s) % 4 == 1:
        return None
    pad = "=" * (-len(s) % 4)
    return base64.urlsafe_b64decode(s + pad)  # accepts non-zero trailing bits


def qr_decode(qr):
    if not qr.startswith(PREFIX):
        raise SpecError("badScheme")
    if "#" in qr:
        raise SpecError("malformed")
    params = {}
    for item in qr[len(PREFIX):].split("&"):
        if "=" not in item:
            raise SpecError("malformed")
        name, value = item.split("=", 1)  # first '=' splits (see ambiguity A-QR-1)
        if not name or name in params:
            raise SpecError("malformed")
        params[name] = value
    if not all(p in params for p in ("v", "id", "k", "n")):
        raise SpecError("missingField")
    if params["v"] != "1":
        raise SpecError("unsupportedVersion")
    key = b64url_decode_strict(params["k"])
    if key is None or len(key) != 32:
        raise SpecError("badKey")
    i = params["id"]
    if len(i) != 8 or any(c not in HEX for c in i):
        raise SpecError("malformed")
    _, kid = derive(key)
    if int(i, 16) != kid:
        raise SpecError("keyIdMismatch")
    raw = params["n"]
    out = bytearray()
    j = 0
    while j < len(raw):
        c = raw[j]
        if c == "%":
            h = raw[j + 1:j + 3]
            if len(h) != 2 or any(x not in HEX for x in h):
                raise SpecError("badName")
            out.append(int(h, 16))
            j += 3
        else:
            out += c.encode("utf-8")
            j += 1
    try:
        name = bytes(out).decode("utf-8", "strict")
    except UnicodeDecodeError:
        raise SpecError("badName")
    if not (1 <= len(out) <= 32) or any(ord(ch) < 0x20 or ord(ch) == 0x7F for ch in name):
        raise SpecError("badName")
    return key, kid, name


# ---------------------------------------------------------------- section 9
class Window:
    MAX_AGE = 86_400_000
    MAX_FUTURE = 600_000

    def __init__(self, capacity=4096):
        self.cap = capacity
        self.entries = {}  # (node, msg) -> (sent, seq)
        self.seq = 0

    def check(self, node, msg, sent, now):
        floor = now - self.MAX_AGE
        self.entries = {k: v for k, v in self.entries.items() if not v[0] < floor}
        if sent < floor:
            return "stale"
        if sent > now + self.MAX_FUTURE:
            return "future"
        if (node, msg) in self.entries:
            return "duplicate"
        self.seq += 1
        self.entries[(node, msg)] = (sent, self.seq)
        while len(self.entries) > self.cap:
            victim = min(self.entries, key=lambda k: self.entries[k])
            del self.entries[victim]
        return "accept"
