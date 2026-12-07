#!/usr/bin/env python3
"""Deterministic day-complete history plan generator.

Every calendar day in the window receives at least `coverage.min_per_day`
commits so the contribution graph has no holes. Extra volume is allocated by
weekday/burst weights via the largest-remainder method under a hard ceiling,
then spread inside an active-hours curve with a minimum spacing.

Output: TSV, one commit per line.
  idx <TAB> epoch <TAB> offset <TAB> iso <TAB> path <TAB> type <TAB> scope <TAB> subject
"""
import argparse
import json
import sys
from datetime import datetime, timedelta, timezone

TZ = timezone(timedelta(hours=5, minutes=30))
OFFSET = "+0530"


class Lcg:
    """Numerical Recipes LCG. Reproducible across runs and platforms."""

    __slots__ = ("s",)

    def __init__(self, seed):
        self.s = seed % 4294967296 or 2463534242

    def next(self):
        self.s = (1664525 * self.s + 1013904223) % 4294967296
        return self.s / 4294967296.0

    def pick(self, seq):
        return seq[int(self.next() * len(seq))]


def spread(total, weights, floor, ceiling):
    """Largest-remainder allocation of `total` across `weights`, clamped."""
    n = len(weights)
    counts = [floor] * n
    remaining = total - sum(counts)
    if remaining < 0:
        raise SystemExit(f"infeasible: floor needs {sum(counts)} > {total}")

    if ceiling * n < total:
        raise SystemExit(f"infeasible: ceiling needs {ceiling * n} < {total}")
    guard = 0
    while remaining > 0:
        guard += 1
        if guard > 10000:
            raise SystemExit("allocation did not converge")
        open_idx = [i for i in range(n) if counts[i] < ceiling]
        if not open_idx:
            break
        sum_w = sum(weights[i] for i in open_idx)
        if sum_w <= 0:
            break
        quota = {i: remaining * weights[i] / sum_w for i in open_idx}
        added = 0
        for i in open_idx:
            q = min(int(quota[i]), ceiling - counts[i])
            counts[i] += q
            added += q
        remaining -= added
        if added == 0:
            ranked = sorted(open_idx, key=lambda k: -quota[k])[:remaining]
            for i in ranked:
                counts[i] += 1
                remaining -= 1
    return counts


def offsets_in(count, span, min_iv, rng):
    """Strictly increasing offsets in [0, span] with gaps >= min_iv."""
    if count <= 1:
        return [0]
    gaps = count - 1
    min_iv = min(min_iv, span // gaps)
    slack = span - gaps * min_iv
    cap = min_iv + max(1, 3 * (slack // gaps + 1))
    window = min(cap - min_iv, 2 * (slack / gaps)) or 1

    g = [min_iv + int(rng.next() * window) for _ in range(gaps)]
    resid = slack - sum(x - min_iv for x in g)

    i = 0
    while resid > 0:
        if g[i] < cap:
            g[i] += 1
            resid -= 1
        i = (i + 1) % gaps
    i = 0
    while resid < 0:
        if g[i] > min_iv:
            g[i] -= 1
            resid += 1
        i = (i + 1) % gaps

    out = [0]
    t = 0
    for x in g:
        t += x
        out.append(t)
    return out


def build(cfg):
    cov = cfg["coverage"]
    total = int(cfg["total_commits"])
    min_iv = int(cfg["min_interval_seconds"])
    h0 = int(cfg["active_hours"]["start"])
    h1 = int(cfg["active_hours"]["end"])
    root = cfg.get("history_root", "history")
    areas = cfg["areas"]
    seed = int(cfg["seed"])

    start = datetime.fromisoformat(cfg["start_date"]).replace(tzinfo=TZ)
    end = datetime.fromisoformat(cfg["end_date"]).replace(tzinfo=TZ)
    if end <= start:
        raise SystemExit("end_date must be after start_date")

    span_days = (end.date() - start.date()).days + 1
    days = [start.date() + timedelta(days=i) for i in range(span_days)]
    floor = int(cov["min_per_day"])
    ceiling = int(cov["max_per_day"])
    if floor * span_days > total:
        raise SystemExit(
            f"infeasible: {span_days} days x {floor} floor = {floor * span_days} > {total}"
        )

    rng = Lcg(seed)

    bursts = set()
    target_bursts = min(int(cov["burst_days"]), span_days)
    while len(bursts) < target_bursts:
        bursts.add(int(rng.next() * span_days))

    weights = []
    for i, d in enumerate(days):
        w = cov["weekend_factor"] if d.weekday() >= 5 else 1.0
        if i in bursts:
            w *= cov["burst_multiplier"]
        weights.append(w)

    counts = spread(total, weights, floor, ceiling)

    rows = []
    idx = 0
    for day, n in zip(days, counts):
        if n == 0:
            continue
        day0 = datetime(day.year, day.month, day.day, tzinfo=TZ).timestamp()
        lo = int(day0 + h0 * 3600 + rng.next() * 5400)
        hi = int(day0 + h1 * 3600 - rng.next() * 5400)
        hi = max(hi, lo + n * min_iv)
        hi = min(hi, int(day0) + 86399)
        if hi <= lo:
            hi = int(day0) + 86399

        for off in offsets_in(n, hi - lo, min_iv, rng):
            idx += 1
            ts = lo + off
            local = datetime.fromtimestamp(ts, TZ)
            iso = local.strftime("%Y-%m-%dT%H:%M:%S")
            ty = rng.pick(cfg["message_types"])
            sc = rng.pick(cfg["message_scopes"])
            su = rng.pick(cfg["message_subjects"])
            msg = (
                cfg["message_template"]
                .replace("{type}", ty)
                .replace("{scope}", sc)
                .replace("{subject}", su)
            )
            path = f"{root}/{areas.get(ty, 'src')}/{local:%Y/%m}/c{idx:06d}.txt"
            rows.append(
                "\t".join([str(idx), str(ts), OFFSET, iso, path, ty, sc, msg])
            )

    monthly = {}
    for day, n in zip(days, counts):
        monthly[f"{day:%Y-%m}"] = monthly.get(f"{day:%Y-%m}", 0) + n

    populated = [n for n in counts if n > 0]
    weekday = [n for d, n in zip(days, counts) if d.weekday() < 5]
    weekend = [n for d, n in zip(days, counts) if d.weekday() >= 5]

    stats = {
        "days_in_window": span_days,
        "days_populated": len(populated),
        "zero_days": span_days - len(populated),
        "total_commits": len(rows),
        "floor": floor,
        "ceiling": ceiling,
        "min_per_day": min(populated) if populated else 0,
        "max_per_day": max(populated) if populated else 0,
        "mean_per_day": round(len(rows) / max(1, len(populated)), 2),
        "weekday_mean": round(sum(weekday) / max(1, len(weekday)), 2),
        "weekend_mean": round(sum(weekend) / max(1, len(weekend)), 2),
        "burst_days": len(bursts),
        "months_covered": len(monthly),
        "monthly": dict(sorted(monthly.items())),
        "seed": seed,
    }
    return rows, stats


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--stats", required=True)
    a = ap.parse_args()

    with open(a.config, encoding="utf-8-sig") as fh:
        cfg = json.load(fh)

    rows, stats = build(cfg)

    with open(a.out, "w", newline="\n") as fh:
        fh.write("\n".join(rows))
        fh.write("\n")
    with open(a.stats, "w") as fh:
        json.dump(stats, fh, indent=2)

    print(
        f"plan: {stats['total_commits']} commits over {stats['days_populated']}"
        f"/{stats['days_in_window']} days "
        f"({stats['min_per_day']}..{stats['max_per_day']}/day, "
        f"{stats['burst_days']} bursts, zero_days={stats['zero_days']})"
    )
    if stats["zero_days"]:
        print(f"WARNING: {stats['zero_days']} days have no commits", file=sys.stderr)


if __name__ == "__main__":
    main()