#!/usr/bin/env bats
# tests/injection_edges.bats — edge cases of just-in-time secret injection (`run`) and of where a
# secret value or the age private key may travel: never on any process's argv, never into the egress
# proxy, never into output, a log or a leftover temp file.
#
# The fake value below is a test placeholder. Every probe that looks for it runs where the value
# already is (the run child's environment, or a file) and prints only counts, so the value never
# reaches a test's argv, a grep pattern on argv, or bats' output.
load test_helper

FAKE_VALUE='fake-sentinel-v4lue-not-a-secret-0042'
NOPROXY=(env -u HTTPS_PROXY -u https_proxy -u AGENT_SECRETS_NO_EGRESS)

# Every add/list/doctor/run below is bounded (agsec_bounded, tests/test_helper.bash): a wedged call
# fails in seconds with exit 124 instead of stalling a TTY-less gate. _agin keeps the caller's stdin
# (the piped value); _ag and _agrun read none, so </dev/null makes them independent of the gate's stdin.
AGSEC_BOUND="${AGSEC_BOUND:-60}"
_agin()  { agsec_bounded "$AGSEC_BOUND" bash "$REPO_ROOT/bin/agent-secrets" "$@"; }
_ag()    { agsec_bounded "$AGSEC_BOUND" bash "$REPO_ROOT/bin/agent-secrets" "$@" </dev/null; }
_agrun() { agsec_bounded "$AGSEC_BOUND" "${NOPROXY[@]}" bash "$REPO_ROOT/bin/agent-secrets" run "$@" </dev/null; }

# Seed a store holding DEMO_TOKEN=$FAKE_VALUE, piped from a variable as AGENTS.md prescribes.
_seed() {
  setup_store
  printf '%s' "$FAKE_VALUE" | _agin add DEMO_TOKEN >/dev/null 2>&1
  printf '%s' "$FAKE_VALUE" >"$AGENT_SECRETS_HOME/fake.value"   # grep -f source: keeps it off argv
}

# Counts the child prints. Pattern matching in bash, no subprocess, so the value is never an argument.
# shellcheck disable=SC2016  # expanded by the child shell
PS_SCAN='
  all="$(ps -axww -o command=)"
  # The throwaway private key line of this test, read without a subprocess: matching the exact key
  # keeps the scan right while other suites (whose argv may name the AGE-SECRET-KEY prefix) run.
  key=""; while IFS= read -r l; do case "$l" in AGE-SECRET-KEY*) key="$l" ;; esac; done <"$SOPS_AGE_KEY_FILE"
  v=0; k=0
  case "$all" in *"$DEMO_TOKEN"*) v=1 ;; esac
  [ -n "$key" ] || k=nokey
  case "$all" in *"$key"*) [ -n "$key" ] && k=1 ;; esac
  printf "procs=%s argv_value=%s argv_key=%s\n" "$(printf "%s\n" "$all" | wc -l | tr -d " ")" "$v" "$k"'

@test "argv: while run's child lives, no process on the machine carries the value or the age key on argv" {
  _seed
  # exec path (no allowlist): sops exec-env replaces the dispatcher
  run _agrun -- bash -c "$PS_SCAN"
  [ "$status" -eq 0 ]
  [[ "$output" == *"argv_value=0 argv_key=0"* ]] || return 1
  [[ "$output" != *"procs=0 "* ]] || return 1                  # control: ps really listed processes
  # managed path (allowlist set): the dispatcher stays alive beside a perl launcher and the proxy
  [ -x /usr/bin/perl ] || skip "no /usr/bin/perl"
  printf '127.0.0.1\n' >"$(agsec_config_dir)/egress.allow"
  run _agrun -- bash -c "$PS_SCAN"
  [ "$status" -eq 0 ]
  [[ "$output" == *"egress allowlist active"* ]] || return 1
  [[ "$output" == *"argv_value=0 argv_key=0"* ]] || return 1
}

@test "argv: every sops/age/age-keygen/security/cat call in add, list, run and doctor is value- and key-free" {
  _seed
  # Recording shims ahead of the real tools (and of tests/mocks/security). Each logs its argv, then
  # execs the next binary of the same name on PATH. -ef, not =: TMPDIR ends in a slash on a Mac, so the PATH
  # entry holds a // that pwd drops, and a shim that did not know its own folder would exec itself forever.
  local shims="$AGENT_SECRETS_HOME/shims" t
  mkdir -p "$shims"
  export AGSEC_TEST_ARGV_LOG="$AGENT_SECRETS_HOME/argv.log"
  : >"$AGSEC_TEST_ARGV_LOG"
  for t in sops age age-keygen security cat; do
    # shellcheck disable=SC2016  # expanded when the shim runs
    printf '%s\n' '#!/usr/bin/env bash' \
      'me="${0##*/}"; here="$(cd "$(dirname "$0")" && pwd)"' \
      'printf "%s " "$me" "$@" >>"$AGSEC_TEST_ARGV_LOG"; printf "\n" >>"$AGSEC_TEST_ARGV_LOG"' \
      'IFS=:; for d in $PATH; do [ "$d" -ef "$here" ] && continue; [ -x "$d/$me" ] && exec "$d/$me" "$@"; done; exit 127' \
      >"$shims/$t"
    chmod +x "$shims/$t"
  done
  export PATH="$shims:$PATH"
  printf '%s' "$FAKE_VALUE" | _agin add DEMO_TOKEN_TWO >/dev/null 2>&1
  _ag list >/dev/null 2>&1
  _agrun -- true
  [ -x /usr/bin/perl ] && {
    printf '127.0.0.1\n' >"$(agsec_config_dir)/egress.allow"
    _agrun -- true 2>/dev/null
  }
  _ag doctor >/dev/null 2>&1 || true
  grep -q '^sops .*exec-env' "$AGSEC_TEST_ARGV_LOG"            # control: the shims really saw the calls
  grep -q '^sops .*encrypt' "$AGSEC_TEST_ARGV_LOG"
  if grep -qF -f "$AGENT_SECRETS_HOME/fake.value" "$AGSEC_TEST_ARGV_LOG"; then echo "value on an argv"; return 1; fi
  if grep -q 'AGE-SECRET-KEY' "$AGSEC_TEST_ARGV_LOG"; then echo "age key on an argv"; return 1; fi
}

@test "logs: add, list, run, doctor and doctor --json output carry neither the value nor the age key" {
  _seed
  local out="$AGENT_SECRETS_HOME/all.out"
  { printf '%s' "$FAKE_VALUE" | _agin add DEMO_TOKEN
    _ag list; _ag list --json
    _agrun -- true
    _ag doctor; _ag doctor --json
  } >"$out" 2>&1 || true
  grep -q 'DEMO_TOKEN' "$out"                                   # control: the names are there
  if grep -qF -f "$AGENT_SECRETS_HOME/fake.value" "$out"; then echo "value in output"; return 1; fi
  if grep -q 'AGE-SECRET-KEY' "$out"; then echo "age key in output"; return 1; fi
}

@test "temp files: add and run leave no plaintext behind in TMPDIR or the state dir" {
  _seed
  export TMPDIR="$AGENT_SECRETS_HOME/tmp"; mkdir -p "$TMPDIR"
  printf '%s' "$FAKE_VALUE" | _agin add DEMO_TOKEN_TWO >/dev/null 2>&1
  _agrun -- true
  [ -x /usr/bin/perl ] && {
    printf '127.0.0.1\n' >"$(agsec_config_dir)/egress.allow"
    _agrun -- true 2>/dev/null
  }
  local hits
  hits="$(grep -rlF -f "$AGENT_SECRETS_HOME/fake.value" "$AGENT_SECRETS_HOME" | grep -vxF "$AGENT_SECRETS_HOME/fake.value" || true)"
  [ -z "$hits" ] || { echo "plaintext value in: $hits"; return 1; }
  hits="$(grep -rl 'AGE-SECRET-KEY' "$AGENT_SECRETS_HOME" | grep -vxF "$(agsec_age_key_file)" || true)"
  [ -z "$hits" ] || { echo "age key material in: $hits"; return 1; }
}

@test "proxy env: the egress proxy (a sibling of the child) holds no injected value and no age key" {
  [ -x /usr/bin/perl ] || skip "no /usr/bin/perl"
  _seed
  printf '127.0.0.1\n' >"$(agsec_config_dir)/egress.allow"
  # The proxy starts BEFORE sops decrypts, so its environment predates the values. The child finds it
  # by the synthetic HOME in its argv and reads its environment (/proc on Linux, ps -E on macOS).
  # shellcheck disable=SC2016  # expanded by the child shell
  run _agrun -- bash -c '
    all="$(ps -axo pid=,command=)"; pid=""
    while read -r p c; do
      case "$c" in *egress-proxy.pl*"$AGENT_SECRETS_HOME"*) pid="$p"; break ;; esac
    done <<<"$all"
    [ -n "$pid" ] || { echo "proxy=missing"; exit 0; }
    if [ -r "/proc/$pid/environ" ]; then e="$(tr "\0" "\n" <"/proc/$pid/environ")"
    else e="$(ps -wwE -p "$pid" -o command=)"; fi
    c=0; v=0; k=0; n=0
    case "$e" in *AGENT_SECRETS_PLAIN=1*) c=1 ;; esac
    case "$e" in *"$DEMO_TOKEN"*) v=1 ;; esac
    case "$e" in *AGE-SECRET-KEY*) k=1 ;; esac
    case "$e" in *DEMO_TOKEN=*) n=1 ;; esac
    echo "proxy=found control=$c name=$n value=$v key=$k"'
  [ "$status" -eq 0 ]
  [[ "$output" == *"proxy=found control="[01]" name=0 value=0 key=0"* ]] || { echo "$output"; return 1; }
  # With System Integrity Protection on, macOS shows nobody the environment of its own /usr/bin/perl.
  if [[ "$output" == *"control=0"* ]]; then
    [ "$(uname)" = Darwin ] && csrutil status 2>/dev/null | grep -q 'enabled' || { echo "$output"; return 1; }
    skip "macOS hides the environment of /usr/bin/perl, so there is nothing to read here"
  fi
}

@test "scope: a grandchild inherits the value only through the run child; the caller and later runs never see it" {
  _seed
  # Inherited by a grandchild (POSIX inheritance; the bound is the run, not the tree) — length only.
  run _agrun -- sh -c 'sh -c "printenv DEMO_TOKEN" | wc -c'
  [ "$status" -eq 0 ]
  [ "$(tr -d ' ' <<<"$output")" -eq $(( ${#FAKE_VALUE} + 1 )) ]
  # Nothing flows back to the caller's environment…
  [ -z "${DEMO_TOKEN:-}" ]
  # …and a process started after the run, outside it, has no trace of it.
  run "${NOPROXY[@]}" sh -c 'printenv DEMO_TOKEN'
  [ "$status" -ne 0 ]
  # A run that clears the variable for its own grandchild (env -u) really clears it there.
  run _agrun -- env -u DEMO_TOKEN sh -c 'printenv DEMO_TOKEN'
  [ "$status" -ne 0 ]
}

@test "scope: the child gets neither the age key nor its location (SOPS_AGE_KEY_FILE / _CMD)" {
  _seed
  unset SOPS_AGE_KEY_FILE SOPS_AGE_KEY_CMD      # setup_store exports them here; a caller's own are passed on
  # shellcheck disable=SC2016  # expanded by the child shell
  run _agrun -- sh -c '
    f=0; c=0; k=0; e="$(env)"
    [ -n "${SOPS_AGE_KEY_FILE:-}" ] && f=1
    [ -n "${SOPS_AGE_KEY_CMD:-}" ] && c=1
    case "$e" in *AGE-SECRET-KEY*) k=1 ;; esac
    echo "keyfile_path=$f keycmd_path=$c key_material=$k"'
  [ "$status" -eq 0 ]
  [ "$output" = "keyfile_path=0 keycmd_path=0 key_material=0" ]
}
