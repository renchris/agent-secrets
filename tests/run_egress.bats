#!/usr/bin/env bats
# tests/run_egress.bats — the outbound allowlist over the life of a `run`: whose proxy, for how long, and
# what the child can reach when the proxy, the rules or the proxy variables change underneath it.
# shellcheck disable=SC2016  # single-quoted scripts are expanded by the child
load test_helper
load run_helper

@test "two runs at once have their own proxies, and one ending leaves the other's working" {
  run_store; fetcher; serve up; bound on
  cat >"$T/child" <<'SH'
#!/bin/sh
printf '%s\n' "$HTTPS_PROXY" >"$2/$1.url"
until [ -f "$2/$1.go" ]; do sleep 0.05; done
"$2/fetch" "$3" >"$2/$1.got"
SH
  chmod +x "$T/child"
  start "${RUN[@]}" "$T/child" a "$T" "http://127.0.0.1:$PORT/"; local a=$BG
  start "${RUN[@]}" "$T/child" b "$T" "http://127.0.0.1:$PORT/"; local b=$BG
  until_ok 30 test -s "$T/a.url"; until_ok 30 test -s "$T/b.url"
  [ "$(cat "$T/a.url")" != "$(cat "$T/b.url")" ]
  [ "$(proxies | wc -l)" -eq 2 ]
  : >"$T/a.go"; finish "$a" 30; [ "$RC" -eq 0 ]
  [ "$(cat "$T/a.got")" = from:up ]
  [ "$(proxies | wc -l)" -eq 1 ]                       # a took its own proxy with it, and only that one
  : >"$T/b.go"; finish "$b" 30; [ "$RC" -eq 0 ]
  [ "$(cat "$T/b.got")" = from:up ] || { echo "b got: $(cat "$T/b.got")"; return 1; }
  until_ok 10 no_proxies
}

@test "a run inside a run stays behind the outer proxy and does not take it down" {
  run_store; fetcher; serve up; bound on "127.0.0.1:$PORT"
  cat >"$T/outer" <<'SH'
#!/bin/sh
url="$1"; shift                       # the rest is the inner run
"$@" sh -c 'echo "inner=$HTTPS_PROXY"; "$0/fetch" http://127.0.0.1:1/' "${0%/*}"
echo "outer=$HTTPS_PROXY"; "${0%/*}/fetch" "$url"
SH
  chmod +x "$T/outer"
  run rn -- "$T/outer" "http://127.0.0.1:$PORT/" "${RUN[@]}"
  [ "$status" -eq 0 ]
  local in out
  in="$(sed -n 's/^inner=//p' <<<"$output")"; out="$(sed -n 's/^outer=//p' <<<"$output")"
  [ -n "$in" ] && [ "$in" = "$out" ] || { echo "$output"; return 1; }
  [[ "$output" == *"HTTP 403"* ]] || { echo "$output"; return 1; }    # the inner child was bounded
  [[ "$output" == *"from:up"* ]] || { echo "$output"; return 1; }     # and the proxy outlived it
}

@test "a proxy that dies mid-run cuts the child off; nothing goes out directly" {
  run_store; fetcher; serve up; bound on
  start "${RUN[@]}" sh -c '"$0/fetch" "$1" >"$0/before"; : >"$0/ready"
    until [ -f "$0/go" ]; do sleep 0.05; done
    "$0/fetch" "$1" >"$0/after"; exit 9' "$T" "http://127.0.0.1:$PORT/"
  until_ok 30 test -f "$T/ready"
  [ "$(cat "$T/before")" = from:up ]
  kill -KILL "$(proxies)"; until_ok 10 no_proxies
  : >"$T/go"; finish "$BG" 30
  [ "$RC" -eq 9 ]                                              # and the child's own exit code still counts
  [[ "$(cat "$T/after")" == ERR* ]] || { cat "$T/after"; return 1; }
  [ "$(wc -l <"$T/hits")" -eq 1 ]
}

@test "an allowlist edited mid-run applies to the next connection; deleting it allows nothing" {
  run_store; fetcher; serve up; bound on other.invalid
  cat >"$T/child" <<'SH'
#!/bin/sh
for step in 1 2 3 4; do
  until [ -f "$1/go$step" ]; do sleep 0.05; done
  "$1/fetch" "$2" >"$1/tmp"; mv "$1/tmp" "$1/got$step"
done
SH
  chmod +x "$T/child"
  start "${RUN[@]}" "$T/child" "$T" "http://127.0.0.1:$PORT/"
  _step() { : >"$T/go$1"; until_ok 30 test -f "$T/got$1" && [ "$(cat "$T/got$1")" = "$2" ] || { echo "step $1: $(cat "$T/got$1")"; return 1; }; }
  _step 1 "HTTP 403"
  printf '127.0.0.1\n' >>"$ALLOW"; _step 2 from:up
  printf 'other.invalid\n' >"$ALLOW.new"; mv "$ALLOW.new" "$ALLOW"; _step 3 "HTTP 403"   # an editor's save
  rm "$ALLOW"; _step 4 "HTTP 403"
  finish "$BG" 30; [ "$RC" -eq 0 ]
}

@test "the caller's NO_PROXY and no_proxy cannot exempt a host from the bound" {
  run_store; serve up; bound on other.invalid
  run env NO_PROXY='*' no_proxy='*' python3 "$REPO_ROOT/tests/run_egress_lab.py" bound 40 "${RUN[@]}" \
    sh -c 'echo "[$NO_PROXY][$no_proxy]"; for v in HTTPS_PROXY https_proxy HTTP_PROXY http_proxy ALL_PROXY all_proxy; do printenv "$v"; done | sort -u'
  [ "$status" -eq 0 ]
  [[ "$output" == *"[127.0.0.1,localhost][127.0.0.1,localhost]"* ]] || { echo "$output"; return 1; }
  [ "$(grep -c '^http://127\.0\.0\.1:[0-9]*$' <<<"$output")" -eq 1 ] || { echo "$output"; return 1; }
}

@test "a lower-case https_proxy is deferred to with a notice, not silently" {
  run_store; bound on
  run env https_proxy=http://corp.invalid:3128 python3 "$REPO_ROOT/tests/run_egress_lab.py" bound 40 "${RUN[@]}" \
    sh -c 'echo "child:$https_proxy:$HTTPS_PROXY"'
  [ "$status" -eq 0 ]
  [[ "$output" == *"child:http://corp.invalid:3128:"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"deferring to it"* ]] || { echo "no notice: $output"; return 1; }
}

@test "a proxy that cannot start is a warning, not a silent run without the bound" {
  run_store; bound on
  run env TMPDIR="$T/no-such-dir" python3 "$REPO_ROOT/tests/run_egress_lab.py" bound 40 "${RUN[@]}" sh -c 'exit 6'
  [ "$status" -eq 6 ]
  [[ "$output" == *"running WITHOUT the allowlist"* ]] || { echo "$output"; return 1; }
}

@test "the proxy process never holds a stored secret" {
  run_store; bound on
  put MADE_UP_KEY made-up-proxyleak-1
  start "${RUN[@]}" sh -c '[ "$MADE_UP_KEY" = made-up-proxyleak-1 ] && : >"$0/ready"; exec sleep 30' "$T"
  until_ok 30 test -f "$T/ready"
  local p env; p="$(proxies)"; [ -n "$p" ]
  env="$(if [ -r "/proc/$p/environ" ]; then tr '\0' '\n' <"/proc/$p/environ"; else ps eww -p "$p"; fi)"
  [ -n "$env" ]
  [[ "$env" != *proxyleak* ]]
}

@test "RE-05 an allowlist that cannot be read stops run; opting out still works, and doctor says so" {
  run_store; bound off
  local kind
  for kind in link dir mode; do
    rm -rf "$ALLOW"
    case "$kind" in
      link) ln -s "$T/unmounted/egress.allow" "$ALLOW" ;;
      dir)  mkdir "$ALLOW" ;;
      mode) [ "$(id -u)" -ne 0 ] || continue          # root reads a mode-000 file
            bound on; chmod 000 "$ALLOW" ;;
    esac
    run rn -- touch "$T/started"
    [ "$status" -eq 1 ] && [[ "$output" == *"egress.allow is there but can't be read"* ]] || { echo "$kind: $status $output"; return 1; }
    [ ! -e "$T/started" ] || { echo "$kind: the child ran without its bound"; return 1; }
    run rn --no-egress -- echo ran
    [ "$status" -eq 0 ] && [[ "$output" == *ran* ]] || { echo "$kind, opted out: $output"; return 1; }
    run agsec doctor --gates
    # doctor wraps at 78 columns, so where the line breaks depends on how long the test folder's path is.
    [[ "$(tr -s '[:space:]' ' ' <<<"$output")" == *"egress.allow can't be read"* ]] || { echo "$kind, doctor: $output"; return 1; }
  done
}

@test "RE-06 a caller's proxy set only as HTTP_PROXY or ALL_PROXY is replaced with a warning naming it" {
  run_store; bound on
  local v
  for v in HTTP_PROXY http_proxy ALL_PROXY all_proxy; do
    run env "$v=http://user:made-up-pw@corp.invalid:3128" python3 "$REPO_ROOT/tests/run_egress_lab.py" bound 40 "${RUN[@]}" printenv "$v"
    [ "$status" -eq 0 ]
    [[ "$output" == *"replaces your $v for this run"* ]] || { echo "$v replaced without a word: $output"; return 1; }
    [[ "$output" == *"http://127.0.0.1:"* && "$output" != *made-up-pw* ]] || { echo "$v: $output"; return 1; }
  done
  run rn -- true
  [[ "$output" != *"replaces your"* ]]
}

@test "RE-07 only AGENT_SECRETS_NO_EGRESS=1 switches the bound off, for run and for doctor" {
  run_store; bound on
  local v
  for v in 0 false yes; do
    run env AGENT_SECRETS_NO_EGRESS="$v" python3 "$REPO_ROOT/tests/run_egress_lab.py" bound 40 "${RUN[@]}" printenv HTTPS_PROXY
    [ "$status" -eq 0 ] || { echo "$v: the child has no proxy"; return 1; }
    [ "$v" = 0 ] || [[ "$output" == *"not to 1"* ]] || { echo "$v ignored without a word: $output"; return 1; }
  done
  run env AGENT_SECRETS_NO_EGRESS=0 bash "$REPO_ROOT/bin/agent-secrets" doctor --gates
  [[ "$output" != *"NO_EGRESS is set"* && "$output" == *"run bounds child"* ]] || { echo "$output"; return 1; }
  run env AGENT_SECRETS_NO_EGRESS=1 python3 "$REPO_ROOT/tests/run_egress_lab.py" bound 40 "${RUN[@]}" printenv HTTPS_PROXY
  [ "$status" -eq 1 ]
}

@test "RE-08 a run ended while its proxy starts leaves no proxy behind" {
  run_store; bound on
  # egress_start removes its port file once the proxy is up; that rm is where the signal lands.
  mkdir "$T/shim"
  printf '#!/bin/sh\ncase "$*" in *agsec-egress*) kill -TERM "$PPID"; : >"%s/fired" ;; esac\nexec /bin/rm "$@"\n' "$T" >"$T/shim/rm"
  chmod +x "$T/shim/rm"
  run env PATH="$T/shim:$PATH" python3 "$REPO_ROOT/tests/run_egress_lab.py" bound 40 "${RUN[@]}" true
  [ -f "$T/fired" ]; [ "$status" -eq 143 ]
  until_ok 5 no_proxies || { echo "orphaned proxy: $(proxies)"; return 1; }
}

@test "a run killed in the moment its proxy starts leaves no proxy behind" {
  run_store; bound on
  # egress_start's first wait comes right after it forked the proxy, long before perl has started up.
  run bash -c '. "$1/lib/common.sh"; . "$1/lib/egress.sh"; sleep() { kill -KILL "$$"; }; egress_start' _ "$REPO_ROOT"
  [ "$status" -eq 137 ] || { echo "status $status: $output"; return 1; }
  sleep 1.5                                    # past perl's own start, so a proxy that has yet to appear is seen
  until_ok 5 no_proxies || { echo "orphaned proxy: $(proxies)"; return 1; }
}

@test "an allowlist saved as UTF-16 or with other odd bytes keeps the bound on" {
  run_store
  local loc bytes
  loc="$(locale -a 2>/dev/null | grep -iE '^(en_US|C)\.utf-?8$' | sed -n 1p)"; [ -n "$loc" ] || skip "no UTF-8 locale"
  for bytes in '\377\376a\0.\0i\0' '\351.invalid\n'; do
    printf "$bytes" >"$ALLOW"
    run env LC_ALL="$loc" python3 "$REPO_ROOT/tests/run_egress_lab.py" bound 40 "${RUN[@]}" printenv HTTPS_PROXY
    [ "$status" -eq 0 ] && [[ "$output" == *"http://127.0.0.1:"* ]] || { printf '%q: %s %s\n' "$bytes" "$status" "$output"; return 1; }
  done
}

@test "the caller's own proxy password and key command never reach a command line" {
  run_store
  # As inside a bounded run whose program set its own proxy before it called run again.
  mkdir "$T/shim"
  printf '#!/bin/sh\nprintf "%%s\\n" "$@" >>"%s/argv"\nexec "%s" "$@"\n' "$T" "$(command -v sops)" >"$T/shim/sops"
  chmod +x "$T/shim/sops"
  run env PATH="$T/shim:$PATH" AGENT_SECRETS_EGRESS_PROXY=http://127.0.0.1:9 HTTPS_PROXY=http://me:made-up-pw@127.0.0.1:9 \
    SOPS_AGE_KEY_CMD='echo made-up-key' python3 "$REPO_ROOT/tests/run_egress_lab.py" bound 40 "${RUN[@]}" \
    sh -c 'printf "%s %s\n" "$HTTPS_PROXY" "$SOPS_AGE_KEY_CMD"; env | grep AGSEC_PIN_ || true'
  [ "$status" -eq 0 ]
  [ "$(tail -n1 <<<"$output")" = 'http://me:made-up-pw@127.0.0.1:9 echo made-up-key' ] || { echo "$output"; return 1; }
  [ -s "$T/argv" ]
  ! grep made-up "$T/argv" || return 1
}

@test "RE-09 a rule that can never match is named in a warning, not counted, and keeps the bound on" {
  run_store
  local r
  for r in 'https://api.example.invalid' 'api.example.invalid/' '[::1]:443' '::1' '*' 'a.*' '.example.invalid' 'host:' \
    'host:0' 'host:65536' 'two words' $'\xef\xbb\xbfapi.example.invalid'; do
    bound on "$r"
    run rn -- printenv HTTPS_PROXY
    [ "$status" -eq 0 ] && [[ "$output" == *"; 0 rule(s))"*"http://127.0.0.1:"* ]] || { printf 'rule %q: %s\n' "$r" "$output"; return 1; }
    [[ "$output" == *"can never match"*"line 1 ("* ]] || { printf 'rule %q: no warning: %s\n' "$r" "$output"; return 1; }
  done
}

@test "RE-09 the warning names only the unusable rules and never repeats a password or path from one" {
  run_store
  bound on "$(printf '%s\n' '# hosts' 'api.example.invalid:443' '*.example.invalid # all' 'LOCALHOST.' 'my_host:0443' '' \
    'https://user:made-up-pw@one.invalid/x' 'https://hooks.example.invalid/services/made-up-token' 'two.invalid?k=made-up-key' 'KEY=made-up-value' \
    'user:made-up-pw' 'user:12made-up' 'one.invalid:99999' '[::1]:443')"
  run rn -- true
  [ "$status" -eq 0 ] && [[ "$output" == *"; 4 rule(s))"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"line 7 (...@one.invalid/...), line 8 (https://hooks.example.invalid/...), line 9 (two.invalid?...), line 10 (KEY=...), line 11 (user:...), line 12 (user:...), line 13 (one.invalid:99999), line 14 ([::1]:443)"* ]] || { echo "$output"; return 1; }
  [[ "$output" != *made-up* && "$output" != *"line 2"* ]] || { echo "$output"; return 1; }
  run agsec doctor --gates
  [[ "$output" == *"4 rule(s) in force; 8 more can never match"* ]] || { echo "$output"; return 1; }
}
