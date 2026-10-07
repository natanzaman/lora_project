import hashlib, sys
sys.path.insert(0, '.')
from mk import hkdf
found = {}
for i in range(2_000_000):
    key = hashlib.sha256(b"proposal-crew-key-%d" % i).digest()
    kid = int.from_bytes(hkdf(key, b"festy-mesh/v1/key-id", 4), "big")
    if kid < 1 << 16 and "0000" not in found:
        found["0000"] = (i, key.hex(), "%08x" % kid)
    elif (1 << 16) <= kid < 1 << 24 and "00" not in found:
        found["00"] = (i, key.hex(), "%08x" % kid)
    if len(found) == 2:
        break
print(found)
