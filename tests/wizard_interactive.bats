#!/usr/bin/env bats
# tests/wizard_interactive.bats — regression locks for the INTERACTIVE wizard paths, from the
# 2026-08-16 failed first-run (docs/plans/ONBOARDING_UX_REBUILD.md). F3 = the [4/7] abort;
# F2 = the unverified recovery-key delete. The screen functions are sourced directly (setup.sh's
# execute-only guard) and driven with canned stdin — deterministic, no PTY. Synthetic-HOME only.
load test_helper

# Source the wizard's screen functions and run ONE of them with canned stdin.
# $1 = printf-format canned input; rest = function + args.
_wiz() {
  local input="$1"; shift
  export AGENT_SECRETS_LIB="$REPO_ROOT/lib"
  printf '%b' "$input" | bash -c '. "$REPO_ROOT/cmd/setup.sh"; "$@"' _ "$@"
}

setup_file() { :; }

# ---- F3: [4/7] must never abort the wizard -----------------------------------------------------

@test "F3: empty value at the custom-secret prompt SKIPS after one retry — no abort (the author's crash)" {
  export AGENT_SECRETS_LIB="$REPO_ROOT/lib"
  # menu 3 (custom) → name → empty value → empty again ⇒ skip. Pre-fix: store_add's fail-closed
  # die killed the whole wizard here (set -e), stranding screens 5–7.
  run _wiz '3\nCODA_API_TOKEN\n\n\n' _first_secret
  [ "$status" -eq 0 ]
  [[ "$output" == *"clipboard may be empty"* ]] || return 1     # names the real cause
  [[ "$output" == *"agent-secrets add CODA_API_TOKEN"* ]] || return 1  # hands over the later path
  [[ "$output" != *"ERROR"* ]] || return 1                      # no store_add die reached the user
}

@test "F3: empty once then a real value on the retry stores it (value never surfaced)" {
  setup_store
  run _wiz '3\nCODA_API_TOKEN\n\nval-regression-f3\n' _first_secret
  [ "$status" -eq 0 ]
  [[ "$output" == *"stored CODA_API_TOKEN"* ]] || return 1
  [[ "$output" != *"val-regression-f3"* ]] || return 1
  run bash -c '. "$REPO_ROOT/lib/common.sh"; . "$REPO_ROOT/lib/keychain.sh"; . "$REPO_ROOT/lib/store.sh"; store_has CODA_API_TOKEN'
  [ "$status" -eq 0 ]
}

@test "F3: the menu offers an explicit skip — finishing setup without a first secret is a supported path" {
  export AGENT_SECRETS_LIB="$REPO_ROOT/lib"
  run _wiz '4\n' _first_secret
  [ "$status" -eq 0 ]
  [[ "$output" == *"skip for now"* ]] || return 1
  [[ "$output" == *"Skipped"* ]] || return 1
}

@test "menu: four bad answers cancel the first secret — setup continues, nothing stored" {
  run _wiz '9\n9\n9\n9\n' _first_secret
  [ "$status" -eq 0 ]
  [[ "$output" == *"Enter a number from 1 to 4"* ]] || return 1
  [[ "$output" == *"Skipped"* ]] || return 1
  [ ! -e "$AGENT_SECRETS_HOME/.config/secrets/secrets.env" ]
}

@test "menu: EOF at the first-secret menu skips — nothing stored" {
  run _wiz '' _first_secret
  [ "$status" -eq 0 ]
  [[ "$output" == *"Skipped"* ]] || return 1
  [[ "$output" != *"Value for"* ]] || return 1                   # no value prompt under an unchosen name
  [ ! -e "$AGENT_SECRETS_HOME/.config/secrets/secrets.env" ]
}

@test "menu: a bad answer asks again, then the explicit skip skips" {
  run _wiz '7\n4\n' _first_secret
  [ "$status" -eq 0 ]
  [[ "$output" == *"Enter a number from 1 to 4"* ]] || return 1
  [[ "$output" == *"Skipped"* ]] || return 1
  [ ! -e "$AGENT_SECRETS_HOME/.config/secrets/secrets.env" ]
}

@test "F3: an invalid custom NAME re-prompts instead of reaching store_add's fatal die" {
  setup_store
  run _wiz '3\nBAD-NAME\nGOOD_NAME\nval-regression-name\n' _first_secret
  [ "$status" -eq 0 ]
  [[ "$output" == *"invalid name 'BAD-NAME'"* ]] || return 1
  [[ "$output" == *"stored GOOD_NAME"* ]] || return 1
}

# (The canary-arming prompt was removed from the wizard on 2026-09-17 — a default-`no` keystroke
# almost every first run spent on Enter. Arming is `agent-secrets add <canary NAME>`, which doctor
# names; the F3 ladder it shared with the first secret is still locked by the tests above.)

# ---- F2: no destructive delete on an unverified assertion --------------------------------------

# Mint a throwaway recovery keypair under the synthetic HOME; echoes the private-key line.
_mint_rec() {
  export AGENT_SECRETS_LIB="$REPO_ROOT/lib"
  mkdir -p "$AGENT_SECRETS_HOME/.config/secrets"
  age-keygen -pq -o "$AGENT_SECRETS_HOME/.config/secrets/recovery.key" 2>/dev/null
  grep -m1 '^AGE-SECRET-KEY-' "$AGENT_SECRETS_HOME/.config/secrets/recovery.key"
}

@test "F2: a WRONG paste-back keeps recovery.key on disk — the delete needs verified proof (the loss lock)" {
  _mint_rec >/dev/null
  # Pre-rebuild, a bare default-y confirm deleted the file with zero verification.
  # 'y' clears the opt-in gate ("Save it off this Mac now?"), then two wrong pastes.
  run _wiz 'y\n\nAGE-SECRET-KEY-1WRONGWRONGWRONG\n\nAGE-SECRET-KEY-1WRONGAGAIN\n' \
      _recovery_handoff "$AGENT_SECRETS_HOME/.config/secrets/recovery.key"
  [ "$status" -eq 0 ]
  [ -f "$AGENT_SECRETS_HOME/.config/secrets/recovery.key" ]        # NOT deleted
  [[ "$output" == *"the key stays where it is safe"* ]] || return 1
  [[ "$output" == *"didn't match"* ]] || return 1
}

@test "F2: two EMPTY entries keep recovery.key on disk (skip is safe, never destructive)" {
  _mint_rec >/dev/null
  run _wiz 'y\n\n\n\n\n' _recovery_handoff "$AGENT_SECRETS_HOME/.config/secrets/recovery.key"
  [ "$status" -eq 0 ]
  [ -f "$AGENT_SECRETS_HOME/.config/secrets/recovery.key" ]
  [[ "$output" == *"nothing was pasted"* ]] || return 1
}

@test "F2: a VERIFIED paste-back deletes the on-disk copy (and never echoes the key)" {
  local keyline; keyline="$(_mint_rec)"
  run _wiz "y\n\n${keyline}\n" _recovery_handoff "$AGENT_SECRETS_HOME/.config/secrets/recovery.key"
  [ "$status" -eq 0 ]
  [ ! -f "$AGENT_SECRETS_HOME/.config/secrets/recovery.key" ]      # verified ⇒ removed
  [[ "$output" == *"verified saved"* ]] || return 1
  [[ "$output" != *"$keyline"* ]] || return 1                      # names-only: key never surfaced
}

# The handoff on a FIFO (fd 5 holds it open: bats owns fd 3; stdin stays open, so each read blocks like a terminal) with a pbcopy that keeps the
# clipboard in a file: the test sees the clipboard at each prompt. Bounded waits poll a condition.
_handoff_live() {  # → starts the handoff in the background; $HPID, fd 5 = its stdin
  local h="$AGENT_SECRETS_HOME"
  mkdir -p "$h/clipbin"; : >"$h/clip"
  printf '#!/usr/bin/env bash\ncat >"%s/clip"\n' "$h" >"$h/clipbin/pbcopy"; chmod +x "$h/clipbin/pbcopy"
  mkfifo "$h/in"; exec 5<>"$h/in"
  PATH="$h/clipbin:$PATH" bash -c '. "$REPO_ROOT/lib/common.sh"; . "$REPO_ROOT/lib/ui.sh"; . "$REPO_ROOT/lib/recovery.sh"
    _recovery_handoff "$1"' _ "$h/.config/secrets/recovery.key" <"$h/in" >"$h/out" 2>&1 3>&- &
  HPID=$!
}
# Assertion wrapper: on failure, stop the handoff first so no blocked child outlives the test.
_h() { "$@" && return 0; kill "$HPID" 2>/dev/null; return 1; }
_until() { local _; for _ in $(seq 200); do eval "$1" && return 0; sleep 0.1; done; echo "timed out: $1"; return 1; }

@test "recovery: the key stays on the clipboard until the user says it is saved, then is cleared (P20, K6)" {
  local keyline; keyline="$(_mint_rec)"
  _handoff_live
  printf 'y\n' >&5
  _h _until 'grep -q "Press Enter once it is saved" "$AGENT_SECRETS_HOME/out"' || return 1
  sleep 1                                                          # the handoff is now blocked at that prompt
  _h [ "$(cat "$AGENT_SECRETS_HOME/clip")" = "$keyline" ] || return 1   # still there: the user can paste it
  printf '\n' >&5
  _h _until 'grep -q "RECOVERY key (from where you saved it)" "$AGENT_SECRETS_HOME/out"' || return 1
  _h [ ! -s "$AGENT_SECRETS_HOME/clip" ] || return 1                    # cleared before the paste-back
  printf '%s' "$keyline" >"$AGENT_SECRETS_HOME/clip"                # copied back out of the password manager
  printf '%s\n' "$keyline" >&5
  wait "$HPID"
  grep -q "verified saved" "$AGENT_SECRETS_HOME/out"
  [ ! -s "$AGENT_SECRETS_HOME/clip" ]                              # and not left there afterwards (M1)
}

@test "recovery: a hangup while the key is on the clipboard clears the clipboard (K5)" {
  _mint_rec >/dev/null
  _handoff_live
  printf 'y\n' >&5
  _h _until 'grep -q "Press Enter once it is saved" "$AGENT_SECRETS_HOME/out"' || return 1
  sleep 1
  _h [ -s "$AGENT_SECRETS_HOME/clip" ] || return 1
  kill -HUP "$HPID"
  local rc=0; wait "$HPID" || rc=$?
  [ "$rc" -eq 129 ]
  [ ! -s "$AGENT_SECRETS_HOME/clip" ]
}

@test "recovery: declining the offer is a first-class answer — file kept, no failure tone, no prompts" {
  _mint_rec >/dev/null
  run _wiz 'n\n' _recovery_handoff "$AGENT_SECRETS_HOME/.config/secrets/recovery.key"
  [ "$status" -eq 0 ]
  [ -f "$AGENT_SECRETS_HOME/.config/secrets/recovery.key" ]        # kept, untouched
  [[ "$output" == *"Later it is"* ]] || return 1
  [[ "$output" != *"from where you saved it"* ]] || return 1       # the paste ceremony never ran
}

# ---- End-to-end: the full interactive wizard on a real PTY (expect) ----------------------------
# These drive `bin/agent-secrets setup` exactly as a human at a terminal — the path the unattended
# suite can never cover, and the one that failed in the field. The Keychain populate no longer
# prompts (it goes file → pipe → `security -i`, and the mock honours `-i`), and the canary prompt
# is gone — so the drives below answer only the recovery save and the first-secret screen.

@test "E2E: the author's failed first-run now reaches [6/6] — empty pastes everywhere, nothing aborts, nothing destroyed" {
  command -v expect >/dev/null 2>&1 || skip "expect not available"
  cat >"$AGENT_SECRETS_HOME/drive.exp" <<'EOF'
# One wall-clock bound on the whole drive, and no per-expect timeout. A timeout action in expect_after
# never fires on this expect, wherever it is declared (measured 2026-11-07, expect 5.45): a timed-out
# `expect` returns silently, so a slow wizard under load lost its output tail, then blocked forever in
# `wait` while the wizard sat in kernel exit waiting for its pty to drain. An early exit makes the next
# expect or send fail, which also fails the drive.
set timeout -1
after 900000 { puts "\nDESYNC-TIMEOUT"; exit 90 }
spawn env -u CLAUDECODE -u CLAUDE_CODE -u CURSOR_AGENT -u CURSOR_TRACE_ID -u TERM_PROGRAM bash $env(REPO_ROOT)/bin/agent-secrets setup
# `sleep 1` before answering any HIDDEN prompt: bash's `read -s` termios switch FLUSHES queued
# input, so an answer sent in the µs between prompt-print and read-start is silently discarded
# (measured — the race hung the wizard at the second prove-read).
expect "Save it off this Mac now?" { send "y\r" }
expect "Press Enter once it is saved" { sleep 1; send "\r" }
expect "RECOVERY key (from where you saved it)" { sleep 1; send "\r" }
expect "Press Enter once it is saved" { sleep 1; send "\r" }
expect "RECOVERY key (from where you saved it)" { sleep 1; send "\r" }
expect -ex {choose [1-4, Enter = 1]:} { send "3\r" }
expect "name:" { send "CODA_API_TOKEN\r" }
expect "Value for CODA_API_TOKEN" { sleep 1; send "\r" }
expect "Value for CODA_API_TOKEN" { sleep 1; send "\r" }
expect eof { }
catch wait result
# A signal death reads as 0 in field 3 (measured), so it must not pass as a clean exit.
if {[llength $result] > 4} { puts "\nWIZARD-KILLED $result"; exit 92 }
exit [lindex $result 3]
EOF
  run expect "$AGENT_SECRETS_HOME/drive.exp"
  [ "$status" -eq 0 ]
  [[ "$output" == *"You're set up"* ]] || return 1                                # [6/6] reached
  [[ "$output" == *"Keychain custody — primary"* ]] || return 1                   # no paste, no prompt
  [ -f "$AGENT_SECRETS_HOME/.config/secrets/recovery.key" ]                       # unverified ⇒ KEPT (F2)
  [ -L "$AGENT_SECRETS_HOME/bin/claude-agent" ]                                   # screen 4 ran
  [ -L "$AGENT_SECRETS_HOME/bin/apiKeyHelper" ]
  grep -q done "$AGENT_SECRETS_HOME/.local/state/agent-secrets/wizard-state.json" # wizard state: done
}

@test "E2E: happy path — verified recovery paste-back + a stored first secret, to [6/6]" {
  command -v expect >/dev/null 2>&1 || skip "expect not available"
  cat >"$AGENT_SECRETS_HOME/drive.exp" <<'EOF'
# See the sibling test for why there is one wall-clock bound and why hidden prompts get `sleep 1`.
set timeout -1
after 900000 { puts "\nDESYNC-TIMEOUT"; exit 90 }
spawn env -u CLAUDECODE -u CLAUDE_CODE -u CURSOR_AGENT -u CURSOR_TRACE_ID -u TERM_PROGRAM bash $env(REPO_ROOT)/bin/agent-secrets setup
expect "Save it off this Mac now?"
# On a terminal the recovery offer is the wizard's FIRST prompt (mode matrix, tty row).
if {[regexp {\[[yY]/[nN]\]|choose \[} $expect_out(buffer)]} { puts "\nEARLIER-PROMPT"; exit 93 }
# The test's "password manager": read the key line from the on-disk file the wizard just minted.
set fh [open "$env(AGENT_SECRETS_HOME)/.config/secrets/recovery.key" r]
set keyline ""
while {[gets $fh l] >= 0} { if {[string match AGE-SECRET-KEY-* $l]} { set keyline $l } }
close $fh
send "y\r"
expect "Press Enter once it is saved" { sleep 1; send "\r" }
expect "RECOVERY key (from where you saved it)" { sleep 1; send -- "$keyline\r" }
expect -ex {choose [1-4, Enter = 1]:} { send "1\r" }
expect "Value for ANTHROPIC_API_KEY" { sleep 1; send "e2e-val-regression\r" }
expect eof { }
catch wait result
if {[llength $result] > 4} { puts "\nWIZARD-KILLED $result"; exit 92 }
exit [lindex $result 3]
EOF
  run expect "$AGENT_SECRETS_HOME/drive.exp"
  [ "$status" -eq 0 ]
  [[ "$output" == *"verified saved"* ]] || return 1
  [[ "$output" == *"You're set up"* ]] || return 1
  [ ! -f "$AGENT_SECRETS_HOME/.config/secrets/recovery.key" ]      # verified ⇒ removed
  [[ "$output" != *"e2e-val-regression"* ]] || return 1            # hidden read: value never echoed
  [[ "$output" == *"wired apiKeyHelper"* ]] || return 1            # the key IS stored ⇒ the helper is wired
  [[ "$output" == *"Run this again without prompts:"* ]] || return 1          # the no-prompt replay
  [[ "$output" == *"setup --headless --no-discovery --import-env ANTHROPIC_API_KEY"* ]] || return 1
  run agsec list
  [[ "$output" == *"ANTHROPIC_API_KEY"* ]] || return 1             # the secret actually landed
}

# ---- restore: a signal mid-paste gives the terminal its echo back -------------------------------

@test "Ctrl-C during the hidden key paste restores terminal echo" {
  command -v expect >/dev/null 2>&1 || skip "expect not available"
  # A non-interactive outer shell, not `bash -i`: an interactive bash restores the terminal itself
  # when a foreground job dies of a signal, which would hide a missing handler. Here the outer shell
  # runs `stty -a` only if restore_flow handled the INT itself (a SIGINT death would end it too).
  cat >"$AGENT_SECRETS_HOME/drive.exp" <<'EOF'
set timeout -1
after 900000 { puts "\nDESYNC-TIMEOUT"; exit 90 }
spawn bash --norc --noprofile -c {cd "$REPO_ROOT"; ( . lib/common.sh; . lib/ui.sh; . lib/keychain.sh; . lib/store.sh; . lib/restore.sh; restore_flow ); echo "RC=$?"; stty -a}
# The prompt prints after echo is off and the handlers are set. Under load bash 3.2 can still swallow
# a SIGINT that lands while it reaps a subshell, and then blocks in read, so wait a second and repeat
# the Ctrl-C every 20 s until restore_flow returns. The repeat stops at RC= so it cannot hit stty -a.
proc again {} { global again_id; catch { send "\003" }; set again_id [after 20000 again] }
expect "then press Enter" { send "AGE-SECRET-KEY-1PARTIAL"; sleep 1; send "\003"; set again_id [after 20000 again] }
expect "RC=" { after cancel $again_id }
expect eof { }
catch wait result
if {[llength $result] > 4} { puts "\nDRIVE-KILLED $result"; exit 92 }
exit [lindex $result 3]
EOF
  run expect "$AGENT_SECRETS_HOME/drive.exp"
  [ "$status" -eq 0 ]
  [[ "$output" == *"RC=130"* ]] || return 1
  local lflags; lflags="$(printf '%s\n' "$output" | grep -m1 'lflags:')"
  [[ " $lflags " == *" echo "* ]] || { echo "echo still off: $lflags"; return 1; }
  [[ "$lflags" != *"-echo "* ]] || { echo "echo still off: $lflags"; return 1; }
  [[ "$output" != *"PARTIAL"* ]] || return 1                       # the paste was never echoed
}

# ---- restore: a whole post-quantum key file pasted at the hidden prompt (Task 1.5, R§4.5) -------------

@test "pasting a whole post-quantum key file at the hidden restore prompt restores (a >1024-byte line)" {
  command -v expect >/dev/null 2>&1 || skip "expect not available"
  setup_store
  local saved="$BATS_TEST_TMPDIR/saved.key"
  cp "$(agsec_age_key_file)" "$saved"; rm -f "$(agsec_age_key_file)"
  # The comment line is what hung the canonical read: macOS drops input past MAX_CANON (1024) on a line.
  [ "$(awk '{ if (length($0) > m) m = length($0) } END { print m }' "$saved")" -gt 1024 ]
  cat >"$AGENT_SECRETS_HOME/drive.exp" <<'EXP'
set timeout -1
after 900000 { puts "\nDESYNC-TIMEOUT"; exit 90 }
set fh [open $env(SAVED_KEY) r]; set content [read -nonewline $fh]; close $fh
spawn bash --norc --noprofile -c {cd "$REPO_ROOT"; ( . lib/common.sh; . lib/ui.sh; . lib/keychain.sh; . lib/store.sh; . lib/restore.sh; restore_flow ); echo "RC=$?"}
# A terminal paste sends CR line ends; the tty's ICRNL turns them into newlines for the reader.
expect "then press Enter" { sleep 1; send -- "[string map [list "\n" "\r"] $content]\r" }
expect {
  "leave the other key out" { sleep 1; send "\r"; exp_continue }
  "RC=" { }
}
expect eof { }
catch wait result
if {[llength $result] > 4} { puts "\nDRIVE-KILLED $result"; exit 92 }
exit [lindex $result 3]
EXP
  run env SAVED_KEY="$saved" expect "$AGENT_SECRETS_HOME/drive.exp"
  [ "$status" -eq 0 ]
  [[ "$output" == *"RC=0"* ]] || return 1
  [[ "$output" == *"restore verified"* ]] || return 1
  [[ "$output" != *"AGE-SECRET-KEY-PQ-1"* ]] || return 1          # echo was off: the key never shows
  grep -q '^AGE-SECRET-KEY-PQ-1' "$(agsec_age_key_file)"
}

# ---- 2026-12-06 review: nothing pasted at the hidden prompt is left queued for the shell -----------------
# Drives restore_flow on a pty with PASTE (CR line ends, as a terminal sends them), then has the outer
# shell read what is still queued and print only its length. LEFTOVER=0 means nothing reached the shell.
_paste_drive() {  # PASTE_FILE [TIMEOUT_MS]
  cat >"$AGENT_SECRETS_HOME/paste.exp" <<EXP
set timeout -1
after ${2:-900000} { puts "\nDESYNC-TIMEOUT"; exit 90 }
set fh [open \$env(PASTE) r]; set content [read \$fh]; close \$fh
spawn bash --norc --noprofile -c {cd "\$REPO_ROOT"; ( . lib/common.sh; . lib/ui.sh; . lib/keychain.sh; . lib/store.sh; . lib/restore.sh; restore_flow ); echo "RC=\$?"; IFS= read -r -t 2 x; echo "LEFTOVER=\${#x}"}
expect "then press Enter" { sleep 1; send -- [string map [list "\n" "\r"] \$content] }
expect {
  "leave the other key out" { sleep 1; send "\r"; exp_continue }
  "LEFTOVER=" { }
}
expect eof { }
catch wait result
if {[llength \$result] > 4} { puts "\nDRIVE-KILLED \$result"; exit 92 }
exit [lindex \$result 3]
EXP
  run env PASTE="$1" expect "$AGENT_SECRETS_HOME/paste.exp"
}

@test "a paste that starts with a blank line still restores, and none of it reaches the shell" {
  command -v expect >/dev/null 2>&1 || skip "expect not available"
  setup_store
  { printf '\n'; cat "$(agsec_age_key_file)"; printf '\n'; } >"$BATS_TEST_TMPDIR/paste"
  rm -f "$(agsec_age_key_file)"
  _paste_drive "$BATS_TEST_TMPDIR/paste"
  [ "$status" -eq 0 ]
  [[ "$output" == *"RC=0"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"LEFTOVER=0"* ]] || return 1
  [[ "$output" != *"AGE-SECRET-KEY-PQ-1"* ]] || return 1
}

@test "a pasted note with two keys restores with the store's key and leaves neither for the shell" {
  command -v expect >/dev/null 2>&1 || skip "expect not available"
  setup_store
  age-keygen -pq -o "$BATS_TEST_TMPDIR/other.key" 2>/dev/null
  { cat "$BATS_TEST_TMPDIR/other.key" "$(agsec_age_key_file)"; printf '\n'; } >"$BATS_TEST_TMPDIR/paste"
  rm -f "$(agsec_age_key_file)"
  _paste_drive "$BATS_TEST_TMPDIR/paste"
  [ "$status" -eq 0 ]
  [[ "$output" == *"RC=0"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"LEFTOVER=0"* ]] || return 1
  [[ "$output" != *"AGE-SECRET-KEY-PQ-1"* ]] || return 1
}

# The second question, on a real terminal: the first paste's closing Enter comes late (while sops still runs) and
# must not answer it; then a whole key file, whose comment line is over 1024 bytes, is pasted and stays hidden.
@test "restore asks for the recovery key on the terminal: a late Enter does not answer it, and a pasted key file is kept, unechoed" {
  command -v expect >/dev/null 2>&1 || skip "expect not available"
  setup_store
  local cfg k r real; cfg="$(agsec_config_dir)"
  age-keygen -pq -o "$BATS_TEST_TMPDIR/recovery.key" 2>/dev/null
  k="$(cat "$cfg/age.pub")"; r="$(age-keygen -y "$BATS_TEST_TMPDIR/recovery.key")"
  printf 'AWS_BACKUP_ACCESS_KEY_ID=canary\n' >"$BATS_TEST_TMPDIR/plain"
  sops --config /dev/null -e --input-type dotenv --output-type dotenv --age "$k,$r" "$BATS_TEST_TMPDIR/plain" >"$cfg/secrets.env"
  cp "$cfg/age.key" "$BATS_TEST_TMPDIR/first"; rm -f "$cfg/age.key" "$cfg/recovery.pub"
  real="$(command -v sops)"; mkdir -p "$BATS_TEST_TMPDIR/slow"
  printf '#!/bin/bash\n[ -e "%s/slept" ] || { : >"%s/slept"; sleep 4; }\nexec "%s" "$@"\n' "$BATS_TEST_TMPDIR" "$BATS_TEST_TMPDIR" "$real" >"$BATS_TEST_TMPDIR/slow/sops"
  chmod +x "$BATS_TEST_TMPDIR/slow/sops"
  cat >"$AGENT_SECRETS_HOME/second.exp" <<'EXP'
set timeout -1
after 900000 { puts "\nDESYNC-TIMEOUT"; exit 90 }
set fh [open $env(FIRST) r]; set first [read $fh]; close $fh
set fh [open $env(SECOND) r]; set second [read $fh]; close $fh
spawn env -u CLAUDECODE -u CLAUDE_CODE -u CURSOR_AGENT -u CURSOR_TRACE_ID -u TERM_PROGRAM -u AGENT_SECRETS_NONINTERACTIVE PATH=$env(SLOW):$env(PATH) bash --norc --noprofile -c {cd "$REPO_ROOT"; ( . lib/common.sh; . lib/ui.sh; . lib/keychain.sh; . lib/store.sh; . lib/restore.sh; restore_flow ); echo "RC=$?"; IFS= read -r -t 2 x; echo "LEFTOVER=${#x}"}
expect "then press Enter" { sleep 1; send -- [string map [list "\n" "\r"] $first]; sleep 2; send "\r" }
expect "leave the other key out" { sleep 1; send -- [string map [list "\n" "\r"] $second] }
expect "LEFTOVER=" { }
expect eof { }
catch wait result
if {[llength $result] > 4} { puts "\nDRIVE-KILLED $result"; exit 92 }
exit [lindex $result 3]
EXP
  run env FIRST="$BATS_TEST_TMPDIR/first" SECOND="$BATS_TEST_TMPDIR/recovery.key" SLOW="$BATS_TEST_TMPDIR/slow" expect "$AGENT_SECRETS_HOME/second.exp"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"RC=0"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"LEFTOVER=0"* ]] || return 1
  [[ "$output" != *"AGE-SECRET-KEY-PQ-1"* ]] || return 1
  [ "$(cat "$cfg/recovery.pub")" = "$r" ] || { echo "$output"; return 1; }
}

@test "a paste with no private key ends at Enter instead of waiting forever" {
  command -v expect >/dev/null 2>&1 || skip "expect not available"
  setup_store
  { cat "$(agsec_age_pub_file)"; printf '\n'; } >"$BATS_TEST_TMPDIR/paste"
  _paste_drive "$BATS_TEST_TMPDIR/paste" 60000
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"RC=1"* ]] || return 1
  [[ "$output" == *"no age private key"* ]] || return 1
}

# The outer `bash -c` stands in for the user's login shell, which survives Ctrl-\. It catches QUIT (`trap :`,
# reset to default inside the `( … )` that runs the code under test): bash 3.2's non-interactive shell
# otherwise dies of SIGQUIT while it waits on a child that trapped it (bash 5 waits), and no RC= is printed.
@test "Ctrl-\\ during the hidden key paste restores terminal echo" {
  command -v expect >/dev/null 2>&1 || skip "expect not available"
  cat >"$AGENT_SECRETS_HOME/quit.exp" <<'EOF2'
set timeout -1
after 900000 { puts "\nDESYNC-TIMEOUT"; exit 90 }
spawn bash --norc --noprofile -c {trap : QUIT; cd "$REPO_ROOT"; ( . lib/common.sh; . lib/ui.sh; . lib/keychain.sh; . lib/store.sh; . lib/restore.sh; restore_flow ); echo "RC=$?"; stty -a}
proc again {} { global again_id; catch { send "\034" }; set again_id [after 20000 again] }
expect "then press Enter" { send "AGE-SECRET-KEY-1PARTIAL"; sleep 1; send "\034"; set again_id [after 20000 again] }
expect "RC=" { after cancel $again_id }
expect eof { }
catch wait result
if {[llength $result] > 4} { puts "\nDRIVE-KILLED $result"; exit 92 }
exit [lindex $result 3]
EOF2
  run expect "$AGENT_SECRETS_HOME/quit.exp"
  [ "$status" -eq 0 ]
  [[ "$output" == *"RC=131"* ]] || return 1
  local lflags; lflags="$(printf '%s\n' "$output" | grep -m1 'lflags:')"
  [[ " $lflags " == *" echo "* ]] || { echo "echo still off: $lflags"; return 1; }
  [[ " $lflags " == *" icanon "* ]] || { echo "icanon still off: $lflags"; return 1; }
}

@test "an Enter pressed before the paste does not end the hidden read; the paste still restores, unechoed" {
  command -v expect >/dev/null 2>&1 || skip "expect not available"
  setup_store
  { printf '\n'; } >"$BATS_TEST_TMPDIR/first"
  { cat "$(agsec_age_key_file)"; printf '\n'; } >"$BATS_TEST_TMPDIR/paste"
  rm -f "$(agsec_age_key_file)"
  cat >"$AGENT_SECRETS_HOME/early.exp" <<'EXP'
set timeout -1
after 900000 { puts "\nDESYNC-TIMEOUT"; exit 90 }
set fh [open $env(PASTE) r]; set content [read $fh]; close $fh
spawn bash --norc --noprofile -c {cd "$REPO_ROOT"; ( . lib/common.sh; . lib/ui.sh; . lib/keychain.sh; . lib/store.sh; . lib/restore.sh; restore_flow ); echo "RC=$?"; IFS= read -r -t 2 x; echo "LEFTOVER=${#x}"}
expect "then press Enter" { sleep 1; send "\r"; sleep 2; send -- [string map [list "\n" "\r"] $content] }
expect {
  "leave the other key out" { sleep 1; send "\r"; exp_continue }
  "LEFTOVER=" { }
}
expect eof { }
catch wait result
if {[llength $result] > 4} { puts "\nDRIVE-KILLED $result"; exit 92 }
exit [lindex $result 3]
EXP
  run env PASTE="$BATS_TEST_TMPDIR/paste" expect "$AGENT_SECRETS_HOME/early.exp"
  [ "$status" -eq 0 ]
  [[ "$output" == *"RC=0"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"LEFTOVER=0"* ]] || return 1
  [[ "$output" != *"AGE-SECRET-KEY-PQ-1"* ]] || return 1
}

@test "Ctrl-Z at the hidden key prompt is ignored, so the paste stays hidden and restores (R3-R2)" {
  command -v expect >/dev/null 2>&1 || skip "expect not available"
  setup_store
  { cat "$(agsec_age_key_file)"; printf '\n'; } >"$BATS_TEST_TMPDIR/paste"
  rm -f "$(agsec_age_key_file)"
  # An interactive outer shell (job control), as the user has: Ctrl-Z would stop the reader and `fg`
  # resume it with echo back on.
  cat >"$AGENT_SECRETS_HOME/tstp.exp" <<'EXP'
set timeout -1
after 180000 { puts "\nDESYNC-TIMEOUT"; exit 90 }
set fh [open $env(PASTE) r]; set content [read $fh]; close $fh
spawn env PS1=READY> bash --norc --noprofile -i
expect "READY>" { send "cd \"\$REPO_ROOT\"; bash -c '( . lib/common.sh; . lib/ui.sh; . lib/keychain.sh; . lib/store.sh; . lib/restore.sh; restore_flow ); echo RC=\$?'\r" }
expect "then press Enter" { sleep 1; send "\032" }
set timeout 5
expect "Stopped" { send "fg\r" }
set timeout -1
sleep 2
send -- [string map [list "\n" "\r"] $content]
expect {
  "leave the other key out" { sleep 1; send "\r"; exp_continue }
  "RC=" { }
}
expect "READY>" { send "exit\r" }
expect eof { }
catch wait result
exit 0
EXP
  run env PASTE="$BATS_TEST_TMPDIR/paste" expect "$AGENT_SECRETS_HOME/tstp.exp"
  [[ "$output" != *"AGE-SECRET-KEY-PQ-1"* ]] || { echo "key shown"; return 1; }
  [[ "$output" == *"RC=0"* ]] || { echo "$output"; return 1; }
}

# Round 4 (R4-R1): the hidden reader runs in `$(…)` or a pipe, so its own TSTP trap covers only its subshell.
# The CALLING shell must ignore Ctrl-Z too, or it stops and `fg` brings the terminal back with echo on.
# Round 5 (R5-R1): and so must any PARENT (the installer runs setup as a child), so each of these runs under a
# non-exec `bash -c` parent that does not ignore Ctrl-Z; the read takes the suspend key off the terminal.
@test "Ctrl-Z at the recovery-key paste-back is ignored: the key stays hidden and verifies (R4-R1)" {
  command -v expect >/dev/null 2>&1 || skip "expect not available"
  setup_store
  local rec="$BATS_TEST_TMPDIR/recovery.key" cap="$BATS_TEST_TMPDIR/capbin"
  age-keygen -pq -o "$rec" 2>/dev/null
  mkdir -p "$cap"; printf '#!/bin/sh\ncat >/dev/null\n' >"$cap/pbcopy"; chmod +x "$cap/pbcopy"   # never the real clipboard
  grep '^AGE-SECRET-KEY-' "$rec" >"$BATS_TEST_TMPDIR/paste"
  cat >"$AGENT_SECRETS_HOME/tstp-rec.exp" <<'EXP'
set timeout -1
after 180000 { puts "\nDESYNC-TIMEOUT"; exit 90 }
set fh [open $env(PASTE) r]; set content [string trim [read $fh]]; close $fh
spawn env PS1=READY> PATH=$env(CAP):$env(PATH) bash --norc --noprofile -i
expect "READY>" { send "cd \"\$REPO_ROOT\"; bash -c '( . lib/common.sh; . lib/ui.sh; . lib/recovery.sh; _recovery_handoff \"\$REC\" ); echo RC=\$?'\r" }
expect "Save it off this Mac now" { send "y\r" }
expect "once it is saved" { send "\r" }
expect "RECOVERY key (from where" { sleep 1; send "\032" }
set timeout 5
expect "Stopped" { send "fg\r" }
set timeout -1
sleep 2
send -- "$content\r"
expect "RC=" { }
expect "READY>" { send "exit\r" }
expect eof { }
catch wait result
exit 0
EXP
  run env PASTE="$BATS_TEST_TMPDIR/paste" CAP="$cap" REC="$rec" expect "$AGENT_SECRETS_HOME/tstp-rec.exp"
  [[ "$output" != *"AGE-SECRET-KEY-"* ]] || { echo "key shown"; return 1; }
  [[ "$output" == *"verified saved"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"RC=0"* ]] || { echo "$output"; return 1; }
  [ ! -e "$rec" ]
}

@test "Ctrl-Z at add's hidden prompt is ignored: the value stays hidden and is stored (R4-R1)" {
  command -v expect >/dev/null 2>&1 || skip "expect not available"
  setup_store
  cat >"$AGENT_SECRETS_HOME/tstp-add.exp" <<'EXP'
set timeout -1
after 180000 { puts "\nDESYNC-TIMEOUT"; exit 90 }
spawn env PS1=READY> bash --norc --noprofile -i
expect "READY>" { send "bash -c '\"\$REPO_ROOT/bin/agent-secrets\" add ZTOKEN; echo RC=\$?'\r" }
expect "Value for ZTOKEN" { sleep 1; send "\032" }
set timeout 5
expect "Stopped" { send "fg\r" }
set timeout -1
sleep 2
send -- "zz-hidden-value-4471\r"
expect "RC=" { }
expect "READY>" { send "exit\r" }
expect eof { }
catch wait result
exit 0
EXP
  run expect "$AGENT_SECRETS_HOME/tstp-add.exp"
  [[ "$output" != *"zz-hidden-value-4471"* ]] || { echo "value shown"; return 1; }
  [[ "$output" == *"RC=0"* ]] || { echo "$output"; return 1; }
  run bash -c ". '$REPO_ROOT/lib/common.sh'; . '$REPO_ROOT/lib/store.sh'; store_extract ZTOKEN"
  [ "$output" = "zz-hidden-value-4471" ] || { echo "stored: ${#output} chars"; return 1; }
}

# Round 5/6 (R5-1, R5-2, R6-1, R6-2): a signal at a hidden prompt hands the terminal back as it was: echo on
# and the suspend key defined, whichever process dies first (and never undone by bash's own `read -s` unwind).
@test "Ctrl-C or Ctrl-\\ at any hidden prompt leaves echo and Ctrl-Z working (R5-1, R6-1, R6-2, R6-R1)" {
  command -v expect >/dev/null 2>&1 || skip "expect not available"
  setup_store
  local rec="$BATS_TEST_TMPDIR/recovery.key" cap="$BATS_TEST_TMPDIR/capbin" sig at cmd
  mkdir -p "$cap"; printf '#!/bin/sh\ncat >/dev/null\n' >"$cap/pbcopy"; chmod +x "$cap/pbcopy"
  for at in paste enter add setup; do
    for sig in '\003' '\034'; do
      rm -f "$rec"; age-keygen -pq -o "$rec" 2>/dev/null
      # `trap : QUIT` keeps the wrapper shell alive on bash 3.2, as in the Ctrl-\ test above.
      case "$at" in
        add) cmd="bash -c 'trap : QUIT; \\\"\\\$REPO_ROOT/bin/agent-secrets\\\" add ZSIG; echo RC=\\\$?'" ;;
        setup) cmd="bash -c 'trap : QUIT; ( . \\\"\\\$REPO_ROOT/cmd/setup.sh\\\"; _read_secret_store ZSIG ); echo RC=\\\$?'" ;;
        *)   cmd="cd \\\"\\\$REPO_ROOT\\\"; bash -c 'trap : QUIT; ( . lib/common.sh; . lib/ui.sh; . lib/recovery.sh; _recovery_handoff \\\"\\\$REC\\\" ); echo RC=\\\$?'" ;;
      esac
      cat >"$AGENT_SECRETS_HOME/sig.exp" <<EXP
set timeout -1
after 120000 { puts "\nDESYNC-TIMEOUT"; exit 90 }
spawn env PS1=READY> PATH=\$env(CAP):\$env(PATH) bash --norc --noprofile -i
expect "READY>" { send "$cmd\r" }
if {"$at" eq "add" || "$at" eq "setup"} {
  expect "Value for ZSIG" { sleep 1; send "$sig" }
} else {
  expect "Save it off this Mac now" { send "y\r" }
  if {"$at" eq "enter"} {
    expect "once it is saved" { sleep 1; send "$sig" }
  } else {
    expect "once it is saved" { send "\r" }
    expect "RECOVERY key (from where" { sleep 1; send "$sig" }
  }
}
expect "RC=" { }
expect "READY>" { send "stty -a | grep -qE '(^| )-echo( |\\\$)' && echo ECHO=off || echo ECHO=on; stty -a | grep -o 'susp = \[^;\]*'\r" }
expect "READY>" { send "exit\r" }
expect eof { }
catch wait result
exit 0
EXP
      run env CAP="$cap" REC="$rec" expect "$AGENT_SECRETS_HOME/sig.exp"
      [[ "$output" == *"ECHO=on"* ]] || { echo "echo off after $sig at $at: $output"; return 1; }
      [[ "$output" == *"susp = ^Z"* ]] || { echo "Ctrl-Z off after $sig at $at: $output"; return 1; }
    done
  done
}
