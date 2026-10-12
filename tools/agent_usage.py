#!/usr/bin/env python3
"""Token usage per agent, read from Claude Code's own session logs.

Claude Code keeps every session for this repo under ~/.claude/projects/<repo path>/ as
JSONL, including each subagent's run. This totals the tokens per agent (the orchestrator
plus each subagent type) and per model, so a phase run under one agent setup can be
compared with another. Read-only; standard library only.

  python3 tools/agent_usage.py                  # every session for the current folder, oldest first
  python3 tools/agent_usage.py --last 3         # the 3 most recent sessions
  python3 tools/agent_usage.py --since 2026-10-07
  python3 tools/agent_usage.py --session 3f2a   # one session (an id prefix is enough)
  python3 tools/agent_usage.py --last 5 --total # one table across the selected sessions
  python3 tools/agent_usage.py --logs DIR --match lora_project   # a shared log folder

A resumed or continued session repeats the earlier conversation in its own file; each
API call is counted once, in the oldest session that has it.
  python3 tools/agent_usage.py --self-test

Columns: fresh = uncached input; cache wr / cache rd = input written to / read from the
prompt cache; out = output (including thinking). "weighted" puts everything on one scale:
(fresh + 1.25 x cache wr + 0.1 x cache rd + 5 x out) x a model weight (default opus 5,
sonnet 3, haiku 1; change with --weights). The token ratios follow Anthropic's API
pricing; the model weights are an assumption. Subscription limits are not published per
token, so read "weighted" and "share" as relative cost, not as a share of your limit.

Not covered: Cursor sessions (Cursor keeps its own logs) and cloud sessions that did not
run on this Mac.
"""
import argparse
import json
import os
import re
import sys
import tempfile
from collections import defaultdict
from datetime import datetime
from pathlib import Path

AGENT_TOOLS = ("Task", "Agent")
DEFAULT_WEIGHTS = {"opus": 5.0, "sonnet": 3.0, "haiku": 1.0}


# ---------- reading ----------

def read_jsonl(path):
    out = []
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    obj = json.loads(line)
                except ValueError:
                    continue
                if isinstance(obj, dict):
                    out.append(obj)
    except OSError:
        pass
    return out


def text_of(message):
    """Plain text of a message's content (string or list of blocks)."""
    if not isinstance(message, dict):
        return ""
    content = message.get("content")
    if isinstance(content, str):
        return content
    parts = []
    if isinstance(content, list):
        for b in content:
            if isinstance(b, dict) and b.get("type") == "text":
                parts.append(b.get("text", ""))
    return "\n".join(parts)


def norm(s):
    return re.sub(r"\s+", " ", s or "").strip()


def family(model):
    m = (model or "").lower()
    for fam in ("opus", "sonnet", "haiku", "fable", "mythos"):
        if fam in m:
            return fam
    return m or "unknown"


class Usage:
    __slots__ = ("fresh", "cw", "cr", "out", "calls")

    def __init__(self):
        self.fresh = self.cw = self.cr = self.out = self.calls = 0

    def add_raw(self, u):
        self.fresh += int(u.get("input_tokens") or 0)
        self.cw += int(u.get("cache_creation_input_tokens") or 0)
        self.cr += int(u.get("cache_read_input_tokens") or 0)
        self.out += int(u.get("output_tokens") or 0)
        self.calls += 1

    def merge(self, o):
        self.fresh += o.fresh
        self.cw += o.cw
        self.cr += o.cr
        self.out += o.out
        self.calls += o.calls

    def units(self):
        return self.fresh + 1.25 * self.cw + 0.1 * self.cr + 5 * self.out


def usage_by_model(entries, seen=None):
    """{model family: Usage} for the assistant entries, counting each API call once.

    Claude Code writes one line per content block of a response, each repeating the
    response's usage; keep one per (message id, request id), the one with most output.
    A resumed or continued session copies the earlier conversation into a new file, so
    `seen` holds the calls already counted in earlier files and those are skipped."""
    best = {}
    for e in entries:
        if e.get("type") != "assistant":
            continue
        msg = e.get("message")
        if not isinstance(msg, dict) or not isinstance(msg.get("usage"), dict):
            continue
        model = msg.get("model") or ""
        if model == "<synthetic>":
            continue
        key = (msg.get("id") or e.get("uuid"), e.get("requestId"))
        prev = best.get(key)
        if prev is None or int(msg["usage"].get("output_tokens") or 0) >= int(prev[1].get("output_tokens") or 0):
            best[key] = (model, msg["usage"])
    out = defaultdict(Usage)
    for key, (model, u) in best.items():
        if seen is not None:
            if key in seen:
                continue
            seen.add(key)
        out[family(model)].add_raw(u)
    return out


# ---------- one session ----------

class Session:
    def __init__(self, sid, path):
        self.sid = sid
        self.path = path
        self.entries = read_jsonl(path)
        self.extra_agent_files = []  # subagent transcripts stored outside the main file
        self.start = self.end = None
        self.title = ""
        self.agents = defaultdict(lambda: defaultdict(Usage))  # label -> family -> Usage
        self.runs = defaultdict(int)  # label -> number of subagent runs

    def times(self):
        stamps = [e.get("timestamp") for e in self.entries if e.get("timestamp")]
        for f in self.extra_agent_files:
            stamps += [e.get("timestamp") for e in read_jsonl(f) if e.get("timestamp")]
        if stamps:
            self.start, self.end = min(stamps), max(stamps)

    def mentions(self, text):
        text = text.lower()
        for f in [self.path] + self.extra_agent_files:
            try:
                if text in f.read_text(encoding="utf-8", errors="replace").lower():
                    return True
            except OSError:
                pass
        return False

    def analyse(self, seen):
        entries = self.entries
        for e in entries:
            if e.get("type") == "summary" and e.get("summary"):
                self.title = e["summary"]
        if not self.title:
            for e in entries:
                if e.get("type") == "user" and not e.get("isSidechain"):
                    t = norm(text_of(e.get("message")))
                    if t and not t.startswith("<"):
                        self.title = t
                        break

        # Agent launches in the orchestrator and how they map to subagent runs.
        launches = {}  # tool_use id -> subagent type
        by_agent_id, by_prompt = {}, {}
        for e in entries:
            if e.get("type") != "assistant" or e.get("isSidechain"):
                continue
            content = (e.get("message") or {}).get("content")
            for b in content if isinstance(content, list) else []:
                if isinstance(b, dict) and b.get("type") == "tool_use" and b.get("name") in AGENT_TOOLS:
                    inp = b.get("input") or {}
                    kind = inp.get("subagent_type") or "general-purpose"
                    launches[b.get("id")] = kind
                    if inp.get("prompt"):
                        by_prompt[norm(inp["prompt"])] = kind
        for e in entries:
            if e.get("type") != "user":
                continue
            content = (e.get("message") or {}).get("content")
            for b in content if isinstance(content, list) else []:
                if isinstance(b, dict) and b.get("type") == "tool_result" and b.get("tool_use_id") in launches:
                    res = e.get("toolUseResult")
                    if isinstance(res, dict) and res.get("agentId"):
                        by_agent_id[str(res["agentId"])] = launches[b["tool_use_id"]]

        def label_for(agent_id, first_prompt):
            if agent_id and str(agent_id) in by_agent_id:
                return by_agent_id[str(agent_id)]
            if first_prompt and norm(first_prompt) in by_prompt:
                return by_prompt[norm(first_prompt)]
            return "subagent (type unknown)"

        # Orchestrator: the main thread of the session file.
        for fam, u in usage_by_model([e for e in entries if not e.get("isSidechain")], seen).items():
            self.agents["orchestrator"][fam].merge(u)

        # Subagents inside the session file (older Claude Code): group by agent id or
        # by the root of each sidechain.
        side = [e for e in entries if e.get("isSidechain")]
        by_uuid = {e.get("uuid"): e for e in side if e.get("uuid")}
        groups = defaultdict(list)
        for e in side:
            if e.get("agentId"):
                groups[("id", str(e["agentId"]))].append(e)
                continue
            root, visited = e, set()
            while root.get("parentUuid") in by_uuid and root.get("uuid") not in visited:
                visited.add(root.get("uuid"))
                root = by_uuid[root["parentUuid"]]
            groups[("root", root.get("uuid"))].append(e)
        for (kind, key), group in groups.items():
            self._add_run(group, key if kind == "id" else None, label_for, seen)

        # Subagents in their own files (newer Claude Code).
        for f in self.extra_agent_files:
            group = read_jsonl(f)
            agent_id = next((e.get("agentId") for e in group if e.get("agentId")), None)
            if agent_id is None:
                m = re.match(r"agent-(.+)\.jsonl$", f.name)
                agent_id = m.group(1) if m else None
            self._add_run(group, agent_id, label_for, seen)

    def _add_run(self, group, agent_id, label_for, seen):
        first_user = next((e for e in group if e.get("type") == "user"), None)
        prompt = text_of(first_user.get("message")) if first_user else ""
        label = label_for(agent_id, prompt)
        usage = usage_by_model(group, seen)
        if not usage:
            return
        self.runs[label] += 1
        for fam, u in usage.items():
            self.agents[label][fam].merge(u)


def find_project_dir(repo, base):
    """Claude Code's log folder for this repo: the repo path with every character that is
    not a letter or digit turned into '-'. Fall back to the '/'-only spelling."""
    candidates = [re.sub(r"[^A-Za-z0-9]", "-", str(repo)), str(repo).replace("/", "-")]
    for c in candidates:
        if (base / c).is_dir():
            return base / c
    return None


def load_sessions(project_dir, match=None, exclude=None):
    sessions, agent_files = {}, []
    for f in sorted(project_dir.rglob("*.jsonl")):
        rel = f.relative_to(project_dir).parts
        if len(rel) == 1 and not f.name.startswith("agent-"):
            sessions[f.stem] = Session(f.stem, f)
        else:
            agent_files.append(f)
    for f in agent_files:
        parent = None
        rel = f.relative_to(project_dir).parts
        if len(rel) > 1 and rel[0] in sessions:
            parent = rel[0]
        else:
            for e in read_jsonl(f)[:5]:
                if e.get("sessionId") in sessions:
                    parent = e["sessionId"]
                    break
        if parent:
            sessions[parent].extra_agent_files.append(f)
    chosen = [s for s in sessions.values() if (not match or s.mentions(match)) and not (exclude and s.mentions(exclude))]
    for s in chosen:
        s.times()
    chosen.sort(key=lambda s: s.start or "")
    seen = set()  # calls counted so far: a resumed session's copied history counts once
    for s in chosen:
        s.analyse(seen)
    return [s for s in chosen if s.agents]


# ---------- output ----------

def fmt(n):
    n = float(n)
    if n >= 1e6:
        return f"{n / 1e6:.1f}M"
    if n >= 1e3:
        return f"{n / 1e3:.1f}k"
    return f"{n:.0f}"


def when(ts):
    try:
        return datetime.fromisoformat(ts.replace("Z", "+00:00")).astimezone().strftime("%Y-%m-%d %H:%M")
    except (AttributeError, ValueError):
        return "?"


def table(agents, runs, weights):
    rows = []
    for label, fams in agents.items():
        for fam, u in fams.items():
            w = weights.get(fam, weights.get("sonnet", 3.0))
            rows.append((label, fam, u, u.units() * w))
    total = sum(r[3] for r in rows) or 1.0
    rows.sort(key=lambda r: (r[0] != "orchestrator", -r[3]))
    head = f"  {'agent':<30}{'runs':>5}  {'model':<8}{'calls':>6}{'fresh':>9}{'cache wr':>10}{'cache rd':>10}{'out':>9}{'weighted':>10}{'share':>7}"
    lines = [head]
    t = Usage()
    for label, fam, u, wu in rows:
        r = "-" if label == "orchestrator" else str(runs.get(label, 0))
        lines.append(f"  {label[:30]:<30}{r:>5}  {fam:<8}{u.calls:>6}{fmt(u.fresh):>9}{fmt(u.cw):>10}{fmt(u.cr):>10}{fmt(u.out):>9}{fmt(wu):>10}{wu / total:>7.0%}")
        t.merge(u)
    lines.append(f"  {'total':<30}{'':>5}  {'':<8}{t.calls:>6}{fmt(t.fresh):>9}{fmt(t.cw):>10}{fmt(t.cr):>10}{fmt(t.out):>9}{fmt(total):>10}")
    o = Usage()
    for u in agents.get("orchestrator", {}).values():
        o.merge(u)
    orch_w = sum(r[3] for r in rows if r[0] == "orchestrator")
    ctx = (o.fresh + o.cw + o.cr) / o.calls if o.calls else 0
    lines.append(f"  orchestrator: {o.calls} calls, average context {fmt(ctx)} tokens per call; subagents: {sum(runs.values())} runs, {1 - orch_w / total:.0%} of weighted")
    return "\n".join(lines)


def parse_weights(s):
    w = dict(DEFAULT_WEIGHTS)
    for part in (s or "").split(","):
        if "=" in part:
            k, v = part.split("=", 1)
            w[k.strip().lower()] = float(v)
    return w


def main(argv=None):
    ap = argparse.ArgumentParser(description="Token usage per agent from Claude Code session logs.")
    ap.add_argument("--repo", default=os.getcwd(), help="repo path (default: the current folder)")
    ap.add_argument("--logs", help="Claude Code project log folder (default: found from --repo)")
    ap.add_argument("--session", help="only the session whose id starts with this")
    ap.add_argument("--since", help="only sessions that started on or after this date (YYYY-MM-DD)")
    ap.add_argument("--last", type=int, help="only the N most recent sessions")
    ap.add_argument("--total", action="store_true", help="one table across the selected sessions")
    ap.add_argument("--match", help="only sessions whose logs contain this text (any case), e.g. lora_project")
    ap.add_argument("--exclude", help="drop sessions whose logs contain this text (any case)")
    ap.add_argument("--weights", help="model weights, e.g. opus=5,sonnet=3,haiku=1")
    ap.add_argument("--self-test", action="store_true")
    a = ap.parse_args(argv)
    if a.self_test:
        return self_test()

    if a.logs:
        project_dir = Path(a.logs).expanduser()
        if not project_dir.is_dir():
            print(f"No such folder: {project_dir}", file=sys.stderr)
            return 1
    else:
        base = Path(os.environ.get("CLAUDE_CONFIG_DIR", "~/.claude")).expanduser() / "projects"
        project_dir = find_project_dir(Path(a.repo).resolve(), base)
        if project_dir is None:
            near = sorted(p.name for p in base.glob("*") if "lora" in p.name.lower()) if base.is_dir() else []
            print(f"No Claude Code logs found for {a.repo} under {base}.", file=sys.stderr)
            if near:
                print("Similar folders (pass one with --logs):\n  " + "\n  ".join(str(base / n) for n in near), file=sys.stderr)
            return 1

    sessions = load_sessions(project_dir, a.match, a.exclude)
    if a.session:
        sessions = [s for s in sessions if s.sid.startswith(a.session)]
    if a.since:
        sessions = [s for s in sessions if (s.start or "")[:10] >= a.since]
    if a.last:
        sessions = sessions[-a.last:]
    if not sessions:
        print(f"No matching sessions in {project_dir}.", file=sys.stderr)
        return 1
    weights = parse_weights(a.weights)

    if a.total:
        agents = defaultdict(lambda: defaultdict(Usage))
        runs = defaultdict(int)
        for s in sessions:
            for label, fams in s.agents.items():
                for fam, u in fams.items():
                    agents[label][fam].merge(u)
            for label, n in s.runs.items():
                runs[label] += n
        print(f"{len(sessions)} session(s), {when(sessions[0].start)} to {when(sessions[-1].end)}")
        print(table(agents, runs, weights))
        return 0

    for s in sessions:
        title = (s.title[:70] + "...") if len(s.title) > 70 else s.title
        print(f"Session {s.sid[:8]}  {when(s.start)} to {when(s.end)}  {title}")
        print(table(s.agents, s.runs, weights))
        print()
    return 0


# ---------- self-test ----------

def self_test():
    def asst(model, mid, out, cw=0, cr=0, fresh=10, side=False, content=None, **kw):
        e = {"type": "assistant", "isSidechain": side, "requestId": "r" + mid,
             "message": {"id": mid, "model": model, "content": content or [{"type": "text", "text": "x"}],
                         "usage": {"input_tokens": fresh, "cache_creation_input_tokens": cw,
                                   "cache_read_input_tokens": cr, "output_tokens": out}}}
        e.update(kw)
        return e

    def user(text, side=False, **kw):
        e = {"type": "user", "isSidechain": side, "message": {"role": "user", "content": text}}
        e.update(kw)
        return e

    sid = "11111111-aaaa"
    main_entries = [
        {"type": "summary", "summary": "Phase X exit review"},
        user("start the phase", timestamp="2026-10-07T10:00:00Z"),
        asst("claude-sonnet-5-5", "m1", 100, cw=1000),
        asst("claude-sonnet-5-5", "m1", 120, cw=1000),  # same response, second block: counted once
        # newer style: Agent tool, result carries agentId, transcript in its own file
        asst("claude-sonnet-5-5", "m2", 50, cr=2000, content=[{"type": "tool_use", "id": "t1", "name": "Agent",
             "input": {"subagent_type": "meshkit-code-reviewer", "prompt": "review Crew/"}}]),
        {"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "t1"}]},
         "toolUseResult": {"agentId": "a1", "totalTokens": 9}},
        # older style: Task tool, sidechain in this file, matched by prompt
        asst("claude-sonnet-5-5", "m3", 30, content=[{"type": "tool_use", "id": "t2", "name": "Task",
             "input": {"subagent_type": "meshkit-implementer", "prompt": "fix   finding 1"}}]),
        user("fix finding 1", side=True, uuid="s1", parentUuid=None),
        asst("claude-sonnet-5-5", "m4", 400, cw=500, side=True, uuid="s2", parentUuid="s1"),
        asst("claude-sonnet-5-5", "m5", 600, cr=900, side=True, uuid="s3", parentUuid="s2"),
        # top-level agent file linked by sessionId, typed by agentId
        asst("claude-sonnet-5-5", "m6", 5, content=[{"type": "tool_use", "id": "t3", "name": "Agent",
             "input": {"subagent_type": "meshkit-verifier", "prompt": "read logs"}}]),
        {"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "t3"}]},
         "toolUseResult": {"agentId": "b2"}, "timestamp": "2026-10-07T11:00:00Z"},
        asst("<synthetic>", "m7", 999),  # error placeholder: ignored
    ]
    with tempfile.TemporaryDirectory() as d:
        d = Path(d)
        (d / sid / "subagents").mkdir(parents=True)

        def dump(path, rows):
            path.write_text("\n".join(json.dumps(r) for r in rows) + "\n")

        dump(d / f"{sid}.jsonl", main_entries)
        dump(d / sid / "subagents" / "agent-a1.jsonl", [
            user("review Crew/", side=True, agentId="a1"),
            asst("claude-opus-5-5", "o1", 2000, cw=40000, side=True, agentId="a1"),
            asst("claude-opus-5-5", "o2", 3000, cr=40000, side=True, agentId="a1"),
        ])
        dump(d / "agent-b2.jsonl", [
            user("read logs", side=True, sessionId=sid),
            asst("claude-haiku-4-5", "h1", 70, cw=3000, side=True, sessionId=sid),
        ])
        dump(d / "other.jsonl", ["not a dict", {"type": "user"}])  # no usage: dropped
        resumed = [dict(e, timestamp="2026-10-07T12:00:00Z") if e.get("type") == "user" and e.get("timestamp") else e for e in main_entries]
        dump(d / "22222222-bbbb.jsonl", resumed + [asst("claude-sonnet-5-5", "new1", 7)])  # copy plus one new call

        sessions = load_sessions(d)
        ok = True

        def check(cond, msg):
            nonlocal ok
            if not cond:
                ok = False
                print("FAIL:", msg)

        check(len(sessions) == 2, f"two sessions with usage, got {len(sessions)}")
        s = sessions[0]
        r = sessions[-1]
        check(r.sid.startswith("2222") and r.agents["orchestrator"]["sonnet"].calls == 1 and r.agents["orchestrator"]["sonnet"].out == 7,
              "resumed session counts only its new call")
        check(set(r.agents) == {"orchestrator"}, f"resumed session repeats no subagent calls, got {sorted(r.agents)}")
        check(len(load_sessions(d, match="nothing-like-this")) == 0 and len(load_sessions(d, match="REVIEW crew/")) == 2, "--match filter")
        check(len(load_sessions(d, exclude="new1")) == 1, "--exclude filter")
        orch = s.agents["orchestrator"]["sonnet"]
        check(orch.calls == 4 and orch.out == 120 + 50 + 30 + 5, f"orchestrator calls/out {orch.calls}/{orch.out}")
        check(orch.cw == 1000 and orch.cr == 2000, "orchestrator cache counted once")
        rev = s.agents["meshkit-code-reviewer"]["opus"]
        check(rev.out == 5000 and rev.cw == 40000 and rev.cr == 40000 and s.runs["meshkit-code-reviewer"] == 1, "reviewer from its own file")
        imp = s.agents["meshkit-implementer"]["sonnet"]
        check(imp.out == 1000 and s.runs["meshkit-implementer"] == 1, "implementer from sidechain, matched by prompt")
        ver = s.agents["meshkit-verifier"]["haiku"]
        check(ver.out == 70 and s.runs["meshkit-verifier"] == 1, "verifier from top-level agent file")
        check(s.title == "Phase X exit review", "title from summary")
        check("unknown" not in s.agents and "subagent (type unknown)" not in s.agents, "nothing unattributed")
        print(table(s.agents, s.runs, DEFAULT_WEIGHTS))
        print("agent_usage self-test:", "OK" if ok else "FAILED")
        return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
