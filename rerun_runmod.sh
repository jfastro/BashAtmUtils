#!/bin/bash
#
# rerun_runmod.sh - re-run a GEM 5.3 Maestro "Runmod" task outside Maestro, using only
#                   what task_setup left in the task directory (bin/, input/, .setup/, work/).
#
# Reconstructed from the Runmod abort listing of N2IC5DA3V1E25 / 20250617120000 / Runmod+000
# (job 7476875.sc8pbs-01-ib, 2026-12-08).  It replays what Runmod.tsk did:
#     restore env -> copy model_settings.nml (+ Out3_etik_S) -> runmod.sh -no_setup
#
# Usage:  rerun_runmod.sh [options]
#   -s DIR          source Runmod task dir (default: the Runmod+000 dir of the listing)
#   -o DIR          new run dir (default: <src>.rerun_YYYYmmdd_HHMMSS, next to the source)
#   --inplace       run in the source dir itself (old work/ and output/ are renamed, not deleted)
#   --prepare       only build the run dir and stop; edit work/cfg_0000/model_settings.nml,
#                   then call again with the same -o DIR (or --inplace) to run it
#   --copy-inputs   replace input links that point into the experiment (Prep output, suite
#                   config) by real copies, so a suite cleanup can't break the rerun
#   --post          keep GEM output post-processing (launch_sortie.sh = GM_process_output.sh).
#                   Off by default: it talks to Maestro and transfers output into the suite.
#   --ssm           rebuild the environment with r.load.dot instead of the .setup snapshot
#   --submit        prepare here, then submit the run to PBS with ord_soumet
#   -p NPEXxNPEYxNOMP  topology (default 40x32x1, as in the original run)
#   -t SECONDS      wallclock for --submit, also exported as JobTimeLimit (default 10800)
#   -m MACH         ord_soumet -mach for --submit (default conrad)
#   -q QUEUE        ord_soumet -q for --submit (default: ord_soumet's own default)
#   -c MEM          ord_soumet -cm for --submit (use what your suite's Runmod resources ask)
#
# Without --submit, the run phase must execute inside a PBS job with enough cores
# (r.run_in_parallel takes the nodes from PBS).
#
# Output: GEM writes to <run dir>/output/cfg_0000/laststep_*; log in <run dir>/rerun_runmod.log

RR_SRC_DEFAULT=/home/sprj400/.suites/N2IC5DA3V1E25/hub/conrad/work/20250617120000//main/assimcycle/prog/forecast/gem/Runmod+000
RR_ETIK_DEFAULT=N2IC5DA3V1E2                 # MOD_GEM_etik in the listing

# ---- values taken from the listing -------------------------------------------------------
RR_PTOPO=40x32x1; RR_SMT=0x0; RR_INORDER=1; RR_NODESPEC=NoNe; RR_CFG=0:0
RR_WALL=10800; RR_MACH=conrad; RR_QUEUE=""; RR_CMEM=""

die() { printf 'ERROR: %b\n' "$*" >&2; exit 1; }
log() { printf '[%s] %s\n' "$(date -u '+%F %T')" "$*"; }

RR_SRC=$RR_SRC_DEFAULT; RR_NEW=""; RR_INPLACE=0; RR_PREPARE_ONLY=0; RR_COPY=0
RR_POST=0; RR_SSM=0; RR_SUBMIT=0
while (($#)); do
  case $1 in
    -s) RR_SRC=$2; shift ;;
    -o) RR_NEW=$2; shift ;;
    --inplace) RR_INPLACE=1 ;;
    --prepare) RR_PREPARE_ONLY=1 ;;
    --copy-inputs) RR_COPY=1 ;;
    --post) RR_POST=1 ;;
    --ssm) RR_SSM=1 ;;
    --submit) RR_SUBMIT=1 ;;
    -p) RR_PTOPO=$2; shift ;;
    -t) RR_WALL=$2; shift ;;
    -m) RR_MACH=$2; shift ;;
    -q) RR_QUEUE=$2; shift ;;
    -c) RR_CMEM=$2; shift ;;
    -h|--help) sed -n '2,/^[^#]/{/^#/s/^# \{0,1\}//p}' "$0"; exit 0 ;;
    *) die "unknown option: $1 (see -h)" ;;
  esac
  shift
done

RR_SELF=$(readlink -f "$0")
RR_LOGIN_PATH=$PATH
[[ -d $RR_SRC ]] || die "source dir not found: $RR_SRC"
RR_SRC=$(readlink -f "$RR_SRC")
[[ -d $RR_SRC/bin && -d $RR_SRC/input ]] || die "$RR_SRC has no bin/ or input/: not a task_setup dir"

if ((RR_INPLACE)); then
  RR_NEW=$RR_SRC
else
  RR_NEW=${RR_NEW:-${RR_SRC%/}.rerun_$(date +%Y%m%d_%H%M%S)}
  [[ -e $RR_NEW ]] && RR_NEW=$(readlink -f "$RR_NEW")
fi
[[ $RR_NEW == "$RR_SRC" ]] && RR_INPLACE=1
# in place, the stub post-processing must not touch the original bin/
if ((RR_INPLACE)); then RR_BIN=$RR_NEW/bin_rerun; else RR_BIN=$RR_NEW/bin; fi

IFS=x read -r RR_NPEX RR_NPEY RR_NOMP <<<"${RR_PTOPO,,}"
RR_NPE=$((RR_NPEX * RR_NPEY))
((RR_NPE > 0)) || die "bad -p $RR_PTOPO"

# ---- environment -------------------------------------------------------------------------
# .setup/task_setup_set.txt is the `set` dump Maestro took after sourcing the module configs
# (r.load.dot of the GEM bundle, MOD_GEM_*, CMCCONST, FST_OPTIONS ...): same binaries/libs.
restore_env() {
  local snap=$RR_SRC/.setup/task_setup_set.txt line name val n=0
  if ((RR_SSM == 0)) && [[ -s $snap ]]; then
    log "Restoring environment from $snap"
    while IFS= read -r line; do
      [[ $line =~ ^[A-Za-z_][A-Za-z0-9_]*\ \(\)\ *$ ]] && break     # functions follow the variables
      [[ $line =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
      name=${BASH_REMATCH[1]}; val=${BASH_REMATCH[2]}
      [[ $val == \(* ]] && continue                                   # arrays
      case $name in
        BASH*|SHELLOPTS|EUID|UID|PPID|SHLVL|PWD|OLDPWD|HOME|USER|LOGNAME|HOSTNAME|HOSTTYPE|\
        MACHTYPE|OSTYPE|IFS|PS[1-4]|RANDOM|SRANDOM|SECONDS|LINENO|FUNCNAME|GROUPS|DIRSTACK|\
        COLUMNS|LINES|_|HIST*|TERM|DISPLAY|SSH_*|XDG_*|MAIL*|OPT*|PIPESTATUS|EPOCH*|COMP_*|\
        TMPDIR|PBS_*|NCPUS|OMP_NUM_THREADS|MKL_NUM_THREADS|BATCH_*|JobStartTime|JobTimeLimit|\
        TASK_*|TS_*|Call*|RR_*)
          continue ;;
      esac
      if eval "$name=$val" 2>/dev/null; then export "${name?}"; n=$((n + 1)); fi
    done <"$snap"
    ((n > 0)) || die "nothing usable in $snap; try --ssm"
    export PATH=$PATH:$RR_LOGIN_PATH          # snapshot first, login PATH as fallback
    log "  $n variables restored"
  else
    log "Rebuilding environment with r.load.dot (packages from the listing)"
    . r.load.dot eccc/cmd/cmdi/source_cfg/6.5 eccc/cmd/cmdi/getdata/5.14 eccc/cmo/cmoi/base/20260205 ||
      die "r.load.dot failed: is ordenv loaded?"
    . r.load.dot eccc/mrd/rpn/utils/20260922-beta eccc/mrd/rpn/libs/20260922-beta /home/ggo000/ssm/hrdps/14.1.5
    . r.load.dot /fs/ssm/eccc/mrd/rpn/models/gem/bundles/5.3.0-b03
    export FST_OPTIONS=BACKEND=RSF LANG=POSIX GEM_check_settings=0
    export CMCCONST=/fs/ssm/eccc/mrd/rpn/MIG/GEM/d/gem-data/gem-data_4.2.0/gem-data_4.2.0_all/share/data/dfiles/datafiles/constants
  fi
  export OMP_NUM_THREADS=$RR_NOMP MKL_NUM_THREADS=$RR_NOMP
  export TASK_BASEDIR=$RR_NEW TASK_BIN=$RR_BIN TASK_INPUT=$RR_NEW/input \
         TASK_WORK=$RR_NEW/work TASK_OUTPUT=$RR_NEW/output
}

# ---- prepare the run dir -----------------------------------------------------------------
prepare() {
  local broken d cfgdir f tgt ts exp saved_work=$RR_SRC/work
  log "Source : $RR_SRC"
  log "Run dir: $RR_NEW"

  if ((RR_COPY)); then
    exp=${expname:-$(sed -nE 's#.*/(\.suites|maestro)/([^/]+)/.*#\2#p' <<<"$RR_SRC")}
    [[ -n $exp ]] || die "--copy-inputs: cannot work out the experiment name"
  fi
  broken=$(find -L "$RR_SRC/bin" "$RR_SRC/input" -type l 2>/dev/null)
  [[ -z $broken ]] || die "these links in the source dir point to files that no longer exist:\n$broken"

  if ((RR_INPLACE)); then
    ts=$(date +%Y%m%d_%H%M%S)
    for d in work output; do
      [[ -e $RR_SRC/$d ]] && mv "$RR_SRC/$d" "$RR_SRC/$d.failed_$ts" && log "  kept old $d/ as $d.failed_$ts"
    done
    saved_work=$RR_SRC/work.failed_$ts
    rm -rf "$RR_BIN"
  else
    [[ -e $RR_NEW ]] && die "$RR_NEW already exists (and is not a prepared, not-yet-run dir)"
    mkdir -p "$RR_NEW" || die "cannot create $RR_NEW"
    cp -a "$RR_SRC/input" "$RR_NEW/"                               # links stay links
    [[ -d $RR_SRC/.setup ]] && cp -a "$RR_SRC/.setup" "$RR_NEW/"
  fi
  cp -a "$RR_SRC/bin" "$RR_BIN"
  mkdir -p "$RR_NEW/work" "$RR_NEW/output"

  if ((RR_COPY)); then
    log "Copying inputs that live in experiment $exp"
    for f in "$RR_NEW"/input/cfg_*/*; do
      [[ -L $f ]] || continue
      tgt=$(readlink -f "$f")
      [[ $tgt == */"$exp"/* ]] || continue
      rm "$f" && cp -rL "$tgt" "$f" || die "copy of $tgt failed"
      log "  copied $(basename "$f")  ($(du -sh "$f" | cut -f1))"
    done
  fi

  if ((RR_POST == 0)); then
    rm -f "$RR_BIN/launch_sortie.sh"
    printf '#!/bin/bash\n# post-processing disabled by rerun_runmod.sh: output stays in output/cfg_*/laststep_*\nexit 0\n' \
      >"$RR_BIN/launch_sortie.sh"
    chmod +x "$RR_BIN/launch_sortie.sh"
    log "Post-processing disabled (use --post to keep it)"
  fi

  # what Runmod.tsk does before runmod.sh: namelist into work/cfg_N with the run's etiket
  for cfgdir in "$RR_NEW"/input/cfg_*; do
    d=$(basename "$cfgdir")
    mkdir -p "$RR_NEW/work/$d"
    if [[ -s $saved_work/$d/model_settings.nml ]]; then
      cp "$saved_work/$d/model_settings.nml" "$RR_NEW/work/$d/"     # exactly what ran last time
      log "  $d: model_settings.nml taken from the previous run's work/"
    else
      cp "$cfgdir/model_settings.nml" "$RR_NEW/work/$d/" || die "no model_settings.nml in $cfgdir"
      rpy.nml_set -f "$RR_NEW/work/$d/model_settings.nml" "out/Out3_etik_S='${MOD_GEM_etik:-$RR_ETIK_DEFAULT}'" ||
        die "rpy.nml_set failed"
      log "  $d: model_settings.nml from input/, Out3_etik_S=${MOD_GEM_etik:-$RR_ETIK_DEFAULT}"
    fi
  done
  touch "$RR_NEW/.rerun_prepared"
}

# ---- run (inside a PBS job) --------------------------------------------------------------
run() {
  local rc _status=UNKNOWN _endstep=
  [[ -n ${PBS_JOBID:-} ]] || die "not inside a PBS job: use --submit, or qsub -I with $RR_NPE cores"
  rm -f "$RR_NEW/.rerun_prepared"
  exec > >(tee -a "$RR_NEW/rerun_runmod.log") 2>&1

  export BATCH_MPI_CPUS=$RR_NPE JobStartTime=$(date +%s) JobTimeLimit=$RR_WALL
  # runmod.sh reports its status the r.call.dot way, through $CallReturns
  export CallCmd=$TASK_BIN/runmod.sh CallRetvar=CallRetvar CallReturns=$TASK_WORK/.runmod_status.$$
  rm -f "$CallReturns"

  cd "$TASK_WORK" || die "cannot cd to $TASK_WORK"
  log "Running GEM ($(readlink -f "$TASK_BIN/ATM_MOD.Abs")) on $RR_NPE PEs ($RR_PTOPO), job $PBS_JOBID"
  "$TASK_BIN/runmod.sh" -ptopo "$RR_PTOPO" -smt "$RR_SMT" -inorder "$RR_INORDER" -nodespec "$RR_NODESPEC" \
    -barrier -timing 0 -cfg "$RR_CFG" -no_setup -debug 0
  rc=$?
  [[ -f $CallReturns ]] && . "$CallReturns" && rm -f "$CallReturns"
  log "runmod.sh exit code $rc, status $_status"
  case $_status in
    ED) log "Integration completed. Output: $TASK_OUTPUT/cfg_*"; exit 0 ;;
    RS) log "GEM stopped at a restart point (step ${_endstep:-?}); this script does not chain restarts"; exit 2 ;;
    *)  log "Run FAILED. Per-PE listings: $TASK_WORK/tmpdir*"; exit 1 ;;
  esac
}

# ---- submit ------------------------------------------------------------------------------
submit() {
  local job=$RR_NEW/rerun_job.sh opts=()
  command -v ord_soumet >/dev/null || die "ord_soumet not found"
  ((RR_POST)) && opts+=(--post)
  ((RR_SSM)) && opts+=(--ssm)
  printf '#!/bin/bash\nexec %q -s %q -o %q -p %q -t %q %s\n' \
    "$RR_SELF" "$RR_SRC" "$RR_NEW" "$RR_PTOPO" "$RR_WALL" "${opts[*]}" >"$job"
  chmod +x "$job"
  local args=(-jn "rerun_Runmod" -mach "$RR_MACH" -cpus "${RR_NPE}x${RR_NOMP}" -mpi -t "$RR_WALL" -listing "$RR_NEW")
  [[ -n $RR_QUEUE ]] && args+=(-q "$RR_QUEUE")
  [[ -n $RR_CMEM ]] && args+=(-cm "$RR_CMEM")
  log "ord_soumet $job ${args[*]}"
  ord_soumet "$job" "${args[@]}" || die "ord_soumet failed"
  log "Submitted. Listing will be in $RR_NEW"
}

# ---- main --------------------------------------------------------------------------------
restore_env
if [[ -f $RR_NEW/.rerun_prepared ]]; then
  log "$RR_NEW is already prepared: skipping preparation"
else
  prepare
fi
((RR_PREPARE_ONLY)) && { log "Prepared. Edit $RR_NEW/work/cfg_*/model_settings.nml if needed, then rerun with -o $RR_NEW"; exit 0; }
((RR_SUBMIT)) && { submit; exit 0; }
run
