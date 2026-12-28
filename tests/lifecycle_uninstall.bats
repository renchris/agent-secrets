#!/usr/bin/env bats
# tests/lifecycle_uninstall.bats — the end of a store's life, and a store the previous releases left behind.
# Made-up values, mock Keychain and gh.
bats_require_minimum_version 1.5.0
load test_helper
load lifecycle_helper

_no_dangling() {  # DIR
  local f
  for f in "$1"/*; do
    if [ -L "$f" ] && [ ! -e "$f" ]; then echo "dangling: $f -> $(readlink "$f")"; return 1; fi
  done
}

@test "uninstall: keeping the store leaves everything the user made and no broken wrapper, and a new setup reads the store" {
  lc_machine_a; lc_make_values
  mkdir -p "$LC_A/bin" "$LC_A/.claude"
  echo 'my own tool' >"$LC_A/bin/mytool"
  echo 'my own claude-agent' >"$LC_A/bin/claude-agent"
  printf '{"model":"opus"}\n' >"$LC_A/.claude/settings.json"
  lc_setup; lc_add_values
  printf '%s' "$LC_MARK-api" | lc_bin add ANTHROPIC_API_KEY >/dev/null 2>&1
  jq -e .apiKeyHelper "$LC_A/.claude/settings.json" >/dev/null       # the tool did edit it
  echo 'my notes' >"$CFG/notes.txt"
  jq '.theme="dark"' "$LC_A/.claude/settings.json" >"$BATS_TEST_TMPDIR/s" && cp "$BATS_TEST_TMPDIR/s" "$LC_A/.claude/settings.json"
  cp "$CFG/secrets.env" "$BATS_TEST_TMPDIR/before"
  run lc_bin uninstall </dev/null
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(cat "$LC_A/bin/mytool")" = 'my own tool' ]
  [ "$(cat "$LC_A/bin/claude-agent")" = 'my own claude-agent' ]
  [ "$(ls "$LC_A/bin")" = "$(printf 'claude-agent\nmytool')" ]
  _no_dangling "$LC_A/bin" || return 1
  [ "$(jq -cS . "$LC_A/.claude/settings.json")" = '{"model":"opus","theme":"dark"}' ]
  [ "$(cat "$CFG/notes.txt")" = 'my notes' ]
  cmp -s "$BATS_TEST_TMPDIR/before" "$CFG/secrets.env"
  # The kept store is still the user's: setup mints nothing over it.
  run lc_bin setup --headless --no-discovery </dev/null
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  lc_values_intact "after uninstall and a new setup" || return 1
}

@test "uninstall: answering y on a terminal removes the store, both keys and the Keychain item; the pushed backup still opens with the saved key" {
  lc_machine_a; lc_remote; lc_setup
  printf '%s' "$LC_MARK-1" | lc_bin add FIRST >/dev/null 2>&1
  lc_bin backup --repo me/store --yes >/dev/null 2>&1
  cp "$CFG/recovery.key" "$BATS_TEST_TMPDIR/saved.key"; rm "$CFG/recovery.key"      # the human saved it off this Mac
  lc_uninstall_tty y
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ ! -e "$CFG" ]
  ! security find-generic-password -s agent-age-key -w >/dev/null 2>&1 || return 1
  [ -z "$(LC_ALL=C grep -rl 'AGE-SECRET-KEY-' "$LC_A" 2>/dev/null || true)" ]
  lc_machine_b; lc_clone "$BATS_TEST_TMPDIR/clone"
  lc_on "$LC_B"; mkdir -p "$CFG"; cp "$BATS_TEST_TMPDIR/clone/secrets.env" "$CFG/secrets.env"
  run lc_bin setup --restore <"$BATS_TEST_TMPDIR/saved.key"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(lc_value FIRST)" = "$LC_MARK-1" ]
}

# What v0.1.4 left on disk where it differs from today: install-manifest `file` records with no `link`, and
# a store lock with a pid and no start time (here from a command that was killed).
_as_v014() {
  local mf="$AGENT_SECRETS_HOME/.local/state/agent-secrets/install-manifest.json"
  jq -e 'any(.[]; has("link"))' "$mf" >/dev/null || { echo "fixture: no link field to remove"; return 1; }
  # The recorded sha is of the OLD release's wrapper: an upgrade changed the bytes the link leads to.
  jq 'map(if has("link") then del(.link) | .sha256 = "0" * 64 else . end)' "$mf" >"$mf.t" && mv "$mf.t" "$mf"
  mkdir "$CFG/.store.lock"
  local dead; dead="$(bash -c 'echo $$')"; printf '%s\n' "$dead" >"$CFG/.store.lock/pid"
}
# v0.1.3 and earlier: classical keys, and sops's default suffix rule, which left a NAME ending in
# _unencrypted in clear inside the store.
_as_v013_store() {
  { sed 's/^/V_JSON=/' "$LC_VALS/V_JSON"; printf '\n'
    printf 'AWS_BACKUP_ACCESS_KEY_ID=decoy\nOLD_unencrypted=%s-old\n' "$LC_MARK"; } >"$BATS_TEST_TMPDIR/plain.env"
  sops --config /dev/null -e --input-type dotenv --output-type dotenv \
    --age "$(cat "$CFG/age.pub"),$(cat "$CFG/recovery.pub")" "$BATS_TEST_TMPDIR/plain.env" >"$CFG/secrets.env"
  rm "$BATS_TEST_TMPDIR/plain.env"
  grep -q "^OLD_unencrypted=$LC_MARK-old" "$CFG/secrets.env" || { echo "fixture: not the old layout"; return 1; }
}

@test "upgrade: a v0.1.4 layout keeps working through add, setup, backup and uninstall" {
  lc_machine_a; lc_remote; lc_make_values
  lc_setup; lc_add_values
  _as_v014 || return 1
  printf '%s' "$LC_MARK-new" | lc_bin add NEW >/dev/null 2>&1
  lc_values_intact "add on the old layout" || return 1
  run lc_bin setup --headless --no-discovery </dev/null
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  lc_values_intact "setup on the old layout" || return 1
  [ "$(lc_value NEW)" = "$LC_MARK-new" ]
  run lc_bin backup --repo me/store --yes; [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  _as_v014 || return 1                       # uninstall straight on the old records too
  run lc_bin uninstall </dev/null
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ ! -e "$LC_A/bin" ] || { ls -l "$LC_A/bin"; return 1; }
  lc_values_intact "kept store" || return 1
}

@test "upgrade: a v0.1.3 store with a plaintext entry is read, healed by the next add, then rekeyed, backed up and restored" {
  lc_machine_a; lc_machine_b; lc_remote; lc_make_values
  find "$LC_VALS" -type f ! -name V_JSON -exec rm -f {} +
  lc_setup_classical
  _as_v013_store || return 1
  lc_values_intact "old store read" || return 1
  [ "$(lc_value OLD_unencrypted)" = "$LC_MARK-old" ]
  run lc_bin backup --repo me/store --yes                    # never push the plaintext entry
  [ "$status" -ne 0 ]
  lc_clone "$BATS_TEST_TMPDIR/clone" || true
  [ -z "$(LC_ALL=C grep -rl "$LC_MARK" "$BATS_TEST_TMPDIR/clone" 2>/dev/null || true)" ]
  printf '%s' "$LC_MARK-new" | lc_bin add NEW >/dev/null 2>&1
  ! grep -q "$LC_MARK" "$CFG/secrets.env" || { echo "still in clear after an add"; return 1; }
  run lc_rekey; [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  run lc_bin backup --repo me/store --yes; [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  lc_clone "$BATS_TEST_TMPDIR/clone"
  lc_on "$LC_B"; mkdir -p "$CFG"; cp "$BATS_TEST_TMPDIR/clone/secrets.env" "$CFG/secrets.env"
  run lc_bin setup --restore <"$BATS_TEST_TMPDIR/new-recovery.key"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  lc_values_intact "restored" || return 1
  [ "$(lc_value OLD_unencrypted)" = "$LC_MARK-old" ]
  [ "$(lc_value NEW)" = "$LC_MARK-new" ]
}

# --- findings of the 2026-12-22 lifecycle test pass, each fixed: these pin the fixes -----------------------

@test "LC-03: purging the only keys that open a pushed backup must say so first" {
  lc_machine_a; lc_remote; lc_setup
  printf '%s' "$LC_MARK-1" | lc_bin add FIRST >/dev/null 2>&1
  lc_bin backup --repo me/store --yes >/dev/null 2>&1
  [ -s "$CFG/recovery.key" ]                                 # never saved off this Mac
  lc_uninstall_tty y
  # Both facts come before the question, while the user can still answer N.
  local asked="${output%%"N = keep]"*}"
  [ "$asked" != "$output" ]
  [[ "$asked" == *"recovery key is still on this Mac"* ]] || { echo "$output"; return 1; }
  [[ "$asked" == *"backup at me/store"* ]] || { echo "$output"; return 1; }
}

@test "uninstall: with the recovery key saved and no backup, the purge question carries no warning" {
  lc_machine_a; lc_setup; rm "$CFG/recovery.key"
  lc_uninstall_tty n
  [[ "$output" != *"recovery key is still on this Mac"* && "$output" != *"your backup at"* ]] || { echo "$output"; return 1; }
  [ -s "$CFG/age.key" ]
}

@test "LC-05: uninstall must keep an apiKeyHelper and a cleanupPeriodDays the user set after install" {
  local layout sj mf
  LC_B="$AGENT_SECRETS_HOME"
  for layout in now before-value; do
    AGENT_SECRETS_HOME="$(mktemp -d "$BATS_TEST_TMPDIR/home.XXXXXX")"; export AGENT_SECRETS_HOME
    lc_machine_a; lc_setup
    printf '%s' "$LC_MARK-1" | lc_bin add ANTHROPIC_API_KEY >/dev/null 2>&1
    sj="$LC_A/.claude/settings.json"; mf="$LC_A/.local/state/agent-secrets/install-manifest.json"
    [ "$(jq '[.[] | select(.type == "edit" and has("value"))] | length' "$mf")" -eq 2 ]
    if [ "$layout" = before-value ]; then jq 'map(del(.value))' "$mf" >"$mf.t"; mv "$mf.t" "$mf"; fi
    jq '.apiKeyHelper="/opt/mine/helper" | .cleanupPeriodDays=30' "$sj" >"$BATS_TEST_TMPDIR/s" && cp "$BATS_TEST_TMPDIR/s" "$sj"
    run lc_bin uninstall --dry-run
    [[ "$output" == *"keep key .apiKeyHelper"* ]] || { echo "$layout: $output"; return 1; }
    run lc_bin uninstall </dev/null
    [ "$status" -eq 0 ] || { echo "$layout: $output"; return 1; }
    [ "$(jq -cS . "$sj")" = '{"apiKeyHelper":"/opt/mine/helper","cleanupPeriodDays":30}' ] || { echo "$layout"; cat "$sj"; return 1; }
  done
}

@test "LC-05: an apiKeyHelper the user changed since install wins over the one from before it; the tool's own is reverted to that" {
  lc_machine_a; mkdir -p "$LC_A/.claude"; local sj="$LC_A/.claude/settings.json"
  printf '{"apiKeyHelper":"/old/helper"}\n' >"$sj"
  lc_setup
  printf '%s' "$LC_MARK-1" | lc_bin add ANTHROPIC_API_KEY >/dev/null 2>&1
  [ "$(jq -r .apiKeyHelper "$sj")" = "$LC_A/bin/apiKeyHelper" ]
  cp -R "$LC_A/." "$BATS_TEST_TMPDIR/copy"
  lc_bin uninstall </dev/null >/dev/null 2>&1
  [ "$(jq -r .apiKeyHelper "$sj")" = /old/helper ]
  rm -rf "$LC_A"; mkdir "$LC_A"; cp -R "$BATS_TEST_TMPDIR/copy/." "$LC_A"     # the same install, once more
  printf '{"apiKeyHelper":"/new/helper"}\n' >"$sj"
  lc_bin uninstall </dev/null >/dev/null 2>&1
  [ "$(jq -r .apiKeyHelper "$sj")" = /new/helper ]
}

@test "LC-06: uninstall must revert a symlinked settings.json through the link, not replace the link" {
  lc_machine_a; mkdir -p "$LC_A/dotfiles" "$LC_A/.claude"
  printf '{"model":"opus"}\n' >"$LC_A/dotfiles/settings.json"
  ln -s "$LC_A/dotfiles/settings.json" "$LC_A/.claude/settings.json"
  lc_setup
  printf '%s' "$LC_MARK-1" | lc_bin add ANTHROPIC_API_KEY >/dev/null 2>&1
  lc_bin uninstall </dev/null >/dev/null 2>&1
  [ -L "$LC_A/.claude/settings.json" ]
  [ "$(jq -cS . "$LC_A/dotfiles/settings.json")" = '{"model":"opus"}' ]
}

@test "LC-06: a settings.json the tool created through a dangling link loses its keys, and the link stays" {
  lc_machine_a; mkdir -p "$LC_A/dotfiles" "$LC_A/.claude"
  ln -s "$LC_A/dotfiles/settings.json" "$LC_A/.claude/settings.json"
  lc_setup
  printf '%s' "$LC_MARK-1" | lc_bin add ANTHROPIC_API_KEY >/dev/null 2>&1
  jq -e .apiKeyHelper "$LC_A/dotfiles/settings.json" >/dev/null
  lc_bin uninstall </dev/null >/dev/null 2>&1
  [ -L "$LC_A/.claude/settings.json" ]
  [ "$(jq -cS . "$LC_A/dotfiles/settings.json")" = '{}' ]
}

@test "LC-07: a purge must not leave the private key behind a symlinked age.key and report the store purged" {
  lc_machine_a; lc_setup; rm "$CFG/recovery.key"
  mkdir "$LC_A/dotfiles"; mv "$CFG/age.key" "$LC_A/dotfiles/age.key"; ln -s "$LC_A/dotfiles/age.key" "$CFG/age.key"
  lc_uninstall_tty y
  [ "$status" -eq 0 ]
  [ -s "$LC_A/dotfiles/age.key" ]                            # outside the folder the user agreed to purge
  [[ "$output" == *"NOT deleted, only the link to it was: age.key -> "*"/dotfiles/age.key"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"store purged, except the linked files"* ]] || { echo "$output"; return 1; }
  [ ! -e "$CFG" ]
}

@test "a purge deletes the keys and the store when the config folder itself is a link (SH-06)" {
  lc_machine_a
  local real="$LC_A/synced/secrets"
  mkdir -p "$real" "${CFG%/*}"; chmod 700 "$real"; ln -s "$real" "$CFG"
  lc_setup
  [ -s "$real/age.key" ]
  [ -s "$real/recovery.key" ]
  [ -s "$real/secrets.env" ]
  lc_uninstall_tty y
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"store purged"* ]] || { echo "$output"; return 1; }
  [ -z "$(ls -A "$real")" ] || { ls -A "$real"; return 1; }
}

@test "LC-08: a purge must not delete a file the user put in the config folder without naming it" {
  lc_machine_a; mkdir -p "$CFG"; echo 'mine, from before the install' >"$CFG/other-tool.conf"
  lc_setup
  mkdir "$CFG/.mine"; echo x >"$CFG/.mine/f"
  # Everything the tool can leave there, interrupted commands included.
  mkdir "$CFG/.rekey" "$CFG/.rekey.gone.1" "$CFG/.store.lock"; echo 1 >"$CFG/.store.lock/pid"
  local f
  for f in .agsec-add.abcdef .agsec-add.abcdef.f .agsec-recv.abcdef .agsec.abcdef .restore.abcdef .restore-pending \
    .secrets.env.abcdef .age.key.abcdef age.key.legacy .age.key.legacy.abcdef recovery.key.unused recovery.key.unused.20260101000000 \
    former-primary.pub backup-repo; do echo x >"$CFG/$f"; done
  lc_uninstall_tty y
  [ "$status" -eq 0 ]
  [ "$(cat "$CFG/other-tool.conf")" = 'mine, from before the install' ]
  [ "$(cat "$CFG/.mine/f")" = x ]
  [ "$(ls -A "$CFG")" = "$(printf '.mine\nother-tool.conf')" ] || { ls -A "$CFG"; return 1; }
  [[ "$output" == *"not files agent-secrets made: other-tool.conf .mine"* ]] || { echo "$output"; return 1; }
}

@test "a purge keeps the allowlist the user wrote and names it" {
  lc_machine_a; lc_setup
  printf 'api.example.invalid\n' >"$CFG/egress.allow"
  lc_uninstall_tty y
  [ "$status" -eq 0 ]
  [ "$(cat "$CFG/egress.allow")" = api.example.invalid ]
  [ "$(ls -A "$CFG")" = egress.allow ] || { ls -A "$CFG"; return 1; }
  [[ "$output" == *"not files agent-secrets made: egress.allow"* ]] || { echo "$output"; return 1; }
}

@test "uninstall leaves a settings.json it cannot read as JSON alone and says so" {
  lc_machine_a; lc_setup
  local sj="$LC_A/.claude/settings.json" how
  for how in created existing; do
    rm -rf "$LC_A/.claude"; mkdir "$LC_A/.claude"
    [ "$how" = created ] || echo '{"model":"before"}' >"$sj"
    [ "$how" = existing ] || rmdir "$LC_A/.claude"
    lc_setup; printf made-up-value | lc_bin add ANTHROPIC_API_KEY >/dev/null 2>&1
    grep -q apiKeyHelper "$sj"
    { echo '// my own notes'; cat "$sj"; } >"$sj.new"; mv "$sj.new" "$sj"; cp "$sj" "$BATS_TEST_TMPDIR/mine"
    run lc_bin uninstall </dev/null
    [ "$status" -eq 1 ] || { echo "$how: exit $status: $output"; return 1; }
    cmp "$sj" "$BATS_TEST_TMPDIR/mine" || { echo "$how: the file was changed or removed"; return 1; }
    [[ "$output" == *"settings.json"*"not valid JSON"* ]] || { echo "$how: $output"; return 1; }
  done
}

@test "LC-09: uninstall must not leave wrappers on PATH that point into the tool folder it just removed" {
  lc_machine_a
  # The released copy sets up first, then the same user runs setup from a checkout.
  local inst="$LC_A/.agent-secrets"; mkdir -p "$inst"
  cp -R "$REPO_ROOT/bin" "$REPO_ROOT/lib" "$REPO_ROOT/cmd" "$REPO_ROOT/VERSION" "$inst/"
  ( export AGENT_SECRETS_LIB="$inst/lib"
    # shellcheck source=/dev/null
    . "$inst/lib/common.sh"; . "$inst/lib/manifest.sh"; manifest_init; manifest_record_file "$inst" ) >/dev/null
  bash "$inst/bin/agent-secrets" setup --headless --no-discovery </dev/null >/dev/null 2>&1
  # The user's own link, there before either install, must still come back.
  rm "$LC_A/bin/cursor-agent"; mkdir "$LC_A/mine"; echo x >"$LC_A/mine/cursor"; ln -s "$LC_A/mine/cursor" "$LC_A/bin/cursor-agent"
  lc_setup
  # setup links to its real folder, and a Mac's TMPDIR is reached through the link /var.
  local bak want; bak="$(readlink "$LC_A/.local/state/agent-secrets/wrapper-claude-agent.bak")"
  want="$(cd -P "$inst/bin" && pwd -P)/claude-agent"
  [ "$bak" = "$want" ] || { echo "backup leads to: $bak, not: $want"; return 1; }
  run lc_bin uninstall --dry-run
  [[ "$output" == *"(dry-run) not restored: $LC_A/bin/claude-agent"* ]] || { echo "$output"; return 1; }
  run lc_bin uninstall </dev/null
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ ! -e "$inst" ]
  [ "$(ls "$LC_A/bin")" = cursor-agent ] || { ls -l "$LC_A/bin"; return 1; }
  [ "$(readlink "$LC_A/bin/cursor-agent")" = "$LC_A/mine/cursor" ]
}
