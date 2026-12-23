#!/usr/bin/env bash
#
# fst_mean_gradient.sh - mean absolute horizontal gradient of RPN FST variables
#
# For every file DIR/YYYYMMDDZZ_HHH (ZZ = 00 or 12), each variable and each vertical level, compute
# the first-order (two consecutive grid points) difference along both grid axes:
#
#     dF/dx(i,j) = [F(i+1,j) - F(i,j)] / dx(i,j)      (along i)
#     dF/dy(i,j) = [F(i,j+1) - F(i,j)] / dy(i,j)      (along j)
#
# and print mean(|dF/dx|) and mean(|dF/dy|) over all grid points and all times
# (both runs together, unless the date is given as YYYYMMDDZZ; one hour with -t).
# dx and dy are great-circle distances in metres from the grid's lat/lon.
#
# With -s N, also list each file, variable, time and level where |dF/dx| or
# |dF/dy| exceeds its mean by more than N standard deviations. Mean and standard
# deviation are those of the absolute gradient, over all points and times, for
# that variable, level and component.
#
# Requires python3 with numpy and rpnpy (at ECCC: load the rpnpy SSM domain).

set -euo pipefail

usage() {
    cat <<EOF
Usage: $(basename "$0") [-g] [-t HHH] [-s N] [-o FILE] DIR YYYYMMDD[ZZ] VAR [VAR ...]

  DIR        directory containing the FST files named YYYYMMDDZZ_HHH
  YYYYMMDD   date to process: all HHH of the 00 and 12 runs, taken together
  YYYYMMDDZZ same, for one run only (ZZ = 00 or 12)
  VAR        FST variable name(s), separated by spaces or commas (e.g. TT UU VV)

  -g         difference per grid interval (do not divide by the distance)
  -t HHH     use only this forecast hour (e.g. 006 or 6; default: all hours)
  -s N       also list where the absolute gradient exceeds its mean by more
             than N standard deviations (the files are read twice)
  -o FILE    write the table to FILE instead of standard output
  -h         show this help

Environment: PYTHON  python interpreter to use (default: python3)

Example: $(basename "$0") -s 10 -o grad.txt /path/to/output 20260115 TT UU VV GZ
EOF
}

die() { echo "ERROR: $*" >&2; exit 1; }

per_grid=0
outfile=""
nstd=""
hour=""
# Options may come before, between or after the other arguments
args=()
while [ $# -gt 0 ]; do
    OPTIND=1
    while getopts ":gt:s:o:h" opt; do
        case $opt in
            g) per_grid=1 ;;
            t) [[ $OPTARG =~ ^[0-9]{1,3}$ ]] || die "-t needs one forecast hour HHH, got: $OPTARG"
               hour=$(printf '%03d' "$((10#$OPTARG))") ;;
            s) nstd=$OPTARG
               [[ $nstd =~ ^([0-9]+\.?[0-9]*|\.[0-9]+)$ ]] || die "-s needs a number >= 0, got: $nstd" ;;
            o) outfile=$OPTARG ;;
            h) usage; exit 0 ;;
            :) die "option -$OPTARG needs an argument" ;;
            *) usage >&2; die "unknown option -$OPTARG" ;;
        esac
    done
    shift $((OPTIND - 1))
    if [ $# -gt 0 ]; then
        args+=("$1")
        shift
    fi
done
[ ${#args[@]} -ge 3 ] || { usage >&2; exit 1; }
set -- "${args[@]}"

dir=$1
date=$2
shift 2
vars=$(printf '%s,' "$@" | tr -s ', ' ',')
python=${PYTHON:-python3}

[ -d "$dir" ] || die "no such directory: $dir"
[[ $date =~ ^[0-9]{8}(00|12)?$ ]] || die "date must be YYYYMMDD, YYYYMMDD00 or YYYYMMDD12, got: $date"
if [ ${#date} -eq 8 ]; then runs=("${date}00" "${date}12"); else runs=("$date"); fi

shopt -s nullglob
files=()
for run in "${runs[@]}"; do
    if [ -n "$hour" ]; then
        found=()
        [ ! -f "$dir/${run}_$hour" ] || found=("$dir/${run}_$hour")
    else
        found=("$dir/${run}"_[0-9][0-9][0-9])
    fi
    echo "Run $run: ${#found[@]} file(s)" >&2
    [ ${#found[@]} -eq 0 ] || files+=("${found[@]}")
done
shopt -u nullglob
[ ${#files[@]} -gt 0 ] || die "no file named ${runs[0]}_${hour:-HHH}${runs[1]:+ or ${runs[1]}_${hour:-HHH}} in $dir"

command -v "$python" >/dev/null || die "python interpreter not found: $python"

run() {
    "$python" -W ignore - "$per_grid" "$nstd" "$vars" "${files[@]}" <<'PYTHON_CODE'
import os
import sys

# librmn may print to stdout: send that to stderr, keep the real stdout for the table
table = os.fdopen(os.dup(1), "w")
os.dup2(2, 1)

try:
    import numpy as np
    try:
        import fstd2nc_deps  # noqa: F401  (pip-installed copy of rpnpy, if any)
    except ImportError:
        pass
    import rpnpy.librmn.all as rmn
except ImportError as err:
    sys.exit("ERROR: %s. Python needs numpy and rpnpy." % err)

EARTH_RADIUS = 6371220.0  # metres, as in GEM
MIN_DIST = 1.0            # metres; shorter intervals (poles, repeated points) are skipped
COMPONENTS = ("dF/dx", "dF/dy")

per_grid = sys.argv[1] == "1"
nstd = float(sys.argv[2]) if sys.argv[2] else None
variables = list(dict.fromkeys(v for v in sys.argv[3].split(",") if v))
files = sys.argv[4:]


def warn(msg):
    print("WARNING: " + msg, file=sys.stderr)


def distance(xyz, axis):
    """Great-circle distance between consecutive points along axis."""
    chord = np.sqrt((np.diff(xyz, axis=axis) ** 2).sum(axis=-1))
    dist = 2.0 * EARTH_RADIUS * np.arcsin(np.minimum(chord / 2.0, 1.0))
    dist[dist < MIN_DIST] = np.nan
    return dist


grids = {}


def get_grid(funit, rec):
    """(dx, dy, lat, lon) of a record; dy is NaN across the Yin/Yang seam."""
    key = tuple(rec[k] for k in ("grtyp", "ig1", "ig2", "ig3", "ig4", "ni", "nj"))
    if key not in grids:
        gid = rmn.ezqkdef(rec["ni"], rec["nj"], rec["grtyp"], rec["ig1"],
                          rec["ig2"], rec["ig3"], rec["ig4"], funit)
        dxs, dys, lats, lons = [], [], [], []
        for sub in rmn.gdll(gid)["subgrid"]:
            lat = np.radians(sub["lat"].astype(np.float64))
            lon = np.radians(sub["lon"].astype(np.float64))
            xyz = np.stack((np.cos(lat) * np.cos(lon),
                            np.cos(lat) * np.sin(lon),
                            np.sin(lat)), axis=-1)
            if dys:
                dys.append(np.full((lat.shape[0], 1), np.nan))
            dxs.append(distance(xyz, 0))
            dys.append(distance(xyz, 1))
            lats.append(sub["lat"])
            lons.append(sub["lon"])
        dx, dy, lat, lon = (np.concatenate(a, axis=1) for a in (dxs, dys, lats, lons))
        if lat.shape != (rec["ni"], rec["nj"]):
            raise RuntimeError("grid does not match the shape of the field")
        if per_grid:
            dx = np.where(np.isfinite(dx), 1.0, np.nan)
            dy = np.where(np.isfinite(dy), 1.0, np.nan)
        grids[key] = (dx, dy, lat, lon)
    return grids[key]


repeated = set()


def abs_gradients(first_pass):
    """Yield (path, level key, record, grid, (|dF/dx|, |dF/dy|)) for every record."""
    for path in files:
        name = os.path.basename(path)
        try:
            funit = rmn.fstopenall(path, rmn.FST_RO)
        except Exception as err:
            sys.exit("ERROR: cannot open %s as an FST file (%s)" % (path, err))
        for var in variables:
            seen = set()
            for key in rmn.fstinl(funit, nomvar=var):
                meta = rmn.fstprm(key)
                if meta["typvar"].startswith("@"):      # mask record, not a field
                    continue
                if meta["nk"] > 1:
                    if first_pass:
                        warn("%s: skipping %s record with nk > 1" % (name, var))
                    continue
                rec = rmn.fstluk(key)
                field = rec["d"].reshape((rec["ni"], rec["nj"]), order="F")
                field = field.astype(np.float64)
                value, kind = rmn.convertIp(rmn.CONVIP_DECODE, int(rec["ip1"]))
                level = (var, kind, float("%.6g" % value))
                if level in seen:
                    repeated.add(var)
                seen.add(level)
                try:
                    grid = get_grid(funit, rec)
                except Exception as err:
                    sys.exit("ERROR: %s: cannot get lat/lon of the %s grid (%s).\n"
                             "       Are its >> ^^ (or ^>) records in the file? "
                             "Option -g also needs them." % (name, var, err))
                yield path, level, rec, grid, (np.abs(np.diff(field, axis=0) / grid[0]),
                                               np.abs(np.diff(field, axis=1) / grid[1]))
            if first_pass and not seen:
                warn("%s: no %s record" % (name, var))
        rmn.fstcloseall(funit)


class Stats:
    """Running mean and standard deviation, updated one field at a time."""

    def __init__(self):
        self.n, self.mean, self.m2 = 0, 0.0, 0.0

    def add(self, values):
        values = values[np.isfinite(values)]
        if values.size == 0:
            return
        mean, total = values.mean(), self.n + values.size
        delta = mean - self.mean
        self.m2 += ((values - mean) ** 2).sum() + delta ** 2 * self.n * values.size / total
        self.mean += delta * values.size / total
        self.n = total

    def result(self):
        if self.n == 0:
            return float("nan"), float("nan")
        return self.mean, (self.m2 / self.n) ** 0.5


def level_text(level):
    return "%-4s %14.6g %-4s" % (level[0], level[2],
                                 rmn.kindToString(level[1]).strip() or "-")


rmn.fstopt(rmn.FSTOP_MSGLVL, rmn.FSTOPI_MSG_CATAST)

# Pass 1: mean and standard deviation for each (var, kind, level) and component
stats, nrec = {}, {}
for _, level, _, _, grads in abs_gradients(True):
    for stat, grad in zip(stats.setdefault(level, (Stats(), Stats())), grads):
        stat.add(grad)
    nrec[level] = nrec.get(level, 0) + 1

for var in sorted(repeated):
    warn("%s: several records for the same level in one file; all were averaged" % var)
if not stats:
    sys.exit("ERROR: none of the requested variables were found")

unit = "gridpt" if per_grid else "m"
table.write("# mean absolute gradient, in FST units of the variable per %s\n" % unit)
table.write("%-4s %14s %-4s %6s %16s %16s" % ("#var", "level", "kind", "nrec",
                                              "mean|dF/dx|", "mean|dF/dy|"))
table.write(" %16s %16s\n" % ("std|dF/dx|", "std|dF/dy|") if nstd is not None else "\n")
for level in sorted(stats, key=lambda k: (variables.index(k[0]), k[1], k[2])):
    (mx, sx), (my, sy) = (s.result() for s in stats[level])
    table.write("%s %6d %16.6e %16.6e" % (level_text(level), nrec[level], mx, my))
    table.write(" %16.6e %16.6e\n" % (sx, sy) if nstd is not None else "\n")

# Pass 2: where does the absolute gradient exceed mean + nstd * std?
if nstd is not None:
    table.write("\n# exceedances: absolute gradient > mean + %g std\n" % nstd)
    table.write("# npts = points above the threshold; max, nstd, i, j, lat, lon describe"
                " the largest one\n")
    table.write("%-4s %14s %-4s %2s %4s %-14s %-5s %8s %13s %8s %6s %6s %8s %8s  %s\n"
                % ("#var", "level", "kind", "ZZ", "HHH", "valid_UTC", "comp", "npts", "max",
                   "nstd", "i", "j", "lat", "lon", "file"))
    nlines = 0
    for path, level, rec, (_, _, lat, lon), grads in abs_gradients(False):
        for comp, stat, grad in zip(COMPONENTS, stats[level], grads):
            mean, std = stat.result()
            npts = np.count_nonzero(grad > mean + nstd * std)   # NaN compares False
            if npts == 0:
                continue
            i, j = np.unravel_index(np.nanargmax(grad), grad.shape)
            day, hms = rmn.newdate(rmn.NEWDATE_STAMP2PRINT, rec["datev"])[:2]
            table.write("%s %2s %4s %08d%06d %-5s %8d %13.6e %8.2f %6d %6d %8.3f %8.3f  %s\n"
                        % (level_text(level), path[-6:-4], path[-3:], day, hms // 100, comp, npts,
                           grad[i, j], (grad[i, j] - mean) / std if std > 0 else np.inf,
                           i + 1, j + 1, lat[i, j], lon[i, j], path))
            nlines += 1
    if nlines == 0:
        table.write("# none\n")
table.close()
PYTHON_CODE
}

if [ -n "$outfile" ]; then
    run > "$outfile"
    echo "Wrote $outfile" >&2
else
    run
fi
