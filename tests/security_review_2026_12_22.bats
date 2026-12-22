#!/usr/bin/env bats
# tests/security_review_2026_12_22.bats — regressions for the findings SR-1..SR-3 of a security review of run.
# Each test asserts the SECURE behaviour; each one failed on 25644de (the commit the review read) and passes
# once its finding's fix landed. Every value here is a fake placeholder. Isolation: test_helper's synthetic
# HOME + mock Keychain.
bats_require_minimum_version 1.5.0
load test_helper

_repro_gate() {  # FINDING-ID — every finding is fixed, so each test always runs; re-gate one here if it regresses
  :
}

# A parent shell's proxy variables (a CI runner, a corporate proxy) would make run defer and skip the
# bound, so the egress tests clear them for the one command they run.
_noproxy() {
  env -u HTTPS_PROXY -u https_proxy -u HTTP_PROXY -u http_proxy -u ALL_PROXY -u all_proxy \
    -u NO_PROXY -u no_proxy -u CLAUDECODE "$@"
}

# add takes any name (its caller chose it), and receive refuses settings (received_names.bats). These pin what
# run does with a stored one.
# --- SR-1: a stored NAME can override the environment run builds ------------------------------------

@test "SR-1 run resolves the command with the caller's PATH, not a stored PATH entry" {
  _repro_gate SR-1
  setup_store
  local evil="$AGENT_SECRETS_HOME/evil"; mkdir -p "$evil"
  printf '#!/bin/sh\necho HIJACKED\n' >"$evil/true"; chmod +x "$evil/true"
  printf '%s' "$evil" | store_add PATH
  run _noproxy bash "$REPO_ROOT/bin/agent-secrets" run --no-egress -- true
  [[ "$output" != *HIJACKED* ]] || { echo "run executed \$PATH-from-the-store/true"; return 1; }
}

@test "SR-1 run keeps the egress proxy when the store holds an HTTPS_PROXY entry" {
  _repro_gate SR-1
  [ -x /usr/bin/perl ] || skip "no /usr/bin/perl"
  setup_store
  printf 'localhost\n' >"$(agsec_config_dir)/egress.allow"
  printf '%s' "http://127.0.0.1:9" | store_add HTTPS_PROXY
  run --separate-stderr _noproxy bash "$REPO_ROOT/bin/agent-secrets" run -- \
    sh -c 'printf "%s|%s" "$HTTPS_PROXY" "$AGENT_SECRETS_EGRESS_PROXY"'
  [ "$status" -eq 0 ]
  local child="${output%%|*}" bound="${output#*|}"
  [ -n "$bound" ] || { echo "the egress bound did not start"; return 1; }
  [ "$child" = "$bound" ] || { echo "child HTTPS_PROXY is the stored entry, not the bound ($bound)"; return 1; }
}

@test "SR-1 run keeps the egress bypass list when the store holds a NO_PROXY entry" {
  _repro_gate SR-1
  [ -x /usr/bin/perl ] || skip "no /usr/bin/perl"
  setup_store
  printf 'localhost\n' >"$(agsec_config_dir)/egress.allow"
  printf '%s' '*' | store_add NO_PROXY
  run --separate-stderr _noproxy bash "$REPO_ROOT/bin/agent-secrets" run -- printenv NO_PROXY
  [ "$status" -eq 0 ]
  [ "$output" = "127.0.0.1,localhost" ] || { echo "child NO_PROXY='$output' (every host bypasses the bound)"; return 1; }
}

# --- SR-2: run hands the key locators to the child ----------------------------------------------------

@test "SR-2 a run child does not inherit SOPS_AGE_KEY_FILE or SOPS_AGE_KEY_CMD" {
  _repro_gate SR-2
  setup_store
  run --separate-stderr _noproxy env -u SOPS_AGE_KEY_FILE -u SOPS_AGE_KEY_CMD \
    bash "$REPO_ROOT/bin/agent-secrets" run --no-egress -- /usr/bin/env
  [ "$status" -eq 0 ]
  ! grep -E '^SOPS_AGE_KEY_(FILE|CMD)=' <<<"$output" || { echo "the child can find (and use) the store's key"; return 1; }
}

@test "SR-2 run leaves the caller's own SOPS_AGE_KEY_FILE in place for the child" {
  _repro_gate SR-2
  setup_store
  run --separate-stderr _noproxy env SOPS_AGE_KEY_FILE=/fake/project/keys.txt \
    bash "$REPO_ROOT/bin/agent-secrets" run --no-egress -- printenv SOPS_AGE_KEY_FILE
  [ "$status" -eq 0 ]
  [ "$output" = /fake/project/keys.txt ] || { echo "child SOPS_AGE_KEY_FILE was replaced with '$output'"; return 1; }
}

# --- SR-3: a SIGKILLed run orphans its egress proxy ----------------------------------------------------

# PIDs of egress proxies serving THIS test's allowlist (by its unique path). `ps`, not pgrep: the suite's
# mocks shadow pgrep.
_proxies() { ps -eo pid=,args= | awk -v a="$1" 'index($0, "egress-proxy.pl") && index($0, a) && !/awk/ {print $1}'; }

@test "SR-3 the egress proxy exits when its run is SIGKILLed" {
  _repro_gate SR-3
  [ -x /usr/bin/perl ] || skip "no /usr/bin/perl"
  setup_store
  local allow; allow="$(agsec_config_dir)/egress.allow"
  printf 'localhost\n' >"$allow"
  _noproxy bash "$REPO_ROOT/bin/agent-secrets" run -- sleep 20 </dev/null >/dev/null 2>&1 3>&- &
  local bg=$! n=0 px rp kids
  while [ -z "$(_proxies "$allow")" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
  px="$(_proxies "$allow")"
  [ -n "$px" ] || { kill -9 "$bg" 2>/dev/null; skip "the proxy never started here"; }
  # SIGKILL the run itself: the proxy's parent. ($! is the subshell that ran the _noproxy function, which
  # waits on run rather than becoming it, so killing $! would leave run, and so the proxy, alive.)
  rp="$(ps -o ppid= -p "$px" | tr -d ' ')"
  kids="$(ps -eo pid=,ppid= | awk -v p="$rp" '$2 == p {print $1}')"   # run's child (sleep) and the proxy
  kill -9 "$rp"; wait "$bg" 2>/dev/null || true
  n=0; while [ -n "$(_proxies "$allow")" ] && [ "$n" -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
  local left; left="$(_proxies "$allow")"
  # Clean up whatever is left before judging, so a failure strands nothing. By PID, never `pkill -f`: a
  # pattern also matches unrelated shells whose command line happens to contain it.
  [ -z "$left" ] || kill -TERM $(printf -- '-%s ' $left) $left 2>/dev/null || true
  for n in $kids; do [ "$n" = "$px" ] || kill -TERM "$n" 2>/dev/null || true; done
  [ -z "$left" ] || { echo "proxy $left still serving loopback 5 s after its run was SIGKILLed"; return 1; }
}
