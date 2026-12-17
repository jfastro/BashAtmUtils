#!/usr/bin/env python3
"""
plot_blocstat.py -- Plot the evolution of Std, Min and Max (optionally Mean)
for any variable printed in GEM "BLOC STAT" sections of one or more model
listings. Several listings are overlaid on the same panels for comparison.

Parses lines such as:
  oe-00000-00000: -180TT1  Mean:  2.465350E+02 Std:  2.574519E+01 Min:[(1101,  75, 39)  1.935331E+02] Max:[(1328,  53, 80)  3.073632E+02]

Examples
  plot_blocstat.py out_hrdps.txt --list                 # list variables found
  plot_blocstat.py out_hrdps.txt -v TT1                 # -> blocstat_TT1.png
  plot_blocstat.py out_hrdps.txt -v TT1 URT1 HU:P --mean --csv
  plot_blocstat.py out_hrdps.txt -v TT1 --xaxis step -o tt1.pdf

Comparing listings
  plot_blocstat.py ctrl.txt exp1.txt -v TT1 --labels CTRL EXP1
  plot_blocstat.py -f listings.txt -v TT1 URT1
  plot_blocstat.py -f listings.txt --diff -v TT1        # also plot minus 1st listing

Printing values in the terminal
  plot_blocstat.py out_hrdps.txt -v TT1 -p              # table + plot
  plot_blocstat.py out_hrdps.txt -v TT1 URT1 -p --no-plot
  plot_blocstat.py -f listings.txt -v TT1 -p --diff --no-plot   # adds differences

  listings.txt: one listing per line, an optional label after the path
  (separated by whitespace), blank lines and '#' comments ignored. Paths
  that are relative are taken relative to the list file. Example:
      # path                                      label
      /home/me/runs/ctrl/out_hrdps.txt            CTRL
      /home/me/runs/nudge_e25/out_hrdps.txt       NUDGE e25
      ../other/out_hrdps.txt

Notes
  * Time axis: forecast hours using STEP_DT read from each listing (override
    with --dt); use --xaxis step to plot raw timestep numbers.
  * If a listing holds the same output twice (e.g. the launcher re-dumps
    rank 0's listing after an abort), duplicate copies are dropped.
    Genuinely different runs/restarts inside one listing are plotted as
    separate lines ("label #2", ...).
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


def read_list_file(path):
    """Read 'path [label]' lines from a text file."""
    import os
    base = os.path.dirname(os.path.abspath(path))
    out = []
    with open(path) as fh:
        for line in fh:
            line = line.split("#", 1)[0].strip()
            if not line:
                continue
            parts = line.split(None, 1)
            p = os.path.expanduser(os.path.expandvars(parts[0]))
            if not os.path.isabs(p):
                p = os.path.join(base, p)
            out.append((p, parts[1].strip() if len(parts) > 1 else None))
    return out


def default_label(path, all_paths):
    """Shortest trailing part of the path that tells the listings apart."""
    import os
    parts = os.path.normpath(path).split(os.sep)
    others = [os.path.normpath(p).split(os.sep) for p in all_paths if p != path]
    for n in range(1, len(parts) + 1):
        tail = parts[-n:]
        if all(o[-n:] != tail for o in others):
            return os.sep.join(tail)
    return path


def fmt(v):
    return "%13s" % "NaN" if v != v else "%13.6E" % v


def print_table(var, ser, do_diff, use_hours, with_mean=True):
    """Print the values of one variable at each time, one table per series."""
    ref = ser[0]
    ref_by_step = {r["step"]: r for r in ref["data"][var]}
    tcol = "Hour" if use_hours else ""
    for i, s in enumerate(ser):
        diff = do_diff and i > 0
        title = "BLOC STAT %s -- %s" % (var, s["label"])
        if diff:
            title += "   (d = minus %s)" % ref["label"]
        print("\n" + title)
        hdr = "%7s %8s" % ("Step", tcol)
        hdr += "".join(" %13s" % h for h in (["Mean"] if with_mean else []) + ["Std", "Min"])
        hdr += " %-16s %13s %-16s" % ("  Min at (i,j,k)", "Max", "  Max at (i,j,k)")
        if diff:
            hdr += "".join(" %13s" % h for h in (["dMean"] if with_mean else []) + ["dStd", "dMin", "dMax"])
        print(hdr)
        print("-" * len(hdr))
        for r in s["data"][var]:
            hour = "%8.2f" % (r["step"] * s["dt"] / 3600.0) if use_hours else "%8s" % ""
            line = "%7d %s" % (r["step"], hour)
            line += "".join(" " + fmt(r[k]) for k in (["mean"] if with_mean else []) + ["std", "min"])
            line += "   %-14s %s   %-14s" % ("(" + r["minijk"] + ")", fmt(r["max"]), "(" + r["maxijk"] + ")")
            if diff:
                q = ref_by_step.get(r["step"])
                keys = (["mean"] if with_mean else []) + ["std", "min", "max"]
                line += "".join(" " + (fmt(r[k] - q[k]) if q else "%13s" % "-") for k in keys)
            print(line)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("listings", nargs="*", help="GEM model listing file(s)")
    ap.add_argument("-f", "--files", metavar="LISTFILE",
                    help="text file giving the listings to compare: 'path [label]' per line")
    ap.add_argument("--labels", nargs="+", help="legend labels, one per listing (in order)")
    ap.add_argument("-v", "--var", nargs="+", help="BLOC STAT variable name(s), e.g. TT1 URT1 HU:P")
    ap.add_argument("-l", "--list", action="store_true", help="list variables found and exit")
    ap.add_argument("-o", "--output", help="output image (single variable) or filename prefix "
                    "(several variables). Default: blocstat_<VAR>.png")
    ap.add_argument("--mean", action="store_true", help="add a Mean panel")
    ap.add_argument("--diff", action="store_true",
                    help="with several listings, plot differences from the first listing")
    ap.add_argument("--csv", action="store_true", help="also write the parsed values to CSV")
    ap.add_argument("--xaxis", choices=["hour", "step"], default="hour", help="x axis (default: hour)")
    ap.add_argument("--dt", type=float, help="timestep length in seconds (default: STEP_DT from each listing)")
    ap.add_argument("--keep-duplicates", action="store_true",
                    help="do not drop repeated copies of the same output")
    ap.add_argument("--all-stats", action="store_true",
                    help="also use statistics lines printed outside BLOC STAT sections (e.g. at input)")
    ap.add_argument("-p", "--print", dest="print_values", action="store_true",
                    help="print the values at each time in the terminal (Mean, Std, Min, Max and "
                    "where Min/Max occur; with --diff, differences from the first listing)")
    ap.add_argument("--no-plot", action="store_true", help="do not make plots (use with -p or --csv)")
    ap.add_argument("--show", action="store_true", help="open an interactive window")
    a = ap.parse_args()

    # ---- collect listings -------------------------------------------------
    entries = [(p, None) for p in a.listings]
    if a.files:
        entries += read_list_file(a.files)
    if not entries:
        ap.error("give at least one listing, or -f LISTFILE")
    if a.labels:
        if len(a.labels) != len(entries):
            ap.error("--labels needs %d labels (one per listing), got %d" % (len(entries), len(a.labels)))
        entries = [(p, l) for (p, _), l in zip(entries, a.labels)]
    paths = [p for p, _ in entries]
    entries = [(p, l or default_label(p, paths)) for p, l in entries]

    # ---- parse ------------------------------------------------------------
    # series: list of dict(label, listing, dt, data=OrderedDict var -> records)
    series = []
    for path, label in entries:
        try:
            segs, dt = parse(path, only_bloc=not a.all_stats)
        except OSError as e:
            print("Skipping %s: %s" % (path, e.strerror), file=sys.stderr)
            continue
        if not segs:
            print("Skipping %s: no BLOC STAT lines found" % path, file=sys.stderr)
            continue
        n_raw = len(segs)
        if not a.keep_duplicates:
            segs = drop_duplicates(segs)
        if a.dt:
            dt = a.dt
        msg = "%s: %d run segment(s)" % (label, len(segs))
        if n_raw > len(segs):
            msg += ", %d duplicate copy(ies) dropped" % (n_raw - len(segs))
        print(msg, file=sys.stderr)
        for i, seg in enumerate(segs):
            series.append(dict(label=label if i == 0 else "%s #%d" % (label, i + 1),
                               listing=path, dt=dt, data=seg))
    if not series:
        sys.exit("No BLOC STAT data found.")

    allvars = list(OrderedDict.fromkeys(v for s in series for v in s["data"]))
    if a.list or not a.var:
        w = max(len(s["label"]) for s in series)
        print("Variables in BLOC STAT (number of prints):")
        print("  %-8s %s" % ("", "  ".join("%*s" % (max(w, 6), s["label"]) for s in series)))
        for v in allvars:
            print("  %-8s %s" % (v, "  ".join("%*d" % (max(w, 6), len(s["data"].get(v, []))) for s in series)))
        if not a.var:
            print("\nUse -v VAR to plot.")
        return

    if a.no_plot:
        a.show = False
    else:
        import matplotlib
        if not a.show:
            matplotlib.use("Agg")
        import matplotlib.pyplot as plt

    dts = {s["dt"] for s in series}
    use_hours = a.xaxis == "hour" and all(d and d > 0 for d in dts)
    if a.xaxis == "hour" and not use_hours:
        print("STEP_DT not found in every listing; using timesteps "
              "(use --dt to set it).", file=sys.stderr)

    def xval(step, dt):
        return step * dt / 3600.0 if use_hours else step

    stats = (["mean"] if a.mean else []) + ["std", "min", "max"]
    labels = {"mean": "Mean", "std": "Std", "min": "Min", "max": "Max"}
    colors = ["#2a6fdb", "#e07b39", "#2e9e6a", "#b03a8c", "#6b6b6b",
              "#c9a227", "#17a2b8", "#8c564b", "#d62728", "#1f1f7a"]
    styles = ["-", "--", "-.", ":"]
    do_diff = a.diff and len(series) > 1
    if a.diff and not do_diff:
        print("--diff needs at least two listings; ignored.", file=sys.stderr)

    for var in a.var:
        if var not in allvars:
            print("Variable '%s' not found. Available: %s" % (var, " ".join(allvars)), file=sys.stderr)
            continue
        ser = [s for s in series if var in s["data"]]
        missing = [s["label"] for s in series if var not in s["data"]]
        if missing:
            print("%s not in: %s" % (var, ", ".join(missing)), file=sys.stderr)

        ref = ser[0]
        ref_by_step = {r["step"]: r for r in ref["data"][var]}
        if a.print_values:
            print_table(var, ser, do_diff, use_hours)

        safe = re.sub(r"[^A-Za-z0-9_.-]", "_", var)
        if a.output and len(a.var) == 1:
            out = a.output
        elif a.output:
            out = "%s_%s.png" % (a.output.rsplit(".", 1)[0], safe)
        else:
            out = "blocstat_%s.png" % safe

        if not a.no_plot:
            ncol = 2 if do_diff else 1
            fig, axes = plt.subplots(len(stats), ncol, figsize=(10 * (1.6 if do_diff else 1) , 2.6 * len(stats) + 1.2),
                                     sharex=True, squeeze=False)
            for k, st in enumerate(stats):
                ax = axes[k][0]
                for i, s in enumerate(ser):
                    recs = s["data"][var]
                    ax.plot([xval(r["step"], s["dt"]) for r in recs], [r[st] for r in recs],
                            styles[(i // len(colors)) % len(styles)], marker="o", ms=2.5, lw=1.5,
                            color=colors[i % len(colors)],
                            label=s["label"] if len(ser) > 1 else None)
                ax.set_ylabel(labels[st])
                if do_diff:
                    axd = axes[k][1]
                    for i, s in enumerate(ser[1:], 1):
                        pts = [(xval(r["step"], s["dt"]), r[st] - ref_by_step[r["step"]][st])
                               for r in s["data"][var] if r["step"] in ref_by_step]
                        if pts:
                            axd.plot(*zip(*pts), styles[(i // len(colors)) % len(styles)], marker="o", ms=2.5,
                                     lw=1.5, color=colors[i % len(colors)], label=s["label"])
                    axd.axhline(0, color="black", lw=0.8)
                    axd.set_ylabel("%s − %s" % (labels[st], ref["label"]))
                for ax_ in axes[k]:
                    ax_.grid(alpha=0.3)
                    if use_hours:
                        ax_.axvline(0, color="grey", lw=0.8, ls=":")
            if len(ser) > 1:
                axes[0][0].legend(frameon=False, fontsize=9)
            xlab = ("Forecast hour (STEP_DT = %s s)" % "/".join("%g" % d for d in sorted(dts))
                    if use_hours else "Timestep")
            for ax_ in axes[-1]:
                ax_.set_xlabel(xlab)
            if do_diff:
                axes[0][1].set_title("Difference from %s" % ref["label"], fontsize=10)
            fig.suptitle("BLOC STAT — %s" % var, fontsize=13)
            fig.tight_layout()

            fig.savefig(out, dpi=130)
            print("Wrote", out)


        if a.csv:
            cout = out.rsplit(".", 1)[0] + ".csv"
            with open(cout, "w", newline="") as fh:
                w = csv.writer(fh)
                w.writerow(["label", "listing", "step", "hour", "mean", "std", "min", "min_ijk", "max", "max_ijk"])
                for s in ser:
                    for r in s["data"][var]:
                        w.writerow([s["label"], s["listing"], r["step"],
                                    r["step"] * s["dt"] / 3600.0 if s["dt"] else "",
                                    r["mean"], r["std"], r["min"], r["minijk"], r["max"], r["maxijk"]])
            print("Wrote", cout)
    if a.show:
        plt.show()


if __name__ == "__main__":
    main()
