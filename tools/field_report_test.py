import io
import json
import os
import tempfile
import unittest

import field_report as fr

T0 = 1760360000000


def ev(seq, dt_s, kind, fields, launch="a1b2c3d4"):
    return json.dumps({"seq": seq, "wallMs": T0 + int(dt_s * 1000), "monoMs": seq,
                       "launch": launch, "level": "info", "area": "x",
                       "kind": {kind: fields}})


def ob(seq, dt, msg, state, attempt=0, failure=None):
    f = {"msgId": msg, "bytes": 12, "state": state, "attempt": attempt}
    if failure:
        f["failure"] = failure
    return ev(seq, dt, "outbound", f)


EXPORT_HDR = '{"export":{"format":"meshkit-diagnostics-1","source":"rolling","launches":["a1b2c3d4"]}}'
INCIDENT_HDR = '{"incident":{"wallMs":1760360000000,"trigger":"link_down","events":40,"complete":true}}'


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.n = 0

    def write(self, lines):
        self.n += 1
        p = os.path.join(self.tmp.name, "f%d.jsonl" % self.n)
        with open(p, "w") as fh:
            fh.write("\n".join(lines) + "\n")
        return p

    def run_report(self, paths, *extra):
        out = io.StringIO()
        args = list(paths) + ["--json"] + list(extra)
        self.assertEqual(fr.main(args, out), 0)
        return json.loads(out.getvalue())


class TestLoading(Base):
    def test_headers_skipped_and_dedupe(self):
        a = self.write([EXPORT_HDR, ob(1, 0, "m1", "queued"), ob(2, 1, "m1", "delivered")])
        b = self.write([INCIDENT_HDR, ob(2, 1, "m1", "delivered"), ob(3, 2, "m2", "queued")])
        r = self.run_report([a, b])
        self.assertEqual(r["eventsUsed"], 3)
        self.assertEqual(r["duplicatesDropped"], 1)
        self.assertEqual(r["skippedLines"], 0)
        self.assertEqual(r["launches"], ["a1b2c3d4"])

    def test_bad_line_and_unknown_kind_counted(self):
        p = self.write(["{not json", ev(1, 0, "mystery", {"a": 1}), ob(2, 1, "m1", "queued")])
        r = self.run_report([p])
        self.assertEqual(r["skippedLines"], 2)
        self.assertEqual(r["eventsUsed"], 1)


class TestRobustness(Base):
    def test_ignored_kinds_not_skipped(self):
        p = self.write([ev(1, 0, "scenePhase", {"phase": "active"}), ev(2, 1, "logsShared", {}),
                        ev(3, 2, "mystery", {}), "{bad", ob(4, 3, "m1", "queued")])
        r = self.run_report([p])
        self.assertEqual(r["ignoredLines"], 2)
        self.assertEqual(r["skippedLines"], 2)
        self.assertEqual(r["eventsUsed"], 1)
        out = io.StringIO()
        fr.main([p], out)
        self.assertIn("ignored lines (kinds not used here): 2", out.getvalue())

    def test_event_kinds_are_ignored_not_skipped(self):
        p = self.write([ev(1, 0, "outboundEvent", {"msgId": "e" * 16, "kind": 3, "state": "queued", "attempt": 0}),
                        ev(2, 1, "incomingEvent", {"from": "cefe", "msgId": "f" * 16, "kind": 6}),
                        ob(3, 2, "m1", "queued")])
        r = self.run_report([p])
        self.assertEqual(r["ignoredLines"], 2)
        self.assertEqual(r["skippedLines"], 0)
        self.assertEqual(r["eventsUsed"], 1)

    def test_bad_seq_types_skipped(self):
        raw = lambda seq, dt, kind, f, launch="a": json.dumps(
            {"seq": seq, "wallMs": T0 + dt, "launch": launch, "kind": {kind: f}})
        p = self.write([raw([1], 0, "txQueue", {"free": 1}), raw("x", 5, "txQueue", {"free": 2}),
                        raw(2, 5, "txQueue", {"free": 3}), raw(True, 6, "txQueue", {"free": 4})])
        r = self.run_report([p])
        self.assertEqual(r["skippedLines"], 3)
        self.assertEqual(r["eventsUsed"], 1)

    def test_missing_launch_or_seq_skipped_not_merged(self):
        a = json.dumps({"wallMs": T0, "kind": {"txQueue": {"free": 0, "maxLen": 32}}})
        b = json.dumps({"wallMs": T0 + 1, "seq": 1, "kind": {"txQueue": {"free": 5}}})
        c = json.dumps({"wallMs": T0 + 2, "launch": "a", "kind": {"txQueue": {"free": 6}}})
        r = self.run_report([self.write([a, b, c, a])])
        self.assertEqual(r["skippedLines"], 4)
        self.assertEqual(r["duplicatesDropped"], 0)
        self.assertEqual(r["eventsUsed"], 0)

    def test_unhashable_msgid_and_outcome(self):
        p = self.write([ev(1, 0, "packetResult", {"packetId": 1, "outcome": {"x": 1}}),
                        ev(2, 1, "outbound", {"msgId": ["m"], "state": "queued"}),
                        ev(3, 2, "packetResult", {"packetId": 2, "outcome": "packet.failed.5"})])
        r = self.run_report([p])
        self.assertEqual(r["packets"]["maxRetransmit"], 1)
        self.assertEqual(r["packets"]["otherNonProgress"], {})
        self.assertEqual(r["phoneTexts"]["sent"], 0)
        self.assertEqual(r["skippedLines"], 0)


class TestAnalysis(Base):
    def test_latency_retries_failures(self):
        lines = [
            ob(1, 0, "m1", "queued"), ob(2, 2, "m1", "heardOnMesh", 1), ob(3, 4, "m1", "delivered", 1),
            ob(4, 10, "m2", "queued"), ob(5, 16, "m2", "delivered", 3),  # no heard line
            ob(6, 20, "m3", "queued"), ob(7, 30, "m3", "failed", 2, "no_ack"),  # never delivered
            ob(8, 40, "m4", "queued"), ob(9, 41, "m4", "heardOnMesh", 1),
        ]
        t = self.run_report([self.write(lines)])["phoneTexts"]
        self.assertEqual(t["sent"], 4)
        self.assertEqual(t["heard"], 3)
        self.assertEqual(t["delivered"], 2)
        self.assertAlmostEqual(t["heardShare"], 0.75)
        self.assertAlmostEqual(t["deliveredShare"], 0.5)
        # heard times: 2, 6, 1 -> sorted 1,2,6 ; nearest rank median = 2, p90 = 6
        self.assertEqual(t["toHeardSec"]["median"], 2.0)
        self.assertEqual(t["toHeardSec"]["p90"], 6.0)
        self.assertEqual(t["toHeardSec"]["max"], 6.0)
        # delivered times: 4, 6
        self.assertEqual(t["toDeliveredSec"]["median"], 4.0)
        self.assertEqual(t["toDeliveredSec"]["max"], 6.0)
        self.assertEqual(t["appRetries"], 0 + 2 + 1 + 0)
        self.assertEqual(t["failedByCode"], {"no_ack": 1})

    def test_percentile_nearest_rank(self):
        v = list(range(1, 11))
        self.assertEqual(fr.percentile(v, 50), 5)
        self.assertEqual(fr.percentile(v, 90), 9)
        self.assertEqual(fr.percentile(v, 95), 10)
        self.assertIsNone(fr.percentile([], 50))

    def test_max_retransmit_and_other_outcomes(self):
        lines = [
            ev(1, 0, "packetResult", {"packetId": 1, "outcome": "packet.failed.5"}),
            ev(2, 1, "packetResult", {"packetId": 2, "outcome": "packet.failed.5"}),
            ev(3, 2, "packetResult", {"packetId": 3, "outcome": "packet.rejected.7"}),
            ev(4, 3, "packetResult", {"packetId": 4, "outcome": "packet.heard_on_mesh"}),
            ev(5, 4, "packetResult", {"packetId": 5, "outcome": "packet.handed_to_node"}),
        ]
        p = self.run_report([self.write(lines)])["packets"]
        self.assertEqual(p["maxRetransmit"], 2)
        self.assertEqual(p["otherNonProgress"], {"packet.rejected.7": 1})

    def test_txqueue_lowest_from_lowest_field(self):
        lines = [
            ev(1, 0, "txQueue", {"free": 20, "maxLen": 32}),
            ev(2, 5, "txQueue", {"free": 15, "maxLen": 32, "lowest": 3}),
            ev(3, 9, "txQueue", {"free": 10, "maxLen": 32, "lowest": 8}),
        ]
        q = self.run_report([self.write(lines)])["txQueue"]
        self.assertEqual(q["lowestFree"], 3)
        self.assertEqual(q["lowestAtMs"], T0 + 5000)
        self.assertEqual(q["maxLen"], 32)
        self.assertEqual(q["lines"], 3)

    def test_hops_histogram_and_snr(self):
        lines = [
            ev(1, 0, "packetHeard", {"from": "cefe", "port": "crew", "hops": 0, "snr": 5.0, "rssi": -90}),
            ev(2, 1, "packetHeard", {"from": "cefe", "port": "text", "hops": 2, "snr": 3.0, "rssi": -100}),
            ev(3, 2, "packetHeard", {"from": "beef", "port": "crew"}),
            ev(4, 3, "packetHeard", {"from": "beef", "port": "other", "hops": 5, "snr": -1.5}),
            ev(5, 4, "incomingText", {"from": "cefe", "msgId": "0" * 16, "bytes": 3, "isReply": False, "hops": 1}),
            ev(6, 5, "packetHeard", {"from": "cefe", "port": "text", "hops": 1}),  # the same text's packet
        ]
        k = self.run_report([self.write(lines)])["linkQuality"]
        self.assertEqual(k["hopsAll"], {"0": 1, "1": 1, "2": 1, "3+": 1, "unknown": 1})  # incomingText not counted
        self.assertEqual(k["hopsCrew"], {"0": 1, "1": 0, "2": 0, "3+": 0, "unknown": 1})
        self.assertEqual(k["snr"]["min"], -1.5)
        self.assertEqual(k["snr"]["max"], 5.0)
        self.assertEqual(k["perNode"]["cefe"]["rssi"]["min"], -100)
        self.assertEqual(k["perNode"]["beef"]["snr"]["n"], 1)

    def test_node_battery_ignores_101(self):
        lines = [
            ev(1, 0, "nodeStats", {"node": "cefe", "battery": 101}),
            ev(2, 0, "nodeStats", {"node": "cefe", "battery": 90}),
            ev(3, 3600, "nodeStats", {"node": "cefe", "battery": 101}),
            ev(4, 7200, "nodeStats", {"node": "cefe", "battery": 80}),
            ev(5, 0, "nodeStats", {"node": "beef", "battery": 50}),
        ]
        b = self.run_report([self.write(lines)])["battery"]["nodes"]
        self.assertEqual(b["cefe"]["first"], 90)
        self.assertEqual(b["cefe"]["last"], 80)
        self.assertAlmostEqual(b["cefe"]["ratePerHour"], -5.0)
        self.assertIsNone(b["beef"]["ratePerHour"])

    def test_phone_battery_skips_charging(self):
        lines = [
            ev(1, 0, "phoneBattery", {"level": 100, "charging": False}),
            ev(2, 3600, "phoneBattery", {"level": 90, "charging": False}),   # -10 over 1h
            ev(3, 7200, "phoneBattery", {"level": 95, "charging": True}),    # touches charging: skipped
            ev(4, 10800, "phoneBattery", {"level": 99, "charging": True}),   # charging: skipped
            ev(5, 14400, "phoneBattery", {"level": 90, "charging": False}),  # skipped (prev charging)
            ev(6, 18000, "phoneBattery", {"level": 86, "charging": False}),  # -4 over 1h
        ]
        b = self.run_report([self.write(lines)])["battery"]
        self.assertAlmostEqual(b["phoneRatePerHour"], -7.0)

    def test_phone_battery_not_paired_across_launches(self):
        h = 3600
        lines = [
            ev(1, 0, "phoneBattery", {"level": 90, "charging": False}, "a"),
            ev(2, h, "phoneBattery", {"level": 80, "charging": False}, "a"),
            ev(1, 11 * h, "phoneBattery", {"level": 100, "charging": False}, "b"),
            ev(2, 12 * h, "phoneBattery", {"level": 90, "charging": False}, "b"),
        ]
        b = self.run_report([self.write(lines)])["battery"]
        self.assertAlmostEqual(b["phoneRatePerHour"], -10.0)
        self.assertAlmostEqual(b["phoneDischargeHours"], 2.0)

    def test_position_accuracy(self):
        lines = [ev(i, i, "positionAccuracy",
                    {"node": "cefe", "distanceM": d, "phoneAccuracyM": 5 + i, "nodeFixAgeSec": 1})
                 for i, d in enumerate([10, 20, 30, 40, 50, 60, 70, 80, 90, 100], start=1)]
        v = self.run_report([self.write(lines)])["positionAccuracy"]["cefe"]
        self.assertEqual(v["count"], 10)
        self.assertEqual(v["distanceMedianM"], 50)
        self.assertEqual(v["distanceP95M"], 100)
        self.assertEqual(v["phoneAccuracyMedianM"], 10)

    def test_link_session(self):
        st = lambda s, t, state: ev(s, t, "sessionState", {"state": state})
        lines = [st(1, 0, "connecting"), st(2, 5, "ready"), st(3, 10, "waitingToReconnect"),
                 st(4, 14, "connecting"), st(5, 20, "ready")]
        s = self.run_report([self.write(lines)])["link"]
        self.assertEqual(s["waitingToReconnect"], 1)
        self.assertEqual(s["notReadySec"], 10.0)

    def test_not_ready_not_measured_across_launches(self):
        st = lambda s, t, state, l: ev(s, t, "sessionState", {"state": state}, l)
        lines = [st(1, 0, "ready", "a"), st(2, 10, "stopped", "a"),
                 st(1, 36010, "connecting", "b"), st(2, 36020, "ready", "b")]
        s = self.run_report([self.write(lines)])["link"]
        self.assertEqual(s["notReadySec"], 10.0)  # 0 s in "a" (closed at its last event) + 10 s in "b"


class TestWindowAndCli(Base):
    def test_since_until_bounds(self):
        p = self.write([ob(1, 0, "m1", "queued"), ob(2, 1, "m2", "queued"), ob(3, 2, "m3", "queued")])
        r = self.run_report([p], "--since", str(T0 + 1000), "--until", str(T0 + 2000))
        self.assertEqual(r["eventsUsed"], 1)  # start inclusive, end exclusive
        self.assertEqual(r["phoneTexts"]["sent"], 1)

    def test_iso_time_parse(self):
        self.assertEqual(fr.parse_time("2026-10-20T14:05:30+02:00"), 1792497930000)
        self.assertEqual(fr.parse_time("123"), 123)

    def test_meshctl_null_delivered(self):
        log = self.write([ob(1, 0, "m1", "queued")])
        lines = [
            '{"i":1,"n":2,"msgId":"a","bytes":4,"sentMs":1000,"heardMs":3000,"deliveredMs":5000,"state":"delivered","attempts":1,"failure":null}',
            '{"i":2,"n":2,"msgId":"b","bytes":4,"sentMs":2000,"heardMs":null,"deliveredMs":null,"state":"failed","attempts":3,"failure":"x"}',
            '{"summary":{"n":2,"delivered":1,"failed":1,"pending":0}}',
            '{"event":"watch"}',
        ]
        m = self.write(lines)
        r = self.run_report([log], "--meshctl", m)["meshctl"][0]
        self.assertEqual(r["texts"], 2)
        self.assertEqual(r["attempts"], 4)
        self.assertEqual(r["toDeliveredSec"]["n"], 1)
        self.assertEqual(r["toDeliveredSec"]["median"], 4.0)
        self.assertEqual(r["toHeardSec"]["n"], 1)
        self.assertEqual(r["summary"]["failed"], 1)

    def test_text_report_and_empty(self):
        p = self.write([ob(1, 0, "m1", "queued"), ob(2, 3, "m1", "delivered", 1)])
        out = io.StringIO()
        self.assertEqual(fr.main([p], out), 0)
        self.assertIn("1. Phone texts", out.getvalue())
        self.assertIn("sent: 1", out.getvalue())
        out = io.StringIO()
        self.assertEqual(fr.main([p, "--since", str(T0 + 10**9)], out), 0)
        self.assertIn("No events matched", out.getvalue())
        self.assertIn("n/a", out.getvalue())

    def test_missing_file_exit_2(self):
        with self.assertRaises(SystemExit) as cm:
            fr.main([os.path.join(self.tmp.name, "nope.jsonl")], io.StringIO())
        self.assertEqual(cm.exception.code, 2)

    def test_bad_time_exit_2(self):
        p = self.write([ob(1, 0, "m1", "queued")])
        with self.assertRaises(SystemExit) as cm:
            fr.main([p, "--since", "garbage"], io.StringIO())
        self.assertEqual(cm.exception.code, 2)


def rc(seq, dt, direction, receipts, reads, packet_id=None, ids=None, read_ids=None, repeat=None):
    f = {"direction": direction, "node": "!aa", "receipts": receipts, "reads": reads}
    if packet_id is not None:
        f["packetId"] = packet_id
    if ids is not None:
        f["receiptIds"] = ids
    if read_ids is not None:
        f["readIds"] = read_ids
    if repeat is not None:
        f["isRepeat"] = repeat
    return ev(seq, dt, "receiptsEnvelope", f)


class TestReceipts(Base):
    def test_receipts_section_counts(self):
        p = self.write([
            ob(1, 0, "m1", "queued"), ob(2, 1, "m1", "handedToNode", 1), ob(3, 5, "m1", "delivered", 1),
            ob(4, 0, "m2", "queued"), ob(5, 2, "m2", "failed", 1, "x"),
            rc(6, 6, "sent", 2, 1, 11, ["0000000000000001"], [], False),
            rc(7, 7, "sent", 2, 1, 11, ["0000000000000001"], [], True),
            rc(8, 8, "received", 1, 0, 12, ["0000000000000002"]),
            ev(9, 9, "receiptsRequeued", {"packetId": 13, "receipts": 3, "reads": 2}),
            ev(10, 10, "sessionNote", {"code": "queue_probe"}),
            ev(11, 11, "sessionNote", {"code": "link_down"}),
        ])
        r = self.run_report([p])["receipts"]
        self.assertEqual(r["sent"], {"envelopes": 2, "receipts": 4, "reads": 2, "repeats": 1})
        self.assertEqual(r["received"], {"envelopes": 1, "receipts": 1, "reads": 0, "repeats": 0})
        self.assertEqual(r["requeued"], {"envelopes": 1, "entries": 5})
        self.assertEqual(r["queueProbes"], 1)
        self.assertEqual(r["texts"]["delivered"], 1)
        self.assertEqual(r["texts"]["failed"], 1)
        self.assertEqual(r["texts"]["handedToDeliveredSec"]["median"], 4.0)
        self.assertTrue(r["hasIds"])

    def test_old_log_without_ids(self):
        p = self.write([rc(1, 0, "sent", 1, 0), ob(2, 0, "m1", "queued")])
        r = self.run_report([p])
        self.assertFalse(r["receipts"]["hasIds"])
        self.assertEqual(r["receipts"]["sent"]["envelopes"], 1)
        out = io.StringIO()
        self.assertEqual(fr.main([p], out), 0)
        self.assertIn("no receipt ids in this log", out.getvalue())

    def test_no_receipt_events_still_reports(self):
        p = self.write([ob(1, 0, "m1", "queued")])
        out = io.StringIO()
        self.assertEqual(fr.main([p], out), 0)
        self.assertIn("Receipts", out.getvalue())
        self.assertIn("no receipt ids in this log", out.getvalue())

    def test_join_heard_and_applied(self):
        p = self.write([rc(i, i, "sent", 1, 0, pid, ["00000000000000%02d" % i])
                        for i, pid in enumerate([101, 102, 103], start=1)]
                       + [rc(9, 9, "sent", 1, 0, None)])
        pk = self.write([
            '{"t":1,"event":"packet","port":"crew","id":101,"from":"!bb","payloadBytes":40}',
            '{"t":2,"event":"packet","port":"crew","id":102,"from":"!bb","payloadBytes":40}',
            "not json",
        ])
        m = self.write(['{"t":3,"event":"receiptsReceived","from":"!bb","packetId":101,"receipts":1,"reads":0}',
                        '{"t":4,"event":"receiptEnvelope","direction":"sent","packetId":103,"receipts":[],"reads":[]}'])
        j = self.run_report([p], "--meshctl", m, "--meshctl-packets", pk)["receiptJoin"]
        self.assertEqual((j["sent"], j["heard"], j["applied"]), (3, 2, 1))
        self.assertEqual(j["neverHeard"], 1)
        self.assertEqual(j["neverHeardIds"], [103])

    def test_join_applied_ignores_raw_envelopes_so_a_replay_is_not_counted(self):
        # meshctl saw envelope 101 twice (the second a replay its engine dropped): one receiptsReceived
        # line, two raw receiptEnvelope lines. Only the applied line counts.
        p = self.write([rc(i, i, "sent", 1, 0, pid, ["00000000000000%02d" % i])
                        for i, pid in enumerate([101, 102], start=1)])
        pk = self.write(['{"event":"packet","id":101}', '{"event":"packet","id":102}'])
        m = self.write([
            '{"t":1,"event":"receiptEnvelope","direction":"received","packetId":101,"receipts":["a"],"reads":[]}',
            '{"t":1,"event":"receiptsReceived","from":"!bb","packetId":101,"receipts":1,"reads":0}',
            '{"t":2,"event":"receiptEnvelope","direction":"received","packetId":102,"receipts":["a"],"reads":[]}',
        ])
        j = self.run_report([p], "--meshctl", m, "--meshctl-packets", pk)["receiptJoin"]
        self.assertEqual(j["applied"], 1)

    def test_join_applied_also_read_from_the_packets_file(self):
        p = self.write([rc(1, 1, "sent", 1, 0, 101, ["0000000000000001"])])
        pk = self.write(['{"event":"packet","id":101}',
                         '{"t":3,"event":"receiptsReceived","from":"!bb","packetId":101,"receipts":1,"reads":0}'])
        j = self.run_report([p], "--meshctl-packets", pk)["receiptJoin"]
        self.assertEqual(j["applied"], 1)

    def test_join_applied_na_without_receiptsreceived_lines(self):
        p = self.write([rc(1, 1, "sent", 1, 0, 101, ["0000000000000001"])])
        pk = self.write(['{"event":"packet","id":101}'])
        raw = self.write(['{"t":1,"event":"receiptEnvelope","direction":"received","packetId":101,"receipts":[],"reads":[]}',
                          '{"t":2,"event":"receiptsReceived","from":"!bb","receipts":1,"reads":0}'])
        for extra in ([], ["--meshctl", raw]):
            j = self.run_report([p], *extra, "--meshctl-packets", pk)["receiptJoin"]
            self.assertIsNone(j["applied"])
        out = io.StringIO()
        self.assertEqual(fr.main([p, "--meshctl-packets", pk], out), 0)
        self.assertIn("applied n/a (no meshctl receiptsReceived lines given)", out.getvalue())
        self.assertNotIn("applied 0", out.getvalue())

    def test_join_lists_at_most_20_and_text(self):
        p = self.write([rc(i, i, "sent", 1, 0, 1000 + i) for i in range(1, 31)])
        pk = self.write(['{"event":"packet","id":1}'])
        j = self.run_report([p], "--meshctl-packets", pk)["receiptJoin"]
        self.assertEqual(j["neverHeard"], 30)
        self.assertEqual(len(j["neverHeardIds"]), 20)
        out = io.StringIO()
        self.assertEqual(fr.main([p, "--meshctl-packets", pk], out), 0)
        self.assertIn("never heard 30", out.getvalue())

    def test_join_absent_without_option(self):
        p = self.write([rc(1, 0, "sent", 1, 0, 5)])
        self.assertIsNone(self.run_report([p])["receiptJoin"])

    def test_help_lists_option(self):
        out = io.StringIO()
        with self.assertRaises(SystemExit):
            import contextlib
            with contextlib.redirect_stdout(out):
                fr.main(["--help"], out)
        self.assertIn("--meshctl-packets", out.getvalue())


if __name__ == "__main__":
    unittest.main()
