#!/usr/bin/env bats
# tests/foundation.bats — colleague-sharing foundation: multi-line refusal + in-place manifest
# sharing edits, all under synthetic AGENT_SECRETS_HOME with fake names. NAMES-ONLY invariant holds:
# no test ever expects a secret VALUE outside the sops store. Real Keychain never touched (mock on PATH).
load test_helper

@test "store_add_multiline REFUSES a multi-line value (v0.1 stores single-line only)" {
  setup_store
  # The base64-round-trip workaround corrupted values across run/share (see re-audit) → v0.1 refuses.
  run store_add_multiline FAKE_PEM_KEY
  [ "$status" -eq 2 ]
  [[ "$output" == *"multi-line secrets are not supported"* ]] || return 1
  ! store_has FAKE_PEM_KEY                                    # nothing stored
}

@test "store_manifest_set_sharing adds sharing fields then updates in place (no dup lines)" {
  setup_store
  printf 'x' | store_add MY_SECRET
  store_manifest_set_sharing MY_SECRET shared_with='sha256:1a2b3c4d5e6f' shared_at='2026-07-11' direction='sent'
  run grep -c '^shared_with = "sha256:1a2b3c4d5e6f"' "$(agsec_manifest_toml)"
  [ "$output" -eq 1 ]
  run grep -c '^direction = "sent"' "$(agsec_manifest_toml)"
  [ "$output" -eq 1 ]
  # re-run with a changed direction → still exactly one direction line, updated in place
  store_manifest_set_sharing MY_SECRET direction='received'
  run grep -c '^direction = ' "$(agsec_manifest_toml)"
  [ "$output" -eq 1 ]
  run grep -c '^direction = "received"' "$(agsec_manifest_toml)"
  [ "$output" -eq 1 ]
  # shared_with untouched by the second call
  run grep -c '^shared_with = "sha256:1a2b3c4d5e6f"' "$(agsec_manifest_toml)"
  [ "$output" -eq 1 ]
}

@test "store_manifest_purge_sharing strips sharing lines, keeps name/rotate_by and plain source" {
  setup_store
  printf 'x' | store_add MY_SECRET
  store_manifest_set_sharing MY_SECRET shared_with='sha256:deadbeef1234' shared_at='2026-07-11' \
    direction='received' source='received:dana'
  store_manifest_purge_sharing
  run grep -c '^shared_with = ' "$(agsec_manifest_toml)"; [ "$output" -eq 0 ]
  run grep -c '^shared_at = ' "$(agsec_manifest_toml)"; [ "$output" -eq 0 ]
  run grep -c '^direction = ' "$(agsec_manifest_toml)"; [ "$output" -eq 0 ]
  run grep -c '^source = "received:' "$(agsec_manifest_toml)"; [ "$output" -eq 0 ]
  # non-sharing lines intact
  run grep -c 'name = "MY_SECRET"' "$(agsec_manifest_toml)"; [ "$output" -eq 1 ]
  run grep -c '^rotate_by = ' "$(agsec_manifest_toml)"; [ "$output" -gt 0 ]
  # the canary row's plain source = "sops:…" survives (only received:* is purged)
  run grep -c '^source = "sops:' "$(agsec_manifest_toml)"; [ "$output" -gt 0 ]
}

@test "value-leak guard: refusing a multi-line value never echoes the secret" {
  setup_store
  secret='SUPERSECRETLINE_zzz987'
  printf -- '-----BEGIN-----\n%s\n-----END-----\n' "$secret" > "$AGENT_SECRETS_HOME/v.in"
  run store_add_multiline LEAK_CHECK < "$AGENT_SECRETS_HOME/v.in"
  [ "$status" -eq 2 ]                                         # refused (stub never reads the value)
  [[ "$output" != *"$secret"* ]] || return 1                             # the refusal message carries no value
  run grep -c "$secret" "$(agsec_store_file)"; [ "$output" -eq 0 ]   # nothing stored
}

@test "two concurrent store_add calls never silently lose a name" {
  setup_store
  local a b ra=0 rb=0 t="$BATS_TEST_TMPDIR"
  ( printf 'fake-a' | store_add LOCK_A ) 3>&- 2>"$t/a.err" & a=$!
  ( printf 'fake-b' | store_add LOCK_B ) 3>&- 2>"$t/b.err" & b=$!
  wait "$a" || ra=$?; wait "$b" || rb=$?
  # Each writer either stores its name or, when the 10 s lock wait runs out on a loaded machine, fails
  # loudly with the lock error. A writer that reports success must find its name in the store.
  [ "$ra" -eq 0 ] || [ "$rb" -eq 0 ]
  run store_names
  [ "$status" -eq 0 ]
  if [ "$ra" -eq 0 ]; then grep -qx LOCK_A <<<"$output" || return 1
  else grep -qF "Couldn't lock the store" "$t/a.err" || return 1; fi
  if [ "$rb" -eq 0 ]; then grep -qx LOCK_B <<<"$output" || return 1
  else grep -qF "Couldn't lock the store" "$t/b.err" || return 1; fi
  [ ! -e "$(agsec_config_dir)/.store.lock" ]                 # released
}

@test "store_names returns 2 with empty output when the store can't be decrypted" {
  setup_store
  rm -f "$(agsec_age_key_file)"
  age-keygen -pq -o "$(agsec_age_key_file)" 2>/dev/null     # a key the store was never encrypted to
  run store_names
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  run store_has "$AGENT_SECRETS_CANARY_NAME"
  [ "$status" -eq 2 ]
  local before; before="$(cat "$(agsec_store_file)")"
  run store_canary_insert                                    # must not re-seed over the real store
  [ "$status" -eq 2 ]
  [ "$(cat "$(agsec_store_file)")" = "$before" ]
}

@test "store_names returns 1 when there is no store yet; store_has matches a name exactly" {
  export AGENT_SECRETS_LIB="$REPO_ROOT/lib"
  # shellcheck source=/dev/null
  . "$REPO_ROOT/lib/common.sh"; . "$REPO_ROOT/lib/store.sh"
  run store_names
  [ "$status" -eq 1 ]
  setup_store
  printf 'fake' | store_add MY_API_KEY
  store_has MY_API_KEY
  run store_has MY.API.KEY                                   # '.' is not a wildcard
  [ "$status" -eq 1 ]
  run store_has MY_API
  [ "$status" -eq 1 ]
}

# A pipefail caller (receive, add) and a list longer than any pipe buffer: an early-exit reader (grep -q)
# kills the printf writer with SIGPIPE and reads a stored NAME as absent. 40000 names make that certain.
@test "store_has finds the first NAME of a long list under a pipefail caller" {
  export AGENT_SECRETS_LIB="$REPO_ROOT/lib"
  run bash -c 'set -euo pipefail; . "$1/common.sh"; . "$1/store.sh"
    store_names() { seq 0 39999 | sed "s/^/NAME_/"; }
    store_has NAME_0' _ "$AGENT_SECRETS_LIB"
  [ "$status" -eq 0 ]
}

@test "store_add drops one trailing CR from a CRLF line, keeps a CR at EOF" {
  setup_store
  printf 'v1\r\n' | store_add CR_LINE
  printf 'v1\r' | store_add CR_EOF
  run bash "$REPO_ROOT/bin/agent-secrets" run --no-egress -- sh -c 'printf %s "$CR_LINE" | wc -c'
  [ "$status" -eq 0 ]
  [ "$((output))" -eq 2 ]
  run bash "$REPO_ROOT/bin/agent-secrets" run --no-egress -- sh -c 'printf %s "$CR_EOF" | wc -c'
  [ "$status" -eq 0 ]
  [ "$((output))" -eq 3 ]
}

@test "store and key files are written with the right modes and leave no temp behind" {
  setup_store
  printf 'fake' | store_add MODE_K
  [ "$(stat -f %Lp "$(agsec_store_file)")" = 600 ]
  [ "$(stat -f %Lp "$(agsec_sops_config)")" = 600 ]
  [ "$(stat -f %Lp "$(age_key_cmd_path)")" = 700 ]
  printf 'AGE-SECRET-KEY-FAKE' | kc_add
  [ "$(stat -f %Lp "$(agsec_age_key_file)")" = 600 ]
  [ "$(cat "$(agsec_age_key_file)")" = AGE-SECRET-KEY-FAKE ]
  run find "$(agsec_config_dir)" -name '.secrets.env.*' -o -name '.agsec.*' -o -name '.agsec-*' -o -name '*.new' -o -name '.age.key.*'
  [ -z "$output" ]
}

# A lock records its owner's start time. A pid that is alive but started at another time belongs to an
# unrelated process the OS gave the dead owner's pid to: that lock is stale and is taken at once.
@test "a lock whose pid now belongs to a process started at another time is taken at once" {
  setup_store
  local d="$BATS_TEST_TMPDIR/x.lock" rc=0
  sleep 30 >/dev/null 2>&1 3>&- & local other=$!
  mkdir "$d"; printf '%s\n' "$other" >"$d/pid"; printf 'Thu Jan  1 00:00:00 1970\n' >"$d/started"
  agsec_lock "$d" 8 || rc=$?
  kill "$other" 2>/dev/null || true
  [ "$rc" -eq 0 ] || { echo "the lock was not taken"; return 1; }
  [ "$(cat "$d/pid")" != "$other" ] || return 1
  [ -s "$d/started" ] || { echo "no start time recorded"; return 1; }
  agsec_unlock "$d"
  [ ! -e "$d" ] || { echo "unlock left $(ls -A "$d")"; return 1; }
}

@test "a lock whose live owner's start time matches, or that has no start time, is not taken" {
  setup_store
  local d="$BATS_TEST_TMPDIR/x.lock" rc1=0 rc2=0
  sleep 30 >/dev/null 2>&1 3>&- & local owner=$!
  mkdir "$d"; printf '%s\n' "$owner" >"$d/pid"
  _agsec_pid_started "$owner" >"$d/started"
  agsec_lock "$d" 1 || rc1=$?
  rm -f "$d/started"                                   # a lock taken by an older version
  agsec_lock "$d" 1 || rc2=$?
  kill "$owner" 2>/dev/null || true
  [ "$rc1" -eq 1 ] || { echo "a live owner's lock was taken"; return 1; }
  [ "$rc2" -eq 1 ] || { echo "a live owner's lock with no start time was taken"; return 1; }
  [ "$(cat "$d/pid")" = "$owner" ] || return 1
}

# The start time is best effort: where it cannot be read, a free lock is still taken, with no start time.
@test "a free lock is taken when the owner's start time cannot be read" {
  setup_store
  local d="$BATS_TEST_TMPDIR/x.lock" rc=0
  _agsec_pid_started() { return 1; }
  agsec_lock "$d" 2 || rc=$?
  [ "$rc" -eq 0 ] || { echo "the free lock was not taken"; return 1; }
  [ -s "$d/pid" ] || return 1
  [ ! -e "$d/started" ] || { echo "an unreadable start time left a started file"; return 1; }
  agsec_unlock "$d"
  [ ! -e "$d" ] || return 1
}

# The start time is read in UTC, so a waiter in another time zone still matches a live owner's lock.
@test "a live owner's lock is not taken by a waiter in another time zone" {
  setup_store
  local d="$BATS_TEST_TMPDIR/x.lock" rc=0
  sleep 30 >/dev/null 2>&1 3>&- & local owner=$!
  mkdir "$d"; printf '%s\n' "$owner" >"$d/pid"
  TZ=Asia/Tokyo _agsec_pid_started "$owner" >"$d/started"
  TZ=America/Denver agsec_lock "$d" 1 || rc=$?
  kill "$owner" 2>/dev/null || true
  [ "$rc" -eq 1 ] || { echo "a live owner's lock was taken across time zones"; return 1; }
  [ "$(cat "$d/pid")" = "$owner" ] || return 1
}

# Only a start time read and found different marks a live pid as someone else's; a failed read does not.
@test "a live owner's lock is not taken when its start time cannot be read now" {
  setup_store
  local d="$BATS_TEST_TMPDIR/x.lock" rc=0
  sleep 30 >/dev/null 2>&1 3>&- & local owner=$!
  mkdir "$d"; printf '%s\n' "$owner" >"$d/pid"; _agsec_pid_started "$owner" >"$d/started"
  _agsec_pid_started() { return 1; }
  agsec_lock "$d" 1 || rc=$?
  kill "$owner" 2>/dev/null || true
  [ "$rc" -eq 1 ] || { echo "a live owner's lock was taken on a failed start-time read"; return 1; }
  [ "$(cat "$d/pid")" = "$owner" ] || return 1
}

# A steal removes the lock only when it still holds the pid AND start time the waiter judged dead: a fresh
# owner that was handed the same pid keeps its lock.
@test "a steal leaves a lock whose start time changed since it was judged dead" {
  setup_store
  local d="$BATS_TEST_TMPDIR/x.lock"
  mkdir "$d"; printf '4242\n' >"$d/pid"; printf 'Fri Jan  2 00:00:00 1970\n' >"$d/started"
  _agsec_lock_steal "$d" 4242 'Thu Jan  1 00:00:00 1970'
  [ -d "$d" ] || { echo "a fresh owner's lock was removed"; return 1; }
  [ "$(cat "$d/pid")" = 4242 ] || return 1
  _agsec_lock_steal "$d" 4242 'Fri Jan  2 00:00:00 1970'
  [ ! -e "$d" ] || { echo "the stale lock was not removed"; return 1; }
}

# F2: the right to steal ends with the process that holds it. A killed stealer used to leave DIR.steal behind,
# and no process could clear the lock after that.
@test "a stale lock is still taken after a process was killed while it cleared it" {
  setup_store
  local d="$BATS_TEST_TMPDIR/x.lock" dead rc=0 start=$SECONDS holder up="$BATS_TEST_TMPDIR/up"
  sh -c 'exit 0' & dead=$!; wait "$dead"
  # What an older version leaves when it is killed there.
  mkdir "$d" "$d.steal"; printf '%s\n' "$dead" >"$d/pid"
  agsec_lock "$d" 5 || rc=$?
  [ "$rc" -eq 0 ] || { echo "the lock was refused beside an old .steal"; return 1; }
  [ "$(cat "$d/pid")" != "$dead" ]
  [ ! -e "$d.steal" ]
  agsec_unlock "$d"
  # A record with NUL bytes, as a crash of the machine leaves it, reads the same to the waiter and the stealer.
  mkdir "$d"; printf '%s\n' "$dead" >"$d/pid"; printf 'Fri\0\0' >"$d/started"
  # shellcheck disable=SC2016  # expanded by the inner bash
  run agsec_bounded 60 bash -c '. "$1/lib/common.sh"; agsec_lock "$2" 5' _ "$REPO_ROOT" "$d"
  [ "$status" -eq 0 ] || { echo "a lock with NUL bytes in it: $status $output"; return 1; }
  rm -rf "$d"
  # This version: while a stealer is at work a second one keeps out, and a killed one is no obstacle.
  mkdir "$d"; printf '%s\n' "$dead" >"$d/pid"
  # shellcheck disable=SC2016  # the variables belong to perl
  /usr/bin/perl -e 'use Fcntl ":flock"; open(my $h, "<", $ARGV[0]) or die; flock($h, LOCK_EX) or die;
    open(my $u, ">", $ARGV[1]) or die; close $u; sleep 300' "$d" "$up" 3>&- & holder=$!
  while [ ! -e "$up" ] && [ $((SECONDS - start)) -lt 60 ]; do sleep 0.1; done
  _agsec_lock_steal "$d" "$dead" "" || rc=$?
  [ "$rc" -eq 1 ] && [ "$(cat "$d/pid")" = "$dead" ] || { kill -KILL "$holder"; echo "two stealers at once"; return 1; }
  kill -KILL "$holder"; wait "$holder" 2>/dev/null || true
  rc=0; agsec_lock "$d" 5 || rc=$?
  [ "$rc" -eq 0 ] || { echo "the lock was refused after the stealer was killed"; return 1; }
}

# Q10: a `grep` that stops at the first match (ugrep does; GNU grep with >/dev/null does not) must not
# turn a stored NAME into "absent" under pipefail. The list is far past a pipe buffer (~360 KB).
@test "store_has finds a NAME in a long list under pipefail with an early-exit grep" {
  setup_store
  mkdir -p "$BATS_TEST_TMPDIR/shim"
  printf '#!/bin/bash\nexec /usr/bin/grep -q "$@"\n' >"$BATS_TEST_TMPDIR/shim/grep"
  chmod +x "$BATS_TEST_TMPDIR/shim/grep"
  run bash -c "set -o pipefail; . '$REPO_ROOT/lib/common.sh'; . '$REPO_ROOT/lib/store.sh'
    store_names() { local i=0; printf 'WANTED_NAME\n'
      while [ \$i -lt 20000 ]; do printf 'FILLER_NAME_%05d\n' \$i; i=\$((i + 1)); done; }
    PATH='$BATS_TEST_TMPDIR/shim':\$PATH
    store_has WANTED_NAME"
  [ "$status" -eq 0 ] || { echo "store_has rc $status"; return 1; }
}

# A waiter judges the owner record it read. Here the second read of the pid fails, as it does when the owner
# releases and re-takes the lock between two reads; a re-read would call the owner dead and the steal would
# then match (and remove) the lock the same live owner just re-took.
@test "a waiter does not steal a live owner's lock when a later read of it fails" {
  setup_store
  local d="$BATS_TEST_TMPDIR/x.lock" rc=0 n="$BATS_TEST_TMPDIR/reads"
  sleep 30 >/dev/null 2>&1 3>&- & local owner=$!
  mkdir "$d"; printf '%s\n' "$owner" >"$d/pid"; _agsec_pid_started "$owner" >"$d/started"
  printf 0 >"$n"
  cat() {
    if [ "${1:-}" = "$d/pid" ]; then
      local c; c=$(($(command cat "$n") + 1)); printf '%s' "$c" >"$n"
      [ "$c" -ne 2 ] || return 1
    fi
    command cat "$@"
  }
  agsec_lock "$d" 1 || rc=$?
  unset -f cat
  kill "$owner" 2>/dev/null || true
  [ "$rc" -eq 1 ] || { echo "a live owner's lock was taken"; return 1; }
  [ "$(cat "$d/pid")" = "$owner" ] || { echo "the owner's lock was removed"; return 1; }
}
