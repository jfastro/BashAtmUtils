#!/usr/bin/env bash
#
# extract_cmcarc_timings.sh
#
# Extracts every cmcarc archive in a directory (each into its own folder),
# finds the Runmod* text file(s) inside, prints the "OMP_TIMINGS ON PE #0"
# section written by GEM, then draws a bar chart (matplotlib) of the wall
# clock time of each task, averaged over the cmcarc files that were read,
# with error bars of +/- one standard deviation across those files. The input
# directory is shown in the figure title.
#
# A directory may also hold Runmod files directly instead of archives: when it
# contains no file matching PATTERN, every Runmod* file found in it (and its
# subdirectories) is read as is, one per run, and nothing is extracted. Each
# input directory is checked on its own, so one experiment can be archives and
# the other Runmod files.
#
# A second experiment can be given with -d (and -O for where its archives are
# extracted); both are then shown in the same figure, in different colours.
# Any number of experiments can instead be listed in a text file given with
# -f, one per line: the input directory, then (optionally) its output
# directory, separated by spaces or tabs, e.g.
#     /home/me/runs/snh-b03-ref-e25      /home/me/extracted/ref
#     /home/me/runs/snh-b03-test-e25     /home/me/extracted/test
# Blank lines and text after "#" are ignored; a relative path is taken
# relative to the list file's folder, and ~ means your home folder. Paths
# cannot contain spaces. The output directory is where that experiment's
# archives are extracted (default: INPUT/extracted); for a directory of Runmod
# files it is not needed, except that the first experiment's, if given, holds
# the chart.
#
# Common dates: each run's date is the YYYYMMDDhhmmss stamp (or YYYYMMDDhh)
# in its Runmod file name, e.g. Runmod.+000.success.20250623120000.00:44:28,
# or else in the name of the archive it came from. With several experiments,
# the statistics use only the dates that have a usable timing table in all of
# them, so a date missing from one directory is left out of the others too
# (the dates dropped are listed). Several runs of the same date are all kept.
# Use -A to use every file instead.
#
# A Runmod listing can hold several "OMP_TIMINGS ON PE #0" tables (one for the
# model, one for each I/O server). -T picks the table by its first task.
#
# Two table layouts are understood, and can be mixed:
#   - "OMP_TIMINGS ON PE #0" tables, one "Wall clock=" value per task;
#   - the "|____ TIMINGS ____|" table of GEM 5.2.9, printed by MPI process
#     0 (lines prefixed "oe-00000-00000: ") and, in Yin-Yang runs, by the
#     first process of the Yang panel too. -P picks the process, and -w the
#     MinSec or MaxSec column of its "Wallclock [Sec]" values.
#
# Usage:
#   extract_cmcarc_timings.sh [options] DIRECTORY
#   extract_cmcarc_timings.sh [options] -f LISTFILE
#
#   DIRECTORY   cmcarc archives (matching PATTERN), or Runmod* files
#   -f LISTFILE text file listing the experiments, one per line: input
#               directory, then optionally output directory (see above);
#               replaces DIRECTORY, -o, -d and -O
#
#   -T TASK     which timing table to use, given by the first task listed in
#               it: GEMDM (default), IN-server or OUT-server (case-insensitive)
#   -P PE       for "|____ TIMINGS" tables: number of the MPI process whose
#               table is used, from its "oe-XXXXX-<PE>:" prefix (default: 0;
#               e.g. 884 for the Yang panel of a 1768-process Yin-Yang run)
#   -w COLUMN   for "|____ TIMINGS" tables: min or max, the MinSec or MaxSec
#               wall clock column (default: max)
#   -p PATTERN  glob for archive names (default: *.ca)
#   -o OUTDIR   where extracted content goes (default: DIRECTORY/extracted)
#   -d DIR2     second input directory (second experiment: archives or Runmod
#               files), compared with DIRECTORY in the same figure
#   -O OUTDIR2  where DIR2's extracted content goes (default: DIR2/extracted)
#   -g FILE     chart image to write (default: OUTDIR/wallclock_average.png,
#               or DIRECTORY/wallclock_average.png when DIRECTORY holds Runmod
#               files and -o is not given)
#   -k TASKS    show only these tasks in the figure: comma-separated task
#               names, case-insensitive, * and ? wildcards allowed (quote
#               them), e.g. -k 'GEMDM,DYNSTEP,PHYSTEP,PHY_STEP' or
#               -k 'DYNSTEP,PHY*'. The bars follow the order given (each
#               wildcard's matches in GEM's tree order); -k can be repeated.
#               With -N or -t they are ranked by time instead.
#   -t          sort the bars by time instead of keeping GEM's task tree order
#   -V          vertical bars: tasks along the x axis, time on the y axis
#               (default: horizontal bars, tasks down the y axis)
#   -N COUNT    show only the COUNT tasks with the largest average wall clock
#               time in the figure, largest first (implies -t; with several
#               experiments a task ranks by the largest of its averages)
#   -A          with several experiments: use all files, not only the dates
#               common to all of them
#   -m          show the median of each task instead of the mean; error bars
#               then span the interquartile range (25th to 75th percentile)
#   -s          also open the chart in a window
#   -n          no chart, only print the timings
#   -h          help
#
# Compatible with the bash 3.2 that ships with macOS. Needs Python 3 +
# matplotlib for the chart; the interpreter is "python" unless the PYTHON
# environment variable names another one (e.g. PYTHON=python3).

set -u

PATTERN='*.ca'
OUTDIR=''
SRC_DIR2=''
OUTDIR2=''
CHART=''
SORT_BY_TIME=0
TOP_N=''
TASKS=''
VERTICAL=0
TABLE_TASK='GEMDM'
SHOW=0
PE_NUM=0
WALL_COL='max'
STAT='mean'
LIST_FILE=''
ALL_DATES=0
NO_CHART=0
PYTHON="${PYTHON:-python}"

# Line that starts each timing table (matched as plain text, anywhere in the line)
MARKER='__________________OMP_TIMINGS ON PE #0_________________________'

usage() { sed -n '3,96p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

while getopts ":T:P:w:p:o:d:O:f:g:N:k:tVAmsnh" opt; do
    case "$opt" in
        T) TABLE_TASK="$OPTARG" ;;
        P) PE_NUM="$OPTARG" ;;
        w) WALL_COL="$OPTARG" ;;
        p) PATTERN="$OPTARG" ;;
        o) OUTDIR="$OPTARG" ;;
        d) SRC_DIR2="$OPTARG" ;;
        O) OUTDIR2="$OPTARG" ;;
        f) LIST_FILE="$OPTARG" ;;
        g) CHART="$OPTARG" ;;
        t) SORT_BY_TIME=1 ;;
        V) VERTICAL=1 ;;
        N) TOP_N="$OPTARG" ;;
        k) TASKS="${TASKS:+$TASKS,}$OPTARG" ;;
        A) ALL_DATES=1 ;;
        m) STAT='median' ;;
        s) SHOW=1 ;;
        n) NO_CHART=1 ;;
        h) usage 0 ;;
        :) echo "Option -$OPTARG needs an argument." >&2; usage 1 ;;
        \?) echo "Unknown option -$OPTARG" >&2; usage 1 ;;
    esac
done
shift $((OPTIND - 1))

# --- the experiments: input directory and output directory of each ---------
EXP_SRC=()
EXP_OUT=()

# list_path PATH: absolute form of a path read from the list file
list_path() {
    case "$1" in
        /*)    printf '%s\n' "$1" ;;
        "~")   printf '%s\n' "$HOME" ;;
        "~/"*) printf '%s\n' "$HOME/${1#\~/}" ;;
        *)     printf '%s\n' "$LIST_BASE/$1" ;;
    esac
}

if [ -n "$LIST_FILE" ]; then
    if [ $# -ne 0 ] || [ -n "$SRC_DIR2$OUTDIR$OUTDIR2" ]; then
        echo "Error: with -f, all directories come from the list file;" \
             "give no DIRECTORY argument and no -o, -d or -O." >&2
        exit 1
    fi
    if [ ! -f "$LIST_FILE" ]; then
        echo "Error: list file '$LIST_FILE' not found." >&2
        exit 1
    fi
    LIST_BASE="$(cd "$(dirname "$LIST_FILE")" && pwd)"
    CR="$(printf '\r')"
    lineno=0
    set -f                                  # no globbing while splitting lines
    while IFS= read -r line || [ -n "$line" ]; do
        lineno=$((lineno + 1))
        line="${line%%#*}"                  # comment
        line="${line//$CR/}"                # Windows line ending
        set -- $line
        [ $# -eq 0 ] && continue
        if [ $# -gt 2 ]; then
            echo "Error: $LIST_FILE line $lineno: expected 'INPUT_DIR [OUTPUT_DIR]'" \
                 "but found $# columns (paths with spaces are not supported)." >&2
            exit 1
        fi
        EXP_SRC+=("$(list_path "$1")")
        if [ $# -eq 2 ]; then EXP_OUT+=("$(list_path "$2")"); else EXP_OUT+=(""); fi
    done < "$LIST_FILE"
    set +f
    if [ "${#EXP_SRC[@]}" -eq 0 ]; then
        echo "Error: no directory listed in $LIST_FILE." >&2
        exit 1
    fi
else
    [ $# -eq 1 ] || usage 1
    if [ -n "$OUTDIR2" ] && [ -z "$SRC_DIR2" ]; then
        echo "Error: -O is the output directory of the second experiment; it needs -d DIR2." >&2
        exit 1
    fi
    EXP_SRC=("$1")
    EXP_OUT=("$OUTDIR")
    if [ -n "$SRC_DIR2" ]; then
        EXP_SRC+=("$SRC_DIR2")
        EXP_OUT+=("$OUTDIR2")
    fi
fi
N_EXP=${#EXP_SRC[@]}

i=0
while [ $i -lt $N_EXP ]; do
    if [ ! -d "${EXP_SRC[$i]}" ]; then
        echo "Error: '${EXP_SRC[$i]}' is not a directory." >&2
        exit 1
    fi
    i=$((i + 1))
done
# Normalise the spelling of the known table names; any other name is accepted
# as is (matching is case-insensitive) in case GEM adds more tables later.
case "$(printf '%s' "$TABLE_TASK" | tr '[:upper:]' '[:lower:]')" in
    gemdm)      TABLE_TASK='GEMDM' ;;
    in-server)  TABLE_TASK='IN-server' ;;
    out-server) TABLE_TASK='OUT-server' ;;
    '')         echo "Error: -T needs a task name." >&2; exit 1 ;;
    *)          echo "Note: '$TABLE_TASK' is not GEMDM, IN-server or OUT-server;" \
                     "looking for a table that starts with it anyway." >&2 ;;
esac
if ! [[ "$PE_NUM" =~ ^[0-9]+$ ]]; then
    echo "Error: -P expects a process number such as 0 or 884 (got '$PE_NUM')." >&2
    exit 1
fi
PE_NUM=$((10#$PE_NUM))
case "$(printf '%s' "$WALL_COL" | tr '[:upper:]' '[:lower:]')" in
    min|minsec) WALL_COL='min' ;;
    max|maxsec) WALL_COL='max' ;;
    *) echo "Error: -w expects min or max (got '$WALL_COL')." >&2; exit 1 ;;
esac
if [ -n "$TOP_N" ] && ! [[ "$TOP_N" =~ ^[1-9][0-9]*$ ]]; then
    echo "Error: -N expects a positive integer (got '$TOP_N')." >&2
    exit 1
fi
# input_mode DIR: "archives" if DIR holds files matching PATTERN, else
# "runmod" if it holds Runmod* files (at any depth), else "none".
input_mode() {
    local f
    shopt -s nullglob
    for f in "$1"/$PATTERN; do
        if [ -f "$f" ]; then shopt -u nullglob; echo archives; return; fi
    done
    shopt -u nullglob
    if [ -n "$(find "$1" -type f -name 'Runmod*' -print 2>/dev/null | head -n 1)" ]; then
        echo runmod
    else
        echo none
    fi
}

# Absolute paths, so we can cd around safely; how each experiment is read
EXP_MODE=()
any_archives=0
i=0
while [ $i -lt $N_EXP ]; do
    EXP_SRC[$i]="$(cd "${EXP_SRC[$i]}" && pwd)"
    EXP_MODE[$i]="$(input_mode "${EXP_SRC[$i]}")"
    if [ "${EXP_MODE[$i]}" = none ]; then
        echo "Error: ${EXP_SRC[$i]} has no file matching '$PATTERN' and no Runmod* file." >&2
        exit 1
    fi
    [ "${EXP_MODE[$i]}" = archives ] && any_archives=1
    i=$((i + 1))
done
if [ "$any_archives" -eq 1 ] && ! command -v cmcarc >/dev/null 2>&1; then
    echo "Error: 'cmcarc' not found in PATH." >&2
    exit 1
fi

# Output directories: needed to extract archives (default INPUT/extracted);
# for Runmod input only the first experiment's is kept, to hold the chart
i=0
while [ $i -lt $N_EXP ]; do
    out="${EXP_OUT[$i]}"
    if [ "${EXP_MODE[$i]}" = archives ] || { [ $i -eq 0 ] && [ -n "$out" ]; }; then
        [ -n "$out" ] || out="${EXP_SRC[$i]}/extracted"
        mkdir -p "$out" || exit 1
        out="$(cd "$out" && pwd)"
        j=0
        while [ $j -lt $i ]; do
            if [ "${EXP_MODE[$i]}" = archives ] && [ "${EXP_MODE[$j]}" = archives ] \
               && [ "${EXP_OUT[$j]}" = "$out" ]; then
                echo "Error: experiments $((j + 1)) and $((i + 1)) would both be" \
                     "extracted into $out; give them different output directories." >&2
                exit 1
            fi
            j=$((j + 1))
        done
    elif [ -n "$out" ]; then
        echo "Note: ${EXP_SRC[$i]} holds Runmod files, nothing to extract;" \
             "its output directory $out is not used." >&2
        out=''
    fi
    EXP_OUT[$i]="$out"
    i=$((i + 1))
done
if [ -z "$CHART" ]; then
    if [ -n "${EXP_OUT[0]}" ]; then CHART="${EXP_OUT[0]}/wallclock_average.png"
    else CHART="${EXP_SRC[0]}/wallclock_average.png"; fi
fi

# Print the timing table whose first task is $TABLE_TASK: the marker line,
# the task rows and the closing "_____" line. Each table ends at that line, a
# blank line, or the next TIMINGS section. Lines carrying an "oe-XXXXX-NNNNN: "
# prefix (GEM 5.2.9) are used only when NNNNN is $PE_NUM, prefix removed.
# Exit status: 0 = printed, 1 = no timing table at all, 3 = timing table(s) but
# none starting with $TABLE_TASK (a note listing the tables found is printed).
print_timings() {
    awk -v marker="$MARKER" -v want="$TABLE_TASK" -v pe="$PE_NUM" '
        function flush(   i) {
            if (inblock) {
                ntab++
                tables = tables (tables == "" ? "" : ", ") (first == "" ? "?" : first)
                if (!printed && tolower(first) == tolower(want)) {
                    for (i = 1; i <= nb; i++) print buf[i]
                    printed = 1
                }
            }
            inblock = 0; nb = 0; first = ""; seen = 0
        }
        # per-process prefix: keep only process pe, without the prefix
        match($0, /^oe-[0-9]+-[0-9]+: ?/) {
            num = substr($0, 1, RLENGTH)
            sub(/^oe-[0-9]+-/, "", num); sub(/: ?$/, "", num)
            if (num + 0 != pe + 0) next
            $0 = substr($0, RLENGTH + 1)
        }
        index($0, marker) || $0 ~ /^\|_+ TIMINGS _+\|/ {
            flush(); inblock = 1; nb = 1; buf[1] = $0; next
        }
        inblock {
            if ($0 ~ /TIMINGS ON PE/)            { flush(); next }
            if ($0 ~ /^[[:space:]]*$/)           { if (seen) flush(); next }
            if ($0 ~ /^[[:space:]]*_+[[:space:]]*$/) {
                if (seen) { buf[++nb] = $0; flush() }
                next
            }
            # first task row, GEM 5.2.9 layout: "| ID| NAME | ... |"
            if (first == "" && $0 ~ /^\|[[:space:]]*[0-9]+\|/) {
                split($0, fld, "|")
                name = fld[3]
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", name)
                first = name
            }
            # first task row, OMP_TIMINGS layout: "...NAME ( ID ) Wall clock= ..."
            if (first == "" && $0 ~ /\([[:space:]]*[0-9]+[[:space:]]*\)[[:space:]]*[Ww][Aa][Ll][Ll]/) {
                name = $0
                sub(/[[:space:]]*\([[:space:]]*[0-9]+[[:space:]]*\).*/, "", name)
                sub(/.*[[:space:].]/, "", name)
                first = name
            }
            seen = 1
            buf[++nb] = $0
        }
        END {
            flush()
            if (printed) exit 0
            if (ntab == 0) exit 1
            print "  (no timing table starting with " want " for PE " pe "; tables found start with: " tables ")"
            exit 3
        }
    ' "$1"
}

failed=''

# process_runmods LABEL SRC
# Reads the Runmod* files already in SRC (any depth), one per run, prints
# their timing tables and leaves those that have the wanted table in the
# global array RESULT_FILES.
process_runmods() {
    local label="$1" src="$2" n=0 runmod rc
    RESULT_FILES=()

    echo "##################################################################"
    echo "# $label: $src (Runmod files, no extraction)"
    echo "##################################################################"

    while IFS= read -r runmod; do
        n=$((n + 1))
        echo "--- ${runmod#$src/}"
        print_timings "$runmod"
        rc=$?
        if [ "$rc" -eq 0 ]; then
            RESULT_FILES+=("$runmod")
        elif [ "$rc" -eq 1 ]; then
            echo "  (no timing table for PE $PE_NUM in this file)"
        fi
        echo
    done < <(find "$src" -type f -name 'Runmod*' | sort)

    echo "Read $n Runmod file(s) from $src"
    echo
    return 0
}

# process_dir LABEL SRC OUT
# Extracts every archive of SRC into OUT/<archive>, prints the timing tables
# and leaves one Runmod file per archive (the one used for the average) in
# the global array RESULT_FILES. Returns 1 if SRC holds no matching archive.
# A SRC without archives but with Runmod files goes to process_runmods.
process_dir() {
    local label="$1" src="$2" out="$3"
    local n_archives=0 archive name dest found_runmod used runmod rc
    RESULT_FILES=()

    if [ "$(input_mode "$src")" = runmod ]; then
        process_runmods "$label" "$src"
        return
    fi

    echo "##################################################################"
    echo "# $label: $src"
    echo "##################################################################"

    shopt -s nullglob
    for archive in "$src"/$PATTERN; do
        [ -f "$archive" ] || continue
        n_archives=$((n_archives + 1))

        name="$(basename "$archive")"
        dest="$out/${name%.*}"
        mkdir -p "$dest"

        echo "=================================================================="
        echo "Archive: $name"
        echo "=================================================================="

        # cmcarc extracts into the current directory, so run it from $dest
        if ! ( cd "$dest" && cmcarc -x -f "$archive" ) ; then
            echo "  !! cmcarc failed on $name" >&2
            failed="$failed $src/$name"
            echo
            continue
        fi

        found_runmod=0
        used=''
        while IFS= read -r runmod; do
            found_runmod=1
            echo "--- ${runmod#$out/}"
            print_timings "$runmod"
            rc=$?
            if [ "$rc" -eq 0 ]; then
                if [ -z "$used" ]; then
                    used="$runmod"
                else
                    echo "  (another Runmod with timings in this archive; only" \
                         "${used#$out/} is used for the average)"
                fi
            elif [ "$rc" -eq 1 ]; then
                echo "  (no timing table for PE $PE_NUM in this file)"
            fi
            echo
        done < <(find "$dest" -type f -name 'Runmod*' | sort)

        if [ "$found_runmod" -eq 0 ]; then
            echo "  (no Runmod* file found in this archive)"
            echo
        fi
        [ -n "$used" ] && RESULT_FILES+=("$used")
    done
    shopt -u nullglob

    if [ "$n_archives" -eq 0 ]; then
        echo "No files matching '$PATTERN' in $src" >&2
        return 1
    fi
    echo "Processed $n_archives archive(s). Extracted content is in: $out"
    echo
    return 0
}

# Extract / read every experiment. Python gets each experiment's Runmod files
# after a "--experiment--" separator.
args=()
missing_table=''
i=0
while [ $i -lt $N_EXP ]; do
    if [ "$N_EXP" -gt 1 ]; then label="Experiment $((i + 1))"; else label='Input directory'; fi
    process_dir "$label" "${EXP_SRC[$i]}" "${EXP_OUT[$i]}" || exit 1
    args+=("--experiment--")
    if [ "${#RESULT_FILES[@]}" -gt 0 ]; then
        args+=("${RESULT_FILES[@]}")
    elif [ -z "$missing_table" ]; then
        missing_table="${EXP_SRC[$i]}"
    fi
    i=$((i + 1))
done

# ---------------------------------------------------------------------------
# Average wall clock time per task + bar chart
# ---------------------------------------------------------------------------
chart_status=0
no_table() {
    echo "No timing table starting with $TABLE_TASK (PE $PE_NUM) was found" \
         "in $1, so no chart." >&2
}
if [ "$NO_CHART" -eq 1 ]; then
    :
elif [ -n "$missing_table" ]; then
    no_table "$missing_table"
    chart_status=1
elif ! command -v "$PYTHON" >/dev/null 2>&1; then
    echo "'$PYTHON' not found; skipping the chart (set PYTHON, e.g." \
         "PYTHON=python3 $0 ...)." >&2
    chart_status=1
elif ! "$PYTHON" -c 'import sys; sys.exit(sys.version_info < (3, 6))' >/dev/null 2>&1; then
    echo "'$PYTHON' is not Python 3.6 or newer ($("$PYTHON" -V 2>&1));" \
         "skipping the chart (set PYTHON, e.g. PYTHON=python3 $0 ...)." >&2
    chart_status=1
elif ! "$PYTHON" -c 'import matplotlib' >/dev/null 2>&1; then
    echo "matplotlib not available for $PYTHON; skipping the chart" \
         "(install it with: $PYTHON -m pip install matplotlib)." >&2
    chart_status=1
else
    # one line per experiment (paths cannot contain newlines)
    join_lines() { local IFS=$'\n'; printf '%s' "$*"; }
    MARKER="$MARKER" TABLE_TASK="$TABLE_TASK" SORT_BY_TIME="$SORT_BY_TIME" \
    TOP_N="$TOP_N" TASKS="$TASKS" VERTICAL="$VERTICAL" SHOW="$SHOW" CHART="$CHART" STAT="$STAT" \
    PE_NUM="$PE_NUM" WALL_COL="$WALL_COL" \
    EXP_COUNT="$N_EXP" EXP_SRC_LIST="$(join_lines "${EXP_SRC[@]}")" \
    EXP_OUT_LIST="$(join_lines "${EXP_OUT[@]}")" \
    EXP_MODE_LIST="$(join_lines "${EXP_MODE[@]}")" ALL_DATES="$ALL_DATES" \
    "$PYTHON" - "${args[@]}" <<'PYEOF'
import os
import fnmatch
import re
import statistics
import sys

MARKER = os.environ["MARKER"]
TABLE_TASK = os.environ["TABLE_TASK"]
PE_NUM = int(os.environ.get("PE_NUM", "0"))
WALL_COL = os.environ.get("WALL_COL", "max")
SORT_BY_TIME = os.environ.get("SORT_BY_TIME") == "1"
TOP_N = int(os.environ["TOP_N"]) if os.environ.get("TOP_N") else None
# tasks asked for with -k (names or wildcard patterns), in the order given
TASK_SEL = [t.strip() for t in os.environ.get("TASKS", "").split(",") if t.strip()]
SHOW = os.environ.get("SHOW") == "1"
VERTICAL = os.environ.get("VERTICAL") == "1"
CHART = os.environ["CHART"]
N_EXP = int(os.environ["EXP_COUNT"])


def env_list(name):
    """One entry per experiment, from a newline-separated variable."""
    items = os.environ.get(name, "").split("\n")
    return (items + [""] * N_EXP)[:N_EXP]


SRC_DIRS = env_list("EXP_SRC_LIST")
OUT_DIRS = env_list("EXP_OUT_LIST")
MODES = env_list("EXP_MODE_LIST")
SEPARATOR = "--experiment--"
MEDIAN = os.environ.get("STAT") == "median"
STAT_WORD = "median" if MEDIAN else "average"
# what one run is in each experiment, for the labels
KINDS = ["Runmod file" if m == "runmod" else "cmcarc file" for m in MODES]


def count(n, kind):
    return f"{n} {kind}{'s' if n != 1 else ''}"

import matplotlib
if not SHOW:
    matplotlib.use("Agg")
import matplotlib.pyplot as plt

# A GEM timing row, e.g.
#  18.72%      .........DYNSTEP ( 10)   Wall clock=  1.278908E+01  count=       14
# Only "NAME ( ID ) Wall clock= VALUE" is required; whatever comes before the
# name (percentage, which can be NaN or ****, and the dots) is ignored.
ROW = re.compile(
    r"^(?P<lead>.*?)(?P<dots>\.*)(?P<name>[^\s.(][^\s(]*)\s*\(\s*(?P<id>\d+)\s*\)"
    r"\s*wall\s*clock\s*[=:]\s*(?P<wall>\S+)",
    re.IGNORECASE,
)
# GEM 5.2.9 layout, after the "oe-XXXXX-NNNNN: " prefix is removed:
# |____ TIMINGS ______________________________|
# | 10|    DYNSTEP                    | 47.64%:  48.98%| 1.1347E+03 : 1.1665E+03 |    1944|
NEW_MARKER = re.compile(r"^\|_+ TIMINGS _+\|")
ROW2 = re.compile(
    r"^\|\s*(?P<id>\d+)\|(?P<pad> *)(?P<name>\S+)\s*\|[^|]*\|"
    r"\s*(?P<min>\S+)\s*:\s*(?P<max>\S+)\s*\|"
)
PREFIX = re.compile(r"^oe-\d+-(\d+): ?")
END = re.compile(r"^\s*(_+)?\s*$|TIMINGS ON PE|^\|_+ TIMINGS _+\|")
FORMATS = set()          # layouts actually used: "omp" and/or "v529"


def to_float(text):
    try:
        return float(text.replace("D", "E").replace("d", "e"))
    except ValueError:
        return None


def parse_table(path, lines, start):
    """Rows [(key, name, indent_col, seconds, id, layout)] of the table at
    lines[start]."""
    rows, seen = [], {}
    for line in lines[start + 1:]:
        line = line.replace("\t", " ").replace("\xa0", " ").rstrip("\r")
        if "TIMINGS ON PE" in line or NEW_MARKER.match(line):   # next table
            break
        m2 = ROW2.match(line)
        m = None if m2 else ROW.match(line)
        if not (m or m2):
            if rows and END.search(line):     # end of the table
                break
            continue
        if m2:
            raw, col, fmt = m2.group(WALL_COL), m2.start("name"), "v529"
            m = m2
        else:
            raw, col, fmt = m.group("wall"), m.start("dots"), "omp"
        wall = to_float(raw)
        if wall is None:
            print(f"  (unreadable wall clock '{raw}' for "
                  f"{m.group('name')} in {os.path.basename(path)}; skipped)",
                  file=sys.stderr)
            continue
        # Tasks are matched by name, ignoring case (GEM versions spell some
        # timers differently, e.g. PHY_step / PHY_STEP, and renumber IDs).
        # A name repeated in one table gets " #2", " #3", ...
        key = m.group("name").upper()
        seen[key] = seen.get(key, 0) + 1
        if seen[key] > 1:
            key = f"{key} #{seen[key]}"
        rows.append((key, m.group("name"), col, wall, int(m.group("id")), fmt))
    return rows


def read_lines(path):
    """Lines of the file; "oe-XXXXX-NNNNN: " lines only for PE_NUM, unprefixed."""
    lines = []
    with open(path, errors="replace") as f:
        for l in f:
            l = l.rstrip("\r\n")
            m = PREFIX.match(l)
            if m:
                if int(m.group(1)) != PE_NUM:
                    continue
                l = l[m.end():]
            lines.append(l)
    return lines


def parse(path):
    """(rows of the timing table starting with TABLE_TASK, first lines of
    that table or of the first timing table, first task of every table)."""
    lines = read_lines(path)
    starts = [i for i, l in enumerate(lines) if MARKER in l or NEW_MARKER.match(l)]
    firsts, section = [], lines[starts[0]:starts[0] + 6] if starts else []
    for start in starts:
        rows = parse_table(path, lines, start)
        first = rows[0][1] if rows else "?"
        firsts.append(first)
        if first.lower() == TABLE_TASK.lower():
            FORMATS.update(r[5] for r in rows)
            return [r[:5] for r in rows], lines[start:start + 8], firsts
    return [], section, firsts


def load(paths):
    """[(path, rows)] of every file that has the wanted table."""
    per_file = []
    for path in paths:
        rows, section, firsts = parse(path)
        if rows:
            per_file.append((path, rows))
        elif any(f != "?" for f in firsts):
            print(f"  (no table starting with {TABLE_TASK} could be read from "
                  f"{path}; tables found start with: {', '.join(firsts)})",
                  file=sys.stderr)
        else:
            print(f"  (could not read any task rows from {path})", file=sys.stderr)
            print("   First lines of its timing section (please send these):",
                  file=sys.stderr)
            for l in section:
                print(f"   | {l!r}", file=sys.stderr)
    return per_file


def percentile(values, p):
    """p-th fraction (0..1) of values, linear interpolation between ranks."""
    v = sorted(values)
    pos = (len(v) - 1) * p
    lo = int(pos)
    hi = min(lo + 1, len(v) - 1)
    return v[lo] + (v[hi] - v[lo]) * (pos - lo)


def summarise(src_dir, per_file):
    """Per-task statistics over the files of one experiment."""
    n = len(per_file)
    order, names, indent, ids, file_values = [], {}, {}, {}, []
    for rows in per_file:
        this = {}
        for key, name, col, wall, tid in rows:
            if key not in names:
                order.append(key)
                names[key], indent[key], ids[key] = name, col, tid
            this[key] = this.get(key, 0.0) + wall
        file_values.append(this)
    # nesting level from GEM's indentation, within this experiment (the two
    # table layouts indent by different amounts)
    cols = sorted(set(indent.values()))
    level = {k: cols.index(indent[k]) for k in order}
    # one value per cmcarc file read (0 when the task is absent from a file)
    samples = {k: [fv.get(k, 0.0) for fv in file_values] for k in order}
    return dict(
        dir=src_dir, n=n, order=order, names=names, indent=indent, ids=ids,
        level=level,
        samples=samples,
        seen_in={k: sum(k in fv for fv in file_values) for k in order},
        # average over the number of files read; error = sample
        # standard deviation across those files (0 when only one file)
        avg={k: sum(samples[k]) / n for k in order},
        std={k: (statistics.stdev(samples[k]) if n > 1 else 0.0) for k in order},
        med={k: statistics.median(samples[k]) for k in order},
        q1={k: percentile(samples[k], 0.25) for k in order},
        q3={k: percentile(samples[k], 0.75) for k in order},
    )


def add_plotted(e):
    """center = value drawn; lo / hi = error bar extent below / above it."""
    if MEDIAN:
        e["center"] = e["med"]
        e["lo"] = {k: e["med"][k] - e["q1"][k] for k in e["order"]}
        e["hi"] = {k: e["q3"][k] - e["med"][k] for k in e["order"]}
    else:
        e["center"] = e["avg"]
        e["lo"] = e["hi"] = e["std"]


# --- run dates ----------------------------------------------------------------
ALL_DATES = os.environ.get("ALL_DATES") == "1"
DATE14 = re.compile(r"(?<!\d)(\d{14})(?!\d)")      # YYYYMMDDhhmmss
DATE10 = re.compile(r"(?<!\d)(\d{10})(?!\d)")      # YYYYMMDDhh


def plausible(stamp):
    y, mo, d, h = int(stamp[:4]), int(stamp[4:6]), int(stamp[6:8]), int(stamp[8:10])
    return 1900 <= y <= 2200 and 1 <= mo <= 12 and 1 <= d <= 31 and h <= 23


def run_date(path, roots):
    """YYYYMMDDhhmmss of a run, from the Runmod file name or, failing that,
    from the folders between it and the experiment's input/output directory
    (the archive's folder); None if there is no date stamp."""
    rel = path
    for root in sorted((r for r in roots if r), key=len, reverse=True):
        if path.startswith(root.rstrip("/") + "/"):
            rel = path[len(root.rstrip("/")) + 1:]
            break
    for part in reversed(rel.split("/")):          # file name first
        for rx, pad in ((DATE14, ""), (DATE10, "0000")):
            for m in rx.finditer(part):
                if plausible(m.group(1)):
                    return m.group(1) + pad
    return None


def show_date(stamp):
    """20250623120000 -> 2025-06-23 12:00 (seconds only when not zero)."""
    out = f"{stamp[:4]}-{stamp[4:6]}-{stamp[6:8]} {stamp[8:10]}:{stamp[10:12]}"
    return out + (f":{stamp[12:14]}" if stamp[12:14] != "00" else "")


def show_dates(stamps, limit=12):
    stamps = sorted(stamps)
    text = ", ".join(show_date(d) for d in stamps[:limit])
    return text + (f", ... ({len(stamps)} in all)" if len(stamps) > limit else "")


# --- read the experiments -------------------------------------------------
args = sys.argv[1:]
groups = []
for a in args:
    if a == SEPARATOR:
        groups.append([])
    else:
        groups[-1].append(a)
loaded = []
for i, (src_dir, paths) in enumerate(zip(SRC_DIRS, groups)):
    per_file = load(paths)
    if not per_file:
        print(f"No task timings could be parsed for {src_dir}; no chart.",
              file=sys.stderr)
        sys.exit(1)
    roots = [src_dir, OUT_DIRS[i]]
    loaded.append([(path, rows, run_date(path, roots)) for path, rows in per_file])
multi = len(loaded) > 1
both = "both" if len(loaded) == 2 else f"all {len(loaded)}"

# With several experiments, keep only the dates present in all of them
date_note = ""
if multi and not ALL_DATES:
    dated = [[f for f in files if f[2]] for files in loaded]
    if not any(dated):
        print("Note: no YYYYMMDDhhmmss date stamp in the Runmod file or archive "
              "names, so dates cannot be matched; all files are used.\n")
    else:
        for i, files in enumerate(loaded):
            undated = [f[0] for f in files if not f[2]]
            if undated:
                print(f"Note: experiment {i + 1}: no date stamp in the name of "
                      f"{len(undated)} file(s); left out:")
                for path in undated:
                    print(f"    {path}")
        date_sets = [set(f[2] for f in files) for files in dated]
        common = set.intersection(*date_sets)
        if not common:
            print(f"No date is common to {both} experiments; no chart.", file=sys.stderr)
            for i, ds in enumerate(date_sets):
                print(f"  Experiment {i + 1} dates: {show_dates(ds) or 'none'}",
                      file=sys.stderr)
            sys.exit(1)
        print(f"Dates common to {both} experiments: {len(common)} "
              f"({show_date(min(common))} to {show_date(max(common))})")
        for i, ds in enumerate(date_sets):
            dropped = ds - common
            if dropped:
                other = "the other experiment" if len(loaded) == 2 else "another experiment"
                print(f"  Experiment {i + 1}: left out {len(dropped)} date(s) missing "
                      f"from {other}: {show_dates(dropped)}")
        print()
        loaded = [[f for f in files if f[2] in common] for files in dated]
        date_note = f"{len(common)} common date{'s' if len(common) != 1 else ''}"

exps = []
for i, (src_dir, files) in enumerate(zip(SRC_DIRS, loaded)):
    exps.append(summarise(src_dir, [rows for _, rows, _ in files]))
    exps[-1]["kind"] = KINDS[i]
    exps[-1]["dates"] = sorted(set(d for _, _, d in files if d))
    add_plotted(exps[-1])

# All tasks, in GEM's tree order: experiment 1's, with each task found only in
# experiment 2 inserted right after the task that precedes it there
order, names, level = [], {}, {}
for e in exps:
    prev = None
    for k in e["order"]:
        if k not in names:
            pos = order.index(prev) + 1 if prev is not None else 0
            # keep after any earlier insertions that already followed prev
            while (pos < len(order) and prev is not None
                   and order[pos] not in e["names"] and level[order[pos]] > e["level"][k]):
                pos += 1
            order.insert(pos, k)
            names[k], level[k] = e["names"][k], e["level"][k]
        prev = k

label = {k: "  " * level[k] + names[k] for k in order}

# --- text tables ------------------------------------------------------------
width = max(len(label[k]) for k in order) + 6
for i, e in enumerate(exps, 1):
    head = f"Experiment {i} - " if multi else ""
    over = "averaged over" if not MEDIAN else "median over"
    print(f"{head}{TABLE_TASK} table: wall clock time per task, {over} "
          f"{count(e['n'], e['kind'])}:")
    print(f"Input directory: {e['dir']}")
    if MEDIAN:
        cols = ("MEDIAN (s)", "Q1 25% (s)", "Q3 75% (s)")
    else:
        cols = ("AVG WALL (s)", "STD DEV (s)", "")
    print(f"  {'TASK (ID)'.ljust(width)}  {cols[0]:>13}  {cols[1]:>12}"
          + (f"  {cols[2]:>12}" if cols[2] else "")
          + f"  {'MIN (s)':>10}  {'MAX (s)':>10}")
    for k in e["order"]:
        tag = f"{'  ' * e['level'][k] + e['names'][k]} ({e['ids'][k]})"
        note = ("" if e["seen_in"][k] == e["n"]
                else f"   (in {e['seen_in'][k]}/{e['n']} files)")
        if MEDIAN:
            stats = (f"{e['med'][k]:13.4f}  {e['q1'][k]:12.4f}  {e['q3'][k]:12.4f}")
        else:
            stats = f"{e['avg'][k]:13.4f}  {e['std'][k]:12.4f}"
        print(f"  {tag.ljust(width)}  {stats}"
              f"  {min(e['samples'][k]):10.4f}  {max(e['samples'][k]):10.4f}{note}")
    if multi:
        missing = [k for k in order if k not in e["center"]]
        if missing:
            print(f"  (not in this experiment: {', '.join(names[k] for k in missing)})")
    print()

# --- which tasks, in which order --------------------------------------------
def avg_of(e, k):
    """Plotted value (mean, or median with -m); 0 when the task is absent."""
    return e["center"].get(k, 0.0)

rank = {k: max(avg_of(e, k) for e in exps) for k in order}

# Tasks the figure may show: all of them, or those picked with -k
pool = order
if TASK_SEL:
    pool, unmatched = [], []
    for pat in TASK_SEL:
        p = pat.upper()
        hits = [k for k in order          # GEM tree order within one pattern
                if fnmatch.fnmatchcase(k, p) or fnmatch.fnmatchcase(names[k].upper(), p)]
        if not hits:
            unmatched.append(pat)
        pool += [k for k in hits if k not in pool]
    if unmatched:
        print(f"Note: -k: no task matches {', '.join(unmatched)}. Tasks available: "
              f"{', '.join(names[k] for k in order)}", file=sys.stderr)
    if not pool:
        print("No task selected with -k is in the timing tables; no chart.",
              file=sys.stderr)
        sys.exit(1)

if TOP_N is not None:
    # the TOP_N tasks with the largest mean (or median) wall clock time
    keys = sorted(pool, key=lambda k: rank[k], reverse=True)[:TOP_N]
elif SORT_BY_TIME:
    keys = sorted(pool, key=lambda k: rank[k], reverse=True)
else:
    keys = pool
# tree indentation only makes sense for the whole tree in GEM's own order
tree_order = TOP_N is None and not SORT_BY_TIME and not TASK_SEL
ylabel = {k: (label[k] if tree_order else names[k]) for k in keys}
keys = list(reversed(keys))           # barh draws bottom-up

# --- figure -------------------------------------------------------------------
def num(v, digits=3):
    """Compact value label: whole seconds from 1000 s up, else significant digits."""
    return f"{v:.0f}" if abs(v) >= 1000 else f"{v:.{digits}g}"


def short(path, limit=100):
    """Keep the end of very long paths (the most specific part)."""
    return path if len(path) <= limit else "…" + path[-(limit - 1):]

ERR = dict(ecolor="#333333", elinewidth=0.9, capsize=2.5, capthick=0.9)
LEVEL_COLORS = ["#1f4e79", "#3b6ea5", "#6c9bd2", "#a7c4e5"]
# one colour per experiment (repeats after 10): blue, orange, green, red, ...
EXP_COLORS = ["#2f6db3", "#e0812c", "#3a9a5b", "#c23b3b", "#8a63b8",
              "#8c6d31", "#d16ba5", "#6b6b6b", "#b5a628", "#1fa3b3"]
n_exp = len(exps)


def exp_names():
    """Short legend name per experiment: folder name, or the last two path
    parts when folder names repeat."""
    base = [os.path.basename(e["dir"].rstrip("/")) or e["dir"] for e in exps]
    if len(set(base)) == len(base):
        return base
    return ["/".join(e["dir"].rstrip("/").split("/")[-2:]) for e in exps]


def value_text(e, k, v, err):
    """Label printed next to a bar."""
    if k not in e["center"]:
        return "n/a"
    if e["n"] == 1:
        return num(v)
    if MEDIAN:
        return f"{num(v)} [{num(e['q1'][k])}–{num(e['q3'][k])}]"
    return f"{num(v)} ± {num(err, 2)}"


def bar_style(i, e, ks):
    """Colours and legend entry of experiment i's bars."""
    if multi:
        return (EXP_COLORS[i % len(EXP_COLORS)],
                f"Exp {i + 1}: {exp_names()[i]} ({count(e['n'], e['kind'])})")
    return [LEVEL_COLORS[min(level[k], len(LEVEL_COLORS) - 1)] for k in ks], None


# each task gets a band 0.8 wide shared by the experiments
band = 0.8
width = band / n_exp
label_size = 7 if not multi else (6.5 if n_exp == 2 else 6 if n_exp <= 4 else 5.5)
vmax = max((avg_of(e, k) + e["hi"].get(k, 0.0)) for e in exps for k in keys) or 1.0

if not VERTICAL:
    # horizontal bars, first task at the top, experiment 1 at the top of a band
    offsets = [band / 2 - width * (i + 0.5) for i in range(n_exp)]
    per_task = 0.28 if not multi else max(0.5, 0.21 * n_exp)
    fig, ax = plt.subplots(figsize=(11, max(3.5, per_task * len(keys) + 2.0 + 0.15 * n_exp)))
    for i, (e, off) in enumerate(zip(exps, offsets)):
        ys = [y + off for y in range(len(keys))]
        vals = [avg_of(e, k) for k in keys]
        lows = [e["lo"].get(k, 0.0) for k in keys]
        errs = [e["hi"].get(k, 0.0) for k in keys]
        colors, legend = bar_style(i, e, keys)
        # no error bars when there is a single run (they would all be zero)
        ax.barh(ys, vals, height=width, color=colors,
                xerr=[lows, errs] if e["n"] > 1 else None,
                error_kw=ERR, label=legend)
        # value labels just past the end of each error bar
        for y, k, v, err in zip(ys, keys, vals, errs):
            ax.text(v + err + 0.01 * vmax, y, value_text(e, k, v, err),
                    va="center", fontsize=label_size)
    ax.set_yticks(range(len(keys)))
    # left-aligned monospace labels so the tree indentation shows
    ax.set_yticklabels([ylabel[k] for k in keys], fontfamily="monospace", fontsize=8,
                       ha="left")
    ax.tick_params(axis="y", pad=4.9 * max(len(ylabel[k]) for k in keys) + 6)
    ax.set_xlim(0, vmax * 1.2)
    ax.set_ylim(-0.6, len(keys) - 0.4)
    ax.set_xlabel("Wall clock time (s)")
else:
    # vertical bars, first task on the left, experiment 1 on the left of a band
    xkeys = list(reversed(keys))          # keys is bottom-up for barh
    offsets = [-band / 2 + width * (i + 0.5) for i in range(n_exp)]
    per_task = 0.32 if not multi else max(0.55, 0.24 * n_exp)
    longest = max(len(names[k]) + 2 * level[k] for k in xkeys)
    fig, ax = plt.subplots(figsize=(max(8.0, per_task * len(xkeys) + 2.0),
                                    6.0 + 0.07 * longest))
    for i, (e, off) in enumerate(zip(exps, offsets)):
        xs = [x + off for x in range(len(xkeys))]
        vals = [avg_of(e, k) for k in xkeys]
        lows = [e["lo"].get(k, 0.0) for k in xkeys]
        errs = [e["hi"].get(k, 0.0) for k in xkeys]
        colors, legend = bar_style(i, e, xkeys)
        ax.bar(xs, vals, width=width, color=colors,
               yerr=[lows, errs] if e["n"] > 1 else None,
               error_kw=ERR, label=legend)
        # value labels just above each error bar, reading upwards
        for x, k, v, err in zip(xs, xkeys, vals, errs):
            ax.text(x, v + err + 0.01 * vmax, value_text(e, k, v, err),
                    ha="center", va="bottom", rotation=90, fontsize=label_size)
    ax.set_xticks(range(len(xkeys)))
    # names read upwards and hang from the axis; in tree order each nesting
    # level starts further down (trailing spaces), like the indentation
    xlabels = [names[k] + ("  " * level[k] if tree_order else "") for k in xkeys]
    ax.set_xticklabels(xlabels, fontfamily="monospace", fontsize=8,
                       rotation=90, ha="center", va="top")
    ax.set_xlim(-0.6, len(xkeys) - 0.4)
    ax.set_ylim(0, vmax * 1.3)            # room for the rotated value labels
    ax.set_ylabel("Wall clock time (s)")

selected = " selected" if TASK_SEL else ""
if TOP_N is not None and len(keys) < len(pool):
    top_note = f"top {len(keys)} of {len(pool)}{selected} tasks"
elif TASK_SEL:
    top_note = f"{len(keys)} selected task{'s' if len(keys) != 1 else ''}"
else:
    top_note = ""
err_note = ("" if all(e["n"] == 1 for e in exps) else
            "error bars = interquartile range (25th–75th percentile)" if MEDIAN else
            "error bars = ±1 standard deviation")
head = ("GEM OMP timings on PE #0" if FORMATS == {"omp"} else f"GEM timings on PE {PE_NUM}")
title = [f"{head}, {TABLE_TASK} table: {STAT_WORD} wall clock time per task"]
col_note = (f"{'MaxSec' if WALL_COL == 'max' else 'MinSec'} column"
            if "v529" in FORMATS else "")
if multi:
    if n_exp <= 4:
        for i, e in enumerate(exps, 1):
            title.append(f"Exp {i}: {short(e['dir'])} ({count(e['n'], e['kind'])})")
    else:
        title.append(f"{n_exp} experiments (see legend)")
    notes = ", ".join(x for x in (top_note, date_note, col_note, err_note) if x)
else:
    e = exps[0]
    title.append(f"Input directory: {short(e['dir'], 110)}")
    notes = ", ".join(x for x in (top_note, count(e['n'], e['kind']), col_note, err_note)
                      if x)
if notes:
    title.append(f"({notes})")
ax.set_title("\n".join(title), fontsize=10)
if multi:
    ax.legend(loc="best" if VERTICAL else "lower right",
              fontsize=8 if n_exp <= 4 else 7, framealpha=0.9)
ax.grid(axis="y" if VERTICAL else "x", alpha=0.3)
ax.set_axisbelow(True)
fig.tight_layout()
fig.savefig(CHART, dpi=150)
print(f"Chart written to: {CHART}")
if SHOW:
    plt.show()
PYEOF
    chart_status=$?
fi

if [ -n "$failed" ]; then
    echo "Failed to extract:$failed" >&2
    exit 2
fi
exit "$chart_status"
