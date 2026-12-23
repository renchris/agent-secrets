# shellcheck shell=bash
# lib/egress.sh — process-scoped egress allowlist for `run` and the claude/cursor wrappers.
# Starts the core-Perl CONNECT allowlist proxy (lib/egress-proxy.pl) on an ephemeral loopback port and
# exports HTTPS_PROXY/HTTP_PROXY/ALL_PROXY so proxy-HONORING children (curl/git/most SDKs) can reach
# ONLY allowlisted hosts. Sourced after common.sh + store.sh.
#
# Default: OFF. With no allowlist (or an all-comment one) `run` behaves exactly as before — no bound is
# invented behind the user's back. The user opts in by adding hosts to $(agsec_config_dir)/egress.allow.
# HONEST CEILING: a bound for proxy-honoring clients, NOT a kernel jail — a child that ignores the proxy
# env or opens a raw socket bypasses it (which is why this is paired with the in-store canary).

egress_allow_file() { printf '%s\n' "$(agsec_config_dir)/egress.allow"; }
# egress-proxy.pl is egress.sh's sibling in lib/. Resolve via AGENT_SECRETS_LIB when set (dispatcher),
# else from this file's own directory (the wrappers set only AGENT_SECRETS_ROOT).
egress_proxy_script() {
  local lib="${AGENT_SECRETS_LIB:-}"
  [ -n "$lib" ] || lib="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
  printf '%s\n' "$lib/egress-proxy.pl"
}

# off = no allowlist, or one without a rule; on = at least one real rule (non-blank, non-comment);
# unreadable = something is there but its rules cannot be read (mode, a dangling link, a directory). That is
# not "no allowlist": the user asked for a bound, so the caller must not go on without one.
egress_state() {
  local f rc=0; f="$(egress_allow_file)"
  if [ ! -e "$f" ] && [ ! -L "$f" ]; then echo off; return 0; fi
  if [ ! -f "$f" ] || [ ! -r "$f" ]; then echo unreadable; return 0; fi
  grep -qE '^[[:space:]]*[^[:space:]#]' "$f" 2>/dev/null || rc=$?
  case "$rc" in 0) echo on ;; 1) echo off ;; *) echo unreadable ;; esac
}
# Only the documented 1 opts out; any other value leaves the bound on.
egress_opted_out() { [ "${AGENT_SECRETS_NO_EGRESS:-}" = 1 ]; }
egress_enabled() { [ "$(egress_state)" = on ]; }

# Split the rules as the proxy reads them (comment and outer spaces dropped) into those that can match a
# target and those that never can: a URL, a path, an IPv6 address, a bare `*`, a byte-order mark. An unusable
# rule still switches the bound on (egress_state): leaving it out would drop the bound, not tighten it.
#   egress_rules usable    the rules, one per line
#   egress_rules unusable  "line N (RULE)", safe to print: a pasted URL can carry a password or a token, so
#                          anything before an @ or after the host is cut, and unprintable bytes become ?
egress_rules() {
  local f; f="$(egress_allow_file)"
  [ -f "$f" ] && [ -r "$f" ] || return 0
  LC_ALL=C awk -v want="$1" '
    { r = $0; sub(/#.*/, "", r); gsub(/^[ \t\r\f\v]+|[ \t\r\f\v]+$/, "", r); if (r == "") next
      port = 1; host = r
      if (match(r, /:[0-9]+$/)) { port = substr(r, RSTART + 1) + 0; host = substr(r, 1, RSTART - 1) }
      ok = host ~ /^(\*\.)?[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)*\.?$/ && port >= 1 && port <= 65535
      if (want == "usable") { if (ok) print r; next }
      if (ok) next
      sub(/^.*@/, "...@", r)
      scheme = ""; if (match(r, /^[A-Za-z]+:\/\//)) { scheme = substr(r, 1, RLENGTH); r = substr(r, RLENGTH + 1) }
      if (match(r, /[\/?=\\ \t]./)) r = substr(r, 1, RSTART) "..."
      r = scheme r; gsub(/[^ -~]/, "?", r)
      print "line " NR " (" r ")" }' "$f" 2>/dev/null || true
}

# Count of rules that can match (0 if none / no file). Names-only: rules are hostnames, never secrets.
egress_rule_count() { egress_rules usable | awk 'END { printf "%d", NR }'; }

# Start the proxy in the background. On success echoes the bound port and sets EGRESS_PROXY_PID; on any
# failure warns and returns non-zero (caller falls back to running WITHOUT the bound — honest, not fatal).
# On success sets globals EGRESS_PORT + EGRESS_PROXY_PID and returns 0; on any failure warns, clears
# both, and returns non-zero. MUST be called DIRECTLY (never via $(...)): a command-substitution subshell
# would strand EGRESS_PROXY_PID, and a later `kill $EGRESS_PROXY_PID` on an EMPTY value degenerates to
# `kill 0` — SIGTERM to the CALLER'S WHOLE PROCESS GROUP (the orchestrating shell). It echoes nothing.
egress_start() {
  EGRESS_PORT=""; EGRESS_PROXY_PID=""
  [ -x /usr/bin/perl ] || { agsec_warn "egress: /usr/bin/perl not found — running WITHOUT the allowlist"; return 1; }
  local script; script="$(egress_proxy_script)"
  [ -f "$script" ] || { agsec_warn "egress: proxy script missing ($script) — running WITHOUT the allowlist"; return 1; }
  local portfile; portfile="$(mktemp "${TMPDIR:-/tmp}/agsec-egress.XXXXXX")"
  # Daemon fd hygiene: detach stdin + close inherited fd 3 so the long-lived proxy holds none of the
  # parent's fds (a backgrounded child inheriting fd 3 also hangs bats at suite end).
  /usr/bin/perl "$script" "$portfile" "$(egress_allow_file)" </dev/null >/dev/null 2>&1 3>&- &
  EGRESS_PROXY_PID=$!
  local port="" waited=0
  while [ "$waited" -lt 30 ]; do
    port="$(cat "$portfile" 2>/dev/null || true)"
    [ -n "$port" ] && break
    kill -0 "$EGRESS_PROXY_PID" 2>/dev/null || break   # proxy died (e.g. bind failed)
    sleep 0.1; waited=$((waited + 1))
  done
  rm -f "$portfile"
  if [ -z "$port" ]; then
    agsec_warn "egress: proxy did not start — running WITHOUT the allowlist"
    [ -n "$EGRESS_PROXY_PID" ] && kill "$EGRESS_PROXY_PID" 2>/dev/null || true
    EGRESS_PROXY_PID=""; return 1
  fi
  EGRESS_PORT="$port"
}

# _egress_reap — tear down the proxy iff we hold a real PID. The proxy made itself a process-group
# leader, so `kill -TERM -PID` (negative = the whole group) sweeps its forked per-connection children
# too; fall back to the single PID. NEVER `kill 0`/`kill ""` (that SIGTERMs the CALLER'S group).
_egress_reap() {
  case "${EGRESS_PROXY_PID:-}" in
    ''|0|*[!0-9]*) return 0 ;;
  esac
  kill -TERM "-$EGRESS_PROXY_PID" 2>/dev/null || kill "$EGRESS_PROXY_PID" 2>/dev/null || true
}

# For the wrappers: refuse when CMD resolves to the wrapper itself. A `claude` link to claude-agent would
# otherwise start itself forever, decrypting the store each time. -ef follows links on both sides.
egress_refuse_self() {  # WRAPPER_FILE CMD
  local found; found="$(type -P "$2" 2>/dev/null || true)"
  if [ -n "$found" ] && [ "$found" -ef "$1" ]; then
    agsec_die "Can't run $2: $found is this wrapper ($(basename "$1")), not the program it starts. Remove that link, or put the real program first."
  fi
}

# The single entry point for `run` and the wrappers: inject secrets AND, when an allowlist is configured
# (and not opted out via AGENT_SECRETS_NO_EGRESS), route the child's HTTP(S) through the loopback bound.
# Execs (process-replace) when there is no proxy to tear down; otherwise stays alive to reap the proxy
# and forwards the child's exit code.  Usage: egress_run -- <cmd> [args...]
egress_run() {
  [ "${1:-}" = "--" ] && shift
  [ "$#" -ge 1 ] || agsec_die "egress_run: usage: egress_run -- <cmd> [args...]"
  # Before any launch, so `run` and both wrappers report a typo'd command the same way, and before a
  # proxy starts that would only have to be torn down again.
  # type -P, not command -v: that also accepts builtins, keywords and this script's own functions, none of
  # which the child's exec can start.
  type -P "$1" >/dev/null 2>&1 || agsec_fail missing_command "Can't run $1: command not found."
  local state; state="$(egress_state)"
  if egress_opted_out || [ "$state" = off ]; then
    store_exec -- "$@"                       # exec; unchanged behavior when no bound is configured / opted out
  fi
  case "${AGENT_SECRETS_NO_EGRESS:-}" in
    ''|0) : ;;
    *) agsec_warn "egress: AGENT_SECRETS_NO_EGRESS is set but not to 1 — ignoring it; the allowlist stays on" ;;
  esac
  # A pre-existing HTTPS_PROXY (e.g. a mandated corporate proxy) IS the authoritative egress bound —
  # DEFER to it. Overriding it would route the child AROUND the corporate control (and can brick the
  # agent in exactly the locked-down environment the docs point at).
  if [ -n "${HTTPS_PROXY:-}${https_proxy:-}" ]; then
    agsec_note "egress: an existing HTTPS_PROXY is set — deferring to it (agent-secrets never overrides a corporate proxy)"
    store_exec -- "$@"
  fi
  if [ "$state" = unreadable ]; then
    agsec_die "egress: $(egress_allow_file) is there but can't be read, so the allowlist can't be applied. Fix or remove that file, or skip the allowlist for one run with AGENT_SECRETS_NO_EGRESS=1."
  fi
  egress_start || store_exec -- "$@"         # start failed (warned) → honest fallback (execs; no proxy to reap)
  # Only HTTPS_PROXY is deferred to. With just one of these set, deferring would leave some of the child's
  # traffic unbounded, so the bound replaces them and says so. Names only: a proxy URL can hold a password.
  local v replaced=""
  for v in HTTP_PROXY http_proxy ALL_PROXY all_proxy; do
    [ -z "${!v:-}" ] || replaced="${replaced:+$replaced, }$v"
  done
  [ -z "$replaced" ] || agsec_warn "egress: the allowlist proxy replaces your $replaced for this run — set HTTPS_PROXY to keep your own proxy instead of the allowlist"
  export HTTPS_PROXY="http://127.0.0.1:$EGRESS_PORT" HTTP_PROXY="http://127.0.0.1:$EGRESS_PORT" ALL_PROXY="http://127.0.0.1:$EGRESS_PORT"
  export https_proxy="$HTTPS_PROXY" http_proxy="$HTTP_PROXY" all_proxy="$ALL_PROXY"
  export NO_PROXY="127.0.0.1,localhost" no_proxy="127.0.0.1,localhost"   # keep the proxy hop + local services direct
  # Mark THIS proxy as ours so a nested `agent-secrets backup` drops exactly it — never a corporate
  # loopback forwarder (Cntlm/px/ZTNA on 127.0.0.1) that just happens to be on loopback too.
  export AGENT_SECRETS_EGRESS_PROXY="$HTTPS_PROXY"
  local bad; bad="$(egress_rules unusable)"
  if [ -n "$bad" ]; then
    agsec_warn "egress: these rules in $(egress_allow_file) can never match, so they allow nothing: ${bad//$'\n'/, } — write a rule as host, host:port or *.suffix"
  fi
  agsec_note "egress allowlist active (proxy 127.0.0.1:$EGRESS_PORT; $(egress_rule_count) rule(s)) — non-allowlisted hosts refused"
  # EXIT stays the reap backstop. TERM and HUP are forwarded to the child; INT is not, because the
  # terminal already sent it to the whole foreground process group and a second INT makes TUIs like
  # claude quit. The trapped INT only stops this shell from dying under its child.
  AGSEC_CHILD_PID=""; _EGRESS_FWD_AT=""
  trap '_egress_reap' EXIT
  trap '_egress_forward TERM' TERM
  trap '_egress_forward HUP' HUP
  trap ':' INT
  store_exec_managed -- "$@"
  local pid="$AGSEC_CHILD_PID" rc=0
  # A trapped signal interrupts `wait`, so loop while the child lives. Once a signal was forwarded, poll
  # instead, so a child that ignores it is killed after 10 s rather than waited on forever.
  while kill -0 "$pid" 2>/dev/null; do
    if [ -z "$_EGRESS_FWD_AT" ]; then
      wait "$pid" 2>/dev/null || true
    elif [ $((SECONDS - _EGRESS_FWD_AT)) -ge 10 ]; then
      kill -KILL "$pid" 2>/dev/null || true
      sleep 0.1
    else
      sleep 0.1
    fi
  done
  # bash keeps a reaped child's status, so this reads its real exit code (128+n for a signal death).
  wait "$pid" 2>/dev/null || rc=$?
  _egress_reap
  exit "$rc"
}

# Before the child exists there is nothing to forward to, so the signal ends this shell (EXIT reaps).
_egress_forward() {  # SIG
  if [ -z "${AGSEC_CHILD_PID:-}" ]; then
    case "$1" in HUP) exit 129 ;; *) exit 143 ;; esac
  fi
  kill -s "$1" "$AGSEC_CHILD_PID" 2>/dev/null || true
  [ -n "${_EGRESS_FWD_AT:-}" ] || _EGRESS_FWD_AT=$SECONDS
}
