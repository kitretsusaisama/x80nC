#!/usr/bin/env python3
"""Independent verifier for generated history. Read-only, never mutates.

Checks: exact count, both date headers, timezone offset, window containment,
monotonic ordering, message format, day-complete coverage floor and ceiling,
file-change presence, ancestry and git fsck.

Exit 0 = PASS, 1 = FAIL.
"""
import argparse
import json
import re
import subprocess
import sys
from datetime import date, datetime, timedelta, timezone

TZ = timezone(timedelta(hours=5, minutes=30))
EXPECTED_OFFSET = "+0530"
MSG_RE = re.compile(
    r"^(feat|fix|chore|docs|refactor|test|perf|build|ci|style)\([\w-]+\): .+"
)


def git_run(repo, *args, check=True, input_text=None):
    r = subprocess.run(
        ("git", "-C", repo) + args,
        input=input_text,
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    if check and r.returncode:
        raise SystemExit(f"git {' '.join(args)} failed: {r.stderr.strip()}")
    return r


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo", default=".")
    ap.add_argument("--base", default="", help="commit before generation; empty = whole branch")
    ap.add_argument("--branch", default="")
    ap.add_argument("--config", default="config.json")
    ap.add_argument("--out", default="verification-report.json")
    a = ap.parse_args()

    def git(*args, check=True):
        return git_run(a.repo, *args, check=check).stdout

    with open(a.config, encoding="utf-8-sig") as fh:
        cfg = json.load(fh)

    if not git("rev-parse", "--git-dir", check=False).strip():
        raise SystemExit("not a git repository")

    branch = a.branch or cfg.get("branch") or ""
    if not branch:
        branch = git("symbolic-ref", "--short", "HEAD").strip()

    start = datetime.fromisoformat(cfg["start_date"]).replace(tzinfo=TZ).timestamp()
    end = datetime.fromisoformat(cfg["end_date"]).replace(tzinfo=TZ).timestamp()
    total = int(cfg["total_commits"])
    floor = int(cfg["coverage"]["min_per_day"])
    ceiling = int(cfg["coverage"]["max_per_day"])
    root = cfg.get("history_root", "history") + "/"

    failures = []
    def bad(code, detail):
        failures.append({"code": code, "detail": detail})

    rev = f"{a.base}..{branch}" if a.base else branch
    shas = git("rev-list", "--reverse", rev).split()

    if len(shas) != total:
        bad("count", f"expected {total} new commits, found {len(shas)}")

    prev_author = 0
    prev_committer = 0
    bad_offsets = 0
    out_of_range = 0
    bad_messages = 0
    per_day = {}

    if shas:
        proc = subprocess.run(
            ("git", "-C", a.repo, "cat-file", "--batch"),
            input=("\n".join(shas) + "\n").encode("ascii"),
            capture_output=True,
        )
        if proc.returncode:
            raise SystemExit(f"git cat-file --batch failed: {proc.stderr.decode('utf-8', 'replace').strip()}")
        buf = proc.stdout
        pos = 0
        for sha in shas:
            nl = buf.find(b"\n", pos)
            if nl == -1:
                bad("parse", sha)
                break
            header = buf[pos:nl].decode("ascii", "replace").split()
            pos = nl + 1
            if len(header) < 3 or header[1] != "commit":
                bad("parse", sha)
                continue
            size = int(header[2])
            raw = buf[pos : pos + size].decode("utf-8", "replace")
            pos += size + 1  # skip trailing LF

            am = re.search(r"^author .* (\d+) ([+-]\d{4})$", raw, re.M)
            cm = re.search(r"^committer .* (\d+) ([+-]\d{4})$", raw, re.M)
            if not (am and cm):
                bad("parse", sha)
                continue

            at, ct = int(am.group(1)), int(cm.group(1))
            if am.group(2) != EXPECTED_OFFSET or cm.group(2) != EXPECTED_OFFSET:
                bad_offsets += 1
            if not (start <= at <= end) or not (start <= ct <= end):
                out_of_range += 1
            if at < prev_author:
                bad("author-order", sha)
            if ct < prev_committer:
                bad("committer-order", sha)
            prev_author, prev_committer = at, ct

            subject = raw.split("\n\n", 1)[1].split("\n", 1)[0]
            if not MSG_RE.match(subject):
                bad_messages += 1

            day = datetime.fromtimestamp(at, TZ).date().isoformat()
            per_day[day] = per_day.get(day, 0) + 1

    if bad_offsets:
        bad("timezone", f"{bad_offsets} commits not at {EXPECTED_OFFSET}")
    if out_of_range:
        bad("range", f"{out_of_range} commits outside the configured window")
    if bad_messages:
        bad("message", f"{bad_messages} subjects fail the conventional format")

    # day-complete coverage
    first = date.fromisoformat(cfg["start_date"][:10])
    last = date.fromisoformat(cfg["end_date"][:10])
    expected_days = (last - first).days + 1
    missing = expected_days - len(per_day)
    if missing:
        bad("coverage", f"{missing} of {expected_days} days have no commits")
    for day, n in per_day.items():
        if n < floor:
            bad("floor", f"{day}: {n} commits < floor {floor}")
        if n > ceiling:
            bad("ceiling", f"{day}: {n} commits > ceiling {ceiling}")

    # every commit must touch a file under the history root
    names = git("log", "--format=", "--name-only", rev)
    touched = sum(1 for line in names.splitlines() if line.startswith(root))
    if touched < len(shas):
        bad("files", f"only {touched} path changes for {len(shas)} commits")

    if git("rev-parse", "--verify", f"{branch}:{root}latest.txt", check=False).strip() == "":
        bad("latest", f"{root}latest.txt missing from tip")

    fsck = git("fsck", "--no-progress", "--no-dangling", check=False).strip()
    if fsck:
        bad("fsck", fsck.splitlines()[:5])

    if a.base and git_run(a.repo, "merge-base", "--is-ancestor", a.base, branch, check=False).returncode != 0:
        bad("ancestry", "base is not an ancestor of the branch")

    report = {
        "branch": branch,
        "base": a.base,
        "expected_commits": total,
        "found_commits": len(shas),
        "days_expected": expected_days,
        "days_covered": len(per_day),
        "min_per_day": min(per_day.values()) if per_day else 0,
        "max_per_day": max(per_day.values()) if per_day else 0,
        "mean_per_day": round(len(shas) / max(1, len(per_day)), 2),
        "bad_offsets": bad_offsets,
        "out_of_range": out_of_range,
        "bad_messages": bad_messages,
        "verdict": "PASS" if not failures else "FAIL",
        "failure_count": len(failures),
        "failures": failures[:200],
    }

    with open(a.out, "w") as fh:
        json.dump(report, fh, indent=2)

    summary = {k: v for k, v in report.items() if k != "failures"}
    print(json.dumps(summary, indent=2))
    for f in failures[:25]:
        print(f"FAIL {f['code']}: {f['detail']}", file=sys.stderr)

    return 0 if not failures else 1


if __name__ == "__main__":
    sys.exit(main())