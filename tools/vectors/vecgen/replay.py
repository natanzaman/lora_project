"""Produces replay.json (spec 8: replay window scenarios), incl. review cases.
"""
from .common import *  # noqa: F401,F403


class Model:
    """Straight transcription of spec section 9, used only to cross-check my hand-written expectations."""

    def __init__(self, capacity):
        self.cap, self.entries, self.seq = capacity, {}, 0

    def check(self, from_node, msg_id, sent, now):
        for k in [k for k, (s, _) in self.entries.items() if s < now - MAX_AGE_MS]:
            del self.entries[k]
        if sent < now - MAX_AGE_MS:
            return "stale"
        if sent > now + MAX_FUTURE_MS:
            return "future"
        if (from_node, msg_id) in self.entries:
            return "duplicate"
        self.seq += 1
        self.entries[(from_node, msg_id)] = (sent, self.seq)
        while len(self.entries) > self.cap:
            victim = min(self.entries, key=lambda k: self.entries[k])
            del self.entries[victim]
        return "accept"


def gen_replay():
    scenarios = []

    def scenario(name, capacity, steps):
        """steps: (now, from_node, msg_id, sent, expect, expect_size), expectations written by hand."""
        m = Model(capacity)
        out = []
        for i, (now, fn, mid, sent, expect, size) in enumerate(steps):
            got = m.check(fn, mid, sent, now)
            assert got == expect, (name, i, got, expect)
            assert len(m.entries) == size, (name, i, len(m.entries), size)
            out.append({"now_ms": now, "from_node": fn, "msg_id": f"{mid:016x}", "sent_at_ms": sent, "expect": expect, "expect_size": size})
        scenarios.append({"name": name, "capacity": capacity, "steps": out})

    scenario("basic_accept_then_duplicate", 4096, [
        (NOW, 1, 100, NOW, "accept", 1),
        (NOW + 5, 1, 100, NOW, "duplicate", 1),
        (NOW + 6, 2, 100, NOW, "accept", 2),          # same msg_id, other sender
        (NOW + 7, 1, 101, NOW, "accept", 3),
        (NOW + 8, 1, 101, NOW + 3, "duplicate", 3),   # sent_at differs but identity is (from, msg_id)
        (NOW + 9, 2, 100, NOW, "duplicate", 3),
    ])
    scenario("freshness_boundaries", 4096, [
        (NOW, 1, 1, NOW - MAX_AGE_MS, "accept", 1),
        (NOW, 1, 2, NOW - MAX_AGE_MS - 1, "stale", 1),
        (NOW, 1, 3, NOW + MAX_FUTURE_MS, "accept", 2),
        (NOW, 1, 4, NOW + MAX_FUTURE_MS + 1, "future", 2),
        (NOW, 1, 5, 0, "stale", 2),
        (NOW, 1, 6, 1 << 30, "stale", 2),
    ])
    scenario("rejected_messages_are_not_remembered", 4096, [
        (NOW, 1, 7, NOW + MAX_FUTURE_MS + 1, "future", 0),
        (NOW + MAX_FUTURE_MS + 1, 1, 7, NOW + MAX_FUTURE_MS + 1, "accept", 1),  # now caught up: fine
    ])
    scenario("entries_expire_after_max_age", 4096, [
        (NOW, 1, 1, NOW, "accept", 1),
        (NOW + 1000, 1, 2, NOW + 1000, "accept", 2),
        (NOW + MAX_AGE_MS, 1, 1, NOW, "duplicate", 2),          # exactly max age: still remembered
        (NOW + MAX_AGE_MS + 1, 1, 1, NOW + MAX_AGE_MS + 1, "accept", 2),  # first entry expired, id reusable
        (NOW + MAX_AGE_MS + 1001, 1, 2, NOW + MAX_AGE_MS + 1001, "accept", 2),
    ])
    scenario("step1_runs_even_when_call_is_stale", 4096, [
        (NOW, 1, 1, NOW, "accept", 1),
        (NOW + MAX_AGE_MS + 1, 9, 9, NOW, "stale", 0),  # expiry happened, stale verdict, nothing stored
    ])
    scenario("step1_runs_even_when_call_is_future", 4096, [
        (NOW, 1, 1, NOW, "accept", 1),
        (NOW + MAX_AGE_MS + 1, 9, 9, NOW + MAX_AGE_MS + 1 + MAX_FUTURE_MS + 1, "future", 0),
    ])
    scenario("capacity_evicts_smallest_sent_at", 2, [
        (NOW, 1, 1, NOW - 300, "accept", 1),
        (NOW, 1, 2, NOW - 200, "accept", 2),
        (NOW, 1, 3, NOW - 100, "accept", 2),   # evicts msg 1 (oldest sent_at)
        (NOW, 1, 2, NOW - 200, "duplicate", 2),
        (NOW, 1, 3, NOW - 100, "duplicate", 2),
        (NOW, 1, 1, NOW - 300, "accept", 2),   # forgotten; inserted then evicted again as the oldest
        (NOW, 1, 1, NOW - 300, "accept", 2),   # still forgotten
    ])
    scenario("capacity_ties_evict_oldest_insertion", 2, [
        (NOW, 1, 1, NOW, "accept", 1),
        (NOW, 1, 2, NOW, "accept", 2),
        (NOW, 1, 3, NOW, "accept", 2),   # evicts 1 (same sent_at, earliest insertion)
        (NOW, 1, 2, NOW, "duplicate", 2),
        (NOW, 1, 3, NOW, "duplicate", 2),
        (NOW, 1, 1, NOW, "accept", 2),   # evicts 2 (earliest insertion among 2,3,1)
        (NOW, 1, 2, NOW, "accept", 2),   # evicts 3
        (NOW, 1, 1, NOW, "duplicate", 2),
    ])
    scenario("capacity_one", 1, [
        (NOW, 1, 1, NOW, "accept", 1),
        (NOW, 1, 1, NOW, "duplicate", 1),
        (NOW, 1, 2, NOW + 10, "accept", 1),   # newer wins the slot; 1 evicted
        (NOW, 1, 1, NOW, "accept", 1),        # 1 is older: inserted then evicted, 2 stays
        (NOW, 1, 2, NOW + 10, "duplicate", 1),
    ])
    scenario("extreme_ids", 4096, [
        (NOW, 0xFFFFFFFF, 0xFFFFFFFFFFFFFFFF, NOW, "accept", 1),
        (NOW, 0xFFFFFFFF, 0xFFFFFFFFFFFFFFFF, NOW, "duplicate", 1),
        (NOW, 0, 0, NOW, "accept", 2),
        (NOW, 0, 0, NOW, "duplicate", 2),
        (NOW, 0, 0x8000000000000000, NOW, "accept", 3),
    ])
    add_review_replay(scenario)
    assert_unique_names("replay", [scenarios])
    return {"format": 1, "max_age_ms": MAX_AGE_MS, "max_future_ms": MAX_FUTURE_MS, "scenarios": scenarios}



def add_review_replay(scenario):
    DAY, FUT, T0 = MAX_AGE_MS, MAX_FUTURE_MS, NOW
    scenario("replay_after_expiry_is_stale_not_accept", 4096, [
        (T0, 1, 1, T0, "accept", 1),
        (T0 + DAY, 1, 1, T0, "duplicate", 1),
        (T0 + DAY + 1, 1, 1, T0, "stale", 0),
    ])
    scenario("stale_beats_duplicate", 4096, [
        (T0, 1, 1, T0, "accept", 1),
        (T0, 1, 1, T0 - DAY - 1, "stale", 1),
        (T0, 1, 1, T0, "duplicate", 1),
    ])
    scenario("clock_backwards_future_beats_duplicate", 4096, [
        (T0, 1, 1, T0, "accept", 1),
        (T0 - FUT - 1, 1, 1, T0, "future", 1),
        (T0 - FUT, 1, 1, T0, "duplicate", 1),
        (T0 - 3 * DAY, 2, 2, T0 - 3 * DAY, "accept", 2),
    ])
    # accepted risk (spec 12): a forward clock jump empties the window
    scenario("clock_forward_jump_purges_then_replay_accepted", 4096, [
        (T0, 1, 1, T0, "accept", 1),
        (T0 + 2 * DAY, 2, 2, T0 + 2 * DAY, "accept", 1),
        (T0 + 60_000, 1, 1, T0, "accept", 2),
    ])
    scenario("duplicate_does_not_refresh_sent_at", 2, [
        (T0, 1, 1, T0 - 300, "accept", 1),
        (T0, 1, 2, T0 - 200, "accept", 2),
        (T0, 1, 1, T0 - 100, "duplicate", 2),
        (T0, 1, 3, T0 - 150, "accept", 2),
        (T0, 1, 2, T0 - 200, "duplicate", 2),
        (T0, 1, 1, T0 - 300, "accept", 2),
    ])
    scenario("duplicate_does_not_refresh_insertion_sequence", 2, [
        (T0, 1, 1, T0, "accept", 1),
        (T0, 1, 2, T0, "accept", 2),
        (T0, 1, 1, T0, "duplicate", 2),
        (T0, 1, 3, T0, "accept", 2),
        (T0, 1, 2, T0, "duplicate", 2),
        (T0, 1, 1, T0, "accept", 2),
    ])
    scenario("new_entry_tying_oldest_sent_at_evicts_older_insertion", 2, [
        (T0, 1, 1, T0 - 100, "accept", 1),
        (T0, 1, 2, T0, "accept", 2),
        (T0, 1, 3, T0 - 100, "accept", 2),
        (T0, 1, 3, T0 - 100, "duplicate", 2),
        (T0, 1, 2, T0, "duplicate", 2),
        (T0, 1, 1, T0 - 100, "accept", 2),
    ])
    scenario("now_near_epoch_no_unsigned_underflow", 4096, [
        (0, 1, 1, 0, "accept", 1),
        (0, 1, 2, FUT, "accept", 2),
        (0, 1, 3, FUT + 1, "future", 2),
        (1000, 1, 4, 0, "accept", 3),
        (DAY, 1, 5, 0, "accept", 4),
        (DAY + 1, 1, 6, 0, "stale", 1),
    ])
    scenario("same_msg_id_three_nodes_capacity_two", 2, [
        (T0, 1, 7, T0, "accept", 1),
        (T0, 2, 7, T0, "accept", 2),
        (T0, 3, 7, T0, "accept", 2),
        (T0, 2, 7, T0, "duplicate", 2),
        (T0, 1, 7, T0, "accept", 2),
    ])

