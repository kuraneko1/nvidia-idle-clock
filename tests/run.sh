#!/usr/bin/env bash
# Tests for nvidia-idle-clock. No GPU, no root, no systemd.
#
#   bash tests/run.sh        # exit 0 = pass, 1 = at least one failure
#
# Every case gets its own directory holding the fake nvidia-smi state, the
# daemon's stdout and its stderr. The fake is described in tests/fake-nvidia-smi.
set -uo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd -- "$HERE/.." && pwd)
SCRIPT="$REPO/nvidia-idle-clock"
FAKE="$HERE/fake-nvidia-smi"
BASH_BIN="${BASH:-/bin/bash}"
TIMEOUT_BIN=$(command -v timeout || true)
TIMEOUT_BIN="${TIMEOUT_BIN:-timeout}"

# Guard: this suite must never reach a real GPU. Every case either passes
# NVSMI=$FAKE or runs with a PATH that contains no nvidia-smi at all.
if [ ! -x "$FAKE" ]; then
  printf 'tests: %s is missing or not executable\n' "$FAKE" >&2
  exit 1
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/nidc-test.XXXXXX")
CASE_DIR="$WORK"
OUT="$WORK/out.log"
ERR="$WORK/err.log"
ARGV="$WORK/state/argv.log"
RUN_PID=""
RUN_PGID=""
RUN_RC=0
PASS=0
FAIL=0
FAILED=()
SETSID_BIN=$(command -v setsid || true)

# True when PID is one of this suite's fake nvidia-smi processes: checked on
# argv[1], so a shell whose *command line* merely mentions the path never
# matches. Killing is limited to those, never to another worktree's processes.
is_our_fake_pid() { # pid
  local pid="$1" script=""
  [ -r "/proc/$pid/cmdline" ] || return 1
  script=$(tr '\0' '\n' < "/proc/$pid/cmdline" 2>/dev/null | sed -n '2p')
  [ "$script" = "$FAKE" ]
}

# Tear down whatever the previous case left behind: the daemon's process group
# (it runs under setsid) and, as a fallback, the stream child recorded by the
# fake. Called after the case's assertions, so a test can still prove that the
# daemon itself killed its child.
reap_case_processes() {
  local pid="" members=""
  if [ -n "${RUN_PGID:-}" ]; then
    # Only a group that still holds one of *our* processes is killed: a recycled
    # process group id must never hit another worktree's daemon.
    if command -v pgrep >/dev/null 2>&1; then
      members=$(pgrep -g "$RUN_PGID" -f -- "$FAKE" 2>/dev/null || true)
      if [ -z "$members" ]; then
        members=$(pgrep -g "$RUN_PGID" -f -- "${SCRIPT_UNDER_TEST:-$SCRIPT}" 2>/dev/null || true)
      fi
      if [ -n "$members" ]; then
        kill -KILL -- "-$RUN_PGID" 2>/dev/null || true
      fi
    else
      kill -KILL -- "-$RUN_PGID" 2>/dev/null || true
    fi
    RUN_PGID=""
  fi
  if [ -n "${RUN_PID:-}" ]; then
    if [ -r "/proc/$RUN_PID/cmdline" ] \
       && tr '\0' ' ' < "/proc/$RUN_PID/cmdline" 2>/dev/null \
          | grep -qF -- "${SCRIPT_UNDER_TEST:-$SCRIPT}"; then
      kill -KILL "$RUN_PID" 2>/dev/null || true
    fi
    RUN_PID=""
  fi
  if [ -n "${STATE:-}" ] && [ -f "$STATE/stream.pid" ]; then
    read -r pid < "$STATE/stream.pid" || pid=""
    if [ -n "$pid" ] && is_our_fake_pid "$pid"; then
      kill -KILL "$pid" 2>/dev/null || true
    fi
  fi
}

suite_cleanup() {
  reap_case_processes
  # NIDC_KEEP=1 keeps the case directories for debugging a failure.
  if [ "${NIDC_KEEP:-0}" = "1" ]; then
    printf 'kept: %s\n' "$WORK"
    return
  fi
  rm -rf "$WORK"
}
trap suite_cleanup EXIT

pass() { PASS=$(( PASS + 1 )); printf 'ok   %s\n' "$1"; }
fail() { FAIL=$(( FAIL + 1 )); FAILED+=("$1"); printf 'FAIL %s: %s\n' "$1" "$2"; }

assert_eq() { # name expected actual
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected [$2], got [$3]"; fi
}
assert_rc() { # name expected actual
  if [ "$2" -eq "$3" ]; then pass "$1"; else fail "$1" "expected rc $2, got rc $3"; fi
}
assert_ge() { # name minimum actual
  if [ "$3" -ge "$2" ]; then pass "$1"; else fail "$1" "expected >= $2, got $3"; fi
}
grep_count() { # file fixed-string -> count on stdout
  local n
  n=$(grep -cF -- "$2" "$1" 2>/dev/null)
  printf '%s' "${n:-0}"
}
assert_has() { # name file fixed-string
  if grep -qF -- "$3" "$2" 2>/dev/null; then pass "$1"; else fail "$1" "no line matching [$3]"; fi
}
assert_lacks() { # name file fixed-string
  if grep -qF -- "$3" "$2" 2>/dev/null; then fail "$1" "unexpected line matching [$3]"; else pass "$1"; fi
}
assert_count() { # name file fixed-string expected
  local n
  n=$(grep_count "$2" "$3")
  if [ "$n" -eq "$4" ]; then pass "$1"; else fail "$1" "expected $4 line(s) matching [$3], got $n"; fi
}
assert_file_exists() { # name path
  if [ -e "$2" ]; then pass "$1"; else fail "$1" "$2 does not exist"; fi
}
assert_file_gone() { # name path
  if [ -e "$2" ]; then fail "$1" "$2 still exists"; else pass "$1"; fi
}
assert_no_gpu_calls() { # name
  local n=0
  if [ -f "$ARGV" ]; then n=$(wc -l < "$ARGV"); fi
  if [ "$n" -eq 0 ]; then pass "$1"; else fail "$1" "nvidia-smi was called $n time(s)"; fi
}

# The utilization stream's stderr goes to a mktemp(1) file named
# nvidia-idle-clock.XXXXXX. Counted with a glob rather than find(1) so the
# suite keeps its dependencies, and with an -e guard because nullglob is not set.
count_daemon_tempfiles() { # dir -> count on stdout
  local dir="$1" f n=0
  for f in "$dir"/nvidia-idle-clock.*; do
    if [ -e "$f" ]; then n=$(( n + 1 )); fi
  done
  printf '%s' "$n"
}
assert_no_tempfiles() { # name dir
  local n
  n=$(count_daemon_tempfiles "$2")
  if [ "$n" -eq 0 ]; then
    pass "$1"
  else
    fail "$1" "$n file(s) matching nvidia-idle-clock.* left in $2"
  fi
}

new_case() { # name
  reap_case_processes
  CASE_DIR="$WORK/$1"
  STATE="$CASE_DIR/state"
  # The daemon's own state directory (markers and lock files). It is per case on
  # purpose: the default is /run/nvidia-idle-clock, which this suite must never
  # touch.
  DSTATE="$CASE_DIR/daemon-state"
  OUT="$CASE_DIR/out.log"
  ERR="$CASE_DIR/err.log"
  ARGV="$STATE/argv.log"
  mkdir -p "$STATE" "$DSTATE"
  : > "$OUT"
  : > "$ERR"
}

# Foreground run: always points NVSMI at the fake unless the case overrides it.
run_daemon() { # [NAME=VALUE ...]
  local rc=0 under_test="${SCRIPT_UNDER_TEST:-$SCRIPT}"
  env NVSMI="$FAKE" FAKE_STATE="$STATE" STATE_DIR="$DSTATE" "$@" \
    "$TIMEOUT_BIN" 10 "$BASH_BIN" "$under_test" >>"$OUT" 2>>"$ERR" || rc=$?
  RUN_RC=$rc
}

# Background run, used when the case has to send SIGTERM. The daemon gets its
# own process group (setsid) so the suite can reap it together with its
# utilization-stream child instead of leaking that child into the user session.
start_daemon() { # [NAME=VALUE ...]
  local under_test="${SCRIPT_UNDER_TEST:-$SCRIPT}"
  RUN_PID=""
  RUN_PGID=""
  if [ -n "$SETSID_BIN" ]; then
    env NVSMI="$FAKE" FAKE_STATE="$STATE" STATE_DIR="$DSTATE" "$@" \
      "$SETSID_BIN" "$BASH_BIN" "$under_test" >>"$OUT" 2>>"$ERR" &
    RUN_PID=$!
    # setsid() and exec in one step: the daemon is a session leader, so its PID
    # is also the process group to reap.
    RUN_PGID=$RUN_PID
  else
    env NVSMI="$FAKE" FAKE_STATE="$STATE" STATE_DIR="$DSTATE" "$@" \
      "$BASH_BIN" "$under_test" >>"$OUT" 2>>"$ERR" &
    RUN_PID=$!
  fi
}

# Signal state of one process from /proc/<pid>/status, decoded for SIGTERM
# (signal 15, bit 14 of each mask): whether it is pending, blocked, ignored or
# caught (a trap is installed).
watchdog_sigterm_state() { # pid -> "pending=0 blocked=0 ignored=0 caught=1"
  local line key mask out=""
  while IFS= read -r line; do
    key="${line%%:*}"
    case "$key" in
      SigPnd | ShdPnd | SigBlk | SigIgn | SigCgt) ;;
      *) continue ;;
    esac
    mask="${line##*[[:space:]]}"
    case "$mask" in '' | *[!0-9a-fA-F]*) continue ;; esac
    out+=" $key=$(( (16#$mask >> 14) & 1 ))"
  done < "/proc/$1/status" 2>/dev/null
  printf '%s' "${out# }"
}

# Evidence for a daemon that did not exit after SIGTERM: this has only been seen
# on a CI runner (rc 137 in "a start with a stale marker exits 0", never
# reproduced locally), and a bare rc 137 says nothing about where it was stuck.
# Everything goes to stderr, so it lands in the CI log next to the failure.
watchdog_report() { # daemon-pid pgid
  local pid="$1" pgid="${2:-$1}" p stat wchan
  local -a f=()
  {
    printf 'watchdog: pid %s still running 10 s after SIGTERM, killing group %s\n' "$pid" "$pgid"
    for p in /proc/[0-9]*; do
      p="${p#/proc/}"
      stat=""
      { IFS= read -r stat < "/proc/$p/stat"; } 2>/dev/null || continue
      # Fields after the command name, which is in parentheses and may contain
      # blanks: state, ppid, pgrp, ...
      read -r -a f <<< "${stat##*) }"
      [ "${f[2]:-}" = "$pgid" ] || continue
      wchan=""
      { IFS= read -r wchan < "/proc/$p/wchan"; } 2>/dev/null || true
      printf 'watchdog:   pid=%s ppid=%s state=%s wchan=%s sigterm[%s] cmd=%s\n' "$p" \
        "${f[1]:-?}" "${f[0]:-?}" "${wchan:-?}" "$(watchdog_sigterm_state "$p")" \
        "$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | cut -c1-160)"
    done
    printf 'watchdog: last daemon output (%s):\n' "$OUT"
    tail -n 8 "$OUT" 2>/dev/null | sed 's/^/watchdog:   /'
    printf 'watchdog: last daemon stderr:\n'
    tail -n 4 "$ERR" 2>/dev/null | sed 's/^/watchdog:   /'
    printf 'watchdog: last nvidia-smi calls:\n'
    tail -n 6 "$ARGV" 2>/dev/null | sed 's/^/watchdog:   /'
  } >&2
}

# Background watchdog for one daemon: if the daemon has not exited after 10 s,
# kill its whole process group. It only ever touches the PID/PGID it was started
# with, it re-checks the command line (so a recycled PID is never killed), and
# the flag file disarms it when the daemon exited on its own.
watchdog_kill() { # daemon-pid pgid flag script
  local i=0
  while [ ! -e "$3" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$(( i + 1 ))
  done
  if [ -e "$3" ] || [ ! -r "/proc/$1/cmdline" ]; then return 0; fi
  if ! tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null | grep -qF -- "$4"; then
    return 0
  fi
  watchdog_report "$1" "$2"
  if [ -n "$2" ]; then
    kill -KILL -- "-$2" 2>/dev/null || true
  else
    kill -KILL "$1" 2>/dev/null || true
  fi
}

stop_daemon() { # seconds to run before SIGTERM
  local watchdog rc=0 flag="$CASE_DIR/watchdog.disarm"
  local target="${SCRIPT_UNDER_TEST:-$SCRIPT}"
  sleep "$1"
  rm -f "$flag"
  watchdog_kill "$RUN_PID" "$RUN_PGID" "$flag" "$target" &
  watchdog=$!
  kill -TERM "$RUN_PID" 2>/dev/null
  wait "$RUN_PID" || rc=$?
  # Disarm before killing the watchdog: whether the TERM is delivered promptly
  # or late, a surviving watchdog can no longer touch anything.
  : > "$flag"
  kill -TERM "$watchdog" 2>/dev/null
  wait "$watchdog" 2>/dev/null
  RUN_RC=$rc
  RUN_PID=""
  # RUN_PGID is kept: the next new_case reaps a stream child that the daemon
  # failed to kill, after this case has had the chance to assert on it.
}

# PATH containing everything the daemon and the fake need, and nothing else. Used
# to prove that stdbuf is optional (issue #24), that nvidia-smi is resolved from
# PATH (issue #15) and that a missing flock(1) does not stop the daemon (#21).
make_shim() { # dir [extra symlink name:target ...]
  local dir="$1" t pair
  shift
  mkdir -p "$dir"
  for t in bash env sleep date mktemp rm mkdir chmod; do
    if ln -sf "$(command -v "$t")" "$dir/$t" 2>/dev/null; then :; fi
  done
  for pair in "$@"; do
    ln -sf "${pair#*:}" "$dir/${pair%%:*}"
  done
}

# Poll until $1 holds at least $3 lines matching $2, for at most $4 tenths of a
# second. Used where a fixed sleep would have to guess how long a reconnect
# takes (#19, #5).
wait_for_count() { # file fixed-string expected tenths
  local i=0
  while [ "$i" -lt "$4" ]; do
    if [ "$(grep_count "$1" "$2")" -ge "$3" ]; then return 0; fi
    sleep 0.1
    i=$(( i + 1 ))
  done
  return 1
}

# Wall-clock milliseconds, for cases that time the daemon. GNU date is part of
# the coreutils requirement in CONTRIBUTING.md.
# Milliseconds on a monotonic clock (/proc/uptime, 10 ms resolution). A wall
# clock can be stepped while a case waits: on a CI runner, date(1) once measured
# 9579 ms for a wait that the job log timed at about 10.4 s.
mono_ms() {
  local up=""
  read -r up _ < /proc/uptime
  up="${up/./}"
  printf '%s' "$(( 10#$up * 10 ))"
}

# The utilization stream child must not outlive the daemon (issue #7). The fake
# records its own PID on every stream start. Polled, because after a SIGKILL the
# child can only notice that its reader vanished on the next write.
assert_stream_child_gone() { # name pidfile
  local pid="" i=0
  if [ -f "$2" ]; then read -r pid < "$2" || pid=""; fi
  if [ -z "$pid" ]; then
    fail "$1" "no stream pid was recorded in $2"
    return
  fi
  while [ "$i" -lt 20 ]; do
    if ! kill -0 "$pid" 2>/dev/null; then pass "$1"; return; fi
    sleep 0.1
    i=$(( i + 1 ))
  done
  fail "$1" "the utilization stream child (pid $pid) is still alive"
}

# nvidia-smi stand-in that records every argument quoted, so one call with a
# space-joined GPU list ([0 1]) can be told apart from two per-GPU calls
# (issue #5). The real fake is exec'd afterwards, so behaviour is unchanged.
make_argv_wrapper() { # directory -> path on stdout
  local dir="$1" wrapper="$1/nvidia-smi-argv"
  mkdir -p "$dir"
  cat > "$wrapper" <<'WRAPPER'
#!/usr/bin/env bash
printf 'call' >> "$FAKE_ARGV_QUOTED"
for a in "$@"; do printf ' [%s]' "$a" >> "$FAKE_ARGV_QUOTED"; done
printf '\n' >> "$FAKE_ARGV_QUOTED"
exec "$FAKE_REAL" "$@"
WRAPPER
  chmod +x "$wrapper"
  printf '%s' "$wrapper"
}

# nvidia-smi wrapper for failures the fake cannot express. Everything it does
# not intercept is delegated to the fake through FAKE_REAL. It records every
# call it receives in $FAKE_STATE/fault-argv.log (the fake only sees the calls
# that reach it, i.e. not the intercepted failures).
#   FAKE_CLOCK_UNREADABLE=1  clocks.gr answers [N/A] instead of a number
#   FAKE_RGC_FAIL_ONCE=1     the first -rgc fails, later ones reach the fake
# Used by #44 (a clamp whose read-back is inconclusive) and #45 (a startup
# release that fails exactly once).
make_fault_wrapper() { # directory -> path on stdout
  local dir="$1" wrapper="$1/nvidia-smi-fault"
  mkdir -p "$dir"
  cat > "$wrapper" <<'WRAPPER'
#!/usr/bin/env bash
printf '%s %s\n' "$(date +%s)" "$*" >> "$FAKE_STATE/fault-argv.log" 2>/dev/null || true
for a in "$@"; do
  case "$a" in
    --query-gpu=clocks.gr)
      if [ "${FAKE_CLOCK_UNREADABLE:-0}" = "1" ]; then
        printf '[N/A]\n'
        exit 0
      fi
      ;;
    -rgc)
      if [ "${FAKE_RGC_FAIL_ONCE:-0}" = "1" ] \
         && [ ! -e "$FAKE_STATE/rgc-failed-once" ]; then
        : > "$FAKE_STATE/rgc-failed-once"
        printf 'temporary reset failure\n' >&2
        exit 1
      fi
      ;;
  esac
done
exec "$FAKE_REAL" "$@"
WRAPPER
  chmod +x "$wrapper"
  printf '%s' "$wrapper"
}

# Copy of the daemon with a fast reconnect backoff, so the bounded-attempt path
# of issue #7 can be reached inside the test budget.
make_retry_copy() { # destination
  sed -e 's/^RETRY_MIN_S=2$/RETRY_MIN_S=1/' -e 's/^RETRY_MAX_S=30$/RETRY_MAX_S=1/' \
    "$SCRIPT" > "$1"
  chmod +x "$1"
  if ! grep -q '^RETRY_MIN_S=1$' "$1"; then
    printf 'tests: could not build the fast-retry copy\n' >&2
  fi
}

# Copy of the daemon with one line injected into the main loop, so the "a fatal
# error must not be reported as success" path can be exercised (#4).
make_fatal_copy() { # destination
  local dest="$1" line
  : > "$dest"
  while IFS= read -r line; do
    printf '%s\n' "$line" >> "$dest"
    if [ "$line" = "while :; do" ]; then
      printf '  : "$(( 0 + ${FAKE_FATAL_SENTINEL} ))"\n' >> "$dest"
    fi
  done < "$SCRIPT"
  chmod +x "$dest"
}

# --- #3: numeric / boolean environment values are validated -----------------
case_config_util_threshold() {
  new_case cfg-util-threshold
  run_daemon UTIL_THRESHOLD=10%
  assert_rc "invalid UTIL_THRESHOLD exits 2" 2 "$RUN_RC"
  assert_has "invalid UTIL_THRESHOLD is logged" "$OUT" 'msg="invalid config" var=UTIL_THRESHOLD'
  assert_no_gpu_calls "invalid config never runs nvidia-smi"
}

case_config_gpu_glob() {
  local here
  new_case cfg-gpu-glob
  here=$(pwd)
  cd "$REPO" || return
  run_daemon GPU='*'                       # would glob to the repo files before #3
  cd "$here" || return
  assert_rc "GPU='*' exits 2" 2 "$RUN_RC"
  assert_has "GPU='*' is rejected as a config error" "$OUT" 'msg="invalid config" var=GPU'
  assert_lacks "GPU='*' is not expanded to file names" "$OUT" 'README'
  assert_no_gpu_calls "GPU='*' never runs nvidia-smi"
}

case_config_gpu_mixed() {
  new_case cfg-gpu-mixed
  run_daemon GPU=0,abc
  assert_rc "GPU=0,abc exits 2" 2 "$RUN_RC"
  assert_has "the bad GPU element is named" "$OUT" "element 'abc'"
  assert_no_gpu_calls "a bad GPU element never runs nvidia-smi"
}

case_config_seconds_suffix() {
  new_case cfg-seconds
  run_daemon IDLE_SECONDS=30s
  assert_rc "IDLE_SECONDS=30s exits 2" 2 "$RUN_RC"
  assert_has "IDLE_SECONDS=30s is rejected" "$OUT" 'msg="invalid config" var=IDLE_SECONDS'
  assert_no_gpu_calls "IDLE_SECONDS=30s never runs nvidia-smi"
}

case_config_sample_ms() {
  new_case cfg-sample
  run_daemon SAMPLE_MS=10
  assert_rc "SAMPLE_MS=10 exits 2" 2 "$RUN_RC"
  assert_has "SAMPLE_MS=10 is out of range" "$OUT" "out of range 50..60000"
  assert_no_gpu_calls "SAMPLE_MS=10 never runs nvidia-smi"
}

case_config_skip_if_low() {
  new_case cfg-skip
  run_daemon SKIP_IF_LOW=yes
  assert_rc "SKIP_IF_LOW=yes exits 2" 2 "$RUN_RC"
  assert_has "SKIP_IF_LOW=yes is rejected" "$OUT" 'msg="invalid config" var=SKIP_IF_LOW'
}

case_config_range_order() {
  new_case cfg-range
  run_daemon MIN_CLK=200 IDLE_CAP=135
  assert_rc "MIN_CLK > IDLE_CAP exits 2" 2 "$RUN_RC"
  assert_has "MIN_CLK > IDLE_CAP explains itself" "$OUT" 'var=MIN_CLK'
  assert_has "MIN_CLK > IDLE_CAP names IDLE_CAP" "$OUT" "must not be greater than IDLE_CAP (135)"
  assert_no_gpu_calls "MIN_CLK > IDLE_CAP never runs nvidia-smi"
}

case_config_cap_above_max() {
  new_case cfg-cap-max
  run_daemon IDLE_CAP=2000
  assert_rc "IDLE_CAP above clocks.max.gr exits 2" 2 "$RUN_RC"
  assert_has "the clock cap is checked against clocks.max.gr" "$OUT" \
    "exceeds clocks.max.gr (1380) of gpu 0"
  assert_count "clocks.max.gr is queried once" "$ARGV" '--query-gpu=clocks.max.gr' 1
  assert_lacks "a rejected configuration never clamps" "$ARGV" ' -lgc '
}

case_config_cap_nonnumeric() {
  new_case cfg-cap-numeric
  run_daemon IDLE_CAP=abc
  assert_rc "IDLE_CAP=abc exits 2" 2 "$RUN_RC"
  assert_has "IDLE_CAP=abc is rejected as non-numeric" "$OUT" "not a non-negative integer"
  assert_no_gpu_calls "IDLE_CAP=abc never runs nvidia-smi"
}

# --- leading zeros are decimal, not octal -----------------------------------
# Validation compares with `[ -lt ]`, which is decimal, but $(( )) reads a
# leading zero as octal: 010 meant 8 and 09 killed the daemon on its first
# sample, right after "started" and without a diagnostic. need_uint now stores
# the decimal value back, so every later use sees the number that was written.
case_config_leading_zeros_dry_run() {
  new_case cfg-leading-zeros
  run_cli IDLE_SECONDS=030 SAMPLE_MS=0200 MIN_CLK=0135 IDLE_CAP=0135 \
    UTIL_THRESHOLD=010 REASSERT_SECONDS=030 COOLDOWN_SECONDS=060 SKIP_IF_LOW=01 \
    -- --dry-run
  assert_rc "zero-padded knobs pass validation" 0 "$RUN_RC"
  assert_has "--dry-run shows zero-padded knobs as decimal" "$OUT" \
    'msg="dry run" gpu=0 min_mhz=135 cap_mhz=135 idle_s=30 sample_ms=200'
  assert_has "--dry-run plans with the decimal values" "$OUT" \
    'after_idle_s=30 util_threshold_pct=10 min_mhz=135 cap_mhz=135 skip_if_low=1 cooldown_s=60'
  assert_count "--dry-run with zero-padded knobs never locks clocks" "$ARGV" ' -lgc ' 0
}

# SKIP_IF_LOW is compared as a string in the loop, so "01" used to turn the
# skip off silently and clamp a GPU that already idles low.
case_skip_if_low_leading_zero() {
  new_case skip-if-low-padded
  start_daemon IDLE_SECONDS=0 SAMPLE_MS=50 SKIP_IF_LOW=01 FAKE_CLOCK_IDLE=135
  stop_daemon 1.0
  assert_rc "SKIP_IF_LOW=01 starts and stops cleanly" 0 "$RUN_RC"
  assert_has "SKIP_IF_LOW=01 is reported as 1" "$OUT" 'skip_if_low=1 '
  assert_count "SKIP_IF_LOW=01 skips a GPU that already idles low" "$ARGV" ' -lgc ' 0
}

# The idle timer starts after the daemon does, so the clamp can only be logged
# IDLE_SECONDS or more after start_daemon, however slow the host: that lower
# bound is the assertion. Read as octal, 010 clamped after ~8.3 s. The bound
# allows 0.5 s for the 10 ms clock resolution and the daemon's own wall clock
# (EPOCHREALTIME), and still tells 10 s from 8.3 s.
check_idle_clamp_after() { # IDLE_SECONDS-as-written expected-decimal-seconds
  local raw="$1" secs="$2" t0 elapsed
  t0=$(mono_ms)
  start_daemon IDLE_SECONDS="$raw" SAMPLE_MS=50 SKIP_IF_LOW=1
  if ! wait_for_count "$OUT" 'msg="started"' 1 50; then
    fail "IDLE_SECONDS=$raw starts" "no start line within 5 s"
    stop_daemon 0.1
    return
  fi
  # The octal bug fired on the first sample; 1 s is twenty of them.
  sleep 1.0
  if ! kill -0 "$RUN_PID" 2>/dev/null; then
    fail "IDLE_SECONDS=$raw keeps the daemon running" \
      "it exited: $(grep -F 'msg="exit"' "$OUT")"
    stop_daemon 0
    return
  fi
  pass "IDLE_SECONDS=$raw keeps the daemon running"
  assert_has "IDLE_SECONDS=$raw starts with idle_s=$secs" "$OUT" "idle_s=$secs sample_ms=50"
  if ! wait_for_count "$OUT" 'msg="clamp verified"' 1 $(( secs * 10 + 30 )); then
    fail "IDLE_SECONDS=$raw clamps an idle GPU" "no clamp within $(( secs + 4 )) s of the start"
    stop_daemon 0.1
    return
  fi
  elapsed=$(( $(mono_ms) - t0 ))
  assert_ge "IDLE_SECONDS=$raw waits $secs s before the clamp (ms)" "$(( secs * 1000 - 500 ))" "$elapsed"
  assert_count "IDLE_SECONDS=$raw clamps once" "$ARGV" ' -lgc ' 1
  stop_daemon 0.2
  assert_rc "IDLE_SECONDS=$raw stops cleanly" 0 "$RUN_RC"
}

case_idle_seconds_09() {
  new_case idle-seconds-09
  check_idle_clamp_after 09 9
}

case_idle_seconds_010() {
  new_case idle-seconds-010
  check_idle_clamp_after 010 10
}

# --- #15: nvidia-smi is discoverable ---------------------------------------
case_nvsmi_missing() {
  local shim="$WORK/shim-no-nvsmi"
  new_case nvsmi-missing
  make_shim "$shim"
  run_daemon NVSMI=/nonexistent/nvidia-smi PATH="$shim"
  assert_rc "an unusable NVSMI exits 1" 1 "$RUN_RC"
  assert_has "the missing binary is reported" "$OUT" 'msg="nvidia-smi not found"'
  assert_has "the missing path is reported" "$OUT" 'nvidia_smi=/nonexistent/nvidia-smi'
  assert_has "the error suggests NVSMI" "$OUT" 'hint="set NVSMI='
  assert_no_gpu_calls "a missing nvidia-smi never runs anything"
}

case_nvsmi_from_path() {
  local shim="$WORK/shim-with-nvsmi"
  new_case nvsmi-path
  make_shim "$shim" "nvidia-smi:$FAKE"
  # NVSMI is deliberately unset: resolution has to come from PATH.
  env -u NVSMI FAKE_STATE="$STATE" STATE_DIR="$DSTATE" PATH="$shim" \
    "$BASH_BIN" "$SCRIPT" >>"$OUT" 2>>"$ERR" &
  RUN_PID=$!
  stop_daemon 0.8
  assert_rc "nvidia-smi found on PATH starts the daemon" 0 "$RUN_RC"
  assert_has "the resolved path is logged" "$OUT" "nvidia_smi=$shim/nvidia-smi"
  assert_has "the daemon reached its start line" "$OUT" 'msg="started"'
}

# --- #1 / #29: a clamp is only claimed after a verified read-back -----------
case_clamp_verified() {
  new_case clamp-verified
  start_daemon IDLE_SECONDS=0 SAMPLE_MS=50 SKIP_IF_LOW=1
  stop_daemon 1.2
  assert_rc "a stopped daemon exits 0" 0 "$RUN_RC"
  assert_has "the clamp is verified by reading the clock back" "$OUT" 'msg="clamp verified"'
  assert_has "the clamp log reports the clock before the clamp" "$OUT" 'was_mhz=1260'
  assert_has "the clamp log reports the clock after the clamp" "$OUT" 'observed_mhz=135'
  assert_count "the verified clamp happens once" "$OUT" 'msg="clamp verified"' 1
  assert_has "the start line names the resolved nvidia-smi" "$OUT" "nvidia_smi=$FAKE"
  assert_has "the start line carries the configuration" "$OUT" 'idle_s=0'
  assert_count "a clean stop logs exactly one exit line" "$OUT" 'msg="exit"' 1
  assert_has "the clean stop preserves status 0" "$OUT" 'msg="exit" gpu=0 rc=0'
  assert_has "the lock is released on stop" "$OUT" 'msg="unlocked" gpu=0 trigger=exit'
}

case_clamp_not_applied() {
  new_case clamp-not-applied
  start_daemon IDLE_SECONDS=0 SAMPLE_MS=50 SKIP_IF_LOW=1 \
    FAKE_LGC_APPLIES=0 \
    FAKE_LGC_STDERR='Specified clock combination is not supported; treating as warning and moving on.'
  stop_daemon 1.2
  assert_has "an ineffective clamp is reported as an error" "$OUT" 'level=error msg="clamp unverified"'
  assert_has "the ineffective clamp reports the observed clock" "$OUT" 'observed_mhz=1260'
  assert_has "the ineffective clamp keeps nvidia-smi stderr" "$OUT" "treating as warning and moving on."
  assert_has "the ineffective clamp stays a release target" "$OUT" 'action="release-retry"'
  assert_lacks "an ineffective clamp is never called verified" "$OUT" 'msg="clamp verified"'
  assert_count "a rejected clamp is not retried on every sample" "$ARGV" ' -lgc ' 1
}

# --- #2: a failing clamp is logged once and backed off ----------------------
case_clamp_failed_backoff_short() {
  new_case clamp-failed-short
  start_daemon IDLE_SECONDS=0 SAMPLE_MS=50 SKIP_IF_LOW=1 \
    FAKE_LGC_RC=4 \
    FAKE_LGC_STDERR='The current user does not have permission to change clocks'
  stop_daemon 1.2
  assert_has "a rejected clamp is logged" "$OUT" 'level=error msg="clamp unverified"'
  assert_has "the clamp failure carries the return code" "$OUT" 'rc=4'
  assert_has "the clamp failure carries nvidia-smi stderr" "$OUT" 'does not have permission'
  assert_has "the clamp failure announces the backoff" "$OUT" 'retry_s=5'
  assert_has "the rejected clamp stays a release target" "$OUT" 'action="release-retry"'
  assert_count "a failing clamp logs once, not per sample" "$OUT" 'msg="clamp unverified"' 1
  assert_count "a failing clamp does not fork nvidia-smi per sample" "$ARGV" ' -lgc ' 1
}

case_clamp_failed_backoff_grows() {
  local -a stamps=() ts rest
  new_case clamp-failed-backoff
  start_daemon IDLE_SECONDS=0 SAMPLE_MS=50 SKIP_IF_LOW=1 FAKE_LGC_RC=4
  stop_daemon 5.6
  while read -r ts rest; do
    case "$rest" in
      *" -lgc "*) stamps+=("$ts") ;;
    esac
  done < "$ARGV"
  assert_eq "a persistently failing clamp is retried once after the backoff" 2 "${#stamps[@]}"
  if [ "${#stamps[@]}" -eq 2 ]; then
    assert_ge "the retry waits for the 5 s backoff" 4 "$(( stamps[1] - stamps[0] ))"
  fi
  assert_count "the failure is logged only on the state change" "$OUT" 'msg="clamp unverified"' 1
}

case_clamp_reassert() {
  new_case clamp-reassert
  start_daemon IDLE_SECONDS=0 SAMPLE_MS=50 SKIP_IF_LOW=1 \
    REASSERT_SECONDS=1 \
    FAKE_LGC_FAIL_FROM=2 \
    FAKE_LGC_STDERR='Unable to set clocks: GPU is lost'
  stop_daemon 2.2
  assert_count "the first clamp is verified" "$OUT" 'msg="clamp verified"' 1
  assert_has "a failed re-assert is visible" "$OUT" 'level=warn msg="clamp reassert failed"'
  assert_has "the failed re-assert reports its stderr" "$OUT" 'Unable to set clocks'
  assert_count "a repeated re-assert failure is logged once" "$OUT" 'msg="clamp reassert failed"' 1
  assert_lacks "a failed re-assert is not reported as a new clamp" "$OUT" 'trigger=reassert observed_mhz=135'
}

# --- #44: a clamp that cannot be verified keeps its recovery target ---------
case_clamp_unverified_readback() {
  local wrapper
  new_case clamp-unverified-readback
  wrapper=$(make_fault_wrapper "$CASE_DIR/bin")
  # -lgc succeeds and the fake moves the clock to 135, but the read-back answers
  # [N/A] forever: the daemon cannot prove the clamp, which is exactly the
  # "may be locked" state that used to drop its recovery target.
  start_daemon NVSMI="$wrapper" FAKE_REAL="$FAKE" \
    FAKE_CLOCK_UNREADABLE=1 FAKE_RGC_FAIL_ONCE=1 \
    IDLE_SECONDS=0 SAMPLE_MS=50 SKIP_IF_LOW=1 \
    FAKE_STREAM_UTILS='0 0 0 90 0' FAKE_STREAM_SLEEP=0.1
  if ! wait_for_count "$OUT" 'msg="clamp unverified"' 1 60; then
    fail "the unverifiable clamp is reported" "no 'clamp unverified' within 6 s"
    stop_daemon 0.1
    return
  fi
  assert_has "the unverified clamp is an error with an action" "$OUT" \
    'level=error msg="clamp unverified" gpu=0 trigger=idle rc=0'
  assert_has "the unverified read-back is reported" "$OUT" 'observed_mhz=?'
  assert_has "the unverified clamp says it will release" "$OUT" 'action="release-retry"'
  assert_lacks "an unverified clamp is never called verified" "$OUT" 'msg="clamp verified"'
  # The intent marker is written before -lgc, so it is already there while the
  # result is unknown. The first -rgc (the activity sample) fails on purpose and
  # leaves it in place, which proves the failed attempt did not drop it.
  assert_file_exists "the recovery marker exists while the clamp is unverified" \
    "$DSTATE/gpu0.locked"
  if ! wait_for_count "$OUT" 'msg="unlock failed"' 1 60; then
    fail "the unknown clamp is released on activity" "no unlock attempt within 6 s"
    stop_daemon 0.1
    return
  fi
  assert_has "the activity release targets the unverified GPU" "$OUT" \
    'msg="unlock failed" gpu=0 trigger=util'
  assert_file_exists "a failed activity release keeps the marker" "$DSTATE/gpu0.locked"
  stop_daemon 0.3
  assert_rc "the stop retries the release and succeeds" 0 "$RUN_RC"
  assert_has "the exit path releases the unverified clamp" "$OUT" \
    'msg="unlocked" gpu=0 trigger=exit'
  assert_count "one activity and one exit release are attempted" \
    "$STATE/fault-argv.log" ' -i 0 -rgc' 2
  assert_file_gone "the verified release removes the marker" "$DSTATE/gpu0.locked"
}

case_clamp_unverified_lgc_failed() {
  new_case clamp-unverified-lgc
  # The driver refuses -lgc, but it may have applied part of the request before
  # failing: the marker was recorded first, so the GPU stays a release target
  # and the exit path must still run -rgc. No clamp may be reported as applied.
  start_daemon IDLE_SECONDS=0 SAMPLE_MS=50 SKIP_IF_LOW=1 \
    FAKE_LGC_RC=4 \
    FAKE_LGC_STDERR='The current user does not have permission to change clocks'
  if ! wait_for_count "$OUT" 'msg="clamp unverified"' 1 60; then
    fail "the rejected clamp is reported" "no 'clamp unverified' within 6 s"
    stop_daemon 0.1
    return
  fi
  assert_has "the rejected clamp carries its return code" "$OUT" \
    'level=error msg="clamp unverified" gpu=0 trigger=idle rc=4'
  assert_has "the rejected clamp keeps nvidia-smi stderr" "$OUT" 'does not have permission'
  assert_has "the rejected clamp says it will release" "$OUT" 'action="release-retry"'
  assert_lacks "a rejected clamp is never called verified" "$OUT" 'msg="clamp verified"'
  assert_file_exists "the intent marker is recorded before -lgc" "$DSTATE/gpu0.locked"
  stop_daemon 0.3
  assert_rc "the stop after a rejected clamp exits 0" 0 "$RUN_RC"
  assert_count "the exit path still attempts the release" "$ARGV" ' -i 0 -rgc' 1
  assert_has "the attempted release is reported" "$OUT" 'msg="unlocked" gpu=0 trigger=exit'
  assert_file_gone "the verified release clears the intent marker" "$DSTATE/gpu0.locked"
}

# --- #6: a failed unlock is never reported as success ----------------------
case_unlock_failed_activity() {
  new_case unlock-activity
  # The first -rgc is the release the activity triggers: startup no longer
  # resets a GPU it never clamped (#20), so there is no earlier call to skip.
  start_daemon IDLE_SECONDS=0 SAMPLE_MS=50 SKIP_IF_LOW=1 \
    FAKE_STREAM_UTILS='0 0 0 90' \
    FAKE_RGC_FAIL_FROM=1 \
    FAKE_RGC_STDERR='Unable to reset clocks: GPU is lost'
  stop_daemon 1.8
  assert_has "a failed unlock is reported" "$OUT" 'msg="unlock failed" gpu=0 trigger=util'
  assert_has "the failed unlock keeps nvidia-smi stderr" "$OUT" 'Unable to reset clocks'
  assert_lacks "a failed unlock is never called unlocked" "$OUT" 'msg="unlocked"'
  assert_count "a failed unlock is logged once per streak" "$OUT" 'msg="unlock failed"' 1
  assert_rc "a stop with a failed unlock exits non-zero" 1 "$RUN_RC"
  assert_has "the failing stop is reflected in the exit line" "$OUT" 'msg="exit" gpu=0 rc=1 reason=unlock_failed'
  assert_count "the failing stop still logs exactly one exit line" "$OUT" 'msg="exit"' 1
}

case_unlock_failed_stop() {
  new_case unlock-stop
  # A clamp has to exist for the stop to have anything to release (#20).
  start_daemon IDLE_SECONDS=0 SAMPLE_MS=50 SKIP_IF_LOW=1 FAKE_RGC_RC=1 \
    FAKE_RGC_STDERR='Unable to reset clocks: GPU is lost'
  stop_daemon 1.0
  assert_has "the clamp is in place before the failing stop" "$OUT" 'msg="clamp verified"'
  assert_rc "a deliberate stop with a failed unlock exits non-zero" 1 "$RUN_RC"
  assert_lacks "no unlock success is claimed" "$OUT" 'msg="unlocked"'
  assert_has "the exit line says why" "$OUT" 'reason=unlock_failed'
  assert_file_exists "a failed release leaves its marker for --unlock" "$DSTATE/gpu0.locked"
}

# --- #4: the exit status survives the EXIT trap ----------------------------
case_stop_is_success() {
  new_case stop-clean
  start_daemon IDLE_SECONDS=30
  stop_daemon 0.7
  assert_rc "SIGTERM is a successful stop" 0 "$RUN_RC"
  assert_count "a successful stop logs one exit line" "$OUT" 'msg="exit"' 1
  assert_has "the exit line reports rc=0" "$OUT" 'rc=0'
}

case_fatal_status_preserved() {
  local copy="$WORK/fatal-copy"
  new_case fatal-status
  make_fatal_copy "$copy"
  SCRIPT_UNDER_TEST="$copy" run_daemon FAKE_FATAL_SENTINEL=abc
  assert_rc "a fatal runtime error exits non-zero" 1 "$RUN_RC"
  assert_has "the fatal exit is logged" "$OUT" 'msg="exit" gpu=0 rc=1'
  assert_count "the fatal error exits exactly once" "$OUT" 'msg="exit"' 1
  # The injected error fires before the first clamp, so there is nothing to
  # release: -rgc only ever runs for a GPU this instance clamped (#20).
  assert_lacks "a fatal error before the first clamp resets no clock" "$ARGV" ' -rgc'
}

# --- #24: stdbuf is optional and stream errors are visible -----------------
case_stream_without_stdbuf() {
  local shim="$WORK/shim-no-stdbuf"
  # The case directory must not be named after stdbuf: the start line carries
  # the state directory, and the assertion below requires that the literal
  # string never appears in the log.
  new_case stream-minimal-path
  make_shim "$shim"
  if [ -x "$shim/stdbuf" ]; then
    fail "the no-stdbuf shim must not contain stdbuf" "unexpected $shim/stdbuf"
    return
  fi
  start_daemon PATH="$shim" IDLE_SECONDS=0 SAMPLE_MS=50 SKIP_IF_LOW=1 \
    FAKE_STREAM_LINES=40 FAKE_STREAM_SLEEP=0.05
  stop_daemon 1.2
  assert_rc "the daemon runs without stdbuf" 0 "$RUN_RC"
  assert_has "the utilization stream is read without stdbuf" "$OUT" 'msg="clamp verified"'
  assert_lacks "no stdbuf error is hidden or shown" "$OUT" 'stdbuf'
  assert_lacks "no stdbuf error reaches stderr" "$ERR" 'stdbuf'
}

case_stream_error_visible() {
  new_case stream-error
  start_daemon IDLE_SECONDS=30 \
    FAKE_STREAM_LINES=1 FAKE_STREAM_EXIT_RC=127 \
    FAKE_STREAM_STDERR='nvidia-smi: command not found'
  stop_daemon 0.9
  assert_has "a lost stream is reported" "$OUT" 'level=warn msg="stream lost"'
  assert_has "the lost stream keeps its stderr" "$OUT" 'nvidia-smi: command not found'
  assert_has "the lost stream announces the reconnect delay" "$OUT" 'retry_s=2'
  assert_count "an identical stream error is not repeated" "$OUT" 'msg="stream lost"' 1
}

# --- #3 / #15: GPU selection ---------------------------------------------
case_gpu_index_selected() {
  new_case gpu-index
  start_daemon GPU=1 FAKE_GPUS='0 1' IDLE_SECONDS=0 SAMPLE_MS=50 SKIP_IF_LOW=1
  stop_daemon 1.0
  assert_has "the requested index is the only target" "$OUT" 'msg="started" gpu=1'
  assert_has "the clamp targets the requested GPU" "$ARGV" '-i 1 -lgc 135,135'
  assert_lacks "the other GPU is never clamped" "$ARGV" '-i 0 -lgc'
}

case_gpu_uuid_selected() {
  new_case gpu-uuid
  start_daemon GPU='GPU-01234567-89ab-cdef-0123-456789abcd01' FAKE_GPUS='0 1' \
    IDLE_SECONDS=30
  stop_daemon 0.8
  assert_has "a UUID selector resolves to its index" "$OUT" 'msg="started" gpu=1'
  assert_rc "a UUID selector starts cleanly" 0 "$RUN_RC"
}

case_gpu_unknown() {
  new_case gpu-unknown
  run_daemon GPU=9
  assert_rc "an unknown GPU exits 1" 1 "$RUN_RC"
  assert_has "the unknown GPU is named" "$OUT" 'msg="gpu not found" gpu=9'
  assert_has "no usable GPU is reported" "$OUT" 'msg="no usable gpu"'
  assert_count "an unknown GPU is only looked up, never clamped" "$ARGV" '--query-gpu=index,uuid' 1
  assert_lacks "an unknown GPU is never clamped" "$ARGV" ' -lgc '
  assert_lacks "an unknown GPU is never unlocked" "$ARGV" ' -rgc'
}

# --- #29 / #31: log shape and language ------------------------------------
case_log_format() {
  local bad
  new_case log-shape
  start_daemon IDLE_SECONDS=0 SAMPLE_MS=50 SKIP_IF_LOW=1
  stop_daemon 1.0
  bad=$(grep -cvE '^level=(info|warn|error) msg="' "$OUT")
  assert_eq "every log line is structured level=... msg=..." 0 "$bad"
  bad=$(grep -cE '^[0-9]{4}-[0-9]{2}-[0-9]{2}[ T]' "$OUT")
  assert_eq "log lines carry no own timestamp" 0 "$bad"
  bad=$(LC_ALL=C grep -c '[^ -~]' "$OUT")
  assert_eq "log lines are ASCII only" 0 "$bad"
  bad=$(LC_ALL=C grep -c '[^ -~]' "$SCRIPT")
  assert_eq "the daemon source is ASCII only (English)" 0 "$bad"
}

# --- #5: a stop while blocked in read unlocks every GPU separately ----------
case_sigterm_multigpu_unlock() {
  local wrapper argvq
  new_case sigterm-multigpu
  wrapper=$(make_argv_wrapper "$CASE_DIR/bin")
  argvq="$CASE_DIR/argv-quoted.log"
  : > "$argvq"
  # Both GPUs have to be clamped for the stop to release two clocks. Waiting for
  # the two clamps (instead of guessing a delay) leaves the daemon blocked inside
  # `read` with SAMPLE_MS/FAKE_STREAM_SLEEP, which is the state in which a leaked
  # empty IFS used to break word splitting of the GPU list.
  start_daemon GPU=0,1 FAKE_GPUS='0 1' IDLE_SECONDS=0 SAMPLE_MS=5000 \
    SKIP_IF_LOW=1 FAKE_STREAM_SLEEP=5 \
    NVSMI="$wrapper" FAKE_REAL="$FAKE" FAKE_ARGV_QUOTED="$argvq"
  if ! wait_for_count "$OUT" 'msg="clamp verified"' 2 60; then
    fail "both GPUs are clamped before the stop" "no second clamp within 6 s"
    stop_daemon 0.1
    return
  fi
  stop_daemon 0.3
  assert_rc "a multi-GPU stop exits 0" 0 "$RUN_RC"
  assert_count "exactly one clamp per GPU is released at the stop" "$argvq" '[-rgc]' 2
  assert_count "gpu 0 is reset with its own -i argument" "$argvq" '[-i] [0] [-rgc]' 1
  assert_count "gpu 1 is reset with its own -i argument" "$argvq" '[-i] [1] [-rgc]' 1
  assert_lacks "no space-joined GPU list is passed to -i" "$argvq" '[-i] [0 1] [-rgc]'
  assert_lacks "no comma-joined GPU list is passed to -i" "$argvq" '[-i] [0,1] [-rgc]'
  assert_stream_child_gone "the stream child does not outlive a stop" "$STATE/stream.pid"
}

# --- #7: a stalled stream is detected, the child is killed, the unit fails ---
case_stream_stale() {
  new_case stream-stale
  run_daemon IDLE_SECONDS=0 SAMPLE_MS=50 SKIP_IF_LOW=1 FAKE_STREAM_STALL_AFTER=2
  assert_rc "a stalled utilization stream exits non-zero" 1 "$RUN_RC"
  assert_has "the stall is reported as an error" "$OUT" 'level=error msg="utilization stream stale"'
  assert_has "the stall reports the read timeout" "$OUT" 'timeout_s=5'
  assert_has "the clamp is released before the restart" "$OUT" 'msg="unlocked" gpu=0 trigger=exit'
  assert_has "the exit line keeps the failure" "$OUT" 'msg="exit" gpu=0 rc=1'
  assert_stream_child_gone "the stalled nvidia-smi child is killed" "$STATE/stream.pid"
}

case_stream_reconnect_bounded() {
  local copy="$WORK/bounded-retry"
  new_case stream-bounded
  make_retry_copy "$copy"
  SCRIPT_UNDER_TEST="$copy" run_daemon IDLE_SECONDS=30 FAKE_STREAM_LINES=1 \
    FAKE_STREAM_EXIT_RC=1 FAKE_STREAM_STDERR='video driver unavailable'
  assert_rc "a stream that never returns exits non-zero" 1 "$RUN_RC"
  assert_has "the exhausted reconnect budget is an error" "$OUT" \
    'level=error msg="utilization stream unavailable"'
  assert_has "the reconnect budget is reported" "$OUT" 'attempts=5'
  assert_has "the stream loss is reported" "$OUT" 'msg="stream lost"'
  assert_count "the budget failure exits exactly once" "$OUT" 'msg="exit"' 1
  assert_has "the failure is reflected in the exit line" "$OUT" 'msg="exit" gpu=0 rc=1'
}

# A SIGKILL cannot be trapped, so the stream child has to notice that its stdout
# reader is gone and exit by itself; nothing may be left polling the driver.
case_sigkill_stream_child() {
  local pidfile="$STATE/stream.pid"
  new_case sigkill-child
  start_daemon IDLE_SECONDS=30 SAMPLE_MS=50
  if ! wait_for_count "$ARGV" '--loop-ms' 1 30; then
    fail "the utilization stream is started" "no stream within 3 s"
    stop_daemon 0.1
    return
  fi
  kill -KILL "$RUN_PID" 2>/dev/null
  wait "$RUN_PID" 2>/dev/null || true
  RUN_PID=""
  assert_stream_child_gone "the stream child exits after the daemon is SIGKILLed" "$pidfile"
}

# --- #8: unreadable utilization releases the clamp and never counts as idle --
case_util_unavailable_releases() {
  new_case util-unavailable
  start_daemon IDLE_SECONDS=0 SAMPLE_MS=50 SKIP_IF_LOW=1 FAKE_STREAM_UTILS='0 [N/A]'
  stop_daemon 1.0
  assert_has "the clamp is applied on the numeric sample" "$OUT" 'msg="clamp verified"'
  assert_has "unreadable utilization is reported" "$OUT" 'level=warn msg="utilization unavailable"'
  assert_count "unreadable utilization is logged once per streak" "$OUT" \
    'msg="utilization unavailable"' 1
  assert_has "the unreadable sample is kept in the log" "$OUT" 'raw="0, [N/A]"'
  assert_has "the clamp is released while utilization is unreadable" "$OUT" \
    'msg="unlocked" gpu=0 trigger=unavailable'
  assert_rc "an unreadable sample is not a fatal error" 0 "$RUN_RC"
}

case_util_unavailable_not_idle() {
  new_case util-unavailable-idle
  start_daemon IDLE_SECONDS=1 SAMPLE_MS=50 SKIP_IF_LOW=1 FAKE_STREAM_UTILS='[N/A]'
  stop_daemon 1.6
  assert_has "unreadable utilization is reported" "$OUT" 'msg="utilization unavailable"'
  assert_count "unreadable utilization never accumulates idle time" "$ARGV" ' -lgc ' 0
}

# --- #19: idle time is wall-clock time, not a count of CSV lines -------------
case_idle_timer_wall_clock() {
  new_case idle-wall-clock
  # The stream delivers every 0.6 s while SAMPLE_MS claims 50 ms: a line counter
  # would need 40 samples (24 s) to reach IDLE_SECONDS=2 and never clamp here.
  start_daemon IDLE_SECONDS=2 SAMPLE_MS=50 SKIP_IF_LOW=1 FAKE_STREAM_SLEEP=0.6
  sleep 1.2
  assert_lacks "idle time is not inferred from the sample count" "$OUT" 'msg="clamp verified"'
  stop_daemon 2.2
  assert_has "the configured idle seconds are wall-clock seconds" "$OUT" 'msg="clamp verified"'
}

case_idle_timer_reconnect_gap() {
  new_case idle-reconnect
  start_daemon IDLE_SECONDS=1 SAMPLE_MS=50 SKIP_IF_LOW=1 \
    FAKE_STREAM_LINES_ONCE=3 FAKE_STREAM_SLEEP=0.1
  if ! wait_for_count "$ARGV" '--loop-ms' 2 50; then
    fail "the utilization stream reconnects" "no second connection within 5 s"
    stop_daemon 0.2
    return
  fi
  # The 2 s reconnect gap has just ended. Without a reset of the per-GPU
  # timestamp it would be counted as idle and the clamp would already be in
  # flight; with the reset the timer starts again from zero.
  sleep 0.6
  assert_lacks "the blind reconnect gap is not counted as idle" "$OUT" 'msg="clamp verified"'
  sleep 1.0
  assert_has "the idle timer restarts after a reconnect" "$OUT" 'msg="clamp verified"'
  stop_daemon 0.4
}

# --- #25: command-line handling -------------------------------------------
# Environment overrides first, then `--`, then the daemon arguments. Reuses the
# same fake nvidia-smi state and log files as run_daemon.
run_cli() { # [NAME=VALUE ...] -- [ARG ...]
  local rc=0 under_test="${SCRIPT_UNDER_TEST:-$SCRIPT}"
  local -a envs=()
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do envs+=("$1"); shift; done
  if [ "$#" -gt 0 ]; then shift; fi
  env NVSMI="$FAKE" FAKE_STATE="$STATE" STATE_DIR="$DSTATE" "${envs[@]+"${envs[@]}"}" \
    "$TIMEOUT_BIN" 10 "$BASH_BIN" "$under_test" "$@" >>"$OUT" 2>>"$ERR" || rc=$?
  RUN_RC=$rc
}

case_cli_help() {
  new_case cli-help
  # The invalid environment proves the arguments are parsed before validation.
  run_cli UTIL_THRESHOLD=10% -- --help
  assert_rc "--help exits 0 even with an invalid environment" 0 "$RUN_RC"
  assert_has "--help prints a usage line" "$OUT" 'usage: nvidia-idle-clock'
  assert_has "--help documents the environment variables" "$OUT" 'environment variables'
  assert_has "--help documents NVSMI" "$OUT" 'NVSMI'
  assert_has "--help documents GPU" "$OUT" 'GPU'
  assert_has "--help documents the numeric knobs" "$OUT" 'IDLE_SECONDS'
  assert_has "--help documents the exit codes" "$OUT" 'exit status:'
  assert_has "--help shows an example" "$OUT" 'nvidia-idle-clock --version'
  assert_no_gpu_calls "--help never runs nvidia-smi"
}

case_cli_version() {
  local version
  new_case cli-version
  version=$(sed -n 's/^VERSION="\(.*\)"$/\1/p' "$SCRIPT")
  run_cli -- --version
  assert_rc "--version exits 0" 0 "$RUN_RC"
  assert_eq "--version prints the VERSION constant" "nvidia-idle-clock $version" "$(cat "$OUT")"
  assert_no_gpu_calls "--version never runs nvidia-smi"
}

case_cli_dry_run() {
  new_case cli-dry-run
  run_cli -- --dry-run
  assert_rc "--dry-run exits 0" 0 "$RUN_RC"
  assert_has "--dry-run prints the resolved plan" "$OUT" \
    'msg="dry run" gpu=0 min_mhz=135 cap_mhz=135 idle_s=30 sample_ms=200'
  assert_has "--dry-run names the resolved nvidia-smi" "$OUT" "nvidia_smi=$FAKE"
  assert_has "--dry-run says what would be clamped" "$OUT" 'msg="would clamp when idle"'
  assert_has "--dry-run says what would be unlocked" "$OUT" 'msg="would unlock on use or exit"'
  assert_count "--dry-run never locks clocks" "$ARGV" ' -lgc ' 0
  assert_count "--dry-run never unlocks clocks" "$ARGV" ' -rgc' 0
  assert_lacks "--dry-run does not claim a clamp happened" "$OUT" 'msg="clamp verified"'
  assert_lacks "--dry-run does not claim an unlock happened" "$OUT" 'msg="unlocked"'
  assert_lacks "--dry-run does not enter the loop" "$OUT" 'msg="started"'
}

case_cli_dry_run_invalid() {
  new_case cli-dry-run-invalid
  run_cli UTIL_THRESHOLD=10% -- --dry-run
  assert_rc "--dry-run with an invalid config exits 2" 2 "$RUN_RC"
  assert_has "--dry-run validates the config first" "$OUT" 'msg="invalid config" var=UTIL_THRESHOLD'
  assert_no_gpu_calls "--dry-run with an invalid config never runs nvidia-smi"
}

# --- #59: --print-config is the validation backend of nvidia-idle-clockctl ----
case_cli_print_config() {
  local lines
  new_case cli-print-config
  run_cli FAKE_GPUS="0 1" FAKE_MAX_CLKS="1380 2100" GPU=GPU-01234567-89ab-cdef-0123-456789abcd01 \
    IDLE_CAP=1500 IDLE_SECONDS=60 -- --print-config
  assert_rc "--print-config exits 0" 0 "$RUN_RC"
  assert_has "--print-config resolves a UUID to its index" "$OUT" 'GPU=1'
  assert_has "--print-config reports the UUID" "$OUT" 'GPU_UUID=GPU-01234567-89ab-cdef-0123-456789abcd01'
  assert_has "--print-config reports that GPU's max clock" "$OUT" 'MAX_CLK=2100'
  assert_has "--print-config reports a set value" "$OUT" 'IDLE_CAP=1500'
  assert_has "--print-config reports REASSERT_SECONDS" "$OUT" 'REASSERT_SECONDS=30'
  assert_has "--print-config reports COOLDOWN_SECONDS" "$OUT" 'COOLDOWN_SECONDS=60'
  lines=$(grep -cvE '^[A-Z_]+=' "$OUT")
  assert_eq "--print-config prints only KEY=VALUE on stdout" 0 "$lines"
  assert_count "--print-config never locks clocks" "$ARGV" ' -lgc ' 0
  assert_count "--print-config never unlocks clocks" "$ARGV" ' -rgc' 0
  assert_file_gone "--print-config does not create the state directory" "$DSTATE/gpu1.locked"
}

case_cli_print_config_invalid() {
  new_case cli-print-config-invalid
  run_cli IDLE_CAP=9999 -- --print-config
  assert_rc "--print-config with an invalid config exits 2" 2 "$RUN_RC"
  assert_eq "--print-config prints nothing on stdout for an invalid config" "" "$(cat "$OUT")"
  assert_has "--print-config logs the reason on stderr" "$ERR" \
    'level=error msg="invalid config" var=IDLE_CAP value="9999" reason="exceeds clocks.max.gr (1380) of gpu 0"'
}

case_cli_unknown_argument() {
  new_case cli-unknown
  run_cli -- --definitely-not-an-option
  assert_rc "an unknown option exits 2" 2 "$RUN_RC"
  assert_has "the unknown option is logged" "$OUT" \
    'level=error msg="unknown argument" arg=--definitely-not-an-option'
  assert_has "the usage line is printed on stderr" "$ERR" 'usage:'
  assert_no_gpu_calls "an unknown option never runs nvidia-smi"
}

case_cli_positional_argument() {
  new_case cli-positional
  run_cli -- start
  assert_rc "a positional argument exits 2" 2 "$RUN_RC"
  assert_has "the positional argument is logged" "$OUT" 'msg="unknown argument" arg=start'
  assert_no_gpu_calls "a positional argument never runs nvidia-smi"
}

case_cli_no_args_starts() {
  new_case cli-no-args
  start_daemon IDLE_SECONDS=30
  stop_daemon 0.7
  assert_rc "no arguments starts the daemon" 0 "$RUN_RC"
  assert_has "no arguments reaches the start line" "$OUT" 'msg="started"'
  # #20: startup no longer resets a clock lock that another tool may have set.
  assert_lacks "a fresh start does not reset a clock it never clamped" "$ARGV" ' -rgc'
  assert_has "a fresh start reports that it found no stale markers" "$OUT" \
    'msg="no stale clamp markers"'
}

# --- #20: only a marker makes a GPU ours to reset -------------------------
# The marker is the daemon's own record of "I clamped this GPU". Startup must
# release exactly those and leave every other clock lock (another tool, another
# instance) alone.
case_state_dir_created() {
  new_case state-dir
  rm -rf "$DSTATE"
  start_daemon IDLE_SECONDS=30
  stop_daemon 0.7
  assert_rc "a run without a state directory starts" 0 "$RUN_RC"
  assert_file_exists "the daemon creates its state directory" "$DSTATE"
  assert_eq "the state directory is 0700" 700 "$(stat -c %a "$DSTATE" 2>/dev/null)"
  assert_has "the start line names the state directory" "$OUT" "state_dir=$DSTATE"
}

case_state_fresh_run_untouched() {
  new_case state-fresh
  start_daemon GPU=0,1 FAKE_GPUS='0 1' IDLE_SECONDS=30
  stop_daemon 0.7
  assert_has "a fresh start reports that it found no markers" "$OUT" \
    'msg="no stale clamp markers"'
  assert_lacks "a fresh start never resets an unmarked GPU" "$ARGV" ' -rgc'
  assert_lacks "a fresh start never clamps an idle-threshold GPU" "$ARGV" ' -lgc '
  assert_file_gone "a fresh start leaves no marker behind" "$DSTATE/gpu0.locked"
  assert_file_gone "a fresh start leaves no marker behind on gpu 1" "$DSTATE/gpu1.locked"
}

case_state_stale_marker_only_that_gpu() {
  new_case state-stale
  : > "$DSTATE/gpu0.locked"
  start_daemon GPU=0,1 FAKE_GPUS='0 1' IDLE_SECONDS=30
  stop_daemon 0.7
  assert_rc "a start with a stale marker exits 0" 0 "$RUN_RC"
  assert_has "the stale marker is reported at startup" "$OUT" \
    'msg="stale clamp markers found" gpu=0'
  assert_has "the stale clamp is released at startup" "$OUT" \
    'msg="unlocked" gpu=0 trigger=startup'
  assert_count "the marked GPU is reset exactly once" "$ARGV" ' -i 0 -rgc' 1
  assert_lacks "the unmarked GPU is never reset" "$ARGV" ' -i 1 -rgc'
  assert_file_gone "the stale marker is removed after the release" "$DSTATE/gpu0.locked"
  assert_file_gone "no marker is invented for the unmarked GPU" "$DSTATE/gpu1.locked"
}

# --- #45: a failed startup release stays a release target -------------------
case_startup_unlock_retried_on_activity() {
  local wrapper
  new_case startup-unlock-retry
  wrapper=$(make_fault_wrapper "$CASE_DIR/bin")
  # A previous instance left a verified clamp behind (marker + 135 MHz). The
  # first -rgc of this start fails, so the release has to stay pending and be
  # retried on the next busy sample instead of being forgotten with LOCKED=0.
  printf '135\n' > "$STATE/clock.0"
  : > "$DSTATE/gpu0.locked"
  start_daemon GPU=0 NVSMI="$wrapper" FAKE_REAL="$FAKE" FAKE_RGC_FAIL_ONCE=1 \
    IDLE_SECONDS=30 SAMPLE_MS=50 FAKE_STREAM_UTILS='0 0 99' FAKE_STREAM_SLEEP=0.3
  if ! wait_for_count "$OUT" 'msg="startup unlock failed"' 1 60; then
    fail "a failed startup release is reported" "no 'startup unlock failed'"
    stop_daemon 0.1
    return
  fi
  assert_has "the failed startup release is an error with an action" "$OUT" \
    'level=error msg="startup unlock failed" gpu=0 action="retry-on-activity"'
  assert_has "the failed release keeps the old warning" "$OUT" \
    'level=warn msg="unlock failed" gpu=0 trigger=startup'
  assert_has "the start is not claimed to be clean" "$OUT" 'level=warn msg="started"'
  assert_has "the start line names the GPU awaiting release" "$OUT" 'unlock_pending=0'
  assert_file_exists "the stale marker survives the failed startup release" \
    "$DSTATE/gpu0.locked"

  if ! wait_for_count "$OUT" 'msg="unlocked" gpu=0 trigger=util util_pct=99' 1 60; then
    fail "activity retries the failed startup release" "no util release within 6 s"
    stop_daemon 0.1
    return
  fi
  assert_count "the startup release is retried exactly once" \
    "$STATE/fault-argv.log" ' -i 0 -rgc' 2
  assert_eq "the retried release restores the clock" 1260 \
    "$(cat "$STATE/clock.0" 2>/dev/null)"
  assert_file_gone "the successful retry removes the stale marker" "$DSTATE/gpu0.locked"
  stop_daemon 0.2
  assert_rc "the daemon stops cleanly after the retry" 0 "$RUN_RC"
}

# --- #9: --unlock is the recovery path a SIGKILL cannot skip ---------------
case_unlock_cli_marked_only() {
  new_case unlock-cli
  : > "$DSTATE/gpu1.locked"
  run_cli GPU=0,1 FAKE_GPUS='0 1' -- --unlock
  assert_rc "--unlock exits 0" 0 "$RUN_RC"
  assert_has "--unlock logs the release" "$OUT" 'msg="unlocked" gpu=1 trigger=unlock'
  assert_has "--unlock summarises what it released" "$OUT" \
    'msg="unlock done" gpu=0,1 released=1 rc=0'
  assert_count "--unlock resets the marked GPU once" "$ARGV" ' -i 1 -rgc' 1
  assert_lacks "--unlock never resets an unmarked GPU" "$ARGV" ' -i 0 -rgc'
  assert_lacks "--unlock never clamps" "$ARGV" ' -lgc '
  assert_file_gone "--unlock removes the marker it released" "$DSTATE/gpu1.locked"
  # Idempotent: the unit runs this after every stop, including clean ones.
  run_cli GPU=0,1 FAKE_GPUS='0 1' -- --unlock
  assert_rc "--unlock with nothing to do exits 0" 0 "$RUN_RC"
  assert_has "--unlock reports that nothing was released" "$OUT" \
    'msg="unlock done" gpu=0,1 released=none rc=0'
  assert_count "--unlock does not reset anything twice" "$ARGV" ' -i 1 -rgc' 1
}

case_unlock_cli_failure_keeps_marker() {
  new_case unlock-cli-fail
  : > "$DSTATE/gpu0.locked"
  run_cli GPU=0 FAKE_RGC_RC=1 FAKE_RGC_STDERR='Unable to reset clocks: GPU is lost' \
    -- --unlock
  assert_rc "a failed -rgc in --unlock exits 1" 1 "$RUN_RC"
  assert_has "the failed release is an error line" "$OUT" \
    'level=error msg="unlock failed" gpu=0 trigger=unlock'
  assert_has "the failed release keeps nvidia-smi stderr" "$OUT" 'Unable to reset clocks'
  assert_file_exists "a failed release keeps its marker for the next attempt" \
    "$DSTATE/gpu0.locked"
}

case_unlock_after_sigkill() {
  new_case unlock-sigkill
  start_daemon GPU=0 IDLE_SECONDS=0 SAMPLE_MS=50 SKIP_IF_LOW=1
  if ! wait_for_count "$OUT" 'msg="clamp verified"' 1 60; then
    fail "the daemon clamps before it is killed" "no clamp within 6 s"
    stop_daemon 0.1
    return
  fi
  assert_file_exists "a verified clamp is recorded in the state directory" \
    "$DSTATE/gpu0.locked"
  kill -KILL "$RUN_PID" 2>/dev/null
  wait "$RUN_PID" 2>/dev/null || true
  RUN_PID=""
  # A SIGKILL cannot be trapped: the daemon never got to release anything.
  assert_count "the SIGKILL skipped the daemon's own release" "$OUT" 'trigger=exit' 0
  # Exactly what the unit runs as ExecStopPost after ANY stop, including this
  # SIGKILL: the trap never ran, the clamp and its marker are still there.
  run_cli GPU=0 -- --unlock
  assert_rc "the ExecStopPost path exits 0 after a SIGKILL" 0 "$RUN_RC"
  assert_has "the leftover clamp is released" "$OUT" 'msg="unlocked" gpu=0 trigger=unlock'
  assert_file_gone "the marker is removed after the recovery release" "$DSTATE/gpu0.locked"
  assert_count "the recovery resets the clamped GPU once" "$ARGV" ' -i 0 -rgc' 1
}

# --- #48: keep-clocks suppresses both stop release paths --------------------
case_keep_clocks_on_stop() {
  new_case keep-clocks-stop
  start_daemon IDLE_SECONDS=0 SAMPLE_MS=50 SKIP_IF_LOW=1
  if ! wait_for_count "$OUT" 'msg="clamp verified"' 1 60; then
    fail "the clamp is in place before --keep-clocks" "no clamp within 6 s"
    stop_daemon 0.1
    return
  fi
  assert_file_exists "the clamp has a marker before the kept stop" "$DSTATE/gpu0.locked"
  # What the uninstaller does before stopping the units with --keep-clocks.
  : > "$DSTATE/keep-clocks"
  stop_daemon 0.2
  assert_rc "a stop with keep-clocks exits 0" 0 "$RUN_RC"
  assert_has "the kept clocks are reported" "$OUT" \
    'msg="clocks kept" reason="keep-clocks" gpu=0'
  assert_count "a kept stop never releases the clock" "$ARGV" ' -i 0 -rgc' 0
  assert_lacks "a kept stop never claims an unlock" "$OUT" 'msg="unlocked"'
  assert_file_exists "a kept stop leaves the marker in place" "$DSTATE/gpu0.locked"
  assert_eq "the clamped clock is still in effect" 135 \
    "$(cat "$STATE/clock.0" 2>/dev/null)"
  assert_has "the exit line still reports the stop" "$OUT" 'msg="exit" gpu=0 rc=0'
}

case_keep_clocks_on_unlock() {
  new_case keep-clocks-unlock
  printf '135\n' > "$STATE/clock.0"
  : > "$DSTATE/gpu0.locked"
  : > "$DSTATE/keep-clocks"
  # ExecStopPost runs --unlock after the stop, including after a SIGKILL: it has
  # to honour the same keep-clocks request and still be a successful stop.
  run_cli GPU=0 -- --unlock
  assert_rc "--unlock with keep-clocks exits 0" 0 "$RUN_RC"
  assert_has "--unlock honours keep-clocks" "$OUT" \
    'msg="clocks kept" reason="keep-clocks" gpu=0'
  assert_count "--unlock with keep-clocks never resets the clock" "$ARGV" ' -i 0 -rgc' 0
  assert_lacks "--unlock with keep-clocks never claims an unlock" "$OUT" 'msg="unlocked"'
  assert_file_exists "--unlock with keep-clocks leaves the marker" "$DSTATE/gpu0.locked"
  assert_eq "--unlock with keep-clocks leaves the clock clamped" 135 \
    "$(cat "$STATE/clock.0" 2>/dev/null)"
}

case_unlock_help() {
  new_case unlock-help
  run_cli -- --help
  assert_rc "--help exits 0" 0 "$RUN_RC"
  assert_has "--help documents --unlock" "$OUT" '-u, --unlock'
  assert_has "--help documents the state directory" "$OUT" 'STATE_DIR'
  assert_has "--help documents the cooldown" "$OUT" 'COOLDOWN_SECONDS'
  assert_has "--help documents the duplicate-instance exit code" "$OUT" \
    '3  the GPU is already managed'
  assert_has "--help documents the unlock-failure exit code" "$OUT" 'unlock failed'
  assert_no_gpu_calls "--help never runs nvidia-smi"
}

# --- #18: a release arms a cooldown, a release is never delayed ------------
case_cooldown_suppresses_then_allows() {
  new_case cooldown
  # 0 0 0 0 then 90: idle long enough to clamp, one busy sample, then idle
  # again. With IDLE_SECONDS=0 the second clamp would happen immediately
  # without the cooldown.
  start_daemon IDLE_SECONDS=0 SAMPLE_MS=50 SKIP_IF_LOW=1 COOLDOWN_SECONDS=2 \
    FAKE_STREAM_UTILS='0 0 0 0 90 0'
  if ! wait_for_count "$OUT" 'msg="clamp delayed"' 1 60; then
    fail "the cooldown suppresses the re-clamp" "no 'clamp delayed' within 6 s"
    stop_daemon 0.1
    return
  fi
  assert_has "the release itself is never delayed" "$OUT" \
    'msg="unlocked" gpu=0 trigger=util util_pct=90'
  assert_count "only the first idle window was clamped" "$OUT" 'msg="clamp verified"' 1
  assert_has "the suppression names its reason" "$OUT" 'msg="clamp delayed" gpu=0 reason=cooldown'
  assert_has "the suppression reports the remaining seconds" "$OUT" 'remaining_s='
  assert_count "the suppression is logged once per cooldown" "$OUT" 'msg="clamp delayed"' 1
  # ... and it must still be suppressed while the cooldown runs.
  sleep 0.6
  assert_count "no re-clamp inside the cooldown" "$OUT" 'msg="clamp verified"' 1
  # ... then allowed again once it expired.
  wait_for_count "$OUT" 'msg="clamp verified"' 2 60 || true
  assert_count "the clamp is allowed again after the cooldown" "$OUT" \
    'msg="clamp verified"' 2
  assert_count "the expired cooldown is not re-logged" "$OUT" 'msg="clamp delayed"' 1
  assert_file_exists "the second clamp is recorded in the state directory" \
    "$DSTATE/gpu0.locked"
  stop_daemon 0.3
  assert_rc "the daemon still stops cleanly" 0 "$RUN_RC"
  assert_file_gone "the stop removes the marker of the second clamp" "$DSTATE/gpu0.locked"
}

# --- #21: a second instance must not touch a GPU another one manages -------
case_second_instance_exits_3() {
  local argv2="$CASE_DIR/argv-second.log"
  new_case second-instance
  start_daemon GPU=0 IDLE_SECONDS=0 SAMPLE_MS=50 SKIP_IF_LOW=1
  if ! wait_for_count "$OUT" 'msg="clamp verified"' 1 60; then
    fail "the first instance clamps" "no clamp within 6 s"
    stop_daemon 0.1
    return
  fi
  : > "$argv2"
  run_cli GPU=0 IDLE_SECONDS=30 FAKE_ARGV_LOG="$argv2" --
  assert_rc "a second instance on the same GPU exits 3" 3 "$RUN_RC"
  assert_has "the duplicate is reported as an error" "$OUT" \
    'level=error msg="gpu already managed" gpu=0'
  assert_lacks "the duplicate never releases the live clamp" "$argv2" ' -rgc'
  assert_lacks "the duplicate never clamps" "$argv2" ' -lgc '
  assert_eq "the live instance keeps its clamp" 135 "$(cat "$STATE/clock.0" 2>/dev/null)"
  # The live instance is still fully functional and owns its own release.
  stop_daemon 0.3
  assert_rc "the live instance still stops cleanly" 0 "$RUN_RC"
  assert_has "the live instance releases its own clamp" "$OUT" \
    'msg="unlocked" gpu=0 trigger=exit'
  assert_file_gone "the live instance removes its own marker" "$DSTATE/gpu0.locked"
}

# flock is guarded: where it is missing the daemon warns and keeps working.
case_flock_missing_still_starts() {
  local shim="$WORK/shim-no-flock"
  new_case no-flock
  make_shim "$shim"
  if [ -x "$shim/flock" ]; then
    fail "the no-flock shim must not contain flock" "unexpected $shim/flock"
    return
  fi
  start_daemon PATH="$shim" IDLE_SECONDS=0 SAMPLE_MS=50 SKIP_IF_LOW=1
  stop_daemon 1.2
  assert_rc "the daemon starts without flock" 0 "$RUN_RC"
  assert_has "the missing exclusion is a warning" "$OUT" 'level=warn msg="flock not found"'
  assert_has "the missing exclusion does not stop the daemon" "$OUT" 'msg="started"'
  assert_has "the clamp still works without flock" "$OUT" 'msg="clamp verified"'
  assert_file_gone "the release still removes its marker without flock" \
    "$DSTATE/gpu0.locked"
}

# --- release audit: no temp file outlives an early exit ---------------------
# The stream's stderr file may only be allocated once the EXIT trap exists, so
# the exits that return before it (unusable state dir, missing nvidia-smi, GPU
# already managed) must leave the owner's TMPDIR untouched. Each case points
# TMPDIR at its own directory and counts what is left there.
case_no_tempfile_on_exit1() {
  local state_tmp nvsmi_tmp blocked
  new_case tempfile-exit1
  state_tmp="$CASE_DIR/tmp-state"
  nvsmi_tmp="$CASE_DIR/tmp-nvsmi"
  blocked="$CASE_DIR/blocked"
  mkdir -p "$state_tmp" "$nvsmi_tmp"
  # A regular file where a directory is needed makes ensure_state_dir fail for
  # root and non-root alike: this is the exit 1 the leak came from.
  : > "$blocked"
  run_daemon TMPDIR="$state_tmp" STATE_DIR="$blocked/state"
  assert_rc "an unusable state directory exits 1" 1 "$RUN_RC"
  assert_has "the unusable state directory is reported" "$OUT" \
    'msg="state dir unavailable"'
  assert_no_tempfiles "exit 1 leaves no nvidia-idle-clock.* temp file" "$state_tmp"
  # The other exit 1 returns even earlier, when nvidia-smi is missing: nothing
  # may be allocated there either. A separate TMPDIR keeps the two assertions
  # independent, so a leak from the first run cannot fail the second one.
  run_daemon TMPDIR="$nvsmi_tmp" NVSMI=/nonexistent/nvidia-smi
  assert_rc "a missing nvidia-smi exits 1" 1 "$RUN_RC"
  assert_has "the missing nvidia-smi is reported" "$OUT" 'msg="nvidia-smi not found"'
  assert_no_tempfiles "a missing nvidia-smi leaves no temp file" "$nvsmi_tmp"
}

case_no_tempfile_on_exit3() {
  local dup_tmp live_tmp
  new_case tempfile-exit3
  dup_tmp="$CASE_DIR/tmp-dup"
  live_tmp="$CASE_DIR/tmp-live"
  mkdir -p "$dup_tmp" "$live_tmp"
  start_daemon GPU=0 IDLE_SECONDS=0 SAMPLE_MS=50 SKIP_IF_LOW=1 TMPDIR="$live_tmp"
  if ! wait_for_count "$OUT" 'msg="clamp verified"' 1 60; then
    fail "the live instance holds the GPU lock" "no clamp within 6 s"
    stop_daemon 0.1
    return
  fi
  # A start owns its file once it holds the per-GPU flock ...
  assert_eq "a running instance owns exactly one temp file" 1 \
    "$(count_daemon_tempfiles "$live_tmp")"
  # ... so a duplicate that loses the flock must not create one.
  run_daemon TMPDIR="$dup_tmp" GPU=0 IDLE_SECONDS=30
  assert_rc "a duplicate instance exits 3" 3 "$RUN_RC"
  assert_has "the duplicate is reported as an error" "$OUT" 'msg="gpu already managed"'
  assert_no_tempfiles "exit 3 leaves no nvidia-idle-clock.* temp file" "$dup_tmp"
  # The owner still creates one and cleanup() still removes it.
  stop_daemon 0.3
  assert_rc "the live instance stops cleanly" 0 "$RUN_RC"
  assert_no_tempfiles "a clean stop removes the temp file" "$live_tmp"
}

# --- run everything --------------------------------------------------------
case_config_util_threshold
case_config_gpu_glob
case_config_gpu_mixed
case_config_seconds_suffix
case_config_sample_ms
case_config_skip_if_low
case_config_range_order
case_config_cap_above_max
case_config_cap_nonnumeric
case_config_leading_zeros_dry_run
case_skip_if_low_leading_zero
case_idle_seconds_09
case_idle_seconds_010
case_nvsmi_missing
case_nvsmi_from_path
case_clamp_verified
case_clamp_not_applied
case_clamp_failed_backoff_short
case_clamp_failed_backoff_grows
case_clamp_reassert
case_clamp_unverified_readback
case_clamp_unverified_lgc_failed
case_unlock_failed_activity
case_unlock_failed_stop
case_stop_is_success
case_fatal_status_preserved
case_stream_without_stdbuf
case_stream_error_visible
case_sigterm_multigpu_unlock
case_stream_stale
case_sigkill_stream_child
case_stream_reconnect_bounded
case_util_unavailable_releases
case_util_unavailable_not_idle
case_idle_timer_wall_clock
case_idle_timer_reconnect_gap
case_gpu_index_selected
case_gpu_uuid_selected
case_gpu_unknown
case_log_format
case_cli_help
case_cli_version
case_cli_dry_run
case_cli_dry_run_invalid
case_cli_print_config
case_cli_print_config_invalid
case_cli_unknown_argument
case_cli_positional_argument
case_cli_no_args_starts
case_state_dir_created
case_state_fresh_run_untouched
case_state_stale_marker_only_that_gpu
case_startup_unlock_retried_on_activity
case_unlock_cli_marked_only
case_unlock_cli_failure_keeps_marker
case_unlock_after_sigkill
case_keep_clocks_on_stop
case_keep_clocks_on_unlock
case_unlock_help
case_cooldown_suppresses_then_allows
case_second_instance_exits_3
case_flock_missing_still_starts
case_no_tempfile_on_exit1
case_no_tempfile_on_exit3

# --- no leaked stream children --------------------------------------------
# The daemon kills its utilization-stream child on the way out (issue #7), and
# the suite reaps the daemon's process group. This check proves it: a leftover
# fake would keep polling for the rest of the session.
reap_case_processes
if command -v pgrep >/dev/null 2>&1; then
  leftover=$(pgrep -f -- "$FAKE" 2>/dev/null || true)
  if [ -z "$leftover" ]; then
    pass "the suite leaves no fake nvidia-smi process behind"
  else
    fail "the suite leaves no fake nvidia-smi process behind" \
      "still running: $(printf '%s' "$leftover" | tr '\n' ' ')"
    for p in $leftover; do kill -KILL "$p" 2>/dev/null || true; done
  fi
fi

if [ "$FAIL" -eq 0 ]; then
  printf '\nsummary: %d checks passed, 0 failed\n' "$PASS"
  exit 0
fi
printf '\nsummary: %d checks passed, %d failed\n' "$PASS" "$FAIL"
printf 'failed:\n'
for name in "${FAILED[@]}"; do printf '  - %s\n' "$name"; done
exit 1
