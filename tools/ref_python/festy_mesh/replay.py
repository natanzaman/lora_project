"""Replay and duplicate window (spec section 9)."""

from __future__ import annotations

import heapq

MAX_AGE_MS = 86_400_000
MAX_FUTURE_MS = 600_000
DEFAULT_CAPACITY = 4096


class ReplayWindow:
    """Bounded cache of seen (from_node, msg_id) pairs.

    Expiry and capacity eviction both remove the entry with the smallest
    (sent_at_ms, insertion sequence), so one min-heap mirrors the dict exactly
    and no lazy deletion is needed.
    """

    def __init__(self, capacity: int = DEFAULT_CAPACITY) -> None:
        self.capacity = capacity
        self._entries: dict[tuple[int, int], tuple[int, int]] = {}
        self._heap: list[tuple[int, int, tuple[int, int]]] = []
        self._seq = 0

    def __len__(self) -> int:
        return len(self._entries)

    def _pop_min(self) -> None:
        _, _, key = heapq.heappop(self._heap)
        del self._entries[key]

    def check(self, from_node: int, msg_id: int, sent_at_ms: int, now_ms: int) -> str:
        # 1. expire everything older than the max age (even if this call is rejected)
        oldest_ok = now_ms - MAX_AGE_MS
        while self._heap and self._heap[0][0] < oldest_ok:
            self._pop_min()
        # 2./3. freshness
        if sent_at_ms < oldest_ok:
            return "stale"
        if sent_at_ms > now_ms + MAX_FUTURE_MS:
            return "future"
        # 4. duplicate
        key = (from_node, msg_id)
        if key in self._entries:
            return "duplicate"
        # 5. insert, then evict smallest (sent_at_ms, seq) while over capacity
        self._seq += 1
        self._entries[key] = (sent_at_ms, self._seq)
        heapq.heappush(self._heap, (sent_at_ms, self._seq, key))
        while len(self._entries) > self.capacity:
            self._pop_min()
        return "accept"
