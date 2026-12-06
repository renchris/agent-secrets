# shellcheck shell=bash
# lib/restore.sh — restore flow + returning-user fast path.
# setup.sh calls these. Names-only: the age key VALUE transits stdin/ui_read_secret, never echoed.
# shellcheck source=lib/recovery.sh
declare -F recovery_set_aside_stray >/dev/null 2>&1 || . "$(dirname "${BASH_SOURCE[0]}")/recovery.sh"

# fresh | installed | partial — for setup.sh's returning-user branch (screen 1).
restore_returning_user_check() {
  if [ -f "$(agsec_store_file)" ] && [ -x "$(agsec_bin_dir)/claude-agent" ]; then
    printf 'installed\n'
  elif [ -f "$(agsec_wizard_state)" ] || [ -f "$(agsec_age_key_file)" ]; then
    printf 'partial\n'
  else
    printf 'fresh\n'
  fi
}

# The first age identity in pasted key material — a bare identity line or a whole key file with its
# comment lines, classical (AGE-SECRET-KEY-1…) or post-quantum (AGE-SECRET-KEY-PQ-1…) — CRs stripped.
# Prints nothing when there is none. The value goes to stdout for the caller's pipe only.
_restore_identity() {
  local k; k="$(cat)"; k="${k//$'\r'/}"
  printf '%s\n' "$k" | grep -m1 -oE 'AGE-SECRET-KEY-(PQ-)?1[0-9A-Z]+' || true
}

# After a VERIFIED restore, make the public keys match the store (R§4.8). The installer runs setup, which
# mints a fresh pair; a store copied in afterwards still decrypts with the restored key, but the next
# `add` re-encrypted it to that fresh pair — stranding it from the restored key AND the saved recovery
# key. age.pub is re-derived from the restored identity; recovery.pub becomes the store's one other
# recorded recipient (or is dropped); store_init then rewrites .sops.yaml to match.
_restore_repair_pubkeys() {
  local cfg pub rec mine others n
  cfg="$(agsec_config_dir)"; pub="$(agsec_age_pub_file)"; rec="$cfg/recovery.pub"
  mine="$(age-keygen -y "$(agsec_age_key_file)" 2>/dev/null)" && [ -n "$mine" ] \
    || { agsec_warn "restore: cannot derive the public key from the restored key"; return 1; }
  printf '%s\n' "$mine" | agsec_atomic_write "$pub" || { agsec_warn "restore: cannot write $pub"; return 1; }
  others="$(store_recorded_recipients | grep -vxF -- "$mine" || true)"
  n="$(printf '%s' "$others" | grep -c . || true)"
  case "$n" in
    0) rm -f "$rec" ;;
    1) printf '%s\n' "$others" | agsec_atomic_write "$rec" || { agsec_warn "restore: cannot write $rec"; return 1; } ;;
    *) rm -f "$rec"
       agsec_warn "the store lists $n recipients besides your key — recovery.pub not rebuilt; the next add encrypts to your key only" ;;
  esac
  recovery_set_aside_stray
  store_init >/dev/null
}

# Re-onboard from the saved note + restored store copy: re-establish key custody, then verify the
# existing store decrypts. Age private key: STDIN if piped (testable), else a hidden terminal read.
restore_flow() {
  agsec_secure_umask
  local key line ident
  if agsec_stdin_is_tty; then
    # Read the paste NON-canonically, line by line, until a line holds an identity. A canonical read
    # cannot take a post-quantum key file: its "# public key:" comment line is 1973 bytes, and macOS
    # discards everything past MAX_CANON (1024) on a line — the identity and Ctrl-D included — so the
    # read hung. ISIG stays on, so Ctrl-C still interrupts.
    local _stty; _stty="$(stty -g 2>/dev/null || true)"
    # A signal mid-paste must not leave the terminal without echo. The handlers live in this function so
    # they see the local _stty; EXIT is not trapped because setup.sh owns that trap.
    trap '[ -n "$_stty" ] && stty "$_stty" 2>/dev/null; printf "\n" >&2; exit 130' INT
    trap '[ -n "$_stty" ] && stty "$_stty" 2>/dev/null; printf "\n" >&2; exit 143' TERM
    trap '[ -n "$_stty" ] && stty "$_stty" 2>/dev/null; printf "\n" >&2; exit 129' HUP
    stty -echo -icanon min 1 time 0 2>/dev/null || true
    # Prompt after echo is off and the handlers are set, so nothing typed at the prompt is shown.
    ui_say "Paste your saved age private key (the AGE-SECRET-KEY-… line, or the whole key file), then press Enter:"
    key=""
    while IFS= read -r line; do
      key="$key$line"$'\n'
      case "$line" in *AGE-SECRET-KEY-*) break ;; esac
      [ -n "${line//[[:space:]]/}" ] || [ -n "${key//[[:space:]]/}" ] || break   # Enter alone: no key
    done
    unset line
    [ -n "$_stty" ] && stty "$_stty" 2>/dev/null || true
    trap - INT TERM HUP
    printf '\n' >&2
  else
    key="$(cat)"   # a bare identity line or a whole key file (comment lines + identity)
  fi
  ident="$(printf '%s' "$key" | _restore_identity)"
  unset key
  [ -n "$ident" ] || { agsec_warn "no age private key (AGE-SECRET-KEY-…) found in what was pasted — cannot restore"; return 1; }
  printf '%s\n' "$ident" | kc_add      # writes the 0600 fallback (+ best-effort Keychain)
  unset ident
  kc_write_selector                     # SOPS_AGE_KEY_CMD target
  if [ ! -f "$(agsec_store_file)" ]; then
    agsec_warn "no store file present — restore the encrypted store copy first, then re-run"
    return 1
  fi
  if store_extract "$AGENT_SECRETS_CANARY_NAME" >/dev/null 2>&1; then
    _restore_repair_pubkeys || { agsec_warn "restore decrypted the store but could not repair its public keys — run: agent-secrets doctor"; return 1; }
    agsec_receipt "restore verified — your store decrypts with the pasted key"
    return 0
  fi
  agsec_warn "restore could NOT decrypt the store — the pasted key may be wrong"
  return 1
}
