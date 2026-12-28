#!/usr/bin/env bats
# tests/store.bats — store round-trip + the NAMES-ONLY invariant (the security backbone).
# All under synthetic AGENT_SECRETS_HOME with fake names. Real Keychain never touched (mock on PATH).
bats_require_minimum_version 1.5.0
load test_helper
load mode_matrix

FAKE_NAME=FAKE_API_TOKEN
FAKE_VALUE=fakevalue_ROUNDTRIP_123

@test "add via stdin then list shows the name (never the value)" {
  setup_store
  printf '%s' "$FAKE_VALUE" | agsec add "$FAKE_NAME"
  run agsec list
  [ "$status" -eq 0 ]
  [[ "$output" == *"$FAKE_NAME"* ]] || return 1
  [[ "$output" != *"$FAKE_VALUE"* ]] || return 1
}

@test "run injects the value (length only; tool never displays it)" {
  setup_store
  printf '%s' "$FAKE_VALUE" | agsec add "$FAKE_NAME"
  run bash -c "bash '$REPO_ROOT/bin/agent-secrets' run -- printenv $FAKE_NAME | wc -c"
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | tr -d ' ')" -gt 1 ]
}

@test "the store file on disk contains NO plaintext value" {
  setup_store
  printf '%s' "$FAKE_VALUE" | agsec add "$FAKE_NAME"
  run grep -c "$FAKE_VALUE" "$AGENT_SECRETS_HOME/.config/secrets/secrets.env"
  [ "$output" -eq 0 ]
}

@test "NAMES-ONLY: list + doctor never emit the value" {
  setup_store
  printf '%s' "$FAKE_VALUE" | agsec add "$FAKE_NAME"
  run bash -c "{ bash '$REPO_ROOT/bin/agent-secrets' list; bash '$REPO_ROOT/bin/agent-secrets' doctor; } 2>&1 | grep -c '$FAKE_VALUE'"
  [ "$output" -eq 0 ]
}

@test "the in-store canary is present after init" {
  setup_store
  run agsec list
  [[ "$output" == *"AWS_BACKUP_ACCESS_KEY_ID"* ]] || return 1
}

@test "list --format=json is valid and value-free" {
  setup_store
  printf '%s' "$FAKE_VALUE" | agsec add "$FAKE_NAME"
  run bash -c "bash '$REPO_ROOT/bin/agent-secrets' list --format=json | jq -e '.[].name' >/dev/null && echo VALID"
  [[ "$output" == *"VALID"* ]] || return 1
  run bash -c "bash '$REPO_ROOT/bin/agent-secrets' list --format=json | grep -c '$FAKE_VALUE'"
  [ "$output" -eq 0 ]
}

@test "add rejects an invalid NAME" {
  setup_store
  run bash -c "printf x | bash '$REPO_ROOT/bin/agent-secrets' add '1bad-name'"
  [ "$status" -ne 0 ]
  [[ "$output" == *"invalid name"* ]] || return 1
}

@test "list (text) survives a missing manifest row without truncating under set -e" {
  setup_store
  printf x | store_add ORPHAN_TOKEN
  rm -f "$(agsec_manifest_toml)"                 # no manifest → _rotate_of's grep fails (exit non-zero)
  run bash "$REPO_ROOT/bin/agent-secrets" list
  [ "$status" -eq 0 ]                            # pre-fix: bare r=$(...) aborts under set -e after the header
  [[ "$output" == *"ORPHAN_TOKEN"* ]] || return 1            # every name is listed, not truncated away
  [[ "$output" == *"$AGENT_SECRETS_CANARY_NAME"* ]] || return 1
}

@test "run -- with no command gives run's usage (exit 2), not an internal helper message" {
  setup_store
  run bash "$REPO_ROOT/bin/agent-secrets" run --
  [ "$status" -eq 2 ]
  [[ "$output" == *"agent-secrets run"* ]] || return 1   # run's user-facing usage…
  [[ "$output" == *"-- <cmd>"* ]] || return 1            # …not the internal store_exec helper string
}

@test "static: no secret value passed to a logging/status helper (transcript-leak guard)" {
  # The real leak risk is a value var reaching stderr/stdout via a log or status line (it lands in
  # ~/.claude transcripts). The sanctioned value sinks — a 0600 temp file redirect in
  # store.sh and ui_read_secret's pipe output — are NOT logging calls, so this precise check passes
  # them while catching a genuine `agsec_warn "...$value"` style leak.
  run bash -c "grep -rnE '(agsec_log|agsec_note|agsec_warn|agsec_die|agsec_ok|agsec_attn|agsec_bad|agsec_receipt|agsec_receipt_attn|agsec_receipt_bad|agsec_plan|agsec_fail|agsec_canceled|ui_say|ui_ok|ui_warn|ui_bad|echo)[^\n]*\\\$(value|val|secret|apikey)([^A-Za-z_]|\$)' '$REPO_ROOT/lib' '$REPO_ROOT/cmd' || true"
  [ -z "$output" ]
}

@test "add fails CLOSED on a multi-line value (no silent first-line truncation)" {
  setup_store
  run bash -c "printf 'line-one\nline-two\n' | bash '$REPO_ROOT/bin/agent-secrets' add MULTI_ADD"
  [ "$status" -ne 0 ]
  [[ "$output" == *"SINGLE-LINE"* ]] || return 1
  # nothing stored under that name
  run bash "$REPO_ROOT/bin/agent-secrets" list
  [[ "$output" != *"MULTI_ADD"* ]] || return 1
}

# R4-S2: sops's dotenv parser rewrites the two characters \n as a real newline. A value holding them is
# refused (exit 2, nothing stored); every other backslash sequence round-trips byte for byte.
@test "add refuses a value holding backslash-n, and stores other backslashes byte for byte (R4-S2)" {
  setup_store
  printf '%s' 'abc\ndef' >"$BATS_TEST_TMPDIR/v1"
  run bash -c "bash '$REPO_ROOT/bin/agent-secrets' add LIT_N <'$BATS_TEST_TMPDIR/v1'"
  [ "$status" -eq 2 ] || { echo "$output"; return 1; }
  run bash "$REPO_ROOT/bin/agent-secrets" list
  [[ "$output" != *"LIT_N"* ]] || return 1
  printf '%s' 'C:\path\to\x\\y\"z' >"$BATS_TEST_TMPDIR/v2"
  run bash -c "bash '$REPO_ROOT/bin/agent-secrets' add LIT_B <'$BATS_TEST_TMPDIR/v2'"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  run bash -c ". '$REPO_ROOT/lib/common.sh'; . '$REPO_ROOT/lib/store.sh'; store_extract LIT_B | od -An -tx1"
  [ "$output" = "$(od -An -tx1 <"$BATS_TEST_TMPDIR/v2")" ] || { echo "got $output"; return 1; }
}

@test "store_add_multiline is a fail-closed stub (multi-line unsupported in v0.1)" {
  setup_store
  export AGENT_SECRETS_LIB="$REPO_ROOT/lib"
  # shellcheck source=/dev/null
  . "$REPO_ROOT/lib/common.sh"; . "$REPO_ROOT/lib/keychain.sh"; . "$REPO_ROOT/lib/store.sh"
  run store_add_multiline PEM_KEY
  [ "$status" -eq 2 ]
  [[ "$output" == *"not supported"* ]] || return 1
  ! store_has PEM_KEY
}

@test "add rejects an EMPTY value (fail-closed — the curl|bash empty-secret bug)" {
  setup_store
  # Pin the NON-agent diagnosis: the bats harness may itself run inside an agent session, which
  # would otherwise route to the F7 in-session message below.
  run bash -c "printf '' | env -u CLAUDECODE -u CLAUDE_CODE -u CURSOR_AGENT -u CURSOR_TRACE_ID -u TERM_PROGRAM bash '$REPO_ROOT/bin/agent-secrets' add EMPTY_ONE"
  [ "$status" -eq 2 ]
  [[ "$output" == *"NON-EMPTY"* ]] || return 1
  run agsec list
  [[ "$output" != *"EMPTY_ONE"* ]] || return 1     # never stored
}

@test "F7: the empty-STDIN refusal inside an AGENT session names the real remedy (a real terminal), still exit 2" {
  setup_store
  run bash -c "printf '' | env CLAUDECODE=1 bash '$REPO_ROOT/bin/agent-secrets' add EMPTY_TWO"
  [ "$status" -eq 2 ]                              # the refusal GATING is unchanged (F7 is copy-only)
  [[ "$output" == *"real terminal"* ]] || return 1                 # the remedy is in the LOUD line
  [[ "$output" == *"EXISTING variable"* ]] || return 1             # the safe piping path is named
  run agsec list
  [[ "$output" != *"EMPTY_TWO"* ]] || return 1     # never stored
}

# Task 1.0 (R§4.7): sops searched the CALLER's cwd for a .sops.yaml. A foreign project config must
# neither break `add` nor make it write values unencrypted.
_foreign_cfg_dir() { mkdir -p "$BATS_TEST_TMPDIR/proj/sub"; printf '%s' "$1" >"$BATS_TEST_TMPDIR/proj/.sops.yaml"; }

@test "add succeeds from inside a project whose .sops.yaml has no matching creation rule" {
  setup_store
  _foreign_cfg_dir $'creation_rules:\n  - path_regex: nothing-matches-this$\n    age: age1qqqq\n'
  run bash -c "cd '$BATS_TEST_TMPDIR/proj/sub' && printf '%s' '$FAKE_VALUE' | bash '$REPO_ROOT/bin/agent-secrets' add $FAKE_NAME"
  [ "$status" -eq 0 ]
  run agsec list
  [[ "$output" == *"$FAKE_NAME"* ]] || return 1
}

@test "a foreign catch-all encrypted_regex rule cannot make add write plaintext" {
  setup_store
  _foreign_cfg_dir $'creation_rules:\n  - encrypted_regex: ^zzz_never$\n'
  run bash -c "cd '$BATS_TEST_TMPDIR/proj/sub' && printf '%s' '$FAKE_VALUE' | bash '$REPO_ROOT/bin/agent-secrets' add $FAKE_NAME"
  [ "$status" -eq 0 ]
  run grep -c "$FAKE_VALUE" "$AGENT_SECRETS_HOME/.config/secrets/secrets.env"
  [ "$output" -eq 0 ]
  run grep -c "^${FAKE_NAME}=ENC\[" "$AGENT_SECRETS_HOME/.config/secrets/secrets.env"
  [ "$output" -eq 1 ]
}

@test "add refuses an encrypt result that is not all ciphertext and leaves the live store unchanged" {
  setup_store
  local store="$AGENT_SECRETS_HOME/.config/secrets/secrets.env" before real
  before="$(shasum -a 256 "$store")"
  # A sops that leaves one value in plaintext (as its default `_unencrypted` suffix did): the assertion
  # must catch it before the commit.
  real="$(command -v sops)"; mkdir -p "$BATS_TEST_TMPDIR/sopsbin"
  printf '#!/usr/bin/env bash\n"%s" "$@" | sed "s/^LEAKY=.*/LEAKY=%s/"\n' "$real" "$FAKE_VALUE" >"$BATS_TEST_TMPDIR/sopsbin/sops"
  chmod +x "$BATS_TEST_TMPDIR/sopsbin/sops"
  run bash -c "printf '%s' '$FAKE_VALUE' | PATH='$BATS_TEST_TMPDIR/sopsbin:$PATH' bash '$REPO_ROOT/bin/agent-secrets' add LEAKY"
  [ "$status" -ne 0 ]
  [[ "$output" == *"not fully encrypted"* ]] || return 1
  [[ "$output" != *"$FAKE_VALUE"* ]] || return 1
  [ "$(shasum -a 256 "$store")" = "$before" ]
  run grep -c "$FAKE_VALUE" "$store"
  [ "$output" -eq 0 ]
  run bash -c "ls -A '$AGENT_SECRETS_HOME/.config/secrets' | grep -c '^\.agsec[.-]\|^\.secrets\.env\.'"
  [ "$output" -eq 0 ]
}
# 2026-12-06 review P9: sops leaves a key ending in `_unencrypted` in plaintext by default.
@test "add encrypts a NAME ending in _unencrypted like any other (sops's default suffix is neutralized)" {
  setup_store
  local store="$AGENT_SECRETS_HOME/.config/secrets/secrets.env"
  run bash -c "printf '%s' '$FAKE_VALUE' | bash '$REPO_ROOT/bin/agent-secrets' add LEAK_unencrypted"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" != *"$FAKE_VALUE"* ]] || return 1
  [ "$(grep -c "$FAKE_VALUE" "$store")" -eq 0 ]
  grep -q '^LEAK_unencrypted=ENC\[AES256_GCM,' "$store"
  run bash "$REPO_ROOT/bin/agent-secrets" run -- printenv LEAK_unencrypted
  [ "$output" = "$FAKE_VALUE" ]
}

@test "a store v0.1.3 left with a plaintext _unencrypted entry is healed by the next add, not wedged" {
  setup_store
  local cfg="$AGENT_SECRETS_HOME/.config/secrets"
  { _store_decrypt; printf 'OLD_unencrypted=%s\n' "$FAKE_VALUE"; } >"$BATS_TEST_TMPDIR/plain" 2>/dev/null
  sops --config /dev/null -e --input-type dotenv --output-type dotenv --age "$(_store_recipients)" \
    "$BATS_TEST_TMPDIR/plain" >"$cfg/secrets.env"
  rm -f "$BATS_TEST_TMPDIR/plain"
  grep -q "^OLD_unencrypted=$FAKE_VALUE\$" "$cfg/secrets.env"          # the v0.1.3 state: plaintext
  run bash -c "printf v | bash '$REPO_ROOT/bin/agent-secrets' add NEXT_ONE"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(grep -c "$FAKE_VALUE" "$cfg/secrets.env")" -eq 0 ]
  grep -q '^OLD_unencrypted=ENC\[AES256_GCM,' "$cfg/secrets.env"
}

@test "the ciphertext assertion wants a whole sops value, not a plaintext that begins with ENC[" {
  setup_store
  printf 'X=v\n' >"$BATS_TEST_TMPDIR/plain"
  _store_encrypt "$(_store_recipients)" "$BATS_TEST_TMPDIR/plain" "$BATS_TEST_TMPDIR/out"
  _store_assert_ciphertext "$BATS_TEST_TMPDIR/plain" "$BATS_TEST_TMPDIR/out"
  sed 's/^X=.*/X=ENC[dummy-plain/' "$BATS_TEST_TMPDIR/out" >"$BATS_TEST_TMPDIR/bad"
  run _store_assert_ciphertext "$BATS_TEST_TMPDIR/plain" "$BATS_TEST_TMPDIR/bad"
  [ "$status" -ne 0 ]
}

# ---- add / list stream and usage contract ----------------------------------------------------------

# A key the store was never encrypted to: the store exists but cannot be decrypted.
_swap_age_key() {
  rm -f "$(agsec_age_key_file)"
  age-keygen -pq -o "$(agsec_age_key_file)" 2>/dev/null
}

@test "add prints only NAME on stdout; the receipt goes to stderr" {
  setup_store
  run --separate-stderr bash -c "printf %s fake-placeholder | bash '$REPO_ROOT/bin/agent-secrets' add MY_KEY"
  [ "$status" -eq 0 ]
  [ "$output" = MY_KEY ]
  [[ "$stderr" == *"stored MY_KEY"* ]] || return 1
  [[ "$stderr$output" != *fake-placeholder* ]] || return 1
}

@test "add NAME junk exits 2 and stores nothing" {
  setup_store
  run --separate-stderr bash -c "printf %s fake-placeholder | bash '$REPO_ROOT/bin/agent-secrets' add JUNK_KEY sk-fake-junk"
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" == *"Unexpected argument for add."* ]] || return 1
  [[ "$stderr" != *sk-fake-junk* ]] || return 1          # a surplus token may be a value: never echoed
  run --separate-stderr bash -c "printf %s fake-placeholder | bash '$REPO_ROOT/bin/agent-secrets' add --bogus=sk-fake-flag JUNK_KEY"
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" == *"Unknown option '--bogus' for add."* ]] || return 1
  [[ "$stderr" != *sk-fake-flag* ]] || return 1
  run agsec list
  [[ "$output" != *JUNK_KEY* ]] || return 1
}

@test "add never echoes a value typed where the NAME or an option belongs" {
  setup_store
  local tok
  for tok in 'JUNK_KEY=sk-fake-eq' 'sk-fake.dot' '-sk-fake+dash' '--sk-fake/slash'; do
    run --separate-stderr bash -c 'printf %s fake-placeholder | bash "$1/bin/agent-secrets" add "$2"' _ "$REPO_ROOT" "$tok"
    [ "$status" -eq 2 ] || { echo "status $status for a token"; return 1; }
    [ -z "$output" ] || return 1
    [[ "$stderr" != *sk-fake* ]] || { echo "token echoed: $stderr"; return 1; }
  done
}

@test "add with a two-line or an empty value exits 2 with empty stdout" {
  setup_store
  run --separate-stderr bash -c "printf 'fake-one\nfake-two\n' | bash '$REPO_ROOT/bin/agent-secrets' add TWO_LINE"
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  run --separate-stderr bash -c "printf '' | bash '$REPO_ROOT/bin/agent-secrets' add EMPTY_THREE"
  [ "$status" -eq 2 ]
  [ -z "$output" ]
}

@test "add, list: AGSEC_PARSE_ONLY exits after parsing, before the store is read" {
  # No setup_store: a store read would exit 1.
  run env AGSEC_PARSE_ONLY=1 bash "$REPO_ROOT/bin/agent-secrets" add MY_KEY </dev/null
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run env AGSEC_PARSE_ONLY=1 bash "$REPO_ROOT/bin/agent-secrets" add MY_KEY extra </dev/null
  [ "$status" -eq 2 ]
  run env AGSEC_PARSE_ONLY=1 bash "$REPO_ROOT/bin/agent-secrets" list --json
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run env AGSEC_PARSE_ONLY=1 bash "$REPO_ROOT/bin/agent-secrets" list --bogus
  [ "$status" -eq 2 ]
}

@test "list --json is compact when piped and leaves stderr empty" {
  setup_store
  printf %s fake-placeholder | agsec add "$FAKE_NAME" >/dev/null 2>&1
  run --separate-stderr agsec list --json
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 1 ]
  jq -e 'type=="array" and (map(.name) | index("'"$FAKE_NAME"'") != null)' <<<"$output" >/dev/null
  [ -z "$stderr" ]
}

@test "list --format json (space form) still exits 2" {
  setup_store
  run --separate-stderr agsec list --format json
  [ "$status" -eq 2 ]
  [ -z "$output" ]
}

@test "list --format=json still works, leaves stderr empty, and matches list --json" {
  setup_store
  run --separate-stderr agsec list --json
  [ "$status" -eq 0 ]
  local want="$output"
  run --separate-stderr agsec list --format=json
  [ "$status" -eq 0 ]
  [ "$output" = "$want" ]
  [ -z "$stderr" ]                                      # the deprecation is queued, not printed, in JSON mode
  # The text alias still works and says once, on stderr, that it is deprecated.
  run --separate-stderr agsec list --format=text
  [ "$status" -eq 0 ]
  [[ "$output" == *"$AGENT_SECRETS_CANARY_NAME"* ]] || return 1
  [ "$(printf '%s\n' "$stderr" | grep -c deprecated)" -eq 1 ]
}

@test "list --format=json --bogus: exit 2, empty stdout, one JSON error line with reason usage" {
  setup_store
  run --separate-stderr agsec list --format=json --bogus
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [ "$(printf '%s\n' "$stderr" | wc -l | tr -d ' ')" -eq 1 ]
  jq -e '.reason=="usage"' <<<"$stderr" >/dev/null
}

@test "list on an undecryptable store exits 1 with nothing on stdout (text and --json)" {
  setup_store
  _swap_age_key
  run --separate-stderr agsec list
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"Couldn't decrypt the store"* ]] || return 1
  run --separate-stderr agsec list --json
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [ "$(printf '%s\n' "$stderr" | wc -l | tr -d ' ')" -eq 1 ]
  jq -e '.reason=="undecryptable"' <<<"$stderr" >/dev/null
}

@test "add in every mode: hidden prompt whenever stdin is a terminal, NAME alone on stdout" {
  setup_store
  local m cmd=(bash "$REPO_ROOT/bin/agent-secrets" add MM_ADD)
  # A terminal stdin gets the hidden prompt even under CI=1 or AGENT_SECRETS_NONINTERACTIVE=1; the pty
  # answers with EOF, so the empty value is refused.
  for m in tty noninteractive-tty ci-tty; do
    mm_run "$m" -- "${cmd[@]}"
    [ "$mm_status" -eq 2 ] || { echo "mode $m: status $mm_status"; return 1; }
    [[ "$mm_pty" == *"Value for MM_ADD"* ]] || { echo "mode $m: $mm_pty"; return 1; }
    [[ "$mm_pty" == *"NON-EMPTY"* ]] || { echo "mode $m: $mm_pty"; return 1; }
  done
  mm_run stdout-redirected -- "${cmd[@]}"
  [ "$mm_status" -eq 2 ]
  [ -z "$mm_stdout" ]
  [[ "$mm_pty" == *"Value for MM_ADD"* ]] || return 1
  MM_INPUT=fake-placeholder mm_run stdin-piped -- "${cmd[@]}"
  [ "$mm_status" -eq 0 ]
  [ "$mm_stdout" = MM_ADD ]
  [[ "$mm_stderr" == *"stored MM_ADD"* ]] || return 1
  [[ "$mm_stderr" != *"Value for"* ]] || return 1
  [[ "$mm_stderr$mm_stdout" != *fake-placeholder* ]] || return 1
  mm_run agent -- bash "$REPO_ROOT/bin/agent-secrets" add MM_AGENT
  [ "$mm_status" -eq 2 ]
  [ -z "$mm_stdout" ]
  [[ "$mm_stderr" != *"Value for"* ]] || return 1
  [[ "$mm_stderr" == *"EXISTING variable"* ]] || return 1          # the in-session empty-value refusal
  # add has no --json, so json-tty is a usage error.
  mm_run json-tty -- bash "$REPO_ROOT/bin/agent-secrets" add --json MM_JSON
  [ "$mm_status" -eq 2 ]
  [[ "$mm_pty" == *"Unknown option '--json' for add."* ]] || return 1
  [[ "$mm_pty" != *"Value for"* ]] || return 1
}

@test "list in every mode: names on stdout, nothing on stderr, pretty JSON on a terminal" {
  setup_store
  local m cmd=(bash "$REPO_ROOT/bin/agent-secrets" list)
  for m in tty noninteractive-tty ci-tty; do
    mm_run "$m" -- "${cmd[@]}"
    [ "$mm_status" -eq 0 ] || { echo "mode $m: status $mm_status"; return 1; }
    [[ "$mm_pty" == *"Secrets (names only"* ]] || { echo "mode $m: $mm_pty"; return 1; }
    [[ "$mm_pty" == *"$AGENT_SECRETS_CANARY_NAME"* ]] || { echo "mode $m: $mm_pty"; return 1; }
  done
  mm_run stdout-redirected -- "${cmd[@]}"
  [ "$mm_status" -eq 0 ]
  [[ "$mm_stdout" == *"$AGENT_SECRETS_CANARY_NAME"* ]] || return 1
  [[ "$mm_pty" != *"$AGENT_SECRETS_CANARY_NAME"* ]] || return 1
  for m in stdin-piped agent; do
    mm_run "$m" -- "${cmd[@]}"
    [ "$mm_status" -eq 0 ] || { echo "mode $m: status $mm_status"; return 1; }
    [[ "$mm_stdout" == *"$AGENT_SECRETS_CANARY_NAME"* ]] || { echo "mode $m: $mm_stdout"; return 1; }
    [ -z "$mm_stderr" ] || { echo "mode $m: $mm_stderr"; return 1; }
  done
  mm_run json-tty -- bash "$REPO_ROOT/bin/agent-secrets" list --json
  [ "$mm_status" -eq 0 ]
  # jq's pretty spacing; an older jq colors a terminal even under NO_COLOR, so strip SGR first.
  [[ "$(printf '%s' "$mm_pty" | perl -pe 's/\e\[[0-9;]*m//g')" == *"\"name\": \"$AGENT_SECRETS_CANARY_NAME\""* ]] || return 1
}

# Task 1.4 (R§4.3, R§4.8): _store_recipients refuses a set that would weaken or strand the store, and
# leaves the live store untouched when it does.
_add_refused() {  # MESSAGE-FRAGMENT — add must fail naming it, store unchanged
  local store="$AGENT_SECRETS_HOME/.config/secrets/secrets.env" before
  before="$(shasum -a 256 "$store")"
  run bash -c "printf '%s' fake-value | bash '$REPO_ROOT/bin/agent-secrets' add REFUSED_ONE"
  [ "$status" -ne 0 ] || return 1
  [[ "$output" == *"$1"* ]] || return 1
  [[ "$output" == *"Fix:"* ]] || return 1
  [ "$(shasum -a 256 "$store")" = "$before" ]
}

@test "add refuses a post-quantum age.pub beside a classical recovery.pub" {
  setup_store
  age-keygen -pq=false -o "$BATS_TEST_TMPDIR/c.key" 2>/dev/null
  age-keygen -y "$BATS_TEST_TMPDIR/c.key" >"$AGENT_SECRETS_HOME/.config/secrets/recovery.pub"
  _add_refused "must not mix post-quantum and classical"
}

@test "add refuses an age.pub that is not the public key of age.key" {
  setup_store
  age-keygen -pq -o "$BATS_TEST_TMPDIR/other.key" 2>/dev/null
  age-keygen -y "$BATS_TEST_TMPDIR/other.key" >"$AGENT_SECRETS_HOME/.config/secrets/age.pub"
  _add_refused "is not the public key of"
}

@test "add refuses an age.pub holding more than one line" {
  setup_store
  age-keygen -y "$(agsec_age_key_file)" >>"$AGENT_SECRETS_HOME/.config/secrets/age.pub"
  _add_refused "more than one line"
}

@test "a classical store keeps working: add succeeds with both keys classical" {
  setup_store classical
  run bash -c "printf '%s' fake-value | bash '$REPO_ROOT/bin/agent-secrets' add CLASSIC_OK"
  [ "$status" -eq 0 ]
  run grep -c '^sops_age__list_[0-9]*__map_recipient=age1pq1' "$AGENT_SECRETS_HOME/.config/secrets/secrets.env"
  [ "$output" -eq 0 ]
}

# 2026-12-06 review P2: sops takes extra key groups from SOPS_PGP_FP, SOPS_KMS_ARN, SOPS_VAULT_URIS … on
# every encrypt, whatever --config says. A Vault URI on loopback port 9 (refused, nothing external) makes
# an encrypt that reads it fail; one that ignores it succeeds with age stanzas only.
@test "add ignores sops key-source variables in the caller's environment (Vault, PGP, KMS, keyservice)" {
  setup_store
  run bash -c "printf '%s' '$FAKE_VALUE' | SOPS_VAULT_URIS=http://127.0.0.1:9/v1/transit/keys/x \
    SOPS_KEYSERVICE=tcp://127.0.0.1:9 SOPS_PGP_FP=0000000000000000000000000000000000000000 \
    GNUPGHOME='$BATS_TEST_TMPDIR' bash '$REPO_ROOT/bin/agent-secrets' add ENV_SOURCES"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local store="$AGENT_SECRETS_HOME/.config/secrets/secrets.env"
  [ "$(grep -c '^sops_[a-z0-9_]*__list_' "$store")" -eq "$(grep -c '^sops_age__list_' "$store")" ]
}

@test "the ciphertext assertion refuses a store wrapped to a non-age key group" {
  setup_store
  local cfg="$AGENT_SECRETS_HOME/.config/secrets"
  printf 'X=v\n' >"$BATS_TEST_TMPDIR/plain"
  _store_encrypt "$(_store_recipients)" "$BATS_TEST_TMPDIR/plain" "$BATS_TEST_TMPDIR/out"
  _store_assert_ciphertext "$BATS_TEST_TMPDIR/plain" "$BATS_TEST_TMPDIR/out"
  printf 'sops_pgp__list_0__map_fp=0123456789ABCDEF\n' >>"$BATS_TEST_TMPDIR/out"
  run _store_assert_ciphertext "$BATS_TEST_TMPDIR/plain" "$BATS_TEST_TMPDIR/out"
  [ "$status" -ne 0 ]
  [ "$(store_foreign_key_groups "$BATS_TEST_TMPDIR/out")" -eq 1 ]
  [ "$(store_foreign_key_groups "$cfg/secrets.env")" -eq 0 ]
}

# 2026-12-06 review P14: recovery.pub must be one recipient the store is already wrapped to.
@test "add refuses a recovery.pub the store is not wrapped to (it would replace the saved recovery key)" {
  setup_store
  age-keygen -pq -o "$BATS_TEST_TMPDIR/r2.key" 2>/dev/null
  age-keygen -y "$BATS_TEST_TMPDIR/r2.key" >"$AGENT_SECRETS_HOME/.config/secrets/recovery.pub"
  _add_refused "is not a recipient of your store"
}

@test "add refuses a recovery.pub holding two keys, as two lines or as a comma list" {
  setup_store
  local rec="$AGENT_SECRETS_HOME/.config/secrets/recovery.pub" r c
  r="$(tr -d '[:space:]' <"$rec")"
  age-keygen -pq=false -o "$BATS_TEST_TMPDIR/c.key" 2>/dev/null; c="$(age-keygen -y "$BATS_TEST_TMPDIR/c.key")"
  printf '%s,%s\n' "$r" "$c" >"$rec"
  _add_refused "holds more than one key"
  printf '%s\n%s\n' "$r" "$r" >"$rec"
  _add_refused "holds more than one key"
}

@test "add names a key file holding two private keys instead of calling age.pub stale" {
  setup_store
  age-keygen -pq -o "$BATS_TEST_TMPDIR/x.key" 2>/dev/null
  grep '^AGE-SECRET-KEY-' "$BATS_TEST_TMPDIR/x.key" >>"$AGENT_SECRETS_HOME/.config/secrets/age.key"
  _add_refused "holds more than one private key"
}

@test "an inherited tracing shell option never traces a secret value (add) or a key line (run)" {
  setup_store
  # `env`: inside bash, SHELLOPTS is readonly, so a bare prefix assignment would not reach the child.
  local opts=xtrace
  run bash -c "printf '%s' '$FAKE_VALUE' | env SHELLOPTS=$opts bash '$REPO_ROOT/bin/agent-secrets' add TRACED_ONE 2>&1"
  [ "$status" -eq 0 ] || { echo "$output" | tail -3; return 1; }
  [[ "$output" != *"$FAKE_VALUE"* ]] || return 1
  run bash -c "env SHELLOPTS=$opts bash '$REPO_ROOT/bin/agent-secrets' run -- true 2>&1"
  [[ "$output" != *"AGE-SECRET-KEY-"* ]] || return 1
}

@test "store_any_hybrid uses the key-class rule: age1tagpq1 and a padded line both count" {
  setup_store classical
  store_any_hybrid && return 1
  printf '  age1pq1%s\n' "$(printf 'q%.0s' $(seq 60))" >"$AGENT_SECRETS_HOME/.config/secrets/recovery.pub"
  store_any_hybrid
  printf 'age1tagpq1%s\n' "$(printf 'q%.0s' $(seq 60))" >"$AGENT_SECRETS_HOME/.config/secrets/recovery.pub"
  store_any_hybrid
}

@test "every sops key-source variable sops encrypt reads is unset for the store's encrypts (S10)" {
  setup_store
  local v body; body="$(declare -f _store_sops_encrypt_env)"
  for v in $(sops encrypt --help 2>&1 | grep -o '\$SOPS_[A-Z_]*' | tr -d '$' | sort -u); do
    case "$v" in SOPS_AGE_RECIPIENTS|SOPS_PGP_FP|SOPS_KMS_ARN|SOPS_GCP_KMS_IDS|SOPS_AZURE_KEYVAULT_URLS|SOPS_VAULT_URIS|SOPS_HUAWEICLOUD_KMS_IDS|SOPS_KEYSERVICE|SOPS_ENABLE_LOCAL_KEYSERVICE) ;;
      *) continue ;; esac
    [[ "$body" == *"-u $v "* ]] || { echo "not unset: $v"; return 1; }
  done
}

@test "store_any_hybrid sees a post-quantum key on a last line with no newline (S7)" {
  setup_store classical
  printf 'age1pq1%s' "$(printf 'q%.0s' $(seq 60))" >"$AGENT_SECRETS_HOME/.config/secrets/recovery.pub"
  store_any_hybrid
}

@test "the ciphertext check holds on a large store whose plaintext line comes first (no SIGPIPE fail-open)" {
  setup_store
  local f="$BATS_TEST_TMPDIR/big" line i
  line="$(grep '^[A-Z]' "$AGENT_SECRETS_HOME/.config/secrets/secrets.env" | grep '=ENC\[' | head -1 | sed 's/^[^=]*=//')"
  { printf 'OLD_unencrypted=dummy-plain-value\n'
    for i in $(seq 1 1500); do printf 'N%s=%s\n' "$i" "$line"; done
    grep '^sops_' "$AGENT_SECRETS_HOME/.config/secrets/secrets.env"; } >"$f"
  [ "$(wc -c <"$f")" -gt 150000 ]
  for i in 1 2 3 4 5; do
    run store_file_is_ciphertext "$f"
    [ "$status" -ne 0 ] || { echo "passed on run $i"; return 1; }
  done
}

# Round 8 (R8-R1): an add killed by SIGQUIT (Ctrl-\, which bash 3.2 does not survive) or uncatchably must not
# leave the whole store's plaintext behind; the next add sweeps a leftover and doctor names one.
@test "add shreds its plaintext temp on SIGQUIT, the next add sweeps a leftover, doctor names one (R8-R1)" {
  setup_store
  printf 'v-existing-1\n' | agsec add EXISTING_ONE >/dev/null 2>&1
  local cfg; cfg="$(agsec_config_dir)"; local sb="$BATS_TEST_TMPDIR/slow"; mkdir -p "$sb"
  local real; real="$(command -v sops)"
  printf '#!/bin/sh\ncase " $* " in *" decrypt "*|*" -d "*) : >"%s/decrypting"; sleep 3 ;; esac\nexec "%s" "$@"\n' "$sb" "$real" >"$sb/sops"
  chmod +x "$sb/sops"
  printf 'v-new-2' >"$BATS_TEST_TMPDIR/val"
  # A background job of a non-interactive shell starts with QUIT ignored; put it back to the default first.
  PATH="/bin:$sb:$PATH" /usr/bin/perl -e '$SIG{QUIT}="DEFAULT"; exec @ARGV' /bin/bash "$REPO_ROOT/bin/agent-secrets" add NEW_TWO \
    <"$BATS_TEST_TMPDIR/val" >/dev/null 2>&1 &
  local pid=$! i
  for i in $(seq 1 100); do [ -e "$sb/decrypting" ] && break; sleep 0.1; done
  [ -e "$sb/decrypting" ] || { echo "decrypt never started"; return 1; }
  kill -QUIT "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null || true
  sleep 3
  [ -z "$(ls -A "$cfg" | grep -E '^\.agsec(-add)?\.')" ] || { echo "plaintext temp left: $(ls -A "$cfg")"; return 1; }
  # An uncatchable death (SIGKILL) leaves one: doctor names it, the next add sweeps it.
  printf 'EXISTING_ONE=v-existing-1\n' >"$cfg/.agsec-add.Zz9Yy8"
  run bash "$REPO_ROOT/bin/agent-secrets" doctor --summary
  [[ "$output" == *"plaintext leftover"* ]] || { echo "$output"; return 1; }
  printf 'v3' | agsec add THIRD >/dev/null 2>&1
  [ ! -e "$cfg/.agsec-add.Zz9Yy8" ]
}

@test "the ciphertext check refuses a store holding a NUL byte, which could hide a plaintext line (R8-S1)" {
  setup_store
  local f; f="$(agsec_store_file)"
  run bash -c ". '$REPO_ROOT/lib/common.sh'; . '$REPO_ROOT/lib/store.sh'; store_file_is_ciphertext '$f'"
  [ "$status" -eq 0 ]
  printf '\000PLAIN_ONE=not-encrypted\n' >>"$f"
  run bash -c ". '$REPO_ROOT/lib/common.sh'; . '$REPO_ROOT/lib/store.sh'; store_file_is_ciphertext '$f'"
  [ "$status" -ne 0 ]
}

# Round 9 (R9-R1): an add's live plaintext temp is not "a leftover" while it holds the store lock, and if the
# temp is deleted mid-add anyway, add refuses instead of re-encrypting the store to the new entry alone.
@test "doctor does not flag a running add's temp, and an add whose temp vanishes refuses with the store intact (R9-R1)" {
  setup_store
  printf 'v-one' | agsec add KEEP_ONE >/dev/null 2>&1; printf 'v-two' | agsec add KEEP_TWO >/dev/null 2>&1
  local cfg sb real; cfg="$(agsec_config_dir)"; sb="$BATS_TEST_TMPDIR/slow"; mkdir -p "$sb"; real="$(command -v sops)"
  # The decrypt holds until the test says go (bounded at 60 s), so doctor and the delete below land while
  # the add still holds its temp, whatever the machine's load.
  printf '#!/bin/sh\ncase " $* " in *" -d "*) : >"%s/decrypting"; i=0; while [ ! -e "%s/go" ] && [ "$i" -lt 600 ]; do sleep 0.1; i=$((i+1)); done ;; esac\nexec "%s" "$@"\n' "$sb" "$sb" "$real" >"$sb/sops"
  chmod +x "$sb/sops"
  printf 'v-new' >"$BATS_TEST_TMPDIR/val"
  PATH="$sb:$PATH" bash "$REPO_ROOT/bin/agent-secrets" add NEW_ONE <"$BATS_TEST_TMPDIR/val" >"$BATS_TEST_TMPDIR/add.out" 2>&1 &
  local pid=$! i
  for i in $(seq 1 100); do [ -e "$sb/decrypting" ] && break; sleep 0.1; done
  [ -e "$sb/decrypting" ] || { echo "decrypt never started"; return 1; }
  run bash "$REPO_ROOT/bin/agent-secrets" doctor --summary
  [[ "$output" != *"plaintext leftover"* ]] || { echo "flagged a live temp: $output"; return 1; }
  rm -f "$cfg"/.agsec-add.*                                       # what following that advice would do
  : >"$sb/go"
  local rc=0; wait "$pid" || rc=$?
  [ "$rc" -ne 0 ] || { echo "add reported success: $(cat "$BATS_TEST_TMPDIR/add.out")"; return 1; }
  run agsec list
  [[ "$output" == *KEEP_ONE* ]] && [[ "$output" == *KEEP_TWO* ]] || { echo "store lost entries: $output"; return 1; }
}

# Round 10 (R10-R1): an add that dies uncatchably leaves its lock beside its plaintext temp. A lock whose pid
# is dead must not hide the leftover row (only a live holder's temp is skipped).
@test "doctor names a plaintext leftover beside the stale lock a killed add leaves (R10-R1)" {
  setup_store
  local cfg; cfg="$(agsec_config_dir)"
  printf 'KEEP_ONE=v-one\n' >"$cfg/.agsec-add.Qq1Ww2"
  mkdir "$cfg/.store.lock"; sh -c 'exit 0' & local dead=$!; wait "$dead"
  printf '%s\n' "$dead" >"$cfg/.store.lock/pid"
  run bash "$REPO_ROOT/bin/agent-secrets" doctor --summary
  [[ "$output" == *"plaintext leftover"* ]] || { echo "$output"; return 1; }
  printf '%s\n' "$$" >"$cfg/.store.lock/pid"                   # a live holder: its temp is not a leftover
  run bash "$REPO_ROOT/bin/agent-secrets" doctor --summary
  [[ "$output" != *"plaintext leftover"* ]] || { echo "$output"; return 1; }
}

# Round 11 (R11-X1, R11-R1, R11-R3): values are bytes. A value that is not valid UTF-8 must not cut the name
# list short in a UTF-8 locale (macOS sed stopped there), nor trip add's entry count.
@test "a stored value that is not valid UTF-8 hides no later name, and add still counts right (R11-X1)" {
  setup_store
  printf 'caf\351' | agsec add BAD_BYTES >/dev/null 2>&1
  printf 'v-later' | agsec add LATER_ONE >/dev/null 2>&1
  run env LC_ALL=en_US.UTF-8 LANG=en_US.UTF-8 bash -c ". '$REPO_ROOT/lib/common.sh'; . '$REPO_ROOT/lib/store.sh'; store_has LATER_ONE"
  [ "$status" -eq 0 ] || { echo "LATER_ONE read as not stored"; return 1; }
  printf '\351tic' >"$BATS_TEST_TMPDIR/v"
  run env LC_ALL=en_US.UTF-8 LANG=en_US.UTF-8 bash "$REPO_ROOT/bin/agent-secrets" add FIRST_BYTE_BAD <"$BATS_TEST_TMPDIR/v"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  run env LC_ALL=en_US.UTF-8 LANG=en_US.UTF-8 bash "$REPO_ROOT/bin/agent-secrets" list
  [[ "$output" == *LATER_ONE* ]] && [[ "$output" == *FIRST_BYTE_BAD* ]] || { echo "$output"; return 1; }
}

# Round 13 (R13-R3): the store file's recipient lines are read with sed too; a hand-edited name holding a
# byte that is not valid UTF-8 must not stop that read in a UTF-8 locale.
@test "the recorded recipients are read in full past a non-UTF-8 byte in the store file (R13-R3)" {
  setup_store
  local f; f="$(agsec_store_file)"; local want
  want="$(bash -c ". '$REPO_ROOT/lib/common.sh'; . '$REPO_ROOT/lib/store.sh'; store_recorded_recipients")"
  { printf 'BAD\377NAME=ENC[x]\n'; cat "$f"; } >"$f.new"; mv "$f.new" "$f"
  run env LC_ALL=en_US.UTF-8 LANG=en_US.UTF-8 bash -c ". '$REPO_ROOT/lib/common.sh'; . '$REPO_ROOT/lib/store.sh'; store_recorded_recipients"
  [ "$output" = "$want" ] || { echo "got: $output"; return 1; }
}

# Round 14 (R14-K2): the foreign key-group count reads the store file with sed too; a non-UTF-8 name line
# must not hide a KMS group after it in a UTF-8 locale.
@test "a foreign key group after a non-UTF-8 line is still counted, in a UTF-8 locale (R14-K2)" {
  setup_store
  local f="$BATS_TEST_TMPDIR/s.env"
  { printf 'BAD\377NAME=ENC[x]\n'; printf 'sops_kms__list_0__map_arn=arn:aws:kms:x\n'; } >"$f"
  run env LC_ALL=en_US.UTF-8 LANG=en_US.UTF-8 bash -c ". '$REPO_ROOT/lib/common.sh'; . '$REPO_ROOT/lib/store.sh'; store_foreign_key_groups '$f'"
  [ "$output" = 1 ] || { echo "got: $output"; return 1; }
}

@test "re-adding a NAME refreshes its rotate_by and keeps the row's other fields (Q3)" {
  setup_store
  printf '%s' "$FAKE_VALUE" | agsec add "$FAKE_NAME"
  local man; man="$(agsec_manifest_toml)"
  store_manifest_set_sharing "$FAKE_NAME" shared_with="age1fingerprint" direction="sent"
  awk -v n="$FAKE_NAME" '/^name = "/{ t = ($0 == "name = \"" n "\"") }
    t && /^rotate_by = /{ $0 = "rotate_by = \"2020-01-01\"" } { print }' "$man" >"$man.tmp"
  mv "$man.tmp" "$man"
  run grep -c 'rotate_by = "2020-01-01"' "$man"; [ "$output" = 1 ]
  printf '%s' "${FAKE_VALUE}_rotated" | agsec add "$FAKE_NAME"
  local want; want="$(date -v+"${AGENT_SECRETS_ROTATE_DAYS_DEFAULT}"d +%F)"
  run awk -v n="$FAKE_NAME" '/^name = "/{ t = ($0 == "name = \"" n "\"") } t' "$man"
  [[ "$output" == *"rotate_by = \"$want\""* ]] || return 1
  [[ "$output" == *'shared_with = "age1fingerprint"'* ]] || return 1
  [[ "$output" == *'direction = "sent"'* ]] || return 1
  run grep -c "name = \"$FAKE_NAME\"" "$man"; [ "$output" = 1 ]
  run grep -c '2020-01-01' "$man"; [ "$output" = 0 ]
}

# A manifest.toml symlinked into a dotfiles repo stays a link through a rotation: the rewrite lands in
# the file it points to, which keeps its own mode, so the tracked copy carries the new rotate_by.
@test "re-adding a NAME keeps a symlinked manifest.toml a link and writes through to its target" {
  setup_store
  printf '%s' "$FAKE_VALUE" | agsec add "$FAKE_NAME"
  local man real; man="$(agsec_manifest_toml)"; real="$AGENT_SECRETS_HOME/dotfiles/manifest.toml"
  mkdir -p "$(dirname "$real")"; mv "$man" "$real"; chmod 644 "$real"; ln -s "$real" "$man"
  awk -v n="$FAKE_NAME" '/^name = "/{ t = ($0 == "name = \"" n "\"") }
    t && /^rotate_by = /{ $0 = "rotate_by = \"2020-01-01\"" } { print }' "$real" >"$real.tmp"
  cat "$real.tmp" >"$real"; rm -f "$real.tmp"
  printf '%s' "${FAKE_VALUE}_rotated" | agsec add "$FAKE_NAME"
  [ -L "$man" ] || { echo "manifest.toml is no longer a symlink: $(ls -l "$man")"; return 1; }
  [ "$(stat -f %Lp "$real")" = 644 ] || { echo "target mode changed: $(stat -f %Lp "$real")"; return 1; }
  local want; want="$(date -v+"${AGENT_SECRETS_ROTATE_DAYS_DEFAULT}"d +%F)"
  grep -q "rotate_by = \"$want\"" "$real" || { echo "target not updated:"; cat "$real"; return 1; }
  run grep -c '2020-01-01' "$real"; [ "$output" = 0 ]
}

# An add that cannot write its decrypted copy (here: the append hits a file-size limit) cleans up its
# plaintext temp and releases the store lock before it fails.
@test "an add whose decrypted-copy write fails leaves no plaintext temp and no store lock" {
  setup_store
  local cfg; cfg="$(agsec_config_dir)"
  head -c 8000 /dev/zero | LC_ALL=C tr '\0' a >"$BATS_TEST_TMPDIR/val"   # longer than the limit below
  # 2 KiB: the decrypted store fits, the store plus this value does not. XFSZ ignored, so the write
  # gets EFBIG instead of the signal.
  run bash -c "ulimit -f 2; trap '' XFSZ; bash '$REPO_ROOT/bin/agent-secrets' add BIG_ONE <'$BATS_TEST_TMPDIR/val'"
  [ "$status" -ne 0 ] || { echo "add reported success: $output"; return 1; }
  [ -z "$(ls -A "$cfg" | grep -E '^\.agsec-add\.')" ] || { echo "plaintext temp left: $(ls -A "$cfg")"; return 1; }
  [ ! -e "$cfg/.store.lock" ] || { echo "store lock left: $output"; return 1; }
  run agsec list
  [[ "$output" != *BIG_ONE* ]] || return 1
}

# Core review F1: the manifest row is written after the store commit. A manifest that cannot be appended to
# must not turn a stored secret into exit 1, and must not leave the store lock behind.
@test "add whose manifest row cannot be written still exits 0, prints NAME and releases the lock (core F1)" {
  setup_store
  local cfg man; cfg="$(agsec_config_dir)"; man="$(agsec_manifest_toml)"
  chmod 444 "$man"
  # root ignores the mode bits: make the file immutable instead, and skip where neither works.
  if ( : >>"$man" ) 2>/dev/null; then chattr +i "$man" 2>/dev/null || true; fi
  if ( : >>"$man" ) 2>/dev/null; then skip "cannot make manifest.toml unwritable here"; fi
  run --separate-stderr bash -c "printf %s fake-placeholder | bash '$REPO_ROOT/bin/agent-secrets' add MANIFEST_RO"
  chattr -i "$man" 2>/dev/null || true; chmod 600 "$man"
  [ "$status" -eq 0 ] || { echo "exit $status: $stderr"; return 1; }
  [ "$output" = MANIFEST_RO ]
  [[ "$stderr" == *"could not update manifest.toml"* ]] || { echo "$stderr"; return 1; }
  [[ "$stderr" == *"stored MANIFEST_RO"* ]] || { echo "$stderr"; return 1; }
  [[ "$stderr$output" != *fake-placeholder* ]] || return 1
  [ ! -e "$cfg/.store.lock" ] || { echo "store lock left behind"; return 1; }
  run agsec list
  [[ "$output" == *MANIFEST_RO* ]] || return 1
}

@test "add with no NAME exits 2 with its usage line, stdout empty" {
  setup_store
  run --separate-stderr bash -c "printf x | bash '$REPO_ROOT/bin/agent-secrets' add"
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" == *"usage: agent-secrets add <NAME>"* ]] || return 1
}

@test "add before setup exits 1 naming setup, creates no store, and never echoes the piped value" {
  # No setup_store.
  run --separate-stderr bash -c "printf '%s' '$FAKE_VALUE' | bash '$REPO_ROOT/bin/agent-secrets' add $FAKE_NAME"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"no store yet"*"agent-secrets setup"* ]] || return 1
  [[ "$stderr" != *"$FAKE_VALUE"* ]] || return 1
  [ ! -e "$(agsec_store_file)" ]
  [ ! -e "$(agsec_manifest_toml)" ]
}

@test "add inside an agent session reminds on stderr to pipe from a variable, still stores, NAME alone on stdout" {
  setup_store
  run --separate-stderr env CLAUDECODE=1 bash -c "printf '%s' '$FAKE_VALUE' | bash '$REPO_ROOT/bin/agent-secrets' add $FAKE_NAME"
  [ "$status" -eq 0 ]
  [ "$output" = "$FAKE_NAME" ]
  [[ "$stderr" == *"inside an agent session"*"pipe the value from a variable"* ]] || return 1
  [[ "$stderr$output" != *"$FAKE_VALUE"* ]] || return 1
  store_has "$FAKE_NAME"
}

@test "add ANTHROPIC_API_KEY with no apiKeyHelper wrapper stores the key, explains, and writes no settings.json" {
  # setup never ran its wire screen: the wiring step must not turn a successful store into a failure.
  setup_store
  run --separate-stderr bash -c "printf '%s' '$FAKE_VALUE' | bash '$REPO_ROOT/bin/agent-secrets' add ANTHROPIC_API_KEY"
  [ "$status" -eq 0 ]
  [ "$output" = ANTHROPIC_API_KEY ]
  [[ "$stderr" == *"apiKeyHelper wrapper missing"*"agent-secrets setup"* ]] || return 1
  [[ "$stderr" != *"$FAKE_VALUE"* ]] || return 1
  [ ! -e "$AGENT_SECRETS_HOME/.claude/settings.json" ]
  store_has ANTHROPIC_API_KEY
}

@test "list before setup: a note and exit 0 in text; [] and empty stderr with --json" {
  run --separate-stderr agsec list
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [[ "$stderr" == *"no secrets yet"*"agent-secrets add"* ]] || return 1
  run --separate-stderr agsec list --json
  [ "$status" -eq 0 ]
  [ "$output" = "[]" ]
  [ -z "$stderr" ]
}

@test "list: a positional, before or after --, is a usage error that prints no token; a bare -- is fine" {
  setup_store
  local tok=sk-live-NOT_A_NAME_42
  run --separate-stderr agsec list "$tok"
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" == *"Unexpected argument for list."* ]] || return 1
  [[ "$stderr" != *"$tok"* ]] || return 1
  run --separate-stderr agsec list -- "$tok"
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" != *"$tok"* ]] || return 1
  run --separate-stderr agsec list --
  [ "$status" -eq 0 ]
  [[ "$output" == *"$AGENT_SECRETS_CANARY_NAME"* ]] || return 1
}

@test "list --json with a stray positional is a JSON usage error on stderr, stdout empty" {
  setup_store
  run --separate-stderr agsec list --json extra
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  printf '%s' "$stderr" | jq -e '.status == "error" and .reason == "usage" and (.next[0].argv == ["agent-secrets","list","--help"])' >/dev/null
}

@test "run before setup exits 1 naming setup and never launches the command" {
  local marker="$AGENT_SECRETS_HOME/launched"
  run --separate-stderr agsec run -- touch "$marker"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"no store found"*"agent-secrets setup"* ]] || return 1
  [ ! -e "$marker" ]
}

@test "run with a bare word before -- (or no -- at all) exits 2 with the usage that shows where -- goes" {
  setup_store
  local marker="$AGENT_SECRETS_HOME/launched"
  run --separate-stderr agsec run touch "$marker"
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" == *"usage: agent-secrets run [--no-egress] -- <cmd>"* ]] || return 1
  run --separate-stderr agsec run --no-egress touch -- "$marker"
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"usage: agent-secrets run"* ]] || return 1
  run --separate-stderr agsec run
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"usage: agent-secrets run"* ]] || return 1
  [ ! -e "$marker" ]
}

# F3: a failing add unlocks and then says why. Its signal traps unlock too, so with them still armed a signal in
# that window removed the lock another process had just taken. Here agsec_die is that window: another process
# takes the lock, then a TERM arrives. The caller's own handler (receive has one) must be back by then.
@test "a signal while a failing add stops does not remove another process's lock (F3)" {
  setup_store
  local lock out="$BATS_TEST_TMPDIR/out" fault; lock="$(agsec_config_dir)/.store.lock"
  for fault in _store_decrypt agsec_tmp_sibling _store_encrypt _store_assert_ciphertext agsec_commit; do
    # shellcheck disable=SC2016  # expanded by the inner bash
    printf 'v' | bash -c '. "$REPO_ROOT/lib/common.sh"; . "$REPO_ROOT/lib/keychain.sh"; . "$REPO_ROOT/lib/store.sh"
      other="$2"; eval "$1() { return 1; }"
      agsec_die() { mkdir "$other" || echo "still locked"; echo other >"$other/pid"; kill -TERM $$; exit 1; }
      trap "echo caller; exit 143" TERM
      store_add NEW_ONE' _ "$fault" "$lock" >"$out" 2>&1 || true
    [ "$(cat "$lock/pid" 2>/dev/null)" = other ] || { echo "$fault: the other lock is gone"; cat "$out"; return 1; }
    [ "$(cat "$out")" = caller ] || { echo "$fault:"; cat "$out"; return 1; }
    [ -z "$(compgen -G "$(agsec_config_dir)/.agsec-add.*" || true)" ] || { echo "$fault: plaintext left"; return 1; }
    rm -rf "$lock"
  done
}

# F3, the handlers themselves: a second signal while the first one's handler stops (a closed terminal sends more
# than one) must not unlock again.
@test "a second signal while add stops for the first does not remove another process's lock (F3)" {
  setup_store
  local lock; lock="$(agsec_config_dir)/.store.lock"
  # shellcheck disable=SC2016  # expanded by the inner bash
  printf 'v' | bash -c '. "$REPO_ROOT/lib/common.sh"; . "$REPO_ROOT/lib/keychain.sh"; . "$REPO_ROOT/lib/store.sh"
    other="$1"; _store_encrypt() { kill -TERM $$; }
    agsec_unlock() {
      rm -f "$1/pid" "$1/started"; rmdir "$1" || return 0
      [ -z "${once:-}" ] || return 0
      once=1; mkdir "$other"; echo other >"$other/pid"; kill -HUP $$
    }
    store_add NEW_ONE' _ "$lock" >/dev/null 2>&1 || true
  [ "$(cat "$lock/pid" 2>/dev/null)" = other ]
}
