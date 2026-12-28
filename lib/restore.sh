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

# Read a hidden paste of key material from the terminal on STDIN into the CALLER's `key`. With `skip`, Enter
# alone ends the read with nothing. (A plain file on STDIN, the suite's seam, is read the same way.)
# The read is NON-canonical, line by line. A canonical read cannot take a post-quantum key file: its "# public key:"
# comment line is 1973 bytes, and macOS discards everything past MAX_CANON (1024) on a line — the identity
# and Ctrl-D included — so the read hung. ISIG stays on, so Ctrl-C still interrupts.
_restore_read_paste() {  # PROMPT [skip]
  local line _stty; _stty="$(stty -g 2>/dev/null || true)"
  # A signal mid-paste must not leave the terminal without echo. The handlers live in this function so
  # they see the local _stty; EXIT is not trapped because setup.sh owns that trap.
  trap '[ -n "$_stty" ] && stty "$_stty" 2>/dev/null; printf "\n" >&2; exit 130' INT
  trap '[ -n "$_stty" ] && stty "$_stty" 2>/dev/null; printf "\n" >&2; exit 143' TERM
  trap '[ -n "$_stty" ] && stty "$_stty" 2>/dev/null; printf "\n" >&2; exit 129' HUP
  trap '[ -n "$_stty" ] && stty "$_stty" 2>/dev/null; printf "\n" >&2; exit 131' QUIT
  trap '' TSTP    # Ctrl-Z ignored: after a stop and `fg` the terminal echoes again, and the key would show
  if [ "${2:-}" = skip ] && [ -t 0 ]; then
    # Drop what is still queued from the paste before this one: its closing Enter, pressed late, would
    # otherwise answer this prompt with "nothing".
    stty -echo -icanon min 0 time 3 2>/dev/null || true
    while IFS= read -r line || [ -n "$line" ]; do :; done
  fi
  stty -echo -icanon min 1 time 0 2>/dev/null || true
  # Suspend characters off too (restored with the rest from $_stty): a parent that runs setup as a child
  # (the installer) does not ignore Ctrl-Z, and a stopped job resumes with echo on.
  stty susp undef 2>/dev/null || true; stty dsusp undef 2>/dev/null || true
  # Prompt after echo is off and the handlers are set, so nothing typed at the prompt is shown.
  ui_say "$1"
  key=""
  # The read ends at a line holding a whole identity, or at an empty line once something was pasted (a
  # paste that held no key would otherwise never end). An Enter pressed BEFORE the paste is ignored, unless
  # the caller takes it as an answer (skip): ending the read there handed the paste that followed to the
  # shell, with echo back on.
  local _whole='AGE-SECRET-KEY-(PQ-)?1[0-9A-Z]{50,}'
  while IFS= read -r line; do
    key="$key$line"$'\n'
    [[ $line =~ $_whole ]] && break
    if [ -z "${line//[[:space:]]/}" ] && { [ "${2:-}" = skip ] || [ -n "${key//[[:space:]]/}" ]; }; then break; fi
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
}

# Which of OTHERS (the store's recipients besides the restored key, one per line) to go on encrypting to: only
# the one whose PRIVATE key the person pastes, which is the recovery key they saved. The store's list proves
# nothing: sops does not authenticate it, and whoever can write the copy being restored (the backup repo)
# needs only public keys to put their own on it (SH-04). recovery.pub is no proof either, because it travels
# with that same copy. Sets the CALLER's `keep` (empty = none) and `why` (why none).
# Never asked in an agent session or a non-interactive run, and never from STDIN (it may hold the pasted
# key): the paste comes from ${AGSEC_CONFIRM_SRC:-/dev/tty}, which must be a terminal (agsec_src_is_tty; the
# bats seam as elsewhere). The pasted key stays in this shell and a pipe: no argv, output or file.
_restore_prove_other() {  # OTHERS
  local src="${AGSEC_CONFIRM_SRC:-/dev/tty}" key="" id pub
  keep=""
  if agsec_in_agent_session || agsec_noninteractive_requested || ! agsec_src_is_tty "$src"; then
    why="there was no terminal to ask you for your recovery key"; return 0
  fi
  ui_say ""
  ui_say "This store is also encrypted to another key. It should be your"
  ui_say "RECOVERY key, but a backup someone changed could name theirs."
  ui_say "It is kept only if it matches the recovery key you saved."
  ui_say "(Was the key you just pasted your recovery key? Then the other one should"
  ui_say "be your old Mac's: press Enter twice to leave it out.)"
  _restore_read_paste "Paste your saved RECOVERY key, then press Enter (Enter alone = leave the other key out):" skip <"$src"
  # Asked twice: an Enter that belonged to the first paste can arrive late, and must not drop a recovery key.
  [ -n "${key//[[:space:]]/}" ] \
    || _restore_read_paste "Nothing was pasted. Paste it now, or press Enter again to leave the other key out:" skip <"$src"
  why="no recovery key was pasted"
  [ -z "${key//[[:space:]]/}" ] || why="the key you pasted does not match it"
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    pub="$(printf '%s\n' "$id" | age-keygen -y 2>/dev/null | tr -d '[:space:]')" || pub=""
    [ -n "$pub" ] || continue
    case $'\n'"$1"$'\n' in *$'\n'"$pub"$'\n'*) keep="$pub"; break ;; esac
  done < <(printf '%s' "$key" | _restore_identities)
  unset key id
  return 0
}

# Say that OTHERS were left out, why, and what to do next. Which key it was is said both ways: the only record
# of that is the restored copy itself, which someone may have changed.
_restore_say_left_out() {  # OTHERS WHY
  local k; k="$(printf '%s' "${1%%$'\n'*}" | LC_ALL=C tr -cd 'a-z0-9')"   # the copy's own text: no escapes
  [ "${#k}" -le 40 ] || k="$(printf '%.20s' "$k")…${k:$((${#k} - 8))}"
  [ "$(printf '%s\n' "$1" | grep -c .)" -le 1 ] || k="$k and others"
  agsec_warn "the restored store was also encrypted to another key ($k), and $2. That key was left out: the store is now encrypted only to the key you restored with, and has no recovery key."
  ui_say "  To keep a recovery key you saved, do this before you add anything:"
  ui_say "  copy your backup into place again, then run in a terminal"
  ui_say "  agent-secrets setup --restore and paste the recovery key when it asks."
  ui_say "  If you restored WITH your recovery key, the key left out should be your old"
  ui_say "  Mac's. It still opens older copies of this store: if that Mac is lost or"
  ui_say "  stolen, rotate the secrets that matter at their provider."
  case "$2" in *"not match"*)
    ui_say "  If you pasted the right key, someone may have changed the backup: check"
    ui_say "  who can write to it." ;;
  esac
}

# Re-encrypt the live store to exactly RECIPIENTS, opened with the restored key alone; the caller holds the
# store lock. No plaintext file, and nothing replaces the store until the new copy has been checked: the
# recipients asked for, ciphertext for every entry, and the same contents. rc 1 = the store is unchanged.
# An entry with no value, or a bare comment mark, stays as it is in a sops file and hides nothing, so it is taken
# out of the copy the ciphertext check reads: it must not make a store impossible to restore.
_restore_reencrypt() {  # RECIPIENTS (comma-separated)
  local store kf tmp chk names d0
  store="$(agsec_store_file)"; kf="$(agsec_age_key_file)"
  d0="$(_restore_digest "$kf" "$store")" && [ -n "$d0" ] || return 1
  names="$(set -o pipefail; store_decrypt_with "$kf" "$store" 2>/dev/null \
    | LC_ALL=C sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=..*/\1=/p')" || return 1
  tmp="$(agsec_tmp_sibling "$store")" || return 1
  chk="$(agsec_tmp_sibling "$store")" || { rm -f "$tmp"; return 1; }
  if ( set -o pipefail; store_decrypt_with "$kf" "$store" 2>/dev/null | _store_reencrypt "$1" "$tmp" 2>/dev/null ) \
     && [ "$(LC_ALL=C sed -n 's/^sops_age__list_[0-9]*__map_recipient=//p' "$tmp" | LC_ALL=C sort)" \
          = "$(printf '%s\n' "$1" | tr ',' '\n' | LC_ALL=C sort)" ] \
     && LC_ALL=C sed -e '/^[A-Za-z_][A-Za-z0-9_]*=$/d' -e '/^#$/d' "$tmp" >"$chk" \
     && _store_assert_ciphertext <(printf '%s\n' "$names") "$chk" \
     && [ "$(_restore_digest "$kf" "$tmp")" = "$d0" ] \
     && rm -f "$chk" && agsec_commit "$tmp" "$store" 600; then return 0; fi
  rm -f "$tmp" "$chk"
  return 1
}
_restore_digest() {  # KEYFILE STORE — sha256 of the plaintext, or rc 1
  ( set -o pipefail; store_decrypt_with "$1" "$2" 2>/dev/null | shasum -a 256 | awk '{print $1}' )
}

# After a VERIFIED restore, make the store and the public keys agree (R§4.8). The installer runs setup, which
# mints a fresh pair; a store copied in afterwards still decrypts with the restored key, but the next
# `add` re-encrypted it to that fresh pair — stranding it from the restored key AND the saved recovery
# key. age.pub is re-derived from the restored identity; recovery.pub becomes the one other recipient the
# person proved is theirs (_restore_prove_other). Without that proof there is none, and the store is
# re-encrypted to the restored key alone; store_init then rewrites .sops.yaml to match.
_restore_repair_pubkeys() {
  local cfg pub rec mine others lock named foreign keep="" why=""
  cfg="$(agsec_config_dir)"; pub="$(agsec_age_pub_file)"; rec="$cfg/recovery.pub"
  mine="$(age-keygen -y "$(agsec_age_key_file)" 2>/dev/null)" && [ -n "$mine" ] \
    || { agsec_warn "restore: cannot derive the public key from the restored key"; return 1; }
  others="$(store_recorded_recipients | LC_ALL=C grep -vxF -- "$mine" | LC_ALL=C sort -u || true)"
  # Asked BEFORE the lock, so a prompt never holds it.
  [ -z "$others" ] || _restore_prove_other "$others"
  # Under the store lock: the store, then recovery.pub, and age.pub last. Interrupted in between, the
  # unfinished-restore marker makes every add refuse, and so does an age.pub that does not derive from
  # age.key. The other order left the restored age.pub beside this Mac's unrelated recovery.pub, and the
  # next add dropped the backup's recovery recipient.
  lock="$(_store_lock_dir)"; _store_lock "agent-secrets setup --restore"
  # Anything but one entry, the restored key's, means a rewrite: a key of another kind, a second entry under the
  # same name, and also a key that is kept. The paste proves that key is the person's, not that the copy's own
  # entry for it opens, and another restore may have run meanwhile.
  named="$(store_recorded_recipients | LC_ALL=C sort)"; foreign="$(store_foreign_key_groups)"
  if [ -n "$others" ] || [ "$named" != "$mine" ] || [ "$foreign" -gt 0 ]; then
    _restore_reencrypt "$mine${keep:+,$keep}" \
      || { agsec_unlock "$lock"; agsec_warn "restore: could not re-encrypt the store to your own keys only; the store is unchanged"; return 1; }
    if [ -n "$others" ] && [ -z "$keep" ]; then _restore_say_left_out "$others" "$why"
    elif [ "$foreign" -gt 0 ] || [ "$named" != "$(printf '%s\n' "$mine" ${keep:+"$keep"} | LC_ALL=C sort)" ]; then
      agsec_warn "the restored store was also encrypted to keys that are not proven yours; they were left out"
    fi
  fi
  if [ -n "$keep" ]; then
    printf '%s\n' "$keep" | agsec_atomic_write "$rec" \
      || { agsec_unlock "$lock"; agsec_warn "restore: cannot write $rec"; return 1; }
  else
    rm -f "$rec"
  fi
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
  local key="" ids cand
  if agsec_stdin_is_tty; then
    _restore_read_paste "Paste your saved age private key (the AGE-SECRET-KEY-… line, or the whole key file), then press Enter (Ctrl-C cancels):"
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
