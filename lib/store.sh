# shellcheck shell=bash
# lib/store.sh — sops+age secret store.
# Assumes common.sh is already sourced by the entry script. Names-only: store_extract and
# store_exec are the sole value-outs (JIT injection). No secret VALUE ever reaches stdout/log/argv.

# --- internal helpers -----------------------------------------------------------
# SOPS_AGE_KEY_CMD selector path (defined by keychain.sh::age_key_cmd_path; fall back to the
# frozen literal so store.sh works even when keychain.sh is not sourced — same value either way).
_store_keycmd_path() {
  if declare -F age_key_cmd_path >/dev/null 2>&1; then age_key_cmd_path
  else printf '%s\n' "$(agsec_config_dir)/age-key-cmd.sh"; fi
}
# The caller's own key locators, captured once, before _store_export_key overwrites them for sops (SR-2).
# A run child gets these back, not the store's: the store key is for the sops process alone. Not exported,
# and the guard keeps a second source of this file from capturing the values we set ourselves.
if [ -z "${_STORE_CALLER_SAVED:-}" ]; then
  _STORE_CALLER_SAVED=1
  _STORE_CALLER_KEY_FILE_SET="${SOPS_AGE_KEY_FILE+1}" _STORE_CALLER_KEY_FILE="${SOPS_AGE_KEY_FILE-}"
  _STORE_CALLER_KEY_CMD_SET="${SOPS_AGE_KEY_CMD+1}" _STORE_CALLER_KEY_CMD="${SOPS_AGE_KEY_CMD-}"
fi
_store_export_key() {
  SOPS_AGE_KEY_CMD="$(_store_keycmd_path)"; export SOPS_AGE_KEY_CMD
  # Belt-and-suspenders for an unexpectedly-OLD sops (SOPS_AGE_KEY_CMD landed in sops v3.10.0; the
  # feedback's BLOCKER #4 was a 3.9.4 that silently ignored KEY_CMD → the store looked "unreadable").
  # Also point at the 0600 key file: sops ≥3.11 pools every identity source and tolerates a failing
  # KEY_CMD, while a pre-3.10 sops ignores the unknown KEY_CMD and decrypts via KEY_FILE. Our KEY_CMD
  # selector always exits 0 (Keychain || file), which also covers the fragile 3.10.0–3.10.2 early-return
  # window. Same key either way. This keeps a CLASSICAL (X25519) store readable across that whole sops
  # range; a post-quantum (hybrid) store needs sops >= 3.12.1 whichever source supplies the key, because
  # older sops links an age that cannot parse the hybrid identity or its stanza (DEPS_SOPS_PQ_MIN).
  local _kf; _kf="$(agsec_age_key_file)"
  if [ -s "$_kf" ]; then SOPS_AGE_KEY_FILE="$_kf"; export SOPS_AGE_KEY_FILE; fi
}

# Age public recipients: primary (required) + recovery (optional). Public keys — safe in argv.
# rc 1 = no age.pub (silent). rc 3 = a recipient set that would weaken or strand the store, refused with
# a message naming the fix:
#   * age.pub holds more than one key line (the lines are joined with no comma; sops: "invalid checksum")
#   * age.pub is not the public half of age.key (an encrypt to it locks the key out — the restore strand)
#   * one public key is post-quantum and the other classical: sops accepts the mix, and the classical
#     key alone would then open the store (age itself refuses to mix them, R§4.3)
# The "Fix:" a refusal prints. While a rekey or rollback is unfinished the key files legitimately disagree
# and only resuming it repairs them; editing them by hand (as the default fixes say) can drop a recipient.
_store_fix() {  # DEFAULT_FIX
  if [ -e "$(agsec_config_dir)/.restore-pending" ]; then
    printf 'Fix: a restore is unfinished; finish it first: agent-secrets setup --restore'
  else case "$(store_rekey_state)" in
    rollback) printf 'Fix: a rollback is unfinished; finish it first: agent-secrets rekey --rollback' ;;
    midswap)  printf 'Fix: a rekey is unfinished; resume it first: agent-secrets rekey' ;;
    *)        printf 'Fix: %s' "$1" ;;
  esac; fi
}

# Where a rekey stands, from the files alone (the test `rekey --check` reports): rollback = a rollback has
# not finished; midswap = live keys are partly changed (the previous key is set aside, or the staged key is
# already age.key); staged = staged only, nothing live changed (a declined save; .rekey/ may be resumed or
# discarded); swapped = re-keyed, --finish pending; none.
store_rekey_state() {
  local cfg st; cfg="$(agsec_config_dir)"; st="$cfg/.rekey"
  if [ -e "$st/rolledback" ] || [ -e "$st/rollingback" ]; then echo rollback
  elif [ -e "$st/swapped" ]; then echo swapped
  elif [ -d "$st" ] && { [ -s "$cfg/age.key.legacy" ] || cmp -s "$st/age.key" "$(agsec_age_key_file)"; }; then echo midswap
  elif [ -d "$st" ]; then echo staged
  else echo none; fi
}

_store_recipients() {
  local pub rec kf p r derived
  # An unfinished restore: the public keys may not match the store yet (a run stopped before it wrote
  # recovery.pub), and re-encrypting now could drop the saved recovery key for good (R13-R1). Refuse.
  if [ -e "$(agsec_config_dir)/.restore-pending" ]; then
    agsec_warn "the public keys may not match the store yet. $(_store_fix "agent-secrets setup --restore")"
    return 3
  fi
  pub="$(agsec_age_pub_file)"; rec="$(agsec_config_dir)/recovery.pub"; kf="$(agsec_age_key_file)"
  [ -s "$pub" ] || return 1
  if [ "$(grep -c '[^[:space:]]' "$pub" 2>/dev/null)" -gt 1 ]; then
    agsec_warn "$pub holds more than one line; it must hold only your public key. $(_store_fix "age-keygen -y $kf > $pub")"
    return 3
  fi
  p="$(tr -d '[:space:]' <"$pub")"
  if [ -s "$kf" ] && [ "$(grep -c '^AGE-SECRET-KEY-' "$kf" 2>/dev/null)" -gt 1 ]; then
    agsec_warn "$kf holds more than one private key; it must hold only yours (age-keygen -y would print a public key for each, so age.pub can never match). $(_store_fix "keep only the key whose public half is in $pub")"
    return 3
  fi
  if [ -s "$kf" ]; then
    # An unreadable key (or an age too old for its class) skips this check; decrypt reports that itself.
    derived="$(age-keygen -y "$kf" 2>/dev/null | tr -d '[:space:]')" || derived=""
    if [ -n "$derived" ] && [ "$derived" != "$p" ]; then
      agsec_warn "$pub is not the public key of $kf, so encrypting to it would lock your key out of the store. $(_store_fix "age-keygen -y $kf > $pub")"
      return 3
    fi
  fi
  if [ -s "$rec" ]; then
    r="$(tr -d '[:space:]' <"$rec")"
    if [ "$(grep -c '[^[:space:]]' "$rec" 2>/dev/null)" -gt 1 ] || case "$r" in *,*) true ;; *) false ;; esac; then
      agsec_warn "$rec holds more than one key; it must hold only your recovery public key (one age1… line). $(_store_fix "put back the recovery.pub you saved, or remove $rec to encrypt to your key only")"
      return 3
    fi
    if [ "$(store_key_class "$p")" != "$(store_key_class "$r")" ]; then
      agsec_warn "your public key is $(store_key_class "$p") but $rec is $(store_key_class "$r"); a store must not mix post-quantum and classical keys (the classical key alone would open it). $(_store_fix "put back the recovery.pub that matches your key, or remove $rec to encrypt to your key only")"
      return 3
    fi
    # A recovery key the store is not wrapped to would silently replace the one the user saved, at the
    # next add. Exempt: the staged pair of a rekey that was interrupted after its public-key swap.
    local recorded staged=""
    recorded="$(store_recorded_recipients)"
    [ -s "$(agsec_config_dir)/.rekey/recovery.pub" ] && staged="$(tr -d '[:space:]' <"$(agsec_config_dir)/.rekey/recovery.pub")"
    if [ -n "$recorded" ] && ! grep -qxF -- "$r" <<<"$recorded" && [ "$r" != "$staged" ]; then
      agsec_warn "$rec is not a recipient of your store, so the next add would drop the recovery key you saved and encrypt to this one instead. $(_store_fix "put back the recovery.pub you saved, or remove $rec to encrypt to your key only")"
      return 3
    fi
    p="$p,$r"
  fi
  printf '%s\n' "$p"
}

# The recipients recorded in the store file itself, one per line (public data, readable with no key).
store_recorded_recipients() {
  local sf; sf="$(agsec_store_file)"
  [ -s "$sf" ] || return 0
  LC_ALL=C sed -n 's/^sops_age__list_[0-9]*__map_recipient=//p' "$sf"
}

# Key class of one age recipient string: pq (post-quantum hybrid) | classical | other.
store_key_class() {
  case "${1:-}" in
    age1pq1*|age1tagpq1*) printf 'pq\n' ;;
    age1*)                printf 'classical\n' ;;
    *)                    printf 'other\n' ;;
  esac
}
# 0 iff a local public key or a recipient recorded in the store is post-quantum. Reads public data only.
# The same rule as store_key_class (age1pq1 and age1tagpq1), on whitespace-trimmed values.
store_any_hybrid() {
  local f r
  for f in "$(agsec_age_pub_file)" "$(agsec_config_dir)/recovery.pub"; do
    [ -s "$f" ] || continue
    while IFS= read -r r || [ -n "$r" ]; do
      [ "$(store_key_class "$(printf '%s' "$r" | tr -d '[:space:]')")" = pq ] && return 0
    done <"$f"
  done
  while IFS= read -r r; do
    [ "$(store_key_class "$(printf '%s' "$r" | tr -d '[:space:]')")" = pq ] && return 0
  done < <(store_recorded_recipients)
  return 1
}

# NAME=value lines in a plaintext dotenv FILE (0 when it cannot be read).
_store_count_entries() { local c; c="$(LC_ALL=C /usr/bin/grep -c '^[A-Za-z_][A-Za-z0-9_]*=' "$1" 2>/dev/null)"; printf '%s\n' "${c:-0}"; }

# Overwrite-and-remove staged plaintext temps (FileVault gives cryptographic erasure on rm).
# Variadic so a signal trap can shred every temp (decrypted store, filtered copy, new ciphertext).
_store_shred() { local f; for f in "$@"; do [ -e "$f" ] && rm -f "$f"; done; return 0; }

# Encrypt plaintext dotenv FILE to OUT for an exact recipient list. `--config /dev/null` stops sops from
# searching the CALLER's cwd and its parents for a .sops.yaml: a foreign project's config either has no
# matching rule (encrypt exits 1, so add/receive/setup fail inside that project) or carries a catch-all
# `encrypted_regex` that matches no key, and then sops exits 0 with the values in PLAINTEXT. The
# recipients are always passed explicitly, so no creation rule is ever needed here.
_store_encrypt() {
  _store_sops_encrypt_env sops --config /dev/null -e --unencrypted-suffix "$_STORE_NO_SUFFIX" \
    --input-type dotenv --output-type dotenv --age "$1" "$2" >"$3"
}

# sops leaves any key ending in its default unencrypted_suffix (`_unencrypted`) in PLAINTEXT, with or
# without a config, and v0.1.3 stored such a NAME that way. A suffix no valid NAME can end in ('=') makes
# sops encrypt every entry; it is recorded in the file's metadata, which sops 3.10 and later read back.
_STORE_NO_SUFFIX='='

# Run an encrypting sops with no key source but the --age flag. `--config /dev/null` covers .sops.yaml
# only: sops also takes extra key groups from these variables on every encrypt (a PGP fingerprint, a KMS
# ARN, a Vault URI, a remote keyservice), and each one alone would open the store, classical whatever
# the age keys are. A sops user's shell profile commonly exports SOPS_PGP_FP or SOPS_KMS_ARN.
_store_sops_encrypt_env() {
  env -u SOPS_PGP_FP -u SOPS_KMS_ARN -u SOPS_GCP_KMS_IDS -u SOPS_AZURE_KEYVAULT_URLS -u SOPS_VAULT_URIS \
    -u SOPS_HUAWEICLOUD_KMS_IDS -u SOPS_KEYSERVICE -u SOPS_ENABLE_LOCAL_KEYSERVICE -u SOPS_AGE_RECIPIENTS \
    -u SOPS_CONFIG "$@"
}

# Number of key groups in a sops dotenv FILE that are not age (pgp, kms, gcp_kms, azure_kv, hc_vault, …).
store_foreign_key_groups() {  # [FILE]
  local f="${1:-$(agsec_store_file)}"
  [ -s "$f" ] || { printf '0\n'; return 0; }
  LC_ALL=C sed -n 's/^\(sops_[a-z0-9_]*__list_[0-9]*\)__map_.*/\1/p' "$f" 2>/dev/null | grep -v '^sops_age__' | sort -u | grep -c . || true
}

# 0 iff sops dotenv FILE has a sops MAC and every entry line is a whole sops ciphertext value,
# NAME=ENC[AES256_GCM,data:…,iv:…,tag:…,type:…]. A prefix test is not enough: a plaintext value may itself
# begin with "ENC[". A comment line must be a sops-encrypted comment (#ENC[…]); a hand-added plaintext
# comment could hold a secret. sops metadata (sops_*) and blank lines are skipped. Reads no value.
store_file_is_ciphertext() {  # FILE
  local enc='ENC\[AES256_GCM,data:[^],]*,iv:[^],]+,tag:[^],]+,type:[a-z]+\]$'
  /usr/bin/grep -q '^sops_mac=ENC\[AES256_GCM,' "$1" 2>/dev/null || return 1
  # grep reads a line only up to its first NUL, so a NUL could hide a plaintext entry behind it (R8-S1).
  /usr/bin/perl -ne 'exit 1 if /\0/' "$1" 2>/dev/null || return 1
  # One grep, no pipe: a pipeline under pipefail turned the second grep's early exit (SIGPIPE in the
  # first) into "every line is ciphertext", so a large store with one plaintext line was pushed. And only
  # its "no line left over" (exit 1) means ciphertext: a grep error (exit 2, a PATH grep that cannot run
  # the pattern) must not read as success (G-r7). /usr/bin/grep, never whatever grep is first on PATH.
  local rc=0; /usr/bin/grep -vqE "^$|^sops_|^([A-Za-z_][A-Za-z0-9_]*=|#)$enc" "$1" 2>/dev/null || rc=$?
  [ "$rc" -eq 1 ]
}

# Encrypt plaintext dotenv read from STDIN to OUT for an EXACT recipient list, with no plaintext file:
# `sops -d … | _store_reencrypt <recips> <out>`. A fresh data key every time, and the output carries
# exactly RECIPIENTS whatever the input was wrapped to (never `sops updatekeys`, which keeps the old
# data key, nor `sops rotate`, whose --rm-age is a delta that keeps any recipient it was not told
# about). Needs sops >= 3.10.0 (stdin encrypt); the caller runs it under pipefail and checks a digest,
# because a decrypt that dies mid-stream would otherwise feed a truncated plaintext.
_store_reencrypt() {  # RECIPIENTS OUT
  _store_sops_encrypt_env sops --config /dev/null encrypt --unencrypted-suffix "$_STORE_NO_SUFFIX" \
    --input-type dotenv --output-type dotenv --filename-override secrets.env --age "$1" >"$2"
}

# 0 iff OUT (a sops dotenv) carries ciphertext for every entry: a sops MAC, no key group but age, no
# non-metadata line without an ENC[ value, and each NAME in the plaintext FILE present as NAME=ENC[…].
# Reads names only.
_store_assert_ciphertext() {
  local plain="$1" out="$2" n
  store_file_is_ciphertext "$out" || return 1
  [ "$(store_foreign_key_groups "$out")" -eq 0 ] || return 1
  while IFS= read -r n; do
    grep -q "^${n}=ENC\[AES256_GCM," "$out" || return 1
  done < <(LC_ALL=C sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p' "$plain")   # bytes: a non-UTF-8 value must not stop it
  return 0
}

# Decrypt sops dotenv STORE to stdout with the identities in KEYFILE and nothing else. Unsetting the
# SOPS_AGE_* variables is not enough: sops also loads its default keys.txt (under $XDG_CONFIG_HOME or
# ~/Library/Application Support) and ~/.ssh/id_ed25519 / id_rsa, so HOME and XDG_CONFIG_HOME point at an
# empty directory for this one process. VALUES on stdout: callers digest or re-encrypt, never print.
store_decrypt_with() {  # KEYFILE STORE
  local empty rc=0
  empty="$(mktemp -d "${TMPDIR:-/tmp}/agsec-nokeys.XXXXXX")" || return 1
  env -u SOPS_AGE_KEY -u SOPS_AGE_KEY_CMD -u SOPS_AGE_SSH_PRIVATE_KEY_FILE -u SOPS_AGE_SSH_PRIVATE_KEY_CMD -u SOPS_KEYSERVICE \
    HOME="$empty" XDG_CONFIG_HOME="$empty" SOPS_AGE_KEY_FILE="$1" \
    sops --config /dev/null -d --input-type dotenv --output-type dotenv "$2" || rc=$?
  rmdir "$empty" 2>/dev/null || true
  return "$rc"
}

# Every sops call here passes `--config /dev/null`: decrypting also loads a .sops.yaml found in the cwd or
# its parents, and an unparsable one there (any project's) made list, run and restore fail.
# Decrypt the whole store to a plaintext dotenv on stdout (VALUES present — internal use only,
# never surfaced to a terminal; consumers are store_has/store_names/store_add which never echo).
_store_decrypt() {
  agsec_no_core
  _store_export_key
  sops --config /dev/null -d --input-type dotenv --output-type dotenv "$(agsec_store_file)"
}

# --- public interface --------------------------------------------------------
store_init() {
  agsec_secure_umask
  agsec_require age; agsec_require sops
  local cfg; cfg="$(agsec_config_dir)"; mkdir -p "$cfg"; chmod 700 "$cfg" 2>/dev/null || true
  local recips rrc=0; recips="$(_store_recipients)" || rrc=$?
  [ "$rrc" -ne 3 ] || agsec_die "store_init: refusing to write the store config (see above)"
  [ "$rrc" -eq 0 ] || agsec_die "store_init: missing age public key $(agsec_age_pub_file) — wizard must write it first"
  case "$recips" in *,*) : ;; *) agsec_warn "recovery.pub absent — encrypting to the primary age key only";; esac
  # .sops.yaml (2 recipients) — the committed recipient record + interactive `sops` edit config.
  local sops_cfg; sops_cfg="$(agsec_sops_config)"
  printf 'creation_rules:\n  - path_regex: secrets\\.env$\n    age: "%s"\n' "$recips" \
    | agsec_atomic_write "$sops_cfg" 600 || agsec_die "store_init: cannot write $sops_cfg"
  # manifest.toml header (values-free metadata; store_add appends rows).
  local man; man="$(agsec_manifest_toml)"
  [ -f "$man" ] || printf '# agent-secrets credential manifest (values-free)\n' >"$man"
  # Creates the encrypted store on first run (canary is the seed entry). An existing store we cannot
  # decrypt must not be mistaken for "no canary yet" and re-seeded.
  local crc=0; store_canary_insert || crc=$?
  [ "$crc" -ne 2 ] || agsec_die_undecryptable
  [ "$crc" -eq 0 ] || return "$crc"
  _store_export_key
}

# sops keeps its own data in the store under names that start with sops_ and refuses to encrypt an entry of
# that name. In lower case only: SOPS_X is an ordinary name to it.
_STORE_RESERVED_NAME="names that start with sops_ are used by the encrypted store itself (sops), so a secret cannot have one. Nothing was stored. Choose another name."

# How store_add stops once its signal traps are armed. The traps go before the unlock (a caller's, like
# receive's, come back): they unlock too, and a signal after the unlock would then remove the lock another
# process has just taken. The variables are store_add's. A kill in between leaves a lock whose owner is dead,
# which the next writer clears.
_store_add_abort() {  # MSG
  # shellcheck disable=SC2154  # store_add's locals
  _store_shred "$plain" "$plain.f" "$new"
  trap - INT TERM HUP QUIT
  [ -z "$_prev_traps" ] || eval "$_prev_traps"
  agsec_unlock "$lock"
  agsec_die "$1"
}

# The longest value store_add takes, in bytes.
_STORE_VALUE_MAX=65536

# Upsert NAME with a one-line value from STDIN. Value never touches argv; plaintext is staged
# only in a 0600 temp under the config dir and shredded. Manifest row appended if absent.
store_add() {
  local name="${1:?store_add: NAME required}"
  case "$name" in [A-Za-z_]*[!A-Za-z0-9_]* | [!A-Za-z_]*) agsec_die "store_add: invalid name '$name'";; esac
  case "$name" in sops_*) agsec_die "$_STORE_RESERVED_NAME" 2 ;; esac
  agsec_secure_umask
  # perl reads the value because bash's read drops NUL bytes silently, which stored a shortened value as if
  # it were whole (LC-10). The value goes from perl's pipe into this variable, never argv; it is one line, so
  # $(…) strips nothing from it. A line that ended in CRLF loses its CR (a stored trailing CR breaks any HTTP
  # header it lands in); a value read at EOF with no newline is kept byte for byte.
  # Fail CLOSED on a multi-line value too: storing only its first line would be a silent truncation. perl
  # stops at the second line or past the size limit, so an endless input is refused, not read.
  # The limit: the system caps a program's arguments and environment together (about 1 MB on a Mac), so one
  # huge value, usually the wrong file on the pipe, would make every later `run` fail to start anything.
  local value="" vrc=0
  # shellcheck disable=SC2016  # $l, $c and $max belong to perl
  value="$(/usr/bin/perl -e 'binmode STDIN; binmode STDOUT; my ($max, $l, $c) = (shift, "");
    while (defined($c = getc STDIN)) { $l .= $c; last if $c eq "\n"; exit 5 if length($l) > $max + 1 }
    exit 3 if $l =~ /\n\z/ && defined(getc STDIN); exit 4 if $l =~ /\0/; $l =~ s/\r?\n\z//;
    exit 5 if length($l) > $max; print $l' "$_STORE_VALUE_MAX" 2>/dev/null)" || vrc=$?
  case "$vrc" in
    0) ;;
    3) unset value
       agsec_die "add takes a SINGLE-LINE value (received more than one line). A single-line value is what 'run' can inject as an env var; multi-line secrets are not supported yet, and share and receive refuse them too." 2 ;;
    4) unset value
       agsec_die "add cannot store a value containing a NUL byte: an environment variable cannot hold one, so the value would be stored changed. Nothing was stored." 2 ;;
    5) unset value
       agsec_die "add cannot store a value of more than $((_STORE_VALUE_MAX / 1024)) KB: 'run' puts every stored value in the environment of the program it starts, which has a size limit. Nothing was stored. Check that the right file or variable is on the pipe." 2 ;;
    *) unset value; agsec_die "store_add: could not read the value from stdin (perl exit $vrc). Nothing was stored." ;;
  esac
  # Fail CLOSED on the two characters `\n`: sops's dotenv parser turns them into a real newline, and dotenv
  # has no escape for them, so the value would be stored changed (a multi-line value) and still reported as
  # stored. Measured on sops 3.13.2: no other backslash sequence is rewritten.
  case "$value" in *'\n'*)
    unset value
    agsec_die "add cannot store a value containing the two characters \\n (backslash, n): the store's format would turn them into a line break, changing the value. If they stand for line breaks this is a multi-line secret, which agent-secrets does not store yet." 2 ;;
  esac
  # Fail CLOSED on an EMPTY value: a `curl … | bash` (EOF'd pipe) or a mis-piped caller would otherwise
  # store ANTHROPIC_API_KEY= silently and report "✓ stored", and apiKeyHelper would then feed Claude an
  # empty credential (auth breaks with no diagnostic). A real secret is never empty; the canary
  # placeholder + receive both pipe non-empty values, so this rejects only the accidental-empty case.
  if [ -z "$value" ]; then
    unset value
    # Inside an agent session the LOUD line must carry the real remedy (F7): pre-fix, "got end of
    # input" dominated while the actual fix — a real terminal, or piping from an EXISTING variable —
    # sat in add.sh's quiet note:. Same refusal, same exit code; only the diagnosis changed.
    if agsec_in_agent_session; then
      agsec_die "no value arrived on STDIN — this agent session has no usable TTY for a hidden prompt. Ask the USER to run 'agent-secrets add $name' in a real terminal, or pipe from an EXISTING variable/file (never a literal in the command)." 2
    fi
    # The feedback failure: a user pasted `printf '%s' "$YOUR_REAL_ANTHROPIC_KEY" | agent-secrets add …`
    # verbatim; the unset placeholder made stdin empty. Name the docs-literal cause AND the hidden-prompt
    # escape hatch (no pipe) — never just "got end of input", which reads as a plumbing bug.
    agsec_die "add takes a NON-EMPTY single-line value on STDIN (got end of input). If you copied a command from the docs, replace the placeholder (e.g. \$YOUR_REAL_KEY) with your real value first — or run 'agent-secrets add $name' with NO pipe for a hidden prompt." 2
  fi
  local store lock plain new=""; store="$(agsec_store_file)"; lock="$(_store_lock_dir)"
  # Read-modify-write under one lock: two concurrent adds would otherwise each decrypt the same old
  # store and the second commit would drop the first one's name.
  _store_lock "agent-secrets add $name"
  # The recipients are read UNDER the lock too. Read before it, an add that waited on a rekey or a
  # rollback would commit the store to the key pair that swap just retired.
  local recips rrc=0; recips="$(_store_recipients)" || rrc=$?
  [ "$rrc" -ne 3 ] || { agsec_unlock "$lock"; agsec_die "store_add: refusing to re-encrypt the store (see above); nothing was changed"; }
  [ "$rrc" -eq 0 ] || { agsec_unlock "$lock"; agsec_die "store_add: no age recipients (run setup)"; }
  # recovery.pub gone while the store is still wrapped to another key: this add drops that key, so say it
  # (LC-02). Not a refusal: removing recovery.pub is the documented way to encrypt to one key only.
  local drops=0
  case "$recips" in *,*) ;; *) [ -z "$(store_recorded_recipients | grep -vxF -- "$recips" || true)" ] || drops=1 ;; esac
  # A whole-store plaintext left by an add that died uncatchably (SIGKILL, a crash): only an add writes these
  # names, and we hold the store lock, so none belongs to a live run. Its own prefix keeps receive's temps out.
  rm -f "$(agsec_config_dir)"/.agsec-add.?????? "$(agsec_config_dir)"/.agsec-add.??????.f
  plain="$(mktemp "$(agsec_config_dir)/.agsec-add.XXXXXX")" \
    || { agsec_unlock "$lock"; agsec_die "store_add: cannot create a temp file in $(agsec_config_dir)"; }
  # Shred the whole-store plaintext (+ transient copies) on a signal: without this, a signal between
  # decrypt and the final shred strands every secret VALUE in cleartext under the config dir. QUIT too: bash
  # 3.2 dies on an untrapped SIGQUIT (Ctrl-\) at once (R8-R1). Each handler first ignores further signals: a
  # second one after the unlock would unlock again (see _store_add_abort).
  local _prev_traps; _prev_traps="$(trap -p INT TERM HUP QUIT)"   # the caller's, put back at the end
  trap 'trap "" INT TERM HUP QUIT; _store_shred "$plain" "$plain.f" "$new"; agsec_unlock "$lock"; exit 130' INT
  trap 'trap "" INT TERM HUP QUIT; _store_shred "$plain" "$plain.f" "$new"; agsec_unlock "$lock"; exit 143' TERM
  trap 'trap "" INT TERM HUP QUIT; _store_shred "$plain" "$plain.f" "$new"; agsec_unlock "$lock"; exit 129' HUP
  trap 'trap "" INT TERM HUP QUIT; _store_shred "$plain" "$plain.f" "$new"; agsec_unlock "$lock"; exit 131' QUIT
  # The plaintext must never lose entries between the decrypt and the encrypt: a temp deleted or emptied
  # mid-add (doctor's leftover advice followed at the wrong moment, R9-R1) would otherwise re-encrypt the
  # store to the new entry alone and report it stored. Count the entries, read the temp fail-closed (only
  # grep's 0/1 exits), and refuse to encrypt fewer than the store held.
  local n0=0 grc=0 had=0
  if [ -f "$store" ]; then
    _store_decrypt >"$plain" 2>/dev/null || _store_add_abort "store_add: cannot decrypt store (custody/key problem — run doctor)"
    n0="$(_store_count_entries "$plain")"
    had="$(LC_ALL=C /usr/bin/grep -c "^${name}=" "$plain" 2>/dev/null || true)"; had="${had:-0}"
    LC_ALL=C /usr/bin/grep -v "^${name}=" "$plain" >"$plain.f" 2>/dev/null || grc=$?
    if [ "$grc" -gt 1 ] || ! mv -f "$plain.f" "$plain"; then
      _store_add_abort "store_add: the decrypted copy could not be read back — live store unchanged"
    fi
  fi
  if ! printf '%s=%s\n' "$name" "$value" 2>/dev/null >>"$plain"; then
    unset value; _store_add_abort "store_add: could not write the decrypted copy — live store unchanged"
  fi
  unset value
  # Exactly the store's entries, less the one being replaced, plus the new one (R10-R2).
  [ "$(_store_count_entries "$plain")" -eq "$((n0 - had + 1))" ] \
    || _store_add_abort "store_add: the decrypted copy lost entries while add ran — live store unchanged"
  new="$(agsec_tmp_sibling "$store")" \
    || _store_add_abort "store_add: cannot create a temp file next to $store"
  _store_encrypt "$recips" "$plain" "$new" \
    || _store_add_abort "store_add: sops encrypt failed"
  # Fail CLOSED unless every value really is ciphertext: the commit below is the only thing that can
  # replace the live store, so an encrypt that "succeeded" with plaintext must never reach it.
  _store_assert_ciphertext "$plain" "$new" \
    || _store_add_abort "store_add: sops output is not fully encrypted — refusing to replace the store (live store unchanged)"
  _store_shred "$plain"
  agsec_commit "$new" "$store" 600 || _store_add_abort "store_add: cannot replace $store"
  [ "$drops" -eq 0 ] || agsec_warn "$(agsec_config_dir)/recovery.pub is missing, so the store is now encrypted to your key only: a recovery key you saved no longer opens it (it still opens backups pushed before this)."
  # The secret is stored once the commit lands. A manifest row that cannot be written is metadata only: it
  # must not turn a stored secret into exit 1 (a caller would retry and hit the name collision) or skip
  # the trap reset and the unlock below.
  _store_manifest_upsert "$name" \
    || agsec_warn "stored $name, but could not update $(basename "$(agsec_manifest_toml)") (its row is metadata only)"
  # Traps first: a signal after the unlock must not remove a lock another process has since taken.
  trap - INT TERM HUP QUIT
  [ -z "$_prev_traps" ] || eval "$_prev_traps"   # a caller (receive) keeps its own handlers
  agsec_unlock "$lock"
}

_store_lock_dir() { printf '%s\n' "$(agsec_config_dir)/.store.lock"; }
# Every writer of the store or the manifest holds this lock. RECOVERY_CMD may be empty.
_store_lock() {  # RECOVERY_CMD
  agsec_lock "$(_store_lock_dir)" 10 && return 0
  local cfg; cfg="$(agsec_config_dir)"
  [ -w "$cfg" ] || agsec_die "Couldn't write in $cfg: the folder is missing or read-only. Check its owner and mode: ls -ld $cfg"
  agsec_fail conflict "Couldn't lock the store: another agent-secrets process is writing it." "${1:-}" "Retry"
}

# Multi-line values (PEM/JSON blobs) are NOT supported in v0.1 and this REFUSES them. sops dotenv can't
# hold raw newlines; the base64-round-trip workaround corrupted the value across multiple paths — `run`
# needed a decode prelude (BSD-only `base64 -D`), `share` re-transmitted the base64 string (the recipient
# then injected base64, not the bytes), and the encoding flag was never cleared on a single-line
# overwrite. Rather than ship a subtly-broken encoding, the supported unit is a single-line secret
# injected as an env var; multi-line/file secrets are a v0.2 item (proper file materialization, not env
# encoding). No production caller: receive refuses multi-line values itself. Kept as the named, fail-closed
# (exit 2) entry point that tests/foundation.bats and tests/store.bats pin.
store_add_multiline() {
  local name="${1:-}"
  agsec_die "multi-line secrets are not supported in ${AGENT_SECRETS_VERSION:-v0.1} — they cannot round-trip through run/share. Store a SINGLE-LINE value${name:+ for $name}, or keep a multi-line/file secret outside agent-secrets for now." 2
}

# Append a values-free manifest.toml row if NAME is not already present. Re-adding a NAME is a rotation, so
# an existing row gets a fresh rotate_by and keeps every other field. The caller holds the store lock and has
# already replaced the store, so it turns a failure here into a warning, never a failed add (LC-12).
_store_manifest_upsert() {
  local name="$1" man rotate
  man="$(agsec_manifest_toml)"; [ -f "$man" ] || return 0
  rotate="$(date -v+"${AGENT_SECRETS_ROTATE_DAYS_DEFAULT}"d +%F 2>/dev/null || echo unknown)"
  # The whole line, as the row updater reads it: a hand-edited row it cannot change gets a new row after it.
  if grep -qxF -- "name = \"$name\"" "$man" 2>/dev/null; then
    # A value written here replaces a received one, so the row stops saying it came from a peer (receive
    # records that itself, after its own store_add).
    if grep -qxF -- "$name" <<<"$(store_received_names)"; then
      _store_manifest_set_fields "$name" "source=sops:secrets.env" "direction=" \
        || agsec_warn "could not update the source of $name in $(basename "$man")"
    fi
    [ "$rotate" != unknown ] || return 0
    _store_manifest_set_fields "$name" "rotate_by=$rotate" \
      || agsec_warn "could not refresh rotate_by for $name in $(basename "$man")"
    return 0
  fi
  { printf '\n[[credential]]\nname = "%s"\nplatform = ""\nsource = "sops:secrets.env"\n' "$name"
    printf 'scope = ""\nrotate_by = "%s"\nused_by = []\nsurface = ""\n' "$rotate"; } 2>/dev/null >>"$man"
}

# Names whose value came from a colleague's envelope, one per line (names only; no key needed). `untyped` leaves
# out those the user typed at receive's prompt. rc 1 = the manifest is there but cannot be read.
store_received_names() {  # [untyped]
  local man; man="$(agsec_manifest_toml)"; [ -e "$man" ] || return 0
  [ -r "$man" ] || return 1
  # Read as TOML allows it (indented, either quote, any key order), so a hand-edited row is not missed. The last
  # row of a name counts: that is the one `add` writes when it does not recognize an edited row.
  LC_ALL=C awk -v untyped="${1:-}" '
    function val(s) { sub(/^[^=]*=[[:space:]]*["\047]/, "", s); sub(/["\047].*$/, "", s); return s }
    function flush() { if (n != "") { if (!(n in src)) order[++c] = n; src[n] = f }; n = ""; f = "" }
    /^[[:space:]]*\[\[/ { flush() }
    /^[[:space:]]*["\047]?name["\047]?[[:space:]]*=/ { n = val($0) }
    /^[[:space:]]*["\047]?source["\047]?[[:space:]]*=/ { f = val($0) }
    END { flush(); for (i = 1; i <= c; i++) { f = src[order[i]]
      if (f ~ /^received:/ && !(untyped != "" && f ~ /^received:typed-/)) print order[i] } }' "$man"
}

# Every launch goes through store_exec or store_exec_supervised, and each calls this first: a colleague chose the
# name and value of a received setting (agsec_name_class), and the program would act on it. receive refuses them,
# so only a store filled before it did (0.1.4 and earlier) holds one. A manifest that cannot be read is refused too.
_store_exec_guard() {  # CMD
  local names n
  names="$(store_received_names)" \
    || agsec_die "not starting $1: cannot read $(agsec_manifest_toml), which says which secrets came from a colleague"
  while IFS= read -r n; do
    [ -n "$n" ] && [ "$(agsec_name_class "$n")" = setting ] || continue
    agsec_die "not starting $1: the store holds $n, received from a colleague, and programs read that variable as a setting. Store your own value over it first (then run works again)" 1 "agent-secrets add $n"
  done <<<"$names"
}

# In-place updater for the [[credential]] block whose `name = "NAME"`. For each FIELD=VALUE arg
# (shared_with|shared_at|direction|source), replace the existing `FIELD = "…"` line within that block
# if present, else append it at the end of the block's fields. Values-free (fingerprint + metadata,
# never a secret). Takes the store lock; _store_manifest_set_fields is the same rewrite without it.
store_manifest_set_sharing() {
  local name="${1:?store_manifest_set_sharing: NAME required}"; shift
  [ "$#" -ge 1 ] || agsec_die "store_manifest_set_sharing: at least one FIELD=VALUE required"
  local man; man="$(agsec_manifest_toml)"; [ -f "$man" ] || return 0
  local lock rc=0; lock="$(_store_lock_dir)"; _store_lock ""
  _store_manifest_set_fields "$name" "$@" || rc=$?
  agsec_unlock "$lock"
  case "$rc" in
    0) ;;
    1) agsec_die "store_manifest_set_sharing: cannot create a temp file" ;;
    *) agsec_die "store_manifest_set_sharing: manifest rewrite failed" ;;
  esac
}

# The rewrite behind store_manifest_set_sharing, for a caller that already holds the store lock.
# rc 0 = rewritten (or no manifest) · 1 = no temp file · 2 = the rewrite failed (manifest unchanged).
_store_manifest_set_fields() {  # NAME FIELD=VALUE...
  local name="$1"; shift
  local man; man="$(agsec_manifest_toml)"; [ -f "$man" ] || return 0
  # Join FIELD=VALUE pairs with a US (0x1f) separator — awk -v rejects an embedded newline.
  local fields="" pair
  for pair in "$@"; do fields="${fields}${pair}"$'\037'; done
  local tmp; tmp="$(mktemp "$(agsec_config_dir)/.agsec.XXXXXX")" || return 1
  if awk -v target="$name" -v fields="$fields" '
    BEGIN{
      n=split(fields, arr, "\037")
      for(i=1;i<=n;i++){ if(arr[i]=="") continue
        eq=index(arr[i],"="); fk[substr(arr[i],1,eq-1)]=substr(arr[i],eq+1) }
    }
    function flush(   i,k,last,line,replaced){
      if(bn==0) return
      if(istarget){
        last=bn; while(last>0 && buf[last] ~ /^[[:space:]]*$/) last--
        for(i=1;i<=last;i++){
          line=buf[i]; replaced=0
          for(k in fk){ if(line ~ ("^"k" = ")){ print k" = \""fk[k]"\""; done[k]=1; replaced=1; break } }
          if(!replaced) print line
        }
        for(k in fk){ if(!(k in done)) print k" = \""fk[k]"\"" }
        for(i=last+1;i<=bn;i++) print buf[i]
      } else { for(i=1;i<=bn;i++) print buf[i] }
      bn=0; istarget=0; delete done
    }
    /^\[\[credential\]\]/{ flush() }
    {
      buf[++bn]=$0
      if($0 ~ /^name = "/){ nm=$0; sub(/^name = "/,"",nm); sub(/".*/,"",nm); if(nm==target) istarget=1 }
    }
    END{ flush() }
  ' "$man" >"$tmp" && agsec_commit "$tmp" "$man"; then
    # agsec_commit, not mv: a manifest.toml symlinked into a dotfiles repo keeps its link and its mode.
    return 0
  fi
  rm -f "$tmp"
  return 2
}

# Strip every sharing line from manifest.toml: shared_with / shared_at / direction, and any
# source = "received:*" line (a plain source = "sops:…" line is kept). Values-free. Used by
# uninstall keep-mode so the retained store carries no colleague social graph (design §3.8).
# FILE without those lines, on stdout, for the purge and for backup. Lines are read as TOML allows them (indented,
# aligned, either quote), as store_received_names reads them, so a row an editor reformatted does not stay.
# Every other byte passes. Non-zero when FILE could not be read or the output not written in full.
store_manifest_strip_sharing() {  # FILE
  # shellcheck disable=SC2016  # $_ belongs to perl
  /usr/bin/perl -e 'open(my $f, "<", $ARGV[0]) or exit 1; binmode $f; binmode STDOUT;
    while (<$f>) {
      next if /^\s*(["\x27]?)(?:shared_with|shared_at|direction)\1\s*=/ || /^\s*(["\x27]?)source\1\s*=\s*["\x27]received:/;
      print or exit 1;
    }
    exit 1 if $f->error; close(STDOUT) or exit 1' "$1"
}
store_manifest_purge_sharing() {
  local man; man="$(agsec_manifest_toml)"; [ -f "$man" ] || return 0
  local lock; lock="$(_store_lock_dir)"; _store_lock ""
  local tmp; tmp="$(mktemp "$(agsec_config_dir)/.agsec.XXXXXX")" \
    || { agsec_unlock "$lock"; agsec_die "store_manifest_purge_sharing: cannot create a temp file"; }
  # agsec_commit, not mv: a linked manifest.toml keeps its link, and the file it leads to is the one cleaned.
  if ! store_manifest_strip_sharing "$man" >"$tmp" || ! agsec_commit "$tmp" "$man"; then
    rm -f "$tmp"; agsec_unlock "$lock"
    agsec_die "could not remove the names of who you shared with from $man; it is unchanged. Delete its shared_with, shared_at, direction and source = \"received:…\" lines yourself, or free some disk space and re-run"
  fi
  agsec_unlock "$lock"
}

agsec_die_undecryptable() {
  agsec_fail undecryptable "Couldn't decrypt the store at $(agsec_store_file)." "agent-secrets doctor" "Check key custody"
}

# Names, one per line. rc 0 = listed (possibly none) · 1 = no store file yet · 2 = the store exists but
# can't be decrypted, which callers must not read as "empty". sed drains its input, so a sops failure
# is sops's own, never SIGPIPE. Values stay inside the pipe.
store_names() {
  [ -f "$(agsec_store_file)" ] || return 1
  local err=/dev/null
  [ "${AGENT_SECRETS_DEBUG:-}" != 1 ] || err=/dev/stderr
  # pipefail in a subshell, not a PIPESTATUS read: under bash 3.2 a DEBUG trap (bats sets one; so does
  # bash-preexec) runs before the next statement and resets PIPESTATUS, which left the sed status empty.
  # Either side failing is rc 2, so sed's own failure fails closed too. LC_ALL=C: values are bytes, and
  # macOS sed in a UTF-8 locale stops at the first value that is not valid UTF-8, which cut the list short
  # and made every later name read as not stored (R11-R1, R11-X1).
  ( set -o pipefail
    _store_decrypt 2>"$err" | LC_ALL=C sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p' ) || return 2
}
# rc as store_names. A whole-line match in memory, not grep: under a pipefail caller an early-exit grep (-q,
# or ugrep at any first match) killed its printf writer with SIGPIPE on a long list, and a bash 3.2
# here-string needs a temp file; either way a stored NAME read as absent. The quoted NAME is literal.
store_has() {
  local want="${1:?store_has: NAME required}" hit
  hit="$(store_names)" || return $?
  case $'\n'"$hit"$'\n' in *$'\n'"$want"$'\n'*) return 0 ;; esac
  return 1
}

# Decrypt ONE entry to STDOUT — the JIT value-out (callers pipe into a helper, never a terminal).
store_extract() {
  local name="${1:?store_extract: NAME required}"
  agsec_no_core
  _store_export_key
  sops --config /dev/null -d --input-type dotenv --extract "[\"$name\"]" "$(agsec_store_file)"
}

# POSIX single-quote each argument and join with spaces. Parameter expansion, not $(sed): a command
# substitution would strip an argument's trailing newlines. The replacements are quoted variables
# because bash 3.2 and 5.x treat a backslash in an unquoted replacement differently.
_store_shquote() {
  local a out="" sq="'" rep="'\\''"
  for a in "$@"; do
    a=${a//"$sq"/"$rep"}
    out="$out '$a'"
  done
  printf '%s' "${out# }"
}

# The variables `run` decides itself and the store must never override (SR-1). sops exec-env lays store
# entries over the environment it was given, so anything passed through that environment loses to a stored
# entry of the same name. Each value therefore travels under a name of its own, AGSEC_PIN_<random>_<NAME>, and the
# `sh -c` string sets the real variable from it after injection and drops the copy.
# (Random, because `add` takes any name: a stored AGSEC_PIN_PATH would have replaced the PATH run decided.) It holds
# names only: it is argv, and a caller's proxy URL or key command can hold a password. `add` takes any name,
# because its caller chose it; `receive` refuses settings (agsec_name_class), AGSEC_* among them.
# PATH always; the proxy variables only while run's own egress bound is active (AGENT_SECRETS_EGRESS_PROXY
# set by egress_run): without the bound there is nothing to protect, and a no-egress run stays as it was.
_store_pin_names() {
  printf '%s\n' PATH
  [ -z "${AGENT_SECRETS_EGRESS_PROXY:-}" ] || printf '%s\n' HTTPS_PROXY HTTP_PROXY ALL_PROXY \
    https_proxy http_proxy all_proxy NO_PROXY no_proxy AGENT_SECRETS_EGRESS_PROXY
}
_store_pin() {  # NAME ISSET VALUE [warn] — adds to _STORE_PRELUDE
  local pin="AGSEC_PIN_${_STORE_PIN_TAG}_$1"
  # warn: say on stderr, by name and never by value, that a stored entry was set aside (SH-02).
  [ -z "${4:-}" ] || _STORE_PRELUDE="${_STORE_PRELUDE}[ \"\${$1-}\" = \"\${$pin-}\" ] || printf '%s\\n' 'WARN egress: the stored $1 is not injected while the allowlist is active (it would bypass the bound)' >&2; "
  if [ -n "$2" ]; then
    export "$pin=$3"
    _STORE_PRELUDE="$_STORE_PRELUDE$1=\"\$$pin\"; export $1; unset $pin; "
  else _STORE_PRELUDE="${_STORE_PRELUDE}unset $1; "; fi
}
# Sets _STORE_PRELUDE and exports what it reads. Call it directly: from $(…) the exports would be lost.
_store_exec_prelude() {
  local n warn; _STORE_PRELUDE=""
  _STORE_PIN_TAG="$(LC_ALL=C od -An -N8 -tx1 /dev/urandom 2>/dev/null | tr -dc '0-9a-f')" || _STORE_PIN_TAG=""
  [ "${#_STORE_PIN_TAG}" -eq 16 ] || agsec_die "can't read random bytes from /dev/urandom, so nothing was started"
  for n in $(_store_pin_names); do
    warn=x; [ "$n" != PATH ] || warn=""
    _store_pin "$n" "${!n+x}" "${!n-}" "$warn"
  done
  # The store's key locators stop at sops (SR-2): exporting them made every descendant (an install script,
  # a test runner) able to decrypt the whole store with a bare `sops -d`, and replaced a caller's own
  # SOPS_AGE_KEY_FILE for an unrelated project. The caller's values, if any, are what the child sees.
  _store_pin SOPS_AGE_KEY_FILE "${_STORE_CALLER_KEY_FILE_SET:-}" "${_STORE_CALLER_KEY_FILE:-}"
  _store_pin SOPS_AGE_KEY_CMD "${_STORE_CALLER_KEY_CMD_SET:-}" "${_STORE_CALLER_KEY_CMD:-}"
}

# Inject the store into a process env and exec CMD (process-scoped; dies with the process tree).
# sops exec-env runs its command as one `sh -c` string, so shell-quote argv into a single arg —
# otherwise flag-like args (e.g. `--resume`) are misparsed as sops's own options. --same-process plus
# the `exec` makes sops, then sh, become the child: no sops process waits in between.
store_exec() {
  [ "${1:-}" = "--" ] && shift
  [ "$#" -ge 1 ] || agsec_die "store_exec: usage: store_exec -- <cmd> [args...]"
  _store_exec_guard "$1"
  _store_export_key
  _store_exec_prelude
  local cmd; cmd="${_STORE_PRELUDE}exec $(_store_shquote "$@")"
  exec sops --config /dev/null exec-env --same-process "$(agsec_store_file)" "$cmd"
}

# Like store_exec, but this process becomes lib/run-supervisor.pl, which starts the child and outlives it to
# stop the egress proxy and to forward signals. The value still enters the child env only, never argv.
store_exec_supervised() {  # PROXY_PID -- CMD [ARGS...]
  local proxy="$1"; shift
  [ "${1:-}" = "--" ] && shift
  [ "$#" -ge 1 ] || agsec_die "store_exec_supervised: usage: store_exec_supervised PROXY_PID -- <cmd> [args...]"
  _store_exec_guard "$1"
  local cmd lib="${AGENT_SECRETS_LIB:-}"      # the wrappers set only AGENT_SECRETS_ROOT
  [ -n "$lib" ] || lib="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
  _store_export_key
  _store_exec_prelude
  cmd="${_STORE_PRELUDE}exec $(_store_shquote "$@")"
  exec /usr/bin/perl "$lib/run-supervisor.pl" "$proxy" \
    sops --config /dev/null exec-env --same-process "$(agsec_store_file)" "$cmd"
}

# Seed the in-store canary: a plausibly-named honeytoken entry a whole-store sweep grabs.
# rc 2 = the store exists but can't be decrypted; seeding then would overwrite every other entry.
store_canary_insert() {
  local rc=0
  store_has "$AGENT_SECRETS_CANARY_NAME" || rc=$?
  case "$rc" in 0) return 0 ;; 2) return 2 ;; esac
  printf '%s' "$AGENT_SECRETS_CANARY_PLACEHOLDER" | store_add "$AGENT_SECRETS_CANARY_NAME"
}
