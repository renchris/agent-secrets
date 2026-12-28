#!/usr/bin/env bats
# tests/rekey.bats — `rekey`: classical (X25519) store → post-quantum hybrid keys. Acceptance tests from
# docs/research/post-quantum-rekey-design-2026-12-05.md §6. Synthetic HOME, throwaway keys, mock Keychain.
bats_require_minimum_version 1.5.0
load test_helper

# The runner may itself sit in an agent session, which the mutating forms rightly refuse; the refusal
# test sets CLAUDECODE=1 itself.
unset CLAUDECODE CLAUDE_CODE CURSOR_AGENT CURSOR_TRACE_ID TERM_PROGRAM AGENT_SECRETS_NONINTERACTIVE

SENTINEL="rekey-sentinel-value-4b1d"

# A classical store as an existing install has it: two X25519 keys, the primary mirrored into the
# (mock) Keychain, one secret. The OLD recovery key is kept outside the config dir, where a human's
# password manager would hold it, so rollback can prove it opens the store again.
_classical() {
  export AGENT_SECRETS_LIB="$REPO_ROOT/lib"
  # shellcheck source=/dev/null
  . "$REPO_ROOT/lib/common.sh"; . "$REPO_ROOT/lib/keychain.sh"; . "$REPO_ROOT/lib/store.sh"
  CFG="$(agsec_config_dir)"; mkdir -p "$CFG"
  age-keygen -pq=false -o "$CFG/age.key" 2>/dev/null; chmod 600 "$CFG/age.key"
  age-keygen -y "$CFG/age.key" 2>/dev/null >"$CFG/age.pub"
  age-keygen -pq=false -o "$AGENT_SECRETS_HOME/old-recovery.key" 2>/dev/null
  age-keygen -y "$AGENT_SECRETS_HOME/old-recovery.key" 2>/dev/null >"$CFG/recovery.pub"
  kc_write_selector
  store_init >/dev/null 2>&1
  printf '%s' "$SENTINEL" | store_add API_TOKEN
  kc_populate_stdin >/dev/null 2>&1
  cp "$CFG/age.key" "$AGENT_SECRETS_HOME/old-primary.key"
}

# The confirm seam: answers come from a file. A capturing pbcopy records the recovery key it is handed
# and, with RK_AUTOPASTE=1, appends it to the answer file — the human pasting it back from where they
# saved it. RK_ON_COPY runs a command while the recovery gate is open.
_answers() {
  export AGSEC_CONFIRM_SRC="$AGENT_SECRETS_HOME/answers"
  printf '%b' "$1" >"$AGSEC_CONFIRM_SRC"
  mkdir -p "$AGENT_SECRETS_HOME/capbin"
  cat >"$AGENT_SECRETS_HOME/capbin/pbcopy" <<'SH'
#!/usr/bin/env bash
v="$(cat)"; [ -n "$v" ] || exit 0
case "$v" in AGE-SECRET-KEY-*)
  printf '%s\n' "$v" >"$AGENT_SECRETS_HOME/captured.key"
  [ -z "${RK_AUTOPASTE:-}" ] || printf '%s\n' "$v" >>"$AGSEC_CONFIRM_SRC"
  [ -z "${RK_ON_COPY:-}" ] || bash -c "$RK_ON_COPY" </dev/null ;;
esac
exit 0
SH
  chmod +x "$AGENT_SECRETS_HOME/capbin/pbcopy"
  export PATH="$AGENT_SECRETS_HOME/capbin:$PATH"
}

rk() { bash "$REPO_ROOT/bin/agent-secrets" rekey "$@"; }

# sha256 of every file under the config dir: "nothing changed" means this is identical.
_snap() { (cd "$CFG" && find . -type f ! -path './.store.lock/*' -print0 | sort -z | xargs -0 shasum -a 256); }
# "<total> <post-quantum>" recipients recorded in a sops file.
_count() {
  printf '%s %s\n' "$(grep -c '^sops_age__list_[0-9]*__map_recipient=' "$1")" \
    "$(grep -c '^sops_age__list_[0-9]*__map_recipient=age1pq1' "$1")"
}
# Names a key file alone decrypts from the store (no Keychain, no other key).
_names_with() {
  local e; e="$(mktemp -d)"
  env -u SOPS_AGE_KEY_CMD -u SOPS_AGE_KEY HOME="$e" XDG_CONFIG_HOME="$e" SOPS_AGE_KEY_FILE="$1" \
    sops -d --input-type dotenv --output-type dotenv "$CFG/secrets.env" 2>/dev/null | sed -n 's/=.*//p'
  rmdir "$e"
}
_kc_pub() {
  security find-generic-password -s "$AGENT_SECRETS_KC_SERVICE" -w 2>/dev/null | age-keygen -y 2>/dev/null
}

@test "rekey: --help prints usage and changes nothing; help --json lists it; rotate stays reserved" {
  _classical
  local before; before="$(_snap)"
  run rk --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage:"*"agent-secrets rekey"* ]] || return 1
  [ "$(_snap)" = "$before" ]
  run bash -c "bash '$REPO_ROOT/bin/agent-secrets' help --json | jq -e '[.commands[].name] | index(\"rekey\") != null'"
  [ "$status" -eq 0 ]
  run bash "$REPO_ROOT/bin/agent-secrets" rotate
  [ "$status" -eq 2 ]
  [[ "$output" == *"v0.2"* ]] || return 1
}

@test "rekey: refused in an agent session and without a terminal, nothing changed; --check works headless" {
  _classical
  _answers 'y\n\n'
  local before; before="$(_snap)"
  run env CLAUDECODE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 1 ]
  [[ "$output" == *"agent session"* ]] || return 1
  [[ "$output" == *"agent-secrets rekey"* ]] || return 1
  # A plain file is not a terminal once the test seam is off.
  run env -u AGSEC_TEST_CONFIRM bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 1 ]
  [[ "$output" == *"interactive terminal"* ]] || return 1
  [ "$(_snap)" = "$before" ]
  [ ! -e "$CFG/.rekey" ]
  run env CLAUDECODE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"classical (2/2)"* ]] || return 1
  [ "$(_snap)" = "$before" ]
}

@test "rekey: happy path — both keys post-quantum, same plaintext, old key out, saved recovery key in, names-only" {
  _classical
  _answers 'y\n\n'
  local plain_before; plain_before="$(_names_with "$CFG/age.key" | shasum)"
  run env RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ]
  [ "$(_count "$CFG/secrets.env")" = "2 2" ]
  [ "$(grep -oE 'age1[0-9a-z]+' "$CFG/.sops.yaml" | sort)" = "$(cat "$CFG/age.pub" "$CFG/recovery.pub" | tr -d ' ' | sort)" ]
  [ "$(grep -c '^age1pq1' "$CFG/age.pub")" -eq 1 ]
  [ "$(grep -c '^age1pq1' "$CFG/recovery.pub")" -eq 1 ]
  [ "$(grep -c '^AGE-SECRET-KEY-PQ-1' "$CFG/age.key")" -eq 1 ]
  [ "$(grep -c '^AGE-SECRET-KEY-' "$CFG/age.key")" -eq 1 ]          # never two identities in age.key
  [ "$(_names_with "$CFG/age.key" | shasum)" = "$plain_before" ]
  [ -z "$(_names_with "$AGENT_SECRETS_HOME/old-primary.key")" ]      # the old primary opens nothing
  [ -z "$(_names_with "$AGENT_SECRETS_HOME/old-recovery.key")" ]
  grep -q '^AGE-SECRET-KEY-PQ-1' "$AGENT_SECRETS_HOME/captured.key"
  [ "$(_names_with "$AGENT_SECRETS_HOME/captured.key" | grep -c API_TOKEN)" -eq 1 ]   # the saved recovery key alone
  [ ! -e "$CFG/recovery.key" ]
  [ ! -e "$CFG/.rekey/recovery.key" ]
  cmp -s "$CFG/age.key.legacy" "$AGENT_SECRETS_HOME/old-primary.key"
  # Names-only: no key line and no value anywhere in what the human saw.
  [[ "$output" != *"AGE-SECRET-KEY-"* ]] || return 1
  [[ "$output" != *"$SENTINEL"* ]] || return 1
  # The Keychain mirror is the new key.
  [ "$(_kc_pub)" = "$(cat "$CFG/age.pub")" ]
  # Same plaintext: the VALUE, not just the name (run injects it from the re-encrypted store).
  run bash "$REPO_ROOT/bin/agent-secrets" run -- printenv API_TOKEN
  [ "$status" -eq 0 ]
  [ "$output" = "$SENTINEL" ]
}

@test "rekey: a wrong paste or a declined save changes nothing live, and the re-run reuses the staged keys" {
  _classical
  local before rec1; before="$(_snap)"
  _answers 'y\n\nAGE-SECRET-KEY-1WRONG\n\nAGE-SECRET-KEY-1WRONGAGAIN\n'
  run rk
  [ "$status" -eq 1 ]
  [[ "$output" == *"not proven saved"* ]] || return 1
  [ "$(_snap | grep -v '\./\.rekey/')" = "$(printf '%s\n' "$before" | grep -v '\./\.rekey/')" ]
  rec1="$(cat "$CFG/.rekey/recovery.pub")"
  _answers 'n\n'
  run rk
  [ "$status" -eq 1 ]
  [ "$(_snap | grep -v '\./\.rekey/')" = "$(printf '%s\n' "$before" | grep -v '\./\.rekey/')" ]
  [ "$(cat "$CFG/.rekey/recovery.pub")" = "$rec1" ]
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ]
  [ "$(tr -d '[:space:]' <"$CFG/recovery.pub")" = "$rec1" ]      # the key first shown is the one kept
}

@test "rekey: a stray third classical recipient is dropped — exactly two post-quantum recipients" {
  _classical
  age-keygen -pq=false -o "$AGENT_SECRETS_HOME/stray.key" 2>/dev/null
  local recips; recips="$(cat "$CFG/age.pub"),$(cat "$CFG/recovery.pub"),$(age-keygen -y "$AGENT_SECRETS_HOME/stray.key" 2>/dev/null)"
  _store_decrypt 2>/dev/null | sops --config /dev/null encrypt --input-type dotenv --output-type dotenv \
    --filename-override secrets.env --age "$recips" >"$CFG/s.tmp"
  mv "$CFG/s.tmp" "$CFG/secrets.env"
  [ "$(_count "$CFG/secrets.env")" = "3 0" ]
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ]
  [ "$(_count "$CFG/secrets.env")" = "2 2" ]
  [ -z "$(_names_with "$AGENT_SECRETS_HOME/stray.key")" ]
}

@test "rekey: an encrypt failure fails closed — live store identical, no value in any file" {
  _classical
  local real; real="$(command -v sops)"
  mkdir -p "$AGENT_SECRETS_HOME/sopsbin"
  printf '#!/usr/bin/env bash\nfor a; do [ "$a" = encrypt ] && exit 1; done\nexec "%s" "$@"\n' "$real" \
    >"$AGENT_SECRETS_HOME/sopsbin/sops"
  chmod +x "$AGENT_SECRETS_HOME/sopsbin/sops"
  local before; before="$(_snap)"
  _answers 'y\n\n'
  run env PATH="$AGENT_SECRETS_HOME/sopsbin:$PATH" RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -ne 0 ]
  [[ "$output" == *"nothing live was changed"* ]] || return 1
  [ "$(_snap | grep -v '\./\.rekey/')" = "$(printf '%s\n' "$before" | grep -v '\./\.rekey/')" ]
  run grep -rlF "$SENTINEL" "$CFG"
  [ "$status" -eq 1 ]
}

# Crash windows: SIGKILL right after the key-file swap, then right after the public-key swap.
_crash_and_resume() {  # POINT
  _classical
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 AGSEC_TEST_REKEY_CRASH="$1" bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 137 ] || { echo "crash at $1 did not happen: $status"; return 1; }
  run bash "$REPO_ROOT/bin/agent-secrets" run -- printenv API_TOKEN
  [ "$status" -eq 0 ] && [ "$output" = "$SENTINEL" ] || { echo "run after crash at $1: $status"; return 1; }
  run bash -c "printf v | bash '$REPO_ROOT/bin/agent-secrets' add AFTER_CRASH"
  case "$1" in
    # age.key is new, age.pub still old: add refuses (it would lock the key out) and changes nothing.
    key) [ "$status" -ne 0 ] || { echo "add after crash at key: $output"; return 1; }
         [[ "$output" == *"is not the public key of"* ]] || return 1
         [ "$(_count "$CFG/secrets.env")" = "2 0" ] ;;
    # Both public keys are new (the staged pair): add encrypts to them and so finishes the move.
    pub) [ "$status" -eq 0 ] || { echo "add after crash at pub: $output"; return 1; }
         [ "$(_count "$CFG/secrets.env")" = "2 2" ] ;;
  esac
  _answers ''
  run rk
  [ "$status" -eq 0 ] || { echo "resume after crash at $1: $output"; return 1; }
  [ "$(_count "$CFG/secrets.env")" = "2 2" ]
  [ "$(_names_with "$CFG/age.key" | grep -c API_TOKEN)" -eq 1 ]
  [ "$(_kc_pub)" = "$(cat "$CFG/age.pub")" ]
}
@test "rekey: a crash right after the key-file swap resumes; reads work and add never mixes classes" {
  _crash_and_resume key
}
@test "rekey: a crash right after the public-key swap resumes; an add in between finishes the move" {
  _crash_and_resume pub
  [ "$(_names_with "$CFG/age.key" | grep -c AFTER_CRASH)" -eq 1 ]
}

@test "rekey: a secret added while the recovery gate is open survives the swap (compare-and-swap)" {
  _classical
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 RK_ON_COPY="printf conc | bash '$REPO_ROOT/bin/agent-secrets' add CONCURRENT" \
    bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ]
  [ "$(_count "$CFG/secrets.env")" = "2 2" ]
  [ "$(_names_with "$CFG/age.key" | grep -c CONCURRENT)" -eq 1 ]
  [ "$(_names_with "$CFG/age.key" | grep -c API_TOKEN)" -eq 1 ]
}

@test "rekey: an already post-quantum store is a no-op" {
  setup_store
  CFG="$(agsec_config_dir)"
  local key; key="$(shasum "$CFG/age.key")"
  _answers ''
  run rk
  [ "$status" -eq 0 ]
  [[ "$output" == *"already post-quantum"* ]] || return 1
  [ "$(shasum "$CFG/age.key")" = "$key" ]
  [ ! -e "$CFG/.rekey" ]
}

@test "rekey: refused with an old sops, or with a recovery key still on disk — nothing changed" {
  _classical
  local real before; real="$(command -v sops)"; before="$(_snap)"
  mkdir -p "$AGENT_SECRETS_HOME/sopsbin"
  printf '#!/usr/bin/env bash\n[ "$1" = --version ] && { echo "sops 3.11.0 (latest)"; exit 0; }\nexec "%s" "$@"\n' "$real" \
    >"$AGENT_SECRETS_HOME/sopsbin/sops"
  chmod +x "$AGENT_SECRETS_HOME/sopsbin/sops"
  _answers 'y\n\n'
  run env PATH="$AGENT_SECRETS_HOME/sopsbin:$PATH" bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 1 ]
  [[ "$output" == *"3.11.0"* ]] || return 1
  [ "$(_snap)" = "$before" ]
  cp "$AGENT_SECRETS_HOME/old-recovery.key" "$CFG/recovery.key"
  before="$(_snap)"
  run rk
  [ "$status" -eq 1 ]
  [[ "$output" == *"agent-secrets setup"* ]] || return 1
  [ "$(_snap)" = "$before" ]
}

@test "rekey: afterwards age.key derives one public key, and add works from a cwd with a foreign .sops.yaml" {
  _classical
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ]
  [ "$(age-keygen -y "$CFG/age.key" 2>/dev/null | wc -l | tr -d ' ')" -eq 1 ]
  mkdir -p "$AGENT_SECRETS_HOME/proj"
  printf 'creation_rules:\n  - path_regex: nothing-matches$\n    age: age1nothing\n' >"$AGENT_SECRETS_HOME/proj/.sops.yaml"
  run bash -c "cd '$AGENT_SECRETS_HOME/proj' && printf v | bash '$REPO_ROOT/bin/agent-secrets' add FROM_PROJECT"
  [ "$status" -eq 0 ]
  [ "$(_count "$CFG/secrets.env")" = "2 2" ]
}

@test "rekey: --rollback keeps later secrets and restores the old keys; after --finish it is refused" {
  _classical
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ]
  printf 'post' | store_add POST
  _answers ''
  run rk --rollback
  [ "$status" -eq 0 ]
  [ "$(_count "$CFG/secrets.env")" = "2 0" ]
  [ "$(_names_with "$CFG/age.key" | grep -c POST)" -eq 1 ]
  [ "$(_names_with "$AGENT_SECRETS_HOME/old-recovery.key" | grep -c POST)" -eq 1 ]
  run bash "$REPO_ROOT/bin/agent-secrets" run -- printenv API_TOKEN
  [ "$output" = "$SENTINEL" ]
  [ "$(_kc_pub)" = "$(cat "$CFG/age.pub")" ]
  [ ! -e "$CFG/.rekey" ]
  [ ! -e "$CFG/age.key.legacy" ]
  # Again, then finish: declined keeps the previous key (130); accepted deletes it and ends rollback.
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ]
  _answers 'n\n'
  run rk --finish
  [ "$status" -eq 130 ]
  [ -e "$CFG/age.key.legacy" ]
  _answers 'y\n\n'
  run rk --finish
  [ "$status" -eq 0 ]
  [ ! -e "$CFG/age.key.legacy" ]
  [ ! -e "$CFG/.rekey" ]
  run rk --rollback
  [ "$status" -eq 1 ]
  [ "$(_count "$CFG/secrets.env")" = "2 2" ]
}

@test "rekey: the report names secrets that left under the old keys (backup, share), never a value" {
  _classical
  printf 'me/agent-secrets-store\n' >"$CFG/backup-repo"
  printf 'v' | store_add SHARED_ONE
  store_manifest_set_sharing SHARED_ONE shared_with="sha256:abc" shared_at="2026-12-01" direction="sent"
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ]
  [[ "$output" == *"me/agent-secrets-store"* ]] || return 1
  [[ "$output" == *"Sent with share: SHARED_ONE"* ]] || return 1
  [[ "$output" == *"rotating a secret at its provider"* ]] || return 1
  [[ "$output" != *"$SENTINEL"* ]] || return 1
}

@test "rekey: setup afterwards mints nothing and starts no recovery handoff" {
  _classical
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ]
  local key; key="$(shasum "$CFG/age.key")"
  run bash "$REPO_ROOT/bin/agent-secrets" setup --headless --no-discovery
  [ "$(shasum "$CFG/age.key")" = "$key" ]
  [[ "$output" == *"not minting a second one"* ]] || return 1
  [[ "$output" != *"RECOVERY key"* ]] || return 1
  [ "$(_count "$CFG/secrets.env")" = "2 2" ]
}

# --- 2026-12-06 review regressions -----------------------------------------------------------------------
# Race shims: the first `cmp` that runs while the store lock is held (inside the swap) starts an `add` in
# the background and waits until that add has read the recipient files (an age-keygen shim drops a marker
# when the add derives a public key) or 2 s pass. The add then waits on the lock until the swap unlocks.
_race_shims() {
  local real_cmp real_kg bin="$AGENT_SECRETS_HOME/racebin"
  real_cmp="$(command -v cmp)"; real_kg="$(command -v age-keygen)"
  mkdir -p "$bin"
  cat >"$bin/cmp" <<SH
#!/usr/bin/env bash
if [ -d "$CFG/.store.lock" ] && mkdir "$AGENT_SECRETS_HOME/raced" 2>/dev/null; then
  ( printf race | RK_IN_ADD=1 bash "$REPO_ROOT/bin/agent-secrets" add RACE >"$AGENT_SECRETS_HOME/add.out" 2>&1
    echo \$? >"$AGENT_SECRETS_HOME/add.rc" ) </dev/null &
  for _ in \$(seq 20); do [ -e "$AGENT_SECRETS_HOME/add-read" ] && break; sleep 0.1; done
fi
exec "$real_cmp" "\$@"
SH
  cat >"$bin/age-keygen" <<SH
#!/usr/bin/env bash
[ -z "\${RK_IN_ADD:-}" ] || : >"$AGENT_SECRETS_HOME/add-read"
exec "$real_kg" "\$@"
SH
  chmod +x "$bin/cmp" "$bin/age-keygen"
}
# Wait for the raced add to finish. Its lock wait is bounded at 10 s, so on a loaded machine it may give
# up; the contract is "stored, or refused with the lock message", and either way age.key opens the store.
# Prints the names the add must have stored (RACE when it succeeded).
_race_wait() {
  local _ rc
  for _ in $(seq 300); do [ -s "$AGENT_SECRETS_HOME/add.rc" ] && break; sleep 0.1; done
  rc="$(cat "$AGENT_SECRETS_HOME/add.rc" 2>/dev/null)"
  if [ "$rc" = 0 ]; then printf 'API_TOKEN\nRACE\n'; return 0; fi
  grep -q "Couldn't lock the store" "$AGENT_SECRETS_HOME/add.out" || { cat "$AGENT_SECRETS_HOME/add.out" >&2; return 1; }
  printf 'API_TOKEN\n'
}

@test "rekey: an add that waited on the swap encrypts to the new pair, never the retired one" {
  _classical
  _race_shims
  _answers 'y\n\n'
  run env PATH="$AGENT_SECRETS_HOME/racebin:$PATH" RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ -d "$AGENT_SECRETS_HOME/raced" ]
  local want; want="$(_race_wait)" || return 1
  [ "$(_count "$CFG/secrets.env")" = "2 2" ]
  [ "$(_names_with "$CFG/age.key" | grep -x 'RACE\|API_TOKEN' | sort)" = "$want" ]
}

@test "rekey: an add that waited on a rollback encrypts to the restored pair, so age.key still opens the store" {
  _classical
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ]
  _race_shims
  _answers ''
  run env PATH="$AGENT_SECRETS_HOME/racebin:$PATH" bash "$REPO_ROOT/bin/agent-secrets" rekey --rollback
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ -d "$AGENT_SECRETS_HOME/raced" ]
  local want; want="$(_race_wait)" || return 1
  [ "$(_count "$CFG/secrets.env")" = "2 0" ]
  [ "$(_names_with "$CFG/age.key" | grep -x 'RACE\|API_TOKEN' | sort)" = "$want" ]
  [ "$(_names_with "$AGENT_SECRETS_HOME/old-recovery.key" | grep -x 'RACE\|API_TOKEN' | sort)" = "$want" ]
}

@test "rekey: per-key checks ignore sops's default keys.txt, so a classical key kept there cannot block rollback" {
  _classical
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ]
  mkdir -p "$AGENT_SECRETS_HOME/xdg/sops/age"
  cp "$AGENT_SECRETS_HOME/old-primary.key" "$AGENT_SECRETS_HOME/xdg/sops/age/keys.txt"
  _answers ''
  run env XDG_CONFIG_HOME="$AGENT_SECRETS_HOME/xdg" bash "$REPO_ROOT/bin/agent-secrets" rekey --rollback
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(_count "$CFG/secrets.env")" = "2 0" ]
}

@test "rekey: with file custody (Keychain unreadable) a crash after the key-file swap resumes; --check reports" {
  _classical
  export AGENT_SECRETS_MOCK_KC_FAIL=1   # both sops identity sources now yield the file key alone
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 AGSEC_TEST_REKEY_CRASH=key bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 137 ] || { echo "no crash: $output"; return 1; }
  # No copy of a private key survives the crash beyond the three key files a resume needs.
  local keys; keys="$(cd "$CFG" && grep -rlE "$AGENT_SECRETS_PRIVKEY_ERE" . | sort | tr '\n' ' ')"
  [ "$keys" = "./.rekey/age.key ./age.key ./age.key.legacy " ] || { echo "keys: $keys"; return 1; }
  run rk --check
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"key class: classical (2/2)"* ]] || return 1
  [[ "$output" == *"agent-secrets rekey"* ]] || return 1
  _answers ''
  run rk
  [ "$status" -eq 0 ] || { echo "resume: $output"; return 1; }
  [ "$(_count "$CFG/secrets.env")" = "2 2" ]
  [ "$(_names_with "$CFG/age.key" | grep -c API_TOKEN)" -eq 1 ]
}

@test "rekey --check reports the key class with an old sops and age, and names what rekey needs" {
  _classical
  local real; real="$(command -v sops)"
  mkdir -p "$AGENT_SECRETS_HOME/sopsbin"
  printf '#!/usr/bin/env bash\n[ "$1" = --version ] && { echo "sops 3.11.0 (latest)"; exit 0; }\nexec "%s" "$@"\n' "$real" \
    >"$AGENT_SECRETS_HOME/sopsbin/sops"
  chmod +x "$AGENT_SECRETS_HOME/sopsbin/sops"
  run env PATH="$AGENT_SECRETS_HOME/sopsbin:$PATH" bash "$REPO_ROOT/bin/agent-secrets" rekey --check
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"key class: classical (2/2)"* ]] || return 1
  [[ "$output" == *"sops >= 3.12.1"* ]] || return 1
}

@test "rekey: a second rekey while one is running is refused and changes nothing" {
  _classical
  sleep 120 & local holder=$!
  mkdir "$CFG/.rekey.lock"; printf '%s\n' "$holder" >"$CFG/.rekey.lock/pid"
  local before; before="$(_snap)"
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  kill "$holder" 2>/dev/null || true
  [ "$status" -eq 1 ] || { echo "$output"; return 1; }
  [[ "$output" == *"another agent-secrets rekey is running"* ]] || return 1
  [ "$(_snap | grep -v '\./\.rekey\.lock/')" = "$(printf '%s\n' "$before" | grep -v '\./\.rekey\.lock/')" ]
  [ ! -e "$CFG/.rekey" ]
}

# A `security` that fails only the Keychain write (`-i`); reads still go to the mock.
_kc_write_fails() {
  mkdir -p "$AGENT_SECRETS_HOME/kcbin"
  printf '#!/usr/bin/env bash\n[ "$1" = -i ] && { cat >/dev/null; exit 1; }\nexec "%s/tests/mocks/security" "$@"\n' "$REPO_ROOT" \
    >"$AGENT_SECRETS_HOME/kcbin/security"
  chmod +x "$AGENT_SECRETS_HOME/kcbin/security"
}

@test "rekey --finish refuses while the Keychain still holds the previous key, then works once it is mirrored" {
  _classical
  _kc_write_fails
  _answers 'y\n\n'
  run env PATH="$AGENT_SECRETS_HOME/kcbin:$PATH" RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 1 ]
  _answers 'y\n\n'
  run rk --finish
  [ "$status" -ne 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"the Keychain holds the previous key"* ]] || return 1
  [ -s "$CFG/age.key.legacy" ]
  [ -d "$CFG/.rekey" ]
  _answers ''
  run rk
  [ "$status" -eq 0 ]
  _answers 'y\n\n'
  run rk --finish
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ ! -e "$CFG/age.key.legacy" ]
}

@test "rekey --finish after an interrupted rollback deletes nothing, and the rollback then resumes" {
  _classical
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ]
  _answers ''
  run env AGSEC_TEST_REKEY_CRASH=pub bash "$REPO_ROOT/bin/agent-secrets" rekey --rollback
  [ "$status" -eq 137 ] || { echo "no crash: $output"; return 1; }
  _answers 'y\n\n'
  run rk --finish
  [ "$status" -ne 0 ]
  [ -s "$CFG/.rekey/age.key" ]                                  # the post-quantum primary is kept
  _answers ''
  run rk --rollback
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(_count "$CFG/secrets.env")" = "2 0" ]
  [ "$(_names_with "$CFG/age.key" | grep -c API_TOKEN)" -eq 1 ]
}

@test "rekey --finish killed between its two deletes can be re-run, and leaves no private-key temp behind" {
  _classical
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ]
  # What a kill inside _rk_copy (after cp, before the rename) leaves: hidden private-key copies.
  cp "$CFG/age.key.legacy" "$CFG/.age.key.legacy.Ab12Cd"; cp "$CFG/age.key" "$CFG/.age.key.Ef34Gh"
  # An rm that kills its caller right after removing the staging directory.
  local real; real="$(command -v rm)"; mkdir -p "$AGENT_SECRETS_HOME/rmbin"
  printf '#!/usr/bin/env bash\n"%s" "$@"; rc=$?\nfor a; do case "$a" in */age.key.legacy) kill -KILL $PPID ;; esac; done\nexit $rc\n' "$real" \
    >"$AGENT_SECRETS_HOME/rmbin/rm"
  chmod +x "$AGENT_SECRETS_HOME/rmbin/rm"
  _answers 'y\n\n'
  run env PATH="$AGENT_SECRETS_HOME/rmbin:$PATH" bash "$REPO_ROOT/bin/agent-secrets" rekey --finish
  [ "$status" -eq 137 ] || { echo "no kill between the deletes: $output"; return 1; }
  [ ! -e "$CFG/age.key.legacy" ]
  [ -e "$CFG/.rekey/swapped" ]                                   # the marker survives the first delete
  run rk --check
  [[ "$output" == *"already deleted"* ]] || return 1             # never "kept for rollback"
  _answers 'y\n\n'
  run rk --finish
  [ "$status" -eq 0 ] || { echo "re-run: $output"; return 1; }
  [ ! -e "$CFG/age.key.legacy" ]
  [ ! -e "$CFG/.rekey" ]
  [ -z "$(ls -A "$CFG" | grep '^\.age\.key\.')" ]
}

@test "rekey --finish killed while deleting the staging never leaves a rekey that reads as staged (R6-S1)" {
  setup_store classical
  local CFG; CFG="$(agsec_config_dir)"
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ]
  # An rm that, given the staging dir (an existing one: the start-of-run sweep passes an unmatched glob),
  # deletes its `swapped` marker and staged key, then kills its caller mid-delete.
  local real; real="$(command -v rm)"; mkdir -p "$AGENT_SECRETS_HOME/rmbin"
  printf '#!/usr/bin/env bash\nfor a; do case "$a" in */.rekey|*/.rekey.gone.*) [ -d "$a" ] || continue; "%s" -f "$a/swapped" "$a/age.key"; kill -KILL $PPID; exit 137 ;; esac; done\nexec "%s" "$@"\n' "$real" "$real" \
    >"$AGENT_SECRETS_HOME/rmbin/rm"
  chmod +x "$AGENT_SECRETS_HOME/rmbin/rm"
  _answers 'y\n\n'
  run env PATH="$AGENT_SECRETS_HOME/rmbin:$PATH" bash "$REPO_ROOT/bin/agent-secrets" rekey --finish
  [ "$status" -eq 137 ] || { echo "no kill in the staging delete: $output"; return 1; }
  run rk --check
  [[ "$output" != *"staged but not swapped"* ]] || { echo "$output"; return 1; }
  [[ "$output" != *"interrupted mid-swap"* ]] || { echo "$output"; return 1; }
  [ ! -e "$CFG/.rekey" ]
  ls -d "$CFG"/.rekey.gone.* >/dev/null 2>&1                     # the kill really landed mid-delete
}

@test "rekey: a rollback whose Keychain write failed is not reported as a rekey, and its re-run finishes it" {
  _classical
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ]
  _kc_write_fails
  _answers ''
  run env PATH="$AGENT_SECRETS_HOME/kcbin:$PATH" bash "$REPO_ROOT/bin/agent-secrets" rekey --rollback
  [ "$status" -eq 1 ]
  run rk --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"classical (2/2)"* ]] || return 1
  [[ "$output" != *"Re-keyed"* ]] || return 1
  [[ "$output" == *"rekey --rollback"* ]] || return 1
  _answers 'y\n\n'
  run rk
  [ "$status" -ne 0 ]
  [[ "$output" != *"already re-keyed"* ]] || return 1
  _answers ''
  run rk --rollback
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ ! -e "$CFG/.rekey" ]
  [ ! -e "$CFG/age.key.legacy" ]
  [ "$(_kc_pub)" = "$(cat "$CFG/age.pub")" ]
}

@test "rekey --rollback with a backup set up says to KEEP the post-quantum recovery key, never to delete it" {
  _classical
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ]
  printf 'me/agent-secrets-store\n' >"$CFG/backup-repo"
  _answers ''
  run rk --rollback
  [ "$status" -eq 0 ]
  [[ "$output" == *"KEEP the post-quantum recovery key"* ]] || return 1
  [[ "$output" != *"delete that entry"* ]] || return 1
}

@test "rekey --rollback restores the old recovery recipient from the pre-rekey store when recovery.pub was gone" {
  _classical
  rm -f "$CFG/recovery.pub"                        # the store still carries the saved recovery key
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ]
  _answers ''
  run rk --rollback
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(_count "$CFG/secrets.env")" = "2 0" ]
  [ "$(_names_with "$AGENT_SECRETS_HOME/old-recovery.key" | grep -c API_TOKEN)" -eq 1 ]
}

# A kill between the proven paste-back and the end of the staged key's delete: the key the human just saved must
# stay the one the rekey finishes with. The shim is the delete itself, killing the rekey before or after it.
_killed_at_delete() {  # before|after
  _classical
  _answers 'y\n\n'
  local real; real="$(command -v rm)"; mkdir -p "$AGENT_SECRETS_HOME/rmbin"
  cat >"$AGENT_SECRETS_HOME/rmbin/rm" <<SH
#!/bin/bash
# Only the delete of a key that is there: the mint clears the same name before it writes the key.
case "\${!#}" in */.rekey/recovery.key) [ -s "\${!#}" ] || exec '$real' "\$@" ;; *) exec '$real' "\$@" ;; esac
[ $1 = before ] || '$real' "\$@"
kill -KILL "\$PPID"
SH
  # The clipboard as the human leaves it: after the first clear they copy the key back from their password manager.
  cat >"$AGENT_SECRETS_HOME/rmbin/pbcopy" <<'SH'
#!/bin/bash
h="$AGENT_SECRETS_HOME"; v="$(cat)"
if [ -n "$v" ]; then printf '%s' "$v" >"$h/clip"; printf '%s' "$v" | "$h/capbin/pbcopy"
elif [ ! -e "$h/cleared" ]; then : >"$h/cleared"
else : >"$h/clip"; fi
SH
  # The clear must come before the marker, or a kill between the two leaves the key there for good.
  real="$(command -v mv)"
  cat >"$AGENT_SECRETS_HOME/rmbin/mv" <<SH
#!/bin/bash
case "\${!#}" in */.rekey/recovery.saved) [ ! -s "\$AGENT_SECRETS_HOME/clip" ] || : >"\$AGENT_SECRETS_HOME/cleared-late" ;; esac
exec '$real' "\$@"
SH
  chmod +x "$AGENT_SECRETS_HOME/rmbin/"*
  run env PATH="$AGENT_SECRETS_HOME/rmbin:$PATH" RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 137 ] || { echo "the kill did not happen: $status $output"; return 1; }
  [ -e "$AGENT_SECRETS_HOME/clip" ] && [ ! -s "$AGENT_SECRETS_HOME/clip" ] || { echo "the key is still on the clipboard"; return 1; }
  [ ! -e "$AGENT_SECRETS_HOME/cleared-late" ] || { echo "the save was recorded before the clipboard was cleared"; return 1; }
  [ "$(_count "$CFG/secrets.env")" = "2 0" ]
  _answers ''                                                        # nothing to ask again
  run rk
  [ "$status" -eq 0 ] || { echo "resume: $output"; return 1; }
  [ "$(_count "$CFG/secrets.env")" = "2 2" ]
  [ ! -e "$CFG/.rekey/recovery.key" ]
  [ "$(_names_with "$AGENT_SECRETS_HOME/captured.key" | grep -c API_TOKEN)" -eq 1 ]   # the key just saved
}
@test "rekey: killed right after the staged recovery key is deleted, a re-run finishes with the key just saved" {
  _killed_at_delete after
}
@test "rekey: killed right before the staged recovery key is deleted, a re-run finishes without asking again" {
  _killed_at_delete before
}

@test "rekey: a proven save that cannot be recorded keeps the staged recovery key and changes nothing live" {
  _classical
  _answers 'n\n'
  run rk
  [ "$status" -eq 1 ]
  local real; real="$(command -v mv)"; mkdir -p "$AGENT_SECRETS_HOME/mvbin"
  printf '#!/usr/bin/env bash\ncase "${!#}" in */recovery.saved) exit 1 ;; esac\nexec "%s" "$@"\n' "$real" >"$AGENT_SECRETS_HOME/mvbin/mv"
  chmod +x "$AGENT_SECRETS_HOME/mvbin/mv"
  _answers 'y\n\n'
  run env PATH="$AGENT_SECRETS_HOME/mvbin:$PATH" RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not be recorded"* ]] || { echo "$output"; return 1; }
  [ -s "$CFG/.rekey/recovery.key" ]
  [ "$(_count "$CFG/secrets.env")" = "2 0" ]
}

@test "rekey: a staged recovery key that vanished without a proven save blocks the swap" {
  _classical
  _answers 'n\n'
  run rk
  [ "$status" -eq 1 ]
  rm -f "$CFG/.rekey/recovery.key"
  local before; before="$(_snap | grep -v '\./\.rekey/')"
  _answers ''
  run rk
  [ "$status" -ne 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"never proven saved"* ]] || return 1
  [ "$(_snap | grep -v '\./\.rekey/')" = "$before" ]
  [ "$(_count "$CFG/secrets.env")" = "2 0" ]
}

# From the tests audit (2026-12-06), its probes F3 and F4.
@test "rekey: a rekey after --rollback mints a fresh recovery key and runs the handoff again" {
  _classical
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ]
  local rec1; rec1="$(tr -d '[:space:]' <"$CFG/recovery.pub")"
  _answers ''
  run rk --rollback
  [ "$status" -eq 0 ]
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ]
  [[ "$output" == *"Prove the save"* ]] || return 1
  [ "$(tr -d '[:space:]' <"$CFG/recovery.pub")" != "$rec1" ]
}

@test "rekey: works from inside a project whose .sops.yaml has no matching rule" {
  _classical
  _answers 'y\n\n'
  mkdir -p "$AGENT_SECRETS_HOME/proj"
  printf 'creation_rules:\n  - path_regex: nothing-matches$\n    age: age1nothing\n' >"$AGENT_SECRETS_HOME/proj/.sops.yaml"
  run bash -c "cd '$AGENT_SECRETS_HOME/proj' && RK_AUTOPASTE=1 bash '$REPO_ROOT/bin/agent-secrets' rekey"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(_count "$CFG/secrets.env")" = "2 2" ]
}

# --- re-audit round 1 (rekey) ----------------------------------------------------------------------------
_rolled_back_mid_swap() {  # a rekey, then a rollback SIGKILLed after its key and public-key swaps
  _classical
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ] || return 1
  _answers ''
  run env AGSEC_TEST_REKEY_CRASH=pub bash "$REPO_ROOT/bin/agent-secrets" rekey --rollback
  [ "$status" -eq 137 ] || { echo "no crash: $output"; return 1; }
}

@test "rekey: an interrupted rollback is resumed only by --rollback; rekey, finish, check and add all say so" {
  _rolled_back_mid_swap
  local kc; kc="$(_kc_pub)"
  _answers 'y\n\n'
  run rk
  [ "$status" -ne 0 ]
  [[ "$output" == *"rekey --rollback"* ]] || return 1
  [ "$(_kc_pub)" = "$kc" ]                       # the Keychain still holds the key that opens the store
  run rk --check
  [[ "$output" == *"rollback has not finished"* ]] || return 1
  _answers 'y\n\n'
  run rk --finish
  [ "$status" -ne 0 ]
  [[ "$output" == *"rekey --rollback"* ]] || return 1
  run bash -c "printf v | bash '$REPO_ROOT/bin/agent-secrets' add MID_ROLLBACK"
  [ "$status" -ne 0 ]
  [[ "$output" == *"finish it first: agent-secrets rekey --rollback"* ]] || return 1
  _answers ''
  run rk --rollback
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(_count "$CFG/secrets.env")" = "2 0" ]
  run bash "$REPO_ROOT/bin/agent-secrets" run -- printenv API_TOKEN
  [ "$output" = "$SENTINEL" ]
}

@test "rekey --check after a crash mid-swap says live keys changed, never 'nothing live changed'" {
  _classical
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 AGSEC_TEST_REKEY_CRASH=key bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 137 ]
  run rk --check
  [[ "$output" == *"interrupted mid-swap"* ]] || return 1
  [[ "$output" != *"nothing live changed"* ]] || return 1
}

@test "rekey: a conflicting age.key.legacy stops the run before a new key is minted or saved" {
  _classical
  age-keygen -pq=false -o "$CFG/age.key.legacy" 2>/dev/null
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -ne 0 ]
  [[ "$output" != *"Prove the save"* ]] || return 1
  [ ! -e "$CFG/.rekey/recovery.key" ]
  [ "$(_count "$CFG/secrets.env")" = "2 0" ]
}

@test "rekey: a locked Keychain is never taken for an absent one; --finish then deletes nothing" {
  _classical
  _answers 'y\n\n'
  mkdir -p "$AGENT_SECRETS_HOME/lockbin"
  # A locked Keychain: writes fail and reads exit 36 (errSecInteractionNotAllowed), the item still there.
  printf '#!/usr/bin/env bash\ncase "$1" in -i) cat >/dev/null; exit 1 ;; find-generic-password) exit 36 ;; esac\nexec "%s/tests/mocks/security" "$@"\n' "$REPO_ROOT" \
    >"$AGENT_SECRETS_HOME/lockbin/security"
  chmod +x "$AGENT_SECRETS_HOME/lockbin/security"
  run env PATH="$AGENT_SECRETS_HOME/lockbin:$PATH" RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not be read"* ]] || return 1
  _answers 'y\n\n'
  run env PATH="$AGENT_SECRETS_HOME/lockbin:$PATH" bash "$REPO_ROOT/bin/agent-secrets" rekey --finish
  [ "$status" -ne 0 ]
  [ -s "$CFG/age.key.legacy" ]
}

@test "rekey --rollback never wraps the store to a recovery key the pre-rekey store did not have" {
  _classical
  # The store is wrapped to the primary only; recovery.pub names a key it never had.
  _store_decrypt 2>/dev/null | sops --config /dev/null encrypt --input-type dotenv --output-type dotenv \
    --filename-override secrets.env --age "$(cat "$CFG/age.pub")" >"$CFG/s.tmp"
  mv "$CFG/s.tmp" "$CFG/secrets.env"
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  _answers ''
  run rk --rollback
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(_count "$CFG/secrets.env")" = "1 0" ]
  [[ "$output" == *"previous primary key ALONE"* ]] || return 1   # never "your OLD recovery key counts"
}

@test "rekey: an ownerless .rekey.lock (no pid) is taken over, not a permanent wedge" {
  _classical
  mkdir "$CFG/.rekey.lock"
  _answers 'n\n'
  run rk
  [[ "$output" != *"another agent-secrets rekey is running"* ]] || return 1
  [[ "$output" == *"not proven saved"* ]] || { echo "$output"; return 1; }
}

@test "rekey: a recovery.saved marker for another key does not count as proof" {
  _classical
  _answers 'n\n'
  run rk
  [ "$status" -eq 1 ]
  printf 'age1pq1someotherkey\n' >"$CFG/.rekey/recovery.saved"
  rm -f "$CFG/.rekey/recovery.key"
  _answers ''
  run rk
  [ "$status" -ne 0 ]
  [ "$(_count "$CFG/secrets.env")" = "2 0" ]
}

@test "rekey: a symlinked age.key's hidden temp beside its target is swept" {
  _classical
  mkdir -p "$AGENT_SECRETS_HOME/keys"
  mv "$CFG/age.key" "$AGENT_SECRETS_HOME/keys/agekey"; ln -s "$AGENT_SECRETS_HOME/keys/agekey" "$CFG/age.key"
  cp "$AGENT_SECRETS_HOME/keys/agekey" "$AGENT_SECRETS_HOME/keys/.agekey.Ab12Cd"
  _answers 'n\n'
  run rk
  [ ! -e "$AGENT_SECRETS_HOME/keys/.agekey.Ab12Cd" ] || { echo "$output"; return 1; }
}

# --- re-audit round 2 (rekey) ----------------------------------------------------------------------------
@test "rekey --rollback refuses, changing nothing, when it cannot tell which old key was the recovery key" {
  _classical
  age-keygen -pq=false -o "$AGENT_SECRETS_HOME/stray.key" 2>/dev/null
  _store_decrypt 2>/dev/null | sops --config /dev/null encrypt --input-type dotenv --output-type dotenv \
    --filename-override secrets.env --age "$(cat "$CFG/age.pub"),$(cat "$CFG/recovery.pub"),$(age-keygen -y "$AGENT_SECRETS_HOME/stray.key" 2>/dev/null)" >"$CFG/s.tmp"
  mv "$CFG/s.tmp" "$CFG/secrets.env"; rm -f "$CFG/recovery.pub"
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local before; before="$(shasum <"$CFG/secrets.env")"
  _answers ''
  run rk --rollback
  [ "$status" -ne 0 ]
  [[ "$output" == *"recovery key to restore is unknown"* ]] || return 1
  [ "$(shasum <"$CFG/secrets.env")" = "$before" ]
}

@test "a rollback that fails before its swap holds the store lock leaves no unfinished-rollback marker" {
  _classical
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ]
  sleep 120 & local holder=$!
  mkdir "$CFG/.store.lock"; printf '%s\n' "$holder" >"$CFG/.store.lock/pid"
  _answers ''
  run rk --rollback
  kill "$holder" 2>/dev/null || true; rm -rf "$CFG/.store.lock"
  [ "$status" -ne 0 ]
  [ ! -e "$CFG/.rekey/rollingback" ]
  run rk --check
  [[ "$output" != *"rollback has not finished"* ]] || return 1
}

@test "rekey that copies no key leaves an unrelated clipboard alone" {
  _classical
  _answers 'n\n'
  mkdir -p "$AGENT_SECRETS_HOME/clipbin"
  printf '#!/usr/bin/env bash\ncat >"%s/clip"\n' "$AGENT_SECRETS_HOME" >"$AGENT_SECRETS_HOME/clipbin/pbcopy"
  chmod +x "$AGENT_SECRETS_HOME/clipbin/pbcopy"; printf 'unrelated' >"$AGENT_SECRETS_HOME/clip"
  run env PATH="$AGENT_SECRETS_HOME/clipbin:$PATH" bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 1 ]
  [ "$(cat "$AGENT_SECRETS_HOME/clip")" = unrelated ]
}

@test "rekey refuses while a restore is unfinished (round-3 L4)" {
  _classical
  : >"$CFG/.restore-pending"
  _answers 'y\n\n'
  run rk
  [ "$status" -ne 0 ]
  [[ "$output" == *"setup --restore"* ]] || return 1
  [ ! -e "$CFG/.rekey" ]
}

# Round 12 (R12-K1): rekey's staging listed names with sed in the user's locale; a value that is not valid
# UTF-8 (add stores bytes) stopped macOS sed under pipefail, so rekey could never stage in a UTF-8 locale.
@test "rekey stages and swaps a store holding a value that is not valid UTF-8, in a UTF-8 locale (R12-K1)" {
  setup_store classical
  printf 'caf\351' | agsec add BAD_BYTES >/dev/null 2>&1
  _answers 'y\n\n'
  run env LC_ALL=en_US.UTF-8 LANG=en_US.UTF-8 RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  run env LC_ALL=en_US.UTF-8 bash "$REPO_ROOT/bin/agent-secrets" rekey --check
  [[ "$output" == *"post-quantum"* ]] || { echo "$output"; return 1; }
}

# Round 14 (R14-K1): a restore left unfinished during the grace period owns the key files, and add refuses
# while it is (R13-R1). --rollback and --finish must refuse too, and --check must name the restore.
@test "rekey --rollback and --finish refuse while a restore is unfinished; --check names it (R14-K1)" {
  setup_store classical
  local CFG; CFG="$(agsec_config_dir)"
  _answers 'y\n\n'
  run env RK_AUTOPASTE=1 bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  : >"$CFG/.restore-pending"
  local before; before="$(_snap)"
  _answers 'y\n\n'
  run bash "$REPO_ROOT/bin/agent-secrets" rekey --rollback
  [ "$status" -ne 0 ] && [[ "$output" == *"setup --restore"* ]] || { echo "rollback: $output"; return 1; }
  _answers 'y\n\n'
  run bash "$REPO_ROOT/bin/agent-secrets" rekey --finish
  [ "$status" -ne 0 ] && [[ "$output" == *"setup --restore"* ]] || { echo "finish: $output"; return 1; }
  # Every key file, public key, .sops.yaml and the store unchanged. Separate statements: a failing first
  # operand of a mid-test `&&` fails nothing (R15-K1).
  [ "$(_snap)" = "$before" ] || { echo "the config dir changed"; return 1; }
  [ -e "$CFG/.rekey/swapped" ]
  run bash "$REPO_ROOT/bin/agent-secrets" rekey --check
  [[ "$output" == *"A restore has not finished"* ]] || { echo "$output"; return 1; }
}

@test "rekey: two modes at once, a positional or an unknown option is exit 2 and changes nothing" {
  _classical
  local before; before="$(_snap)"
  run --separate-stderr rk --check --finish
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" == *"can't use --check with --finish (one at a time)"* ]] || return 1
  run --separate-stderr rk --rollback --rollback
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"one at a time"* ]] || return 1
  run --separate-stderr rk now
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"Unexpected argument for rekey."* ]] || return 1
  run --separate-stderr rk --json
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"Unknown option '--json' for rekey."* ]] || return 1
  [ "$(_snap)" = "$before" ]
  [ ! -e "$CFG/.rekey" ]
  [ ! -e "$CFG/.rekey.lock" ]
}

@test "rekey --help --json prints its one command object; AGSEC_PARSE_ONLY stops before any key is read" {
  run --separate-stderr rk --help --json
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -e '.name == "rekey" and (.flags | length) > 0' >/dev/null
  # No store at all: a real run would fail, a parse-only run exits 0 with nothing written.
  run --separate-stderr env AGSEC_PARSE_ONLY=1 bash "$REPO_ROOT/bin/agent-secrets" rekey --check
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$AGENT_SECRETS_HOME/.config/secrets/.rekey" ]
  run env AGSEC_PARSE_ONLY=1 bash "$REPO_ROOT/bin/agent-secrets" rekey --check --finish
  [ "$status" -eq 2 ]
}

# F3: as for add (tests/store.bats): agsec_die is the window after the unlock, another process takes the lock in
# it, and a TERM arrives. _rk_swap runs here on its own, with its helpers replaced to fail at three points.
@test "a signal while a failing swap stops does not remove another process's lock (F3)" {
  setup_store
  local at lock; lock="$(agsec_config_dir)/.store.lock"
  sed -n '/^_rk_swap_abort() {/,/^}/p; /^_rk_swap() {/,/^}/p' "$REPO_ROOT/cmd/rekey.sh" >"$BATS_TEST_TMPDIR/swap.sh"
  for at in stage copy verify; do
    # shellcheck disable=SC2016  # expanded by the inner bash
    run bash -c '. "$REPO_ROOT/lib/common.sh"; . "$REPO_ROOT/lib/store.sh"; . "$1"
      other="$2"; at="$3"; CFG="$(agsec_config_dir)"; LEGACY="$CFG/age.key.legacy"; new="$CFG/age.key"
      [ "$at" != copy ] || new="$CFG/age.pub"
      _rk_recips_of() { [ "$at" = stage ] || echo same; }; _rk_sorted() { echo same; }
      _rk_stage() { return 1; }; _rk_copy() { return 1; }; _rk_digest() { return 1; }
      _rk_sops_cfg() { cat "$(agsec_sops_config)"; }; _rk_crash_point() { :; }
      agsec_die() { echo "stopped: $1"; mkdir "$other" || echo "still locked"; echo other >"$other/pid"; kill -TERM $$; exit 1; }
      _rk_swap "$new" "$(cat "$CFG/age.pub")" "$(cat "$CFG/recovery.pub")" "$CFG/none" "" ""' \
      _ "$BATS_TEST_TMPDIR/swap.sh" "$lock" "$at"
    [ "$status" -ne 0 ]
    [[ "$output" == "stopped: "* && "$output" != *"still locked"* ]] || { echo "$at: $output"; return 1; }
    [ "$(cat "$lock/pid" 2>/dev/null)" = other ] || { echo "$at: the other lock is gone"; return 1; }
    rm -rf "$lock"
  done
}
