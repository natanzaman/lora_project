"""Produces crew_key.json (spec 2: key derivation, keyId, channel name).
"""
from .common import *  # noqa: F401,F403



def crew_case(name, k):
    psk, ek = channel_psk(k), envelope_key(k)
    assert len({k, psk, ek}) == 3, name
    return {
        "name": name,
        "crew_key": hx(k),
        "key_id": f"{key_id(k):08x}",
        "channel_psk": hx(psk),
        "envelope_key": hx(ek),
        "channel_name": f"fm{key_id(k):08x}",
    }


def gen_crew_key():
    cases = [crew_case(f"key{i}", k) for i, k in enumerate(KEYS, 1)]
    cases += [crew_case(f"random{i}", det(f"crewkey{i}", 32)) for i in range(5, 9)]
    cases.append(crew_case("key_id_zero", K0))
    cases.append(crew_case("key_id_two_leading_zero_bytes", KZ4))
    cases.append(crew_case("key_id_one_leading_zero_byte", KZ2))
    assert cases[-3]["channel_name"] == "fm00000000"
    return {"format": 1, "cases": cases}


