#!/usr/bin/env bash
#
# gen_dates.sh - generate a series of dates in yyyymmddhh format
#
# Usage:
#   gen_dates.sh START COUNT INCREMENT   (COUNT dates, starting at START)
#   gen_dates.sh START END   INCREMENT   (all dates from START up to END)
#
#   START      start date, format yyyymmddhh (e.g. 2026110400)
#   COUNT      number of dates to output (the start date counts as the first)
#   END        final date, format yyyymmddhh. Dates are generated until
#              END is reached (END is included if it falls on a step).
#              The total number of dates is then printed on stderr.
#   INCREMENT  hours between consecutive dates (may be negative)
#
# The second argument is treated as END when it is exactly 10 digits,
# and as COUNT otherwise.
#
# Examples:
#   gen_dates.sh 2026103118 4 6
#   gen_dates.sh 2026103118 2026110112 6     -> same 4 dates + "Total dates: 4"
#
# Times are treated as UTC, so daylight-saving changes never skip or
# repeat an hour. Requires GNU date (on macOS: install coreutils, use gdate).

set -euo pipefail

usage() {
    echo "Usage: $(basename "$0") START(yyyymmddhh) COUNT|END(yyyymmddhh) INCREMENT_HOURS" >&2
    exit 1
}

[[ $# -eq 3 ]] || usage

start=$1
second=$2
incr=$3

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

# --- Mode 2: end date given ---------------------------------------------------
if [[ $second =~ ^[0-9]{10}$ ]]; then
    end_epoch=$(to_epoch "$second" END)

    if (( incr == 0 )); then
        echo "Error: INCREMENT cannot be 0 when an END date is given" >&2
        exit 1
    fi
    if (( (incr > 0 && end_epoch < start_epoch) || (incr < 0 && end_epoch > start_epoch) )); then
        echo "Error: END is not reachable from START with INCREMENT $incr" >&2
        exit 1
    fi

    n=0
    t=$start_epoch
    while (( (incr > 0 && t <= end_epoch) || (incr < 0 && t >= end_epoch) )); do
        fmt "$t"
        (( ++n ))
        t=$(( t + step ))
    done
    echo "Total dates: $n" >&2
    exit 0
fi

# --- Mode 1: count given ------------------------------------------------------
[[ $second =~ ^[0-9]+$ ]] || { echo "Error: COUNT must be a non-negative integer or END a yyyymmddhh date" >&2; exit 1; }

for (( i = 0; i < second; i++ )); do
    fmt $(( start_epoch + i * step ))
done
