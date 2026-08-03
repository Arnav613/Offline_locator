#!/usr/bin/env python3
"""Plot a replay trace produced by tools/replay.dart.

    dart run tools/replay.dart --synthetic --csv build/trace.csv
    python tools/analyze.py build/trace.csv

Three panels, chosen because they answer the three questions that actually
decide whether the product works:

  1. Trajectory      - does the dead-reckoned path close back on itself?
  2. Drift vs time   - how fast does uncertainty grow between rendezvous?
  3. Tier timeline   - how much of the night is spent with a usable estimate?

Also reads the side-by-side CSV from tools/gpscheck.dart, detected by its
columns:

    dart run tools/gpscheck.dart logs/session.olog --csv build/gps.csv
    python tools/analyze.py build/gps.csv

which draws the two tracks over each other instead, plus error against time.
That pairing is the point: the number says how wrong, the picture says where and
in which direction, and a heading that rotates looks nothing like a step length
that is short even when both produce the same rms.

Falls back to a text summary when matplotlib is unavailable, so it stays useful
over SSH and in CI.
"""

from __future__ import annotations

import csv
import sys
from dataclasses import dataclass, field
from pathlib import Path


@dataclass
class Trace:
    t: list[float] = field(default_factory=list)
    self_x: list[float] = field(default_factory=list)
    self_y: list[float] = field(default_factory=list)
    heading: list[float] = field(default_factory=list)
    steps: list[int] = field(default_factory=list)
    motion: list[str] = field(default_factory=list)
    rel_sigma: list[float] = field(default_factory=list)
    tier: list[str] = field(default_factory=list)
    mag_accept: list[float] = field(default_factory=list)

    def __len__(self) -> int:
        return len(self.t)


def _f(row: dict, key: str, default: float = float("nan")) -> float:
    v = row.get(key, "")
    if v is None or v == "":
        return default
    try:
        return float(v)
    except ValueError:
        return default


def load(path: Path) -> Trace:
    tr = Trace()
    with path.open(newline="", encoding="utf-8") as fh:
        for row in csv.DictReader(fh):
            tr.t.append(_f(row, "t_s", 0.0))
            tr.self_x.append(_f(row, "self_x", 0.0))
            tr.self_y.append(_f(row, "self_y", 0.0))
            tr.heading.append(_f(row, "self_heading_deg", 0.0))
            tr.steps.append(int(_f(row, "steps", 0)))
            tr.motion.append(row.get("motion", "") or "unknown")
            tr.rel_sigma.append(_f(row, "rel_sigma_m"))
            tr.tier.append(row.get("tier", "") or "lost")
            tr.mag_accept.append(_f(row, "mag_accept_rate"))
    return tr


def summarize(tr: Trace) -> None:
    if not len(tr):
        print("empty trace")
        return

    duration = tr.t[-1] - tr.t[0]
    end_dist = (tr.self_x[-1] ** 2 + tr.self_y[-1] ** 2) ** 0.5

    print(f"samples      {len(tr)}")
    print(f"duration     {duration / 60:.1f} min")
    print(f"steps        {tr.steps[-1]}")
    print(f"end position ({tr.self_x[-1]:.2f}, {tr.self_y[-1]:.2f})  |{end_dist:.2f}| m")

    motions: dict[str, int] = {}
    for m in tr.motion:
        motions[m] = motions.get(m, 0) + 1
    total = len(tr.motion)
    print("motion mix   " + ", ".join(
        f"{k} {100 * v / total:.0f}%" for k, v in sorted(motions.items(), key=lambda kv: -kv[1])
    ))

    tiers: dict[str, int] = {}
    for x in tr.tier:
        tiers[x] = tiers.get(x, 0) + 1
    print("tier mix     " + ", ".join(
        f"{k} {100 * v / total:.0f}%" for k, v in sorted(tiers.items(), key=lambda kv: -kv[1])
    ))

    accepts = [a for a in tr.mag_accept if a == a]  # drop NaN
    if accepts:
        # Low is expected indoors and is not a fault. It quantifies how far the
        # heading estimate has to run on gyro alone between corrections.
        print(f"mag accepted {accepts[-1] * 100:.1f}%")

    # For a closed loop the true end position is the origin, so distance from
    # the origin at the end is exactly the accumulated drift.
    print()
    print(f"CLOSED-LOOP DRIFT (if this was a closed loop): {end_dist:.2f} m "
          f"over {duration / 60:.1f} min")


def plot(tr: Trace, path: Path) -> bool:
    try:
        import matplotlib.pyplot as plt
    except ImportError:
        # Plain ASCII: the Windows console defaults to cp1252 and mangles
        # anything else, and this project's primary dev machine is Windows.
        print("\n(matplotlib not installed - text summary only)")
        print("   pip install matplotlib")
        return False

    fig, axes = plt.subplots(1, 3, figsize=(16, 5))

    ax = axes[0]
    ax.plot(tr.self_x, tr.self_y, linewidth=1.2, color="#4c72b0")
    ax.plot([tr.self_x[0]], [tr.self_y[0]], "o", color="#55a868", markersize=9, label="start")
    ax.plot([tr.self_x[-1]], [tr.self_y[-1]], "X", color="#c44e52", markersize=11, label="end")
    ax.set_title("Dead-reckoned trajectory")
    ax.set_xlabel("east (m)")
    ax.set_ylabel("north (m)")
    ax.axis("equal")
    ax.grid(alpha=0.3)
    ax.legend()

    ax = axes[1]
    minutes = [t / 60 for t in tr.t]
    dist = [(x * x + y * y) ** 0.5 for x, y in zip(tr.self_x, tr.self_y)]
    ax.plot(minutes, dist, linewidth=1.2, color="#4c72b0", label="|position|")
    sigma = [s for s in tr.rel_sigma]
    if any(s == s for s in sigma):
        ax.plot(minutes, sigma, linewidth=1.2, color="#dd8452", label="relative sigma")
    ax.set_title("Distance from origin / uncertainty")
    ax.set_xlabel("minutes")
    ax.set_ylabel("metres")
    ax.grid(alpha=0.3)
    ax.legend()

    ax = axes[2]
    tier_order = ["ranged", "linked", "stale", "lost"]
    ax.plot(minutes, [tier_order.index(x) if x in tier_order else 3 for x in tr.tier],
            drawstyle="steps-post", linewidth=1.5, color="#8172b3")
    ax.set_yticks(range(len(tier_order)))
    ax.set_yticklabels(tier_order)
    ax.invert_yaxis()
    ax.set_title("Ranging tier over time")
    ax.set_xlabel("minutes")
    ax.grid(alpha=0.3)

    fig.suptitle(path.name)
    fig.tight_layout()

    out = path.with_suffix(".png")
    fig.savefig(out, dpi=130)
    print(f"\nSaved plot to {out}")
    try:
        plt.show()
    except Exception:
        pass
    return True


@dataclass
class GpsTrace:
    """A tools/gpscheck.dart CSV: both tracks, in the true frame."""

    t: list[float] = field(default_factory=list)
    gps_x: list[float] = field(default_factory=list)
    gps_y: list[float] = field(default_factory=list)
    pdr_x: list[float] = field(default_factory=list)
    pdr_y: list[float] = field(default_factory=list)
    err: list[float] = field(default_factory=list)
    acc: list[float] = field(default_factory=list)

    def __len__(self) -> int:
        return len(self.t)


def load_gps(path: Path) -> GpsTrace:
    tr = GpsTrace()
    with path.open(newline="", encoding="utf-8") as fh:
        for row in csv.DictReader(fh):
            # Unusable fixes carry no truth position. Kept out entirely rather
            # than plotted at the origin, which would draw a spike to (0, 0) and
            # read as a catastrophic error that never happened.
            if row.get("usable", "1") != "1":
                continue
            tr.t.append(_f(row, "t_s", 0.0))
            tr.gps_x.append(_f(row, "gps_x", 0.0))
            tr.gps_y.append(_f(row, "gps_y", 0.0))
            tr.pdr_x.append(_f(row, "pdr_x", 0.0))
            tr.pdr_y.append(_f(row, "pdr_y", 0.0))
            tr.err.append(_f(row, "err_m"))
            tr.acc.append(_f(row, "gps_acc_m"))
    return tr


def path_length(xs: list[float], ys: list[float], stride: float) -> float:
    """Distance along a track, counted only between points `stride` apart.

    Summing consecutive fixes does not measure distance walked. Independent
    scatter of sigma on each fix adds about sqrt(2)*sigma to every segment
    whether or not anyone moved, so a stationary hour accumulates kilometres.
    Decimating first removes the segments and with them the error; what is left
    is roughly (sigma/stride)^2, which is a few percent at four sigma.

    Mirrors GpsTruth._pathLength on the Dart side. If you change one, change both.
    """
    if len(xs) < 2:
        return 0.0
    total = 0.0
    ax, ay = xs[0], ys[0]
    for x, y in zip(xs[1:], ys[1:]):
        d = ((x - ax) ** 2 + (y - ay) ** 2) ** 0.5
        if d < stride:
            continue
        total += d
        ax, ay = x, y
    return total


def summarize_gps(tr: GpsTrace) -> None:
    if not len(tr):
        print("no usable GPS fixes in this trace")
        return

    errs = sorted(e for e in tr.err if e == e)
    duration = tr.t[-1] - tr.t[0]
    accs = [a for a in tr.acc if a == a]
    median_acc = sorted(accs)[len(accs) // 2] if accs else 3.0
    stride = max(8.0, 4.0 * median_acc)
    ground = path_length(tr.gps_x, tr.gps_y, stride)

    print(f"fixes        {len(tr)} over {duration / 60:.1f} min")
    print(f"ground       {ground:.0f} m walked (over {stride:.0f} m hops)")
    if accs:
        print(f"gps accuracy median +-{median_acc:.1f} m")
    if errs:
        rms = (sum(e * e for e in errs) / len(errs)) ** 0.5
        print()
        print(f"ERROR vs GPS {rms:.2f} m rms, "
              f"{errs[int(0.95 * (len(errs) - 1))]:.2f} m p95, {errs[-1]:.2f} m worst")
        if ground > 1:
            print(f"             {100 * rms / ground:.1f}% of distance walked")


def plot_gps(tr: GpsTrace, path: Path) -> bool:
    try:
        import matplotlib.pyplot as plt
    except ImportError:
        print("\n(matplotlib not installed - text summary only)")
        print("   pip install matplotlib")
        return False

    if not len(tr):
        return False

    fig, axes = plt.subplots(1, 2, figsize=(14, 6))

    # Both tracks in the true frame, on one pair of axes with equal aspect. The
    # aspect matters: an auto-scaled plot stretches one axis and turns a square
    # loop into a rectangle, which invents a step-length error that is not there.
    ax = axes[0]
    ax.plot(tr.gps_x, tr.gps_y, linewidth=3.5, color="#55a868", alpha=0.35, label="GPS (truth)")
    ax.plot(tr.pdr_x, tr.pdr_y, linewidth=1.4, color="#4c72b0", label="dead reckoning")
    ax.plot([tr.gps_x[0]], [tr.gps_y[0]], "o", color="#55a868", markersize=9)
    ax.plot([tr.pdr_x[-1]], [tr.pdr_y[-1]], "X", color="#c44e52", markersize=11, label="estimate ends")

    # Every tenth pairing, as a tie line. A fan of parallel ties is a constant
    # offset; ties that grow along the walk are drift; ties that rotate are a
    # heading error.
    for i in range(0, len(tr), max(1, len(tr) // 40)):
        ax.plot([tr.gps_x[i], tr.pdr_x[i]], [tr.gps_y[i], tr.pdr_y[i]],
                linewidth=0.6, color="#c44e52", alpha=0.45)

    ax.set_title("Dead reckoning vs GPS (aligned, rigid)")
    ax.set_xlabel("east (m)")
    ax.set_ylabel("north (m)")
    ax.axis("equal")
    ax.grid(alpha=0.3)
    ax.legend()

    ax = axes[1]
    minutes = [t / 60 for t in tr.t]
    ax.plot(minutes, tr.err, linewidth=1.3, color="#c44e52", label="error")
    # The reference's own noise floor. Error below this line is not measurable
    # as error at all, and reading it as one is how a good estimator gets tuned
    # into a worse one.
    if any(a == a for a in tr.acc):
        ax.plot(minutes, tr.acc, linewidth=1.0, color="#8c8c8c", linestyle="--",
                label="GPS accuracy (noise floor)")
    ax.set_title("Error against time")
    ax.set_xlabel("minutes")
    ax.set_ylabel("metres")
    ax.grid(alpha=0.3)
    ax.legend()

    fig.suptitle(path.name)
    fig.tight_layout()

    out = path.with_suffix(".png")
    fig.savefig(out, dpi=130)
    print(f"\nSaved plot to {out}")
    try:
        plt.show()
    except Exception:
        pass
    return True


def _is_gps_csv(path: Path) -> bool:
    with path.open(newline="", encoding="utf-8") as fh:
        header = fh.readline()
    return "gps_x" in header and "pdr_x" in header


def main(argv: list[str]) -> int:
    if len(argv) < 2:
        print(__doc__)
        return 2

    path = Path(argv[1])
    if not path.exists():
        print(f"error: {path} not found", file=sys.stderr)
        return 1

    if _is_gps_csv(path):
        gt = load_gps(path)
        summarize_gps(gt)
        plot_gps(gt, path)
        return 0

    tr = load(path)
    summarize(tr)
    plot(tr, path)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
