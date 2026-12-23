# shellcheck shell=bash
# tests/lifecycle_helper.bash — shared by the lifecycle_*.bats files, which follow ONE store through many
# commands and onto a second machine. `load test_helper` first. A "machine" is a synthetic HOME (its mock
# Keychain lives in it); `lc_on HOME` switches to it. Every value is made up.

# The runner may itself sit in an agent session, which share and rekey rightly refuse.
unset CLAUDECODE CLAUDE_CODE CURSOR_AGENT CURSOR_TRACE_ID TERM_PROGRAM AGENT_SECRETS_NONINTERACTIVE

# In every made-up value, so one search finds any of them anywhere.
LC_MARK="lcmadeup"

teardown() {
  local h
  for h in "${AGENT_SECRETS_HOME:-}" "${LC_A:-}" "${LC_B:-}"; do
    if [ -z "$h" ] || [ ! -d "$h" ]; then continue; fi
    chmod -R u+rwX "$h" 2>/dev/null || true
    rm -rf "$h"
  done
}

lc_bin() { bash "$REPO_ROOT/bin/agent-secrets" "$@"; }
lc_on()  { export AGENT_SECRETS_HOME="$1"; CFG="$1/.config/secrets"; }

# Machine A is test_helper's home. lc_machine_b makes a second, clean one in LC_B and stays on A.
lc_machine_a() { LC_A="$AGENT_SECRETS_HOME"; lc_on "$LC_A"; }
lc_machine_b() { LC_B="$(mktemp -d "${TMPDIR:-/tmp}/agsec-test.XXXXXX")"; }

# A real `setup` (post-quantum keys, wrappers, install manifest, mock Keychain) on the current machine.
lc_setup() { lc_bin setup --headless --no-discovery </dev/null >/dev/null 2>&1; }

# A store as releases before post-quantum keys left it: two X25519 keys. The recovery key is kept in
# $BATS_TEST_TMPDIR/old-recovery.key, where a password manager would hold it.
lc_setup_classical() {
  mkdir -p "$CFG"; chmod 700 "$CFG"
  age-keygen -pq=false -o "$CFG/age.key" 2>/dev/null; chmod 600 "$CFG/age.key"
  age-keygen -y "$CFG/age.key" >"$CFG/age.pub" 2>/dev/null
  age-keygen -pq=false -o "$BATS_TEST_TMPDIR/old-recovery.key" 2>/dev/null
  age-keygen -y "$BATS_TEST_TMPDIR/old-recovery.key" >"$CFG/recovery.pub" 2>/dev/null
  lc_setup
}

# Answers for share / receive / rekey come from a file (the suite's confirm seam). The pbcopy here stands
# for the human's password manager: it keeps the recovery key rekey hands over in $BATS_TEST_TMPDIR/new-recovery.key
# and pastes it back when asked.
lc_answers() {  # printf-FORMAT
  export AGSEC_CONFIRM_SRC="$AGENT_SECRETS_HOME/answers"
  printf '%b' "$1" >"$AGSEC_CONFIRM_SRC"
}
lc_rekey() {
  lc_answers 'y\n\n'
  mkdir -p "$BATS_TEST_TMPDIR/capbin"
  cat >"$BATS_TEST_TMPDIR/capbin/pbcopy" <<'SH'
#!/usr/bin/env bash
v="$(cat)"
case "$v" in AGE-SECRET-KEY-*)
  printf '%s\n' "$v" >"$BATS_TEST_TMPDIR/new-recovery.key"
  printf '%s\n' "$v" >>"$AGSEC_CONFIRM_SRC" ;;
esac
exit 0
SH
  chmod +x "$BATS_TEST_TMPDIR/capbin/pbcopy"
  PATH="$BATS_TEST_TMPDIR/capbin:$PATH" lc_bin rekey "$@"
}

# The awkward values: file NAME holds the exact bytes of secret NAME. No file ends in a newline.
lc_make_values() {
  LC_VALS="$BATS_TEST_TMPDIR/vals"; mkdir -p "$LC_VALS"
  # shellcheck disable=SC2016  # the $ and backquotes are part of the value
  {
    printf '%s' "$LC_MARK \"double\" 'single' \`tick\` \$(id) \$HOME \${X} !! % * ? ~ | & ; < >" >"$LC_VALS/V_QUOTES"
    printf '%s' "${LC_MARK}-é-✓-日本-𝄞" >"$LC_VALS/V_UNICODE"
    printf '%s' "--$LC_MARK=-n -e -- --help" >"$LC_VALS/V_DASHES"
    printf '%s' "-n" >"$LC_VALS/V_DASH_N"
    printf '%s' "  $LC_MARK lead and trail	 " >"$LC_VALS/V_SPACES"
    printf '%s' "#$LC_MARK # not a comment" >"$LC_VALS/V_HASH"
    printf '%s' "=$LC_MARK==a=b==" >"$LC_VALS/V_EQUALS"
    printf '%s' "C:\\temp\\$LC_MARK\\\\x\\" >"$LC_VALS/V_BACKSLASH"
    printf '%s' "ENC[AES256_GCM,data:$LC_MARK,iv:x,tag:y,type:str]" >"$LC_VALS/V_LOOKS_ENC"
    printf '%s' "{\"k\":\"$LC_MARK\",\"n\":[1,2]}" >"$LC_VALS/V_JSON"
  }
  # 7 KB, no two chunks alike, so a cut or a repeated block changes the digest.
  local i=0
  while [ "$i" -lt 350 ]; do printf '%s-%04d-abcdefg' "$LC_MARK" "$i"; i=$((i + 1)); done >"$LC_VALS/V_LONG"
}
lc_add_values() {
  local f n
  for f in "$LC_VALS"/*; do
    n="$(basename "$f")"
    lc_bin add "$n" <"$f" >/dev/null 2>&1 || { echo "add $n failed"; return 1; }
  done
}

# The bytes the CHILD of `run` sees in $NAME, written by the child itself.
lc_child_value() {  # NAME OUT
  # shellcheck disable=SC2016  # expanded by the child
  lc_bin run -- sh -c 'eval "printf %s \"\$$1\"" >"$2"' sh "$1" "$2"
}
lc_values_intact() {  # WHEN
  local f n
  for f in "$LC_VALS"/*; do
    n="$(basename "$f")"
    lc_child_value "$n" "$BATS_TEST_TMPDIR/got" || { echo "$1: run failed for $n"; return 1; }
    cmp -s "$f" "$BATS_TEST_TMPDIR/got" || { echo "$1: $n changed on its way to the child"; return 1; }
  done
}
lc_value() { lc_child_value "$1" "$BATS_TEST_TMPDIR/got1" && cat "$BATS_TEST_TMPDIR/got1"; }

# 0 iff KEYFILE alone (no Keychain, no other key source) opens STORE.
lc_opens() {  # KEYFILE STORE
  local e rc=0; e="$(mktemp -d "$BATS_TEST_TMPDIR/nokeys.XXXXXX")"
  env -u SOPS_AGE_KEY_CMD -u SOPS_AGE_KEY HOME="$e" XDG_CONFIG_HOME="$e" SOPS_AGE_KEY_FILE="$1" \
    sops --config /dev/null -d --input-type dotenv --output-type dotenv "$2" >/dev/null 2>&1 || rc=1
  return "$rc"
}
lc_names_in() { LC_ALL=C sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=ENC\[.*/\1/p' "$1"; }

# A shim dir on PATH where the Nth call of TOOL kills the agent-secrets process that called it, with
# SIGKILL, before or after the real tool ran. Prints the dir.
lc_kill_shim() {  # TOOL N before|after
  local d real; d="$(mktemp -d "$BATS_TEST_TMPDIR/kill.XXXXXX")"; real="$(type -P "$1")"
  cat >"$d/$1" <<SH
#!/bin/bash
n=\$(( \$(cat '$d/n' 2>/dev/null || echo 0) + 1 )); echo "\$n" >'$d/n'
[ "\$n" -eq $2 ] || exec '$real' "\$@"
[ $3 = before ] || '$real' "\$@"
: >'$d/fired'
kill -KILL "\$PPID"
SH
  chmod +x "$d/$1"; printf '%s\n' "$d"
}

# `uninstall` on a real terminal, answering the keep-or-purge question.
lc_uninstall_tty() {  # ANSWER
  command -v expect >/dev/null 2>&1 || skip "expect not available"
  cat >"$BATS_TEST_TMPDIR/un.exp" <<'EOF'
set timeout 100
spawn env -u CI bash $env(REPO_ROOT)/bin/agent-secrets uninstall
expect -ex "N = keep]" { send -- "$env(LC_ANSWER)\r" } timeout { exit 90 }
expect eof { } timeout { exit 91 }
catch wait result
exit [lindex $result 3]
EOF
  run env LC_ANSWER="$1" expect "$BATS_TEST_TMPDIR/un.exp"
}

lc_remote() { AGSEC_MOCK_GH_REMOTE="$BATS_TEST_TMPDIR/remote/store.git"; export AGSEC_MOCK_GH_REMOTE; mkdir -p "$BATS_TEST_TMPDIR/remote"; }
lc_clone()  { rm -rf "$1"; git clone -q "$AGSEC_MOCK_GH_REMOTE" "$1" 2>/dev/null; }
