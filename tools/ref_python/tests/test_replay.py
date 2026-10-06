import unittest

from festy_mesh.replay import MAX_AGE_MS, MAX_FUTURE_MS, ReplayWindow

NOW = 1_800_000_000_000


class ReplayTests(unittest.TestCase):
    def test_constants(self) -> None:
        self.assertEqual(MAX_AGE_MS, 86_400_000)
        self.assertEqual(MAX_FUTURE_MS, 600_000)

    def test_accept_then_duplicate(self) -> None:
        w = ReplayWindow()
        self.assertEqual(w.check(1, 10, NOW, NOW), "accept")
        self.assertEqual(w.check(1, 10, NOW, NOW), "duplicate")
        self.assertEqual(len(w), 1)

    def test_same_msg_id_other_node_accepted(self) -> None:
        w = ReplayWindow()
        self.assertEqual(w.check(1, 10, NOW, NOW), "accept")
        self.assertEqual(w.check(2, 10, NOW, NOW), "accept")
        self.assertEqual(len(w), 2)

    def test_age_boundary(self) -> None:
        w = ReplayWindow()
        self.assertEqual(w.check(1, 1, NOW - MAX_AGE_MS, NOW), "accept")
        self.assertEqual(w.check(1, 2, NOW - MAX_AGE_MS - 1, NOW), "stale")
        self.assertEqual(len(w), 1)

    def test_future_boundary(self) -> None:
        w = ReplayWindow()
        self.assertEqual(w.check(1, 1, NOW + MAX_FUTURE_MS, NOW), "accept")
        self.assertEqual(w.check(1, 2, NOW + MAX_FUTURE_MS + 1, NOW), "future")
        self.assertEqual(len(w), 1)

    def test_rejected_do_not_insert(self) -> None:
        w = ReplayWindow()
        w.check(1, 1, NOW - MAX_AGE_MS - 1, NOW)
        w.check(1, 2, NOW + MAX_FUTURE_MS + 1, NOW)
        self.assertEqual(len(w), 0)

    def test_expiry_removes_entries(self) -> None:
        w = ReplayWindow()
        w.check(1, 1, NOW, NOW)
        w.check(1, 2, NOW + 5, NOW)
        self.assertEqual(len(w), 2)
        # entry 1 is exactly MAX_AGE old at this point: kept
        self.assertEqual(w.check(9, 9, NOW + MAX_AGE_MS, NOW + MAX_AGE_MS), "accept")
        self.assertEqual(len(w), 3)
        # one ms later entry 1 expires, entry 2 (5 ms newer) stays
        self.assertEqual(w.check(9, 8, NOW + MAX_AGE_MS + 1, NOW + MAX_AGE_MS + 1), "accept")
        self.assertEqual(len(w), 3)
        # after expiry the old pair is no longer a duplicate, but it is also stale now
        self.assertEqual(w.check(1, 1, NOW, NOW + MAX_AGE_MS + 1), "stale")

    def test_expiry_happens_even_when_rejected(self) -> None:
        w = ReplayWindow()
        w.check(1, 1, NOW, NOW)
        later = NOW + MAX_AGE_MS + 1
        self.assertEqual(w.check(2, 2, later + MAX_FUTURE_MS + 1, later), "future")
        self.assertEqual(len(w), 0)
        w.check(1, 3, NOW + 10, NOW + 10)
        self.assertEqual(w.check(5, 5, 0, later + 100), "stale")
        self.assertEqual(len(w), 0)

    def test_eviction_smallest_sent_at_first(self) -> None:
        w = ReplayWindow(capacity=2)
        self.assertEqual(w.check(1, 1, NOW + 30, NOW), "accept")
        self.assertEqual(w.check(1, 2, NOW + 10, NOW), "accept")
        self.assertEqual(w.check(1, 3, NOW + 20, NOW), "accept")  # evicts sent=+10
        self.assertEqual(len(w), 2)
        self.assertEqual(w.check(1, 1, NOW + 30, NOW), "duplicate")
        self.assertEqual(w.check(1, 3, NOW + 20, NOW), "duplicate")
        self.assertEqual(w.check(1, 2, NOW + 10, NOW), "accept")  # was evicted; re-inserted, evicts itself
        self.assertEqual(len(w), 2)
        self.assertEqual(w.check(1, 2, NOW + 10, NOW), "accept")  # ... so it is not remembered

    def test_eviction_ties_by_insertion_order(self) -> None:
        w = ReplayWindow(capacity=2)
        for mid in (1, 2, 3):
            self.assertEqual(w.check(1, mid, NOW, NOW), "accept")
        self.assertEqual(len(w), 2)
        self.assertEqual(w.check(1, 1, NOW, NOW), "accept")  # oldest insertion was evicted
        # re-inserting 1 evicted 2 (oldest remaining insertion); window holds {3, 1}
        self.assertEqual(w.check(1, 3, NOW, NOW), "duplicate")
        self.assertEqual(w.check(1, 2, NOW, NOW), "accept")

    def test_len_never_exceeds_capacity(self) -> None:
        w = ReplayWindow(capacity=5)
        for i in range(50):
            w.check(1, i, NOW + i, NOW)
            self.assertLessEqual(len(w), 5)
        self.assertEqual(len(w), 5)

    def test_default_capacity(self) -> None:
        w = ReplayWindow()
        for i in range(4096 + 10):
            w.check(1, i, NOW + i, NOW)
        self.assertEqual(len(w), 4096)


if __name__ == "__main__":
    unittest.main()
