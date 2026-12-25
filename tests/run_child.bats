#!/usr/bin/env bats
# tests/run_child.bats — what the child of `run` and the wrappers gets and gives back: its environment, its
# stdin, stdout and terminal, signals and exit codes. Most tests run twice, because run has two paths:
# without an allowlist it becomes the child (exec); with one it stays alive beside it to stop the proxy.
# shellcheck disable=SC2016  # single-quoted scripts are expanded by the child
load test_helper
load run_helper

# --- the environment ----------------------------------------------------------------------------------

@test "the child gets every stored secret exactly, the store wins over the caller, and nothing extra appears" {
  run_store
  put MADE_UP_ONE 'made-up "one" $HOME'
  put MADE_UP_TWO 'made-up-two=='
  cat >"$T/dump" <<'PL'
open my $f, ">", $ARGV[0] or die; print $f "$_=$ENV{$_}\n" for sort keys %ENV; close $f;
PL
  export MADE_UP_ONE=from-the-caller MADE_UP_CALLER=kept
  local mode extra names; names="$(agsec list --json | jq -r '.[].name' | paste -s -d '|' -)"
  for mode in off on; do
    bound "$mode"
    /usr/bin/perl "$T/dump" "$T/without"
    rn -- /usr/bin/perl "$T/dump" "$T/with" 2>/dev/null
    grep -qxF 'MADE_UP_ONE=made-up "one" $HOME' "$T/with"
    grep -qxF 'MADE_UP_TWO=made-up-two==' "$T/with"
    grep -qxF 'MADE_UP_CALLER=kept' "$T/with"
    # Names that are new or changed, minus the store's own, the shell's, and the ones run documents. The
    # SOPS_AGE_KEY pair is a known finding (SR-2, security review of 2026-12-22); the SOPS_DISABLE switch
    # holds no secret.
    extra="$(comm -13 <(sort "$T/without") <(sort "$T/with") | sed 's/=.*//' \
      | grep -vxE "$names|_|SHLVL|PWD|OLDPWD|AGENT_SECRETS_(ROOT|LIB|CMD)|SOPS_AGE_KEY_(CMD|FILE)|SOPS_DISABLE_VERSION_CHECK" || true)"
    [ "$mode" = off ] || extra="$(grep -vxE '(HTTPS|HTTP|ALL|NO)_PROXY|(https|http|all|no)_proxy|AGENT_SECRETS_EGRESS_PROXY' <<<"$extra" || true)"
    [ -z "$extra" ] || { echo "bound $mode: unexpected in the child: $extra"; return 1; }
  done
}

@test "a store that cannot be decrypted never starts the child" {
  run_store
  local store="$AGENT_SECRETS_HOME/.config/secrets/secrets.env"
  sed 's/ENC\[AES256_GCM,data:./ENC[AES256_GCM,data:!/' "$store" >"$T/s"; cat "$T/s" >"$store"
  local mode
  for mode in off on; do
    bound "$mode"
    run rn -- touch "$T/started"
    [ "$status" -ne 0 ]; [ "$status" -ne 124 ]
    [ ! -e "$T/started" ] || { echo "bound $mode: the child ran without its secrets"; return 1; }
  done
  until_ok 10 no_proxies
}

# --- exit codes and signals ---------------------------------------------------------------------------

@test "exit codes and deaths by signal reach the caller" {
  run_store
  local mode c
  for mode in off on; do
    bound "$mode"
    for c in 0 1 126 255; do
      run rn -- sh -c "exit $c"
      [ "$status" -eq "$c" ] || { echo "bound $mode: exit $c came back as $status"; return 1; }
    done
    for c in 6 9 15; do
      run rn -- sh -c 'kill -"$1" $$; sleep 5' sh "$c"
      [ "$status" -eq $((128 + c)) ] || { echo "bound $mode: signal $c came back as $status"; return 1; }
    done
  done
  until_ok 10 no_proxies
}

# A child that records SIG and exits 7 a moment later, as a server that shuts down cleanly does.
catcher() {  # SIG
  printf '#!/bin/sh\ntrap "echo %s >>%s/caught; sleep 0.3; exit 7" %s\n: >%s/ready\nwhile :; do sleep 0.1; done\n' "$1" "$T" "$1" "$T" >"$T/catcher"
  chmod +x "$T/catcher"
}

@test "TERM and HUP sent to run reach the child, which exits in its own time with its own code" {
  run_store
  local mode s
  for mode in off on; do
    bound "$mode"
    for s in TERM HUP; do
      rm -f "$T/ready" "$T/caught"; catcher "$s"
      start "${RUN[@]}" "$T/catcher"; until_ok 30 test -f "$T/ready"
      kill -s "$s" "$BG"; finish "$BG" 20
      [ "$RC" -eq 7 ] || { echo "bound $mode, $s: exit $RC"; return 1; }
      [ "$(cat "$T/caught")" = "$s" ]
    done
  done
  until_ok 10 no_proxies
}

@test "a bounded child that ignores TERM is killed after 10 seconds, not before" {
  run_store; bound on
  start "${RUN[@]}" sh -c 'trap "" TERM; echo $$ >"$0/pid"; : >"$0/ready"; while :; do sleep 0.2; done' "$T"
  until_ok 30 test -f "$T/ready"
  cp "$T/pid" "$T/kill-me"
  kill -TERM "$BG"; sleep 6
  kill -0 "$(cat "$T/pid")"                       # still has its grace period
  finish "$BG" 20
  [ "$RC" -eq 137 ]
  until_ok 5 gone "$(cat "$T/pid")"; until_ok 10 no_proxies
}

@test "a child that leaves a daemon behind: run returns at once, and the daemon has no way out" {
  run_store; fetcher; serve up; bound on
  cat >"$T/daemonize" <<'SH'
#!/bin/sh
( until [ -f "$1/go" ]; do sleep 0.05; done; "$1/fetch" "$2" >"$1/tmp"; mv "$1/tmp" "$1/late" ) >/dev/null 2>&1 &
echo $! >"$1/kill-me"
exit 3
SH
  chmod +x "$T/daemonize"
  start "${RUN[@]}" "$T/daemonize" "$T" "http://127.0.0.1:$PORT/"
  finish "$BG" 20; [ "$RC" -eq 3 ]
  until_ok 10 no_proxies
  kill -0 "$(cat "$T/kill-me")"
  : >"$T/go"; until_ok 20 test -f "$T/late"
  [[ "$(cat "$T/late")" == ERR* ]] || { cat "$T/late"; return 1; }
  [ ! -e "$T/hits" ]
}

# --- stdin, stdout and the terminal -------------------------------------------------------------------

@test "a megabyte of binary goes through stdin and stdout unchanged, and run adds nothing to stdout" {
  run_store
  head -c 1048576 /dev/urandom >"$T/in"
  local mode
  for mode in off on; do
    bound "$mode"
    rn -- cat <"$T/in" >"$T/out" 2>"$T/err"
    cmp "$T/in" "$T/out"
    rn -- sh -c 'echo to-stderr >&2' >"$T/out" 2>"$T/err"
    [ ! -s "$T/out" ]; grep -qx to-stderr "$T/err"
    rn -- sh -c 'echo ran' <&- >"$T/out" 2>/dev/null     # a caller with stdin closed
    [ "$(cat "$T/out")" = ran ]
  done
}

@test "on a terminal the child reads keys, sees a terminal on all three, and gets its size and resizes" {
  run_store
  cat >"$T/tui" <<'SH'
#!/bin/sh
[ -t 0 ] && [ -t 1 ] && [ -t 2 ] && echo "size $(stty size)"
trap 'r=1' WINCH
echo ready; read -r key; echo "key:$key"
while [ -z "$r" ]; do sleep 0.1; done
echo "now $(stty size)"; exit 5
SH
  chmod +x "$T/tui"
  local mode
  for mode in off on; do
    bound "$mode"
    run lab tty "expect:size 37 111" expect:ready 'send:k1\n' expect:key:k1 size:41x99 "expect:now 41 99" -- "${RUN[@]}" "$T/tui"
    [ "$status" -eq 0 ] && [[ "$output" == *"now 41 99"*"EXIT 5" ]] || { echo "bound $mode: $output"; return 1; }
  done
}

@test "Ctrl-C reaches the child exactly once, and a child that survives it keeps running" {
  run_store
  cat >"$T/ints" <<'PL'
$| = 1; my $n = 0; $SIG{INT} = sub { $n++ };
print "ready\n"; select(undef, undef, undef, 0.1) until $n;
my $end = time + 2; select(undef, undef, undef, 0.1) while time < $end;
print "ints:$n\n"; exit 5;
PL
  local mode
  for mode in off on; do
    bound "$mode"
    run lab tty expect:ready 'send:\x03' -- "${RUN[@]}" /usr/bin/perl "$T/ints"
    [ "$status" -eq 0 ] && [[ "$output" == *"ints:1"*"EXIT 5" ]] || { echo "bound $mode: $output"; return 1; }
    run lab tty expect:ready 'send:\x03' -- "${RUN[@]}" sh -c 'echo ready; exec sleep 30'
    [[ "$output" == *"EXIT 130" ]] || { echo "bound $mode, default action: $output"; return 1; }
  done
  until_ok 10 no_proxies
}

@test "Ctrl-\\ reaches the child, by default ends it with 131, and leaves no proxy" {
  run_store
  local mode
  for mode in off on; do
    bound "$mode"
    run lab tty expect:ready 'send:\x1c' -- "${RUN[@]}" /usr/bin/perl -e '$|=1; $SIG{QUIT}=sub{$q=1}; print "ready\n";
      select(undef,undef,undef,0.1) until $q; sleep 1; exit 7'
    [[ "$output" == *"EXIT 7" ]] || { echo "bound $mode: $output"; return 1; }
    run lab tty expect:ready 'send:\x1c' -- "${RUN[@]}" sh -c 'echo ready; exec sleep 30'
    [[ "$output" == *"EXIT 131" ]] || { echo "bound $mode, default action: $output"; return 1; }
  done
  until_ok 10 no_proxies
}

@test "Ctrl-Z stops the job, fg continues it, and the proxy is still there" {
  run_store; fetcher; serve up
  cat >"$T/job" <<'SH'
#!/bin/sh
echo . >>"$1/ticks"; echo ready; until [ -f "$1/go" ]; do echo . >>"$1/ticks"; sleep 0.1; done
"$1/fetch" "$2"; exit 5
SH
  chmod +x "$T/job"
  local mode
  for mode in off on; do
    bound "$mode"; rm -f "$T/go"
    ( sleep 5; : >"$T/go" ) >/dev/null 2>&1 3>&- 4>&- &
    run lab tty expect:ready 'send:\x1a' stopped idle:"$T/ticks" fg -- "${RUN[@]}" "$T/job" "$T" "http://127.0.0.1:$PORT/"
    [ "$status" -eq 0 ] && [[ "$output" == *"[stopped][idle]"*from:up*"EXIT 5" ]] || { echo "bound $mode: $output"; return 1; }
  done
}

# --- where it runs ------------------------------------------------------------------------------------

@test "run works from a directory with spaces, from a deleted one, and from an install path with spaces" {
  run_store
  local mode d="$T/a dir  with 'odd' \$names" root="$T/install dir"
  mkdir -p "$root" "$T/links"; cp -R "$REPO_ROOT/bin" "$REPO_ROOT/cmd" "$REPO_ROOT/lib" "$REPO_ROOT/VERSION" "$root/"
  ln -s "$root/bin/agent-secrets" "$T/links/agent-secrets"
  for mode in off on; do
    bound "$mode"
    mkdir "$d"; printf '#!/bin/sh\npwd; echo "[$1]"\n' >"$d/tool here"; chmod +x "$d/tool here"
    cd "$d"
    run lab bound 40 bash "$T/links/agent-secrets" run -- "./tool here" "an arg"
    [ "$status" -eq 0 ] && [[ "$output" == *"with 'odd' \$names"*"[an arg]"* ]] || { echo "bound $mode: $output"; return 1; }
    [ "$mode" = off ] || [[ "$output" == *"egress allowlist active"* ]] || { echo "not bounded: $output"; return 1; }
    rm -rf "$d"
    run bash "$REPO_ROOT/bin/agent-secrets" run -- sh -c 'echo ran; exit 4'
    cd "$REPO_ROOT"
    [ "$status" -eq 4 ] && [[ "$output" == *ran* ]] || { echo "bound $mode, deleted directory: $output"; return 1; }
  done
}

# --- the wrappers -------------------------------------------------------------------------------------

@test "claude-agent and cursor-agent pass arguments, secrets and exit codes, bounded or not" {
  run_store
  put MADE_UP_KEY made-up-wrapped
  mkdir -p "$T/bin dir"
  printf '#!/bin/sh\nprintf "<%%s>" "$@"; echo "$MADE_UP_KEY:${HTTPS_PROXY:-direct}"; exit 6\n' >"$T/bin dir/claude"
  chmod +x "$T/bin dir/claude"; cp "$T/bin dir/claude" "$T/bin dir/Cursor"
  local mode w want
  for mode in off on; do
    bound "$mode"; want=direct; [ "$mode" = off ] || want=http://127.0.0.1:
    for w in claude-agent cursor-agent; do
      ln -sf "$REPO_ROOT/bin/$w" "$T/bin dir/$w"
      run env PATH="$T/bin dir:$PATH" CURSOR_BIN="$T/bin dir/Cursor" python3 "$REPO_ROOT/tests/run_egress_lab.py" bound 40 \
        "$T/bin dir/$w" --resume 'a b' ''
      [ "$status" -eq 6 ] && [[ "$output" == *"<--resume><a b><>made-up-wrapped:$want"* ]] || { echo "$w, bound $mode: $output"; return 1; }
    done
  done
  until_ok 10 no_proxies
}

@test "apiKeyHelper with no ANTHROPIC_API_KEY stored fails and prints nothing on stdout" {
  run_store
  put MADE_UP_KEY made-up-other
  local rc=0
  lab bound 40 bash "$REPO_ROOT/bin/apiKeyHelper" >"$T/out" 2>"$T/err" || rc=$?
  [ "$rc" -ne 0 ]; [ "$rc" -ne 124 ]
  [ ! -s "$T/out" ]
  [ "$(grep -c made-up-other "$T/err")" -eq 0 ]
}

# --- regressions for fixed findings (RE-nn) ------------------------------------------------------------

@test "RE-10 USR1 and USR2 sent to run reach the child" {
  run_store
  local mode s
  for mode in off on; do
    bound "$mode"
    for s in USR1 USR2; do
      rm -f "$T/ready" "$T/caught"; catcher "$s"
      start "${RUN[@]}" sh -c 'echo $$ >"$0/kill-me"; exec "$0/catcher"' "$T"; until_ok 30 test -f "$T/ready"
      kill -s "$s" "$BG"; finish "$BG" 20
      [ "$RC" -eq 7 ] || { echo "bound $mode, $s: run died with $RC and left the child running"; return 1; }
    done
  done
}

@test "RE-11 a child that reloads on HUP is not killed 10 seconds later" {
  run_store; bound on
  start "${RUN[@]}" sh -c 'trap ": >\"$0/reloaded\"" HUP; echo $$ >"$0/kill-me"; : >"$0/ready"; while :; do sleep 0.1; done' "$T"
  until_ok 30 test -f "$T/ready"
  kill -HUP "$BG"; until_ok 10 test -f "$T/reloaded"
  sleep 12
  kill -0 "$BG" 2>/dev/null || { echo "the child was killed after its reload"; return 1; }
  kill -TERM "$BG"; finish "$BG" 10
  [ "$RC" -eq 143 ]
}

@test "RE-12 a child that stops itself hands the terminal back, each time, and ends with its own code" {
  run_store
  local mode
  for mode in off on; do
    bound "$mode"
    run lab tty expect:ready stopped fg expect:again stopped fg -- "${RUN[@]}" sh -c 'echo ready; kill -STOP $$; echo again; kill -STOP $$; exit 5'
    [[ "$output" == *"ready"*"[stopped]"*"again"*"[stopped]"*"EXIT 5" ]] || { echo "bound $mode: $output"; return 1; }
  done
  until_ok 10 no_proxies
}

@test "RE-12 a bounded run stopped with its child is continued by CONT to run alone" {
  local st
  _stopped() { st="$(ps -o stat= -p "$1")"; [[ "$st" == T* ]]; }
  run_store; bound on
  start "${RUN[@]}" sh -c 'echo $$ >"$0/kill-me"; : >"$0/ready"; kill -STOP $$; exit 6' "$T"
  until_ok 30 test -f "$T/ready"; until_ok 10 _stopped "$BG"
  kill -CONT "$BG"; finish "$BG" 10
  [ "$RC" -eq 6 ]
  until_ok 10 no_proxies
}

@test "RE-12 a signal the caller ignores stays ignored in a bounded child, as in an unbounded one" {
  run_store
  local mode
  for mode in off on; do
    bound "$mode"
    run bash -c 'trap "" HUP; exec "$@"' sh "${RUN[@]}" sh -c 'kill -HUP $$; echo survived'
    [ "$status" -eq 0 ] && [[ "$output" == *survived* ]] || { echo "bound $mode: $status $output"; return 1; }
  done
}

@test "RE-13 a wrapper that finds itself as the command stops instead of looping" {
  run_store
  mkdir "$T/loop"; ln -s "$REPO_ROOT/bin/claude-agent" "$T/loop/claude"; ln -s "$REPO_ROOT/bin/cursor-agent" "$T/loop/cursor"
  local mode w bin
  for mode in off on; do
    bound "$mode"
    for w in claude-agent cursor-agent; do
      for bin in "$T/loop/cursor" cursor; do       # CURSOR_BIN as a path, and as a word looked up on PATH
        run env PATH="$T/loop:$PATH" CURSOR_BIN="$bin" python3 "$REPO_ROOT/tests/run_egress_lab.py" bound 8 bash "$REPO_ROOT/bin/$w" --version
        [ "$status" -eq 1 ] && [[ "$output" == *"is this wrapper ($w)"* ]] || { echo "$w, bound $mode: $status $output"; return 1; }
      done
    done
  done
}

@test "RE-14 a shell word that is not a program is refused like any missing command" {
  run_store
  local w
  printf 'x\n' >"$T/not-executable"
  for w in shopt if egress_run "$T/not-executable" "$T"; do
    run rn -- "$w"
    [ "$status" -eq 2 ] && [[ "$output" == *"command not found"* ]] || { echo "$w: exit $status: $output"; return 1; }
  done
}
