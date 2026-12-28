#!/usr/bin/env bash
# cmd/rekey.sh — move an existing store from classical (X25519) keys to post-quantum hybrid keys
# (ML-KEM-768 + X25519, age1pq1…). Design: docs/research/post-quantum-rekey-design-2026-12-05.md §4.
#
#   rekey --check     read-only, safe headless: the key class and whether a rekey is needed or under way.
#   rekey             attended only (a human at a terminal, never an agent session): stage new keys and a
#                     re-encrypted store, prove the new RECOVERY key is saved, then swap under the store lock.
#   rekey --rollback  during the grace period: back to the previous keys (secrets added since are kept).
#   rekey --finish    end the grace period: delete the previous key and the staging area.
#
# Invariants:
#   * Nothing live changes until the new recovery key is PROVEN saved. A re-run reuses the staged keys and
#     never mints again, so a key the human already saved is never orphaned.
#   * Re-encryption is plaintext-free (sops -d | _store_reencrypt) to an EXACT recipient pair, staged,
#     digest-checked, compare-and-swapped against the live store under _store_lock, then an atomic mv.
#   * Swap order: key file → public keys and .sops.yaml → store → Keychain. Every step is idempotent, so a
#     crash anywhere resumes with a re-run. The store lock is held across all three file swaps, and
#     store_add reads the recipient files only once it holds that lock, so an `add` that waited on the
#     swap encrypts to the swapped-in pair, never to the one it replaced.
#   * The previous identity lives in age.key.legacy, never beside the new one in age.key.
#   * Names-only: no key line or secret value is printed; keys transit the clipboard and a hidden read only.
set -euo pipefail
. "${AGENT_SECRETS_LIB:?run via bin/agent-secrets}/common.sh"
# Help first, in every mode; with --json (either order), this command's entry of the help manifest.
_rk_help="" _rk_json=""
for _a in "$@"; do case "$_a" in -h|--help) _rk_help=1 ;; --json) _rk_json=1 ;; esac; done
if [ -n "$_rk_help" ]; then
  . "$AGENT_SECRETS_LIB/help.sh"
  if [ -n "$_rk_json" ]; then agsec_help_json | jq '.commands[] | select(.name=="rekey")' | agsec_json_out
  else agsec_help_render rekey; fi
  exit 0
fi
for _m in ui store keychain manifest recovery deps; do . "$AGENT_SECRETS_LIB/$_m.sh"; done

MODE=rekey
while [ "$#" -gt 0 ]; do
  case "$1" in
    --check|--rollback|--finish)
      [ "$MODE" = rekey ] || agsec_die "rekey: can't use --$MODE with $1 (one at a time)" 2
      MODE="${1#--}" ;;
    -*) agsec_unknown_option rekey "$1" ;;
    *)  agsec_unexpected_argument rekey ;;
  esac
  shift
done
agsec_parse_only_exit
agsec_secure_umask

CFG="$(agsec_config_dir)"
STAGE="$CFG/.rekey"            # 0700: staged keys, staged store, the pre-rekey snapshot, state markers
LEGACY="$CFG/age.key.legacy"   # the previous primary identity, kept for rollback until --finish
RK_LOCK="$CFG/.rekey.lock"     # held for the whole of a mutating run: one rekey, rollback or finish at a time
RK_HELD="" RK_SWAP_MARK="" MODE_SUFFIX=""   # never inherited from the environment

# --- small helpers ------------------------------------------------------------------------------------
_rk_sha() { shasum -a 256 <"$1" 2>/dev/null | awk '{print $1}'; }
_rk_pub() { age-keygen -y "$1" 2>/dev/null | tr -d '[:space:]'; }
_rk_recips_of() { LC_ALL=C sed -n 's/^sops_age__list_[0-9]*__map_recipient=//p' "$1" 2>/dev/null | sort; }
_rk_sorted() { printf '%s\n' "$1" | tr ',' '\n' | sort; }
_rk_sops_cfg() { printf 'creation_rules:\n  - path_regex: secrets\\.env$\n    age: "%s"\n' "$1"; }

# "classical (2/2)", "post-quantum (2/2)", "MIXED (1 post-quantum, 1 classical)" — from the store's own
# recipient lines (public data, no key needed).
_rk_class() {
  local r n=0 pq=0
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    n=$((n + 1)); [ "$(store_key_class "$r")" = pq ] && pq=$((pq + 1))
  done < <(store_recorded_recipients)
  local f; f="$(store_foreign_key_groups)"
  if [ "$f" -gt 0 ]; then printf 'MIXED (%s post-quantum, %s classical, %s non-age key groups)\n' "$pq" "$((n - pq))" "$f"
  elif [ "$n" -eq 0 ]; then printf 'unknown (no recipients recorded)\n'
  elif [ "$pq" -eq "$n" ]; then printf 'post-quantum (%s/%s)\n' "$pq" "$n"
  elif [ "$pq" -eq 0 ]; then printf 'classical (%s/%s)\n' "$n" "$n"
  else printf 'MIXED (%s post-quantum, %s classical)\n' "$pq" "$((n - pq))"; fi
}
_rk_live_is_pq() { case "$(_rk_class)" in post-quantum*) return 0 ;; esac; return 1; }

# The key files a rekey can need, in order: the live key, the staged new key, the previous key.
_rk_keyfiles() { printf '%s\n' "$(agsec_age_key_file)" "$STAGE/age.key" "$LEGACY"; }
# The first of those that alone opens STORE (no Keychain, no other key source), so the result does not
# depend on which custody sink holds which key mid-swap. No pooled copy of the keys is ever written: a
# crash would leave it behind.
_rk_opener() {  # STORE
  local f
  while IFS= read -r f; do
    [ -s "$f" ] || continue
    store_decrypt_with "$f" "$1" >/dev/null 2>&1 && { printf '%s\n' "$f"; return 0; }
  done < <(_rk_keyfiles)
  return 1
}
# The plaintext digest of STORE as KEYFILE alone opens it; non-zero (and no digest) when it cannot.
_rk_digest() {  # STORE KEYFILE
  ( set -o pipefail
    store_decrypt_with "$2" "$1" 2>/dev/null | shasum -a 256 | awk '{print $1}' )
}

# Copy SRC over TARGET atomically (temp sibling + mv), mode 600. Never a partial target.
_rk_copy() {  # SRC TARGET
  local tmp; tmp="$(agsec_tmp_sibling "$2")" || return 1
  cp "$1" "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
  agsec_commit "$tmp" "$2" 600
}

# Test-only crash hook: on a SYNTHETIC store (the same guard as the confirm seam), AGSEC_TEST_REKEY_CRASH=
# <point> kills this process with SIGKILL at that point, so the suite can prove every window resumes.
_rk_crash_point() {
  [ "${AGSEC_TEST_REKEY_CRASH:-}" = "$1" ] && [ -n "${AGSEC_TEST_CONFIRM:-}" ] || return 0
  agsec_synthetic_store && kill -KILL $$
  return 0
}

# One mutating run at a time. Two rekeys would stage into the same files, and one could then commit a copy
# that the other had verified against an older store, losing a secret added in between.
_rk_exclusive() {
  agsec_lock "$RK_LOCK" 6 \
    || agsec_die "another agent-secrets rekey is running on this store. Nothing was changed." 1 "agent-secrets rekey --check" "When it has finished, check with"
  RK_HELD=1
  _rk_sweep_temps
}
# Remove the staging dir in one step as far as any reader can tell: renamed aside first, so a kill during
# the delete never leaves a part-deleted .rekey that reads as a staged rekey to resume (R6-S1).
_rk_drop_stage() {
  local gone="$CFG/.rekey.gone.$$"
  if mv "$STAGE" "$gone" 2>/dev/null; then rm -rf "$gone"; else rm -rf "$STAGE"; fi
}

# A kill between _rk_copy's cp and its rename leaves a hidden copy of a private key beside age.key. Sweep
# them at the start of every mutating run (only rekey writes these names while holding $RK_LOCK).
# A symlinked key file is committed by a rename beside the file it points to, so sweep there too.
_rk_sweep_temps() {
  local f real
  agsec_sweep_siblings "$CFG/age.key"; agsec_sweep_siblings "$LEGACY"
  rm -rf "$CFG"/.rekey.gone.*                    # a _rk_drop_stage killed mid-delete
  for f in "$(agsec_age_key_file)" "$LEGACY"; do
    [ -L "$f" ] || continue
    # shellcheck disable=SC2016  # $p and @ARGV belong to perl
    real="$(/usr/bin/perl -MCwd=abs_path -e '$p = abs_path($ARGV[0]); print $p if defined $p' "$f" 2>/dev/null)" || real=""
    [ -z "$real" ] || agsec_sweep_siblings "$real"
  done
  return 0
}
_rk_on_exit() {
  rm -f "$STAGE/.names"
  [ -z "$RK_HELD" ] || agsec_unlock "$RK_LOCK"
}
trap _rk_on_exit EXIT

# --- gates ----------------------------------------------------------------------------------------------
# The mutating forms need a human at a real terminal: they invalidate a recovery key the human saved and
# ask for a new one. An agent session's terminal is transcript-captured, so it is refused outright, as
# share does. On success, stdin is the terminal every prompt below reads from.
_rk_gate() {
  local cmd="agent-secrets rekey${1:+ $1}"
  if agsec_in_agent_session; then
    agsec_die "rekey${1:+ $1} changes your keys and asks you to save a new recovery key, so it refuses inside an agent session. Nothing was changed. (Read-only, fine here: agent-secrets rekey --check)" 1 "$cmd" "Ask the user to run this in Terminal.app"
  fi
  local src="${AGSEC_CONFIRM_SRC:-/dev/tty}"
  if agsec_noninteractive_requested || ! agsec_src_is_tty "$src"; then
    agsec_die "rekey${1:+ $1} needs you at an interactive terminal (no flag skips this). Nothing was changed. (Read-only: agent-secrets rekey --check)" 1 "$cmd" "Run this in Terminal.app"
  fi
  exec 0<"$src"
}

# Everything a rekey needs before it touches anything. MODE check reports instead of refusing where it can.
_rk_preflight() {
  agsec_require sops; agsec_require age-keygen
  [ -s "$(agsec_store_file)" ] && [ -s "$(agsec_age_key_file)" ] \
    || agsec_die "no store to re-key at $(agsec_config_dir) — run: agent-secrets setup"
  deps_age_pq_ok \
    || agsec_die "age-keygen on PATH ($(command -v age-keygen)) cannot make post-quantum keys (needs age >= 1.3.0). Re-run the installer (it vendors age $DEPS_AGE_VER), or: brew upgrade age. Nothing was changed."
  local v; v="$(deps_sops_version)"
  { [ -n "$v" ] && _deps_ver_ge "$v" "$DEPS_SOPS_PQ_MIN"; } \
    || agsec_die "sops ${v:-unknown} cannot read post-quantum keys (needs >= $DEPS_SOPS_PQ_MIN). Re-run the installer (it vendors sops $DEPS_SOPS_VER), or: brew upgrade sops. Nothing was changed."
  # A rekey interrupted mid-swap can leave age.key (and the Keychain) holding a key the store is not yet
  # wrapped to. The staged or the previous key still opens it, so a resume reads through those too.
  store_names >/dev/null 2>&1 || _rk_opener "$(agsec_store_file)" >/dev/null || agsec_die_undecryptable
}

# --- --check --------------------------------------------------------------------------------------------
# Public data only: no decrypt, no dependency floor, so it reports even mid-swap or on old tools.
_rk_check() {
  [ -s "$(agsec_store_file)" ] || agsec_die "no store at $(agsec_config_dir) — run: agent-secrets setup"
  local class v; class="$(_rk_class)"
  printf 'key class: %s\n' "$class"
  if [ -e "$CFG/.restore-pending" ]; then
    ui_say "A restore has not finished. In a terminal:  agent-secrets setup --restore"
  elif [ -e "$STAGE/rolledback" ] || [ -e "$STAGE/rollingback" ]; then
    ui_say "A rollback has not finished. In a terminal:  agent-secrets rekey --rollback"
  elif [ -e "$STAGE/swapped" ] && [ -s "$LEGACY" ]; then
    ui_say "Re-keyed; the previous key is kept for rollback until:  agent-secrets rekey --finish"
  elif [ -e "$STAGE/swapped" ]; then
    ui_say "Re-keyed; the previous key is already deleted. Close the rekey:  agent-secrets rekey --finish"
  elif [ -d "$STAGE" ] && { [ -s "$LEGACY" ] || cmp -s "$STAGE/age.key" "$(agsec_age_key_file)"; }; then
    ui_say "A rekey was interrupted mid-swap: live keys are partly changed. Do not delete $STAGE. Resume in a terminal:  agent-secrets rekey"
  elif [ -d "$STAGE" ]; then
    ui_say "A rekey is staged but not swapped yet (nothing live changed). Resume in a terminal:  agent-secrets rekey"
  elif [ -s "$CFG/recovery.key" ]; then
    ui_say "Your recovery key is still on disk; finish saving it first:  agent-secrets setup"
  else
    case "$class" in
      post-quantum*) ui_say "Already post-quantum — nothing to do." ;;
      *) ui_say "Move to post-quantum keys in a terminal (you save one new recovery key):  agent-secrets rekey" ;;
    esac
  fi
  v="$(deps_sops_version)"
  if ! deps_age_pq_ok || [ -z "$v" ] || ! _deps_ver_ge "$v" "$DEPS_SOPS_PQ_MIN"; then
    ui_say "rekey needs age >= 1.3.0 and sops >= $DEPS_SOPS_PQ_MIN (sops here: ${v:-none}). Re-run the installer, or: brew upgrade age sops"
  fi
  return 0
}

# --- staging ----------------------------------------------------------------------------------------------
# Mint the staged pair once. A re-run finds them (or, after a proven save, the recovery PUBLIC key alone)
# and mints nothing.
_rk_mint() {
  local out
  if [ ! -s "$STAGE/age.key" ]; then
    rm -f "$STAGE/age.key"
    out="$(age-keygen -pq -o "$STAGE/age.key" 2>&1)" || { printf '%s\n' "$out" >&2; agsec_die "could not generate the new key — nothing live was changed"; }
    chmod 600 "$STAGE/age.key"
  fi
  [ -s "$STAGE/age.pub" ] || _rk_pub "$STAGE/age.key" | agsec_atomic_write "$STAGE/age.pub" 600
  if [ ! -s "$STAGE/recovery.pub" ]; then
    rm -f "$STAGE/recovery.key"
    out="$(age-keygen -pq -o "$STAGE/recovery.key" 2>&1)" || { printf '%s\n' "$out" >&2; agsec_die "could not generate the new recovery key — nothing live was changed"; }
    chmod 600 "$STAGE/recovery.key"
    _rk_pub "$STAGE/recovery.key" | agsec_atomic_write "$STAGE/recovery.pub" 600
  fi
}

# Re-encrypt the live store to RECIPS into OUT and verify it before it can be swapped in. Sets RK_L0 (the
# live ciphertext's sha256, for the compare-and-swap) and RK_D0 (the plaintext digest). OK_KEYS (newline-
# separated key files) must each open OUT to the same plaintext; BAD_KEYS must each fail.
_rk_stage() {  # RECIPS OUT OK_KEYS BAD_KEYS
  local recips="$1" out="$2" live opener tmp k d
  live="$(agsec_store_file)"
  RK_L0="$(_rk_sha "$live")"
  opener="$(_rk_opener "$live")" || return 1
  RK_D0="$(_rk_digest "$live" "$opener")" || return 1
  ( set -o pipefail; store_decrypt_with "$opener" "$live" 2>/dev/null | LC_ALL=C sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1=/p' ) >"$STAGE/.names" \
    || return 1
  tmp="$(agsec_tmp_sibling "$out")" || return 1
  if ! ( set -o pipefail; store_decrypt_with "$opener" "$live" 2>/dev/null | _store_reencrypt "$recips" "$tmp" 2>/dev/null ); then
    rm -f "$tmp"; return 1
  fi
  # Exactly RECIPS, every value ciphertext, the same plaintext for each key that must open it.
  [ "$(_rk_recips_of "$tmp")" = "$(_rk_sorted "$recips")" ] || { rm -f "$tmp"; return 1; }
  _store_assert_ciphertext "$STAGE/.names" "$tmp" || { rm -f "$tmp"; return 1; }
  while IFS= read -r k; do
    [ -n "$k" ] || continue
    d="$(_rk_digest "$tmp" "$k")" && [ "$d" = "$RK_D0" ] || { rm -f "$tmp"; return 1; }
  done <<EOF
$3
EOF
  while IFS= read -r k; do
    [ -n "$k" ] && [ -s "$k" ] || continue
    if _rk_digest "$tmp" "$k" >/dev/null; then rm -f "$tmp"; return 1; fi
  done <<EOF
$4
EOF
  mv -f "$tmp" "$out"
}

# --- the swap -------------------------------------------------------------------------------------------
# How _rk_swap stops: traps off first, because they unlock too, and a signal after the unlock would remove the
# lock another process has just taken. $lock is _rk_swap's.
_rk_swap_abort() {  # MSG
  trap - INT TERM HUP
  # shellcheck disable=SC2154  # _rk_swap's local
  agsec_unlock "$lock"
  agsec_die "$1"
}
# Swap the key set NEW_KEY / PUB / REC_PUB in, then the store, under the store lock. Idempotent: each step
# checks whether it already happened, so a re-run after a crash finishes the job. STAGED is the store staged
# for that recipient set; it is re-staged here if an `add` changed the live store since it was staged.
_rk_swap() {  # NEW_KEY PUB REC_PUB STAGED OK_KEYS BAD_KEYS
  local newkey="$1" pub="$2" recpub="$3" staged="$4" store kf lock recips
  store="$(agsec_store_file)"; kf="$(agsec_age_key_file)"; lock="$(_store_lock_dir)"
  recips="$pub${recpub:+,$recpub}"
  _store_lock "agent-secrets rekey${MODE_SUFFIX:-}"
  trap 'trap "" INT TERM HUP; agsec_unlock "$lock"; exit 130' INT
  trap 'trap "" INT TERM HUP; agsec_unlock "$lock"; exit 143' TERM
  trap 'trap "" INT TERM HUP; agsec_unlock "$lock"; exit 129' HUP
  # Compare-and-swap: an `add` that ran while the human was saving the recovery key changed the live store.
  # Re-stage from it (we hold the lock now, so it cannot change again) rather than overwrite it.
  if [ "$(_rk_recips_of "$store")" != "$(_rk_sorted "$recips")" ] \
     && { [ ! -s "$staged" ] || [ "$(_rk_sha "$store")" != "${RK_L0:-}" ]; }; then
    _rk_stage "$recips" "$staged" "$5" "$6" \
      || _rk_swap_abort "the store changed while you were saving the key, and re-staging it failed — nothing live was changed. Re-run: agent-secrets rekey${MODE_SUFFIX:-}"
  fi
  # Nothing live has changed up to here; a rollback marks itself from its first live change on.
  [ -z "${RK_SWAP_MARK:-}" ] || : >"$RK_SWAP_MARK"
  # 1. Key file. The previous identity moves to its own file first; age.key is replaced in one rename, so
  #    there is never a moment without a key file.
  if ! cmp -s "$newkey" "$kf"; then
    if [ "$newkey" = "$LEGACY" ]; then :   # rollback: the legacy file IS the target key; keep it until the end
    elif [ ! -e "$LEGACY" ]; then
      _rk_copy "$kf" "$LEGACY" || _rk_swap_abort "could not keep the previous key at $LEGACY — nothing live was changed"
    elif ! cmp -s "$LEGACY" "$kf"; then
      _rk_swap_abort "$LEGACY already holds a different key, so the current one cannot be kept for rollback — nothing live was changed. If a past rekey is finished, end it first: agent-secrets rekey --finish"
    fi
    _rk_copy "$newkey" "$kf" || _rk_swap_abort "could not write the new key file — the live store still opens with the previous key; re-run: agent-secrets rekey${MODE_SUFFIX:-}"
  fi
  _rk_crash_point key
  # 2. Public keys and .sops.yaml. From here an `add` already encrypts to the new pair.
  printf '%s\n' "$pub" | agsec_atomic_write "$(agsec_age_pub_file)" 600 \
    || _rk_swap_abort "could not write $(agsec_age_pub_file); re-run: agent-secrets rekey${MODE_SUFFIX:-}"
  if [ -n "$recpub" ]; then
    printf '%s\n' "$recpub" | agsec_atomic_write "$CFG/recovery.pub" 600 \
      || _rk_swap_abort "could not write $CFG/recovery.pub; re-run: agent-secrets rekey${MODE_SUFFIX:-}"
  else
    rm -f "$CFG/recovery.pub"
  fi
  _rk_sops_cfg "$recips" | agsec_atomic_write "$(agsec_sops_config)" 600 \
    || _rk_swap_abort "could not write $(agsec_sops_config); re-run: agent-secrets rekey${MODE_SUFFIX:-}"
  _rk_crash_point pub
  # 3. The store, unless it already carries exactly the new pair (an add after step 2, or a resumed run).
  if [ "$(_rk_recips_of "$store")" != "$(_rk_sorted "$recips")" ]; then
    agsec_commit "$staged" "$store" 600 \
      || _rk_swap_abort "could not replace the store; it is unchanged — re-run: agent-secrets rekey${MODE_SUFFIX:-}"
  fi
  rm -f "$staged"
  # 4. Verify the live result with the new key alone.
  if [ "$(_rk_recips_of "$store")" != "$(_rk_sorted "$recips")" ] || ! _rk_digest "$store" "$kf" >/dev/null; then
    _rk_swap_abort "the swapped store did not verify — run: agent-secrets doctor"
  fi
  trap - INT TERM HUP
  agsec_unlock "$lock"
}

# Read the Keychain item's public key into RK_KC_PUB. rc 0 = read (RK_KC_PUB empty if it holds no age
# identity), 1 = no item (security's errSecItemNotFound, exit 44), 2 = present but unreadable (locked over
# SSH, access denied). A locked Keychain still holds its key, so 2 is never treated as absent.
# `trap - DEBUG` first (local to the substitution): under bash 3.2 an inherited DEBUG trap runs before the
# `exit` and resets PIPESTATUS, which read errSecItemNotFound as rc 0.
_rk_kc_read() {
  local rc=0
  RK_KC_PUB="$(trap - DEBUG; security find-generic-password -s "$AGENT_SECRETS_KC_SERVICE" -w 2>/dev/null \
    | age-keygen -y 2>/dev/null | tr -d '[:space:]'; exit "${PIPESTATUS[0]}")" || rc=$?
  case "$rc" in 0) return 0 ;; 44) RK_KC_PUB=""; return 1 ;; *) RK_KC_PUB=""; return 2 ;; esac
}

# Mirror the new key into the Keychain and prove the Keychain value opens to age.pub (F9). rc 1 when the
# Keychain still holds a different key (receive reads only the Keychain), 0 otherwise.
_rk_keychain() {
  local rc=0 want krc=0
  kc_populate_stdin || rc=$?
  want="$(tr -d '[:space:]' <"$(agsec_age_pub_file)")"
  _rk_kc_read || krc=$?
  if [ "$krc" -eq 0 ] && [ "$RK_KC_PUB" = "$want" ]; then ui_ok "Keychain custody holds the same key as age.key (checked against age.pub)"; return 0; fi
  if [ "$krc" -eq 0 ]; then
    ui_bad "the Keychain still holds the previous key (the write did not take). The store opens"
    ui_say "  from the key file meanwhile; re-run to retry:  agent-secrets rekey${MODE_SUFFIX:-}"
    return 1
  fi
  if [ "$krc" -eq 2 ]; then
    ui_bad "the Keychain could not be read (locked?), so it may still hold the previous key. Unlock it"
    ui_say "  (log in at this Mac), then re-run:  agent-secrets rekey${MODE_SUFFIX:-}"
    return 1
  fi
  [ "$rc" -eq 0 ] || ui_warn "the Keychain write didn't take on this macOS — file custody (fully supported)"
  return 0
}

# Names of secrets whose copies left this Mac under the previous keys: everything a configured backup
# pushed (its history keeps those commits), and everything `share` sent (a copy sits with each recipient).
_rk_report_exposure() {
  local marker repo names sent
  marker="$CFG/backup-repo"
  names="$(store_names 2>/dev/null | grep -vxF -- "$AGENT_SECRETS_CANARY_NAME" | paste -sd, - | sed 's/,/, /g')" || names=""
  sent="$(awk '/^\[\[credential\]\]/{n=""} /^name = "/{n=$0; sub(/^name = "/,"",n); sub(/".*/,"",n)}
              /^direction = "sent"/{ if(n!="") print n }' "$(agsec_manifest_toml)" 2>/dev/null | sort -u | paste -sd, - | sed 's/,/, /g')" || sent=""
  [ -s "$marker" ] || [ -n "$sent" ] || return 0
  ui_say ""
  ui_say "Copies that already left this Mac keep the previous (classical) wrapping:"
  if [ -s "$marker" ]; then
    repo="$(head -n1 "$marker" | tr -d '[:cntrl:]')"
    ui_say "  Backed up to $repo — its history holds every secret stored when you ran backup${names:+; now stored: $names}"
    ui_say "  Push a post-quantum copy now:  agent-secrets backup"
  fi
  [ -z "$sent" ] || ui_say "  Sent with share: $sent"
  ui_say "Re-keying cannot reach those copies. Only rotating a secret at its provider (a new value, then"
  ui_say "agent-secrets add NAME) retires an old copy."
}

# --- rekey ----------------------------------------------------------------------------------------------
_rk_run() {
  _rk_gate ""
  _rk_preflight
  _rk_exclusive
  [ ! -e "$CFG/.restore-pending" ] \
    || agsec_die "a restore has not finished. Nothing was changed." 1 "agent-secrets setup --restore" "Finish it first with"
  ui_title "agent-secrets rekey"
  if [ -e "$STAGE/rolledback" ] || [ -e "$STAGE/rollingback" ]; then
    agsec_die "a rollback has not finished. Nothing was changed." 1 "agent-secrets rekey --rollback" "Finish it first with"
  fi
  if [ -e "$STAGE/swapped" ]; then
    # Swapped in an earlier run; finish the tail (Keychain) and report again.
    ui_ok "already re-keyed: $(_rk_class)"
    local krc=0; _rk_keychain || krc=$?
    _rk_grace_note
    return "$krc"
  fi
  if [ ! -d "$STAGE" ] && _rk_live_is_pq; then
    ui_ok "the store is already $(_rk_class) — nothing to do"
    return 0
  fi
  if [ -s "$CFG/recovery.key" ]; then
    agsec_die "your current recovery key is still on disk (its save was never proven). Finish that first, then re-run rekey. Nothing was changed." 1 "agent-secrets setup" "Run"
  fi
  # A previous key from some other rekey would stop the swap only after the human saved a new recovery
  # key. Catch it first. (Mid-swap, age.key.legacy is this rekey's own previous key: age.key is then the
  # staged key.)
  if [ -s "$LEGACY" ] && ! cmp -s "$LEGACY" "$(agsec_age_key_file)" \
     && ! { [ -s "$STAGE/age.key" ] && cmp -s "$STAGE/age.key" "$(agsec_age_key_file)"; }; then
    if _rk_digest "$(agsec_store_file)" "$LEGACY" >/dev/null; then
      agsec_die "$LEGACY opens your store and age.key does not. Put it back first (mv \"$LEGACY\" \"$(agsec_age_key_file)\"), then re-run rekey. Nothing was changed."
    fi
    agsec_die "$LEGACY holds a key from an earlier rekey, and age.key is the one that opens your store. Check with agent-secrets doctor, delete $LEGACY once you no longer need it, then re-run rekey. Nothing was changed."
  fi
  ( umask 077; mkdir -p "$STAGE/pre" ); chmod 700 "$STAGE" "$STAGE/pre"
  rm -f "$STAGE/.ids"   # a pooled key copy an earlier version wrote, left by a crash
  [ -s "$STAGE/started" ] || date +%F >"$STAGE/started"
  # Snapshot the public files and the ciphertext as they were before the rekey (audit, and rollback's
  # record of the previous recovery key). Once: a resumed run must not snapshot a half-swapped state.
  if [ ! -e "$STAGE/pre/.done" ]; then
    local f
    for f in secrets.env .sops.yaml age.pub recovery.pub; do
      [ -e "$CFG/$f" ] && cp -p "$CFG/$f" "$STAGE/pre/$f"
    done
    : >"$STAGE/pre/.done"
  fi
  _rk_mint
  local pub recpub ok bad
  pub="$(tr -d '[:space:]' <"$STAGE/age.pub")"; recpub="$(tr -d '[:space:]' <"$STAGE/recovery.pub")"
  [ "$(store_key_class "$pub")" = pq ] && [ "$(store_key_class "$recpub")" = pq ] \
    || agsec_die "the staged keys are not post-quantum — nothing live was changed. Remove $STAGE and re-run: agent-secrets rekey"
  _rk_opener "$(agsec_store_file)" >/dev/null || agsec_die "no key file opens the store — run: agent-secrets doctor"
  ok="$STAGE/age.key"; [ -s "$STAGE/recovery.key" ] && ok="$ok"$'\n'"$STAGE/recovery.key"
  bad="$LEGACY"; cmp -s "$STAGE/age.key" "$(agsec_age_key_file)" || bad="$bad"$'\n'"$(agsec_age_key_file)"
  _rk_stage "$pub,$recpub" "$STAGE/secrets.env" "$ok" "$bad" \
    || agsec_die "could not stage a verified post-quantum copy of the store — nothing live was changed (staging kept in $STAGE). Re-run: agent-secrets rekey"
  _rk_sops_cfg "$pub,$recpub" | agsec_atomic_write "$STAGE/.sops.yaml" 600
  ui_ok "staged and verified: a post-quantum copy of your store (both new keys open it, the old ones don't)"
  # The human gate, BEFORE any live change: prove the new recovery key is saved.
  # The marker is written before the staged key is deleted, so with it present the save is proven, and a key
  # still beside it only means a run was killed between the two: finish the delete.
  if [ "$(cat "$STAGE/recovery.saved" 2>/dev/null)" = "$recpub" ]; then
    rm -f "$STAGE/recovery.key"
  elif [ -s "$STAGE/recovery.key" ]; then
    _two_key_model "Your NEW keys (post-quantum), one job each:"
    ui_say ""
    ui_say "Your OLD recovery key still opens backups made before today. Keep it, and"
    ui_say "relabel its entry: \"legacy X25519 — opens backups made before $(cat "$STAGE/started")\"."
    _recovery_handoff "$STAGE/recovery.key" "agent-secrets rekey" "$STAGE/recovery.saved" "$recpub"
    if [ -e "$STAGE/recovery.key" ]; then
      agsec_die "not re-keyed: the new recovery key is not proven saved, so nothing live was changed. The staged keys are kept; re-running reuses them." 1 "agent-secrets rekey" "Resume with"
    fi
  else
    # Only a verified paste-back removes the staged recovery key, and it leaves that marker. A key that is
    # gone (or empty) without it was never proven saved: swapping now would leave no offline way back in.
    agsec_die "the staged recovery key is gone but was never proven saved, so nothing live was changed. Start over with a new key (you will save it again):  rm -rf \"$STAGE\" && agent-secrets rekey"
  fi
  ui_say ""
  ui_say "Swapping in the new keys…"
  ok="$STAGE/age.key"; bad="$LEGACY"; cmp -s "$STAGE/age.key" "$(agsec_age_key_file)" || bad="$bad"$'\n'"$(agsec_age_key_file)"
  _rk_swap "$STAGE/age.key" "$pub" "$recpub" "$STAGE/secrets.env" "$ok" "$bad"
  : >"$STAGE/swapped"
  ui_ok "re-keyed: store, age.pub, recovery.pub and .sops.yaml are $(_rk_class)"
  local krc=0; _rk_keychain || krc=$?
  _rk_report_exposure
  _rk_grace_note
  return "$krc"
}

_rk_grace_note() {
  ui_say ""
  if [ ! -s "$LEGACY" ]; then
    ui_say "The previous key is already deleted (rollback is no longer possible). Close the rekey:"
    ui_say "  agent-secrets rekey --finish"
    return 0
  fi
  ui_say "Your previous key is kept at $LEGACY for a rollback:"
  ui_say "  agent-secrets rekey --rollback"
  ui_say "When you are sure (doctor is clean, run works), end the grace period:"
  ui_say "  agent-secrets rekey --finish"
}

# --- --rollback -----------------------------------------------------------------------------------------
# Back to the previous key set. Re-encrypts the CURRENT plaintext (so secrets added since the rekey are
# kept) to the previous primary + the previous recovery key from the pre-rekey snapshot.
# The recovery recipient the store had before the rekey. The pre-rekey ciphertext records the truth; the
# recovery.pub sidecar may have been missing or stale while the store still carried the saved key.
_rk_prev_recovery() {  # PREVIOUS_PRIMARY_PUB
  local side="" others n pre="$STAGE/pre/secrets.env"
  [ -s "$STAGE/pre/recovery.pub" ] && side="$(tr -d '[:space:]' <"$STAGE/pre/recovery.pub")"
  if [ -s "$pre" ]; then
    others="$(_rk_recips_of "$pre" | grep -vxF -- "$1" || true)"
    n="$(printf '%s' "$others" | grep -c . || true)"
    if [ -n "$side" ] && grep -qxF -- "$side" <<<"$others"; then :
    elif [ "$n" -eq 1 ]; then side="$others"
    elif [ "$n" -eq 0 ]; then side=""           # the pre-rekey store had no recovery key; never invent one
    else return 1; fi                            # several, and nothing says which was the recovery key
  fi
  printf '%s\n' "$side"
}

_rk_rollback() {
  _rk_gate --rollback
  # An unfinished restore owns the key files, and since add refuses during one (R13-R1) a rollback or finish
  # over it strands the store; finish the restore first (R14-K1).
  [ ! -e "$CFG/.restore-pending" ] \
    || agsec_die "a restore has not finished. Nothing was changed." 1 "agent-secrets setup --restore" "Finish it first with"
  # `rolledback`: an earlier run swapped back and stopped before its Keychain step or its cleanup.
  if [ ! -e "$STAGE/rolledback" ]; then
    { [ -e "$STAGE/swapped" ] || [ -e "$STAGE/rollingback" ]; } && [ -s "$LEGACY" ] \
      || agsec_die "no rekey to roll back (rollback works after a rekey and until rekey --finish). Nothing was changed."
  fi
  _rk_preflight
  _rk_exclusive
  ui_title "agent-secrets rekey --rollback"
  rm -f "$STAGE/.ids"
  MODE_SUFFIX=" --rollback"
  if [ ! -e "$STAGE/rolledback" ]; then
    local pub recpub="" recips ok bad
    pub="$(_rk_pub "$LEGACY")"; [ -n "$pub" ] || agsec_die "cannot read the previous key at $LEGACY — nothing was changed"
    recpub="$(_rk_prev_recovery "$pub")" \
      || agsec_die "the store before the rekey had several keys besides your primary, and $STAGE/pre/recovery.pub does not name one of them, so the recovery key to restore is unknown. Put your recovery public key (age1…) in $STAGE/pre/recovery.pub, then re-run. Nothing was changed."
    recips="$pub${recpub:+,$recpub}"
    _rk_opener "$(agsec_store_file)" >/dev/null || agsec_die "no key file opens the store — run: agent-secrets doctor"
    ok="$LEGACY"; bad="$STAGE/age.key"
    _rk_stage "$recips" "$STAGE/rollback.env" "$ok" "$bad" \
      || agsec_die "could not stage a verified copy under the previous keys — nothing was changed"
    # From the first file the swap touches, nothing may read this as a finished rekey: an interrupted
    # rollback is resumed only by --rollback (rekey's Keychain step would copy the restored key over the
    # one custody copy that still opens the post-quantum store).
    RK_SWAP_MARK="$STAGE/rollingback"           # written by _rk_swap once it holds the store lock
    _rk_swap "$LEGACY" "$pub" "$recpub" "$STAGE/rollback.env" "$ok" "$bad"
    : >"$STAGE/rolledback"; rm -f "$STAGE/swapped" "$STAGE/rollingback"
  fi
  ui_ok "rolled back: the store is $(_rk_class) again, with every secret it held"
  local krc=0; _rk_keychain || krc=$?
  [ "$krc" -eq 0 ] || return "$krc"
  # An add may have run since the swap unlocked. Delete nothing unless the restored key alone still opens
  # exactly the restored pair's store: the post-quantum keys in $STAGE are otherwise the way back in.
  local lock started; started="$(cat "$STAGE/started" 2>/dev/null || true)"
  lock="$(_store_lock_dir)"; _store_lock "agent-secrets rekey --rollback"
  _rk_live_ok || { agsec_unlock "$lock"; agsec_die "the store does not open with the restored key alone, so nothing was deleted (the post-quantum keys stay in $STAGE). Run: agent-secrets doctor"; }
  # The previous key first: interrupted in between, .rekey/rolledback lets a re-run finish the cleanup.
  rm -f "$LEGACY"; _rk_drop_stage
  agsec_unlock "$lock"
  ui_say ""
  if [ -s "$CFG/recovery.pub" ]; then
    ui_say "Your OLD recovery key (the entry you relabelled legacy) is the one that counts again."
  else
    ui_say "The store is back on your previous primary key ALONE: it had no recovery key before the rekey, so"
    ui_say "only age.key (and the Keychain) open it. Keep a copy of the previous primary key off this Mac."
  fi
  if [ -s "$CFG/backup-repo" ]; then
    # A backup pushed during the grace period is wrapped to the post-quantum pair, and the primary of that
    # pair was just deleted: the saved post-quantum recovery key is the only key that opens those commits.
    ui_say "KEEP the post-quantum recovery key you saved: a backup pushed since ${started:-the rekey} opens only"
    ui_say "with it. Relabel its entry: \"post-quantum — opens backups made ${started:-after the rekey} to $(date +%F)\"."
  else
    ui_say "The post-quantum recovery key you saved opens nothing in this store now (no backup is set up),"
    ui_say "so you can delete that entry."
  fi
}

# --- before deleting a key ------------------------------------------------------------------------------
# 0 iff the live store carries exactly the recipients in age.pub (+ recovery.pub), age.key derives age.pub,
# and age.key ALONE opens the store. Checked under the store lock right before any key is deleted.
_rk_live_ok() {
  local p r
  p="$(tr -d '[:space:]' <"$(agsec_age_pub_file)" 2>/dev/null)" || p=""
  r="$(tr -d '[:space:]' <"$CFG/recovery.pub" 2>/dev/null)" || r=""
  [ -n "$p" ] && [ "$(_rk_pub "$(agsec_age_key_file)")" = "$p" ] || return 1
  [ "$(_rk_recips_of "$(agsec_store_file)")" = "$(_rk_sorted "$p${r:+,$r}")" ] || return 1
  _rk_digest "$(agsec_store_file)" "$(agsec_age_key_file)" >/dev/null
}
# 0 iff there is no Keychain item, or it holds the key of age.pub: receive reads only it. An unreadable
# (locked) Keychain is not "absent".
_rk_kc_ok() {
  local krc=0
  _rk_kc_read || krc=$?
  case "$krc" in
    0) [ "$RK_KC_PUB" = "$(tr -d '[:space:]' <"$(agsec_age_pub_file)" 2>/dev/null)" ] ;;
    1) return 0 ;;
    *) return 1 ;;
  esac
}

# --- --finish -------------------------------------------------------------------------------------------
_rk_finish() {
  _rk_gate --finish
  # An unfinished restore owns the key files, and since add refuses during one (R13-R1) a rollback or finish
  # over it strands the store; finish the restore first (R14-K1).
  [ ! -e "$CFG/.restore-pending" ] \
    || agsec_die "a restore has not finished. Nothing was changed." 1 "agent-secrets setup --restore" "Finish it first with"
  if [ -e "$STAGE/rolledback" ] || [ -e "$STAGE/rollingback" ]; then
    agsec_die "a rollback has not finished; there is no rekey to close. Nothing was changed." 1 "agent-secrets rekey --rollback" "Finish it with"
  fi
  [ -e "$STAGE/swapped" ] || agsec_die "no finished rekey to close (run agent-secrets rekey first). Nothing was changed."
  _rk_exclusive
  if ! _rk_live_is_pq || ! _rk_live_ok; then
    agsec_die "the live keys are not the re-keyed set ($(_rk_class)), or age.key alone does not open the store — not deleting the previous key. Run: agent-secrets doctor"
  fi
  _rk_kc_ok \
    || agsec_die "the Keychain holds the previous key, or could not be read (locked?), so nothing was deleted (receive reads the Keychain). Unlock it if needed, then retry the Keychain step first:  agent-secrets rekey"
  ui_title "agent-secrets rekey --finish"
  ui_say "This deletes the previous key ($LEGACY) and the staging area."
  ui_say "Afterwards rekey --rollback is refused. Your saved OLD recovery key still opens old backups."
  ui_confirm "Delete the previous key now?" n || agsec_canceled "kept the previous key; nothing was changed" "agent-secrets rekey --finish" "Finish later with"
  local lock; lock="$(_store_lock_dir)"; _store_lock "agent-secrets rekey --finish"
  _rk_live_ok || { agsec_unlock "$lock"; agsec_die "the store changed and age.key alone no longer opens it — nothing was deleted. Run: agent-secrets doctor"; }
  # The previous key first: interrupted in between, .rekey/swapped still lets a re-run of --finish finish.
  rm -f "$LEGACY"; _rk_drop_stage
  agsec_unlock "$lock"
  ui_ok "rekey finished: previous key deleted; rollback is no longer possible"
}

case "$MODE" in
  check)    _rk_check ;;
  rekey)    _rk_run ;;
  rollback) _rk_rollback ;;
  finish)   _rk_finish ;;
esac
