# shellcheck shell=bash
# shellcheck disable=SC2034  # RUN, RC, PORT and RUN_LIMIT are read by the tests
# tests/run_helper.bash — shared by run_child.bats, run_egress.bats and run_relay.bats. `load test_helper`
# first. Every server is on loopback (tests/run_egress_lab.py) and every secret is made up.

# The runner may itself sit behind a proxy or in an agent session; neither may leak into these tests.
unset CLAUDECODE CLAUDE_CODE HTTPS_PROXY https_proxy HTTP_PROXY http_proxy ALL_PROXY all_proxy NO_PROXY \
  no_proxy AGENT_SECRETS_NO_EGRESS AGENT_SECRETS_EGRESS_PROXY

# A skipped test names an open finding in docs/review/run-egress-tests-2026-12-23.md. Set
# AGSEC_RUN_REVIEW_REPROS=1 to run them; each fails until its finding is fixed.
finding() { [ -n "${AGSEC_RUN_REVIEW_REPROS:-}" ] || skip "$1 is an open finding; unskip once it is fixed"; }

need_lab() {
  command -v python3 >/dev/null 2>&1 || skip "no python3"
  [ -x /usr/bin/perl ] || skip "no /usr/bin/perl"
}
lab() { python3 "$REPO_ROOT/tests/run_egress_lab.py" "$@"; }

# agent-secrets run, bounded in time. RUN is the same command for places that need words, not a function.
RUN_LIMIT=40
rn() { lab bound "$RUN_LIMIT" bash "$REPO_ROOT/bin/agent-secrets" run "$@"; }

run_store() {
  need_lab
  export LC_ALL=C
  ( setup_store )      # a subshell: sourcing lib/ here would leave its exports in what the child inherits
  T="$BATS_TEST_TMPDIR"; ALLOW="$AGENT_SECRETS_HOME/.config/secrets/egress.allow"
  RUN=(bash "$REPO_ROOT/bin/agent-secrets" run --)
}
put() { printf '%s' "$2" | agsec add "$1" >/dev/null 2>&1; }  # NAME VALUE
# `bound on` configures an allowlist, so run takes the path that outlives its child; `bound off` removes it.
bound() { case "$1" in on) printf '%s\n' "${2:-127.0.0.1}" >"$ALLOW" ;; off) rm -f "$ALLOW" ;; esac; }

# PIDs of proxies serving THIS test's allowlist. ps, not pgrep: the suite's mocks shadow pgrep.
proxies() {
  local all; all="$(ps -axo pid=,command=)"
  awk -v a="$AGENT_SECRETS_HOME" 'index($0, "egress-proxy.pl") && index($0, a) {print $1}' <<<"$all"
}

# until_ok SECS CMD… — poll until CMD succeeds; fails, naming it, after SECS.
until_ok() {
  local end=$((SECONDS + $1)); shift
  until "$@"; do
    [ "$SECONDS" -lt "$end" ] || { echo "gave up waiting for: $*"; return 1; }
    sleep 0.05
  done
}
no_proxies() { [ -z "$(proxies)" ]; }
gone() { ! kill -0 "$1" 2>/dev/null; }

# start CMD… — in the background with no fd of bats held open; the pid lands in BG.
start() { "$@" </dev/null >"$T/bg.out" 2>"$T/bg.err" 3>&- 4>&- & BG=$!; STARTED="${STARTED:-} $BG"; }
# finish PID SECS — its exit code in RC; fails if it is still running after SECS.
finish() { until_ok "$2" gone "$1" || return 1; RC=0; wait "$1" || RC=$?; }

serve() {  # NAME — a loopback HTTP server; its port lands in PORT, its requests in $T/hits
  python3 "$REPO_ROOT/tests/run_egress_lab.py" serve "$T/$1.port" "$T/hits" "$1" </dev/null >/dev/null 2>&1 3>&- 4>&- &
  STARTED="${STARTED:-} $!"
  until_ok 20 test -s "$T/$1.port" || return 1
  PORT="$(cat "$T/$1.port")"
}
# A child that fetches URLs the way an SDK does. The bound exempts loopback, where every test server is,
# so the child drops that exemption: each request then goes through the proxy or nowhere.
fetcher() {
  cat >"$T/fetch" <<SH
#!/bin/sh
unset NO_PROXY no_proxy
exec python3 '$REPO_ROOT/tests/run_egress_lab.py' get "\$1"
SH
  chmod +x "$T/fetch"
}

teardown() {
  local p
  for p in ${STARTED:-}; do kill -KILL "$p" 2>/dev/null || true; done
  if [ -n "${AGENT_SECRETS_HOME:-}" ] && [ -d "$AGENT_SECRETS_HOME" ]; then
    for p in $(proxies); do kill -KILL "-$p" 2>/dev/null || kill -KILL "$p" 2>/dev/null || true; done
    [ ! -f "${T:-/nonexistent}/kill-me" ] || while read -r p; do kill -KILL "$p" 2>/dev/null || true; done <"$T/kill-me"
    rm -rf "$AGENT_SECRETS_HOME"
  fi
}
