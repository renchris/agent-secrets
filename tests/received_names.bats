#!/usr/bin/env bats
# tests/received_names.bats — the NAME of a received secret is chosen by whoever made the envelope, and `run`
# later sets it in every launched program's environment. Three outcomes (agsec_name_class): a credential-shaped
# name is stored as before, a name that programs read as a setting is refused, and every other name is stored
# only after the recipient types it at the terminal. The shape rule is the safety property; the refusal list
# only spares people a prompt they should never accept, so a gap in it still ends at the prompt.
bats_require_minimum_version 1.5.0
load test_helper

make_blob() {  # NAME VALUE — a v1 envelope to our own key
  local armor
  armor="$(printf '%s' "$2" | age -r "$(cat "$(agsec_age_pub_file)")" -a)"
  printf -- '-----BEGIN AGENT-SECRETS SHARE v1-----\nname: %s\ndirection: sent\n' "$1"
  printf 'digest: %s\n' "$(printf '%s\n' "$armor" | sed '1d;$d' | base64 -D | agsec_digest)"
  printf '%s\n-----END AGENT-SECRETS SHARE v1-----\n' "$armor"
}
_blob() { make_blob "$1" "${2:-fake-value}" >"$BATS_TEST_TMPDIR/blob"; }
# _recv ANSWERS ARGS… — receive the blob, with ANSWERS (printf format) as the terminal's typed lines.
_recv() {
  printf "$1" >"$BATS_TEST_TMPDIR/confirm"; shift
  run env AGSEC_CONFIRM_SRC="$BATS_TEST_TMPDIR/confirm" bash "$REPO_ROOT/bin/agent-secrets" receive "$@" <"$BATS_TEST_TMPDIR/blob"
}
_absent() { local rc=0; store_has "$1" || rc=$?; [ "$rc" -eq 1 ]; }
_class() { bash -c '. "$1/lib/common.sh"; agsec_name_class "$2"' _ "$REPO_ROOT" "$1"; }

@test "agsec_name_class: credential shapes, settings, and everything else" {
  local n
  for n in API_KEY OPENAI_API_KEY AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY GH_TOKEN NODE_AUTH_TOKEN GITHUB_PAT \
           TEAM_WEBHOOK_SECRET DB_PASSWORD BORG_PASSPHRASE; do
    [ "$(_class "$n")" = credential ] || { echo "$n: $(_class "$n")"; return 1; }
  done
  for n in PATH GIT_PAGER GIT_SSH_COMMAND GIT_EXTERNAL_DIFF GIT_EDITOR GIT_ASKPASS PAGER EDITOR VISUAL LESSOPEN \
           MANPAGER BROWSER PROMPT_COMMAND SHELLOPTS IFS BASH_ENV ENV PS4 LD_PRELOAD DYLD_INSERT_LIBRARIES \
           NODE_OPTIONS PYTHONSTARTUP PERL5OPT RUBYOPT JAVA_TOOL_OPTIONS HTTPS_PROXY https_proxy NO_PROXY \
           NODE_EXTRA_CA_CERTS SSH_ASKPASS RUSTC_WRAPPER FZF_DEFAULT_COMMAND ANTHROPIC_BASE_URL; do
    [ "$(_class "$n")" = setting ] || { echo "$n: $(_class "$n")"; return 1; }
  done
  # A setting's name stays a setting even when it ends like a credential.
  for n in GIT_CONFIG_KEY GIT_CONFIG_KEY_0 LD_X_KEY SOPS_AGE_KEY AGSEC_SIGN_KEY AGENT_SECRETS_X_TOKEN npm_config_x_key; do
    [ "$(_class "$n")" = setting ] || { echo "$n: $(_class "$n")"; return 1; }
  done
  for n in DATABASE_URL KUBECONFIG SOME_FUTURE_TOOL TOKEN; do
    [ "$(_class "$n")" = other ] || { echo "$n: $(_class "$n")"; return 1; }
  done
  # Not recognized: the shape has to match whole and upper-case, so a near miss is asked about.
  for n in DATABASE_URL TOKEN LESSKEY_X MONKEY PGPASSWORD my_api_key OPENAI_API_KEy X_KEY_FILE KUBECONFIG SOME_FUTURE_TOOL; do
    [ "$(_class "$n")" != credential ] || { echo "$n: credential"; return 1; }
  done
}

@test "agsec_name_class gives the same answer in a UTF-8 locale" {
  [ "$(LC_ALL=en_US.UTF-8 _class my_api_key)" = other ]
  [ "$(LC_ALL=en_US.UTF-8 _class OPENAI_API_KEY)" = credential ]
}

@test "receive refuses a name that programs read as a setting, even confirmed at the terminal" {
  setup_store
  local n
  for n in GIT_PAGER GIT_SSH_COMMAND NODE_OPTIONS HTTPS_PROXY; do
    _blob "$n"
    _recv "$n\ny\n"
    [ "$status" -eq 1 ] || { echo "$n: exit $status: $output"; return 1; }
    [[ "$output" == *"--rename"* ]] || return 1
    _absent "$n" || { echo "$n was stored"; return 1; }
    run bash "$REPO_ROOT/bin/agent-secrets" receive --yes <"$BATS_TEST_TMPDIR/blob"
    [ "$status" -eq 1 ] || { echo "$n --yes: exit $status"; return 1; }
    _absent "$n" || return 1
  done
}

@test "--rename does not get a setting's name past receive, and a credential-shaped one does" {
  setup_store
  _blob MY_TOKEN
  _recv 'GIT_PAGER\ny\n' --rename GIT_PAGER
  [ "$status" -eq 1 ]
  _absent GIT_PAGER
  _blob GIT_PAGER fake-renamed
  _recv '' --rename PAGER_API_KEY
  [ "$status" -eq 0 ]
  [ "$(store_extract PAGER_API_KEY)" = fake-renamed ]
  _absent GIT_PAGER
}

@test "a received name that is not credential-shaped is stored only when it is typed back" {
  setup_store
  _blob DATABASE_URL
  _recv 'y\n'                                    # a reflex yes is not the name
  [ "$status" -eq 130 ]
  [[ "$output" == *"DATABASE_URL"* ]] || return 1
  _absent DATABASE_URL
  _recv '\n'
  [ "$status" -eq 130 ]
  _absent DATABASE_URL
  _recv 'DATABASE_URL\n'
  [ "$status" -eq 0 ]
  [ "$(store_extract DATABASE_URL)" = fake-value ]
}

@test "--yes refuses a name that is not credential-shaped (exit 2, nothing stored)" {
  setup_store
  _blob SOME_FUTURE_TOOL
  local flag
  for flag in -y --yes --yes-i-reviewed; do
    run bash "$REPO_ROOT/bin/agent-secrets" receive "$flag" <"$BATS_TEST_TMPDIR/blob"
    [ "$status" -eq 2 ] || { echo "$flag: exit $status"; return 1; }
    _absent SOME_FUTURE_TOOL
  done
  run bash "$REPO_ROOT/bin/agent-secrets" receive --yes --rename SOME_FUTURE_TOOL <"$BATS_TEST_TMPDIR/blob"
  [ "$status" -eq 2 ]
  _absent SOME_FUTURE_TOOL
}

@test "the typed name and the overwrite answer are two separate lines" {
  setup_store
  printf keep-me | store_add DATABASE_URL
  _blob DATABASE_URL incoming
  _recv 'DATABASE_URL\nn\n'
  [ "$status" -eq 130 ]
  [ "$(store_extract DATABASE_URL)" = keep-me ]
  _recv 'DATABASE_URL\ny\n'
  [ "$status" -eq 0 ]
  [ "$(store_extract DATABASE_URL)" = incoming ]
}

# A pasted block can hold a Ctrl-D: the terminal then ends the envelope there and leaves the rest of the paste
# waiting as if it had been typed. It must not answer a prompt.
@test "text left over from the paste never answers a prompt" {
  command -v expect >/dev/null 2>&1 || skip "expect not available"
  setup_store
  printf keep-me | store_add DUPE_TOKEN
  local n ans
  for n in DATABASE_URL DUPE_TOKEN; do
    _blob "$n" incoming
    ans="$n"; [ "$n" = DUPE_TOKEN ] && ans=y
    cat >"$BATS_TEST_TMPDIR/paste.exp" <<'EXP'
set timeout -1
after 300000 { puts "\nDESYNC-TIMEOUT"; exit 90 }
spawn env -u CLAUDECODE -u CLAUDE_CODE -u CURSOR_AGENT -u CURSOR_TRACE_ID -u TERM_PROGRAM -u CI -u AGENT_SECRETS_NONINTERACTIVE -u AGSEC_TEST_CONFIRM -u AGSEC_CONFIRM_SRC bash $env(REPO_ROOT)/bin/agent-secrets receive
expect -ex "Paste the share envelope"
set fh [open $env(PASTE) r]
while {[gets $fh l] >= 0} { send -- "$l\r" }
close $fh
send -- "\004$env(HIDDEN)\r$env(HIDDEN)\r"
expect -re {to cancel: |overwrite\?}
sleep 2
send -- "\r"
expect eof { }
catch wait result
exit [lindex $result 3]
EXP
    run env PASTE="$BATS_TEST_TMPDIR/blob" HIDDEN="$ans" expect "$BATS_TEST_TMPDIR/paste.exp"
    [ "$status" -eq 130 ] || { echo "$n: exit $status: $output"; return 1; }
  done
  _absent DATABASE_URL
  [ "$(store_extract DUPE_TOKEN)" = keep-me ]
}

@test "add keeps accepting any valid name: the person typing it chose it" {
  setup_store
  printf 'less -R' | agsec add GIT_PAGER
  printf 'postgres://fake' | agsec add DATABASE_URL
  [ "$(store_extract GIT_PAGER)" = 'less -R' ]
}

@test "share refuses a label the recipient's receive would refuse, and says --rename" {
  setup_store
  printf 'fake-pager' | store_add GIT_PAGER
  printf 'y\n' >"$BATS_TEST_TMPDIR/confirm"
  run env -u CLAUDECODE -u CLAUDE_CODE -u CURSOR_AGENT -u CURSOR_TRACE_ID -u TERM_PROGRAM \
    AGSEC_CONFIRM_SRC="$BATS_TEST_TMPDIR/confirm" bash "$REPO_ROOT/bin/agent-secrets" share GIT_PAGER --to self
  [ "$status" -eq 2 ]
  [[ "$output" == *"--rename"* ]] || return 1
  [[ "$output" != *"BEGIN AGENT-SECRETS SHARE"* ]] || return 1
}

# A store filled before this rule existed (0.1.4 and earlier) can hold such a name, and run would still set it.
_received() { printf '%s' "$2" | store_add "$1"; store_manifest_set_sharing "$1" direction=received source=received:peer; }

@test "run and the wrappers do not start while a received setting is stored; a local add settles it" {
  setup_store
  _received GIT_PAGER fake-old
  printf mine | store_add EDITOR                                 # added here: never in the way
  run agsec run -- printenv GIT_PAGER
  [ "$status" -eq 1 ]
  [[ "$output" == *"agent-secrets add GIT_PAGER"* ]] || return 1
  [[ "$output" != *fake-old* ]] || return 1
  printf '#!/bin/sh\necho STARTED\n' >"$BATS_TEST_TMPDIR/claude"; chmod +x "$BATS_TEST_TMPDIR/claude"
  run env PATH="$BATS_TEST_TMPDIR:$PATH" bash "$REPO_ROOT/bin/claude-agent"
  [ "$status" -eq 1 ]
  [[ "$output" != *STARTED* ]] || return 1
  printf my-own | agsec add GIT_PAGER
  run agsec run -- printenv GIT_PAGER
  [ "$status" -eq 0 ]
  [ "$output" = my-own ]
}

@test "doctor lists received names that are not credential-shaped, and --redact only counts them" {
  setup_store
  _received GIT_PAGER v1; _received PEER_API_KEY v2; _received DATABASE_URL v3
  printf v4 | store_add EDITOR
  run bash "$REPO_ROOT/bin/agent-secrets" doctor --json
  [ "$status" -eq 1 ]
  jq -e '.checks[] | select(.check=="received settings") | .status=="bad" and (.detail | contains("GIT_PAGER"))' <<<"$output"
  jq -e '.checks[] | select(.check=="received names") | .status=="attn" and (.detail | contains("DATABASE_URL"))' <<<"$output"
  [[ "$output" != *PEER_API_KEY* && "$output" != *EDITOR* ]] || return 1
  run bash "$REPO_ROOT/bin/agent-secrets" doctor --redact
  [[ "$output" == *"received settings"* && "$output" == *"received names"* ]] || return 1
  [[ "$output" != *GIT_PAGER* && "$output" != *DATABASE_URL* ]] || return 1
  printf mine | agsec add GIT_PAGER
  run bash "$REPO_ROOT/bin/agent-secrets" doctor
  [[ "$output" != *"received settings"* ]] || return 1
}
