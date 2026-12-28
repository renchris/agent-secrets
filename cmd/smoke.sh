#!/usr/bin/env bash
# cmd/smoke.sh — weekly maintenance smoke. Run by the launchd job via `agent-secrets smoke`
# (a HIDDEN dispatcher verb — routed, but deliberately kept out of help and help --json).
# Six checks: (1) Keychain read, (2) sops decrypt self-test, (3) apiKeyHelper non-empty (skipped
# while no ANTHROPIC_API_KEY is stored and the helper is unwired), (4) wrappers executable, (5) manifest.toml rotate_by scan →
# local notification, (6) npm ignore-scripts still set. Any failure → notification. Names-only: never prints a value; every
# lib call is guarded in a subshell so an unset/absent store reports a failure, never crashes.
# Exit 0 if all pass, else 1.
set -euo pipefail
[ "$#" -eq 0 ] || { printf 'agent-secrets smoke: takes no arguments (got: %s)\n' "$1" >&2; exit 2; }
. "${AGENT_SECRETS_LIB:?AGENT_SECRETS_LIB unset — run via the launchd job or bin/agent-secrets}/common.sh"
agsec_parse_only_exit
. "$AGENT_SECRETS_LIB/store.sh"
. "$AGENT_SECRETS_LIB/keychain.sh"

fail=0

notify() {  # title message — names-only; no values ever transit here
  # Text travels as argv, never spliced into the script, so a quote in a name cannot end the string.
  # No `--`: osascript does not document it, so it could arrive as item 1. stdin is closed because
  # the rotate_by scan below calls this inside a loop that reads the manifest on stdin.
  osascript -e 'on run argv' -e 'display notification (item 2 of argv) with title (item 1 of argv)' \
    -e 'end run' "$1" "$2" </dev/null >/dev/null 2>&1 || true
  agsec_warn "$1: $2"
}
# Guarded value capture (contains a die-stub/absent-lib exit; value never printed).
_try() {
  local __v=$1; shift; local __o
  if __o=$("$@" 2>/dev/null); then printf -v "$__v" '%s' "$__o"; return 0
  else local __r=$?; printf -v "$__v" '%s' "$__o"; return "$__r"; fi
}
_guard() { ( "$@" ) >/dev/null 2>&1; }

# (1) Keychain prompt-free read test (exit-code only; value discarded). kc_read falls back to the key file, so
# it alone cannot tell that the Keychain copy is gone. File custody works, so that is a ⚠ here as in doctor.
if [ "$(kc_status)" = primary ]; then agsec_ok "keychain read"
elif [ -s "$(agsec_age_key_file)" ] && _guard kc_read; then
  agsec_attn "keychain read: file only (the key is in its file, not in the Keychain; run: agent-secrets setup --keychain)"
else agsec_bad "keychain read"; notify "agent-secrets smoke" "Keychain read failed"; fail=1; fi

# (2) sops decrypt self-test — --extract one entry, checked non-empty, never printed
v=""
if _try v store_extract "$AGENT_SECRETS_CANARY_NAME" && [ -n "$v" ]; then agsec_ok "sops decrypt"
else agsec_bad "sops decrypt"; notify "agent-secrets smoke" "sops decrypt self-test failed"; fail=1; fi
v=""

# (3) apiKeyHelper returns non-empty (never printed). With no ANTHROPIC_API_KEY stored the helper has
# nothing to print and is left unwired on purpose (cmd/doctor.sh check_injection), so that designed state
# is skipped, not alerted on every week. store_has rc 2 (undecryptable) still runs the check: (2) failed.
# A settings.json still wired to our helper with no key stored is doctor's core ✗ (Claude Code auth fails):
# that state alerts, never skips.
akh="$(agsec_bin_dir)/apiKeyHelper"; out=""; key_rc=0; wired=""
_guard store_has ANTHROPIC_API_KEY || key_rc=$?
sj="$(agsec_home)/.claude/settings.json"
if [ "$key_rc" = 1 ] && agsec_have jq && [ -f "$sj" ] \
   && [ "$(jq -r '.apiKeyHelper // empty' "$sj" 2>/dev/null || true)" = "$akh" ]; then wired=1; fi
if [ -n "$wired" ]; then
  agsec_bad "apiKeyHelper (wired but no ANTHROPIC_API_KEY stored)"
  notify "agent-secrets smoke" "apiKeyHelper wired but no ANTHROPIC_API_KEY stored — Claude Code auth will fail"; fail=1
elif [ -x "$akh" ] && [ "$key_rc" = 1 ]; then agsec_ok "apiKeyHelper (skipped: no ANTHROPIC_API_KEY stored)"
elif [ -x "$akh" ] && _try out "$akh" && [ -n "$out" ]; then agsec_ok "apiKeyHelper"
else agsec_bad "apiKeyHelper"; notify "agent-secrets smoke" "apiKeyHelper empty/missing"; fail=1; fi
out=""

# (4) wrappers exist and are executable
for w in claude-agent cursor-agent; do
  if [ -x "$(agsec_bin_dir)/$w" ]; then agsec_ok "wrapper $w"
  else agsec_bad "wrapper $w"; notify "agent-secrets smoke" "wrapper $w missing/not executable"; fail=1; fi
done

# (5) manifest.toml rotate_by scan → notification for anything within 14 days
mf="$(agsec_manifest_toml)"
if [ -f "$mf" ]; then
  today=$(date +%s); name=""
  while IFS= read -r line; do
    case "$line" in
      # -n…p: a line the pattern does not match yields "" (skipped below), never the raw line.
      *name*=*) name=$(printf '%s' "$line" | sed -nE 's/.*=[[:space:]]*"?([^"]*)"?[[:space:]]*$/\1/p') ;;
      *rotate_by*=*)
        [ -n "$name" ] || continue
        rb=$(printf '%s' "$line" | sed -E 's/.*=[[:space:]]*"?([0-9-]+)"?.*/\1/')
        due=$(date -j -f %Y-%m-%d "$rb" +%s 2>/dev/null) || continue
        days=$(( (due - today) / 86400 ))
        if [ "$days" -lt 0 ]; then notify "agent-secrets rotation" "$name overdue by $(( -days ))d"
        elif [ "$days" -le 14 ]; then notify "agent-secrets rotation" "$name rotate_by in ${days}d"; fi ;;
    esac
  done < "$mf"
  agsec_ok "rotate_by scan"
else
  agsec_attn "rotate_by scan (no manifest)"
fi

# (6) npm ignore-scripts still set — ADVISORY only (matches doctor's non-failing `attn`): npm absent
# or ignore-scripts unset is not a smoke FAILURE, so it neither fails the weekly job nor fires a red alert.
if agsec_have npm && _try v npm config get ignore-scripts && [ "$v" = true ]; then agsec_ok "ignore-scripts"
else agsec_attn "ignore-scripts (advisory — set: npm config set ignore-scripts true)"; fi

exit "$fail"
