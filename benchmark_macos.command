#!/bin/zsh
# =============================================================================
# LTspice benchmark for macOS (Apple silicon and Intel)
#
# Companion to benchmark.ps1 (Windows). Same six circuits, same result format.
# Based on LTSpiceBenchmark by Eric Sims (https://github.com/ericsims/LTSpiceBenchmark).
#
# By default it runs the schematics (.asc) directly, which works with LTspice 26
# for Mac. Older Mac builds that cannot run schematics in batch mode can use the
# portable netlists the Windows benchmark exports to ./netlists (--use-netlists).
#
# Usage:  zsh benchmark_macos.command [options]      (or double-click it)
#   --ltspice PATH        LTspice.app (or the binary inside it)
#   --arch auto|arm64|x86_64
#                         auto = native arm64 when the build has it, else Rosetta 2.
#                         Use both on a universal build to measure Rosetta's cost.
#   --iterations N        run the suite N times, report medians (default 1)
#   --baseline-runs N     timed start-up runs after one warm-up (default 5)
#   --timeout-min N       per-circuit limit in minutes (default 30)
#   --lib-dir DIR         LTspice library folder (found automatically)
#   --workdir DIR         scratch folder (default $TMPDIR/LTSpiceBenchmark_work)
#   --tag TEXT            label stored with the result
#   --keep-outputs        keep .raw files
#   --use-netlists        run ./netlists/*.net (exported by the Windows script)
#                         instead of the schematics
#   --no-pause            don't wait for a key press at the end
# =============================================================================

emulate -R zsh
setopt pipe_fail no_nomatch
zmodload zsh/datetime 2>/dev/null || { print -u2 "This script needs zsh with the zsh/datetime module."; exit 1 }

SCRIPT_VERSION=2.1-mac
SCRIPT_DIR=${0:A:h}
BENCH_FILES=(DCopPnt LT3845_TA01 BuckBoost MonteCarlo SettleTime Electrometer)
NETLIST_DIR=$SCRIPT_DIR/netlists
REPORT_FILE=$SCRIPT_DIR/LTSpiceBenchmarkReport.txt

LTSPICE_ARG=${LTSPICE_APP:-}
RUN_ARCH=auto
ITERATIONS=1
BASELINE_RUNS=5
TIMEOUT_MIN=30
LIB_DIR=""
WORKDIR="${TMPDIR:-/tmp}"; WORKDIR="${WORKDIR%/}/LTSpiceBenchmark_work"
TAG=""
KEEP=0
USE_ASC=1
NO_PAUSE=0

# Numbers in this script and in LTspice's logs use '.' as the decimal point.
if [[ -n ${LC_ALL:-} ]]; then export LC_ALL=C; else export LC_NUMERIC=C; fi

finish() {
  if (( ! NO_PAUSE )) && [[ -t 0 ]]; then
    print
    read -s -k1 "?Press any key to close..."
    print
  fi
  exit $1
}
die()  { print -u2; print -u2 -- "ERROR: $*"; finish 1 }
warn() { print -- "WARNING: $*" }
clean() { local s=${1//$'\r'/}; s=${s//$'\n'/ }; s=${s//,/;}; print -r -- "${s## }" }
fmt3() { [[ -n $1 ]] && printf '%.3f' $1 }

usage() { sed -n '2,27p' "$0" | sed 's/^# \{0,1\}//' }

while (( $# )); do
  case $1 in
    --ltspice)       LTSPICE_ARG=$2; shift 2 ;;
    --arch)          RUN_ARCH=$2; shift 2 ;;
    --iterations)    ITERATIONS=$2; shift 2 ;;
    --baseline-runs) BASELINE_RUNS=$2; shift 2 ;;
    --timeout-min)   TIMEOUT_MIN=$2; shift 2 ;;
    --lib-dir)       LIB_DIR=$2; shift 2 ;;
    --workdir)       WORKDIR=$2; shift 2 ;;
    --tag)           TAG=$2; shift 2 ;;
    --keep-outputs)  KEEP=1; shift ;;
    --use-asc)       USE_ASC=1; shift ;;   # default; kept for older command lines
    --use-netlists)  USE_ASC=0; shift ;;
    --no-pause)      NO_PAUSE=1; shift ;;
    -h|--help)       usage; exit 0 ;;
    *)               print -u2 "Unknown option: $1"; usage; exit 2 ;;
  esac
done
[[ $ITERATIONS == <1-20> ]]    || die "--iterations must be 1..20"
[[ $BASELINE_RUNS == <1-20> ]] || die "--baseline-runs must be 1..20"
[[ $TIMEOUT_MIN == <1-600> ]]  || die "--timeout-min must be 1..600"
TIMEOUT_S=$(( TIMEOUT_MIN * 60 ))

print "LTspice Benchmark (macOS)"
print "script $SCRIPT_VERSION"

# --- Find LTspice -------------------------------------------------------------
APP=""; EXE=""
if [[ -n $LTSPICE_ARG && -f $LTSPICE_ARG && -x $LTSPICE_ARG ]]; then
  EXE=${LTSPICE_ARG:A}; APP=${EXE:h:h:h}
else
  for c in "$LTSPICE_ARG" /Applications/LTspice.app "$HOME/Applications/LTspice.app" \
           /Applications/LTspice*.app(N) "$HOME"/Applications/LTspice*.app(N); do
    [[ -n $c && -d $c ]] && { APP=${c:A}; break }
  done
  if [[ -z $APP ]]; then
    c=$(mdfind 'kMDItemContentType == "com.apple.application-bundle" && kMDItemFSName == "LTspice*.app"c' 2>/dev/null | head -1)
    [[ -n $c && -d $c ]] && APP=$c
  fi
  [[ -n $APP ]] || die "LTspice.app not found. Install it from https://www.analog.com/ltspice, start it once, or pass --ltspice /path/to/LTspice.app"
  bexe=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Contents/Info.plist" 2>/dev/null)
  EXE=$APP/Contents/MacOS/${bexe:-LTspice}
fi
[[ -x $EXE ]] || die "No executable at $EXE"
LT_VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist" 2>/dev/null)
LT_BUILD=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist" 2>/dev/null)
[[ -n $LT_BUILD && $LT_BUILD != $LT_VERSION ]] && LT_VERSION="$LT_VERSION ($LT_BUILD)"

FILE_INFO=$(file -b "$EXE" 2>/dev/null)
HAS_ARM=0; HAS_X86=0
[[ $FILE_INFO == *arm64* ]] && HAS_ARM=1
[[ $FILE_INFO == *x86_64* ]] && HAS_X86=1
BIN_ARCHS=()
(( HAS_ARM )) && BIN_ARCHS+=arm64
(( HAS_X86 )) && BIN_ARCHS+=x86_64
BIN_ARCH_STR=${(j:+:)BIN_ARCHS}; [[ -z $BIN_ARCH_STR ]] && BIN_ARCH_STR=unknown

IS_APPLE_SILICON=$(sysctl -n hw.optional.arm64 2>/dev/null); [[ $IS_APPLE_SILICON == 1 ]] || IS_APPLE_SILICON=0
SHELL_TRANSLATED=$(sysctl -n sysctl.proc_translated 2>/dev/null); [[ $SHELL_TRANSLATED == 1 ]] || SHELL_TRANSLATED=0
rosetta_ok() { arch -x86_64 /usr/bin/true 2>/dev/null }

LAUNCH=()
case $RUN_ARCH in
  auto)
    if (( IS_APPLE_SILICON )); then
      if (( HAS_ARM )); then LAUNCH=(arch -arm64); RUN_ARCH_STR=arm64
      else
        rosetta_ok || die "This LTspice build is Intel-only and Rosetta 2 is not installed. Install it with:  softwareupdate --install-rosetta --agree-to-license"
        LAUNCH=(arch -x86_64); RUN_ARCH_STR="x86_64 (Rosetta 2)"
      fi
    else RUN_ARCH_STR=x86_64; fi ;;
  arm64)
    (( IS_APPLE_SILICON )) || die "--arch arm64 needs an Apple silicon Mac"
    (( HAS_ARM )) || die "This LTspice build has no arm64 code ($FILE_INFO). LTspice 17.2.4 is the native one."
    LAUNCH=(arch -arm64); RUN_ARCH_STR=arm64 ;;
  x86_64)
    (( HAS_X86 )) || die "This LTspice build has no x86_64 code"
    if (( IS_APPLE_SILICON )); then
      rosetta_ok || die "Rosetta 2 is not installed:  softwareupdate --install-rosetta --agree-to-license"
      LAUNCH=(arch -x86_64); RUN_ARCH_STR="x86_64 (Rosetta 2)"
    else RUN_ARCH_STR=x86_64; fi ;;
  *) die "--arch must be auto, arm64 or x86_64" ;;
esac
LAUNCH+=("$EXE")
print "LTspice: $APP  (version $LT_VERSION, binary $BIN_ARCH_STR, running as $RUN_ARCH_STR)"
(( SHELL_TRANSLATED )) && warn "Terminal itself is running under Rosetta; LTspice is still launched as $RUN_ARCH_STR."
pgrep -x LTspice >/dev/null 2>&1 && warn "LTspice is already open. Quit it for clean results."

# --- Library folder --------------------------------------------------------------
if [[ -z $LIB_DIR ]]; then
  for c in "$HOME/Library/Application Support/LTspice/lib" "$HOME/Documents/LTspice/lib" \
           "$HOME/Documents/LTspiceXVII/lib" "$APP/Contents/Resources/lib"; do
    [[ -d $c ]] && { LIB_DIR=$c; break }
  done
fi
if (( ! USE_ASC )); then
  [[ -n $LIB_DIR && -d $LIB_DIR ]] || die "LTspice library folder not found. Open LTspice once from Finder (it unpacks its library on first start), quit it, and run this again - or pass --lib-dir."
fi

# --- System information ------------------------------------------------------------
SP=$(system_profiler SPHardwareDataType 2>/dev/null)
sp_get() { print -r -- "$SP" | awk -F': ' -v k="$1" '{ key=$1; sub(/^[ \t]+/, "", key) } key == k { print $2; exit }' }
MODEL_NAME=$(sp_get "Model Name"); MODEL_ID=$(sysctl -n hw.model 2>/dev/null)
CHIP=$(sp_get "Chip"); [[ -z $CHIP ]] && CHIP=$(sp_get "Processor Name")
CPU_BRAND=$(sysctl -n machdep.cpu.brand_string 2>/dev/null)
CORES_TEXT=$(sp_get "Total Number of Cores")
NCPU=$(sysctl -n hw.ncpu 2>/dev/null); PHYS=$(sysctl -n hw.physicalcpu 2>/dev/null)
PCORES=$(sysctl -n hw.perflevel0.physicalcpu 2>/dev/null); ECORES=$(sysctl -n hw.perflevel1.physicalcpu 2>/dev/null)
CPU_MAX_MHZ=$(sysctl -n hw.cpufrequency_max 2>/dev/null); [[ -n $CPU_MAX_MHZ ]] && CPU_MAX_MHZ=$(( CPU_MAX_MHZ / 1000000 ))
MEM_BYTES=$(sysctl -n hw.memsize 2>/dev/null)
RAM_GB=$(printf '%.1f' $(( ${MEM_BYTES:-0} / 1073741824.0 )))
OS_STR="macOS $(sw_vers -productVersion 2>/dev/null) (build $(sw_vers -buildVersion 2>/dev/null))"
HOST=$(scutil --get ComputerName 2>/dev/null || hostname -s)
BATT_LINE=$(pmset -g batt 2>/dev/null)
POWER_SRC=$(print -r -- "$BATT_LINE" | sed -n "1s/.*'\(.*\)'.*/\1/p")
BATT_PCT=$(print -r -- "$BATT_LINE" | grep -Eo '[0-9]+%' | head -1)
case $POWER_SRC in
  "AC Power") POWER_SRC=AC ;;
  "Battery Power") POWER_SRC=BATTERY ;;
esac
[[ -n $BATT_PCT ]] && POWER_SRC="$POWER_SRC, battery $BATT_PCT" || POWER_SRC="${POWER_SRC:-AC} (no battery)"
PMSET=$(pmset -g 2>/dev/null)
LOWPOWER=$(print -r -- "$PMSET" | awk '$1=="lowpowermode"{print $2; exit}')
POWERMODE=$(print -r -- "$PMSET" | awk '$1=="powermode"{print $2; exit}')
case $LOWPOWER in 1) LOWPOWER_STR=on ;; 0) LOWPOWER_STR=off ;; *) LOWPOWER_STR=unknown ;; esac
case $POWERMODE in 0) POWERMODE_STR=automatic ;; 1) POWERMODE_STR=low ;; 2) POWERMODE_STR=high ;; *) POWERMODE_STR=${POWERMODE:-n/a} ;; esac

print
print "== System =="
print "${MODEL_NAME:-$MODEL_ID}  |  ${CHIP:-$CPU_BRAND}  |  ${CORES_TEXT:-$NCPU cores}  |  $RAM_GB GB"
print "$OS_STR  |  power: $POWER_SRC, low power mode $LOWPOWER_STR"
[[ $POWER_SRC == BATTERY* ]] && warn "Running on battery - plug in for comparable results."
[[ $LOWPOWER_STR == on ]] && warn "Low Power Mode is on - results will be slower."

# Keep the Mac awake while this script runs.
caffeinate -ims -w $$ >/dev/null 2>&1 &

# --- Inputs -------------------------------------------------------------------------
mkdir -p "$WORKDIR" || die "Cannot create $WORKDIR"
WORKDIR=${WORKDIR:A}
for n in $BENCH_FILES Baseline; do rm -f "$WORKDIR/$n".(net|asc|log|raw|op.raw|fft|meas)(N); done

MISSING_LIBS=""
if (( USE_ASC )); then
  INPUT_MODE=schematic; EXT=asc
  for n in $BENCH_FILES Baseline; do
    [[ -f $SCRIPT_DIR/$n.asc ]] || die "$n.asc is missing from $SCRIPT_DIR"
    cp "$SCRIPT_DIR/$n.asc" "$WORKDIR/" || die "copy failed"
  done
else
  INPUT_MODE=netlist; EXT=net
  for n in $BENCH_FILES; do
    [[ -f $NETLIST_DIR/$n.net ]] || die "netlists/$n.net is missing.
Run the Windows benchmark once (it writes ./netlists automatically, or use Export-Netlists.bat),
then copy the whole LTSpiceBenchmark folder, including ./netlists, to this Mac.
(Or run without --use-netlists to use the schematics directly.)"
  done
  [[ -f $SCRIPT_DIR/Baseline.net ]] || die "Baseline.net is missing from $SCRIPT_DIR"

  # Index the local LTspice library (cmp/ and sub/ win), then point every
  # .lib/.include line at an absolute path. Mac LTspice does not search its
  # library for bare file names in batch mode, nor add the standard.* model files.
  LIBLIST=$WORKDIR/.liblist.txt
  MISSFILE=$WORKDIR/.missing.txt
  AWKF=$WORKDIR/.fixnet.awk
  : > "$MISSFILE"
  { print '#liblist'
    for d in "$LIB_DIR/cmp" "$LIB_DIR/sub" "$LIB_DIR"; do [[ -d $d ]] && find "$d" -type f 2>/dev/null; done
  } > "$LIBLIST"
  cat > "$AWKF" <<'AWK'
function base_of(a,   q) {
  sub(/[ \t]+$/, "", a)
  if (substr(a, 1, 1) == "\"") { a = substr(a, 2); q = index(a, "\""); if (q > 0) a = substr(a, 1, q - 1) }
  gsub(/\\/, "/", a); sub(/.*\//, "", a)
  return a
}
FNR == 1 { pass++ }
pass == 1 { n = $0; sub(/.*\//, "", n); k = tolower(n); if (!(k in lib)) lib[k] = $0; next }
pass == 2 {
  line = $0; sub(/\r$/, "", line)
  if (FNR > 1) {
    c = toupper(substr(line, 1, 1))
    if (c == "Q") need["standard.bjt"] = 1
    else if (c == "J") need["standard.jft"] = 1
    else if (c == "M") need["standard.mos"] = 1
    else if (c == "D") need["standard.dio"] = 1
  }
  if (match(tolower(line), /^[ \t]*\.(lib|include|inc)[ \t]+/)) have[tolower(base_of(substr(line, RSTART + RLENGTH)))] = 1
  next
}
pass == 3 {
  line = $0; sub(/\r$/, "", line)
  if (match(tolower(line), /^[ \t]*\.(lib|include|inc)[ \t]+/)) {
    kw = substr(line, RSTART, RLENGTH); gsub(/[ \t]/, "", kw)
    b = base_of(substr(line, RSTART + RLENGTH)); k = tolower(b)
    if (k in lib) print kw " \"" lib[k] "\""
    else { print line; print b >> missfile }
  } else print line
  if (FNR == 1) for (s in need) if (!(s in have) && (s in lib)) print ".lib \"" lib[s] "\""
}
AWK
  for n in $BENCH_FILES Baseline; do
    if [[ $n == Baseline ]]; then src=$SCRIPT_DIR/Baseline.net; else src=$NETLIST_DIR/$n.net; fi
    LC_ALL=C awk -v missfile="$MISSFILE" -f "$AWKF" "$LIBLIST" "$src" "$src" > "$WORKDIR/$n.net" || die "Could not prepare $n.net"
  done
  MISSING_LIBS=$(sort -u "$MISSFILE" | tr '\n' ' ' | sed 's/ *$//')
  [[ -n $MISSING_LIBS ]] && warn "Library files not found under $LIB_DIR: $MISSING_LIBS"
  rm -f "$LIBLIST" "$AWKF" "$MISSFILE"
fi

# --- Running LTspice --------------------------------------------------------------------
log_text()    { [[ -f $1 ]] && LC_ALL=C tr -d '\000' < "$1" 2>/dev/null }
log_elapsed() { log_text "$1" | LC_ALL=C sed -n 's/.*Total elapsed time:[[:space:]]*\([0-9][0-9.eE+-]*\).*/\1/p' | tail -1 }
PROBLEM_RE='(error|fatal|unable to find|could not open|cannot find|singular matrix|time step too small)'

# run_sim FILE -> sets S_WALL S_ELAPSED S_SOLVER S_STATUS S_NOTE
run_sim() {
  local f=$1 base=${1:r} t0 t1 pid wd tflag el txt grace
  rm -f "$base".(log|raw|op.raw|fft|meas)(N)
  tflag=$WORKDIR/.timeout.$$
  rm -f "$tflag"
  t0=$EPOCHREALTIME
  "${LAUNCH[@]}" -b "$f" </dev/null >/dev/null 2>&1 &
  pid=$!
  # Watchdog: only acts if its sleep runs to the end (cancelling kills the sleep).
  ( sleep $TIMEOUT_S && { : > "$tflag"; kill -TERM $pid 2>/dev/null; sleep 5; kill -KILL $pid 2>/dev/null } ) >/dev/null 2>&1 &
  wd=$!
  wait $pid 2>/dev/null
  t1=$EPOCHREALTIME
  el=$(log_elapsed "$base.log")
  # Some LTspice builds hand the run to another process and return early:
  # keep waiting while any process still has this file on its command line.
  if [[ -z $el && ! -e $tflag ]]; then
    grace=$(( EPOCHREALTIME + 3 ))
    while (( EPOCHREALTIME < t0 + TIMEOUT_S )); do
      el=$(log_elapsed "$base.log")
      if [[ -n $el ]]; then t1=$EPOCHREALTIME; break; fi
      if ! pgrep -f -- "$f" >/dev/null 2>&1 && (( EPOCHREALTIME > grace )); then break; fi
      sleep 0.1
    done
  fi
  pkill -P $wd 2>/dev/null; kill $wd 2>/dev/null; wait $wd 2>/dev/null

  txt=$(log_text "$base.log")
  S_WALL=$(( t1 - t0 ))
  S_ELAPSED=$el
  S_SOLVER=$(print -r -- "$txt" | LC_ALL=C sed -n 's/^[[:space:]]*solver[[:space:]]*=[[:space:]]*\([^[:space:]]*\).*/\1/p' | head -1)
  local problem
  problem=$(print -r -- "$txt" | LC_ALL=C grep -a -i -E "$PROBLEM_RE" | head -1 | cut -c1-160)
  problem=$(clean "$problem")
  if [[ -e $tflag ]]; then S_STATUS=TIMEOUT; S_NOTE="killed after $TIMEOUT_MIN min"
  elif [[ -z $el ]]; then
    S_STATUS=FAIL
    if [[ -n $problem ]]; then S_NOTE=$problem
    elif [[ ! -f $base.log ]]; then S_NOTE="no .log written"
    else S_NOTE="log has no elapsed time"; fi
  elif [[ -n $problem ]]; then S_STATUS=WARN; S_NOTE=$problem
  else S_STATUS=OK; S_NOTE=""; fi
  rm -f "$tflag"
  (( KEEP )) || rm -f "$base".(raw|op.raw)(N)
}

median() {
  local -a v; v=(${@:#})
  (( ${#v} )) || return 0
  printf '%s\n' $v | LC_ALL=C sort -n | awk '{ a[NR] = $1 } END { if (NR % 2) printf "%.6f", a[(NR + 1) / 2]; else printf "%.6f", (a[NR / 2] + a[NR / 2 + 1]) / 2 }'
}

# --- Baseline -----------------------------------------------------------------------------
print
print "== Baseline (LTspice start-up) =="
BASE_FILE=$WORKDIR/Baseline.$EXT
run_sim "$BASE_FILE"
WARM=$S_WALL
if [[ $S_STATUS == FAIL || $S_STATUS == TIMEOUT ]]; then
  if (( USE_ASC )); then
    die "LTspice did not run Baseline.asc in batch mode ($S_STATUS: $S_NOTE). This LTspice version may not run schematics from the command line: export netlists on a Windows machine (Export-Netlists.bat), copy ./netlists here, and run with --use-netlists."
  fi
  die "LTspice did not finish the baseline netlist in batch mode ($S_STATUS: $S_NOTE). Open LTspice once from Finder, quit it, and try again."
fi
BASE_TIMES=()
for (( b = 1; b <= BASELINE_RUNS; b++ )); do run_sim "$BASE_FILE"; BASE_TIMES+=$S_WALL; sleep 0.5; done
BASELINE=$(median $BASE_TIMES)
BASE_MIN=$(printf '%s\n' $BASE_TIMES | sort -n | head -1)
BASE_MAX=$(printf '%s\n' $BASE_TIMES | sort -n | tail -1)
print "median start-up time: $(fmt3 $BASELINE) s  (min $(fmt3 $BASE_MIN), max $(fmt3 $BASE_MAX), warm-up $(fmt3 $WARM))"

# --- Benchmark ------------------------------------------------------------------------------
typeset -A R_WALL R_NET R_EL R_SOLV R_STAT R_NOTE
RUN_LINES=()
T_START=$EPOCHREALTIME
for (( it = 1; it <= ITERATIONS; it++ )); do
  print
  print "== Iteration $it of $ITERATIONS =="
  k=0
  for n in $BENCH_FILES; do
    (( k++ ))
    printf '[%d/%d] %-14s ' $k ${#BENCH_FILES} $n
    run_sim "$WORKDIR/$n.$EXT"
    net=$(( S_WALL - BASELINE ))
    key="$it:$n"
    R_WALL[$key]=$S_WALL; R_NET[$key]=$net; R_EL[$key]=$S_ELAPSED
    R_SOLV[$key]=$S_SOLVER; R_STAT[$key]=$S_STATUS; R_NOTE[$key]=$S_NOTE
    printf '%9.3f s net   (LTspice %s s)  %s\n' $net "${S_ELAPSED:-n/a}" $S_STATUS
    [[ -n $S_NOTE ]] && print "      $S_NOTE"
    RUN_LINES+="$it,$n,$(fmt3 $S_WALL),$(fmt3 $net),$( [[ -n $S_ELAPSED ]] && fmt3 $S_ELAPSED ),$(clean "$S_SOLVER"),$S_STATUS,$S_NOTE"
    sleep 1
  done
done
DURATION=$(( EPOCHREALTIME - T_START ))

# --- Summary --------------------------------------------------------------------------------
rank() { case $1 in OK) print 0 ;; WARN) print 1 ;; FAIL) print 2 ;; *) print 3 ;; esac }
SUM_LINES=()
TOT_NET=0; TOT_WALL=0; TOT_EL=0; EL_COUNT=0; ALL_OK=True
print
print "== Summary =="
printf '%-14s %10s %10s %10s  %s\n' File "Net s" "LTspice s" "Wall s" Status
for n in $BENCH_FILES; do
  walls=(); nets=(); els=(); worst=OK
  for (( it = 1; it <= ITERATIONS; it++ )); do
    key="$it:$n"
    walls+=$R_WALL[$key]; nets+=$R_NET[$key]
    [[ -n $R_EL[$key] ]] && els+=$R_EL[$key]
    (( $(rank $R_STAT[$key]) > $(rank $worst) )) && worst=$R_STAT[$key]
  done
  mw=$(median $walls); mn=$(median $nets); me=$(median $els)
  TOT_NET=$(( TOT_NET + mn )); TOT_WALL=$(( TOT_WALL + mw ))
  if [[ -n $me ]]; then TOT_EL=$(( TOT_EL + me )); (( EL_COUNT++ )); fi
  [[ $worst == OK || $worst == WARN ]] || ALL_OK=False
  printf '%-14s %10.3f %10s %10.3f  %s\n' $n $mn "$( [[ -n $me ]] && fmt3 $me || print n/a )" $mw $worst
  SUM_LINES+="$n,$(fmt3 $mw),$(fmt3 $mn),$( [[ -n $me ]] && fmt3 $me ),$worst"
done
TOT_EL_STR=""; (( EL_COUNT == ${#BENCH_FILES} )) && TOT_EL_STR=$(fmt3 $TOT_EL)
print
print "Total time: $(fmt3 $TOT_NET) seconds (sum of net times, comparable with the Windows \"Total time\")"
[[ -n $TOT_EL_STR ]] && print "LTspice solver total: $TOT_EL_STR seconds"

# --- Result block ---------------------------------------------------------------------------
TS=$(date '+%Y-%m-%dT%H:%M:%S%z'); TS="${TS[1,-3]}:${TS[-2,-1]}"
CORES_DETAIL=$PHYS; [[ -n $PCORES ]] && CORES_DETAIL="$PHYS (${PCORES}P+${ECORES:-0}E)"
REPORT=(
  "===== BEGIN LTSPICE BENCHMARK RESULT ====="
  "format: ltspice-bench/2"
  "script_version: $SCRIPT_VERSION"
  "tag: $(clean "$TAG")"
  "timestamp: $TS"
  "host: $(clean "$HOST")"
  "platform: macos"
  "os: $OS_STR"
  "system: $(clean "${MODEL_NAME:-Mac}") ($MODEL_ID)"
  "cpu: $(clean "${CHIP:-$CPU_BRAND}")"
  "cpu_arch: $( (( IS_APPLE_SILICON )) && print arm64 || print x86_64 )"
  "cpu_sockets: 1"
  "cpu_cores: $CORES_DETAIL"
  "cpu_threads: $NCPU"
  "cpu_max_mhz: ${CPU_MAX_MHZ:-}"
  "ram_gb: $RAM_GB"
  "ram_modules: "
  "ram_speed_mts: "
  "power_source: $(clean "$POWER_SRC")"
  "low_power_mode: $LOWPOWER_STR"
  "power_mode: $POWERMODE_STR"
  "ltspice_path: $APP"
  "ltspice_version: $(clean "$LT_VERSION")"
  "ltspice_binary_arch: $BIN_ARCH_STR"
  "ltspice_run_arch: $RUN_ARCH_STR"
  "shell_translated: $SHELL_TRANSLATED"
  "input_mode: $INPUT_MODE"
  "missing_libs: $MISSING_LIBS"
  "lib_dir: $LIB_DIR"
  "workdir: $WORKDIR"
  "iterations: $ITERATIONS"
  "baseline_runs: $BASELINE_RUNS"
  "baseline_median_s: $(fmt3 $BASELINE)"
  "baseline_min_s: $(fmt3 $BASE_MIN)"
  "baseline_max_s: $(fmt3 $BASE_MAX)"
  "benchmark_duration_s: $(printf '%.1f' $DURATION)"
  "-- runs --"
  "iter,file,wall_s,net_s,ltspice_elapsed_s,solver,status,note"
  $RUN_LINES
  "-- summary (median per file) --"
  "file,wall_s,net_s,ltspice_elapsed_s,status"
  $SUM_LINES
  "total_net_s: $(fmt3 $TOT_NET)"
  "total_wall_s: $(fmt3 $TOT_WALL)"
  "total_ltspice_elapsed_s: $TOT_EL_STR"
  "all_ok: $ALL_OK"
  "===== END LTSPICE BENCHMARK RESULT ====="
)
{ print -rl -- $REPORT; print } >> "$REPORT_FILE"
print
print "Result appended to $REPORT_FILE"
if print -rl -- $REPORT | pbcopy 2>/dev/null; then
  print "The result block is also on the clipboard - paste it into the chat."
fi
[[ $ALL_OK == True ]] && finish 0 || finish 1
