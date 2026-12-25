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

# Every age identity in pasted key material, one per line — bare identity lines or whole key files with
# their comment lines, classical (AGE-SECRET-KEY-1…) or post-quantum (AGE-SECRET-KEY-PQ-1…) — CRs
# stripped. Prints nothing when there is none. The values go to stdout for the caller's pipe only.
_restore_identities() {
  local k; k="$(cat)"; k="${k//$'\r'/}"
  printf '%s\n' "$k" | grep -oE 'AGE-SECRET-KEY-(PQ-)?1[0-9A-Z]+' || true
}

# Of the identities on STDIN, write to KEYFILE the first one whose public key is a recipient recorded in
# the store AND that alone opens it (no Keychain, no other key source: sops would otherwise decrypt with
# whatever identity it finds and "verify" a key that opens nothing). rc 1 = none does; KEYFILE removed.
_restore_pick_key() {  # KEYFILE
  local out="$1" id pub recorded rc=1
  recorded="$(store_recorded_recipients)"
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    pub="$(printf '%s\n' "$id" | age-keygen -y 2>/dev/null | tr -d '[:space:]')" || pub=""
    if [ -z "$pub" ] || ! grep -qxF -- "$pub" <<<"$recorded"; then continue; fi
    ( umask 077; printf '%s\n' "$id" >"$out" ) || break
    if store_decrypt_with "$out" "$(agsec_store_file)" >/dev/null 2>&1; then rc=0; break; fi
  done
  unset id
  [ "$rc" -eq 0 ] || rm -f "$out"
  return "$rc"
}

# 0 iff a human at a real terminal, shown PUBKEY, says it is the recovery key they saved. Never in an agent
# session or a non-interactive run, and never from STDIN (it may hold the pasted key): the answer comes from
# ${AGSEC_CONFIRM_SRC:-/dev/tty}, which must be a terminal (agsec_src_is_tty; the bats seam as elsewhere).
_restore_confirm_recipient() {  # PUBKEY [former-primary]
  local src="${AGSEC_CONFIRM_SRC:-/dev/tty}" ans=""
  agsec_in_agent_session && return 1
  agsec_noninteractive_requested && return 1
  agsec_src_is_tty "$src" || return 1
  ui_say "The restored store is also encrypted to this public key:"
  ui_say "  $1"
  if [ "${2:-}" = former-primary ]; then
    ui_say "The store lists it first, so it should be the primary key of the Mac the store came from. Keep it only if you recognise it (that Mac's age.pub shows the same text). Every later add and backup encrypts to it."
    printf 'Keep encrypting to it? [y/N] ' >&2
  else
    ui_say "Keep it only if it is the recovery key you saved: its key file's '# public key:' line shows the same text. Every later add and backup encrypts to it."
    printf 'Keep it as your recovery key? [y/N] ' >&2
  fi
  IFS= read -r ans <"$src" 2>/dev/null || ans=""
  case "$ans" in [Yy] | [Yy][Ee][Ss]) return 0 ;; esac
  return 1
}

# After a VERIFIED restore, make the public keys match the store (R§4.8). The installer runs setup, which
# mints a fresh pair; a store copied in afterwards still decrypts with the restored key, but the next
# `add` re-encrypted it to that fresh pair — stranding it from the restored key AND the saved recovery
# key. age.pub is re-derived from the restored identity; recovery.pub becomes the store's one other
# recorded recipient (or is dropped); store_init then rewrites .sops.yaml to match.
# That recipient is never adopted on the store's word alone (SH-04): anyone who can write the copy being
# restored (the backup repo) needs only public keys to wrap it to [you, them], and every later add would
# then encrypt to them too. It is kept when it is this Mac's own recovery key, or when a human at a terminal
# confirms it after seeing it; otherwise it is dropped with a warning that names it.
_restore_repair_pubkeys() {
  local cfg pub rec mine others n cur lock c
  cfg="$(agsec_config_dir)"; pub="$(agsec_age_pub_file)"; rec="$cfg/recovery.pub"
  mine="$(age-keygen -y "$(agsec_age_key_file)" 2>/dev/null)" && [ -n "$mine" ] \
    || { agsec_warn "restore: cannot derive the public key from the restored key"; return 1; }
  others="$(store_recorded_recipients | grep -vxF -- "$mine" || true)"
  n="$(printf '%s' "$others" | grep -c . || true)"
  # A recovery key this Mac already has (recovery.pub, else recovery.key) that is one of the others.
  cur=""
  for c in "$( [ -s "$rec" ] && tr -d '[:space:]' <"$rec")" \
           "$(age-keygen -y "$cfg/recovery.key" 2>/dev/null | tr -d '[:space:]')"; do
    if [ -n "$c" ] && grep -qxF -- "$c" <<<"$others"; then cur="$c"; break; fi
  done
  # One other recipient that is not already this Mac's: asked BEFORE the lock, so a prompt never holds it.
  local adopt=""
  if [ "$n" = 1 ]; then
    local kind=""
    [ "$others" != "$(tr -d '[:space:]' <"$cfg/former-primary.pub" 2>/dev/null)" ] || kind=former-primary
    if [ -n "$cur" ] || _restore_confirm_recipient "$others" $kind; then
      adopt="$others"
    else
      agsec_warn "the store is also encrypted to $others, which is not this Mac's recovery key and was not confirmed — not kept, so the next add encrypts to your key only. If you recognise it, re-run agent-secrets setup --restore in a terminal and confirm it before any add."
    fi
  fi
  # Under the store lock, recovery.pub first and age.pub last: interrupted in between, age.pub still does
  # not derive from age.key, which every add refuses (rc 3). The other order left the restored age.pub
  # beside this Mac's unrelated recovery.pub, and the next add dropped the backup's recovery recipient.
  lock="$(_store_lock_dir)"; _store_lock "agent-secrets setup --restore"
  case "$n" in
    0) rm -f "$rec" ;;
    1) if [ -n "$adopt" ]; then
         printf '%s\n' "$adopt" | agsec_atomic_write "$rec" \
           || { agsec_unlock "$lock"; agsec_warn "restore: cannot write $rec"; return 1; }
       else
         rm -f "$rec"
       fi ;;
    *) # Keep a recovery key this Mac already has when it is one of them (recovery.pub, else recovery.key).
       if [ -n "$cur" ]; then
         printf '%s\n' "$cur" | agsec_atomic_write "$rec" \
           || { agsec_unlock "$lock"; agsec_warn "restore: cannot write $rec"; return 1; }
         agsec_warn "the store lists $n recipients besides your key; kept your recovery key, so the next add encrypts to your key and that one only"
       else
         rm -f "$rec"
         agsec_warn "the store lists $n recipients besides your key — recovery.pub not rebuilt; the next add encrypts to your key only"
       fi ;;
  esac
  printf '%s\n' "$mine" | agsec_atomic_write "$pub" || { agsec_unlock "$lock"; agsec_warn "restore: cannot write $pub"; return 1; }
  # Both public keys now match the store: from here an add may re-encrypt (store_init's canary seed below
  # is one), so the unfinished-restore marker that makes every add refuse goes now, under the lock.
  rm -f "$cfg/.restore-pending"
  agsec_unlock "$lock"
  recovery_set_aside_stray
  store_init >/dev/null
}

# Re-onboard from the saved note + restored store copy: re-establish key custody, then verify the
# existing store decrypts. Age private key: STDIN if piped (testable), else a hidden terminal read.
restore_flow() {
  agsec_secure_umask
  local key line ids cand
  if agsec_stdin_is_tty; then
    # Read the paste NON-canonically, line by line. A canonical read
    # cannot take a post-quantum key file: its "# public key:" comment line is 1973 bytes, and macOS
    # discards everything past MAX_CANON (1024) on a line — the identity and Ctrl-D included — so the
    # read hung. ISIG stays on, so Ctrl-C still interrupts.
    local _stty; _stty="$(stty -g 2>/dev/null || true)"
    # A signal mid-paste must not leave the terminal without echo. The handlers live in this function so
    # they see the local _stty; EXIT is not trapped because setup.sh owns that trap.
    trap '[ -n "$_stty" ] && stty "$_stty" 2>/dev/null; printf "\n" >&2; exit 130' INT
    trap '[ -n "$_stty" ] && stty "$_stty" 2>/dev/null; printf "\n" >&2; exit 143' TERM
    trap '[ -n "$_stty" ] && stty "$_stty" 2>/dev/null; printf "\n" >&2; exit 129' HUP
    trap '[ -n "$_stty" ] && stty "$_stty" 2>/dev/null; printf "\n" >&2; exit 131' QUIT
    trap '' TSTP    # Ctrl-Z ignored: after a stop and `fg` the terminal echoes again, and the key would show
    stty -echo -icanon min 1 time 0 2>/dev/null || true
    # Suspend characters off too (restored with the rest from $_stty): a parent that runs setup as a child
    # (the installer) does not ignore Ctrl-Z, and a stopped job resumes with echo on.
    stty susp undef 2>/dev/null || true; stty dsusp undef 2>/dev/null || true
    # Prompt after echo is off and the handlers are set, so nothing typed at the prompt is shown.
    ui_say "Paste your saved age private key (the AGE-SECRET-KEY-… line, or the whole key file), then press Enter (Ctrl-C cancels):"
    key=""
    # The read ends at a line holding a whole identity, or at an empty line once something was pasted (a
    # paste that held no key would otherwise never end). An Enter pressed BEFORE the paste is ignored:
    # ending the read there handed the paste that followed to the shell, with echo back on.
    local _whole='AGE-SECRET-KEY-(PQ-)?1[0-9A-Z]{50,}'
    while IFS= read -r line; do
      key="$key$line"$'\n'
      [[ $line =~ $_whole ]] && break
      if [ -z "${line//[[:space:]]/}" ] && [ -n "${key//[[:space:]]/}" ]; then break; fi
    done
    # Then take in whatever the paste still holds (a leading blank line, more key-file lines, a second
    # key, the closing Enter) until it has been quiet for 0.3 s. Left queued, the shell that runs after
    # setup would echo it, run it as a command and write it to its history.
    stty -icanon min 0 time 3 2>/dev/null || true
    while IFS= read -r line || [ -n "$line" ]; do key="$key$line"$'\n'; done
    unset line
    [ -n "$_stty" ] && stty "$_stty" 2>/dev/null || true
    trap - INT TERM HUP QUIT TSTP
    printf '\n' >&2
  else
    key="$(cat)"   # a bare identity line or a whole key file (comment lines + identity)
  fi
  ids="$(printf '%s' "$key" | _restore_identities)"
  unset key
  [ -n "$ids" ] || { agsec_warn "no age private key (AGE-SECRET-KEY-…) found in what was pasted — cannot restore"; return 1; }
  # An unfinished rekey or rollback owns the key files; a restore over it mislabels this Mac's own previous
  # key and leaves the resume confused. Finish that first.
  # A rekey only STAGED (its save declined) changed nothing live and does not block: that is the state in
  # which a lost age.key most needs this restore, and a later rekey re-run still reuses the staging.
  if case "$(store_rekey_state)" in rollback|midswap) true ;; *) false ;; esac; then
    unset ids
    agsec_warn "a rekey or rollback is unfinished on this Mac; finish it first (agent-secrets rekey, or agent-secrets rekey --rollback). Nothing was changed."
    return 1
  fi
  if [ ! -f "$(agsec_store_file)" ]; then
    unset ids
    agsec_warn "no store file present — restore the encrypted store copy first, then re-run (nothing was changed)"
    return 1
  fi
  # A post-quantum store needs an age and a sops that can read it; otherwise every key would look "wrong".
  local _sv
  if store_any_hybrid && declare -F deps_sops_version >/dev/null 2>&1; then
    _sv="$(deps_sops_version)"
    if [ -z "$_sv" ] || ! _deps_ver_ge "$_sv" "$DEPS_SOPS_PQ_MIN" || ! deps_age_pq_ok; then
      unset ids
      agsec_warn "this store has post-quantum keys, and the age (needs >= 1.3.0) or sops (${_sv:-unknown}; needs >= $DEPS_SOPS_PQ_MIN) here cannot read them. Upgrade them (re-run the installer, or: brew upgrade age sops), then re-run. Nothing was changed."
      return 1
    fi
  fi
  # Verify BEFORE custody changes: age.key and the Keychain item may be the only working copies, so a
  # truncated or unrelated paste must never replace them.
  # The candidate key sits in a 0600 temp only while it is checked; a signal must not leave it behind, and
  # one an earlier killed run left is swept here.
  mkdir -p "$(agsec_config_dir)"
  rm -f "$(agsec_config_dir)"/.restore.??????
  agsec_sweep_siblings "$(agsec_age_key_file)"
  cand="$(mktemp "$(agsec_config_dir)/.restore.XXXXXX")" || { unset ids; agsec_warn "restore: cannot create a temp file in $(agsec_config_dir)"; return 1; }
  trap 'rm -f "$cand"; exit 130' INT; trap 'rm -f "$cand"; exit 143' TERM
  trap 'rm -f "$cand"; exit 129' HUP; trap 'rm -f "$cand"; exit 131' QUIT
  if ! printf '%s\n' "$ids" | _restore_pick_key "$cand"; then
    unset ids; rm -f "$cand"; trap - INT TERM HUP QUIT
    agsec_warn "restore could NOT decrypt the store — the pasted key may be wrong (no pasted key is one the store is encrypted to and opens it alone). Nothing was changed."
    return 1
  fi
  unset ids
  local mine primary first0
  mine="$(age-keygen -y "$cand" 2>/dev/null | tr -d '[:space:]')" || mine=""
  # The store's first recipient as it came from the old Mac, read before any repair: store_init can
  # re-encrypt with the restored key listed first, which hid the old primary (R11-R2).
  first0="$(LC_ALL=C sed -n 's/^sops_age__list_0__map_recipient=//p' "$(agsec_store_file)" | tr -d '[:space:]')"
  # From the custody write until the public keys are repaired, key files and store disagree; the marker
  # makes add's refusals name the re-run (editing the files by hand there drops the recovery recipient).
  # A marker an earlier interrupted run left stays until a repair completes: this run removes only its own
  # (R14-R1), and a marker it cannot write stops it before custody changes.
  local own_marker=0
  if [ ! -e "$(agsec_config_dir)/.restore-pending" ]; then
    : >"$(agsec_config_dir)/.restore-pending" \
      || { rm -f "$cand"; trap - INT TERM HUP QUIT; agsec_warn "restore: cannot write $(agsec_config_dir)/.restore-pending — nothing was changed"; return 1; }
    own_marker=1
  fi
  # writes the 0600 fallback (+ best-effort Keychain)
  if ! kc_add <"$cand"; then
    [ "$own_marker" -eq 0 ] || rm -f "$(agsec_config_dir)/.restore-pending"
    rm -f "$cand"; trap - INT TERM HUP QUIT
    agsec_warn "restore verified the pasted key but could not write $(agsec_age_key_file) — nothing was changed. Check that the directory is writable, then re-run"
    return 1
  fi
  rm -f "$cand"; trap - INT TERM HUP QUIT
  # Record the old Mac's primary now, before any repair re-encrypts the store: a run killed later (a closed
  # window) must not lose the recovery-key warning for good (R12-R1).
  if [ -n "$first0" ] && [ -n "$mine" ] && [ "$first0" != "$mine" ]; then
    printf '%s\n' "$first0" | agsec_atomic_write "$(agsec_config_dir)/former-primary.pub" 600 || true
  fi
  kc_write_selector                     # SOPS_AGE_KEY_CMD target
  _restore_repair_pubkeys || { agsec_warn "restore decrypted the store but could not repair its public keys — re-run: agent-secrets setup --restore"; return 1; }
  rm -f "$(agsec_config_dir)/.restore-pending"
  agsec_receipt "restore verified — your store decrypts with the pasted key"
  # receive reads only the Keychain: say so when its write did not take over an item holding another key.
  local kp; kp="$(kc_pub)"
  if [ -n "$kp" ] && [ -n "$mine" ] && [ "$kp" != "$mine" ]; then
    agsec_warn "the Keychain still holds a different key (its update did not take); file custody works meanwhile. Fix: agent-secrets setup --keychain"
  fi
  # Restored with the RECOVERY key (not the store's first recipient, which setup and rekey make the
  # primary): the other key still on the store is the primary of the Mac this store came from.
  # The first restore records that key (public) in former-primary.pub, so a later restore and doctor keep
  # saying so after an add has reordered the recipients.
  local fp; fp="$(agsec_config_dir)/former-primary.pub"
  primary=""; [ -s "$fp" ] && primary="$(tr -d '[:space:]' <"$fp")"
  # Restored with that former primary itself: it is this Mac's key now, not a lost Mac's.
  if [ -n "$primary" ] && [ "$primary" = "$mine" ]; then rm -f "$fp"; primary=""; fi
  if [ -n "$primary" ] && [ "$primary" != "$mine" ] && grep -qxF -- "$primary" <<<"$(store_recorded_recipients)"; then
    agsec_warn "you restored with your RECOVERY key. The store's other key is the primary of the Mac it came from, and a copy of that Mac's age.key opens this store and every secret you add. If that Mac is lost or stolen, rotate the secrets that matter at their provider, and move to new keys (classical store: agent-secrets rekey)."
  fi
  return 0
}
