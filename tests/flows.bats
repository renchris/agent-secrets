#!/usr/bin/env bats
# tests/flows.bats — wizard (unattended), run guard, cursor single-instance guard, restore drill,
# setup's flag conflicts and mode resolution, apiKeyHelper wiring, wrapper backups.
load test_helper
load mode_matrix

# setup with no agent-session variables, so the mode is the one under test.
_setup_cli() { env -u CLAUDECODE -u CLAUDE_CODE -u CURSOR_AGENT -u CURSOR_TRACE_ID -u TERM_PROGRAM bash "$REPO_ROOT/bin/agent-secrets" setup "$@"; }

@test "unattended wizard completes and seeds the first secret" {
  run bash -c "printf '%s' fakeseed_val | AGENT_SECRETS_UNATTENDED=1 bash '$REPO_ROOT/bin/agent-secrets' setup"
  [ "$status" -eq 0 ]
  [[ "$output" == *"set up"* ]] || return 1
  run agsec list
  [[ "$output" == *"ANTHROPIC_API_KEY"* ]] || return 1
  [[ "$output" != *"fakeseed_val"* ]] || return 1
}

@test "unattended wizard seeds from AGENT_SECRETS_SEED_VALUE with NO stdin (deterministic automation)" {
  run env AGENT_SECRETS_HOME="$AGENT_SECRETS_HOME" AGENT_SECRETS_UNATTENDED=1 \
      AGENT_SECRETS_SEED_NAME=OPENAI_API_KEY AGENT_SECRETS_SEED_VALUE=env-seed-xyz \
      bash "$REPO_ROOT/bin/agent-secrets" setup </dev/null
  [ "$status" -eq 0 ]
  run agsec list
  [[ "$output" == *"OPENAI_API_KEY"* ]] || return 1
  [[ "$output" != *"env-seed-xyz"* ]] || return 1     # value never surfaced
}

@test "unattended wizard cannot hang on an open-but-empty stdin (feedback BLOCKER #3)" {
  # Reproduce an agent session's inherited stdin: a pipe held OPEN with no data (never sends EOF). The
  # old val="\$(cat)" blocked here forever; the bounded read must fall through to the placeholder. A perl
  # fork+alarm hard-kills a genuine hang (exit 124) so the suite fails loudly instead of hanging.
  command -v perl >/dev/null 2>&1 || skip "perl needed for the timeout guard"
  local fifo="$AGENT_SECRETS_HOME/seed.fifo"; mkfifo "$fifo"
  exec 9<>"$fifo"                          # hold a writer end open with nothing written
  run perl -e 'my $p=fork; if(!$p){exec @ARGV or die} local $SIG{ALRM}=sub{kill "KILL",$p; exit 124}; alarm 900; waitpid $p,0; exit($? >> 8)' \
      env AGENT_SECRETS_HOME="$AGENT_SECRETS_HOME" AGENT_SECRETS_UNATTENDED=1 \
      bash "$REPO_ROOT/bin/agent-secrets" setup <"$fifo"
  exec 9>&-
  # 124 ⇒ it hung past the alarm (the old cat bug). Print why on any failure: the run takes ~9 s directly
  # but has failed under a loaded bats run, and a bare status check left no trace of the cause.
  [ "$status" -eq 0 ] || { printf 'setup status=%s\n%s\n' "$status" "$(printf '%s\n' "$output" | tail -25)"; return 1; }
  run agsec list
  [[ "$output" == *"ANTHROPIC_API_KEY"* ]] || return 1 # placeholder still seeded the default name
}

@test "wizard is idempotent: re-run mints no second key (resume)" {
  printf '%s' v1 | AGENT_SECRETS_UNATTENDED=1 bash "$REPO_ROOT/bin/agent-secrets" setup >/dev/null 2>&1
  local pub1; pub1=$(cat "$AGENT_SECRETS_HOME/.config/secrets/age.pub")
  printf '%s' v2 | AGENT_SECRETS_UNATTENDED=1 bash "$REPO_ROOT/bin/agent-secrets" setup >/dev/null 2>&1
  local pub2; pub2=$(cat "$AGENT_SECRETS_HOME/.config/secrets/age.pub")
  [ "$pub1" = "$pub2" ]
}

@test "wizard resumes after age.pub is lost — gates idempotency on the private key alone (no silent wedge)" {
  printf '%s' v1 | AGENT_SECRETS_UNATTENDED=1 bash "$REPO_ROOT/bin/agent-secrets" setup >/dev/null 2>&1
  local key1 pub1
  key1=$(cat "$AGENT_SECRETS_HOME/.config/secrets/age.key")
  pub1=$(cat "$AGENT_SECRETS_HOME/.config/secrets/age.pub")
  # age.pub is documented as a "non-secret recipient"; lose it (+ the wrapper, so state is 'partial' →
  # the key ceremony re-runs). Pre-fix: age-keygen refused to overwrite the key, `2>/dev/null` hid it,
  # set -e aborted → silent exit 1, permanent onboarding lockout.
  rm -f "$AGENT_SECRETS_HOME/.config/secrets/age.pub" "$AGENT_SECRETS_HOME/bin/claude-agent"
  run bash -c "printf '%s' v2 | AGENT_SECRETS_UNATTENDED=1 bash '$REPO_ROOT/bin/agent-secrets' setup"
  [ "$status" -eq 0 ]
  [ "$(cat "$AGENT_SECRETS_HOME/.config/secrets/age.key")" = "$key1" ]   # same private key kept, not re-minted
  [ "$(cat "$AGENT_SECRETS_HOME/.config/secrets/age.pub")" = "$pub1" ]   # public recipient re-derived, identical
}

@test "run without -- errors" {
  setup_store
  run agsec run printenv PATH
  [ "$status" -ne 0 ]
  [[ "$output" == *"--"* ]] || return 1
}

@test "cursor-agent single-instance guard blocks when Cursor is running" {
  setup_store
  install -m0755 "$REPO_ROOT/bin/cursor-agent" "$AGENT_SECRETS_HOME/cursor-agent"
  run env AGENT_SECRETS_MOCK_CURSOR_RUNNING=1 AGENT_SECRETS_ROOT="$REPO_ROOT" bash "$REPO_ROOT/bin/cursor-agent"
  [ "$status" -ne 0 ]
  [[ "$output" == *"quit"* ]] || [[ "$output" == *"running"* ]] || [[ "$output" == *"Cursor"* ]] || return 1
}

@test "restore drill: returning-user check + restore_flow decrypts via the saved key" {
  setup_store   # creates a store + writes the age.key
  export AGENT_SECRETS_LIB="$REPO_ROOT/lib"
  # shellcheck source=/dev/null
  . "$REPO_ROOT/lib/common.sh"; . "$REPO_ROOT/lib/keychain.sh"; . "$REPO_ROOT/lib/store.sh"; . "$REPO_ROOT/lib/ui.sh"; . "$REPO_ROOT/lib/restore.sh"
  run restore_returning_user_check
  [ "$output" = "installed" ] || [ "$output" = "partial" ]
  # Save the key, wipe custody, restore from the saved key alone -> store still decrypts.
  local saved; saved=$(cat "$(agsec_age_key_file)")
  rm -f "$(agsec_age_key_file)"
  run bash -c "printf '%s' '$saved' | { . '$REPO_ROOT/lib/common.sh'; . '$REPO_ROOT/lib/keychain.sh'; . '$REPO_ROOT/lib/store.sh'; . '$REPO_ROOT/lib/ui.sh'; . '$REPO_ROOT/lib/restore.sh'; restore_flow; }"
  [ "$status" -eq 0 ]
  [[ "$output" == *"verified"* ]] || [[ "$output" == *"decrypt"* ]] || return 1
}

@test "setup --restore recovers via the CLI: paste the saved key over a restored store -> decrypts" {
  setup_store
  export AGENT_SECRETS_LIB="$REPO_ROOT/lib"
  . "$REPO_ROOT/lib/common.sh"; . "$REPO_ROOT/lib/keychain.sh"; . "$REPO_ROOT/lib/store.sh"
  local saved; saved=$(cat "$(agsec_age_key_file)")
  rm -f "$(agsec_age_key_file)"                 # wipe local key custody; the encrypted store copy remains
  run bash -c "printf '%s' '$saved' | env -u CLAUDECODE -u CLAUDE_CODE -u CURSOR_AGENT -u CURSOR_TRACE_ID -u TERM_PROGRAM bash '$REPO_ROOT/bin/agent-secrets' setup --restore"
  [ "$status" -eq 0 ]
  [[ "$output" == *"verified"* ]] || [[ "$output" == *"decrypt"* ]] || return 1
  run store_extract "$AGENT_SECRETS_CANARY_NAME"   # store decryptable again after the CLI restore
  [ "$status" -eq 0 ]
}

@test "setup refuses to mint a new key over an existing store — sends you to --restore (no strand)" {
  setup_store
  export AGENT_SECRETS_LIB="$REPO_ROOT/lib"
  . "$REPO_ROOT/lib/common.sh"
  rm -f "$(agsec_age_key_file)"                 # store present, key gone: the strand scenario
  # Wipe the wizard state so restore_returning_user_check can't short-circuit to a health check.
  rm -f "$(agsec_wizard_state)" "$AGENT_SECRETS_HOME/bin/claude-agent"
  run bash -c "printf '%s' x | env -u CLAUDECODE -u CLAUDE_CODE -u CURSOR_AGENT -u CURSOR_TRACE_ID -u TERM_PROGRAM AGENT_SECRETS_UNATTENDED=1 bash '$REPO_ROOT/bin/agent-secrets' setup"
  [ "$status" -ne 0 ]
  [[ "$output" == *"--restore"* ]] || return 1              # directed to the restore path, not a silent strand
}

@test "done screen hands over the Cursor User Rules template and the degraded-custody fix (v2 feedback R2+R3)" {
  run bash -c "printf '%s' seedval | AGENT_SECRETS_UNATTENDED=1 bash '$REPO_ROOT/bin/agent-secrets' setup"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Cursor Settings"* ]] || return 1                 # R3: paste-ready User Rules template
  [[ "$output" == *"agent-secrets run -- <cmd>"* ]] || return 1
  [[ "$output" == *"setup --keychain"* ]] || return 1                # R2: unattended run leaves file custody → hint printed
}

@test "unattended wizard with an EMPTY SEED_VALUE falls through to a placeholder (no abort)" {
  run env AGENT_SECRETS_HOME="$AGENT_SECRETS_HOME" AGENT_SECRETS_UNATTENDED=1 \
      AGENT_SECRETS_SEED_NAME=OPENAI_API_KEY AGENT_SECRETS_SEED_VALUE= \
      bash "$REPO_ROOT/bin/agent-secrets" setup </dev/null
  [ "$status" -eq 0 ]
  run agsec list
  [[ "$output" == *"OPENAI_API_KEY"* ]] || return 1     # seeded with the placeholder, not aborted
}

# ---- setup: flag conflicts and --import-env -------------------------------------------------------

@test "setup --restore --keychain exits 2 and writes nothing" {
  run _setup_cli --restore --keychain </dev/null
  [ "$status" -eq 2 ]
  [[ "$output" == *"can't use --restore with --keychain"* ]] || return 1
  [ ! -e "$AGENT_SECRETS_HOME/.config/secrets" ]
}

@test "setup --discovery --no-discovery exits 2 and writes no CLAUDE.md" {
  mkdir -p "$AGENT_SECRETS_HOME/.claude"
  run env CLAUDECODE=1 bash "$REPO_ROOT/bin/agent-secrets" setup --discovery --no-discovery </dev/null
  [ "$status" -eq 2 ]
  [[ "$output" == *"can't use --discovery with --no-discovery"* ]] || return 1
  [ ! -e "$AGENT_SECRETS_HOME/.claude/CLAUDE.md" ]
}

@test "setup never echoes a stray positional or a value-shaped option" {
  run _setup_cli sk-ant-SEKRET </dev/null
  [ "$status" -eq 2 ]
  [[ "$output" == *"Unexpected argument for setup."* ]] || return 1
  [[ "$output" != *"SEKRET"* ]] || return 1
  run _setup_cli '-sk-ant+SEKRET' </dev/null
  [ "$status" -eq 2 ]
  [[ "$output" == *"Unknown option for setup"* ]] || return 1
  [[ "$output" != *"SEKRET"* ]] || return 1
  [ ! -e "$AGENT_SECRETS_HOME/.config/secrets" ]
}

@test "setup --import-env never echoes the token it rejects, and needs at least one NAME" {
  run _setup_cli --import-env 'sk-ant-SEKRET' </dev/null
  [ "$status" -eq 2 ]
  [[ "$output" == *"--import-env"* ]] || return 1
  [[ "$output" != *"SEKRET"* ]] || return 1
  run _setup_cli --import-env , </dev/null
  [ "$status" -eq 2 ]
  # A name the store cannot hold is refused before setup makes anything, in both spellings (F9).
  run _setup_cli --import-env 'GOOD_KEY sops_token' </dev/null
  [ "$status" -eq 2 ]
  [[ "$output" == *"--import-env: names that start with sops_"* ]] || { echo "$output"; return 1; }
  run _setup_cli --import-env=sops_token </dev/null
  [ "$status" -eq 2 ]
  [[ "$output" == *"--import-env: names that start with sops_"* ]] || { echo "$output"; return 1; }
  run _setup_cli --import-envv=sk-ant-SEKRET </dev/null              # a typo'd flag is named without its value
  [ "$status" -eq 2 ]
  [[ "$output" == *"Unknown option '--import-envv' for setup."* ]] || return 1
  [[ "$output" != *"SEKRET"* ]] || return 1
  [ ! -e "$AGENT_SECRETS_HOME/.config/secrets" ]
}

# ---- setup: mode resolution (R403 mode matrix) ----------------------------------------------------

@test "setup's mode resolution across the mode matrix: only a terminal on stdin and stderr gets the wizard" {
  export AGENT_SECRETS_LIB="$REPO_ROOT/lib"
  # shellcheck disable=SC2016  # expanded by the inner bash
  local probe='. "$REPO_ROOT/cmd/setup.sh"; setup_resolve_mode; printf "MODE[%s|%s]\n" "${HEADLESS:-wizard}" "$HEADLESS_WHY" >&2'
  local mode want got
  for mode in tty stdout-redirected noninteractive-tty ci-tty stdin-piped agent; do
    case "$mode" in
      tty|stdout-redirected)   want='MODE[wizard|]' ;;
      noninteractive-tty|ci-tty) want='MODE[1|non-interactive (--non-interactive or CI)]' ;;
      stdin-piped)             want='MODE[1|no terminal attached]' ;;
      agent)                   want='MODE[1|coding-agent session]' ;;
    esac
    mm_run "$mode" -- bash -c "$probe"
    got="$mm_pty$mm_stderr"
    [ "$mm_status" -eq 0 ] || { echo "$mode: status $mm_status"; return 1; }
    [[ "$got" == *"$want"* ]] || { echo "$mode: want $want, got: $got"; return 1; }
    [ -z "$mm_stdout" ] || { echo "$mode: stdout not empty"; return 1; }
  done
  # stderr redirected on a terminal: every prompt would be invisible.
  local log="$AGENT_SECRETS_HOME/probe.log"
  mm_run tty -- bash -c 'exec 2>"$1"; '"$probe" _ "$log"
  [ "$mm_status" -eq 0 ]
  grep -qF 'MODE[1|stderr is not a terminal]' "$log"
  # setup has no --json: json-tty is a usage error before anything is written.
  mm_run json-tty -- bash "$REPO_ROOT/bin/agent-secrets" setup --json
  [ "$mm_status" -eq 2 ]
  [[ "$mm_pty" == *"Unknown option '--json' for setup."* ]] || return 1
  [[ "$mm_pty" != *"Save it off this Mac now?"* ]] || return 1
  [ ! -e "$AGENT_SECRETS_HOME/.config/secrets" ]
}

@test "CI=1 setup on a terminal goes headless" {
  mm_run ci-tty -- bash "$REPO_ROOT/bin/agent-secrets" setup
  [ "$mm_status" -eq 0 ] || { printf '%s\n' "$mm_pty" | tail -25; return 1; }
  [[ "$mm_pty" == *"(headless)"* ]] || return 1
  [[ "$mm_pty" == *"non-interactive (--non-interactive or CI)"* ]] || return 1
  [[ "$mm_pty" == *"You're set up"* ]] || return 1
  [[ "$mm_pty" != *"Save it off this Mac now?"* ]] || return 1
  [[ "$mm_pty" != *"choose ["* ]] || return 1
}

@test "headless modes run setup to the end with no prompt: noninteractive-tty, stdin-piped, agent, stderr to a log" {
  local base="$AGENT_SECRETS_HOME" mode why out
  for mode in noninteractive-tty stdin-piped agent stderr-log; do
    AGENT_SECRETS_HOME="$base/$mode"; mkdir -p "$AGENT_SECRETS_HOME"; export AGENT_SECRETS_HOME
    case "$mode" in
      stderr-log)
        mm_run tty -- bash -c 'bash "$1" setup 2>"$2"' _ "$REPO_ROOT/bin/agent-secrets" "$AGENT_SECRETS_HOME/setup.log"
        out="$(cat "$AGENT_SECRETS_HOME/setup.log")"; why="stderr is not a terminal" ;;
      *)
        mm_run "$mode" -- bash "$REPO_ROOT/bin/agent-secrets" setup
        out="$mm_pty$mm_stderr" ;;
    esac
    case "$mode" in
      noninteractive-tty) why="non-interactive (--non-interactive or CI)" ;;
      stdin-piped)        why="no terminal attached" ;;
      agent)              why="coding-agent session" ;;
    esac
    [ "$mm_status" -eq 0 ] || { echo "$mode: status $mm_status"; printf '%s\n' "$out" | tail -25; return 1; }
    [[ "$out" == *"(headless)"* ]] || { echo "$mode: not headless"; return 1; }
    [[ "$out" == *"$why"* ]] || { echo "$mode: reason '$why' missing"; return 1; }
    [[ "$out" == *"You're set up"* ]] || { echo "$mode: did not finish"; return 1; }
    [[ "$out$mm_pty$mm_stdout" != *"Save it off this Mac now?"* ]] || { echo "$mode: prompted"; return 1; }
    [[ "$out$mm_pty$mm_stdout" != *"choose ["* ]] || { echo "$mode: prompted"; return 1; }
    case "$mode" in
      stdin-piped|agent) [[ "$mm_stdout" != *"You're set up"* ]] || { echo "$mode: wizard copy on stdout"; return 1; } ;;
    esac
  done
  AGENT_SECRETS_HOME="$base"; export AGENT_SECRETS_HOME
}

# ---- apiKeyHelper wiring (lib/wire.sh) ------------------------------------------------------------

# Loads the libs agsec_wire_apikeyhelper needs, with a store and the helper link in place.
_wire_env() {
  setup_store
  export AGENT_SECRETS_ROOT="$REPO_ROOT"
  . "$REPO_ROOT/lib/ui.sh"; . "$REPO_ROOT/lib/manifest.sh"; . "$REPO_ROOT/lib/wire.sh"
  mkdir -p "$AGENT_SECRETS_HOME/bin" "$AGENT_SECRETS_HOME/.claude"
  ln -sfn "$REPO_ROOT/bin/apiKeyHelper" "$AGENT_SECRETS_HOME/bin/apiKeyHelper"
}

@test "wiring keeps a symlinked settings.json a symlink" {
  _wire_env
  printf '%s' fake-wire-val | store_add ANTHROPIC_API_KEY >/dev/null 2>&1
  local sj="$AGENT_SECRETS_HOME/.claude/settings.json" real="$AGENT_SECRETS_HOME/dotfiles/settings.json"
  mkdir -p "$(dirname "$real")"; printf '{"theme":"dark"}\n' >"$real"; ln -s "$real" "$sj"
  run agsec_wire_apikeyhelper
  [ "$status" -eq 0 ]
  [[ "$output" == *"wired apiKeyHelper"* ]] || return 1
  [ -L "$sj" ]
  [ "$(jq -r .apiKeyHelper "$real")" = "$AGENT_SECRETS_HOME/bin/apiKeyHelper" ]
  [ "$(jq -r .theme "$real")" = dark ]
  run compgen -G "$AGENT_SECRETS_HOME/.claude/.settings.json.*"; [ "$status" -ne 0 ]   # no temp left
  [ ! -e "$AGENT_SECRETS_HOME/.local/state/agent-secrets/.settings.lock" ]              # lock released
}

@test "wiring on an undecryptable store says so and returns 2 (not 'no key stored')" {
  _wire_env
  printf 'not a sops file\n' >"$(agsec_store_file)"
  run agsec_wire_apikeyhelper
  [ "$status" -eq 2 ]
  [[ "$output" == *"can't read the store (decrypt failed)"* ]] || return 1
  [[ "$output" != *"no ANTHROPIC_API_KEY in the store yet"* ]] || return 1
  [ ! -e "$AGENT_SECRETS_HOME/.claude/settings.json" ]
}

@test "wiring waits for the settings lock, then gives up with rc 2 and leaves settings.json alone" {
  _wire_env
  printf '%s' fake-wire-val | store_add ANTHROPIC_API_KEY >/dev/null 2>&1
  local lock="$AGENT_SECRETS_HOME/.local/state/agent-secrets/.settings.lock"
  mkdir -p "$lock"; printf '%s\n' "$$" >"$lock/pid"                     # held by a live process (this test)
  run agsec_wire_apikeyhelper
  [ "$status" -eq 2 ]
  [[ "$output" == *"another agent-secrets run is editing settings.json"* ]] || return 1
  [ ! -e "$AGENT_SECRETS_HOME/.claude/settings.json" ]
  [ "$(cat "$lock/pid")" = "$$" ]                                         # someone else's lock is kept
}

# ---- wrappers (_wire_tools) -----------------------------------------------------------------------

@test "a foreign symlink at ~/bin/claude-agent is backed up and restored" {
  setup_store
  export AGENT_SECRETS_ROOT="$REPO_ROOT"
  local bd="$AGENT_SECRETS_HOME/bin" other="$AGENT_SECRETS_HOME/elsewhere/claude-agent"
  mkdir -p "$bd" "$(dirname "$other")"; printf '#!/bin/sh\n' >"$other"
  ln -s "$other" "$bd/claude-agent"
  run bash -c '. "$REPO_ROOT/cmd/setup.sh"; _wire_tools'
  [ "$status" -eq 0 ]
  [ "$(readlink "$bd/claude-agent")" = "$REPO_ROOT/bin/claude-agent" ]
  local b="$AGENT_SECRETS_HOME/.local/state/agent-secrets/wrapper-claude-agent.bak"
  [ -L "$b" ]; [ "$(readlink "$b")" = "$other" ]
  . "$REPO_ROOT/lib/manifest.sh"
  manifest_rollback >/dev/null 2>&1
  [ -L "$bd/claude-agent" ]; [ "$(readlink "$bd/claude-agent")" = "$other" ]
}

@test "a wrapper backup that fails stops setup before the user's file is replaced" {
  setup_store
  export AGENT_SECRETS_ROOT="$REPO_ROOT"
  local bd="$AGENT_SECRETS_HOME/bin" st="$AGENT_SECRETS_HOME/.local/state/agent-secrets"
  mkdir -p "$bd" "$st"; printf 'mine\n' >"$bd/claude-agent"
  chmod 500 "$st"                                                       # the backup copy cannot be written
  run bash -c '. "$REPO_ROOT/cmd/setup.sh"; _wire_tools'
  chmod 700 "$st"
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not back up your existing $bd/claude-agent"* ]] || return 1
  [ ! -L "$bd/claude-agent" ]; [ "$(cat "$bd/claude-agent")" = mine ]
}

# Task 1.2/1.3: the tool picks the key class (post-quantum), not whichever age is on PATH, and refuses to
# mint with a toolchain that could not then read the store.
@test "a fresh setup mints post-quantum keys for BOTH public keys" {
  run bash -c "printf '%s' fakeseed_val | AGENT_SECRETS_UNATTENDED=1 bash '$REPO_ROOT/bin/agent-secrets' setup"
  [ "$status" -eq 0 ]
  local cfg="$AGENT_SECRETS_HOME/.config/secrets"
  grep -q '^age1pq1' "$cfg/age.pub"
  grep -q '^age1pq1' "$cfg/recovery.pub"
  grep -q '^AGE-SECRET-KEY-PQ-1' "$cfg/age.key"
}

@test "setup refuses to mint when age-keygen cannot make post-quantum keys, and creates nothing" {
  local shim="$BATS_TEST_TMPDIR/oldage" real; mkdir -p "$shim"; real="$(command -v age-keygen)"
  printf '#!/bin/sh\ncase "$1" in --help|-h) echo "Usage: age-keygen [-o OUTPUT]" >&2; exit 0;; esac\nexec "%s" "$@"\n' "$real" >"$shim/age-keygen"
  chmod +x "$shim/age-keygen"
  run env PATH="$shim:$PATH" AGENT_SECRETS_UNATTENDED=1 bash "$REPO_ROOT/bin/agent-secrets" setup </dev/null
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot make post-quantum keys"* ]] || return 1
  [ ! -e "$AGENT_SECRETS_HOME/.config/secrets/age.key" ]
}

@test "setup refuses to mint with a sops below the post-quantum floor, and creates nothing" {
  local shim="$BATS_TEST_TMPDIR/oldsops" real; mkdir -p "$shim"; real="$(command -v sops)"
  printf '#!/bin/sh\ncase "$1" in --version) echo "sops 3.11.0 (latest)"; exit 0;; esac\nexec "%s" "$@"\n' "$real" >"$shim/sops"
  chmod +x "$shim/sops"
  run env PATH="$shim:$PATH" AGENT_SECRETS_UNATTENDED=1 bash "$REPO_ROOT/bin/agent-secrets" setup </dev/null
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot read post-quantum keys"* ]] || return 1
  [ ! -e "$AGENT_SECRETS_HOME/.config/secrets/age.key" ]
}

# A restore keeps the store's other recipient only when a human at a terminal pastes its private key (SH-04).
# Tests that model that human name the key file to paste, through the confirm seam (honored only on the
# suite's synthetic store).
_paste_other() { export AGSEC_CONFIRM_SRC="$1"; }

# Task 1.5 (R§4.8): the installer runs setup, which mints a fresh pair; restoring the old store and key
# over that must leave age.pub/recovery.pub matching the STORE, so the next add keeps both saved keys.
@test "restore over freshly minted stray keys, then add: the restored key and the saved recovery key both open the store" {
  local old="$BATS_TEST_TMPDIR/old" cfg="$AGENT_SECRETS_HOME/.config/secrets" k1 r1 k
  _paste_other "$BATS_TEST_TMPDIR/old/recovery.key"               # the saved recovery key, pasted
  mkdir -p "$old"
  age-keygen -pq -o "$old/age.key" 2>/dev/null; age-keygen -pq -o "$old/recovery.key" 2>/dev/null
  k1="$(age-keygen -y "$old/age.key")"; r1="$(age-keygen -y "$old/recovery.key")"
  # The old Mac's store, encrypted to its own two keys (fake values only).
  printf 'AWS_BACKUP_ACCESS_KEY_ID=canary-old\nOLD_SECRET=fake-old-value\n' >"$old/plain"
  sops --config /dev/null -e --input-type dotenv --output-type dotenv --age "$k1,$r1" "$old/plain" >"$old/secrets.env"
  # The new Mac: the installer's setup has already minted a stray pair and a store.
  run bash -c "printf '%s' fakeseed | AGENT_SECRETS_UNATTENDED=1 bash '$REPO_ROOT/bin/agent-secrets' setup"
  [ "$status" -eq 0 ]
  [ "$(tr -d '[:space:]' <"$cfg/age.pub")" != "$k1" ]
  cp "$old/secrets.env" "$cfg/secrets.env"
  run bash -c "cat '$old/age.key' | env -u CLAUDECODE -u CLAUDE_CODE -u CURSOR_AGENT -u CURSOR_TRACE_ID -u TERM_PROGRAM bash '$REPO_ROOT/bin/agent-secrets' setup --restore"
  [ "$status" -eq 0 ]
  [[ "$output" == *"restore verified"* ]] || return 1
  [ "$(tr -d '[:space:]' <"$cfg/age.pub")" = "$k1" ]
  [ "$(tr -d '[:space:]' <"$cfg/recovery.pub")" = "$r1" ]
  run bash -c "printf '%s' fake-new-value | bash '$REPO_ROOT/bin/agent-secrets' add NEW_ONE"
  [ "$status" -eq 0 ]
  for k in "$old/age.key" "$old/recovery.key"; do
    run env -u SOPS_AGE_KEY_CMD SOPS_AGE_KEY_FILE="$k" sops -d --input-type dotenv --output-type dotenv "$cfg/secrets.env"
    [ "$status" -eq 0 ]
    [[ "$output" == *"NEW_ONE="* ]] || return 1
    [[ "$output" == *"OLD_SECRET="* ]] || return 1
  done
}

# Carried from Phase 1: a HEADLESS install keeps its unsaved recovery.key on disk; a restore over it must
# not leave that key behind, or doctor and setup keep asking the human to save a key that opens nothing.
@test "restore over a headless install moves the replaced pair's recovery.key aside; doctor stops asking for it" {
  local old="$BATS_TEST_TMPDIR/old" cfg="$AGENT_SECRETS_HOME/.config/secrets" k1 r1 stray
  mkdir -p "$old"
  age-keygen -pq -o "$old/age.key" 2>/dev/null; age-keygen -pq -o "$old/recovery.key" 2>/dev/null
  k1="$(age-keygen -y "$old/age.key")"; r1="$(age-keygen -y "$old/recovery.key")"
  printf 'AWS_BACKUP_ACCESS_KEY_ID=canary-old\nOLD_SECRET=fake-old-value\n' >"$old/plain"
  sops --config /dev/null -e --input-type dotenv --output-type dotenv --age "$k1,$r1" "$old/plain" >"$old/secrets.env"
  run bash "$REPO_ROOT/bin/agent-secrets" setup --headless --no-discovery
  [ -s "$cfg/recovery.key" ]                                      # headless kept the unsaved key
  stray="$(shasum "$cfg/recovery.key")"
  cp "$old/secrets.env" "$cfg/secrets.env"
  run bash -c "cat '$old/age.key' | env -u CLAUDECODE -u CLAUDE_CODE -u CURSOR_AGENT -u CURSOR_TRACE_ID -u TERM_PROGRAM bash '$REPO_ROOT/bin/agent-secrets' setup --restore"
  [ "$status" -eq 0 ]
  [[ "$output" == *"restore verified"* ]] || return 1
  [[ "$output" == *"recovery.key.unused"* ]] || return 1
  [ ! -e "$cfg/recovery.key" ]
  [ "$(shasum <"$cfg/recovery.key.unused")" = "$(printf '%s\n' "$stray" | awk '{print $1"  -"}')" ]   # moved, not lost
  run bash "$REPO_ROOT/bin/agent-secrets" doctor --json
  printf '%s\n' "$output" | tail -1 | jq -e '.checks | length > 0' >/dev/null      # doctor really ran
  [[ "$output" != *"recovery key on disk"* ]] || return 1
}

@test "restore keeps a recovery.key that IS a recipient of the restored store" {
  local old="$BATS_TEST_TMPDIR/old" cfg="$AGENT_SECRETS_HOME/.config/secrets" k1 r1
  mkdir -p "$old"
  age-keygen -pq -o "$old/age.key" 2>/dev/null; age-keygen -pq -o "$old/recovery.key" 2>/dev/null
  k1="$(age-keygen -y "$old/age.key")"; r1="$(age-keygen -y "$old/recovery.key")"
  printf 'AWS_BACKUP_ACCESS_KEY_ID=canary-old\n' >"$old/plain"
  mkdir -p "$cfg"
  sops --config /dev/null -e --input-type dotenv --output-type dotenv --age "$k1,$r1" "$old/plain" >"$cfg/secrets.env"
  cp "$old/recovery.key" "$cfg/recovery.key"
  _paste_other "$old/recovery.key"
  run bash -c "cat '$old/age.key' | env -u CLAUDECODE -u CLAUDE_CODE -u CURSOR_AGENT -u CURSOR_TRACE_ID -u TERM_PROGRAM bash '$REPO_ROOT/bin/agent-secrets' setup --restore"
  [ "$status" -eq 0 ]
  cmp -s "$cfg/recovery.key" "$old/recovery.key"
  [ ! -e "$cfg/recovery.key.unused" ]
}

@test "restore accepts a pasted key file with CRLF line ends and keeps only the identity line" {
  setup_store
  local saved="$BATS_TEST_TMPDIR/saved.key"
  sed 's/$/\r/' "$(agsec_age_key_file)" >"$saved"
  rm -f "$(agsec_age_key_file)"
  run bash -c "env -u CLAUDECODE -u CLAUDE_CODE -u CURSOR_AGENT -u CURSOR_TRACE_ID -u TERM_PROGRAM bash '$REPO_ROOT/bin/agent-secrets' setup --restore <'$saved'"
  [ "$status" -eq 0 ]
  [[ "$output" == *"restore verified"* ]] || return 1
  [ "$(grep -c . "$(agsec_age_key_file)")" -eq 1 ]               # the identity only: no comments, no CR
  grep -qE '^AGE-SECRET-KEY-PQ-1[0-9A-Z]+$' "$(agsec_age_key_file)"
}

# ---- 2026-12-06 review: restore verifies the pasted key itself before custody changes -------------------
_restore_cli() { env -u CLAUDECODE -u CLAUDE_CODE -u CURSOR_AGENT -u CURSOR_TRACE_ID -u TERM_PROGRAM bash "$REPO_ROOT/bin/agent-secrets" setup --restore; }

@test "restore refuses an unrelated key even when sops can open the store with another identity, and changes nothing" {
  setup_store
  local cfg="$AGENT_SECRETS_HOME/.config/secrets" before
  age-keygen -pq -o "$BATS_TEST_TMPDIR/other.key" 2>/dev/null
  kc_populate_stdin >/dev/null 2>&1 || true
  before="$(cd "$cfg" && shasum age.key age.pub recovery.pub secrets.env; shasum <"$AGENT_SECRETS_HOME/.mock-keychain")"
  # The real identity reaches sops through SOPS_AGE_KEY (as an old Keychain item or keys.txt would).
  run env SOPS_AGE_KEY="$(grep '^AGE-SECRET-KEY-' "$cfg/age.key")" bash -c "$(declare -f _restore_cli); _restore_cli <'$BATS_TEST_TMPDIR/other.key'"
  [ "$status" -ne 0 ]
  [[ "$output" == *"could NOT decrypt"* ]] || return 1
  [ "$(cd "$cfg" && shasum age.key age.pub recovery.pub secrets.env; shasum <"$AGENT_SECRETS_HOME/.mock-keychain")" = "$before" ]
}

@test "a truncated paste never replaces the key file or the Keychain item" {
  setup_store
  local cfg="$AGENT_SECRETS_HOME/.config/secrets" before
  kc_populate_stdin >/dev/null 2>&1 || true
  before="$(shasum <"$cfg/age.key"; shasum <"$AGENT_SECRETS_HOME/.mock-keychain")"
  run bash -c "$(declare -f _restore_cli); printf 'AGE-SECRET-KEY-1TEST\n' | _restore_cli"
  [ "$status" -ne 0 ]
  [ "$(shasum <"$cfg/age.key"; shasum <"$AGENT_SECRETS_HOME/.mock-keychain")" = "$before" ]
}

@test "restore finds the store's key in a note that holds another identity first" {
  setup_store
  local cfg="$AGENT_SECRETS_HOME/.config/secrets" saved="$BATS_TEST_TMPDIR/note"
  age-keygen -pq -o "$BATS_TEST_TMPDIR/other.key" 2>/dev/null
  cat "$BATS_TEST_TMPDIR/other.key" "$cfg/age.key" >"$saved"
  grep '^AGE-SECRET-KEY-' "$cfg/age.key" >"$BATS_TEST_TMPDIR/want"
  rm -f "$cfg/age.key"
  run bash -c "$(declare -f _restore_cli); _restore_cli <'$saved'"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"restore verified"* ]] || return 1
  [ "$(grep '^AGE-SECRET-KEY-' "$cfg/age.key")" = "$(cat "$BATS_TEST_TMPDIR/want")" ]
}

# The old Mac's store (two post-quantum keys) copied onto a new Mac whose setup minted its own pair.
_old_mac_store() {  # → $old (dir with age.key, recovery.key, secrets.env), $k1, $r1
  old="$BATS_TEST_TMPDIR/old"; mkdir -p "$old"
  age-keygen -pq -o "$old/age.key" 2>/dev/null; age-keygen -pq -o "$old/recovery.key" 2>/dev/null
  k1="$(age-keygen -y "$old/age.key")"; r1="$(age-keygen -y "$old/recovery.key")"
  printf 'AWS_BACKUP_ACCESS_KEY_ID=canary-old\nOLD_SECRET=fake-old-value\n' >"$old/plain"
  sops --config /dev/null -e --input-type dotenv --output-type dotenv --age "$k1,$r1${1:+,$1}" "$old/plain" >"$old/secrets.env"
}

@test "a restore interrupted while repairing the public keys never lets the next add drop the backup's recovery key" {
  local old k1 r1 cfg="$AGENT_SECRETS_HOME/.config/secrets" real
  _paste_other "$BATS_TEST_TMPDIR/old/recovery.key"               # the saved recovery key, pasted
  _old_mac_store
  run bash -c "printf '%s' fakeseed | AGENT_SECRETS_UNATTENDED=1 bash '$REPO_ROOT/bin/agent-secrets' setup"
  [ "$status" -eq 0 ]
  cp "$old/secrets.env" "$cfg/secrets.env"
  # The recovery.pub write fails (as a kill at that point would leave it).
  real="$(command -v mv)"; mkdir -p "$BATS_TEST_TMPDIR/mvbin"
  printf '#!/usr/bin/env bash\ncase "${!#}" in */recovery.pub) exit 1 ;; esac\nexec "%s" "$@"\n' "$real" >"$BATS_TEST_TMPDIR/mvbin/mv"
  chmod +x "$BATS_TEST_TMPDIR/mvbin/mv"
  run bash -c "$(declare -f _restore_cli); PATH='$BATS_TEST_TMPDIR/mvbin:$PATH' _restore_cli <'$old/age.key'"
  [ "$status" -ne 0 ]
  # recovery.pub is written first, so its failure leaves age.pub untouched (a stale pub add refuses).
  [ "$(tr -d '[:space:]' <"$cfg/age.pub")" != "$k1" ]
  run bash -c "printf v | bash '$REPO_ROOT/bin/agent-secrets' add AFTER_HALF_RESTORE"
  grep -q "^sops_age__list_[0-9]*__map_recipient=$r1\$" "$cfg/secrets.env"
}

@test "restore keeps only the pasted recovery key when the store lists several other recipients" {
  local old k1 r1 cfg="$AGENT_SECRETS_HOME/.config/secrets" y
  age-keygen -pq -o "$BATS_TEST_TMPDIR/y.key" 2>/dev/null; y="$(age-keygen -y "$BATS_TEST_TMPDIR/y.key")"
  _old_mac_store "$y"
  mkdir -p "$cfg"; cp "$old/secrets.env" "$cfg/secrets.env"
  _paste_other "$old/recovery.key"
  run bash -c "$(declare -f _restore_cli); _restore_cli <'$old/age.key'"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(tr -d '[:space:]' <"$cfg/recovery.pub")" = "$r1" ]
  _restored_to "$k1" "$r1"                                          # the third key is off the store already
}

# SH-04 (security hunt 2026-12-16): whoever can write the copy being restored needs only PUBLIC keys to wrap it
# to [victim, attacker]; restore then wrote the attacker into recovery.pub, and every later add encrypted to
# them. Another recipient is kept only when the person pastes its private key: the recovery key they saved.
_recips_now() { sed -n 's/^sops_age__list_[0-9]*__map_recipient=//p' "$cfg/secrets.env" | sort; }
_restored_to() { [ "$(_recips_now)" = "$(printf '%s\n' "$@" | sort)" ] || { echo "recipients: $(_recips_now)"; return 1; }; }
_opens() { env -u SOPS_AGE_KEY_CMD -u SOPS_AGE_KEY SOPS_AGE_KEY_FILE="$1" sops --config /dev/null -d --input-type dotenv --output-type dotenv "$cfg/secrets.env" 2>/dev/null; }
_forged_store() {  # → $old/age.key (victim), $atk/attacker.key, store at $cfg/secrets.env wrapped to [victim, attacker]
  old="$BATS_TEST_TMPDIR/victim"; atk="$BATS_TEST_TMPDIR/attacker"; mkdir -p "$old" "$atk" "$cfg"
  age-keygen -pq -o "$old/age.key" 2>/dev/null; age-keygen -pq -o "$atk/attacker.key" 2>/dev/null
  apub="$(age-keygen -y "$atk/attacker.key")"
  printf 'AWS_BACKUP_ACCESS_KEY_ID=canary-old\nOLD_SECRET=fake-old-value\n' >"$old/plain"
  sops --config /dev/null -e --input-type dotenv --output-type dotenv \
    --age "$(age-keygen -y "$old/age.key"),$apub" "$old/plain" >"$cfg/secrets.env"
}

@test "restore of a store forged to [you, attacker] with no terminal leaves the attacker out at once (SH-04)" {
  local old atk apub cfg="$AGENT_SECRETS_HOME/.config/secrets"
  _forged_store
  printf '%s\n' "$apub" >"$cfg/recovery.pub"                         # the tampered backup's own recovery.pub is no proof
  run env AGSEC_CONFIRM_SRC="$BATS_TEST_TMPDIR/no-terminal" bash -c "$(declare -f _restore_cli); _restore_cli <'$old/age.key'"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"left out"*"no recovery key"*"agent-secrets setup --restore"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"no terminal"*  ]] || return 1
  [[ "$output" == *"${apub:0:20}"* ]] || return 1                    # the warning names the dropped key
  [ ! -e "$cfg/recovery.pub" ]
  _restored_to "$(age-keygen -y "$old/age.key")"
  [ -z "$(_opens "$atk/attacker.key")" ]                             # before any add
  [ "$(_opens "$old/age.key")" = "$(cat "$old/plain")" ]             # every value as it was
  # doctor then says what is missing.
  run bash "$REPO_ROOT/bin/agent-secrets" doctor --json
  printf '%s\n' "$output" | tail -1 | jq -e '[.checks[] | select(.check=="recovery key" and .status=="attn")] | length == 1' >/dev/null
  run bash -c "printf '%s' fake-new | bash '$REPO_ROOT/bin/agent-secrets' add NEW_AFTER_RESTORE"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ -z "$(_opens "$atk/attacker.key")" ]                             # the attacker's key opens nothing new
  [[ "$(_opens "$old/age.key")" == *"NEW_AFTER_RESTORE="* ]] || return 1
}

@test "restore asks for the saved recovery key: Enter or another key leaves the store's other recipient out (SH-04)" {
  local old atk apub cfg="$AGENT_SECRETS_HOME/.config/secrets" case want
  _forged_store
  cp "$cfg/secrets.env" "$BATS_TEST_TMPDIR/forged.env"
  age-keygen -pq -o "$BATS_TEST_TMPDIR/mine.key" 2>/dev/null          # the recovery key the person really saved
  printf '\n' >"$BATS_TEST_TMPDIR/enter"
  printf '%s\n\n' "$apub" >"$BATS_TEST_TMPDIR/public"                 # a PUBLIC key proves nothing
  for case in enter:"no recovery key was pasted" mine.key:"does not match" public:"does not match"; do
    want="${case#*:}"
    cp "$BATS_TEST_TMPDIR/forged.env" "$cfg/secrets.env"
    run env AGSEC_CONFIRM_SRC="$BATS_TEST_TMPDIR/${case%%:*}" bash -c "$(declare -f _restore_cli); _restore_cli <'$old/age.key'"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Paste your saved RECOVERY key"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"$want"*"left out"* ]] || { echo "$case: $output"; return 1; }
    [[ "$output" != *"AGE-SECRET-KEY-PQ-"* ]] || return 1
    [ ! -e "$cfg/recovery.pub" ]
    _restored_to "$(age-keygen -y "$old/age.key")" || return 1
  done
  # An agent session is never asked, even with the matching key waiting on the confirm source.
  cp "$BATS_TEST_TMPDIR/forged.env" "$cfg/secrets.env"
  run env CLAUDECODE=1 AGSEC_CONFIRM_SRC="$atk/attacker.key" bash "$REPO_ROOT/bin/agent-secrets" setup --restore <"$old/age.key"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" != *"Paste your saved RECOVERY key"* ]] || return 1
  _restored_to "$(age-keygen -y "$old/age.key")"
}

@test "restore keeps the recovery key the person pastes, and the pasted key reaches no output, file or argv" {
  local old k1 r1 cfg="$AGENT_SECRETS_HOME/.config/secrets" spy="$BATS_TEST_TMPDIR/spy" t real secret
  _old_mac_store
  mkdir -p "$cfg" "$spy"; cp "$old/secrets.env" "$cfg/secrets.env"
  for t in age-keygen sops env grep sed tr sort head cat mv mktemp shasum awk stty; do
    real="$(type -P "$t")"
    printf '#!/bin/bash\nprintf "%%s\\n" "%s $*" >>"%s"\nexec "%s" "$@"\n' "$t" "$BATS_TEST_TMPDIR/argv.log" "$real" >"$spy/$t"
    chmod +x "$spy/$t"
  done
  _paste_other "$old/recovery.key"                                   # the whole key file, comment lines and all
  run bash -c "$(declare -f _restore_cli); PATH='$spy:$PATH' _restore_cli <'$old/age.key'"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" != *"left out"* ]] || { echo "$output"; return 1; }
  [ "$(tr -d '[:space:]' <"$cfg/recovery.pub")" = "$r1" ]
  _restored_to "$k1" "$r1"
  secret="$(grep '^AGE-SECRET-KEY-' "$old/recovery.key")"
  [[ "$output" != *"$secret"* ]] || return 1
  grep -q '^age-keygen -y' "$BATS_TEST_TMPDIR/argv.log"               # the spies really ran
  ! grep -qF -- "$secret" "$BATS_TEST_TMPDIR/argv.log" || { echo "key on argv"; return 1; }
  [ -z "$(grep -rlF -- "$secret" "$AGENT_SECRETS_HOME" || true)" ]
}

@test "restore changes nothing in the store, and add stays refused, when the other key cannot be taken off it" {
  local old atk apub cfg="$AGENT_SECRETS_HOME/.config/secrets" real before
  _forged_store
  real="$(command -v sops)"; mkdir -p "$BATS_TEST_TMPDIR/sopsbin"
  printf '#!/usr/bin/env bash\nfor a; do [ "$a" = encrypt ] && exit 1; done\nexec "%s" "$@"\n' "$real" >"$BATS_TEST_TMPDIR/sopsbin/sops"
  chmod +x "$BATS_TEST_TMPDIR/sopsbin/sops"
  before="$(shasum <"$cfg/secrets.env")"
  run env AGSEC_CONFIRM_SRC="$BATS_TEST_TMPDIR/no-terminal" bash -c "$(declare -f _restore_cli); PATH='$BATS_TEST_TMPDIR/sopsbin:$PATH' _restore_cli <'$old/age.key'"
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not re-encrypt"* ]] || { echo "$output"; return 1; }
  [ "$(shasum <"$cfg/secrets.env")" = "$before" ]
  run bash -c "printf v | bash '$REPO_ROOT/bin/agent-secrets' add MID_RESTORE"
  [ "$status" -ne 0 ]
  run env AGSEC_CONFIRM_SRC="$BATS_TEST_TMPDIR/no-terminal" bash -c "$(declare -f _restore_cli); _restore_cli <'$old/age.key'"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  _restored_to "$(age-keygen -y "$old/age.key")"
}

# The only record of which key was the old Mac's is the restored copy, so the messages never state it as a fact:
# a forged copy that lists the attacker first must not be explained away as "your old Mac's key".
@test "a restore that leaves a key out says it has no recovery key, how to keep one, and what the old Mac's key still opens" {
  local old k1 r1 cfg="$AGENT_SECRETS_HOME/.config/secrets" order
  _old_mac_store
  mkdir -p "$cfg"
  printf '\n' >"$BATS_TEST_TMPDIR/enter"; _paste_other "$BATS_TEST_TMPDIR/enter"
  for order in age recovery; do                                     # restored with the first-listed key, then the second
    cp "$old/secrets.env" "$cfg/secrets.env"
    run bash -c "$(declare -f _restore_cli); _restore_cli <'$old/$order.key'"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"has no recovery key"*"copy your backup into place again"*"If you restored WITH your recovery key"*"rotate the secrets that matter"* ]] \
      || { echo "$output"; return 1; }
    [[ "$output" != *"It looks like"* ]] || return 1
    _restored_to "$(age-keygen -y "$old/$order.key")" || return 1
  done
}

@test "a recovery.key on disk that restore leaves out is moved aside and kept, never called safe to delete" {
  local old k1 r1 cfg="$AGENT_SECRETS_HOME/.config/secrets"
  _old_mac_store
  mkdir -p "$cfg"; cp "$old/secrets.env" "$cfg/secrets.env"; cp "$old/recovery.key" "$cfg/recovery.key"
  run env AGSEC_CONFIRM_SRC="$BATS_TEST_TMPDIR/no-terminal" bash -c "$(declare -f _restore_cli); _restore_cli <'$old/age.key'"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  cmp -s "$cfg/recovery.key.unused" "$old/recovery.key"
  [[ "$output" == *"Keep it unless you know"* ]] || { echo "$output"; return 1; }
  [[ "$output" != *"delete it once you are sure"* ]] || return 1
}

@test "restore still works on a store with an empty entry and a bare comment, and keeps both" {
  local old k1 r1 cfg="$AGENT_SECRETS_HOME/.config/secrets"
  _old_mac_store
  mkdir -p "$cfg"
  printf 'AWS_BACKUP_ACCESS_KEY_ID=canary-old\nEMPTY=\n#\nOLD_SECRET=fake-old-value\n' >"$old/plain"
  sops --config /dev/null -e --input-type dotenv --output-type dotenv --age "$k1,$r1" "$old/plain" >"$cfg/secrets.env"
  run env AGSEC_CONFIRM_SRC="$BATS_TEST_TMPDIR/no-terminal" bash -c "$(declare -f _restore_cli); _restore_cli <'$old/age.key'"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  _restored_to "$k1"
  [ "$(_opens "$old/age.key")" = "$(cat "$old/plain")" ]
  [ -z "$(find "$cfg" -name '.secrets.env.*')" ]
}

@test "restore takes a second entry under the restored key's own name off the store" {
  local old atk apub cfg="$AGENT_SECRETS_HOME/.config/secrets" v
  _forged_store
  v="$(age-keygen -y "$old/age.key")"
  sed "s/^\(sops_age__list_[0-9]*__map_recipient=\)$apub\$/\1$v/" "$cfg/secrets.env" >"$BATS_TEST_TMPDIR/dup.env"
  cp "$BATS_TEST_TMPDIR/dup.env" "$cfg/secrets.env"
  [ -n "$(_opens "$atk/attacker.key")" ]
  run bash -c "$(declare -f _restore_cli); _restore_cli <'$old/age.key'"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"left out"* ]] || { echo "$output"; return 1; }
  _restored_to "$v"
  [ -z "$(_opens "$atk/attacker.key")" ]
}

# The recipient text proves nothing about the entry beside it: here the copy names the real recovery key, but the
# data key under that name is wrapped to someone else. And a key group that is not age is a key all the same.
@test "restore rewrites the store so the kept recovery key really opens it, and a PGP key group is gone" {
  local old k1 r1 cfg="$AGENT_SECRETS_HOME/.config/secrets" x
  _old_mac_store
  mkdir -p "$cfg"
  age-keygen -pq -o "$BATS_TEST_TMPDIR/x.key" 2>/dev/null; x="$(age-keygen -y "$BATS_TEST_TMPDIR/x.key")"
  sops --config /dev/null -e --input-type dotenv --output-type dotenv --age "$k1,$x" "$old/plain" >"$BATS_TEST_TMPDIR/swap.env"
  sed "s/^\(sops_age__list_[0-9]*__map_recipient=\)$x\$/\1$r1/" "$BATS_TEST_TMPDIR/swap.env" >"$cfg/secrets.env"
  _restored_to "$k1" "$r1"; [ -z "$(_opens "$old/recovery.key")" ]   # named, but it opens nothing
  _paste_other "$old/recovery.key"
  run bash -c "$(declare -f _restore_cli); _restore_cli <'$old/age.key'"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(_opens "$old/recovery.key")" = "$(cat "$old/plain")" ] || { echo "$output"; return 1; }
  [ -z "$(_opens "$BATS_TEST_TMPDIR/x.key")" ]
  # The restored key alone, and a PGP entry beside it.
  sops --config /dev/null -e --input-type dotenv --output-type dotenv --age "$k1" "$old/plain" >"$cfg/secrets.env"
  printf 'sops_pgp__list_0__map_%s\n' 'created_at=2026-12-27T00:00:00Z' 'enc=x' 'fp=0000000000000000000000000000000000000001' >>"$cfg/secrets.env"
  run bash -c "$(declare -f _restore_cli); _restore_cli <'$old/age.key'"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  ! grep -q '^sops_pgp' "$cfg/secrets.env" || { echo "$output"; return 1; }
  [[ "$output" == *"left out"* ]] || return 1
}

# ---- re-audit round 1 (restore) -------------------------------------------------------------------------
@test "restoring with the RECOVERY key warns that the old Mac's primary still opens the store" {
  local old k1 r1 cfg="$AGENT_SECRETS_HOME/.config/secrets"
  _paste_other "$BATS_TEST_TMPDIR/old/age.key"                    # the old Mac's key, pasted: kept
  _old_mac_store
  mkdir -p "$cfg"; cp "$old/secrets.env" "$cfg/secrets.env"
  run bash -c "$(declare -f _restore_cli); _restore_cli <'$old/recovery.key'"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"you restored with your RECOVERY key"* ]] || return 1
  run bash -c "$(declare -f _restore_cli); _restore_cli <'$old/age.key'"
  [[ "$output" != *"you restored with your RECOVERY key"* ]] || return 1
}

@test "restore sweeps a candidate-key temp an earlier killed run left, and keeps none of its own" {
  setup_store
  local cfg="$AGENT_SECRETS_HOME/.config/secrets"
  cp "$cfg/age.key" "$cfg/.restore.AbC123"
  run bash -c "$(declare -f _restore_cli); _restore_cli <'$cfg/age.key'"
  [ "$status" -eq 0 ]
  [ -z "$(ls -A "$cfg" | grep '^\.restore\.')" ]
}

@test "restore stops, writing nothing else, when it cannot write age.key" {
  setup_store
  local cfg="$AGENT_SECRETS_HOME/.config/secrets" real
  cp "$cfg/age.key" "$BATS_TEST_TMPDIR/saved.key"
  real="$(command -v mv)"; mkdir -p "$BATS_TEST_TMPDIR/mvbin"
  printf '#!/usr/bin/env bash\ncase "${!#}" in */age.key) exit 1 ;; esac\nexec "%s" "$@"\n' "$real" >"$BATS_TEST_TMPDIR/mvbin/mv"
  chmod +x "$BATS_TEST_TMPDIR/mvbin/mv"
  run bash -c "$(declare -f _restore_cli); PATH='$BATS_TEST_TMPDIR/mvbin:$PATH' _restore_cli <'$BATS_TEST_TMPDIR/saved.key'"
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not write"* ]] || { echo "$output"; return 1; }
  [[ "$output" != *"restore verified — "* ]] || return 1
  # Nothing changed, so the marker this run wrote is gone too (else add and setup refuse; R15-R1).
  [ ! -e "$cfg/.restore-pending" ] || { echo "marker left"; return 1; }
}

@test "restore says when the Keychain still holds another key after its write failed" {
  setup_store
  local cfg="$AGENT_SECRETS_HOME/.config/secrets" svc
  age-keygen -pq -o "$BATS_TEST_TMPDIR/other.key" 2>/dev/null
  svc="$(bash -c ". '$REPO_ROOT/lib/common.sh'; printf '%s' \"\$AGENT_SECRETS_KC_SERVICE\"")"
  printf 'add-generic-password -U -a t -s "%s" -w "%s"\n' "$svc" "$(grep '^AGE-SECRET-KEY-' "$BATS_TEST_TMPDIR/other.key")" | security -i
  mkdir -p "$BATS_TEST_TMPDIR/kcbin"
  printf '#!/usr/bin/env bash\n[ "$1" = -i ] && { cat >/dev/null; exit 1; }\nexec "%s/tests/mocks/security" "$@"\n' "$REPO_ROOT" >"$BATS_TEST_TMPDIR/kcbin/security"
  chmod +x "$BATS_TEST_TMPDIR/kcbin/security"
  run bash -c "$(declare -f _restore_cli); PATH='$BATS_TEST_TMPDIR/kcbin:$PATH' _restore_cli <'$cfg/age.key'"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"Keychain still holds a different key"* ]] || return 1
  [[ "$output" == *"setup --keychain"* ]] || return 1
}

@test "restoring a post-quantum store with a sops too old to read it says so, not that the key is wrong" {
  setup_store
  local cfg="$AGENT_SECRETS_HOME/.config/secrets" real
  real="$(command -v sops)"; mkdir -p "$BATS_TEST_TMPDIR/sopsbin"
  printf '#!/usr/bin/env bash\n[ "$1" = --version ] && { echo "sops 3.11.0 (latest)"; exit 0; }\nexec "%s" "$@"\n' "$real" >"$BATS_TEST_TMPDIR/sopsbin/sops"
  chmod +x "$BATS_TEST_TMPDIR/sopsbin/sops"
  run bash -c "$(declare -f _restore_cli); PATH='$BATS_TEST_TMPDIR/sopsbin:$PATH' _restore_cli <'$cfg/age.key'"
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot read them"* ]] || { echo "$output"; return 1; }
}

@test "restore works from a directory whose .sops.yaml sops cannot parse (RR-5)" {
  setup_store
  local cfg="$AGENT_SECRETS_HOME/.config/secrets"
  cp "$cfg/age.key" "$BATS_TEST_TMPDIR/saved.key"
  mkdir -p "$BATS_TEST_TMPDIR/proj"; printf 'creation_rules: [[[ not yaml\n' >"$BATS_TEST_TMPDIR/proj/.sops.yaml"
  run bash -c "$(declare -f _restore_cli); cd '$BATS_TEST_TMPDIR/proj' && _restore_cli <'$BATS_TEST_TMPDIR/saved.key'"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"restore verified"* ]] || return 1
}

# ---- re-audit round 2 (restore) -------------------------------------------------------------------------
@test "a restore interrupted before its public-key repair makes add name the re-run, not a file edit (R2-2)" {
  local old k1 r1 cfg="$AGENT_SECRETS_HOME/.config/secrets" real
  _old_mac_store
  run bash -c "printf '%s' fakeseed | AGENT_SECRETS_UNATTENDED=1 bash '$REPO_ROOT/bin/agent-secrets' setup"
  [ "$status" -eq 0 ]
  cp "$old/secrets.env" "$cfg/secrets.env"
  real="$(command -v mv)"; mkdir -p "$BATS_TEST_TMPDIR/mvbin"
  printf '#!/usr/bin/env bash\ncase "${!#}" in */age.pub) exit 1 ;; esac\nexec "%s" "$@"\n' "$real" >"$BATS_TEST_TMPDIR/mvbin/mv"
  chmod +x "$BATS_TEST_TMPDIR/mvbin/mv"
  run bash -c "$(declare -f _restore_cli); PATH='$BATS_TEST_TMPDIR/mvbin:$PATH' _restore_cli <'$old/age.key'"
  [ "$status" -ne 0 ]
  run bash -c "printf v | bash '$REPO_ROOT/bin/agent-secrets' add MID_RESTORE"
  [ "$status" -ne 0 ]
  [[ "$output" == *"a restore is unfinished; finish it first: agent-secrets setup --restore"* ]] || { echo "$output"; return 1; }
  run bash -c "$(declare -f _restore_cli); _restore_cli <'$old/age.key'"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ ! -e "$cfg/.restore-pending" ]
}

@test "the recovery-key warning outlives an add: a second restore and doctor still say the old primary opens it (R2-3)" {
  local old k1 r1 cfg="$AGENT_SECRETS_HOME/.config/secrets"
  _paste_other "$BATS_TEST_TMPDIR/old/age.key"                    # the old Mac's key, pasted: kept
  _old_mac_store
  mkdir -p "$cfg"; cp "$old/secrets.env" "$cfg/secrets.env"
  run bash -c "$(declare -f _restore_cli); _restore_cli <'$old/recovery.key'"
  [ "$status" -eq 0 ]
  run bash -c "printf v | bash '$REPO_ROOT/bin/agent-secrets' add AFTER_RESTORE"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  run bash -c "$(declare -f _restore_cli); _restore_cli <'$old/recovery.key'"
  [[ "$output" == *"you restored with your RECOVERY key"* ]] || return 1
  run bash "$REPO_ROOT/bin/agent-secrets" doctor --json
  printf '%s\n' "$output" | tail -1 | jq -e '[.checks[] | select(.check=="former primary")] | length == 1' >/dev/null
}

@test "restore refuses, changing nothing, while a rekey is mid-swap on this Mac (R3-R3)" {
  setup_store
  local cfg="$AGENT_SECRETS_HOME/.config/secrets" before
  before="$(shasum <"$cfg/age.key")"
  # Mid-swap, either way rekey --check reads it: the previous key set aside, or the staged key already live.
  mkdir -p "$cfg/.rekey"; cp "$cfg/age.key" "$cfg/age.key.legacy"
  run bash -c "$(declare -f _restore_cli); _restore_cli <'$cfg/age.key'"
  [ "$status" -ne 0 ]
  [[ "$output" == *"rekey or rollback is unfinished"* ]] || { echo "$output"; return 1; }
  rm -f "$cfg/age.key.legacy"; cp "$cfg/age.key" "$cfg/.rekey/age.key"
  run bash -c "$(declare -f _restore_cli); _restore_cli <'$cfg/age.key'"
  [ "$status" -ne 0 ]
  [[ "$output" == *"rekey or rollback is unfinished"* ]] || { echo "$output"; return 1; }
  [ "$(shasum <"$cfg/age.key")" = "$before" ]
}

# R4-S1: a rekey only STAGED (its save declined) changed nothing live. With age.key then lost, restore is the
# way back and must run; doctor names the staging as resumable or discardable, and setup --keychain works.
@test "a rekey only staged does not block restore when age.key is lost; doctor names the discard (R4-S1)" {
  setup_store
  local cfg="$AGENT_SECRETS_HOME/.config/secrets" saved="$BATS_TEST_TMPDIR/saved.key"
  cp "$cfg/age.key" "$saved"
  mkdir -p "$cfg/.rekey"; age-keygen -pq -o "$cfg/.rekey/age.key" 2>/dev/null
  age-keygen -pq=false -o "$cfg/age.key.new" 2>/dev/null; mv -f "$cfg/age.key.new" "$cfg/age.key"   # lost
  run bash -c "$(declare -f _restore_cli); _restore_cli <'$saved'"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" != *"unfinished"* ]] || return 1
  [ "$(age-keygen -y "$cfg/age.key")" = "$(age-keygen -y "$saved")" ]
  run bash "$REPO_ROOT/bin/agent-secrets" doctor --summary
  [[ "$output" == *"nothing live changed"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"discard it (rm -rf"* ]] || { echo "$output"; return 1; }
  : >"$cfg/.rekey/recovery.saved"                      # once its new recovery key is saved, never "discard"
  run bash "$REPO_ROOT/bin/agent-secrets" doctor --summary
  [[ "$output" != *"discard it (rm -rf"* ]] || { echo "$output"; return 1; }
  run bash "$REPO_ROOT/bin/agent-secrets" setup --keychain
  [[ "$output" != *"unfinished"* ]] || { echo "$output"; return 1; }
}

# Round 11 (R11-R2): a store with no canary entry makes restore seed one, which re-encrypts it with the
# restored key listed first. The old Mac's primary must be read before that, or the warning is lost.
@test "restoring a store without the canary with the RECOVERY key still warns and records the old primary (R11-R2)" {
  local old cfg="$AGENT_SECRETS_HOME/.config/secrets"
  _paste_other "$BATS_TEST_TMPDIR/old2/age.key"                   # the old Mac's key, pasted: kept
  old="$BATS_TEST_TMPDIR/old2"; mkdir -p "$old" "$cfg"
  age-keygen -pq -o "$old/age.key" 2>/dev/null; age-keygen -pq -o "$old/recovery.key" 2>/dev/null
  printf 'OLD_SECRET=fake-old-value\n' >"$old/plain"
  sops --config /dev/null -e --input-type dotenv --output-type dotenv \
    --age "$(age-keygen -y "$old/age.key"),$(age-keygen -y "$old/recovery.key")" "$old/plain" >"$cfg/secrets.env"
  run bash -c "$(declare -f _restore_cli); _restore_cli <'$old/recovery.key'"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"you restored with your RECOVERY key"* ]] || { echo "$output"; return 1; }
  [ "$(tr -d '[:space:]' <"$cfg/former-primary.pub")" = "$(age-keygen -y "$old/age.key")" ]
}

# Round 13 (R13-R1): a restore stopped after it wrote age.key but before the public keys (no age.pub on a
# fresh Mac) must not let add or setup re-derive age.pub and re-encrypt the store to the primary alone,
# which dropped the saved recovery key for good. Both refuse; the restore re-run finishes the repair.
@test "an interrupted restore never lets add or setup drop the saved recovery key (R13-R1)" {
  local old k1 r1 cfg="$AGENT_SECRETS_HOME/.config/secrets" before
  _paste_other "$BATS_TEST_TMPDIR/old/recovery.key"               # the saved recovery key, pasted
  _old_mac_store
  mkdir -p "$cfg"; cp "$old/secrets.env" "$cfg/secrets.env"
  grep '^AGE-SECRET-KEY-' "$old/age.key" >"$cfg/age.key"; chmod 600 "$cfg/age.key"
  : >"$cfg/.restore-pending"                                     # stopped before age.pub / recovery.pub
  before="$(shasum -a 256 <"$cfg/secrets.env")"
  run bash -c "printf 'v' | bash '$REPO_ROOT/bin/agent-secrets' add SOME_NAME"
  [ "$status" -ne 0 ] || { echo "add ran: $output"; return 1; }
  run env -u CLAUDECODE -u CLAUDE_CODE AGENT_SECRETS_UNATTENDED=1 bash "$REPO_ROOT/bin/agent-secrets" setup </dev/null
  [ "$(shasum -a 256 <"$cfg/secrets.env")" = "$before" ] || { echo "store re-encrypted: $output"; return 1; }
  grep -qxF -- "$r1" <<<"$(bash -c ". '$REPO_ROOT/lib/common.sh'; . '$REPO_ROOT/lib/store.sh'; store_recorded_recipients")"
  run bash -c "$(declare -f _restore_cli); _restore_cli <'$old/age.key'"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(tr -d '[:space:]' <"$cfg/recovery.pub")" = "$r1" ]
  [ ! -e "$cfg/.restore-pending" ]
  # The add guard on its own: age.pub present and matching age.key, recovery.pub not yet written.
  rm -f "$cfg/recovery.pub"; : >"$cfg/.restore-pending"; before="$(shasum -a 256 <"$cfg/secrets.env")"
  run bash -c "printf 'v' | bash '$REPO_ROOT/bin/agent-secrets' add OTHER_NAME"
  [ "$status" -ne 0 ] || { echo "add ran: $output"; return 1; }
  [ "$(shasum -a 256 <"$cfg/secrets.env")" = "$before" ]
}

# Round 14 (R14-R1): a restore whose age.key write fails must not remove a marker an earlier interrupted run
# left, or add/setup could re-encrypt the store without the saved recovery key again.
@test "a failing restore keeps the unfinished-restore marker an earlier run left (R14-R1)" {
  local old k1 r1 cfg="$AGENT_SECRETS_HOME/.config/secrets"
  _old_mac_store
  mkdir -p "$cfg"; cp "$old/secrets.env" "$cfg/secrets.env"
  : >"$cfg/.restore-pending"                                     # left by an earlier interrupted run
  mkdir -p "$cfg/age.key/x"                                       # this run's age.key write fails (a dir there)
  run bash -c "$(declare -f _restore_cli); _restore_cli <'$old/age.key'"
  [ "$status" -ne 0 ] || { echo "$output"; return 1; }
  [ -e "$cfg/.restore-pending" ] || { echo "marker removed: $output"; return 1; }
}
