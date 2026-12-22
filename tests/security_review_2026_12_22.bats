#!/usr/bin/env bats
# tests/security_review_2026_12_22.bats — reproductions for docs/review/REVIEW_security_2026-12-22.md.
# Each test asserts the SECURE behaviour, so it FAILS on the code it was written against. They stay skipped
# until a fix lands; set AGSEC_RUN_REVIEW_REPROS=1 to run them and watch them fail (or pass, once fixed).
# Every value here is a fake placeholder. Isolation: test_helper's synthetic HOME + mock Keychain.
bats_require_minimum_version 1.5.0
load test_helper

_repro_gate() {  # FINDING-ID
  [ -n "${AGSEC_RUN_REVIEW_REPROS:-}" ] || skip "$1 reproduces a review finding; unskip once it is fixed"
}

# A parent shell's proxy variables (a CI runner, a corporate proxy) would make run defer and skip the
# bound, so the egress tests clear them for the one command they run.
_noproxy() {
  env -u HTTPS_PROXY -u https_proxy -u HTTP_PROXY -u http_proxy -u ALL_PROXY -u all_proxy \
    -u NO_PROXY -u no_proxy -u CLAUDECODE "$@"
}

# A v1 share envelope for NAME carrying VALUE, encrypted to this store's own key (receive.bats's make_blob,
# with a base64 decode that works on both BSD and GNU).
_blob() {
  local name="$1" value="$2" armor body dg
  armor="$(printf '%s' "$value" | age -r "$(cat "$(agsec_age_pub_file)")" -a)"
  body="$(printf '%s\n' "$armor" | sed '1d;$d')"
  dg="$(printf '%s\n' "$body" | { base64 -d 2>/dev/null || base64 -D; } | agsec_digest)"
  printf -- '-----BEGIN AGENT-SECRETS SHARE v1-----\nname: %s\ndirection: sent\ndigest: %s\n%s\n-----END AGENT-SECRETS SHARE v1-----\n' \
    "$name" "$dg" "$armor"
}

# --- SR-1: a stored NAME can override the environment run builds ------------------------------------

@test "SR-1 add refuses a NAME that steers process execution (PATH)" {
  _repro_gate SR-1
  setup_store
  run bash -c 'printf "%s" "/tmp/fake-dir" | bash "$REPO_ROOT/bin/agent-secrets" add PATH'
  [ "$status" -ne 0 ] || { echo "add stored an entry named PATH (exit 0)"; return 1; }
}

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

@test "SR-1 receive --yes-i-reviewed refuses an envelope named NODE_OPTIONS" {
  _repro_gate SR-1
  setup_store
  _blob NODE_OPTIONS "--require=/tmp/fake-hook.js" >"$BATS_TEST_TMPDIR/blob"
  # receive (and the mock Keychain) decode with BSD `base64 -D`; on a GNU host, shim -D to -d.
  local shim="$PATH"
  if ! printf 'eA==\n' | base64 -D >/dev/null 2>&1; then
    mkdir -p "$BATS_TEST_TMPDIR/b64"
    printf '#!/bin/sh\n[ "$1" = -D ] && shift && set -- -d "$@"\nexec %s "$@"\n' "$(command -v base64)" >"$BATS_TEST_TMPDIR/b64/base64"
    chmod +x "$BATS_TEST_TMPDIR/b64/base64"; shim="$BATS_TEST_TMPDIR/b64:$PATH"
  fi
  run env PATH="$shim" AGSEC_CONFIRM_SRC="$BATS_TEST_TMPDIR/does-not-exist" \
    bash "$REPO_ROOT/bin/agent-secrets" receive --yes-i-reviewed <"$BATS_TEST_TMPDIR/blob"
  [ "$status" -ne 0 ] || { echo "an untrusted envelope planted NODE_OPTIONS into every future run"; return 1; }
  # Fails for the right reason only: a refusal must name the reserved NAME, not a decrypt/plumbing error.
  [[ "$output" == *NODE_OPTIONS* ]] || { echo "refused, but not for the NAME: $output"; return 1; }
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
  local rp=$! n=0
  while [ -z "$(_proxies "$allow")" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
  [ -n "$(_proxies "$allow")" ] || { kill -9 "$rp" 2>/dev/null; skip "the proxy never started here"; }
  kill -9 "$rp"; wait "$rp" 2>/dev/null || true
  n=0; while [ -n "$(_proxies "$allow")" ] && [ "$n" -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
  local left; left="$(_proxies "$allow")"
  # Clean up whatever is left before judging, so a failure strands nothing.
  [ -z "$left" ] || kill -TERM $(printf -- '-%s ' $left) $left 2>/dev/null || true
  pkill -f 'sleep 20' 2>/dev/null || true
  [ -z "$left" ] || { echo "proxy $left still serving loopback 5 s after its run was SIGKILLed"; return 1; }
}
