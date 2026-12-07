#!/usr/bin/env python3
"""Plot the memory/perf benchmark matrix as a grouped bar chart.

    plot-bench.py [results.csv] [out.png]

Reads build/bench-results.csv (from scripts/bench/bench-memory.sh) and writes
docs/bench.png: host RAM used + KSM saved + zram compressed per setting, plus
guest throughput. Colours and a dark-neutral background read on light or dark.

Refuses (non-zero exit, no chart) rather than plot a verdict the data cannot
support: a blank or non-numeric counter cell, a missing baseline row, a partial
sweep (duplicate state+rep, or reps that do not cover the same states), or a
legacy CSV without rep/cluster/pods/secs columns. A blank cell is a collector
failure, not a zero: plotting it as 0 would invent a 100% regression or saving.
"""

import csv
import sys
from collections import defaultdict
from pathlib import Path

import matplotlib as mpl

# The headless backend must be selected before pyplot is imported.
mpl.use("Agg")

import matplotlib.pyplot as plt

ROOT = Path(__file__).resolve().parent.parent
REQUIRED = (
    "state",
    "rep",
    "vm_rss_mib",
    "ksm_saved_mib",
    "zram_data_mib",
    "zram_compr_mib",
    "swap_used_mib",
    "perf_ops_s",
    "cluster",
    "pods",
    "secs",
    "host",
)
# Integer MiB / throughput columns that must carry a real counter value.
NUMERIC = (
    "vm_rss_mib",
    "ksm_saved_mib",
    "zram_data_mib",
    "zram_compr_mib",
    "swap_used_mib",
    "perf_ops_s",
    "pods",
    "secs",
)
MIB_PER_GIB = 1024
BAR_W = 0.2  # one of four bars per group
LABEL_FLOOR_GIB = 0.5  # don't label savings smaller than this
DPI = 130


def fail(msg: str) -> None:
    sys.exit(f"plot-bench: refusing to plot: {msg}")


def col(row: dict[str, str], key: str, where: str) -> int:
    """Parse a required counter; blank means the collector failed, not zero."""
    v = (row.get(key) or "").strip()
    if not v:
        fail(f"blank {key} for state {where!r} (collector failure is not 0)")
    try:
        return int(float(v))
    except ValueError:
        fail(f"non-numeric {key}={v!r} for state {where!r}")
    msg = "unreachable"
    raise AssertionError(msg)  # fail() exits; satisfies type checkers


def main() -> None:
    src = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "build" / "bench-results.csv"
    out = Path(sys.argv[2]) if len(sys.argv) > 2 else ROOT / "docs" / "bench.png"

    if not src.is_file():
        sys.exit(f"no such file: {src}")
    with src.open(encoding="utf-8") as fh:
        rows = list(csv.DictReader(fh))
    if not rows:
        sys.exit(f"no data rows in {src}")
    missing = set(REQUIRED) - rows[0].keys()
    if missing:
        sys.exit(
            f"{src}: missing columns {sorted(missing)}; "
            "regenerate with scripts/bench/bench-memory.sh (legacy CSVs are refused)"
        )

    # Every row must name its state/rep and carry real counters.
    for r in rows:
        if not (r.get("state") or "").strip():
            fail("row with blank state")
        rep = (r.get("rep") or "").strip()
        if not rep or not rep.lstrip("-").isdigit():
            fail(f"state {r['state']!r} has blank/non-numeric rep {rep!r}")
        for key in NUMERIC:
            col(r, key, r["state"])

    # Partial-sweep check: no duplicate (state, rep), and every rep must cover
    # the same state set. A sweep missing a state (or a rep missing it) would
    # otherwise plot as if that setting had been measured.
    seen: set[tuple[str, str]] = set()
    by_rep: dict[str, set[str]] = defaultdict(set)
    for r in rows:
        skey = (r["state"], r["rep"])
        if skey in seen:
            fail(f"duplicate row for state {r['state']!r} rep {r['rep']!r}")
        seen.add(skey)
        by_rep[r["rep"]].add(r["state"])
    states_by_rep = list(by_rep.values())
    if any(s != states_by_rep[0] for s in states_by_rep):
        fail(f"partial sweep: reps cover different states {dict(by_rep)}")

    # Workload identity must be single-valued: rows from different clusters,
    # pod counts, run lengths or hosts are not one comparison.
    for key in ("cluster", "pods", "secs", "host"):
        vals = {(r.get(key) or "").strip() for r in rows}
        if len(vals) != 1:
            fail(f"mixed {key} values {sorted(vals)}; rows are not one comparison")

    # Aggregate reps per state: mean footprint/perf, spread shown as error.
    # Single pass (was: agg()/agg_raw() rescanned all rows x states x keys,
    # re-parsing each counter once per aggregation). Values are already
    # validated by the NUMERIC loop above, so col() here only converts.
    order: list[str] = []
    by_state: dict[str, dict[str, list[float]]] = {}
    for r in rows:
        s = r["state"]
        if s not in by_state:
            order.append(s)
            by_state[s] = {
                k: [] for k in ("vm_rss_mib", "zram_compr_mib", "ksm_saved_mib", "perf_ops_s")
            }
        for key in by_state[s]:
            by_state[s][key].append(float(col(r, key, s)))
    # Baseline first in derivation only; keep file order for display, but the
    # "saved" bars are meaningless without an explicit baseline row.
    if not any(s.startswith("baseline") for s in order):
        fail(f"no baseline row in states {order}; refusing to invent one from the first row")

    def mean(xs: list[float]) -> float:
        return sum(xs) / len(xs)

    def spread(xs: list[float]) -> float:
        return (max(xs) - min(xs)) / 2 if len(xs) > 1 else 0.0

    rss = [mean(by_state[s]["vm_rss_mib"]) / MIB_PER_GIB for s in order]
    zsw = [mean(by_state[s]["zram_compr_mib"]) / MIB_PER_GIB for s in order]
    ksm = [mean(by_state[s]["ksm_saved_mib"]) / MIB_PER_GIB for s in order]
    perf = [mean(by_state[s]["perf_ops_s"]) for s in order]
    perf_err = [spread(by_state[s]["perf_ops_s"]) for s in order]
    # True memory cost: resident VM pages plus the cold pages held compressed in zram.
    # vm_rss alone undercounts zram states (squeezed pages left RSS but still cost RAM).
    used = [r + z for r, z in zip(rss, zsw, strict=True)]

    baseline = used[order.index(next(s for s in order if s.startswith("baseline")))]
    saved = [baseline - u for u in used]
    reps = sorted(by_rep, key=int)
    cluster = next(iter({r["cluster"] for r in rows}))
    pods = next(iter({r["pods"] for r in rows}))
    secs = next(iter({r["secs"] for r in rows}))
    host = next(iter({r["host"] for r in rows}))

    x = range(len(order))
    fig, (ax1, ax2) = plt.subplots(1, 2, figsize=(max(12, len(order) * 1.5), 5))
    fig.suptitle(
        f"vmetal-openshift: memory optimization "
        f"({cluster}, {pods} pods, openssl {secs}s, {len(reps)} rep(s), host {host})",
        fontsize=13,
        weight="bold",
    )

    ax1.bar(
        [i - 1.5 * BAR_W for i in x],
        used,
        BAR_W,
        label="memory footprint, RSS + zram (GiB)",
        color="#ef4444",
    )
    ax1.bar(
        [i - 0.5 * BAR_W for i in x],
        saved,
        BAR_W,
        label="RAM saved vs baseline (GiB)",
        color="#f59e0b",
    )
    ax1.bar([i + 0.5 * BAR_W for i in x], ksm, BAR_W, label="KSM merged (GiB)", color="#10b981")
    ax1.bar(
        [i + 1.5 * BAR_W for i in x], zsw, BAR_W, label="zram compressed (GiB)", color="#6366f1"
    )
    ax1.set_xticks(list(x))
    ax1.set_xticklabels(order, rotation=30, ha="right", fontsize=8)
    ax1.set_ylabel("GiB")
    ax1.set_title("Memory (mean over reps)")
    ax1.legend(fontsize=8)
    ax1.grid(axis="y", alpha=0.3)
    for i, v in zip(x, saved, strict=True):
        if v > LABEL_FLOOR_GIB:
            ax1.text(
                i - 0.5 * BAR_W,
                v,
                f"{v:.0f}",
                ha="center",
                va="bottom",
                fontsize=7,
                color="#92400e",
            )

    ax2.bar(
        list(x),
        perf,
        0.5,
        color="#f59e0b",
        yerr=perf_err,
        capsize=3,
        error_kw={"elinewidth": 1},
    )
    ax2.set_xticks(list(x))
    ax2.set_xticklabels(order, rotation=30, ha="right", fontsize=8)
    ax2.set_ylabel("openssl sha256 throughput, k/s (higher = better, mean ± rep half-spread)")
    ax2.set_title("Guest performance")
    ax2.grid(axis="y", alpha=0.3)
    for i, v in zip(x, perf, strict=True):
        ax2.text(i, v, f"{v:,.0f}", ha="center", va="bottom", fontsize=7)

    fig.tight_layout(rect=(0, 0, 1, 0.95))
    out.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(out, dpi=DPI, bbox_inches="tight")
    print(f"wrote {out}")


if __name__ == "__main__":
    main()
