#!/usr/bin/env bash
# Tests for nvidia-idle-clockctl (#59). No GPU, no root, no systemd.
#
#   bash tests/ctl/run.sh        # exit 0 = pass, 1 = at least one failure
#
# nvidia-smi is tests/fake-nvidia-smi and systemctl is tests/ctl/fake-systemctl
# (put first on PATH), so nothing here reaches a GPU or a service manager.
# The configuration directory is a per-case temporary directory.
#
#   * --apply needs root: those cases run in a bubblewrap user namespace as
#     uid 0 and are skipped when bwrap cannot create one.
#   * The interactive editor needs a terminal: those cases run under
#     script(1), which gives the tool a pty, and are skipped without it.
#   * JSON documents are parsed with python3; without it the JSON assertions
#     are skipped.
set -uo pipefail
# The tool refuses group/world-writable configuration files, so the files the
# cases create must not inherit a permissive umask.
umask 022

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd -- "$HERE/../.." && pwd)
CTL="$REPO/nvidia-idle-clockctl"
FAKE_NVSMI="$REPO/tests/fake-nvidia-smi"
FAKE_SYSTEMCTL="$HERE/fake-systemctl"
BASH_BIN="${BASH:-/bin/bash}"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/nidc-ctl-test.XXXXXX")
suite_cleanup() {
  if [ "${NIDC_KEEP:-0}" = "1" ]; then printf 'kept: %s\n' "$WORK"; return; fi
  rm -rf -- "$WORK"
}
trap suite_cleanup EXIT

PASS=0
FAIL=0
SKIP=0
FAILED=()
pass() { PASS=$(( PASS + 1 )); printf 'ok   %s\n' "$1"; }
fail() { FAIL=$(( FAIL + 1 )); FAILED+=("$1"); printf 'FAIL %s: %s\n' "$1" "$2"; }
skip() { SKIP=$(( SKIP + 1 )); printf 'skip %s (%s)\n' "$1" "$2"; }

assert_rc() { if [ "$RC" -eq "$1" ]; then pass "$2"; else fail "$2" "expected rc $1, got $RC; stderr: $(head -c 400 "$ERR")"; fi; }
assert_eq() { if [ "$1" = "$2" ]; then pass "$3"; else fail "$3" "expected [$1], got [$2]"; fi; }
assert_has() { if grep -qF -- "$2" "$1" 2>/dev/null; then pass "$3"; else fail "$3" "no line matching [$2] in $(basename "$1")"; fi; }
assert_lacks() { if grep -qF -- "$2" "$1" 2>/dev/null; then fail "$3" "unexpected [$2] in $(basename "$1")"; else pass "$3"; fi; }
assert_exists() { if [ -e "$1" ]; then pass "$2"; else fail "$2" "$1 does not exist"; fi; }
assert_gone() { if [ -e "$1" ]; then fail "$2" "$1 exists"; else pass "$2"; fi; }

HAVE_PY=0
if command -v python3 >/dev/null 2>&1; then HAVE_PY=1; fi

# jget FILE PATH: value at a dotted path (list indices are numbers); strings
# print bare, everything else as JSON. Prints <invalid-json> on a parse error.
jget() {
  python3 -I - "$1" "$2" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    print("<invalid-json>")
    sys.exit(0)
for p in [x for x in sys.argv[2].split(".") if x]:
    if isinstance(d, list):
        d = d[int(p)] if int(p) < len(d) else None
    elif isinstance(d, dict):
        d = d.get(p)
    else:
        d = None
print(d if isinstance(d, str) else json.dumps(d))
PY
}
assert_json() { # name file path expected
  if [ "$HAVE_PY" -ne 1 ]; then skip "$1" "python3 not available"; return; fi
  assert_eq "$4" "$(jget "$2" "$3")" "$1"
}
assert_json_valid() { # name file
  if [ "$HAVE_PY" -ne 1 ]; then skip "$1" "python3 not available"; return; fi
  if python3 -I -c 'import json,sys; json.load(open(sys.argv[1]))' "$2" 2>/dev/null; then
    pass "$1"
  else
    fail "$1" "not a JSON document: $(head -c 300 "$2")"
  fi
}

BWRAP_OK=0
if command -v bwrap >/dev/null 2>&1 \
   && bwrap --ro-bind / / --dev /dev --uid 0 --gid 0 /bin/sh -c 'exit 0' >/dev/null 2>&1; then
  BWRAP_OK=1
fi
SCRIPT_OK=0
if command -v script >/dev/null 2>&1 \
   && [ "$(script -qec 'if [ -t 0 ]; then echo tty; fi' /dev/null </dev/null 2>/dev/null | tr -d '\r')" = tty ]; then
  SCRIPT_OK=1
fi

UUID0="GPU-01234567-89ab-cdef-0123-456789abcd00"
UUID1="GPU-01234567-89ab-cdef-0123-456789abcd01"

# --- per-case environment ------------------------------------------------------
new_case() { # name
  C="$WORK/$1"
  mkdir -p "$C/state" "$C/sd" "$C/shim" "$C/tmp"
  mkdir -m 0755 "$C/etc"
  ln -s "$FAKE_SYSTEMCTL" "$C/shim/systemctl"
  OUT="$C/out"
  ERR="$C/err"
  : > "$OUT"
  : > "$ERR"
  : > "$C/state/argv.log"
  : > "$C/sd/calls.log"
  : > "$C/sd/restarts.log"
  CASE_ENV=(FAKE_GPUS="0 1" FAKE_NAMES="Tesla V100-PCIE-32GB;NVIDIA RTX 3090" FAKE_MAX_CLKS="1380 2100")
}

# The unit as install.sh leaves it: template Environment=, EnvironmentFile=,
# running.
install_unit() { # instance [Environment= value] [active]
  local u="$C/sd/units/nvidia-idle-clock@$1.service"
  mkdir -p "$u"
  printf '%s\n' "${2:-GPU=$1 IDLE_CAP=135 IDLE_SECONDS=30}" > "$u/env"
  printf '%s\n' "$C/etc/instance-$1.env" > "$u/envfiles"
  printf '%s\n' "${3:-active}" > "$u/active"
  if [ "${3:-active}" = active ]; then echo running > "$u/sub"; echo 500 > "$u/pid"; fi
}

restart_results() { printf '%s\n' "$*" > "$C/sd/restart-results"; }

ctl_env() {
  CTL_ENV=(PATH="$C/shim:$PATH" NVSMI="$FAKE_NVSMI" FAKE_STATE="$C/state" FAKE_SD="$C/sd"
    NIDC_CONFIG_DIR="$C/etc" TMPDIR="$C/tmp" "${CASE_ENV[@]}")
}

run_ctl() { # args... (as the calling user, stdin from /dev/null)
  ctl_env
  env "${CTL_ENV[@]}" "$BASH_BIN" "$CTL" "$@" >"$OUT" 2>"$ERR" </dev/null
  RC=$?
}

# As uid 0 in a user namespace: only $C is writable.
run_ctl_root() { # args...
  ctl_env
  env "${CTL_ENV[@]}" bwrap --ro-bind / / --dev /dev --bind "$C" "$C" --uid 0 --gid 0 \
    "$BASH_BIN" "$CTL" "$@" >"$OUT" 2>"$ERR" </dev/null
  RC=$?
}

# With a pty on stdin/stdout (script(1)); INPUT is typed line by line.
run_ctl_tty() { # root|user input args...
  local who="$1" input="$2" wrapper="$C/tty.sh" a
  shift 2
  ctl_env
  {
    printf '#!/bin/bash\nexec env'
    for a in "${CTL_ENV[@]}"; do printf ' %q' "$a"; done
    if [ "$who" = root ]; then
      printf ' bwrap --ro-bind / / --dev /dev --bind %q %q --uid 0 --gid 0' "$C" "$C"
    fi
    printf ' %q %q' "$BASH_BIN" "$CTL"
    for a in "$@"; do printf ' %q' "$a"; done
    printf '\n'
  } > "$wrapper"
  chmod +x "$wrapper"
  printf '%s' "$input" > "$C/tty.in"
  script -qec "$wrapper" /dev/null < "$C/tty.in" 2>&1 | tr -d '\r' > "$OUT"
  RC=${PIPESTATUS[0]}
  : > "$ERR"
}

restart_count() { grep -c '^restart ' "$C/sd/restarts.log" 2>/dev/null || true; }
gpu_writes() { grep -cE -- '-lgc|-rgc' "$C/state/argv.log" 2>/dev/null || true; }
unexpected_systemctl() { grep -cvE '^(show|restart) ' "$C/sd/calls.log" 2>/dev/null || true; }
etc_listing() { (cd "$C/etc" && ls -A | tr '\n' ' '); }

needs_root() { if [ "$BWRAP_OK" -ne 1 ]; then skip "$1" "bwrap user namespace not available"; return 1; fi; }
needs_tty() { if [ "$SCRIPT_OK" -ne 1 ]; then skip "$1" "script(1) cannot allocate a pty"; return 1; fi; }

# =============================================================================
printf '== command line ==\n'
new_case cli
run_ctl --help
assert_rc 0 "--help exits 0"
assert_has "$OUT" "config set" "--help documents config set"
assert_has "$OUT" "--json" "--help documents --json"
assert_has "$OUT" "exit status" "--help documents the exit codes"
run_ctl --version
assert_rc 0 "--version exits 0"
assert_has "$OUT" "nvidia-idle-clockctl 0.2.4" "--version prints the version"
run_ctl
assert_rc 2 "no command exits 2"
run_ctl frobnicate
assert_rc 2 "unknown command exits 2"
run_ctl config show
assert_rc 2 "show without a target exits 2"
run_ctl config set --gpu 0 --idle-cap 200
assert_rc 2 "set without --dry-run/--apply exits 2"
run_ctl config set --gpu 0 --dry-run --apply
assert_rc 2 "--dry-run with --apply exits 2"
run_ctl config set --gpu 0 --idle-cap 1 --idle-cap 2 --dry-run
assert_rc 2 "a setting given twice exits 2"
run_ctl config set --gpu 0 --idle-cap 200 --unset idle-cap --dry-run
assert_rc 2 "a setting both set and unset exits 2"
run_ctl config set --gpu 0 --unset NVSMI --dry-run
assert_rc 2 "--unset of an unmanaged variable exits 2"
run_ctl config set --gpu 0 --nvsmi /tmp/evil --dry-run
assert_rc 2 "an arbitrary variable cannot be set"
run_ctl config set --gpu 0 --idle-cap= --dry-run
assert_rc 2 "an empty value exits 2"
run_ctl config set --gpu 0 --bogus 1 --dry-run --json
assert_rc 2 "unknown option with --json exits 2"
assert_json_valid "a usage error with --json is still JSON" "$OUT"
assert_json "the usage error is typed" "$OUT" errors.0.code usage
assert_has "$ERR" "unknown argument" "the usage error is on stderr too"
assert_eq 0 "$(gpu_writes)" "the command line checks never touch a GPU"
assert_eq "" "$(etc_listing)" "the command line checks write nothing"

printf '\n== no terminal, no prompt ==\n'
new_case notty
install_unit 0
run_ctl config
assert_rc 2 "config without a terminal exits 2"
assert_has "$ERR" "needs a terminal" "the reason is explained"
assert_has "$ERR" "config set" "the non-interactive commands are named"
assert_lacks "$OUT" "Select a GPU" "nothing is prompted"
ctl_env
printf '1\n60\n' | env "${CTL_ENV[@]}" "$BASH_BIN" "$CTL" config --interactive >"$OUT" 2>"$ERR"
RC=$?
assert_rc 2 "config --interactive from a pipe exits 2"
assert_lacks "$OUT" "Select a GPU" "a pipe is never prompted"
assert_eq "" "$(etc_listing)" "a refused interactive run writes nothing"

printf '\n== gpus ==\n'
new_case gpus
run_ctl gpus --json
assert_rc 0 "gpus --json exits 0"
assert_json_valid "gpus --json is JSON" "$OUT"
assert_json "the first GPU is listed" "$OUT" gpus.0.uuid "$UUID0"
assert_json "mixed GPU names are reported" "$OUT" gpus.1.name "NVIDIA RTX 3090"
assert_json "an unbound GPU has no instance" "$OUT" gpus.1.bound_instance null
printf 'GPU=%s\n' "$UUID1" > "$C/etc/instance-3.env"
run_ctl gpus --json
assert_json "a binding file names the instance" "$OUT" gpus.1.bound_instance 3
run_ctl gpus
assert_has "$OUT" "nvidia-idle-clock@3.service" "the table shows the bound unit"

printf '\n== config show ==\n'
new_case show
install_unit 0
run_ctl config show --gpu 0 --json
assert_rc 0 "show exits 0"
assert_json_valid "show --json is JSON" "$OUT"
assert_json "show reports the unit" "$OUT" unit.name "nvidia-idle-clock@0.service"
assert_json "show reports that the unit reads the file" "$OUT" unit.reads_config_file true
assert_json "a unit value is attributed to the unit" "$OUT" settings.idle_cap.source unit
assert_json "an unset value is the daemon default" "$OUT" settings.sample_ms.source default
assert_json "the default value is the daemon's" "$OUT" settings.sample_ms.value 200
assert_json "the GPU's max clock is reported" "$OUT" gpu.max_graphics_clock_mhz 1380
assert_json "the binding comes from the unit" "$OUT" unit.binding.source unit
assert_eq 0 "$(gpu_writes)" "show never locks or unlocks a GPU"
assert_eq 0 "$(restart_count)" "show restarts nothing"
assert_eq 0 "$(unexpected_systemctl)" "show only queries systemd"
assert_eq "" "$(etc_listing)" "show writes nothing"
CASE_ENV+=(IDLE_CAP=999 IDLE_SECONDS=5 GPU=1)
run_ctl config show --gpu 0 --json
assert_json "the caller's environment does not leak into show" "$OUT" settings.idle_seconds.value 30
assert_json "the caller's GPU= does not leak into show" "$OUT" gpu.index 0
new_case show_file
install_unit 0 "GPU=0 IDLE_CAP=135 IDLE_SECONDS=120"
printf 'GPU=%s\nIDLE_SECONDS=60\n' "$UUID0" > "$C/etc/instance-0.env"
run_ctl config show --gpu 0 --json
assert_rc 0 "show with a configuration file exits 0"
assert_json "the file overrides the drop-in value" "$OUT" settings.idle_seconds.value 60
assert_json "the file is named as the source" "$OUT" settings.idle_seconds.source config_file
assert_json "the binding comes from the file" "$OUT" unit.binding.source config_file
run_ctl config show --gpu 0
assert_has "$OUT" "IDLE_SECONDS       60      config_file" "the table shows the source"
new_case show_invalid
install_unit 0 "GPU=0 IDLE_CAP=abc"
run_ctl config show --gpu 0 --json
assert_rc 3 "an invalid current configuration exits 3"
assert_json "the validation failure is reported" "$OUT" validation.ok false
assert_json "the offending key is named" "$OUT" validation.errors.0.key idle_cap

printf '\n== config set --dry-run ==\n'
new_case dry
install_unit 0
run_ctl config set --gpu 0 --idle-seconds 60 --dry-run --json
assert_rc 0 "a valid dry run exits 0"
assert_json_valid "set --json is JSON" "$OUT"
assert_json "the mode is reported" "$OUT" mode dry_run
assert_json "the binding change is listed first" "$OUT" changes.0.key gpu
assert_json "the setting change is listed" "$OUT" changes.1.key idle_seconds
assert_json "the change shows the old value" "$OUT" changes.1.from 30
assert_json "the change shows the new value" "$OUT" changes.1.to 60
assert_json "validation succeeded" "$OUT" validation.ok true
assert_json "nothing was applied" "$OUT" apply null
assert_eq "" "$(etc_listing)" "a dry run writes nothing"
assert_eq 0 "$(restart_count)" "a dry run restarts nothing"
assert_eq 0 "$(gpu_writes)" "a dry run never touches a GPU"
run_ctl config set --gpu 0 --idle-cap 1500 --dry-run --json
assert_rc 3 "a cap above clocks.max.gr exits 3"
assert_json "the error is typed" "$OUT" errors.0.code invalid_value
assert_json "the error names the key" "$OUT" errors.0.key idle_cap
assert_has "$ERR" "exceeds clocks.max.gr (1380)" "the daemon's reason is on stderr"
run_ctl config set --gpu 0 --min-clk 300 --idle-cap 200 --dry-run --json
assert_rc 3 "MIN_CLK above IDLE_CAP exits 3"
assert_json "the range error names MIN_CLK" "$OUT" errors.0.key min_clk
run_ctl config set --gpu 0 --skip-if-low 2 --dry-run
assert_rc 3 "SKIP_IF_LOW=2 exits 3"
run_ctl config set --gpu 0 --idle-seconds 30s --dry-run
assert_rc 3 "a unit suffix exits 3"
run_ctl config set --gpu 0 --util-threshold '10%' --dry-run
assert_rc 3 "a percent sign exits 3"
assert_eq "" "$(etc_listing)" "invalid values write nothing"
assert_eq 0 "$(gpu_writes)" "invalid values never touch a GPU"

printf '\n== mixed GPUs ==\n'
new_case mixed
install_unit 0
install_unit 1
run_ctl config set --gpu 1 --idle-cap 1500 --dry-run --json
assert_rc 0 "1500 MHz is valid on the 2100 MHz GPU"
assert_json "the other GPU's limit is used" "$OUT" gpu.max_graphics_clock_mhz 2100
run_ctl config set --gpu 0 --idle-cap 1500 --dry-run
assert_rc 3 "1500 MHz is refused on the 1380 MHz GPU"
run_ctl config set --gpu "$UUID1" --idle-cap 200 --dry-run --json
assert_rc 0 "a UUID selects a GPU"
assert_json "the UUID resolves to its index" "$OUT" gpu.index 1
assert_json "the UUID's instance is used" "$OUT" unit.name "nvidia-idle-clock@1.service"
run_ctl config set --gpu 7 --idle-cap 200 --dry-run --json
assert_rc 3 "a missing GPU exits 3"
assert_json "a missing GPU is typed" "$OUT" errors.0.code gpu_not_found
run_ctl config set --gpu 0,1 --idle-cap 200 --dry-run --json
assert_rc 3 "a GPU list exits 3"
assert_json "a GPU list is unsupported" "$OUT" errors.0.code gpu_unsupported
run_ctl config set --gpu MIG-11111111-2222-3333-4444-555555555555 --idle-cap 200 --dry-run
assert_rc 3 "a MIG device exits 3"

printf '\n== GPU identity ==\n'
new_case reorder
install_unit 0
install_unit 1
printf 'GPU=%s\nIDLE_SECONDS=60\n' "$UUID0" > "$C/etc/instance-0.env"
cp -p "$C/etc/instance-0.env" "$C/instance-0.before"
# The cards swapped places: index 0 is now the card that used to be 1.
CASE_ENV+=(FAKE_UUIDS="$UUID1 $UUID0")
run_ctl config show --gpu 0 --json
assert_rc 3 "a reordered index is refused"
assert_json "the refusal is an identity mismatch" "$OUT" errors.0.code gpu_identity_mismatch
run_ctl config show --gpu "$UUID0" --json
assert_rc 0 "the UUID still finds its instance"
assert_json "the bound instance is used" "$OUT" unit.instance 0
assert_json "the card is found at its new index" "$OUT" gpu.index 1
assert_json "the stored setting follows the card" "$OUT" settings.idle_seconds.value 60
if needs_root "set on a reordered index is refused"; then
  run_ctl_root config set --gpu 0 --idle-seconds 90 --apply --json
  assert_rc 3 "set on a reordered index is refused"
  if cmp -s "$C/instance-0.before" "$C/etc/instance-0.env"; then
    pass "the refused set leaves the file alone"
  else
    fail "the refused set leaves the file alone" "file changed"
  fi
  assert_eq 0 "$(restart_count)" "the refused set restarts nothing"
fi
new_case dropin_uuid
# A drop-in already pins the instance to a UUID (the z170 guard setup).
install_unit 0 "GPU=$UUID0 IDLE_CAP=135"
CASE_ENV+=(FAKE_UUIDS="$UUID1 $UUID0")
run_ctl config show --gpu 0 --json
assert_rc 3 "a drop-in UUID binding is honoured"
assert_json "the drop-in binding is reported" "$OUT" errors.0.code gpu_identity_mismatch
run_ctl config show --instance 0 --json
assert_rc 0 "--instance follows the drop-in binding"
assert_json "the bound card is shown" "$OUT" gpu.uuid "$UUID0"
new_case absent
install_unit 0
printf 'GPU=GPU-deadbeef-0000-0000-0000-000000000000\n' > "$C/etc/instance-0.env"
run_ctl config show --instance 0 --json
assert_rc 3 "a binding to a missing card exits 3"
assert_json "the missing card is reported" "$OUT" errors.0.code gpu_not_found
run_ctl config set --gpu 0 --idle-seconds 60 --dry-run --json
assert_rc 3 "another card cannot take over a missing card's instance"
assert_json "the takeover is an identity mismatch" "$OUT" errors.0.code gpu_identity_mismatch
new_case duplicate
printf 'GPU=%s\n' "$UUID0" > "$C/etc/instance-0.env"
printf 'GPU=%s\n' "$UUID0" > "$C/etc/instance-5.env"
run_ctl config show --gpu 0 --json
assert_rc 3 "two instances bound to one card exit 3"
assert_json "the conflict is typed" "$OUT" errors.0.code binding_conflict

printf '\n== configuration file safety ==\n'
new_case unsafe
install_unit 0
printf 'GPU=%s\nNVSMI=/tmp/evil\n' "$UUID0" > "$C/etc/instance-0.env"
run_ctl config show --gpu 0 --json
assert_rc 3 "an unmanaged key in the file exits 3"
assert_json "the file is reported invalid" "$OUT" errors.0.code config_file_invalid
printf 'GPU=%s\nIDLE_CAP=$(id)\n' "$UUID0" > "$C/etc/instance-0.env"
run_ctl config show --gpu 0
assert_rc 3 "a non-numeric file value exits 3"
printf 'GPU=%s\nIDLE_CAP=200\n' "$UUID0" > "$C/etc/instance-0.env"
chmod 0666 "$C/etc/instance-0.env"
run_ctl config show --gpu 0 --json
assert_rc 3 "a world-writable file exits 3"
assert_json "the file is reported insecure" "$OUT" errors.0.code config_file_insecure
assert_eq 1 "$(grep -c 'instance-0.env' "$ERR")" "the target's unusable file is reported once"
chmod 0644 "$C/etc/instance-0.env"
chmod 0777 "$C/etc"
run_ctl config show --gpu 0 --json
assert_rc 3 "a world-writable directory exits 3"
chmod 0755 "$C/etc"
printf 'GPU=%s\nNVSMI=/tmp/evil\n' "$UUID1" > "$C/etc/instance-1.env"
run_ctl config show --gpu 0 --json
assert_rc 0 "another instance's unusable file does not block this one"
assert_json "another instance's unusable file is a warning" "$OUT" warnings.0 \
  "$C/etc/instance-1.env line 2 sets NVSMI, which nvidia-idle-clockctl does not manage (allowed: GPU IDLE_SECONDS IDLE_CAP MIN_CLK SAMPLE_MS UTIL_THRESHOLD COOLDOWN_SECONDS REASSERT_SECONDS SKIP_IF_LOW); its binding is ignored"

printf '\n== config set --apply ==\n'
new_case apply_user
install_unit 0
run_ctl config set --gpu 0 --idle-seconds 60 --apply --json
assert_rc 4 "--apply without root exits 4"
assert_json "the refusal is typed" "$OUT" errors.0.code permission_denied
assert_eq "" "$(etc_listing)" "a refused apply writes nothing"
assert_eq 0 "$(restart_count)" "a refused apply restarts nothing"

if needs_root "--apply as root"; then
  new_case apply_ok
  install_unit 0
  install_unit 1
  run_ctl_root config set --gpu 0 --idle-seconds 60 --apply --json
  assert_rc 0 "--apply exits 0"
  assert_json_valid "apply --json is JSON" "$OUT"
  assert_json "the unit was restarted" "$OUT" apply.restart restarted
  assert_json "the file was written" "$OUT" apply.config_written true
  assert_json "no rollback was needed" "$OUT" rollback null
  assert_exists "$C/etc/instance-0.env" "the configuration file exists"
  assert_eq 644 "$(stat -c %a "$C/etc/instance-0.env")" "the file is 0644"
  assert_eq "GPU=$UUID0|IDLE_SECONDS=60" "$(grep -v '^#' "$C/etc/instance-0.env" | paste -sd'|')" \
    "the file binds the UUID and holds only the change"
  assert_eq 1 "$(restart_count)" "exactly one restart"
  assert_has "$C/sd/restarts.log" "restart nvidia-idle-clock@0.service result=ok config=GPU=$UUID0|IDLE_SECONDS=60" \
    "the selected unit restarted with the new file"
  assert_lacks "$C/sd/restarts.log" "nvidia-idle-clock@1.service" "the other instance is untouched"
  assert_eq 0 "$(unexpected_systemctl)" "apply only shows and restarts"
  assert_eq "instance-0.env .lock" "$(etc_listing | sed 's/ $//' | tr ' ' '\n' | sort -r | paste -sd' ')" \
    "no temporary file is left behind"
  assert_eq 0 "$(gpu_writes)" "apply never locks or unlocks a GPU itself"
  run_ctl_root config set --gpu 0 --idle-seconds 60 --apply --json
  assert_rc 0 "re-applying the same settings exits 0"
  assert_json "an unchanged file is not rewritten" "$OUT" apply.restart unchanged
  assert_eq 1 "$(restart_count)" "an unchanged file restarts nothing"
  run_ctl_root config set --gpu 0 --idle-cap 200 --apply --json
  run_ctl_root config set --gpu 0 --unset idle-seconds --apply --json
  assert_rc 0 "--unset exits 0"
  assert_eq "GPU=$UUID0|IDLE_CAP=200" "$(grep -v '^#' "$C/etc/instance-0.env" | paste -sd'|')" \
    "--unset drops only that key"
  run_ctl_root config show --gpu 0 --json
  assert_json "the unset key falls back to the unit" "$OUT" settings.idle_seconds.source unit

  new_case apply_inactive
  install_unit 0 "GPU=0" inactive
  run_ctl_root config set --gpu 0 --idle-cap 200 --apply --json
  assert_rc 0 "apply to a stopped unit exits 0"
  assert_json "a stopped unit is not started" "$OUT" apply.restart not_running
  assert_eq 0 "$(restart_count)" "a stopped unit is not restarted"
  assert_exists "$C/etc/instance-0.env" "the file is written for the next start"

  new_case apply_invalid
  install_unit 0
  run_ctl_root config set --gpu 0 --idle-cap 99999 --apply --json
  assert_rc 3 "an invalid apply exits 3"
  assert_eq "" "$(etc_listing)" "an invalid apply writes nothing"
  assert_eq 0 "$(restart_count)" "an invalid apply restarts nothing"

  new_case apply_rollback_new
  install_unit 0
  restart_results fail ok
  run_ctl_root config set --gpu 0 --idle-seconds 60 --apply --json
  assert_rc 5 "a failed restart rolls back with exit 5"
  assert_json "the apply failure is reported" "$OUT" apply.restart failed
  assert_json "the rollback is reported" "$OUT" rollback.ok true
  assert_json "the previous state was restored" "$OUT" rollback.config_restored true
  assert_gone "$C/etc/instance-0.env" "a file that did not exist is removed again"
  assert_eq 2 "$(restart_count)" "the rollback restarted once more"
  assert_has "$C/sd/restarts.log" "result=ok config=<none>" "the rollback restart ran without the file"

  new_case apply_rollback_prev
  install_unit 0
  printf 'GPU=%s\nIDLE_SECONDS=45\n' "$UUID0" > "$C/etc/instance-0.env"
  cp -p "$C/etc/instance-0.env" "$C/before"
  restart_results crash ok
  run_ctl_root config set --gpu 0 --idle-seconds 60 --apply --json
  assert_rc 5 "a crashing restart rolls back with exit 5"
  if cmp -s "$C/before" "$C/etc/instance-0.env"; then
    pass "the previous file is restored byte for byte"
  else
    fail "the previous file is restored byte for byte" "$(cat "$C/etc/instance-0.env")"
  fi
  assert_has "$C/sd/restarts.log" "result=ok config=GPU=$UUID0|IDLE_SECONDS=45" "the rollback restarted the old settings"

  new_case apply_crash_late
  install_unit 0
  restart_results crash-late ok
  run_ctl_root config set --gpu 0 --idle-seconds 60 --settle 2 --apply --json
  assert_rc 5 "a unit that dies during --settle is rolled back"
  assert_json "the late failure is detected" "$OUT" apply.restart failed

  new_case apply_rollback_broken
  install_unit 0
  restart_results fail fail
  run_ctl_root config set --gpu 0 --idle-seconds 60 --apply --json
  assert_rc 6 "a failed rollback exits 6"
  assert_json "the failed rollback is reported" "$OUT" rollback.ok false
  assert_json "both failures are reported" "$OUT" errors.1.code rollback_failed
  assert_has "$ERR" "previous settings restored but" "the rollback failure is on stderr"

  new_case apply_old_unit
  install_unit 0
  : > "$C/sd/units/nvidia-idle-clock@0.service/envfiles"
  run_ctl_root config set --gpu 0 --idle-seconds 60 --apply --json
  assert_rc 1 "a unit without EnvironmentFile= is refused"
  assert_json "the old unit is typed" "$OUT" errors.0.code unit_unsupported
  assert_eq "" "$(etc_listing)" "an old unit gets no file"

  new_case apply_not_installed
  run_ctl_root config set --gpu 0 --idle-seconds 60 --apply --json
  assert_rc 1 "a missing unit is refused"
  assert_json "the missing unit is typed" "$OUT" errors.0.code unit_not_installed

  new_case apply_unsafe_dir
  install_unit 0
  chmod 0777 "$C/etc"
  run_ctl_root config set --gpu 0 --idle-seconds 60 --apply --json
  assert_rc 3 "a world-writable directory is refused for --apply"
  assert_eq "" "$(etc_listing)" "nothing is written into an unsafe directory"
  chmod 0755 "$C/etc"
fi

printf '\n== interactive ==\n'
if needs_tty "interactive editor"; then
  new_case tty_user
  install_unit 1
  # GPU 2 in the list, IDLE_SECONDS=60, keep the other seven, then quit.
  run_ctl_tty user $'2\n60\n\n\n\n\n\n\n\nq\n' config
  assert_rc 0 "the editor exits 0 when quit"
  assert_has "$OUT" "Select a GPU" "the editor lists the GPUs"
  assert_has "$OUT" "NVIDIA RTX 3090" "the GPU names are shown"
  assert_has "$OUT" "IDLE_SECONDS       30 (unit) -> 60 (config_file)" "the proposed change is shown"
  assert_has "$OUT" "validation: ok" "the proposal is validated"
  assert_has "$OUT" "config set --gpu $UUID1 --idle-seconds 60 --apply" "the equivalent command is shown"
  assert_has "$OUT" "not running as root" "a non-root user is told to use sudo"
  assert_eq "" "$(etc_listing)" "a non-root session writes nothing"

  new_case tty_invalid
  install_unit 0
  run_ctl_tty user $'1\n\n99999\n\n\n\n\n\n\nq\n' config
  assert_rc 3 "quitting after a failed validation exits 3"
  assert_has "$OUT" "validation failed" "the failure is shown"
  cp "$OUT" "$C/tty.out"
  run_ctl config set --gpu 0 --idle-cap 99999 --dry-run
  msg=$(sed -n 's/^nvidia-idle-clockctl: error: //p' "$ERR" | head -n 1)
  assert_has "$C/tty.out" "  $msg" "both front ends report the identical validation error"
  assert_eq "" "$(etc_listing)" "a failed interactive validation writes nothing"

  new_case tty_eof
  install_unit 0
  run_ctl_tty user $'1\n60\n' config
  assert_rc 0 "end of input aborts the editor"
  assert_eq "" "$(etc_listing)" "an aborted session writes nothing"

  if needs_root "interactive apply"; then
    new_case tty_root
    install_unit 0
    install_unit 1
    run_ctl_tty root $'1\n60\n\n\n\n\n\n\n\ny\n' config
    assert_rc 0 "the editor applies after confirmation"
    assert_has "$OUT" "Apply to nvidia-idle-clock@0.service now?" "the editor asks before applying"
    assert_has "$OUT" "applied: wrote" "the editor reports the result"
    assert_eq "GPU=$UUID0|IDLE_SECONDS=60" "$(grep -v '^#' "$C/etc/instance-0.env" 2>/dev/null | paste -sd'|')" \
      "the editor writes the same file as config set"
    assert_eq 1 "$(restart_count)" "the editor restarts the selected unit once"

    new_case tty_root_cancel
    install_unit 0
    run_ctl_tty root $'1\n60\n\n\n\n\n\n\n\nq\n' config
    assert_rc 0 "declining the confirmation exits 0"
    assert_eq "" "$(etc_listing)" "declining writes nothing"
    assert_eq 0 "$(restart_count)" "declining restarts nothing"
  fi
fi

if [ "$FAIL" -eq 0 ]; then
  printf '\nsummary: %d checks passed, 0 failed, %d skipped\n' "$PASS" "$SKIP"
  exit 0
fi
printf '\nsummary: %d checks passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIP"
printf 'failed:\n'
for name in "${FAILED[@]}"; do printf '  - %s\n' "$name"; done
exit 1
