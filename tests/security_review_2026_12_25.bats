#!/usr/bin/env bats
# tests/security_review_2026_12_25.bats — regressions for the review of the combined fixes (findings CR-01 on,
# listed in docs/plans/combined-fixes-2026-12-25.md). Each test failed on the tree the review read. Every value
# is a placeholder; the proxy scenarios are in run_egress_lab.py and use loopback only.
load test_helper
load run_helper
load lifecycle_helper

relay() { need_lab; run lab relay "$REPO_ROOT/lib/egress-proxy.pl" "$1"; [ "$status" -eq 0 ] || { echo "$output"; return 1; }; }

@test "CR-01 a NUL in a host name cannot reach a host that no rule names" { relay nul_host; }
@test "CR-02 a plain-HTTP target that is neither a path nor a query is refused" { relay target; }
@test "CR-03 headers that name another host, or carry proxy credentials, do not reach the server" { relay hop_headers; }
@test "CR-04 a plain-HTTP body whose end is not certain is refused" { relay framing; }

@test "CR-05 a stored AGSEC_PIN_ name cannot replace the PATH or the proxy that run decided" {
  run_store; bound on
  mkdir "$T/other"; printf '#!/bin/sh\necho HIJACKED\n' >"$T/other/true"; chmod +x "$T/other/true"
  put AGSEC_PIN_PATH "$T/other"; put AGSEC_PIN_HTTPS_PROXY http://127.0.0.1:9; put AGSEC_PIN__PATH "$T/other"
  run rn --no-egress -- true
  [ "$status" -eq 0 ] && [[ "$output" != *HIJACKED* ]] || { echo "$output"; return 1; }
  run rn -- sh -c '[ "$HTTPS_PROXY" = "$AGENT_SECRETS_EGRESS_PROXY" ] && [ "$HTTPS_PROXY" != http://127.0.0.1:9 ]'
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

# --- backup -------------------------------------------------------------------------------------------
_backup_setup() { lc_machine_a; ( setup_store ); put GOOD_KEY placeholder-value; lc_remote; }

@test "CR-06 a global gitignore cannot leave the store out of a backup that says it was made" {
  _backup_setup
  printf '*.env\n*.pub\n' >"$BATS_TEST_TMPDIR/ignore"
  printf '[core]\n\texcludesFile = %s\n' "$BATS_TEST_TMPDIR/ignore" >"$BATS_TEST_TMPDIR/gitconfig"
  GIT_CONFIG_GLOBAL="$BATS_TEST_TMPDIR/gitconfig" run lc_bin backup --yes
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  lc_clone "$BATS_TEST_TMPDIR/clone"
  cmp "$BATS_TEST_TMPDIR/clone/secrets.env" "$CFG/secrets.env"
  [ -s "$BATS_TEST_TMPDIR/clone/recovery.pub" ]
}

@test "CR-07 a backup started from a git hook leaves that project and its remote alone" {
  _backup_setup
  local p="$BATS_TEST_TMPDIR/project"
  git init -q -b main "$p"; git init -q --bare "$BATS_TEST_TMPDIR/public.git"
  git -C "$p" remote add origin "$BATS_TEST_TMPDIR/public.git"
  echo code >"$p/code"; git -C "$p" add code
  git -C "$p" -c user.name=t -c user.email=t@example.invalid commit -qm one
  GIT_DIR="$p/.git" GIT_INDEX_FILE="$p/.git/index" run lc_bin backup --yes
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(git -C "$p" log --format=%s)" = one ] || { git -C "$p" log --stat; return 1; }
  [ -z "$(git -C "$p" status --porcelain)" ]
  [ -z "$(git --git-dir="$BATS_TEST_TMPDIR/public.git" for-each-ref)" ] || { echo "pushed to the project's remote"; return 1; }
  lc_clone "$BATS_TEST_TMPDIR/clone"
  cmp "$BATS_TEST_TMPDIR/clone/secrets.env" "$CFG/secrets.env"
}

# --- who shared with whom -------------------------------------------------------------------------------
# A manifest with nothing but sharing lines and one an editor reformatted: neither may reach the backup or stay
# after an uninstall that says the roster is gone.
_roster_rows() {
  printf '# caf\351\n[[credential]]\nname = "OTHER_KEY"\n  shared_with = "sha256:made-up"\nshared_at   = "2026-01-01"\n'
  printf 'direction="sent"\n"source" = '"'received:made-up'"'\nscope = "kept"\n'
}
_roster_gone() { ! LC_ALL=C grep -aE 'made-up|2026-01-01|direction' "$1" && LC_ALL=C grep -aq 'scope = "kept"' "$1" && LC_ALL=C grep -aq '^# caf' "$1"; }

@test "CR-08 a reformatted sharing row does not reach the backup, and does not survive an uninstall" {
  _backup_setup
  _roster_rows >>"$CFG/manifest.toml"
  LC_ALL=en_US.UTF-8 run lc_bin backup --yes
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  lc_clone "$BATS_TEST_TMPDIR/clone"
  _roster_gone "$BATS_TEST_TMPDIR/clone/manifest.toml"
  LC_ALL=en_US.UTF-8 run lc_bin uninstall </dev/null
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  _roster_gone "$CFG/manifest.toml"
}

@test "CR-08 a manifest that holds only sharing rows is not pushed as it is" {
  _backup_setup
  printf 'shared_with = "sha256:made-up"\ndirection = "sent"\n' >"$CFG/manifest.toml"
  run lc_bin backup --yes
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  lc_clone "$BATS_TEST_TMPDIR/clone"
  ! grep made-up "$BATS_TEST_TMPDIR/clone/manifest.toml"
}

@test "CR-08 an uninstall cleans the file a linked manifest.toml leads to, and keeps the link" {
  _backup_setup
  _roster_rows >>"$CFG/manifest.toml"
  mv "$CFG/manifest.toml" "$AGENT_SECRETS_HOME/real.toml"; ln -s ../../real.toml "$CFG/manifest.toml"
  run lc_bin uninstall </dev/null
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ -L "$CFG/manifest.toml" ]
  _roster_gone "$AGENT_SECRETS_HOME/real.toml"
}

@test "CR-08 an add keeps a linked manifest.toml linked" {
  _backup_setup
  mv "$CFG/manifest.toml" "$AGENT_SECRETS_HOME/real.toml"; ln -s ../../real.toml "$CFG/manifest.toml"
  put GOOD_KEY placeholder-two
  [ -L "$CFG/manifest.toml" ]
}

# --- uninstall ------------------------------------------------------------------------------------------
@test "CR-09 uninstall does not write the file from before the install over the user's newer one, or through a link" {
  lc_machine_a
  local b="$AGENT_SECRETS_HOME/bin" n
  mkdir -p "$b"
  for n in claude-agent cursor-agent; do echo "old $n" >"$b/$n"; done
  lc_setup
  [ -L "$b/claude-agent" ] && [ -L "$b/cursor-agent" ]
  rm "$b/claude-agent"; echo "new file" >"$b/claude-agent"
  echo "linked file" >"$AGENT_SECRETS_HOME/mine"; ln -sf "$AGENT_SECRETS_HOME/mine" "$b/cursor-agent"
  run lc_bin uninstall </dev/null
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(cat "$b/claude-agent")" = "new file" ]
  [ -L "$b/cursor-agent" ] && [ "$(cat "$AGENT_SECRETS_HOME/mine")" = "linked file" ]
  for n in claude-agent cursor-agent; do [ "$(cat "$b/$n.before-agent-secrets")" = "old $n" ] || return 1; done
}

@test "CR-10 an uninstall that keeps the encrypted store does not keep a plaintext copy an interrupted add left" {
  lc_machine_a; lc_setup
  printf 'GOOD_KEY=placeholder-value\n' | tee "$CFG/.agsec-add.abcdef" "$CFG/.agsec-add.abcdef.f" >"$CFG/.agsec-recv.abcdef"
  run lc_bin uninstall </dev/null
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ -s "$CFG/secrets.env" ]
  ! grep -rl placeholder-value "$CFG"
}

# --- run ------------------------------------------------------------------------------------------------
@test "CR-11 nothing that handles a value for add, list or apiKeyHelper may write a core file; a run child keeps its limit" {
  run_store
  [ "$(ulimit -H -c)" = unlimited ] || skip "the hard limit already forbids core files"
  mkdir "$T/shim"
  printf '#!/bin/bash\n[ "$1" != --config ] || ulimit -S -c >>"%s"\nexec "%s" "$@"\n' "$T/limits" "$(type -P sops)" >"$T/shim/sops"
  chmod +x "$T/shim/sops"
  ulimit -S -c unlimited
  export PATH="$T/shim:$PATH"
  put ANTHROPIC_API_KEY placeholder-value
  agsec list >/dev/null
  [ "$(bash "$REPO_ROOT/bin/apiKeyHelper")" = placeholder-value ]
  [ "$(sort -u "$T/limits")" = 0 ] || { cat "$T/limits"; return 1; }
  run rn --no-egress -- bash -c 'ulimit -S -c'
  [ "$output" = unlimited ]
}

@test "CR-12 a proxy that died is not signalled again at the end, when its number may be another process's" {
  need_lab
  # The proxy stand-in ends at once. PERL5OPT loads a module that records every signal the supervisor sends.
  printf 'package KillLog; BEGIN { *CORE::GLOBAL::kill = sub { my ($s, @p) = @_; open(my $f, ">>", $ENV{KILL_LOG}); print $f "$s @p\\n"; close $f; CORE::kill($s, @p) } } 1;\n' >"$BATS_TEST_TMPDIR/KillLog.pm"
  export KILL_LOG="$BATS_TEST_TMPDIR/kills"
  run agsec_bounded 30 /usr/bin/perl -e 'my $p = fork; if (!$p) { setpgrp(0, 0); exit 0 }
    open(my $f, ">", "$ENV{KILL_LOG}.proxy"); print $f $p; close $f;
    exec "/usr/bin/perl", "-I", $ARGV[0], "-MKillLog", $ARGV[1], $p, "sh", "-c", "sleep 1; echo end >>\"\$KILL_LOG\""' \
    "$BATS_TEST_TMPDIR" "$REPO_ROOT/lib/run-supervisor.pl"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx end "$KILL_LOG"
  ! awk 'e; /^end$/ { e = 1 }' "$KILL_LOG" | grep "TERM.*$(cat "$KILL_LOG.proxy")"
}

@test "CR-13 a proxy that takes seconds to start is waited for, not given up on" {
  run_store; bound on
  mkdir "$T/slow"
  printf 'package Slow; sleep 5 if $0 =~ /egress-proxy/; 1;\n' >"$T/slow/Slow.pm"
  PERL5LIB="$T/slow" PERL5OPT=-MSlow run rn -- printenv HTTPS_PROXY
  [ "$status" -eq 0 ] && [[ "$output" == *"http://127.0.0.1:"* && "$output" != *WITHOUT* ]] || { echo "$output"; return 1; }
}

# --- doctor ---------------------------------------------------------------------------------------------
@test "CR-14 doctor fails while other accounts can read a private key, linked or not" {
  run_store
  local cfg="$AGENT_SECRETS_HOME/.config/secrets"
  run agsec doctor
  [[ "$output" != *"private key readable"* ]] || { echo "$output"; return 1; }
  chmod 755 "$cfg"; chmod 644 "$cfg/age.key"
  run agsec doctor
  [ "$status" -eq 1 ] && [[ "$output" == *"private key readable"* ]] || { echo "$output"; return 1; }
  chmod 700 "$cfg"; mkdir -m 755 "$AGENT_SECRETS_HOME/dotfiles"
  mv "$cfg/age.key" "$AGENT_SECRETS_HOME/dotfiles/age.key"; ln -s ../../dotfiles/age.key "$cfg/age.key"
  run agsec doctor
  [ "$status" -eq 1 ] && [[ "$output" == *"private key readable"* ]] || { echo "$output"; return 1; }
  chmod 600 "$AGENT_SECRETS_HOME/dotfiles/age.key"
  run agsec doctor
  [[ "$output" != *"private key readable"* ]] || { echo "$output"; return 1; }
}

# --- messages -------------------------------------------------------------------------------------------
@test "CR-15 run does not repeat the value of a NAME=value word put where the program goes" {
  run_store
  run rn -- MY_KEY=made-up-value tool
  [ "$status" -eq 2 ] && [[ "$output" == *"Can't run"* && "$output" != *made-up* ]] || { echo "$output"; return 1; }
}

# --- the user's own hidden copies -----------------------------------------------------------------------
@test "CR-16 a restore, a rekey and a purge sweep their own temp files, not a .age.key.backup the user made" {
  lc_machine_a; lc_setup_classical
  local f
  _copies() { for f in .age.key.backup .age.key.aB3dE9; do cp "$CFG/age.key" "$CFG/$f"; done; }
  _copies
  lc_bin setup --restore <"$CFG/age.key" >/dev/null 2>&1
  [ -s "$CFG/.age.key.backup" ] || { echo "restore deleted the user's copy"; return 1; }
  [ ! -e "$CFG/.age.key.aB3dE9" ]
  rm -f "$CFG/recovery.key"; _copies
  run lc_rekey
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ -s "$CFG/.age.key.backup" ] || { echo "rekey deleted the user's copy"; return 1; }
  [ ! -e "$CFG/.age.key.aB3dE9" ]
  _copies
  lc_uninstall_tty y
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ -s "$CFG/.age.key.backup" ] && [[ "$output" == *".age.key.backup"* ]] || { echo "purge: $output"; return 1; }
  [ ! -e "$CFG/.age.key.aB3dE9" ] && [ ! -e "$CFG/age.key" ]
}
