#!/usr/bin/env bats
# tests/lifecycle_faults.bats — a store that two commands write at once, whose command is killed halfway, or
# whose disk is full or read-only: the next command must still read it, nothing already stored may be lost,
# and a command that did not store must not say it did. Made-up values, mock Keychain and gh.
bats_require_minimum_version 1.5.0
load test_helper
load lifecycle_helper

_fixture() {
  lc_machine_a; lc_setup
  printf '%s' "$LC_MARK-kept" | lc_bin add KEPT >/dev/null 2>&1
}
# The store still reads, KEPT is unchanged, and the next add works and leaves nothing behind.
_usable() {  # WHEN
  [ "$(lc_value KEPT)" = "$LC_MARK-kept" ] || { echo "$1: KEPT was lost or changed"; return 1; }
  printf '%s' "$LC_MARK-next" | lc_bin add NEXT >/dev/null 2>&1 || { echo "$1: the next add failed"; return 1; }
  [ "$(lc_value NEXT)" = "$LC_MARK-next" ] || { echo "$1: the next add did not store"; return 1; }
  [ "$(lc_value KEPT)" = "$LC_MARK-kept" ] || { echo "$1: the next add lost KEPT"; return 1; }
  [ ! -e "$CFG/.store.lock" ] || { echo "$1: the lock is still held"; return 1; }
  local hit; hit="$(LC_ALL=C grep -rl "$LC_MARK" "$AGENT_SECRETS_HOME" || true)"
  [ -z "$hit" ] || { echo "$1: a value in clear in $hit"; return 1; }
}

@test "faults: eight adds and a receive at the same time all land, each with its own value" {
  _fixture
  lc_answers 'y\n'
  lc_bin share KEPT --to self >"$BATS_TEST_TMPDIR/blob" 2>/dev/null
  local i pids="" p
  for i in 1 2 3 4 5 6 7 8; do
    ( printf '%s' "$LC_MARK-$i" | lc_bin add "PAR_$i" >"$BATS_TEST_TMPDIR/par.$i" 2>&1 ) 3>&- & pids="$pids $!"
  done
  ( lc_bin receive --yes --rename PAR_R <"$BATS_TEST_TMPDIR/blob" >"$BATS_TEST_TMPDIR/par.r" 2>&1 ) 3>&- & pids="$pids $!"
  for p in $pids; do wait "$p" || { cat "$BATS_TEST_TMPDIR"/par.*; return 1; }; done
  for i in 1 2 3 4 5 6 7 8; do
    [ "$(lc_value "PAR_$i")" = "$LC_MARK-$i" ] || { echo "PAR_$i was lost or changed"; return 1; }
    [ "$(grep -c "^name = \"PAR_$i\"$" "$CFG/manifest.toml")" -eq 1 ] || { echo "PAR_$i: manifest row"; return 1; }
  done
  [ "$(lc_value PAR_R)" = "$LC_MARK-kept" ]
  _usable "after parallel writers"
}

@test "faults: an add killed at any step leaves the old store or the new one, and the next add works" {
  local at tool n when d
  LC_B="$AGENT_SECRETS_HOME"      # setup's home, for teardown
  for at in "sops 1 before" "sops 2 before" "sops 2 after" "mv 1 before" "mv 1 after" "mv 2 before" "mv 2 after"; do
    read -r tool n when <<<"$at"
    AGENT_SECRETS_HOME="$(mktemp -d "$BATS_TEST_TMPDIR/home.XXXXXX")"; export AGENT_SECRETS_HOME
    _fixture
    d="$(lc_kill_shim "$tool" "$n" "$when")"
    run env PATH="$d:$PATH" bash -c "printf '$LC_MARK-new' | bash '$REPO_ROOT/bin/agent-secrets' add NEW"
    [ -e "$d/fired" ] || { echo "$at: never reached"; return 1; }
    [ "$status" -ne 0 ] || { echo "$at: a killed add reported success"; return 1; }
    [[ "$output" != *"stored NEW"* ]] || return 1
    if lc_bin list 2>/dev/null | grep -qw NEW; then
      [ "$(lc_value NEW)" = "$LC_MARK-new" ] || { echo "$at: NEW is listed with a wrong value"; return 1; }
    fi
    _usable "add killed at $at" || return 1
    rm -rf "$AGENT_SECRETS_HOME"
  done
}

@test "faults: a receive killed while it stores leaves a store the next receive completes" {
  _fixture
  lc_answers 'y\n'
  lc_bin share KEPT --to self >"$BATS_TEST_TMPDIR/blob" 2>/dev/null
  local d; d="$(lc_kill_shim mv 2 before)"
  run env PATH="$d:$PATH" bash "$REPO_ROOT/bin/agent-secrets" receive --yes --rename GOT <"$BATS_TEST_TMPDIR/blob"
  [ -e "$d/fired" ]
  [ "$status" -ne 0 ]
  [ "$(lc_value KEPT)" = "$LC_MARK-kept" ]
  run lc_bin receive --yes --rename GOT <"$BATS_TEST_TMPDIR/blob"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(lc_value GOT)" = "$LC_MARK-kept" ]
}

@test "faults: a backup killed at its push claims nothing, and the next backup pushes the store" {
  _fixture; lc_remote
  lc_bin backup --repo me/store --yes >/dev/null 2>&1
  printf '%s' "$LC_MARK-2" | lc_bin add LATER >/dev/null 2>&1
  local d; d="$(mktemp -d "$BATS_TEST_TMPDIR/kill.XXXXXX")"
  cat >"$d/git" <<SH
#!/bin/bash
case " \$* " in *" push "*) : >'$d/fired'; kill -KILL "\$PPID"; exit 1 ;; esac
exec '$(type -P git)' "\$@"
SH
  chmod +x "$d/git"
  run env PATH="$d:$PATH" bash "$REPO_ROOT/bin/agent-secrets" backup --repo me/store --yes
  [ -e "$d/fired" ]
  [ "$status" -ne 0 ]
  [[ "$output" != *"backed up"* ]] || return 1
  run lc_bin backup --repo me/store --yes
  [ "$status" -eq 0 ]
  lc_clone "$BATS_TEST_TMPDIR/clone"
  cmp -s "$BATS_TEST_TMPDIR/clone/secrets.env" "$CFG/secrets.env"
  _usable "after a killed backup"
}

@test "faults: an uninstall killed halfway is finished by the next one, and the kept store still opens" {
  local n d f
  LC_B="$AGENT_SECRETS_HOME"
  for n in 1 2 3; do
    AGENT_SECRETS_HOME="$(mktemp -d "$BATS_TEST_TMPDIR/home.XXXXXX")"; export AGENT_SECRETS_HOME
    mkdir -p "$AGENT_SECRETS_HOME/bin"; echo mine >"$AGENT_SECRETS_HOME/bin/claude-agent"
    _fixture
    d="$(mktemp -d "$BATS_TEST_TMPDIR/kill.XXXXXX")"
    cat >"$d/rm" <<SH
#!/bin/bash
case " \$* " in *"/bin/"*) n=\$(( \$(cat '$d/n' 2>/dev/null || echo 0) + 1 )); echo "\$n" >'$d/n'
  [ "\$n" -ne $n ] || { : >'$d/fired'; kill -KILL "\$PPID"; exit 1; } ;; esac
exec '$(type -P rm)' "\$@"
SH
    chmod +x "$d/rm"
    run env PATH="$d:$PATH" bash "$REPO_ROOT/bin/agent-secrets" uninstall </dev/null
    [ -e "$d/fired" ] || { echo "kill $n never reached"; return 1; }
    [[ "$output" != *"uninstall complete"* ]] || return 1
    run lc_bin uninstall </dev/null
    [ "$status" -eq 0 ] || { echo "kill $n: $output"; return 1; }
    [ "$(cat "$AGENT_SECRETS_HOME/bin/claude-agent")" = mine ] || { echo "kill $n: the user's own file is gone"; return 1; }
    for f in "$AGENT_SECRETS_HOME"/bin/*; do [ -e "$f" ] || { echo "kill $n: dangling $f"; return 1; }; done
    [ ! -e "$AGENT_SECRETS_HOME/bin/cursor-agent" ] && [ ! -e "$AGENT_SECRETS_HOME/bin/apiKeyHelper" ] || { echo "kill $n: residue"; return 1; }
    [ "$(lc_value KEPT)" = "$LC_MARK-kept" ]
    rm -rf "$AGENT_SECRETS_HOME"
  done
}

# Run agent-secrets where no file may grow past KB kilobytes: every write past it fails, as on a full disk
# (the signal is ignored, so the writer sees a failed write). Works for root too, which ignores file modes.
_full_disk() {  # KB ARGS...
  local kb="$1"; shift
  # shellcheck disable=SC2016  # expanded by the inner bash
  run bash -c 'trap "" XFSZ; ulimit -f "$1"; shift; exec bash "$REPO_ROOT/bin/agent-secrets" "$@"' sh "$kb" "$@"
}

@test "faults: on a full disk add, receive, share, rekey and backup all fail, claim nothing, and change nothing" {
  lc_machine_a; lc_remote
  lc_setup_classical
  printf '%s' "$LC_MARK-kept" | lc_bin add KEPT >/dev/null 2>&1
  lc_bin backup --repo me/store --yes >/dev/null 2>&1
  head -c 6000 /dev/zero | tr '\0' x >"$BATS_TEST_TMPDIR/big"
  lc_bin add BIG <"$BATS_TEST_TMPDIR/big" >/dev/null 2>&1
  lc_answers 'y\n'
  lc_bin share BIG --to self >"$BATS_TEST_TMPDIR/blob" 2>/dev/null
  cp "$CFG/secrets.env" "$BATS_TEST_TMPDIR/before"
  _same() { cmp -s "$BATS_TEST_TMPDIR/before" "$CFG/secrets.env" || { echo "$1 changed the store"; return 1; }; }

  _full_disk 3 add OTHER <"$BATS_TEST_TMPDIR/big"            # the decrypted copy does not fit
  [ "$status" -ne 0 ]; [[ "$output" != *"stored OTHER"* ]] || return 1; _same "add (work copy)" || return 1
  _full_disk 7 add OTHER <<<"$LC_MARK-small"                 # the work copy fits, the new store does not
  [ "$status" -ne 0 ]; [[ "$output" != *"stored OTHER"* ]] || return 1; _same "add (store)" || return 1
  _full_disk 3 receive --yes --rename GOT <"$BATS_TEST_TMPDIR/blob"
  [ "$status" -ne 0 ]; [[ "$output" != *"received GOT"* ]] || return 1; _same receive || return 1
  lc_answers 'y\n'
  _full_disk 3 share BIG --to self
  [ "$status" -ne 0 ]; [[ "$output" != *"BEGIN AGENT-SECRETS SHARE"* ]] || { echo "share printed a cut envelope"; return 1; }
  lc_answers 'y\n\n'
  _full_disk 7 rekey
  [ "$status" -ne 0 ]; [[ "$output" != *"re-keyed:"* ]] || return 1; _same rekey || return 1
  _full_disk 7 backup --repo me/store --yes
  [ "$status" -ne 0 ]; [[ "$output" != *"backed up"* && "$output" != *"up to date"* ]] || return 1

  _usable "after a full disk" || return 1
  run lc_rekey                                               # space again: the interrupted rekey completes
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(lc_value KEPT)" = "$LC_MARK-kept" ]
}

@test "faults: a setup and a restore that run out of disk fail, and the re-run succeeds" {
  lc_machine_a
  _full_disk 4 setup --headless --no-discovery </dev/null
  [ "$status" -ne 0 ]
  [[ "$output" != *"You're set up"* ]] || return 1
  cp "$CFG/recovery.key" "$BATS_TEST_TMPDIR/told.key"        # the failed run told the user to save this file
  lc_setup
  printf '%s' "$LC_MARK-kept" | lc_bin add KEPT >/dev/null 2>&1
  lc_opens "$BATS_TEST_TMPDIR/told.key" "$CFG/secrets.env"   # so that key, not a newer one, must open the store

  lc_machine_b; cp "$CFG/recovery.key" "$BATS_TEST_TMPDIR/saved.key"; cp "$CFG/secrets.env" "$BATS_TEST_TMPDIR/copy.env"
  lc_on "$LC_B"; mkdir -p "$CFG"; cp "$BATS_TEST_TMPDIR/copy.env" "$CFG/secrets.env"
  _full_disk 1 setup --restore <"$BATS_TEST_TMPDIR/saved.key"
  [ "$status" -ne 0 ]
  [[ "$output" != *"restore verified"* ]] || return 1
  cmp -s "$BATS_TEST_TMPDIR/copy.env" "$CFG/secrets.env"
  run lc_bin setup --restore <"$BATS_TEST_TMPDIR/saved.key"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(lc_value KEPT)" = "$LC_MARK-kept" ]
}

@test "faults: a read-only store folder fails add and receive, and run still works from it" {
  [ "$(id -u)" -ne 0 ] || skip "root ignores file modes"
  _fixture
  lc_answers 'y\n'
  lc_bin share KEPT --to self >"$BATS_TEST_TMPDIR/blob" 2>/dev/null
  cp "$CFG/secrets.env" "$BATS_TEST_TMPDIR/before"
  chmod 500 "$CFG"
  run lc_bin add OTHER <<<"$LC_MARK-x"
  [ "$status" -ne 0 ]; [[ "$output" != *"stored OTHER"* ]] || return 1
  run lc_bin receive --yes --rename GOT <"$BATS_TEST_TMPDIR/blob"
  [ "$status" -ne 0 ]; [[ "$output" != *"received GOT"* ]] || return 1
  cmp -s "$BATS_TEST_TMPDIR/before" "$CFG/secrets.env"
  [ "$(lc_value KEPT)" = "$LC_MARK-kept" ]
  chmod 700 "$CFG"
  _usable "after the folder is writable again"
}

# --- findings (docs/review/store-lifecycle-tests-2026-12-22.md): each fails today, so each is skipped -----

@test "LC-01: a setup killed while it mints the keys must end, after a re-run, with a recovery key that opens the store" {
  skip "LC-01: cmd/setup.sh _key_ceremony resumes on age.key alone, so recovery.pub stays empty or is never minted"
  local n
  LC_B="$AGENT_SECRETS_HOME"
  # age-keygen calls on a fresh setup: 3 derives age.pub, 5 derives recovery.pub.
  for n in 3 5; do
    AGENT_SECRETS_HOME="$(mktemp -d "$BATS_TEST_TMPDIR/home.XXXXXX")"; export AGENT_SECRETS_HOME
    lc_machine_a
    local d; d="$(lc_kill_shim age-keygen "$n" before)"
    PATH="$d:$PATH" lc_setup || true
    [ -e "$d/fired" ]
    run lc_bin setup --headless --no-discovery </dev/null
    [ "$status" -eq 0 ]
    [ -s "$CFG/recovery.key" ] || { echo "kill at $n: no recovery key was ever made"; return 1; }
    lc_opens "$CFG/recovery.key" "$CFG/secrets.env" || { echo "kill at $n: the kept recovery key opens nothing"; return 1; }
  done
}

@test "LC-12: an add that stored the secret but could not write manifest.toml must not report a failure" {
  skip "LC-12: lib/store.sh _store_manifest_upsert's append fails under set -e after the store was replaced"
  [ "$(id -u)" -ne 0 ] || skip "root ignores file modes"
  _fixture
  chmod 400 "$CFG/manifest.toml"
  run lc_bin add OTHER <<<"$LC_MARK-x"
  # Stored and exit 0 with a warning, or not stored and exit non-zero; never stored and exit 1.
  if lc_bin list | grep -qw OTHER; then [ "$status" -eq 0 ]; else [ "$status" -ne 0 ]; fi
}

@test "LC-13: add in a read-only store folder must say so, not blame another agent-secrets process" {
  skip "LC-13: lib/common.sh agsec_lock cannot tell an unwritable folder from a held lock"
  [ "$(id -u)" -ne 0 ] || skip "root ignores file modes"
  _fixture
  chmod 500 "$CFG"
  run lc_bin add OTHER <<<"$LC_MARK-x"
  [ "$status" -ne 0 ]
  [[ "$output" != *"another agent-secrets process"* ]] || return 1
}
