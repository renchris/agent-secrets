#!/usr/bin/env bats
# tests/uninstall.bats — install-manifest round-trip + total-rollback zero-residue.
bats_require_minimum_version 1.5.0
load test_helper
load mode_matrix

_load_manifest() {
  export AGENT_SECRETS_LIB="$REPO_ROOT/lib" AGENT_SECRETS_ROOT="$REPO_ROOT"
  # shellcheck source=/dev/null
  . "$REPO_ROOT/lib/common.sh"; . "$REPO_ROOT/lib/manifest.sh"; manifest_init
}

@test "manifest round-trip: record -> list -> dry-run touches nothing -> rollback removes" {
  export AGENT_SECRETS_LIB="$REPO_ROOT/lib"
  # shellcheck source=/dev/null
  . "$REPO_ROOT/lib/common.sh"; . "$REPO_ROOT/lib/manifest.sh"
  manifest_init
  local f="$AGENT_SECRETS_HOME/fake-artifact"; echo hi >"$f"
  manifest_record_file "$f"
  run manifest_list file
  [[ "$output" == *"fake-artifact"* ]] || return 1
  # dry-run must not delete the file
  manifest_rollback --dry-run >/dev/null
  [ -f "$f" ]
  # real rollback removes it and empties the manifest
  manifest_rollback >/dev/null
  [ ! -f "$f" ]
  run cat "$(agsec_install_manifest)"
  [ "$output" = "[]" ]
}

@test "rollback keeps a recorded file whose bytes changed since install, and says why (Q1)" {
  _load_manifest
  local f="$AGENT_SECRETS_HOME/fake-artifact"; echo ours >"$f"
  manifest_record_file "$f"
  echo theirs >"$f"
  run manifest_rollback --dry-run
  [[ "$output" == *"keep: $f (changed since install)"* ]] || return 1
  run manifest_rollback
  [ "$status" -eq 0 ]
  [ -f "$f" ]
  [ "$(cat "$f")" = theirs ]
  [[ "$output" == *"kept: $f (changed since install"* ]] || return 1
  run cat "$(agsec_install_manifest)"
  [ "$output" = "[]" ]
}

@test "re-recording a file replaces its record, so an upgrade leaves one record per path (Q1)" {
  _load_manifest
  local f="$AGENT_SECRETS_HOME/wrapper"; echo v1 >"$f"
  manifest_record_file "$f"
  echo v2 >"$f"
  manifest_record_file "$f"
  run jq --arg p "$f" '[.[] | select(.type=="file" and .path==$p)] | length' "$(agsec_install_manifest)"
  [ "$output" = 1 ]
  manifest_rollback >/dev/null 2>&1
  [ ! -e "$f" ]
}

@test "rollback keeps a user's file restored where our link was, and removes our link otherwise (Q1)" {
  _load_manifest
  local tgt="$AGENT_SECRETS_HOME/tool-v1" l="$AGENT_SECRETS_HOME/link"
  echo tool >"$tgt"; ln -s "$tgt" "$l"
  manifest_record_file "$l"
  run jq -r '.[-1].link' "$(agsec_install_manifest)"
  [ "$output" = "$tgt" ]
  rm -f "$l"; echo mine >"$l"
  manifest_rollback >/dev/null 2>&1
  [ "$(cat "$l")" = mine ]
  # Our own link whose target's bytes changed (an in-place upgrade) is still ours, so it goes.
  rm -f "$l"; ln -s "$tgt" "$l"; manifest_record_file "$l"; echo tool-v2 >"$tgt"
  manifest_rollback >/dev/null 2>&1
  [ ! -L "$l" ]
}

# On a heavily loaded machine a writer can wait out the lock's 10 s bound, so this pins the contract rather than
# the timing: an append that reports success is in the manifest, and one that is not saved says so.
@test "concurrent manifest appends both land, and no lock dir is left behind (Q2)" {
  _load_manifest
  local i d="$BATS_TEST_TMPDIR/appends"; mkdir -p "$d"
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
    ( manifest_record_keychain "svc-$i" 2>"$d/$i.err" && : >"$d/$i.saved" ) &
  done
  wait
  local saved=0
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
    if [ -e "$d/$i.saved" ]; then
      saved=$((saved + 1))
      jq -e --arg s "svc-$i" 'any(.[]; .type=="keychain" and .service==$s)' "$(agsec_install_manifest)" >/dev/null \
        || { echo "svc-$i reported saved but is missing"; return 1; }
    else
      grep -q 'this record was not saved' "$d/$i.err" || { echo "svc-$i was lost silently"; return 1; }
    fi
  done
  [ "$saved" -ge 2 ]
  [ "$(jq '[.[] | select(.type=="keychain")] | length' "$(agsec_install_manifest)")" = "$saved" ]
  [ ! -e "$(_manifest_lock_dir)" ]
}

@test "a manifest append that cannot take the lock saves nothing, warns and leaves the holder's lock (Q2)" {
  _load_manifest
  local lock; lock="$(_manifest_lock_dir)"
  mkdir "$lock"; printf '%s\n' "$$" >"$lock/pid"
  # A live holder makes agsec_lock wait out its 10 s timeout; stand in for that wait with an instant one.
  agsec_lock() { mkdir "$1" 2>/dev/null; }
  run manifest_record_keychain svc-blocked
  [ "$status" -eq 1 ]
  [[ "$output" == *"this record was not saved"* ]] || return 1
  run jq 'length' "$(agsec_install_manifest)"
  [ "$output" = 0 ]
  [ -d "$lock" ]
}

@test "pathblock install then rollback strips only the block, preserving surrounding lines" {
  export AGENT_SECRETS_LIB="$REPO_ROOT/lib"
  # shellcheck source=/dev/null
  . "$REPO_ROOT/lib/common.sh"; . "$REPO_ROOT/lib/manifest.sh"
  manifest_init
  local rc="$AGENT_SECRETS_HOME/.zshrc"
  printf 'export EDITOR=vim\n' >"$rc"
  manifest_pathblock_install "$rc" "agent-secrets" 'export PATH="$HOME/bin:$PATH"'
  run grep -c 'HOME/bin' "$rc"; [ "$output" -ge 1 ]
  manifest_rollback >/dev/null
  run grep -c 'HOME/bin' "$rc"; [ "$output" -eq 0 ]
  run grep -c 'EDITOR=vim' "$rc"; [ "$output" -eq 1 ]   # surrounding line preserved
}

@test "uninstall --dry-run mutates nothing" {
  setup_store
  export AGENT_SECRETS_LIB="$REPO_ROOT/lib"
  . "$REPO_ROOT/lib/common.sh"
  # keep-vs-purge default is KEEP; dry-run should leave the store in place
  run bash "$REPO_ROOT/cmd/uninstall.sh" --dry-run
  [ "$status" -eq 0 ]
  [ -f "$AGENT_SECRETS_HOME/.config/secrets/secrets.env" ]
}

@test "non-interactive uninstall (stdin EOF) completes the rollback instead of aborting under set -e" {
  setup_store
  # stdin closed — an agent / cron / nohup context. Pre-fix: the bare `read` hit EOF, set -e aborted
  # the script BEFORE manifest_rollback, exit 1, TOTAL residue. Post-fix: fail-closed to KEEP + rollback.
  run bash "$REPO_ROOT/cmd/uninstall.sh" </dev/null
  [ "$status" -eq 0 ]
  [[ "$output" == *"uninstall complete"* ]] || return 1                   # rollback ran to completion
  [ -f "$AGENT_SECRETS_HOME/.config/secrets/secrets.env" ]    # KEEP default → the user's store survives
}

@test "uninstall keep-mode purges the colleague-share roster from the retained manifest (decision #6)" {
  setup_store
  printf 'x' | store_add MY_SHARED
  store_manifest_set_sharing MY_SHARED shared_with='sha256:deadbeef1234' shared_at='2026-07-11' direction='sent'
  run grep -c '^shared_with = ' "$(agsec_manifest_toml)"; [ "$output" -eq 1 ]   # present pre-uninstall
  printf 'N\n' | bash "$REPO_ROOT/cmd/uninstall.sh" >/dev/null 2>&1               # keep-mode (N = do not purge store)
  [ -f "$(agsec_manifest_toml)" ]                                                # manifest kept
  run grep -c '^shared_with = ' "$(agsec_manifest_toml)"; [ "$output" -eq 0 ]   # social graph purged
  run grep -c '^direction = ' "$(agsec_manifest_toml)"; [ "$output" -eq 0 ]
  run grep -c 'name = "MY_SHARED"' "$(agsec_manifest_toml)"; [ "$output" -eq 1 ] # credential row survives
}

@test "rollback DELETES a tool-created settings.json (no empty {} residue)" {
  export AGENT_SECRETS_LIB="$REPO_ROOT/lib"
  # shellcheck source=/dev/null
  . "$REPO_ROOT/lib/common.sh"; . "$REPO_ROOT/lib/manifest.sh"; manifest_init
  local sj="$AGENT_SECRETS_HOME/settings.json" bak="$AGENT_SECRETS_HOME/nobak"
  printf '{"apiKeyHelper":"x"}\n' >"$sj"          # the tool created + edited it (no pre-existing backup)
  manifest_record_edit "$sj" "$bak" apiKeyHelper created
  manifest_rollback >/dev/null
  [ ! -f "$sj" ]                                   # removed, not restored to {}
}

@test "rollback RESTORES a pre-existing settings.json to its pristine backup" {
  export AGENT_SECRETS_LIB="$REPO_ROOT/lib"
  # shellcheck source=/dev/null
  . "$REPO_ROOT/lib/common.sh"; . "$REPO_ROOT/lib/manifest.sh"; manifest_init
  local sj="$AGENT_SECRETS_HOME/settings.json" bak="$AGENT_SECRETS_HOME/pristine.bak"
  printf '{"user":"kept"}\n' >"$sj"; cp "$sj" "$bak"          # pristine backup captured pre-edit
  printf '{"user":"kept","apiKeyHelper":"x"}\n' >"$sj"        # tool's edit
  manifest_record_edit "$sj" "$bak" apiKeyHelper              # no created flag → restore
  manifest_rollback >/dev/null
  run cat "$sj"
  [[ "$output" == *kept* ]] || return 1                  # user's key preserved (jq pretty-prints '"user": "kept"')
  [[ "$output" != *"apiKeyHelper"* ]] || return 1        # tool's key removed
}

@test "rollback removes a tool-CREATED rc file left empty after stripping the PATH block" {
  export AGENT_SECRETS_LIB="$REPO_ROOT/lib"
  # shellcheck source=/dev/null
  . "$REPO_ROOT/lib/common.sh"; . "$REPO_ROOT/lib/manifest.sh"; manifest_init
  local rc="$AGENT_SECRETS_HOME/.zshenv-created"
  [ ! -f "$rc" ]                                              # absent → install must note created=1
  manifest_pathblock_install "$rc" "agent-secrets" 'export PATH="$HOME/bin:$PATH"'
  [ -f "$rc" ]
  manifest_rollback >/dev/null
  [ ! -f "$rc" ]                                              # orphan removed (only our block was in it)
}

# Under pipefail an early-exit blank check (grep -q) kills the printf writer with SIGPIPE once the content
# passes the pipe buffer (~64 KB), and the file reads as blank. 200 KB of user content makes that certain.
@test "rollback keeps a tool-CREATED rc file that now holds over 64 KB of the user's content" {
  _load_manifest
  local rc="$AGENT_SECRETS_HOME/.zshenv-created-big"
  manifest_pathblock_install "$rc" "agent-secrets" 'export PATH="$HOME/bin:$PATH"'
  { printf 'export EDITOR=vim\n'; head -c 200000 /dev/zero | tr '\0' x; printf '\n'; } >>"$rc"
  manifest_rollback >/dev/null
  [ -f "$rc" ]                                                # kept: it holds the user's content
  run grep -c 'EDITOR=vim' "$rc"; [ "$output" -eq 1 ]
  run grep -c 'HOME/bin' "$rc"; [ "$output" -eq 0 ]          # our block stripped
}

@test "rollback keeps a PRE-EXISTING rc file, stripping only our block" {
  export AGENT_SECRETS_LIB="$REPO_ROOT/lib"
  # shellcheck source=/dev/null
  . "$REPO_ROOT/lib/common.sh"; . "$REPO_ROOT/lib/manifest.sh"; manifest_init
  local rc="$AGENT_SECRETS_HOME/.zshenv-existing"
  printf 'export EDITOR=vim\n' >"$rc"                         # user content pre-exists → created=0
  manifest_pathblock_install "$rc" "agent-secrets" 'export PATH="$HOME/bin:$PATH"'
  manifest_rollback >/dev/null
  [ -f "$rc" ]                                                # kept
  run grep -c 'EDITOR=vim' "$rc"; [ "$output" -eq 1 ]        # user line preserved
  run grep -c 'HOME/bin' "$rc"; [ "$output" -eq 0 ]          # our block stripped
}

@test "rollback SURGICALLY removes only .apiKeyHelper, preserving keys the user added AFTER install" {
  export AGENT_SECRETS_LIB="$REPO_ROOT/lib"
  # shellcheck source=/dev/null
  . "$REPO_ROOT/lib/common.sh"; . "$REPO_ROOT/lib/manifest.sh"; manifest_init
  local sj="$AGENT_SECRETS_HOME/settings.json" bak="$AGENT_SECRETS_HOME/day0.bak"
  printf '{"model":"opus"}\n' >"$sj"; cp "$sj" "$bak"                 # install-day backup
  printf '{"model":"opus","apiKeyHelper":"x","hooks":{"Stop":"y"}}\n' >"$sj"   # tool edit + user's LATER hooks
  manifest_record_edit "$sj" "$bak" apiKeyHelper                      # pre-existing → surgical del by marker
  manifest_rollback >/dev/null
  run cat "$sj"
  [[ "$output" == *opus* ]] || return 1                                          # preserved (jq pretty-prints '"model": "opus"')
  [[ "$output" == *'"hooks"'* ]] || return 1                                     # user's POST-install addition preserved (not snapshot-reverted)
  [[ "$output" != *"apiKeyHelper"* ]] || return 1                                # only the tool's key removed
}

@test "rollback RESTORES a user's PRE-EXISTING apiKeyHelper value, not deletes it" {
  export AGENT_SECRETS_LIB="$REPO_ROOT/lib"
  # shellcheck source=/dev/null
  . "$REPO_ROOT/lib/common.sh"; . "$REPO_ROOT/lib/manifest.sh"; manifest_init
  local sj="$AGENT_SECRETS_HOME/settings.json" bak="$AGENT_SECRETS_HOME/day0.bak"
  printf '{"model":"opus","apiKeyHelper":"/Users/me/orig.sh"}\n' >"$sj"   # user HAD their OWN apiKeyHelper
  cp "$sj" "$bak"                                                          # install-day backup captures it
  printf '{"model":"opus","apiKeyHelper":"/tool/apiKeyHelper"}\n' >"$sj"   # tool overwrote it
  manifest_record_edit "$sj" "$bak" apiKeyHelper                          # pre-existing → RESTORE, not delete
  manifest_rollback >/dev/null
  run cat "$sj"
  [[ "$output" == *'/Users/me/orig.sh'* ]] || return 1                               # user's ORIGINAL value restored
  [[ "$output" != *'/tool/apiKeyHelper'* ]] || return 1                              # tool's value gone
  [[ "$output" == *'opus'* ]] || return 1                                            # other keys preserved (jq pretty-prints)
}

@test "rollback does NOT resurrect a stale backup value for a tool-CREATED file (deletes it)" {
  export AGENT_SECRETS_LIB="$REPO_ROOT/lib"
  # shellcheck source=/dev/null
  . "$REPO_ROOT/lib/common.sh"; . "$REPO_ROOT/lib/manifest.sh"; manifest_init
  local sj="$AGENT_SECRETS_HOME/settings.json" bak="$AGENT_SECRETS_HOME/stale.bak"
  printf '{"apiKeyHelper":"/stale/old.sh"}\n' >"$bak"          # stale cross-cycle backup with an old value
  printf '{"apiKeyHelper":"/tool/apiKeyHelper"}\n' >"$sj"      # tool CREATED the file this cycle
  manifest_record_edit "$sj" "$bak" apiKeyHelper created       # created=true
  manifest_rollback >/dev/null
  [ ! -f "$sj" ]                                               # deleted — NOT restored to /stale/old.sh
}

@test "rollback strip KEEPS everything when the end marker is corrupted (no delete-to-EOF)" {
  export AGENT_SECRETS_LIB="$REPO_ROOT/lib"
  # shellcheck source=/dev/null
  . "$REPO_ROOT/lib/common.sh"; . "$REPO_ROOT/lib/manifest.sh"; manifest_init
  local cm="$AGENT_SECRETS_HOME/CLAUDE.md"
  printf '# top user rules\n' >"$cm"
  manifest_pathblock_install "$cm" "agent-secrets" 'agent-secrets discovery block'
  printf '# BELOW the block — important user content\n' >>"$cm"
  sed -i.bak 's/^# <<< agent-secrets <<<$/# CORRUPTED-END/' "$cm"; rm -f "$cm.bak"   # user breaks the end marker
  manifest_rollback >/dev/null
  grep -q '# BELOW the block' "$cm"                                  # content below the block SURVIVES
  grep -q '# top user rules' "$cm"                                   # content above survives
}

# --- B5: partial rollback, receipts, argument loop, launchd, user-target backups ------------------

@test "a partial rollback says so, keeps the failed records, and exits 1" {
  setup_store
  . "$REPO_ROOT/lib/manifest.sh"; manifest_init
  local f="$AGENT_SECRETS_HOME/fake-artifact" u="$AGENT_SECRETS_HOME/bin/users-tool"
  echo hi >"$f"; manifest_record_file "$f"
  mkdir -p "$(dirname "$u")"; echo mine >"$u"
  manifest_record_edit "$u" "$AGENT_SECRETS_HOME/no-such.bak"    # non-marker edit whose backup is gone
  run bash "$REPO_ROOT/cmd/uninstall.sh" </dev/null
  [ "$status" -eq 1 ]
  [[ "$output" == *"1 failed"* ]] || return 1
  [[ "$output" == *"Re-run agent-secrets uninstall to retry the rest."* ]] || return 1
  [[ "$output" != *"uninstall complete"* ]] || return 1
  [ ! -e "$f" ]                                                  # the rest of the rollback still ran
  run jq length "$(agsec_install_manifest)"; [ "$output" -eq 1 ]
  run jq -r '.[0].type' "$(agsec_install_manifest)"; [ "$output" = edit ]
  [ -d "$(agsec_state_dir)" ]                                    # kept for the retry
  [ -f "$AGENT_SECRETS_HOME/.config/secrets/secrets.env" ]       # keep/purge still honoured (KEEP)
}

@test "the full-success path is unchanged" {
  setup_store
  . "$REPO_ROOT/lib/manifest.sh"; manifest_init
  local f="$AGENT_SECRETS_HOME/fake-artifact"; echo hi >"$f"; manifest_record_file "$f"
  run bash "$REPO_ROOT/cmd/uninstall.sh" </dev/null
  [ "$status" -eq 0 ]
  [[ "$output" == *"uninstall complete"* ]] || return 1
  [ ! -e "$f" ]
  [ ! -d "$(agsec_state_dir)" ]
}

@test "uninstall --dry-run --bogus exits 2 and changes nothing" {
  setup_store
  . "$REPO_ROOT/lib/manifest.sh"; manifest_init
  local f="$AGENT_SECRETS_HOME/fake-artifact"; echo hi >"$f"; manifest_record_file "$f"
  run --separate-stderr bash "$REPO_ROOT/cmd/uninstall.sh" --dry-run --bogus=VALUE </dev/null
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"Unknown option '--bogus' for uninstall."* ]] || return 1
  [[ "$stderr" != *VALUE* ]] || return 1                         # the value half is never echoed
  run --separate-stderr bash "$REPO_ROOT/cmd/uninstall.sh" surplus </dev/null
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"Unexpected argument for uninstall."* ]] || return 1
  run bash "$REPO_ROOT/cmd/uninstall.sh" --dry-run --dry-run </dev/null   # a repeated --dry-run is fine
  [ "$status" -eq 0 ]
  run env AGSEC_PARSE_ONLY=1 bash "$REPO_ROOT/cmd/uninstall.sh" </dev/null
  [ "$status" -eq 0 ]; [ -z "$output" ]                          # parse-only seam: stops before any work
  [ -f "$f" ]
  run jq length "$(agsec_install_manifest)"; [ "$output" -eq 1 ]
  [ -f "$AGENT_SECRETS_HOME/.config/secrets/secrets.env" ]
}

@test "rollback receipts go to stderr" {
  _load_manifest
  local f="$AGENT_SECRETS_HOME/fake-artifact" rc="$AGENT_SECRETS_HOME/.zshrc"
  echo hi >"$f"; manifest_record_file "$f"
  printf 'export EDITOR=vim\n' >"$rc"
  manifest_pathblock_install "$rc" "agent-secrets" 'export PATH="$HOME/bin:$PATH"'
  run --separate-stderr manifest_rollback --dry-run
  [ "$status" -eq 0 ]; [ -z "$output" ]
  [[ "$stderr" == *"(dry-run) rm: $f"* ]] || return 1
  run --separate-stderr manifest_rollback
  [ "$status" -eq 0 ]; [ -z "$output" ]
  [[ "$stderr" == *"removed: $f"* ]] || return 1
  [[ "$stderr" == *"stripped block: $rc"* ]] || return 1
}

@test "a launchd job that stays loaded counts as failed" {
  _load_manifest
  local plist="$AGENT_SECRETS_HOME/Library/LaunchAgents/com.example.smoke.plist"
  mkdir -p "$(dirname "$plist")"; : >"$plist"
  launchctl bootstrap "gui/$(id -u)" "$plist"
  manifest_record_launchd com.example.smoke "$plist"
  export AGSEC_MOCK_LAUNCHCTL_BOOTOUT_STUCK=1
  run --separate-stderr manifest_rollback
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"launchd job still loaded: com.example.smoke"* ]] || return 1
  [[ "$stderr" == *"1 failed"* ]] || return 1
  [[ "$stderr" != *"booted out"* ]] || return 1
  [ -f "$plist" ]
  run jq -r '.[0].type' "$(agsec_install_manifest)"; [ "$output" = launchd ]
  unset AGSEC_MOCK_LAUNCHCTL_BOOTOUT_STUCK                        # the retry: bootout now unloads it
  run --separate-stderr manifest_rollback
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"launchd booted out: com.example.smoke"* ]] || return 1
  [ ! -e "$plist" ]
  run cat "$(agsec_install_manifest)"; [ "$output" = "[]" ]
}

@test "pathblock install and strip never touch a user's own <rc>.new" {
  _load_manifest
  local rc="$AGENT_SECRETS_HOME/.zshenv"
  printf 'export EDITOR=vim\n' >"$rc"; printf 'MINE\n' >"$rc.new"
  manifest_pathblock_install "$rc" "agent-secrets" 'export PATH="$HOME/bin:$PATH"'
  manifest_rollback >/dev/null 2>&1
  [ "$(cat "$rc.new")" = MINE ]
  run compgen -G "$AGENT_SECRETS_HOME/..zshenv.*"; [ "$status" -ne 0 ]   # no temp sibling left behind
}

@test "a foreign symlink at a user target is backed up as a link and restored as a link" {
  _load_manifest
  local bd="$AGENT_SECRETS_HOME/bin" other="$AGENT_SECRETS_HOME/elsewhere/helper"
  mkdir -p "$bd" "$(dirname "$other")"; printf '#!/bin/sh\n' >"$other"
  ln -s "$other" "$bd/apiKeyHelper"
  manifest_backup_user_target "$bd/apiKeyHelper" wrapper-apiKeyHelper.bak
  local b; b="$(agsec_state_dir)/wrapper-apiKeyHelper.bak"
  [ -L "$b" ]; [ "$(readlink "$b")" = "$other" ]                 # the link itself, not a dereferenced copy
  ln -sfn "$REPO_ROOT/bin/apiKeyHelper" "$bd/apiKeyHelper"; manifest_record_file "$bd/apiKeyHelper"
  manifest_rollback >/dev/null 2>&1
  [ -L "$bd/apiKeyHelper" ]; [ "$(readlink "$bd/apiKeyHelper")" = "$other" ]
}

@test "a dangling symlink at a user target counts as foreign and comes back dangling" {
  _load_manifest
  local bd="$AGENT_SECRETS_HOME/bin" gone="$AGENT_SECRETS_HOME/gone/helper"
  mkdir -p "$bd"; ln -s "$gone" "$bd/apiKeyHelper"
  manifest_backup_user_target "$bd/apiKeyHelper" wrapper-apiKeyHelper.bak
  ln -sfn "$REPO_ROOT/bin/apiKeyHelper" "$bd/apiKeyHelper"; manifest_record_file "$bd/apiKeyHelper"
  run --separate-stderr manifest_rollback
  [ "$status" -eq 0 ]                                            # not "edit backup missing"
  [ -L "$bd/apiKeyHelper" ]; [ ! -e "$bd/apiKeyHelper" ]
  [ "$(readlink "$bd/apiKeyHelper")" = "$gone" ]
}

@test "our own link at a user target, reached by a non-canonical path, gets no backup" {
  _load_manifest
  local bd="$AGENT_SECRETS_HOME/bin"; mkdir -p "$bd"
  ln -s "$REPO_ROOT/bin/../bin/apiKeyHelper" "$bd/apiKeyHelper"
  manifest_backup_user_target "$bd/apiKeyHelper" wrapper-apiKeyHelper.bak
  [ ! -e "$(agsec_state_dir)/wrapper-apiKeyHelper.bak" ]
  [ ! -L "$(agsec_state_dir)/wrapper-apiKeyHelper.bak" ]
  run jq '[.[] | select(.type=="edit")] | length' "$(agsec_install_manifest)"; [ "$output" -eq 0 ]
}

@test "a changed user file refreshes the backup, keeps the old one timestamped, and uninstall restores the newer" {
  _load_manifest
  local bd="$AGENT_SECRETS_HOME/bin" b; mkdir -p "$bd"
  b="$(agsec_state_dir)/apiKeyHelper.preinstall.bak"
  printf 'v1\n' >"$bd/apiKeyHelper"
  manifest_backup_user_target "$bd/apiKeyHelper" apiKeyHelper.preinstall.bak "$REPO_ROOT/bin/apiKeyHelper"
  manifest_backup_user_target "$bd/apiKeyHelper" apiKeyHelper.preinstall.bak "$REPO_ROOT/bin/apiKeyHelper"
  run compgen -G "$b.*"; [ "$status" -ne 0 ]                     # identical re-run: nothing moved aside
  ln -sfn "$REPO_ROOT/bin/apiKeyHelper" "$bd/apiKeyHelper"; manifest_record_file "$bd/apiKeyHelper"
  rm -f "$bd/apiKeyHelper"; printf 'v2\n' >"$bd/apiKeyHelper"    # the user replaces our link with v2
  run --separate-stderr manifest_backup_user_target "$bd/apiKeyHelper" apiKeyHelper.preinstall.bak "$REPO_ROOT/bin/apiKeyHelper"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"kept the earlier backup"* ]] || return 1
  [ "$(cat "$b")" = v2 ]
  local olds; olds="$(compgen -G "$b.[0-9]*")"
  [ "$(printf '%s\n' "$olds" | wc -l | tr -d ' ')" -eq 1 ]
  [ "$(cat "$olds")" = v1 ]
  run jq '[.[] | select(.type=="edit")] | length' "$(agsec_install_manifest)"; [ "$output" -eq 1 ]
  ln -sfn "$REPO_ROOT/bin/apiKeyHelper" "$bd/apiKeyHelper"; manifest_record_file "$bd/apiKeyHelper"
  manifest_rollback >/dev/null 2>&1
  [ ! -L "$bd/apiKeyHelper" ]; [ "$(cat "$bd/apiKeyHelper")" = v2 ]
}

@test "uninstall keep/purge prompt across the mode matrix: only a terminal is asked; the store is kept" {
  setup_store
  local store="$AGENT_SECRETS_HOME/.config/secrets/secrets.env" mode q='Also delete your encrypted store'
  for mode in tty stdout-redirected noninteractive-tty ci-tty stdin-piped agent; do
    mm_run "$mode" -- bash "$REPO_ROOT/cmd/uninstall.sh"
    [ "$mm_status" -eq 0 ] || { echo "$mode: status $mm_status"; return 1; }
    [ -f "$store" ] || { echo "$mode: store removed"; return 1; }
    case "$mode" in
      tty)
        [[ "$mm_pty" == *"$q"* ]] || { echo "$mode: no prompt"; return 1; } ;;
      stdout-redirected)   # stdin and stderr are still the terminal, so the prompt (on stderr) is asked
        [[ "$mm_pty" == *"$q"* ]] || { echo "$mode: no prompt"; return 1; }
        [ -z "$mm_stdout" ] || { echo "$mode: stdout not empty"; return 1; } ;;
      noninteractive-tty|ci-tty)
        [[ "$mm_pty" != *"$q"* ]] || { echo "$mode: prompted"; return 1; }
        [[ "$mm_pty" == *"non-interactive — keeping"* ]] || { echo "$mode: no keep note"; return 1; } ;;
      *)
        [[ "$mm_stderr" != *"$q"* ]] || { echo "$mode: prompted"; return 1; }
        [[ "$mm_stderr" == *"non-interactive — keeping"* ]] || { echo "$mode: no keep note"; return 1; }
        [ -z "$mm_stdout" ] || { echo "$mode: stdout not empty"; return 1; } ;;
    esac
  done
  mm_run json-tty -- bash "$REPO_ROOT/cmd/uninstall.sh" --json   # uninstall has no --json: a usage error
  [ "$mm_status" -eq 2 ]
  [[ "$mm_pty" != *"$q"* ]] || return 1
  [ -f "$store" ]
}
