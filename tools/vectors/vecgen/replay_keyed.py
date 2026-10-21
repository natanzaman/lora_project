"""Produces replay_keyed.json (spec 9 "Draft 10: one window, entries keyed by key"; spec 10 replay_keyed.json).

The window below is written from the spec text alone: one store for all keys, an entry's identity is
(role, keyId, fromNode, msgId), steps 1 to 5 of section 9 are otherwise unchanged and eviction (step 5)
runs over all entries together. Every expectation is written by hand in the scenario and cross-checked
against this model; a disagreement stops the run.
"""
from .common import *  # noqa: F401,F403


class KeyedModel:
    def __init__(self, capacity):
        self.cap, self.entries, self.seq = capacity, {}, 0

    def check(self, role, kid, from_node, msg_id, sent, now):
        for ident in [i for i, (s, _) in self.entries.items() if s < now - MAX_AGE_MS]:  # step 1
            del self.entries[ident]
        if sent < now - MAX_AGE_MS:  # step 2
            return "stale"
        if sent > now + MAX_FUTURE_MS:  # step 3
            return "future"
        ident = (role, kid, from_node, msg_id)
        if ident in self.entries:  # step 4: same identity only
            return "duplicate"
        self.seq += 1  # step 5
        self.entries[ident] = (sent, self.seq)
        while len(self.entries) > self.cap:
            victim = min(self.entries, key=lambda i: self.entries[i])  # smallest (sentAtMs, sequence), all keys together
            del self.entries[victim]
        return "accept"


KA, KB, KC = "a1b2c3d4", "0badf00d", "5e5e5e5e"  # three key ids (arbitrary, distinct)


def gen_replay_keyed():
    scenarios = []

    def scenario(name, capacity, steps):
        """steps: (now, role, key_id, from_node, msg_id, sent, expect, expect_size), expectations by hand."""
        m = KeyedModel(capacity)
        out = []
        for i, (now, role, kid, fn, mid, sent, expect, size) in enumerate(steps):
            assert role in ("crew", "personal") and len(kid) == 8
            got = m.check(role, kid, fn, mid, sent, now)
            assert got == expect, (name, i, got, expect)
            assert len(m.entries) == size, (name, i, len(m.entries), size)
            out.append({
                "now_ms": now, "role": role, "key_id": kid, "from_node": fn, "msg_id": f"{mid:016x}",
                "sent_at_ms": sent, "expect": expect, "expect_size": size,
            })
        scenarios.append({"name": name, "capacity": capacity, "steps": out})

    T0, DAY, FUT = NOW, MAX_AGE_MS, MAX_FUTURE_MS
    CR, PE = "crew", "personal"

    scenario("same_pair_under_two_keys_both_accept", 4096, [
        (T0, CR, KA, 1, 100, T0, "accept", 1),
        (T0 + 1, CR, KB, 1, 100, T0, "accept", 2),        # same (from, msgId), other key: another entry
        (T0 + 2, CR, KA, 1, 100, T0, "duplicate", 2),     # repeat under the first key
        (T0 + 3, CR, KB, 1, 100, T0, "duplicate", 2),
        (T0 + 4, CR, KA, 2, 100, T0, "accept", 3),        # other sender, same msgId
        (T0 + 5, CR, KC, 1, 100, T0, "accept", 4),
    ])
    scenario("role_distinguishes_same_key_id", 4096, [
        (T0, CR, KA, 1, 7, T0, "accept", 1),
        (T0, PE, KA, 1, 7, T0, "accept", 2),              # same keyId, other role: two entries
        (T0, PE, KA, 1, 7, T0, "duplicate", 2),
        (T0, CR, KA, 1, 7, T0, "duplicate", 2),
    ])
    scenario("preemption_attack_both_accept", 4096, [
        (T0, PE, KB, 5, 0x1122334455667788, T0, "accept", 1),          # a friend's personal key seals first
        (T0 + 10, CR, KA, 5, 0x1122334455667788, T0 - 5, "accept", 2),  # the crew envelope with the same pair
        (T0 + 20, CR, KA, 5, 0x1122334455667788, T0 - 5, "duplicate", 2),
        (T0 + 30, PE, KB, 5, 0x1122334455667788, T0, "duplicate", 2),
    ])
    scenario("eviction_across_keys_insertion_order", 2, [
        (T0, CR, KA, 1, 1, T0, "accept", 1),
        (T0, CR, KA, 1, 2, T0, "accept", 2),
        (T0, CR, KB, 1, 3, T0, "accept", 2),              # key B evicts key A's oldest entry (msg 1)
        (T0, CR, KA, 1, 2, T0, "duplicate", 2),
        (T0, CR, KB, 1, 3, T0, "duplicate", 2),
        (T0, CR, KA, 1, 1, T0, "accept", 2),              # A's replay is accepted again; evicts A msg 2 (earliest insertion)
        (T0, CR, KA, 1, 2, T0, "accept", 2),              # evicts B msg 3
        (T0, CR, KB, 1, 3, T0, "accept", 2),              # evicts A msg 1
        (T0, CR, KA, 1, 2, T0, "duplicate", 2),
        (T0, CR, KB, 1, 3, T0, "duplicate", 2),
    ])
    scenario("flood_by_other_key_evicts_oldest_sent_at", 3, [
        (T0, CR, KA, 1, 1, T0 - 1000, "accept", 1),       # key A's old entry
        (T0, CR, KB, 1, 1, T0, "accept", 2),
        (T0, CR, KB, 1, 2, T0, "accept", 3),
        (T0, CR, KB, 1, 3, T0, "accept", 3),              # evicts A's entry (smallest sentAtMs)
        (T0, CR, KA, 1, 1, T0 - 1000, "accept", 3),       # forgotten; inserted then evicted again as the oldest
        (T0, CR, KB, 1, 1, T0, "duplicate", 3),
        (T0, CR, KB, 1, 2, T0, "duplicate", 3),
        (T0, CR, KB, 1, 3, T0, "duplicate", 3),
    ])
    scenario("duplicate_does_not_refresh_across_keys", 2, [
        (T0, CR, KA, 1, 1, T0 - 300, "accept", 1),
        (T0, CR, KB, 1, 1, T0 - 200, "accept", 2),
        (T0, CR, KA, 1, 1, T0 - 100, "duplicate", 2),     # sentAtMs stays T0 - 300
        (T0, CR, KC, 1, 1, T0 - 150, "accept", 2),        # evicts A's entry, not B's
        (T0, CR, KB, 1, 1, T0 - 200, "duplicate", 2),
        (T0, CR, KC, 1, 1, T0 - 150, "duplicate", 2),
        (T0, CR, KA, 1, 1, T0 - 300, "accept", 2),        # forgotten; inserted then evicted as the oldest
    ])
    scenario("same_pair_three_keys_capacity_two", 2, [
        (T0, CR, KA, 7, 7, T0, "accept", 1),
        (T0, CR, KB, 7, 7, T0, "accept", 2),
        (T0, PE, KC, 7, 7, T0, "accept", 2),              # evicts the crew KA entry
        (T0, CR, KB, 7, 7, T0, "duplicate", 2),
        (T0, CR, KA, 7, 7, T0, "accept", 2),              # evicts the crew KB entry
        (T0, PE, KC, 7, 7, T0, "duplicate", 2),
    ])
    scenario("capacity_one_across_keys", 1, [
        (T0, CR, KA, 1, 1, T0, "accept", 1),
        (T0, CR, KB, 1, 1, T0 + 10, "accept", 1),         # newer wins the slot; A's entry evicted
        (T0, CR, KA, 1, 1, T0, "accept", 1),              # older: inserted then evicted, B's entry stays
        (T0, CR, KB, 1, 1, T0 + 10, "duplicate", 1),
    ])
    scenario("freshness_boundaries_under_keys", 4096, [
        (T0, CR, KA, 1, 1, T0 - DAY, "accept", 1),                # exactly MAX_AGE_MS old
        (T0, PE, KB, 1, 1, T0 - DAY, "accept", 2),
        (T0, CR, KA, 1, 2, T0 - DAY - 1, "stale", 2),
        (T0, PE, KB, 1, 2, T0 - DAY - 1, "stale", 2),
        (T0, CR, KA, 1, 3, T0 + FUT, "accept", 3),                # exactly MAX_FUTURE_MS ahead
        (T0, PE, KB, 1, 3, T0 + FUT, "accept", 4),
        (T0, CR, KA, 1, 4, T0 + FUT + 1, "future", 4),
        (T0, PE, KB, 1, 4, T0 + FUT + 1, "future", 4),
        (T0, CR, KA, 1, 1, T0 - DAY, "duplicate", 4),
        (T0, PE, KB, 1, 3, T0 + FUT, "duplicate", 4),
    ])
    scenario("rejected_under_one_key_not_remembered_for_any", 4096, [
        (T0, CR, KA, 1, 7, T0 + FUT + 1, "future", 0),
        (T0, CR, KB, 1, 7, T0 - DAY - 1, "stale", 0),
        (T0 + FUT + 1, CR, KA, 1, 7, T0 + FUT + 1, "accept", 1),  # caught up
        (T0 + FUT + 1, CR, KB, 1, 7, T0 + FUT + 1, "accept", 2),
    ])
    scenario("expiry_runs_over_all_keys", 4096, [
        (T0, CR, KA, 1, 1, T0, "accept", 1),
        (T0 + 1000, PE, KB, 1, 1, T0 + 1000, "accept", 2),
        (T0 + DAY, CR, KA, 1, 1, T0, "duplicate", 2),             # exactly max age: still remembered
        (T0 + DAY, PE, KB, 1, 1, T0 + 1000, "duplicate", 2),
        (T0 + DAY + 1, PE, KC, 9, 9, T0, "stale", 1),             # a stale call under a third key still expires KA's entry
        (T0 + DAY + 1, CR, KA, 1, 1, T0 + DAY + 1, "accept", 2),  # id reusable under A
        (T0 + DAY + 1001, PE, KB, 1, 1, T0 + DAY + 1001, "accept", 2),  # B's entry expired too
    ])
    scenario("extreme_ids_under_keys", 4096, [
        (T0, CR, "00000000", 0xFFFFFFFF, 0xFFFFFFFFFFFFFFFF, T0, "accept", 1),
        (T0, CR, "ffffffff", 0xFFFFFFFF, 0xFFFFFFFFFFFFFFFF, T0, "accept", 2),
        (T0, CR, "00000000", 0xFFFFFFFF, 0xFFFFFFFFFFFFFFFF, T0, "duplicate", 2),
        (T0, PE, "00000000", 0, 0, T0, "accept", 3),
        (T0, PE, "00000000", 0, 0, T0, "duplicate", 3),
        (T0, CR, "00000000", 0, 0, T0, "accept", 4),
    ])
    # a window holding one key's entries is exactly the Draft 9 window: these two mirror Draft 9 scenarios step for step
    scenario("single_key_mirrors_draft9_basic_accept_then_duplicate", 4096, [
        (NOW, CR, KA, 1, 100, NOW, "accept", 1),
        (NOW + 5, CR, KA, 1, 100, NOW, "duplicate", 1),
        (NOW + 6, CR, KA, 2, 100, NOW, "accept", 2),
        (NOW + 7, CR, KA, 1, 101, NOW, "accept", 3),
        (NOW + 8, CR, KA, 1, 101, NOW + 3, "duplicate", 3),
        (NOW + 9, CR, KA, 2, 100, NOW, "duplicate", 3),
    ])
    scenario("single_key_mirrors_draft9_capacity_evicts_smallest_sent_at", 2, [
        (NOW, PE, KB, 1, 1, NOW - 300, "accept", 1),
        (NOW, PE, KB, 1, 2, NOW - 200, "accept", 2),
        (NOW, PE, KB, 1, 3, NOW - 100, "accept", 2),
        (NOW, PE, KB, 1, 2, NOW - 200, "duplicate", 2),
        (NOW, PE, KB, 1, 3, NOW - 100, "duplicate", 2),
        (NOW, PE, KB, 1, 1, NOW - 300, "accept", 2),
        (NOW, PE, KB, 1, 1, NOW - 300, "accept", 2),
    ])
    assert_unique_names("replay_keyed", [scenarios])
    assert len(scenarios) >= 10
    return {"format": 1, "max_age_ms": MAX_AGE_MS, "max_future_ms": MAX_FUTURE_MS, "scenarios": scenarios}
