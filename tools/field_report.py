#!/usr/bin/env python3
"""Summarise MeshKit field-test diagnostic logs (and meshctl send-text --json output).

Standard library only. Prints no message bodies: only the numeric fields listed
in docs/briefs/phase4a-D.md.
"""
import argparse
import json
import math
import sys
from datetime import datetime

KNOWN_KINDS = {
    "outbound", "packetResult", "incomingText", "packetHeard", "nodeStats",
    "txQueue", "phoneBattery", "positionAccuracy", "sessionState",
    "receiptsEnvelope", "receiptsRequeued", "sessionNote",
}
# Every kind name the app can write (DiagnosticEvent.swift). A well-formed line of a
# kind the report does not use counts as "ignored", not "skipped".
APP_KINDS = KNOWN_KINDS | {
    "appLaunch", "scenePhase", "bluetoothState", "locationPermission", "logsShared",
    "logsDeleted", "manualSnapshot", "rollingLogPaused", "leftCrew", "handshakeComplete",
    "nodesReloaded", "sessionNoteDuringRestart", "senderAvailability",
    "pairingStarted", "pairingFailed", "rosterAnnounce",
    "droppedEnvelope", "memberHeard", "positionReceived", "setupStarted", "setupResult",
    "guardRemoved", "guardNotConfiguredForCrew", "guardFailed", "executorStatus",
    "setupSkipped", "expectedNodeRestart", "sosStarted", "sosSent", "sosCancelled",
    "storageFailure", "error", "outboundEvent", "incomingEvent",
}
HEARD_STATES = ("heardOnMesh", "delivered")
PROGRESS_OUTCOMES = ("packet.handed_to_node", "packet.heard_on_mesh")
MAX_RETRANSMIT = "packet.failed.5"


# ---------------------------------------------------------------- statistics

def percentile(values, p):
    """Nearest-rank percentile: sorted values, rank = ceil(p/100 * n), 1-based.
    The median is the 50th percentile by this rule. None when there are no values."""
    if not values:
        return None
    s = sorted(values)
    rank = max(1, int(math.ceil(p / 100.0 * len(s))))
    return s[rank - 1]


def dist_stats(values):
    return {
        "n": len(values),
        "median": percentile(values, 50),
        "p90": percentile(values, 90),
        "max": max(values) if values else None,
    }


def minmax_stats(values):
    return {
        "n": len(values),
        "median": percentile(values, 50),
        "min": min(values) if values else None,
        "max": max(values) if values else None,
    }


# ------------------------------------------------------------------- parsing

def parse_time(text):
    """ISO 8601 date-time (local time when no offset) or ms since epoch."""
    t = text.strip()
    try:
        return int(t)
    except ValueError:
        pass
    if t.endswith("Z") or t.endswith("z"):
        t = t[:-1] + "+00:00"
    try:
        dt = datetime.fromisoformat(t)
    except ValueError:
        raise ValueError("bad time %r" % text)
    return int(round(dt.timestamp() * 1000))  # naive -> local time


def fmt_time(ms):
    if ms is None:
        return "n/a"
    return datetime.fromtimestamp(ms / 1000.0).strftime("%Y-%m-%d %H:%M:%S")


def load_logs(paths):
    """Return (events, stats). Events are dicts with the kind flattened into
    '_kind' and '_f' (the kind's fields)."""
    events, seen = [], set()
    skipped = dupes = ignored = 0
    for path in paths:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                line = line.strip()
                if not line:
                    continue
                try:
                    obj = json.loads(line)
                except ValueError:
                    skipped += 1
                    continue
                if not isinstance(obj, dict):
                    skipped += 1
                    continue
                if "kind" not in obj and ("export" in obj or "incident" in obj):
                    continue  # header line
                kind = obj.get("kind")
                launch, seq = obj.get("launch"), obj.get("seq")
                if (not isinstance(kind, dict) or len(kind) != 1
                        or next(iter(kind)) not in APP_KINDS
                        or not isinstance(next(iter(kind.values())), dict)
                        or not num(obj.get("wallMs"))
                        or not isinstance(launch, str)
                        or not isinstance(seq, int) or isinstance(seq, bool)):
                    skipped += 1
                    continue
                if next(iter(kind)) not in KNOWN_KINDS:
                    ignored += 1
                    continue
                key = (launch, seq)
                if key in seen:
                    dupes += 1
                    continue
                seen.add(key)
                name = next(iter(kind))
                obj["_kind"] = name
                obj["_f"] = kind[name]
                events.append(obj)
    events.sort(key=lambda e: (e["wallMs"], e["launch"], e["seq"]))
    return events, {"skipped": skipped, "duplicates": dupes, "ignored": ignored}


def load_meshctl(path):
    texts, summary = [], None
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        for line in fh:
            try:
                obj = json.loads(line)
            except ValueError:
                continue
            if not isinstance(obj, dict):
                continue
            if isinstance(obj.get("summary"), dict):
                summary = obj["summary"]
            elif "msgId" in obj and "sentMs" in obj and "i" in obj:
                texts.append(obj)
    return texts, summary


# ------------------------------------------------------------------ analysis

def num(v):
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def analyse_texts(events):
    by_id = {}
    for e in events:
        if e["_kind"] == "outbound" and isinstance(e["_f"].get("msgId"), str):
            by_id.setdefault(e["_f"]["msgId"], []).append(e)
    heard_s, deliv_s = [], []
    heard = delivered = retries = 0
    failed = {}
    for evs in by_id.values():
        t0 = evs[0]["wallMs"]
        h = d = None
        top = 0
        fail = None
        for e in evs:  # already time-ordered
            f = e["_f"]
            st = f.get("state")
            if st in HEARD_STATES and h is None:
                h = e["wallMs"]
            if st == "delivered" and d is None:
                d = e["wallMs"]
            if st == "failed":
                fail = f.get("failure") or "unknown"
            if num(f.get("attempt")):
                top = max(top, f["attempt"])
        retries += max(0, top - 1)
        if h is not None:
            heard += 1
            heard_s.append((h - t0) / 1000.0)
        if d is not None:
            delivered += 1
            deliv_s.append((d - t0) / 1000.0)
        elif fail is not None:
            failed[fail] = failed.get(fail, 0) + 1
    n = len(by_id)
    return {
        "sent": n,
        "heard": heard,
        "delivered": delivered,
        "heardShare": heard / n if n else None,
        "deliveredShare": delivered / n if n else None,
        "toHeardSec": dist_stats(heard_s),
        "toDeliveredSec": dist_stats(deliv_s),
        "appRetries": retries,
        "failedByCode": failed,
    }


def analyse_packets(events):
    failed5 = 0
    other = {}
    for e in events:
        if e["_kind"] != "packetResult":
            continue
        o = e["_f"].get("outcome")
        if not isinstance(o, str):
            continue
        if o == MAX_RETRANSMIT:
            failed5 += 1
        elif o not in PROGRESS_OUTCOMES and o is not None:
            other[o] = other.get(o, 0) + 1
    return {"maxRetransmit": failed5, "otherNonProgress": other}


def analyse_txqueue(events):
    best = None
    lines = 0
    for e in events:
        if e["_kind"] != "txQueue":
            continue
        lines += 1
        f = e["_f"]
        for v in (f.get("free"), f.get("lowest")):
            if num(v) and (best is None or v < best["free"]):
                best = {"free": v, "wallMs": e["wallMs"], "maxLen": f.get("maxLen")}
    return {"lines": lines, "lowestFree": best["free"] if best else None,
            "lowestAtMs": best["wallMs"] if best else None,
            "maxLen": best["maxLen"] if best else None}


def hop_bucket(h):
    if not num(h) or h < 0:
        return "unknown"
    return str(int(h)) if h < 3 else "3+"


def analyse_link(events):
    new = lambda: {"0": 0, "1": 0, "2": 0, "3+": 0, "unknown": 0}
    hist_all, hist_crew = new(), new()
    snr, rssi = [], []
    per = {}
    for e in events:
        f = e["_f"]
        if e["_kind"] == "packetHeard":  # every heard packet has one (P4-5)
            b = hop_bucket(f.get("hops"))
            hist_all[b] += 1
            if f.get("port") == "crew":
                hist_crew[b] += 1
            p = per.setdefault(str(f.get("from")), ([], []))
            if num(f.get("snr")):
                snr.append(f["snr"])
                p[0].append(f["snr"])
            if num(f.get("rssi")):
                rssi.append(f["rssi"])
                p[1].append(f["rssi"])
    return {
        "hopsAll": hist_all, "hopsCrew": hist_crew,
        "snr": minmax_stats(snr), "rssi": minmax_stats(rssi),
        "perNode": {k: {"snr": minmax_stats(v[0]), "rssi": minmax_stats(v[1])}
                    for k, v in sorted(per.items())},
    }


def analyse_battery(events):
    nodes, phone = {}, []
    for e in events:
        f = e["_f"]
        if e["_kind"] == "nodeStats":
            b = f.get("battery")
            if num(b) and b != 101:
                nodes.setdefault(str(f.get("node")), []).append((e["wallMs"], b))
        elif e["_kind"] == "phoneBattery" and num(f.get("level")):
            phone.append((e["wallMs"], f["level"], bool(f.get("charging")), e["launch"]))
    out_nodes = {}
    for node, pts in sorted(nodes.items()):
        if len(pts) < 2:
            out_nodes[node] = {"points": len(pts), "ratePerHour": None}
            continue
        (t0, b0), (t1, b1) = pts[0], pts[-1]
        hrs = (t1 - t0) / 3600000.0
        out_nodes[node] = {"points": len(pts), "firstMs": t0, "first": b0,
                           "lastMs": t1, "last": b1,
                           "ratePerHour": (b1 - b0) / hrs if hrs > 0 else None}
    delta = hours = 0.0
    for a, b in zip(phone, phone[1:]):
        if not a[2] and not b[2] and a[3] == b[3]:  # same launch only
            delta += b[1] - a[1]
            hours += (b[0] - a[0]) / 3600000.0
    return {"nodes": out_nodes, "phonePoints": len(phone),
            "phoneRatePerHour": delta / hours if hours > 0 else None,
            "phoneDischargeHours": hours}


def analyse_position(events):
    per = {}
    for e in events:
        if e["_kind"] == "positionAccuracy":
            p = per.setdefault(str(e["_f"].get("node")), ([], []))
            if num(e["_f"].get("distanceM")):
                p[0].append(e["_f"]["distanceM"])
            if num(e["_f"].get("phoneAccuracyM")):
                p[1].append(e["_f"]["phoneAccuracyM"])
    return {k: {"count": len(v[0]), "distanceMedianM": percentile(v[0], 50),
                "distanceP95M": percentile(v[0], 95),
                "phoneAccuracyMedianM": percentile(v[1], 50)}
            for k, v in sorted(per.items())}


def analyse_session(events):
    reconnects = 0
    down = 0
    seen_ready = False
    since = None
    cur = last = None
    for e in events:
        if e["launch"] != cur:
            if since is not None:  # close at the last event of the previous launch
                down += last - since
                since = None
            cur = e["launch"]
        last = e["wallMs"]
        if e["_kind"] != "sessionState":
            continue
        st = e["_f"].get("state")
        if st == "waitingToReconnect":
            reconnects += 1
        if st == "ready":
            if seen_ready and since is not None:
                down += e["wallMs"] - since
                since = None
            seen_ready = True
        elif seen_ready and since is None:
            since = e["wallMs"]
    if since is not None:
        down += last - since  # still down at the last event
    return {"waitingToReconnect": reconnects, "notReadySec": down / 1000.0,
            "everReady": seen_ready}


def analyse_receipts(events):
    """Receipt envelopes, refusals, queue probes and the text outcome (4c, P4-14)."""
    side = lambda: {"envelopes": 0, "receipts": 0, "reads": 0, "repeats": 0}
    out = {"sent": side(), "received": side()}
    has_ids = False
    req_n = req_entries = probes = 0
    for e in events:
        f, k = e["_f"], e["_kind"]
        if k == "receiptsEnvelope" and f.get("direction") in out:
            d = out[f["direction"]]
            d["envelopes"] += 1
            d["receipts"] += f["receipts"] if num(f.get("receipts")) else 0
            d["reads"] += f["reads"] if num(f.get("reads")) else 0
            if f.get("isRepeat") is True:
                d["repeats"] += 1
            if f.get("packetId") is not None or f.get("receiptIds") or f.get("readIds"):
                has_ids = True
        elif k == "receiptsRequeued":
            req_n += 1
            req_entries += sum(f[a] for a in ("receipts", "reads") if num(f.get(a)))
        elif k == "sessionNote" and f.get("code") == "queue_probe":
            probes += 1
    by_id = {}
    for e in events:
        if e["_kind"] == "outbound" and isinstance(e["_f"].get("msgId"), str):
            by_id.setdefault(e["_f"]["msgId"], []).append(e)
    delivered = failed = 0
    secs = []
    for evs in by_id.values():
        h = d = None
        fail = False
        for e in evs:
            st = e["_f"].get("state")
            if st == "handedToNode" and h is None:
                h = e["wallMs"]
            elif st == "delivered" and d is None:
                d = e["wallMs"]
            elif st == "failed":
                fail = True
        if d is not None:
            delivered += 1
            if h is not None:
                secs.append((d - h) / 1000.0)
        elif fail:
            failed += 1
    return {"sent": out["sent"], "received": out["received"],
            "requeued": {"envelopes": req_n, "entries": req_entries},
            "queueProbes": probes, "hasIds": has_ids,
            "texts": {"delivered": delivered, "failed": failed,
                      "handedToDeliveredSec": dist_stats(secs)}}


def load_packet_ids(path):
    ids = set()
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        for line in fh:
            try:
                obj = json.loads(line)
            except ValueError:
                continue
            if isinstance(obj, dict) and isinstance(obj.get("id"), int) and not isinstance(obj["id"], bool):
                ids.add(obj["id"])
    return ids


def load_applied_ids(paths):
    """packetIds of meshctl `receiptsReceived` lines (written after Open and the replay window, so
    each is an applied envelope; raw `receiptEnvelope` lines also hold replays). None when no file
    holds such a line with a packetId."""
    ids = set()
    for path in paths:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                try:
                    obj = json.loads(line)
                except ValueError:
                    continue
                if (isinstance(obj, dict) and obj.get("event") == "receiptsReceived"
                        and isinstance(obj.get("packetId"), int) and not isinstance(obj["packetId"], bool)):
                    ids.add(obj["packetId"])
    return ids or None


def analyse_receipt_join(events, packets_path, meshctl_paths):
    """Phone-sent receipt envelopes against the other node's packet log. None without the option.
    Applied = a meshctl `receiptsReceived` line with that packetId; None (n/a) when none were given."""
    if packets_path is None:
        return None
    heard_ids = load_packet_ids(packets_path)
    applied_ids = load_applied_ids(list(meshctl_paths) + [packets_path])
    sent = []
    for e in events:
        f = e["_f"]
        if (e["_kind"] == "receiptsEnvelope" and f.get("direction") == "sent"
                and isinstance(f.get("packetId"), int) and not isinstance(f["packetId"], bool)):
            sent.append(f["packetId"])
    ids = set(sent)
    heard = [i for i in sent if i in heard_ids]
    never = []
    for i in sent:
        if i not in heard_ids and i not in never:
            never.append(i)
    return {"file": packets_path, "sent": len(sent), "heard": len(heard),
            "applied": None if applied_ids is None else sum(1 for i in sent if i in applied_ids),
            "neverHeard": len([i for i in sent if i not in heard_ids]),
            "neverHeardIds": never[:20], "idsConsidered": len(ids)}


def analyse_meshctl(path):
    texts, summary = load_meshctl(path)
    heard_s, deliv_s, attempts = [], [], 0
    for t in texts:
        s, h, d = t.get("sentMs"), t.get("heardMs"), t.get("deliveredMs")
        if num(d) and num(s):
            deliv_s.append((d - s) / 1000.0)
        if num(s):
            hm = h if num(h) else (d if num(d) else None)
            if hm is not None:
                heard_s.append((hm - s) / 1000.0)
        if num(t.get("attempts")):
            attempts += t["attempts"]
    return {"file": path, "texts": len(texts), "toHeardSec": dist_stats(heard_s),
            "toDeliveredSec": dist_stats(deliv_s), "attempts": attempts,
            "summary": summary}


def build_report(args, files):
    events, st = load_logs(files)
    total = len(events)
    if args.since is not None:
        events = [e for e in events if e["wallMs"] >= args.since]
    if args.until is not None:
        events = [e for e in events if e["wallMs"] < args.until]
    launches = sorted({str(e.get("launch")) for e in events if e.get("launch") is not None})
    return {
        "files": list(files),
        "eventsUsed": len(events),
        "eventsBeforeWindow": total,
        "skippedLines": st["skipped"],
        "duplicatesDropped": st["duplicates"],
        "ignoredLines": st["ignored"],
        "sinceMs": args.since, "untilMs": args.until,
        "firstMs": events[0]["wallMs"] if events else None,
        "lastMs": events[-1]["wallMs"] if events else None,
        "launches": launches,
        "phoneTexts": analyse_texts(events),
        "packets": analyse_packets(events),
        "txQueue": analyse_txqueue(events),
        "linkQuality": analyse_link(events),
        "battery": analyse_battery(events),
        "positionAccuracy": analyse_position(events),
        "link": analyse_session(events),
        "meshctl": [analyse_meshctl(p) for p in args.meshctl],
        "receipts": analyse_receipts(events),
        "receiptJoin": analyse_receipt_join(events, args.meshctl_packets, args.meshctl),
    }


# ----------------------------------------------------------------- rendering

def f1(v, unit=""):
    if v is None:
        return "n/a"
    if isinstance(v, float):
        return ("%.1f" % v) + unit
    return str(v) + unit


def pct(v):
    return "n/a" if v is None else "%.0f%%" % (v * 100)


def dist_line(d):
    return "median %s, p90 %s, max %s (n=%d)" % (
        f1(d["median"], " s"), f1(d["p90"], " s"), f1(d["max"], " s"), d["n"])


def mm_line(d):
    return "median %s, min %s, max %s (n=%d)" % (
        f1(d["median"]), f1(d["min"]), f1(d["max"]), d["n"])


def hist_line(h):
    return "  ".join("%s:%d" % (k, h[k]) for k in ("0", "1", "2", "3+", "unknown"))


def render_text(r):
    L = []
    L.append("Files read: %d (%s)" % (len(r["files"]), ", ".join(r["files"])))
    L.append("Events used: %d, skipped lines: %d, ignored lines (kinds not used here): %d, duplicates dropped: %d" % (
        r["eventsUsed"], r["skippedLines"], r["ignoredLines"], r["duplicatesDropped"]))
    if r["sinceMs"] is not None or r["untilMs"] is not None:
        L.append("Window: %s to %s (local)" % (fmt_time(r["sinceMs"]), fmt_time(r["untilMs"])))
    else:
        L.append("Window: %s to %s (local, all events)" % (fmt_time(r["firstMs"]), fmt_time(r["lastMs"])))
    L.append("Launches: %s" % (", ".join(r["launches"]) or "none"))
    if r["eventsUsed"] == 0:
        L.append("No events matched.")
    t = r["phoneTexts"]
    L.append("")
    L.append("1. Phone texts")
    L.append("  sent: %d; reached heard: %d (%s); delivered: %d (%s)" % (
        t["sent"], t["heard"], pct(t["heardShare"]), t["delivered"], pct(t["deliveredShare"])))
    L.append("  time to heard: " + dist_line(t["toHeardSec"]))
    L.append("  time to delivered: " + dist_line(t["toDeliveredSec"]))
    L.append("  app retries: %d" % t["appRetries"])
    L.append("  failed texts: " + (", ".join("%s=%d" % kv for kv in sorted(t["failedByCode"].items())) or "none"))
    p = r["packets"]
    L.append("")
    L.append("2. Packets")
    L.append("  MAX_RETRANSMIT (packet.failed.5): %d" % p["maxRetransmit"])
    L.append("  other non-progress: " + (", ".join("%s=%d" % kv for kv in sorted(p["otherNonProgress"].items())) or "none"))
    q = r["txQueue"]
    L.append("")
    L.append("3. TX queue")
    if q["lowestFree"] is None:
        L.append("  lowest free: n/a (txQueue lines: %d)" % q["lines"])
    else:
        L.append("  lowest free: %s of %s at %s (txQueue lines: %d)" % (
            q["lowestFree"], f1(q["maxLen"]), fmt_time(q["lowestAtMs"]), q["lines"]))
    k = r["linkQuality"]
    L.append("")
    L.append("4. Link quality")
    L.append("  hops, all packets: " + hist_line(k["hopsAll"]))
    L.append("  hops, crew port:   " + hist_line(k["hopsCrew"]))
    L.append("  SNR overall: " + mm_line(k["snr"]))
    L.append("  RSSI overall: " + mm_line(k["rssi"]))
    for node, v in k["perNode"].items():
        L.append("  from %s: SNR %s; RSSI %s" % (node, mm_line(v["snr"]), mm_line(v["rssi"])))
    b = r["battery"]
    L.append("")
    L.append("5. Battery")
    if not b["nodes"]:
        L.append("  nodes: no usable nodeStats battery values")
    for node, v in b["nodes"].items():
        if v["ratePerHour"] is None:
            L.append("  node %s: fewer than two usable points" % node)
        else:
            L.append("  node %s: %s%% at %s -> %s%% at %s, %s %%/h" % (
                node, f1(v["first"]), fmt_time(v["firstMs"]), f1(v["last"]),
                fmt_time(v["lastMs"]), f1(v["ratePerHour"])))
    if b["phoneRatePerHour"] is None:
        L.append("  phone: not enough non-charging data")
    else:
        L.append("  phone: %s %%/h over %.2f h not charging" % (
            f1(b["phoneRatePerHour"]), b["phoneDischargeHours"]))
    L.append("")
    L.append("6. Position accuracy")
    if not r["positionAccuracy"]:
        L.append("  no positionAccuracy lines")
    for node, v in r["positionAccuracy"].items():
        L.append("  node %s: n=%d, distance median %s m, p95 %s m, phone accuracy median %s m" % (
            node, v["count"], f1(v["distanceMedianM"]), f1(v["distanceP95M"]),
            f1(v["phoneAccuracyMedianM"])))
    s = r["link"]
    L.append("")
    L.append("7. Link")
    L.append("  waitingToReconnect entries: %d; time not ready after first ready: %.1f s%s" % (
        s["waitingToReconnect"], s["notReadySec"], "" if s["everReady"] else " (never ready)"))
    if r["meshctl"]:
        L.append("")
        L.append("8. meshctl texts")
        for m in r["meshctl"]:
            L.append("  %s: %d texts, attempts %d" % (m["file"], m["texts"], m["attempts"]))
            L.append("    time to heard: " + dist_line(m["toHeardSec"]))
            L.append("    time to delivered: " + dist_line(m["toDeliveredSec"]))
            sm = m["summary"]
            L.append("    summary: " + (", ".join("%s=%s" % (a, sm[a]) for a in ("n", "delivered", "failed", "pending") if a in sm) if sm else "none"))
    rc = r["receipts"]
    L.append("")
    L.append("9. Receipts")
    if not rc["hasIds"]:
        L.append("  no receipt ids in this log")
    for name in ("sent", "received"):
        d = rc[name]
        L.append("  envelopes %s: %d (receipt entries %d, read entries %d, repeats %d)" % (
            name, d["envelopes"], d["receipts"], d["reads"], d["repeats"]))
    L.append("  refused envelopes (requeued): %d, entries put back: %d" % (
        rc["requeued"]["envelopes"], rc["requeued"]["entries"]))
    L.append("  queue probes: %d" % rc["queueProbes"])
    L.append("  texts delivered: %d, failed: %d; handedToNode to delivered: %s" % (
        rc["texts"]["delivered"], rc["texts"]["failed"], dist_line(rc["texts"]["handedToDeliveredSec"])))
    j = r["receiptJoin"]
    if j is not None:
        L.append("")
        L.append("10. Receipt join (%s)" % j["file"])
        applied = ("n/a (no meshctl receiptsReceived lines given)" if j["applied"] is None
                   else str(j["applied"]))
        L.append("  sent %d, heard by other node %d, applied %s, never heard %d" % (
            j["sent"], j["heard"], applied, j["neverHeard"]))
        if j["neverHeardIds"]:
            L.append("  never heard packet ids (up to 20): " + ", ".join(str(i) for i in j["neverHeardIds"]))
    return "\n".join(L) + "\n"


# ----------------------------------------------------------------------- cli

def main(argv=None, out=None):
    out = out or sys.stdout
    ap = argparse.ArgumentParser(
        prog="field_report.py",
        description="Summarise MeshKit diagnostic logs from a field test.")
    ap.add_argument("logs", nargs="+", metavar="LOG", help="exported log, snapshot or rolling log (JSONL)")
    ap.add_argument("--meshctl", action="append", default=[], metavar="FILE",
                    help="meshctl send-text --json output (repeatable)")
    ap.add_argument("--meshctl-packets", metavar="FILE", default=None,
                    help="meshctl --log-packets file from the other node, to join with the phone's sent receipt envelopes")
    ap.add_argument("--since", metavar="T", help="ISO 8601 date-time (local if no offset) or ms since epoch")
    ap.add_argument("--until", metavar="T", help="exclusive end, same format")
    ap.add_argument("--json", action="store_true", help="print one JSON object")
    args = ap.parse_args(argv)
    for name in ("since", "until"):
        v = getattr(args, name)
        if v is not None:
            try:
                setattr(args, name, parse_time(v))
            except ValueError as ex:
                ap.error("--%s: %s" % (name, ex))
    for p in list(args.logs) + list(args.meshctl) + ([args.meshctl_packets] if args.meshctl_packets else []):
        try:
            open(p, "rb").close()
        except OSError as ex:
            ap.error("cannot read %s: %s" % (p, ex.strerror or ex))
    report = build_report(args, args.logs)
    if args.json:
        out.write(json.dumps(report, indent=2, sort_keys=True) + "\n")
    else:
        out.write(render_text(report))
    return 0


if __name__ == "__main__":
    sys.exit(main())
