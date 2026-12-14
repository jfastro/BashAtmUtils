#!/usr/bin/env bash
#
# gen_dates.sh - generate a series of dates in yyyymmddhh format
#
# Usage:
#   gen_dates.sh [-d DIR] START COUNT INCREMENT   (COUNT dates, starting at START)
#   gen_dates.sh [-d DIR] START END   INCREMENT   (all dates from START up to END)
#
#   START      start date, format yyyymmddhh (e.g. 2026110400)
#   COUNT      number of dates to output (the start date counts as the first)
#   END        final date, format yyyymmddhh. Dates are generated until
#              END is reached (END is included if it falls on a step).
#              The total number of dates is then printed on stderr.
#   INCREMENT  hours between consecutive dates (may be negative)
#
#   -d DIR     instead of listing the dates, check that DIR contains, for
#              every generated date, at least one file whose name contains
#              that date. Missing dates are printed on stdout, a summary on
#              stderr. Exit status: 0 if all dates are present, 2 if any
#              is missing. Only the top level of DIR is searched.
#
# The second positional argument is treated as END when it is exactly
# 10 digits, and as COUNT otherwise.
#
# Examples:
#   gen_dates.sh 2026103118 4 6
#   gen_dates.sh 2026103118 2026110112 6            -> 4 dates + "Total dates: 4"
#   gen_dates.sh -d /data/runs 2026103118 2026110112 6
#
# Times are treated as UTC, so daylight-saving changes never skip or
# repeat an hour. Requires GNU date (on macOS: install coreutils, use gdate).

set -euo pipefail

usage() {
    echo "Usage: $(basename "$0") [-d DIR] START(yyyymmddhh) COUNT|END(yyyymmddhh) INCREMENT_HOURS" >&2
    exit 1
}

# --- Options ------------------------------------------------------------------
check_dir=""
while getopts ":d:h" opt; do
    case $opt in
        d) check_dir=$OPTARG ;;
        h) usage ;;
        :) echo "Error: option -$OPTARG needs an argument" >&2; usage ;;
        *) echo "Error: unknown option -$OPTARG" >&2; usage ;;
    esac
done
shift $(( OPTIND - 1 ))

[[ $# -eq 3 ]] || usage

start=$1
second=$2
incr=$3

if [[ -n $check_dir && ! -d $check_dir ]]; then
    echo "Error: '$check_dir' is not a directory" >&2
    exit 1
fi

# Pick GNU date (gdate on macOS if available)
DATE=date
command -v gdate >/dev/null 2>&1 && DATE=gdate

# Convert yyyymmddhh to epoch seconds, validating it; prints the epoch
to_epoch() {
    local d=$1 label=$2 e
    [[ $d =~ ^[0-9]{10}$ ]] || { echo "Error: $label must be yyyymmddhh" >&2; exit 1; }
    if ! e=$(TZ=UTC $DATE -d "${d:0:4}-${d:4:2}-${d:6:2} ${d:8:2}:00:00" +%s 2>/dev/null) \
       || [[ $(TZ=UTC $DATE -d "@$e" +%Y%m%d%H) != "$d" ]]; then
        echo "Error: invalid $label date '$d'" >&2
        exit 1
    fi
    echo "$e"
}

fmt() { TZ=UTC $DATE -d "@$1" +%Y%m%d%H; }

# --- Validate input -----------------------------------------------------------
[[ $incr =~ ^-?[0-9]+$ ]] || { echo "Error: INCREMENT must be an integer" >&2; exit 1; }
start_epoch=$(to_epoch "$start" START)
step=$(( incr * 3600 ))

# --- Generate the dates into an array -----------------------------------------
dates=()
end_mode=0

if [[ $second =~ ^[0-9]{10}$ ]]; then
    # Mode 2: end date given
    end_mode=1
    end_epoch=$(to_epoch "$second" END)

    if (( incr == 0 )); then
        echo "Error: INCREMENT cannot be 0 when an END date is given" >&2
        exit 1
    fi
    if (( (incr > 0 && end_epoch < start_epoch) || (incr < 0 && end_epoch > start_epoch) )); then
        echo "Error: END is not reachable from START with INCREMENT $incr" >&2
        exit 1
    fi

    t=$start_epoch
    while (( (incr > 0 && t <= end_epoch) || (incr < 0 && t >= end_epoch) )); do
        dates+=("$(fmt "$t")")
        t=$(( t + step ))
    done
else
    # Mode 1: count given
    [[ $second =~ ^[0-9]+$ ]] || { echo "Error: COUNT must be a non-negative integer or END a yyyymmddhh date" >&2; exit 1; }
    for (( i = 0; i < second; i++ )); do
        dates+=("$(fmt $(( start_epoch + i * step )))")
    done
fi

total=${#dates[@]}

# --- Output: plain list -------------------------------------------------------
if [[ -z $check_dir ]]; then
    (( total > 0 )) && printf '%s\n' "${dates[@]}"
    (( end_mode )) && echo "Total dates: $total" >&2
    exit 0
fi

# --- Output: check the directory ----------------------------------------------
# Read all file names once (hidden files included), one per line.
shopt -s nullglob dotglob
names=""
for f in "$check_dir"/*; do
    names+="${f##*/}"$'\n'
done

missing=0
for d in "${dates[@]}"; do
    if [[ $names != *"$d"* ]]; then
        echo "$d"
        (( ++missing ))
    fi
done

echo "Checked $total dates in '$check_dir': $(( total - missing )) found, $missing missing" >&2
(( missing == 0 )) || exit 2
