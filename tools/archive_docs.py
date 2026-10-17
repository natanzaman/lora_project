#!/usr/bin/env python3
"""Archive the briefs and handoff of a finished session into docs/archive/ (copied from TorahAI scripts/archive_docs.py).

Implements the script required by "Reporting and archiving" in ~/.claude/CLAUDE.md.
The caller names every file to move; the script never guesses. For each file it
runs `git mv docs/<rel> docs/archive/<rel>` and appends one line to
docs/archive/INDEX.md. It never commits.

    python3 tools/archive_docs.py --session-id local_abc --scope "B3 torahai docs" \
        docs/handoff-b3.md docs/briefs/b3.md [--dry-run] [--repo PATH] [--date YYYY-MM-DD]

Refuses (before touching anything): a path outside docs/ or already inside
docs/archive/, a missing path, a non-regular file or symlink, an untracked
file, a file with staged or unstaged changes, a destination that exists, a
duplicate input, a scope or name that is not valid UTF-8, a leftover INDEX.md.tmp.
If a move or the INDEX write fails (or Ctrl-C), it undoes everything it did.
"""
import argparse
import datetime
import errno
import os
import re
import shlex
import stat
import subprocess
import sys

ARCHIVE = "docs/archive"
INDEX = ARCHIVE + "/INDEX.md"
SESSION_RE = re.compile(r"^[A-Za-z0-9_.-]+$")


class Refused(Exception):
    pass


def git(repo, *args):
    env = dict(os.environ, GIT_LITERAL_PATHSPECS="1")  # [ * ? in file names are not wildcards
    r = subprocess.run(["git", "-C", repo, *args], capture_output=True, env=env,
                       encoding="utf-8", errors="surrogateescape")
    if r.returncode != 0:
        raise Refused("git %s failed: %s" % (" ".join(args), r.stderr.strip()))
    return r.stdout


def tracked(repo, rel):
    # -z: without it git quotes non-ASCII names ("docs/h\303\251llo.md") and never matches rel
    return git(repo, "ls-files", "-z", "--", rel).split("\0") == [rel, ""]


def repo_root(repo):
    return os.path.realpath(git(repo or ".", "rev-parse", "--show-toplevel").strip())


def plan_moves(repo, paths):
    """Validate every path; return [(src_rel, dst_rel)]. Touches nothing."""
    docs = os.path.join(repo, "docs")
    archive = os.path.join(repo, ARCHIVE)
    if os.path.islink(archive) or os.path.islink(os.path.join(repo, INDEX)):
        raise Refused("%s or %s is a symlink" % (ARCHIVE, INDEX))
    moves, seen = [], set()
    for p in paths:
        if os.path.islink(p):
            raise Refused("%s: symlinks are not moved" % p)
        real = os.path.realpath(p)
        if not os.path.exists(real):
            raise Refused("%s: does not exist" % p)
        if not os.path.isfile(real):
            raise Refused("%s: not a regular file (list files one by one)" % p)
        if os.path.commonpath([real, docs]) != docs:
            raise Refused("%s: outside docs/" % p)
        if os.path.commonpath([real, archive]) == archive:
            raise Refused("%s: already in docs/archive/" % p)
        rel = os.path.relpath(real, repo)
        if rel in seen:
            raise Refused("%s: listed twice" % p)
        seen.add(rel)
        if "|" in rel or any(ord(c) < 32 or ord(c) == 127 for c in rel):
            raise Refused("%s: '|' and control characters in file names are not supported" % rel)
        if not tracked(repo, rel):
            raise Refused("%s: not tracked by git" % rel)
        if git(repo, "status", "--porcelain", "--", rel).strip():
            raise Refused("%s: has uncommitted changes" % rel)
        dst = ARCHIVE + "/" + os.path.relpath(rel, "docs")
        if os.path.lexists(os.path.join(repo, dst)) or git(repo, "ls-files", "-z", "--", dst):
            raise Refused("%s: destination %s already exists (disk or git index)" % (rel, dst))
        parent = os.path.dirname(os.path.join(repo, dst))
        while parent != repo:  # an existing ancestor that is not a real directory blocks the move
            if os.path.lexists(parent) and (os.path.islink(parent) or not os.path.isdir(parent)):
                raise Refused("%s: %s is not a plain directory" % (rel, os.path.relpath(parent, repo)))
            parent = os.path.dirname(parent)
        moves.append((rel, dst))
    if not moves:
        raise Refused("no paths given")
    return moves


def clean(text):
    text = "".join(" " if ord(c) < 32 or ord(c) == 127 else c for c in text)
    return " ".join(text.split()).replace("|", "/")


def read_or_none(path):
    if not os.path.lexists(path):
        return None
    with open(path, "rb") as f:
        return f.read()


def rollback(repo, done, index_path, old, old_mode, new_dirs):
    """Undo a partial run: INDEX back to `old` (None = absent), moves back, tmp gone,
    and the directories in new_dirs (made by this run) removed if empty.
    Returns a list of what could not be undone."""
    problems = []
    try:
        if read_or_none(index_path) != old:
            if os.path.lexists(index_path):
                os.remove(index_path)  # works on a read-only file; rewrite below
            if old is not None:
                with open(index_path, "wb") as f:
                    f.write(old)
                os.chmod(index_path, old_mode)
    except Exception as e:
        problems.append("%s not restored (%s)" % (INDEX, e))
    for src, dst in reversed(done):
        try:
            git(repo, "mv", "--", dst, src)
        except Exception:
            problems.append("%s still staged" % dst)
    try:
        if os.path.lexists(index_path + ".tmp"):
            os.remove(index_path + ".tmp")
    except Exception as e:
        problems.append("%s.tmp not removed (%s)" % (INDEX, e))
    for d in sorted(new_dirs, key=lambda x: x.count(os.sep), reverse=True):  # deepest first
        try:
            os.rmdir(d)
        except OSError as e:  # gone or not empty: leave it
            if e.errno not in (errno.ENOENT, errno.ENOTEMPTY, errno.EEXIST):
                problems.append("%s not removed (%s)" % (os.path.relpath(d, repo), e))
    return problems


def run(repo, session_id, scope, paths, dry_run=False, date=None, out=print):
    if not SESSION_RE.match(session_id):
        raise Refused("bad session id %r" % session_id)
    scope = clean(scope)
    if not scope:
        raise Refused("empty scope")
    date = date or datetime.date.today().isoformat()
    try:
        datetime.date.fromisoformat(date)
    except ValueError:
        raise Refused("bad date %r" % date)
    repo = repo_root(repo)
    index_path = os.path.join(repo, INDEX)
    if os.path.lexists(index_path) and not os.path.isfile(index_path):
        raise Refused("%s is not a regular file" % INDEX)
    moves = plan_moves(repo, [os.path.abspath(p) for p in paths])
    lines = ["- %s | %s | %s | %s" % (date, session_id, scope, dst) for _, dst in moves]
    tmp_path = index_path + ".tmp"
    if os.path.lexists(tmp_path):
        raise Refused("%s.tmp exists (left by an earlier run?); remove it first" % INDEX)
    old, old_mode = None, None
    if os.path.lexists(index_path):
        try:
            with open(index_path, "rb") as f:
                old = f.read()
            old_mode = stat.S_IMODE(os.stat(index_path).st_mode)
        except OSError as e:
            raise Refused("cannot read %s: %s" % (INDEX, e))
    prefix = ""
    if old is None:
        prefix = "# Archive index\n\nDate | session id | scope | path\n\n"
    elif old and not old.endswith(b"\n"):
        prefix = "\n"
    try:
        new = (prefix + "\n".join(lines) + "\n").encode("utf-8")
    except UnicodeEncodeError:
        raise Refused("scope or a file name cannot be written as UTF-8 (a lone surrogate?)")

    if dry_run:
        out("DRY RUN: nothing changed")
        for src, dst in moves:
            out("git mv -- %s %s" % (shlex.quote(src), shlex.quote(dst)))
        out("append to %s:" % INDEX)
        for line in lines:
            out("  " + line)
        return moves

    new_dirs = []  # directories this run will create; a rollback removes them if empty
    for _, dst in [(None, INDEX)] + moves:
        d, chain = os.path.dirname(os.path.join(repo, dst)), []
        while d != repo and not os.path.lexists(d):
            chain.append(d)
            d = os.path.dirname(d)
        new_dirs += [c for c in reversed(chain) if c not in new_dirs]
    done = []
    try:
        os.makedirs(os.path.join(repo, ARCHIVE), exist_ok=True)
        for src, dst in moves:
            os.makedirs(os.path.dirname(os.path.join(repo, dst)), exist_ok=True)
            git(repo, "mv", "--", src, dst)
            done.append((src, dst))
        # INDEX: write old + new bytes to a tmp file, then rename over INDEX in one step
        fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0), 0o666)
        with os.fdopen(fd, "wb") as f:
            if old_mode is not None:
                os.fchmod(f.fileno(), old_mode)  # keep a read-only INDEX read-only
            f.write((old or b"") + new)
        os.replace(tmp_path, index_path)
    except BaseException as e:  # Ctrl-C too: never leave anything half-archived
        problems = rollback(repo, done, index_path, old, old_mode, new_dirs)
        msg = "archive failed (%s: %s); rolled back" % (type(e).__name__, e)
        if problems:
            msg += "; COULD NOT roll back: %s" % "; ".join(problems)
        if not isinstance(e, Exception):
            if problems:
                print("refused: " + msg, file=sys.stderr)
            raise
        raise Refused(msg) from e
    out("Moved %d file(s). Nothing committed. Paths for the caller:" % len(moves))
    out("git add -- " + " ".join(shlex.quote(x) for x in [INDEX] + [dst for _, dst in moves]))
    out("(the old paths are already staged as renames: " + " ".join(shlex.quote(s) for s, _ in moves) + ")")
    return moves


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--session-id", required=True)
    ap.add_argument("--scope", required=True)
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--repo", help="repo path (default: repo containing the cwd)")
    ap.add_argument("--date", help="YYYY-MM-DD (default: today)")
    ap.add_argument("paths", nargs="+",
                    help="files under docs/ to archive (relative to --repo if given, else the cwd)")
    a = ap.parse_args(argv)
    try:
        paths = a.paths
        if a.repo:
            paths = [os.path.join(a.repo, p) for p in paths]  # absolute p wins in join
        run(a.repo, a.session_id, a.scope, paths, a.dry_run, a.date)
    except Refused as e:
        print("refused: %s" % e, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
