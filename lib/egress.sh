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

# True iff an allowlist exists AND carries at least one real rule (non-blank, non-comment).
egress_enabled() {
  local f; f="$(egress_allow_file)"
  [ -f "$f" ] || return 1
  grep -qE '^[[:space:]]*[^[:space:]#]' "$f" 2>/dev/null
}

# Count of real rules (0 if none / no file). Names-only: rules are hostnames, never secrets.
egress_rule_count() {
  local f n; f="$(egress_allow_file)"
  [ -f "$f" ] || { printf '0'; return 0; }
  n="$(grep -cE '^[[:space:]]*[^[:space:]#]' "$f" 2>/dev/null || true)"
  printf '%s' "${n:-0}"
}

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

# The single entry point for `run` and the wrappers: inject secrets AND, when an allowlist is configured
# (and not opted out via AGENT_SECRETS_NO_EGRESS), route the child's HTTP(S) through the loopback bound.
# Execs (process-replace) when there is no proxy to tear down; otherwise stays alive to reap the proxy
# and forwards the child's exit code.  Usage: egress_run -- <cmd> [args...]
egress_run() {
  [ "${1:-}" = "--" ] && shift
  [ "$#" -ge 1 ] || agsec_die "egress_run: usage: egress_run -- <cmd> [args...]"
  # Before any launch, so `run` and both wrappers report a typo'd command the same way, and before a
  # proxy starts that would only have to be torn down again.
  command -v "$1" >/dev/null 2>&1 || agsec_fail missing_command "Can't run $1: command not found."
  if [ -n "${AGENT_SECRETS_NO_EGRESS:-}" ] || ! egress_enabled; then
    store_exec -- "$@"                       # exec; unchanged behavior when no bound is configured / opted out
  fi
  # A pre-existing HTTPS_PROXY (e.g. a mandated corporate proxy) IS the authoritative egress bound —
  # DEFER to it. Overriding it would route the child AROUND the corporate control (and can brick the
  # agent in exactly the locked-down environment the docs point at).
  if [ -n "${HTTPS_PROXY:-}${https_proxy:-}" ]; then
    agsec_note "egress: an existing HTTPS_PROXY is set — deferring to it (agent-secrets never overrides a corporate proxy)"
    store_exec -- "$@"
  fi
  egress_start || store_exec -- "$@"         # start failed (warned) → honest fallback (execs; no proxy to reap)
  export HTTPS_PROXY="http://127.0.0.1:$EGRESS_PORT" HTTP_PROXY="http://127.0.0.1:$EGRESS_PORT" ALL_PROXY="http://127.0.0.1:$EGRESS_PORT"
  export https_proxy="$HTTPS_PROXY" http_proxy="$HTTP_PROXY" all_proxy="$ALL_PROXY"
  export NO_PROXY="127.0.0.1,localhost" no_proxy="127.0.0.1,localhost"   # keep the proxy hop + local services direct
  # Mark THIS proxy as ours so a nested `agent-secrets backup` drops exactly it — never a corporate
  # loopback forwarder (Cntlm/px/ZTNA on 127.0.0.1) that just happens to be on loopback too.
  export AGENT_SECRETS_EGRESS_PROXY="$HTTPS_PROXY"
  agsec_note "egress allowlist active (proxy 127.0.0.1:$EGRESS_PORT; $(egress_rule_count) rule(s)) — non-allowlisted hosts refused"
  # EXIT stays the reap backstop. TERM and HUP are forwarded to the child; INT is not, because the
  # terminal already sent it to the whole foreground process group and a second INT makes TUIs like
  # claude quit. The trapped INT only stops this shell from dying under its child.
  AGSEC_CHILD_PID=""; _EGRESS_FWD_AT=""
  trap '_egress_reap' EXIT
  trap '_egress_forward TERM' TERM
  trap '_egress_forward HUP' HUP
  trap ':' INT
  # sops exec-env adds the store's entries AFTER this environment, so a stored no_proxy, HTTPS_PROXY or
  # AGENT_SECRETS_EGRESS_PROXY would replace the bound just exported and the child would go direct while
  # the line above still says the allowlist is active (SH-02). The child's shell checks each one after
  # injection and puts the bound's value back, naming (never printing) the entry it set aside. The values
  # are loopback URLs and host lists, not secrets, so they may sit on argv.
  local v q prelude=""
  for v in HTTPS_PROXY HTTP_PROXY ALL_PROXY https_proxy http_proxy all_proxy NO_PROXY no_proxy AGENT_SECRETS_EGRESS_PROXY; do
    q="$(_store_shquote "${!v}")"
    prelude="${prelude}[ \"\${$v-}\" = $q ] || { printf '%s\\n' 'WARN egress: the stored $v is not injected while the allowlist is active (it would bypass the bound)' >&2; $v=$q; export $v; }; "
  done
  store_exec_managed --prelude "$prelude" -- "$@"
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
