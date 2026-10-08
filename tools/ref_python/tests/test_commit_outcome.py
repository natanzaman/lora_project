"""Spec 13.4, "The commit": delivered, failed or unknown from the answer and the link loss."""

import unittest

from festy_mesh import node_config as nc


def ans(at_ms: int, res: int = 0) -> dict:
    return {"at_ms": at_ms, "res": res}


class CommitOutcomeTests(unittest.TestCase):
    def test_answer_window_boundaries(self) -> None:
        for at, expected in ((0, "delivered"), (1, "delivered"), (9999, "delivered"), (10000, "delivered"),
                              (10001, "unknown"), (600000, "unknown")):
            self.assertEqual(nc.commit_outcome(ans(at), None), expected, at)

    def test_non_zero_res_is_failed_in_the_same_window(self) -> None:
        for res in (1, 3, 7, -1, 255):
            self.assertEqual(nc.commit_outcome(ans(5000, res), None), "failed", res)
            self.assertEqual(nc.commit_outcome(ans(10000, res), None), "failed", res)
            self.assertEqual(nc.commit_outcome(ans(10001, res), None), "unknown", res)

    def test_no_answer_is_unknown(self) -> None:
        for lost in (None, 0, 300, 10000, 20000):
            self.assertEqual(nc.commit_outcome(None, lost), "unknown", lost)

    def test_the_loss_ends_the_wait(self) -> None:
        self.assertEqual(nc.commit_outcome(ans(4000), 4000), "delivered")  # same time counts
        self.assertEqual(nc.commit_outcome(ans(4001), 4000), "unknown")
        self.assertEqual(nc.commit_outcome(ans(3000), 3500), "delivered")
        self.assertEqual(nc.commit_outcome(ans(3000, 1), 2999), "unknown")
        self.assertEqual(nc.commit_outcome(ans(3000, 1), 3000), "failed")
        self.assertEqual(nc.commit_outcome(ans(0), 0), "delivered")
        self.assertEqual(nc.commit_outcome(ans(1), 0), "unknown")

    def test_the_ten_second_limit_wins_over_a_later_loss(self) -> None:
        self.assertEqual(nc.commit_outcome(ans(10000), 10000), "delivered")
        self.assertEqual(nc.commit_outcome(ans(10000), 9999), "unknown")
        self.assertEqual(nc.commit_outcome(ans(10001), 20000), "unknown")
        self.assertEqual(nc.commit_outcome(ans(5000), 30000), "delivered")

    def test_invalid_input_is_rejected(self) -> None:
        bad_answers = ({"at_ms": 1}, {"res": 0}, {"at_ms": 1, "res": 0, "x": 1}, {"at_ms": -1, "res": 0},
                       {"at_ms": 1.5, "res": 0}, {"at_ms": True, "res": 0}, {"at_ms": 1, "res": "0"},
                       {"at_ms": 1, "res": None}, {"at_ms": 1, "res": False}, [1, 0], 5)
        for answer in bad_answers:
            with self.assertRaises(ValueError, msg=answer):
                nc.commit_outcome(answer, None)
        for lost in (-1, 1.0, True, "5"):
            with self.assertRaises(ValueError, msg=lost):
                nc.commit_outcome(ans(1), lost)
            with self.assertRaises(ValueError, msg=lost):
                nc.commit_outcome(None, lost)

    def test_does_not_mutate_its_input(self) -> None:
        answer = ans(100, 3)
        nc.commit_outcome(answer, 200)
        self.assertEqual(answer, {"at_ms": 100, "res": 3})


if __name__ == "__main__":
    unittest.main()
