#!/usr/bin/env python3
"""
plot_blocstat.py -- Plot the evolution of Std, Min and Max (optionally Mean)
for any variable printed in GEM "BLOC STAT" sections of a model listing.

Parses lines such as:
  oe-00000-00000: -180TT1  Mean:  2.465350E+02 Std:  2.574519E+01 Min:[(1101,  75, 39)  1.935331E+02] Max:[(1328,  53, 80)  3.073632E+02]

Examples
  plot_blocstat.py out_hrdps.txt --list                 # list variables found
  plot_blocstat.py out_hrdps.txt -v TT1                 # -> blocstat_TT1.png
  plot_blocstat.py out_hrdps.txt -v TT1 URT1 HU:P --mean --csv
  plot_blocstat.py out_hrdps.txt -v TT1 --xaxis step -o tt1.pdf

Notes
  * Time axis: forecast hours using STEP_DT read from the listing (override
    with --dt); use --xaxis step to plot raw timestep numbers.
  * If the listing holds the same output twice (e.g. the launcher re-dumps
    rank 0's listing after an abort), duplicate copies are dropped.
    Genuinely different runs/restarts are plotted as separate lines.
"""
import argparse
import csv
import math
import re
import sys
from collections import OrderedDict

NUM = r"[-+]?(?:\d+\.?\d*(?:[EeDd][-+]?\d+)?|NaN|nan|Infinity|inf|-?\*+)"
STAT_RE = re.compile(
    r"^(?:\S+:\s)?\s*(?P<step>-?\d+)(?P<var>\S+?)\s+"
    r"Mean:\s*(?P<mean>" + NUM + r")\s+"
    r"Std:\s*(?P<std>" + NUM + r")\s+"
    r"Min:\[\(\s*(?P<minijk>[^)]*)\)\s*(?P<min>" + NUM + r")\s*\]\s+"
    r"Max:\[\(\s*(?P<maxijk>[^)]*)\)\s*(?P<max>" + NUM + r")\s*\]"
)
BLOC_RE = re.compile(r"BLOC STAT\s+(-?\d+)")
DT_RE = re.compile(r"\bSTEP_DT\s*=\s*([-+]?\d+\.?\d*(?:[EeDd][-+]?\d+)?)", re.I)


def fnum(s):
    try:
        return float(s.replace("D", "E").replace("d", "e"))
    except ValueError:
        return math.nan  # e.g. Fortran overflow '*******'


def parse(path, only_bloc=True):
    """Return (segments, dt). segments: list of OrderedDict var -> list of records."""
    segments, cur, prev_bloc, dt, in_bloc = [], None, None, None, False
    with open(path, errors="replace") as fh:
        for line in fh:
            if dt is None:
                m = DT_RE.search(line)
                if m:
                    dt = fnum(m.group(1))
            if "BLOC STAT" in line and "done" in line:
                in_bloc = False
                continue
            m = BLOC_RE.search(line)
            if m:
                in_bloc = True
                step = int(m.group(1))
                # New segment when the BLOC STAT step does not increase
                if cur is None or (prev_bloc is not None and step <= prev_bloc):
                    cur = OrderedDict()
                    segments.append(cur)
                prev_bloc = step
                continue
            if "Mean:" not in line or "Std:" not in line:
                continue
            if only_bloc and not in_bloc:
                continue
            m = STAT_RE.search(line)
            if not m:
                continue
            if cur is None:
                cur = OrderedDict()
                segments.append(cur)
            rec = dict(
                step=int(m.group("step")),
                mean=fnum(m.group("mean")),
                std=fnum(m.group("std")),
                min=fnum(m.group("min")),
                max=fnum(m.group("max")),
                minijk=re.sub(r"\s+", "", m.group("minijk")),
                maxijk=re.sub(r"\s+", "", m.group("maxijk")),
            )
            cur.setdefault(m.group("var"), []).append(rec)
    return segments, dt


def drop_duplicates(segments):
    """Remove segments whose content repeats an earlier segment (or a prefix of it)."""
    kept = []
    for seg in segments:
        dup = False
        for k in kept:
            common = set(seg) & set(k)
            if not common:
                continue
            same = True
            for v in common:
                a = {(r["step"], r["mean"], r["std"], r["min"], r["max"]) for r in seg[v]}
                b = {(r["step"], r["mean"], r["std"], r["min"], r["max"]) for r in k[v]}
                if not (a <= b or b <= a):
                    same = False
                    break
            if same:
                dup = True
                # keep the longer of the two copies
                for v in seg:
                    if len(seg[v]) > len(k.get(v, [])):
                        k[v] = seg[v]
                break
        if not dup:
            kept.append(seg)
    return kept


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("listing", help="GEM model listing file")
    ap.add_argument("-v", "--var", nargs="+", help="BLOC STAT variable name(s), e.g. TT1 URT1 HU:P")
    ap.add_argument("-l", "--list", action="store_true", help="list variables found and exit")
    ap.add_argument("-o", "--output", help="output image (single variable) or filename prefix "
                    "(several variables). Default: blocstat_<VAR>.png")
    ap.add_argument("--mean", action="store_true", help="add a Mean panel")
    ap.add_argument("--csv", action="store_true", help="also write the parsed values to CSV")
    ap.add_argument("--xaxis", choices=["hour", "step"], default="hour", help="x axis (default: hour)")
    ap.add_argument("--dt", type=float, help="timestep length in seconds (default: STEP_DT from listing)")
    ap.add_argument("--keep-duplicates", action="store_true",
                    help="do not drop repeated copies of the same output")
    ap.add_argument("--all-stats", action="store_true",
                    help="also use statistics lines printed outside BLOC STAT sections (e.g. at input)")
    ap.add_argument("--show", action="store_true", help="open an interactive window")
    a = ap.parse_args()

    segments, dt = parse(a.listing, only_bloc=not a.all_stats)
    if not segments:
        sys.exit("No BLOC STAT lines found in %s" % a.listing)
    n_raw = len(segments)
    if not a.keep_duplicates:
        segments = drop_duplicates(segments)
    if a.dt:
        dt = a.dt

    allvars = list(OrderedDict.fromkeys(v for s in segments for v in s))
    if a.list or not a.var:
        print("Variables in BLOC STAT (%d run segment(s)%s):" % (
            len(segments), ", %d duplicate copy(ies) dropped" % (n_raw - len(segments)) if n_raw > len(segments) else ""))
        for v in allvars:
            n = max(len(s.get(v, [])) for s in segments)
            print("  %-8s %4d prints" % (v, n))
        if not a.var:
            print("\nUse -v VAR to plot.")
        return

    import matplotlib
    if not a.show:
        matplotlib.use("Agg")
    import matplotlib.pyplot as plt

    use_hours = a.xaxis == "hour" and dt and dt > 0
    if a.xaxis == "hour" and not use_hours:
        print("STEP_DT not found; plotting against timestep (use --dt to set it).", file=sys.stderr)

    def xval(step):
        return step * dt / 3600.0 if use_hours else step

    stats = (["mean"] if a.mean else []) + ["std", "min", "max"]
    labels = {"mean": "Mean", "std": "Std", "min": "Min", "max": "Max"}
    colors = ["#2a6fdb", "#e07b39", "#2e9e6a", "#b03a8c", "#6b6b6b"]

    for var in a.var:
        if var not in allvars:
            print("Variable '%s' not found. Available: %s" % (var, " ".join(allvars)), file=sys.stderr)
            continue
        segs = [s[var] for s in segments if var in s]
        fig, axes = plt.subplots(len(stats), 1, figsize=(10, 2.6 * len(stats) + 1), sharex=True)
        for k, st in enumerate(stats):
            ax = axes[k]
            for i, recs in enumerate(segs):
                ax.plot([xval(r["step"]) for r in recs], [r[st] for r in recs],
                        marker="o", ms=3, lw=1.5, color=colors[i % len(colors)],
                        label=("Run segment %d" % (i + 1)) if len(segs) > 1 else None)
            ax.set_ylabel(labels[st])
            ax.grid(alpha=0.3)
            if use_hours:
                ax.axvline(0, color="grey", lw=0.8, ls=":")
        if len(segs) > 1:
            axes[0].legend(frameon=False)
        axes[-1].set_xlabel("Forecast hour (STEP_DT = %g s)" % dt if use_hours else "Timestep")
        fig.suptitle("BLOC STAT — %s" % var, fontsize=13)
        fig.tight_layout()

        safe = re.sub(r"[^A-Za-z0-9_.-]", "_", var)
        if a.output and len(a.var) == 1:
            out = a.output
        elif a.output:
            out = "%s_%s.png" % (a.output.rsplit(".", 1)[0], safe)
        else:
            out = "blocstat_%s.png" % safe
        fig.savefig(out, dpi=130)
        print("Wrote", out)

        if a.csv:
            cout = out.rsplit(".", 1)[0] + ".csv"
            with open(cout, "w", newline="") as fh:
                w = csv.writer(fh)
                w.writerow(["segment", "step", "hour", "mean", "std", "min", "min_ijk", "max", "max_ijk"])
                for i, recs in enumerate(segs, 1):
                    for r in recs:
                        w.writerow([i, r["step"], r["step"] * dt / 3600.0 if dt else "",
                                    r["mean"], r["std"], r["min"], r["minijk"], r["max"], r["maxijk"]])
            print("Wrote", cout)
    if a.show:
        plt.show()


if __name__ == "__main__":
    main()
