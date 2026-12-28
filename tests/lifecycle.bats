#!/usr/bin/env bats
# tests/lifecycle.bats — one store through setup, add, run, rekey, share, receive, backup, restore on a
# clean second machine, rekey again and uninstall. The single commands are covered in their own files;
# these tests check what must still be true AFTER the next command. Made-up values, mock Keychain and gh.
bats_require_minimum_version 1.5.0
load test_helper
load lifecycle_helper

@test "lifecycle: awkward values reach the child byte for byte after add, rekey, backup, restore on a clean machine and a second rekey" {
  lc_machine_a; lc_machine_b; lc_remote; lc_make_values
  lc_setup_classical
  lc_add_values
  lc_values_intact "after add" || return 1
  run lc_rekey
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  lc_values_intact "after rekey" || return 1
  lc_answers 'y\n'; lc_bin rekey --finish >/dev/null 2>&1
  lc_values_intact "after rekey --finish" || return 1
  lc_bin backup --repo me/store --yes >/dev/null 2>&1

  # Machine A is lost: only the backup and the saved recovery key exist.
  lc_clone "$BATS_TEST_TMPDIR/clone"
  lc_on "$LC_B"; mkdir -p "$CFG"
  cp "$BATS_TEST_TMPDIR/clone/secrets.env" "$CFG/secrets.env"
  run lc_bin setup --restore <"$BATS_TEST_TMPDIR/new-recovery.key"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  lc_values_intact "after restore" || return 1
  printf '%s' "$LC_MARK-b" | lc_bin add ADDED_ON_B >/dev/null 2>&1
  lc_values_intact "after an add on the second machine" || return 1

  # Rekeying a second time is a no-op on a post-quantum store, and must not touch it.
  cp "$CFG/secrets.env" "$BATS_TEST_TMPDIR/before"
  run lc_rekey
  [ "$status" -eq 0 ]
  [[ "$output" == *"nothing to do"* ]] || return 1
  cmp -s "$BATS_TEST_TMPDIR/before" "$CFG/secrets.env"
  [ "$(lc_value ADDED_ON_B)" = "$LC_MARK-b" ]
}

@test "lifecycle: rekey, rollback, rekey again keeps every value, and only the last saved keys open the store" {
  lc_machine_a; lc_make_values
  lc_setup_classical; lc_add_values
  cp "$CFG/age.key" "$BATS_TEST_TMPDIR/old-primary.key"
  run lc_rekey; [ "$status" -eq 0 ]
  cp "$BATS_TEST_TMPDIR/new-recovery.key" "$BATS_TEST_TMPDIR/recovery-1.key"
  printf '%s' "$LC_MARK-between" | lc_bin add BETWEEN >/dev/null 2>&1
  run lc_rekey --rollback; [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  lc_values_intact "after rollback" || return 1
  lc_opens "$BATS_TEST_TMPDIR/old-recovery.key" "$CFG/secrets.env"
  run lc_rekey; [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  lc_values_intact "after the second rekey" || return 1
  [ "$(lc_value BETWEEN)" = "$LC_MARK-between" ]
  lc_opens "$BATS_TEST_TMPDIR/new-recovery.key" "$CFG/secrets.env"
  local k
  for k in recovery-1 old-recovery old-primary; do
    ! lc_opens "$BATS_TEST_TMPDIR/$k.key" "$CFG/secrets.env" || { echo "$k still opens the store"; return 1; }
  done
}

@test "lifecycle: awkward values survive share on one machine and receive on another, beside what was there" {
  lc_machine_a; lc_machine_b; lc_make_values
  lc_setup; lc_add_values
  lc_on "$LC_B"; lc_setup
  printf '%s' "$LC_MARK-mine" | lc_bin add MINE >/dev/null 2>&1
  local pub f n; pub="$(lc_bin pubkey 2>/dev/null)"
  for f in "$LC_VALS"/*; do
    n="$(basename "$f")"
    lc_on "$LC_A"; lc_answers 'y\n'
    lc_bin share "$n" --to "$pub" --singleton >"$BATS_TEST_TMPDIR/blob" 2>/dev/null || { echo "share $n"; return 1; }
    lc_on "$LC_B"; lc_answers "$n\\n"        # typed back: neither the name nor most values are plain
    lc_bin receive <"$BATS_TEST_TMPDIR/blob" >/dev/null 2>&1 || { echo "receive $n"; return 1; }
  done
  lc_values_intact "after share and receive" || return 1
  [ "$(lc_value MINE)" = "$LC_MARK-mine" ]
}

@test "lifecycle: a colleague who was sent one secret opens that blob only, never the store, before or after an add and a rekey" {
  lc_machine_a
  lc_setup_classical
  printf '%s' "$LC_MARK-one" | lc_bin add TEAM_WEBHOOK_SECRET >/dev/null 2>&1
  age-keygen -pq -o "$BATS_TEST_TMPDIR/colleague.key" 2>/dev/null
  local pub; pub="$(age-keygen -y "$BATS_TEST_TMPDIR/colleague.key")"
  lc_answers 'y\n'
  lc_bin share TEAM_WEBHOOK_SECRET --to "$pub" >"$BATS_TEST_TMPDIR/blob" 2>/dev/null
  # Positive control: the colleague's key does open what was sent.
  sed -n '/-BEGIN AGE ENC/,/-END AGE ENC/p' "$BATS_TEST_TMPDIR/blob" >"$BATS_TEST_TMPDIR/blob.age"
  [ "$(age -d -i "$BATS_TEST_TMPDIR/colleague.key" "$BATS_TEST_TMPDIR/blob.age")" = "$LC_MARK-one" ]
  _outside() {
    ! grep -qF -- "$pub" "$CFG/secrets.env" "$CFG/.sops.yaml" || { echo "$1: the colleague is a recipient"; return 1; }
    ! lc_opens "$BATS_TEST_TMPDIR/colleague.key" "$CFG/secrets.env" || { echo "$1: the colleague opens the store"; return 1; }
  }
  _outside "after share" || return 1
  printf '%s' "$LC_MARK-two" | lc_bin add TEAM_WEBHOOK_SECRET >/dev/null 2>&1
  _outside "after a rotation" || return 1
  run lc_rekey; [ "$status" -eq 0 ]
  _outside "after a rekey" || return 1
  [ "$(lc_value TEAM_WEBHOOK_SECRET)" = "$LC_MARK-two" ]
}

@test "lifecycle: every backup ever pushed opens with a recovery key the user was told to keep, across a rekey" {
  lc_machine_a; lc_remote
  lc_setup_classical
  printf '%s' "$LC_MARK-1" | lc_bin add FIRST >/dev/null 2>&1
  lc_bin backup --repo me/store --yes >/dev/null 2>&1
  run lc_rekey
  [ "$status" -eq 0 ]
  [[ "$output" == *"OLD recovery key still opens backups"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"Backed up to me/store"* ]] || return 1
  lc_answers 'y\n'
  run lc_bin rekey --finish
  [ "$status" -eq 0 ]
  [[ "$output" == *"OLD recovery key still opens old backups"* ]] || return 1
  printf '%s' "$LC_MARK-2" | lc_bin add SECOND >/dev/null 2>&1
  run lc_bin backup --repo me/store --yes
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 of 2 commits hold the store wrapped to keys other than your current ones"* ]] || { echo "$output"; return 1; }

  lc_clone "$BATS_TEST_TMPDIR/clone"
  local g="$BATS_TEST_TMPDIR/clone"
  git -C "$g" show HEAD~1:secrets.env >"$BATS_TEST_TMPDIR/old.env"
  git -C "$g" show HEAD:secrets.env >"$BATS_TEST_TMPDIR/new.env"
  lc_opens "$BATS_TEST_TMPDIR/old-recovery.key" "$BATS_TEST_TMPDIR/old.env"
  lc_opens "$BATS_TEST_TMPDIR/new-recovery.key" "$BATS_TEST_TMPDIR/new.env"
  ! lc_opens "$BATS_TEST_TMPDIR/old-recovery.key" "$BATS_TEST_TMPDIR/new.env" || return 1

  # The old backup is a working restore, not just a readable file.
  lc_machine_b; lc_on "$LC_B"; mkdir -p "$CFG"; cp "$BATS_TEST_TMPDIR/old.env" "$CFG/secrets.env"
  run lc_bin setup --restore <"$BATS_TEST_TMPDIR/old-recovery.key"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(lc_value FIRST)" = "$LC_MARK-1" ]
}

# Wrap each external tool the commands call so that its arguments are recorded, then run the real one.
_spy_argv() {
  local d="$BATS_TEST_TMPDIR/spy" t real; mkdir -p "$d"; ARGV_LOG="$BATS_TEST_TMPDIR/argv.log"; : >"$ARGV_LOG"
  for t in sops age age-keygen env git awk sed grep tr cat cp mv mktemp shasum base64 jq printenv head tail wc; do
    real="$(type -P "$t")" || continue
    printf '#!/bin/bash\nprintf "%%s\\n" "%s $*" >>"%s"\nexec "%s" "$@"\n' "$t" "$ARGV_LOG" "$real" >"$d/$t"
    chmod +x "$d/$t"
  done
  PATH="$d:$PATH"
}

@test "lifecycle: no value in any output, process argument, log or file left behind, from setup to uninstall" {
  lc_machine_a; lc_machine_b; lc_remote; lc_make_values
  local out="$BATS_TEST_TMPDIR/out.log" tmp="$BATS_TEST_TMPDIR/tmp" clean="$PATH" pub
  mkdir -p "$tmp"
  _spy_argv
  {
    export TMPDIR="$tmp"
    lc_setup_classical
    lc_add_values
    lc_bin list; lc_bin list --json; lc_bin doctor || true
    lc_bin run -- true
    lc_rekey
    lc_answers 'y\n'; lc_bin rekey --finish
    lc_bin backup --repo me/store --yes
    lc_on "$LC_B"; lc_setup; pub="$(lc_bin pubkey)"
    lc_on "$LC_A"; lc_answers 'y\n'; lc_bin share V_QUOTES --to "$pub" --singleton | tee "$BATS_TEST_TMPDIR/blob"
    lc_on "$LC_B"; lc_answers 'V_QUOTES\n'; lc_bin receive <"$BATS_TEST_TMPDIR/blob"
    # Refusals must not echo the value either.
    printf '%s\n%s' "$LC_MARK-l1" "$LC_MARK-l2" | lc_bin add TWO_LINES || true
    printf '%s' "$LC_MARK\\nx" | lc_bin add BACKSLASH_N || true
    lc_bin add "$LC_MARK-as-a-name" </dev/null || true
    lc_on "$LC_A"; lc_bin uninstall </dev/null
  } >"$out" 2>&1
  PATH="$clean"
  # The run really happened: every command reported, and the spies saw the tools at work.
  grep -q 'received V_QUOTES' "$out"
  grep -q 'uninstall complete' "$out"
  grep -q '^sops .*exec-env' "$ARGV_LOG"
  grep -q '^age .*-r' "$ARGV_LOG"
  local hit
  hit="$(LC_ALL=C grep -c "$LC_MARK" "$out" || true)"; [ "$hit" -eq 0 ] || { echo "a value reached the output"; return 1; }
  hit="$(LC_ALL=C grep -c "$LC_MARK" "$ARGV_LOG" || true)"; [ "$hit" -eq 0 ] || { echo "a value reached a process argument"; return 1; }
  hit="$(LC_ALL=C grep -rl "$LC_MARK" "$LC_A" "$LC_B" "$tmp" "$BATS_TEST_TMPDIR/remote" || true)"
  [ -z "$hit" ] || { echo "a value was left in: $hit"; return 1; }
  # No decrypted work file of any command is left, whatever it holds.
  hit="$(find "$LC_A" "$LC_B" \( -name '.agsec*' -o -name '.restore.??????' -o -name '.store.lock' \) ; find "$tmp" -mindepth 1 -name 'agsec-*')"
  [ -z "$hit" ] || { echo "left behind: $hit"; return 1; }
}

# --- findings of the 2026-12-22 lifecycle test pass, each fixed: these pin the fixes -----------------------

@test "LC-02: an add after recovery.pub went missing must not silently drop the saved recovery key from the store" {
  lc_machine_a
  lc_setup_classical
  printf '%s' "$LC_MARK-1" | lc_bin add FIRST >/dev/null 2>&1
  lc_opens "$BATS_TEST_TMPDIR/old-recovery.key" "$CFG/secrets.env"
  rm "$CFG/recovery.pub"
  run lc_bin add SECOND <<<"$LC_MARK-2"
  [ "$status" -eq 0 ]
  ! lc_opens "$BATS_TEST_TMPDIR/old-recovery.key" "$CFG/secrets.env" || return 1
  [[ "$output" == *"recovery.pub is missing"*"no longer opens it"* ]] || { echo "$output"; return 1; }
  # Said once, by the add that dropped it.
  run lc_bin add THIRD <<<"$LC_MARK-3"
  [ "$status" -eq 0 ]
  [[ "$output" != *"recovery.pub is missing"* ]] || { echo "$output"; return 1; }
}

@test "LC-04: a backup from one machine must not silently drop a secret the other machine backed up" {
  lc_machine_a; lc_machine_b; lc_remote
  lc_setup
  printf '%s' "$LC_MARK-1" | lc_bin add SHARED >/dev/null 2>&1
  lc_bin backup --repo me/store --yes >/dev/null 2>&1
  cp "$CFG/age.key" "$BATS_TEST_TMPDIR/saved.key"
  lc_clone "$BATS_TEST_TMPDIR/clone"
  lc_on "$LC_B"; mkdir -p "$CFG"; cp "$BATS_TEST_TMPDIR/clone/secrets.env" "$CFG/secrets.env"
  lc_bin setup --restore <"$BATS_TEST_TMPDIR/saved.key" >/dev/null 2>&1
  printf '%s' "$LC_MARK-b" | lc_bin add ONLY_ON_B >/dev/null 2>&1
  lc_bin backup --repo me/store --yes >/dev/null 2>&1
  lc_on "$LC_A"
  printf '%s' "$LC_MARK-a" | lc_bin add ONLY_ON_A >/dev/null 2>&1
  run lc_bin backup --repo me/store --yes
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  # Named, alone, with the commit that still holds it; and that commit does.
  [[ "$output" == *"this Mac's store does not: ONLY_ON_B."* ]] || { echo "$output"; return 1; }
  local rev; rev="$(sed -n 's/.*; commit \([0-9a-f]*\) in me\/store still holds them.*/\1/p' <<<"$output")"
  lc_clone "$BATS_TEST_TMPDIR/clone"
  git -C "$BATS_TEST_TMPDIR/clone" show "$rev:secrets.env" >"$BATS_TEST_TMPDIR/prev.env"
  lc_names_in "$BATS_TEST_TMPDIR/prev.env" | grep -qx ONLY_ON_B
  # A backup that drops nothing says nothing about it.
  printf '%s' "$LC_MARK-b" | lc_bin add ONLY_ON_B >/dev/null 2>&1
  run lc_bin backup --repo me/store --yes
  [ "$status" -eq 0 ]
  [[ "$output" != *"store does not"* ]] || { echo "$output"; return 1; }
}

@test "LC-10: add must refuse a value holding a NUL byte instead of storing it changed" {
  lc_machine_a; lc_setup
  run bash -c "printf 'lcmade\0up' | bash '$REPO_ROOT/bin/agent-secrets' add WITH_NUL"
  [ "$status" -eq 2 ]
  [[ "$output" == *"NUL byte"* && "$output" != *lcmade* ]] || { echo "$output"; return 1; }
  run lc_bin list
  [[ "$output" != *WITH_NUL* ]] || return 1
}

@test "LC-10: reading through perl keeps every other byte, strips one CRLF, and refuses endless or two-line input" {
  lc_machine_a; lc_setup
  local i
  # Every byte but NUL, LF and the backslash (which has its own rule), with no newline at the end.
  /usr/bin/perl -e 'binmode STDOUT; print map { chr } grep { $_ != 10 && $_ != 92 } 1..255' >"$BATS_TEST_TMPDIR/bytes"
  lc_bin add BYTES <"$BATS_TEST_TMPDIR/bytes" >/dev/null 2>&1
  lc_child_value BYTES "$BATS_TEST_TMPDIR/got"
  cmp "$BATS_TEST_TMPDIR/bytes" "$BATS_TEST_TMPDIR/got"
  printf 'abc\r\n' | lc_bin add CRLF >/dev/null 2>&1;  [ "$(lc_value CRLF)" = abc ]
  printf 'abc\r' | lc_bin add CR >/dev/null 2>&1;      [ "$(lc_value CR)" = $'abc\r' ]
  printf 'abc\n' | lc_bin add LF >/dev/null 2>&1;      [ "$(lc_value LF)" = abc ]
  for i in 'a\nb' 'a\n\n' '\nb' 'a\nb\0'; do
    run bash -c "printf '$i' | bash '$REPO_ROOT/bin/agent-secrets' add TWO"
    [ "$status" -eq 2 ]; [[ "$output" == *"SINGLE-LINE"* ]] || { echo "$i: $output"; return 1; }
  done
  run bash -c "yes | bash '$REPO_ROOT/bin/agent-secrets' add ENDLESS"
  [ "$status" -eq 2 ]
}

@test "add refuses a name that starts with sops_ before it asks for a value, and takes one that only looks like it (F9)" {
  lc_machine_a; lc_setup
  local before; before="$(shasum "$CFG/secrets.env" "$CFG/manifest.toml")"
  run --separate-stderr lc_bin add sops_token <<<"$LC_MARK-1"
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  # shellcheck disable=SC2154  # bats sets $stderr
  [[ "$stderr" == *"names that start with sops_"*"Choose another name."* ]] || { echo "$stderr"; return 1; }
  [[ "$stderr" != *"top-level"* && "$stderr" != *"$LC_MARK"* ]] || { echo "$stderr"; return 1; }
  [ "$(shasum "$CFG/secrets.env" "$CFG/manifest.toml")" = "$before" ]
  printf '%s' "$LC_MARK-2" | lc_bin add SOPS_TOKEN >/dev/null 2>&1
  [ "$(lc_value SOPS_TOKEN)" = "$LC_MARK-2" ]
}

@test "add takes a value of 64 KB, and refuses a longer or endless one without storing or showing it (F7)" {
  lc_machine_a; lc_setup
  local v="$BATS_TEST_TMPDIR/v" n before
  /usr/bin/perl -e 'print "k" x 65536' >"$v"
  # The limit counts the value, not the line end after it.
  { cat "$v"; printf '\r\n'; } | lc_bin add AT_LIMIT >/dev/null 2>&1
  lc_child_value AT_LIMIT "$BATS_TEST_TMPDIR/got"
  cmp "$v" "$BATS_TEST_TMPDIR/got"
  before="$(shasum "$CFG/secrets.env" "$CFG/manifest.toml")"
  for n in 65537 1500000; do
    /usr/bin/perl -e 'print "k" x shift' "$n" >"$v"
    run lc_bin add TOO_BIG <"$v"
    [ "$status" -eq 2 ]
    [[ "$output" == *"more than 64 KB"* && "$output" != *kkkk* ]] || { echo "$output" | cut -c1-300; return 1; }
  done
  # One line with no end: refused at the limit, never read until memory runs out. perl stops when nobody reads any
  # more; `yes | tr` does not where SIGPIPE is ignored, as on GitHub's runners, and then hangs the suite.
  run agsec_bounded 60 bash "$REPO_ROOT/bin/agent-secrets" add TOO_BIG \
    < <(exec 3>&-; /usr/bin/perl -e 'while (print "k" x 65536) {}' 2>/dev/null)
  [ "$status" -eq 2 ]
  [ "$(shasum "$CFG/secrets.env" "$CFG/manifest.toml")" = "$before" ]
}

@test "LC-11: add's multi-line refusal must not send the user to share/receive, which refuse multi-line values too" {
  lc_machine_a; lc_setup
  run lc_bin add TWO_LINES <<<"$LC_MARK-1"$'\n'"$LC_MARK-2"
  [ "$status" -eq 2 ]
  [[ "$output" != *"travel via share/receive"* ]] || return 1
}
