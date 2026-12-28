#!/usr/bin/env bats
# tests/doctor.bats — health-check robustness + gates. Names-only, never crashes on missing setup.
bats_require_minimum_version 1.5.0
load test_helper
load mode_matrix

@test "doctor on a bare HOME: all checks names-only, exit 1, no crash, no value" {
  run agsec doctor
  [ "$status" -eq 1 ]
  [[ "$output" == *"[custody]"* ]] || return 1
  [[ "$output" == *"[store]"* ]] || return 1
  [[ "$output" == *"[injection]"* ]] || return 1
}

@test "doctor with a store present: store category goes green" {
  setup_store
  run agsec doctor
  [[ "$output" == *"store"* ]] || return 1
  [[ "$output" == *"present"* ]] || return 1
}

@test "doctor --format=json is valid JSON with no value" {
  setup_store
  run bash -c "bash '$REPO_ROOT/bin/agent-secrets' doctor --format=json | jq -e . >/dev/null && echo VALID"
  [[ "$output" == *"VALID"* ]] || return 1
}

@test "doctor --format=json is the documented OBJECT schema {checks:[{category,status,check,detail}],exit}" {
  setup_store
  # The exact shape lib/help.sh + AGENTS.md promise: an object with a checks[] array + an exit int,
  # each row carrying category/status/check/detail, status ∈ ok|attn|bad. The AGENTS.md recipe
  # (.checks[] | select(.status=="bad")) must be well-typed against it.
  run bash -c "bash '$REPO_ROOT/bin/agent-secrets' doctor --format=json | jq -e '
    (.checks | type == \"array\") and (.exit | type == \"number\") and
    (.checks[0] | has(\"category\") and has(\"status\") and has(\"check\") and has(\"detail\")) and
    ([.checks[].status] | all(. as \$s | [\"ok\",\"attn\",\"bad\"] | index(\$s) != null)) and
    ([.checks[] | select(.status==\"bad\")] | type == \"array\")'"
  [ "$status" -eq 0 ]
}

@test "doctor rejects an unknown flag with a usage error (exit 2)" {
  run bash "$REPO_ROOT/bin/agent-secrets" doctor --bogus
  [ "$status" -eq 2 ]
  [[ "$output" == *"Unknown option"* ]] || return 1
}

@test "doctor --json stays valid JSON when the backup marker holds a newline and a tab" {
  setup_store
  printf 'repo\tone\nsecond line\n' > "$(agsec_config_dir)/backup-repo"
  run bash -c "bash '$REPO_ROOT/bin/agent-secrets' doctor --json 2>/dev/null"
  printf '%s\n' "$output" | jq -e '.checks[] | select(.check=="off-machine backup") | .detail == "configured (repoone)"'
}

@test "doctor --redact prints no home path and no backup repository, in text and in JSON" {
  setup_store
  printf 'secret-owner/secret-repo\n' > "$(agsec_config_dir)/backup-repo"
  : > "$(agsec_config_dir)/.agsec-add.fake"            # a plaintext-leftover row names its path
  run bash -c "bash '$REPO_ROOT/bin/agent-secrets' doctor --redact 2>&1"
  [[ "$output" == *"off-machine backup"* ]] || return 1
  [[ "$output" == *"plaintext leftover"* ]] || return 1
  [[ "$output" == *"~/.config/secrets/.agsec-add.fake"* ]] || return 1
  [[ "$output" != *secret-owner* ]] || return 1
  [[ "$output" != *"$AGENT_SECRETS_HOME"* ]] || return 1
  run bash -c "bash '$REPO_ROOT/bin/agent-secrets' doctor --json --redact 2>/dev/null"
  printf '%s\n' "$output" | jq -e '.checks | length > 0' >/dev/null
  [[ "$output" != *secret-owner* ]] || return 1
  [[ "$output" != *"$AGENT_SECRETS_HOME"* ]] || return 1
}

# A digest of a name or a repository can be matched against a word list, so --redact prints none.
@test "doctor --redact prints no secret name and nothing derived from one, in text and in JSON" {
  setup_store
  printf 'owner/repo\n' > "$(agsec_config_dir)/backup-repo"
  printf 'fake-1' | store_add STRIPE_API_KEY
  printf 'fake-2' | store_add TWILIO_AUTH_TOKEN
  local man d1 d2 d3 fmt; man="$(agsec_manifest_toml)"
  sed 's/^rotate_by = .*/rotate_by = "2020-01-01"/' "$man" > "$man.new"; mv "$man.new" "$man"
  d1="$(printf STRIPE_API_KEY | shasum -a 256 | cut -c1-8)"
  d2="$(printf TWILIO_AUTH_TOKEN | shasum -a 256 | cut -c1-8)"
  d3="$(printf owner/repo | shasum -a 256 | cut -c1-8)"
  for fmt in "" --json; do
    run bash -c "bash '$REPO_ROOT/bin/agent-secrets' doctor --redact $fmt 2>&1"
    [[ "$output" == *"rotation due"* ]] || return 1
    [[ "$output" == *"off-machine backup"* ]] || return 1
    [[ "$output" != *STRIPE_API_KEY* && "$output" != *TWILIO_AUTH_TOKEN* && "$output" != *owner/repo* ]] || return 1
    [[ "$output" != *"$d1"* && "$output" != *"$d2"* && "$output" != *"$d3"* ]] || { echo "digest shown: $output"; return 1; }
    [[ "$output" != *sha256:* ]] || return 1
    # Two rows stay tellable apart.
    [[ "$output" == *"secret 1 "* && "$output" == *"secret 2 "* ]] || return 1
  done
}

@test "doctor --json equals doctor --format=json" {
  setup_store
  run --separate-stderr bash "$REPO_ROOT/bin/agent-secrets" doctor --json
  [ -z "$stderr" ]
  printf '%s\n' "$output" | jq -e 'has("warnings") | not'
  new="$(printf '%s\n' "$output" | jq -S .)"
  run --separate-stderr bash "$REPO_ROOT/bin/agent-secrets" doctor --format=json
  [ -z "$stderr" ]                               # JSON mode: the deprecation rides in the document
  printf '%s\n' "$output" | jq -e '.warnings | length == 1 and .[0].reason == "deprecated"'
  old="$(printf '%s\n' "$output" | jq -S 'del(.warnings)')"
  [ "$new" = "$old" ]
}

@test "doctor --format=text warns once on stderr and keeps stdout text" {
  run --separate-stderr bash "$REPO_ROOT/bin/agent-secrets" doctor --format=text
  [[ "$output" == *"[custody]"* ]] || return 1
  [ "$(printf '%s\n' "$stderr" | grep -c 'deprecated')" -eq 1 ]
}

@test "doctor --json --bogus: exit 2, empty stdout, one JSON error line" {
  run --separate-stderr bash "$REPO_ROOT/bin/agent-secrets" doctor --json --bogus
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [ "$(printf '%s\n' "$stderr" | wc -l | tr -d ' ')" -eq 1 ]
  printf '%s\n' "$stderr" | jq -e '.reason == "usage" and (.message | test("Unknown option"))'
}

@test "doctor shows a ✗ store row when the store can't be decrypted" {
  setup_store
  # A different key in the custody file: the store is present but no longer decrypts.
  age-keygen -pq -o "$(agsec_age_key_file).new" 2>/dev/null
  mv -f "$(agsec_age_key_file).new" "$(agsec_age_key_file)"
  run agsec doctor
  [ "$status" -eq 1 ]
  [[ "$output" == *"✗ [store] store readable — decrypt failed — check key custody"* ]] || return 1
  [[ "$output" == *"→ agent-secrets doctor --gates"* ]] || return 1
  [[ "$output" != *"no ANTHROPIC_API_KEY stored (optional)"* ]] || return 1
  [[ "$output" != *"nothing to wire until ANTHROPIC_API_KEY is stored"* ]] || return 1
}

@test "doctor's not-installed agent-rules row names setup --discovery" {
  run bash -c "bash '$REPO_ROOT/bin/agent-secrets' doctor --json 2>/dev/null"
  printf '%s\n' "$output" | jq -e '[.checks[] | select(.category=="discovery" and (.detail | startswith("not installed (opt-in")))]
    | length > 0 and all(.detail | endswith("add them with: agent-secrets setup --discovery"))'
}

@test "doctor --json, sent TERM mid-run, writes one canceled error line and exits 143" {
  shim="$AGENT_SECRETS_HOME/holdbin"; mkdir -p "$shim"
  # A security shim that announces itself, then holds until released (bounded at 120 s).
  printf '%s\n' '#!/bin/sh' ': > "$AGSEC_HOLD_DIR/held"' \
    'i=0; while [ ! -f "$AGSEC_HOLD_DIR/release" ] && [ "$i" -lt 1200 ]; do sleep 0.1; i=$((i+1)); done' \
    'exit 44' > "$shim/security"
  chmod +x "$shim/security"
  export AGSEC_HOLD_DIR="$AGENT_SECRETS_HOME"
  PATH="$shim:$PATH" bash "$REPO_ROOT/bin/agent-secrets" doctor --json \
    >"$AGENT_SECRETS_HOME/out" 2>"$AGENT_SECRETS_HOME/err" &
  pid=$!
  i=0; while [ ! -f "$AGENT_SECRETS_HOME/held" ] && [ "$i" -lt 1200 ]; do sleep 0.1; i=$((i+1)); done
  [ -f "$AGENT_SECRETS_HOME/held" ]
  kill -TERM "$pid"
  : > "$AGENT_SECRETS_HOME/release"
  rc=0; wait "$pid" || rc=$?
  [ "$rc" -eq 143 ]
  [ ! -s "$AGENT_SECRETS_HOME/out" ]
  [ "$(wc -l < "$AGENT_SECRETS_HOME/err" | tr -d ' ')" -eq 1 ]
  jq -e '.reason == "canceled"' "$AGENT_SECRETS_HOME/err"
}

@test "doctor in each of the 7 modes: no prompt, rows on stdout, exit 1 on a bare HOME" {
  d=(bash "$REPO_ROOT/bin/agent-secrets" doctor)
  for mode in tty noninteractive-tty ci-tty; do
    mm_run "$mode" -- "${d[@]}"
    [ "$mm_status" -eq 1 ] || { echo "$mode: status $mm_status"; return 1; }
    [[ "$mm_pty" == *"[custody]"* ]] || { echo "$mode: no rows"; return 1; }
  done
  mm_run stdout-redirected -- "${d[@]}"
  [ "$mm_status" -eq 1 ]
  [[ "$mm_stdout" == *"[custody]"* ]] || return 1
  [[ "$mm_pty" != *"[custody]"* ]] || return 1    # the rows are stdout, not the terminal's stderr
  for mode in stdin-piped agent; do
    mm_run "$mode" -- "${d[@]}"
    [ "$mm_status" -eq 1 ] || { echo "$mode: status $mm_status"; return 1; }
    [[ "$mm_stdout" == *"[custody]"* ]] || { echo "$mode: no rows"; return 1; }
    [ -z "$mm_stderr" ] || { echo "$mode: stderr: $mm_stderr"; return 1; }
  done
  mm_run json-tty -- "${d[@]}" --json
  [ "$mm_status" -eq 1 ]
  [[ "$mm_pty" == *'"checks": ['* ]] || return 1  # pretty-printed on a terminal (jq present)
}

@test "doctor flags the unarmed canary as inert, then green once armed" {
  setup_store                                   # seeds the INERT placeholder canary
  run agsec doctor
  [[ "$output" == *"INERT"* ]] || return 1                  # honest: no false 'active honeytoken' assurance
  printf 'real-tripwire-token-xyz' | store_add "$AGENT_SECRETS_CANARY_NAME"   # arm it
  run agsec doctor
  [[ "$output" == *"armed"* ]] || return 1
  [[ "$output" != *"INERT"* ]] || return 1
}

@test "doctor --gates runs and reports the c/d/e gates" {
  setup_store
  run agsec doctor --gates
  [ "$status" -eq 0 ] || [ "$status" -eq 1 ]   # gate outcomes are informational, not a hard fail
  [[ "$output" == *"gate"* ]] || [[ "$output" == *"Keychain"* ]] || [[ "$output" == *"exec-env"* ]] || return 1
}

@test "doctor --gates row (e) is not ok when run will skip the allowlist (Q6)" {
  setup_store
  printf 'api.example.com\n' >"$(agsec_config_dir)/egress.allow"
  _gate_e() { jq -r '.checks[] | select(.check | startswith("(e)")) | .status + " " + .detail' <<<"$output"; }
  run env -u AGENT_SECRETS_NO_EGRESS -u HTTPS_PROXY -u https_proxy bash "$REPO_ROOT/bin/agent-secrets" doctor --gates --json
  [[ "$(_gate_e)" == "ok active"* ]] || return 1
  run env -u HTTPS_PROXY -u https_proxy AGENT_SECRETS_NO_EGRESS=1 bash "$REPO_ROOT/bin/agent-secrets" doctor --gates --json
  [[ "$(_gate_e)" == "attn "*"AGENT_SECRETS_NO_EGRESS is set"* ]] || return 1
  run env -u AGENT_SECRETS_NO_EGRESS HTTPS_PROXY=http://proxy.invalid:3128 bash "$REPO_ROOT/bin/agent-secrets" doctor --gates --json
  [[ "$(_gate_e)" == "attn "*"HTTPS_PROXY is set"* ]] || return 1
}

@test "doctor does NOT crash on a broken sops (D1: unguarded version capture under set -e)" {
  setup_store
  # A present-but-nonfunctional sops (EDR-blocked / wrong-arch / shim) exits nonzero on --version.
  shim="$AGENT_SECRETS_HOME/brokenbin"; mkdir -p "$shim"
  printf '#!/bin/sh\nexit 3\n' > "$shim/sops"; chmod +x "$shim/sops"
  run env PATH="$shim:$PATH" bash "$REPO_ROOT/bin/agent-secrets" doctor --format=json
  # Must still emit valid JSON (not an empty/crashed output) and flag sops bad.
  echo "$output" | tail -1 | jq -e '.checks | map(select(.category=="toolchain" and .check=="sops")) | .[0].status=="bad"' >/dev/null
}

@test "doctor injection verifies settings.json is wired to our apiKeyHelper (RT5b)" {
  setup_store
  bd="$AGENT_SECRETS_HOME/bin"; mkdir -p "$bd"
  ln -sf "$REPO_ROOT/bin/apiKeyHelper" "$bd/apiKeyHelper"
  ln -sf "$REPO_ROOT/bin/claude-agent" "$bd/claude-agent"
  ln -sf "$REPO_ROOT/bin/cursor-agent" "$bd/cursor-agent"
  printf '%s' 'sk-ant-x' | agsec add ANTHROPIC_API_KEY
  mkdir -p "$AGENT_SECRETS_HOME/.claude"
  # unwired settings.json → the new row must report "not wired"
  printf '{}\n' > "$AGENT_SECRETS_HOME/.claude/settings.json"
  run agsec doctor
  [[ "$output" == *"settings.json apiKeyHelper"* ]] || return 1
  [[ "$output" == *"not wired"* ]] || return 1
  # wired → reports "wired"
  jq -n --arg h "$bd/apiKeyHelper" '{apiKeyHelper:$h}' > "$AGENT_SECRETS_HOME/.claude/settings.json"
  run agsec doctor
  [[ "$output" == *"settings.json apiKeyHelper — wired"* ]] || return 1
}

# Task 1.3: the sops post-quantum floor is reported bad ONLY when the keys are post-quantum.
_sops_reports() {  # VERSION → $shim holds a sops that reports VERSION and otherwise runs the real one
  shim="$BATS_TEST_TMPDIR/sops$1"; mkdir -p "$shim"
  printf '#!/bin/sh\ncase "$1" in --version) echo "sops %s (latest)"; exit 0;; esac\nexec "%s" "$@"\n' "$1" "$(command -v sops)" >"$shim/sops"
  chmod +x "$shim/sops"
}

@test "doctor stays green for sops 3.11 on a CLASSICAL store" {
  setup_store classical
  _sops_reports 3.11.0
  run env PATH="$shim:$PATH" bash "$REPO_ROOT/bin/agent-secrets" doctor --json
  echo "$output" | tail -1 | jq -e '.checks | map(select(.category=="toolchain" and .check=="sops")) | .[0].status=="ok"' >/dev/null
}

@test "doctor flags sops 3.11 bad on a POST-QUANTUM store, naming the floor" {
  setup_store
  _sops_reports 3.11.0
  run env PATH="$shim:$PATH" bash "$REPO_ROOT/bin/agent-secrets" doctor --json
  echo "$output" | tail -1 | jq -e '.checks | map(select(.category=="toolchain" and .check=="sops")) | .[0] | .status=="bad" and (.detail | test("3.12.1"))' >/dev/null
}

# Task 1.4: the store's key class, read from its own recipient lines.
_key_class_row() {  # → $row = "status|detail" of the store "key class" row
  run bash "$REPO_ROOT/bin/agent-secrets" doctor --json
  row="$(printf '%s\n' "$output" | tail -1 | jq -r '.checks[] | select(.category=="store" and .check=="key class") | "\(.status)|\(.detail)"')"
}

@test "doctor key class: a post-quantum store reads post-quantum" {
  setup_store
  _key_class_row
  [[ "$row" == "ok|post-quantum"* ]] || return 1
}

@test "doctor key class: a classical store reads classical and names provider rotation" {
  setup_store classical
  _key_class_row
  [[ "$row" == "ok|classical"* ]] || return 1
  [[ "$row" == *"rotating it at the provider"* ]] || return 1
}

@test "doctor key class: a MIXED store is bad" {
  setup_store
  local cfg="$AGENT_SECRETS_HOME/.config/secrets" c
  age-keygen -pq=false -o "$BATS_TEST_TMPDIR/c.key" 2>/dev/null; c="$(age-keygen -y "$BATS_TEST_TMPDIR/c.key")"
  printf 'AWS_BACKUP_ACCESS_KEY_ID=fake\n' >"$BATS_TEST_TMPDIR/plain"
  sops --config /dev/null -e --input-type dotenv --output-type dotenv \
    --age "$(tr -d '[:space:]' <"$cfg/age.pub"),$c" "$BATS_TEST_TMPDIR/plain" >"$cfg/secrets.env"
  _key_class_row
  [[ "$row" == "bad|MIXED"* ]] || return 1
}

@test "doctor flags an age.pub that is not a recipient of the store" {
  setup_store
  age-keygen -pq -o "$BATS_TEST_TMPDIR/other.key" 2>/dev/null
  age-keygen -y "$BATS_TEST_TMPDIR/other.key" >"$AGENT_SECRETS_HOME/.config/secrets/age.pub"
  run bash "$REPO_ROOT/bin/agent-secrets" doctor --json
  printf '%s\n' "$output" | tail -1 | jq -e '.checks | map(select(.category=="store" and .check=="public key")) | .[0].status=="bad"' >/dev/null
}

@test "doctor key class: a store also wrapped to a PGP or KMS key group is bad, whatever its age keys" {
  setup_store
  printf 'sops_pgp__list_0__map_fp=0123456789ABCDEF\nsops_kms__list_0__map_arn=arn:aws:kms:x\n' \
    >>"$AGENT_SECRETS_HOME/.config/secrets/secrets.env"
  _key_class_row
  [[ "$row" == "bad|"*"2 non-age key group"* ]] || return 1
}

@test "doctor's public-key check holds with a long recipient list (no SIGPIPE false alarm)" {
  setup_store
  local sf="$AGENT_SECRETS_HOME/.config/secrets/secrets.env" pub long i
  pub="$(tr -d '[:space:]' <"$AGENT_SECRETS_HOME/.config/secrets/age.pub")"
  long="age1pq1$(printf 'q%.0s' $(seq 1900))"
  # age.pub first, then far more recipient text than a pipe buffer holds: grep -q stops at line one.
  { printf 'sops_age__list_90__map_recipient=%s\n' "$pub"
    for i in $(seq 100 220); do printf 'sops_age__list_%s__map_recipient=%s\n' "$i" "$long"; done; } >"$BATS_TEST_TMPDIR/extra"
  awk -v f="$BATS_TEST_TMPDIR/extra" 'NR==1{while((getline l < f)>0) print l} {print}' "$sf" >"$sf.new" && mv "$sf.new" "$sf"
  run bash "$REPO_ROOT/bin/agent-secrets" doctor --json
  printf '%s\n' "$output" | tail -1 | jq -e '[.checks[] | select(.category=="store" and .check=="public key")] | length == 0' >/dev/null
}

@test "doctor with no age.pub prints no shell error" {
  setup_store
  rm -f "$AGENT_SECRETS_HOME/.config/secrets/age.pub"
  run bash "$REPO_ROOT/bin/agent-secrets" doctor
  [[ "$output" != *"No such file or directory"* ]] || return 1
}

@test "doctor names the resume for an interrupted rekey or rollback, never --finish (review R8)" {
  setup_store classical
  local cfg="$AGENT_SECRETS_HOME/.config/secrets"
  mkdir -p "$cfg/.rekey"; cp "$cfg/age.key" "$cfg/age.key.legacy"
  run bash "$REPO_ROOT/bin/agent-secrets" doctor --json
  printf '%s\n' "$output" | tail -1 | jq -e '[.checks[] | select(.category=="store" and .check=="rekey")][0].detail | endswith("run: agent-secrets rekey")' >/dev/null
  : >"$cfg/.rekey/rolledback"
  run bash "$REPO_ROOT/bin/agent-secrets" doctor --json
  printf '%s\n' "$output" | tail -1 | jq -e '[.checks[] | select(.category=="store" and .check=="rekey")][0].detail | endswith("run: agent-secrets rekey --rollback")' >/dev/null
}

@test "doctor's custody row is bad when the Keychain item holds a key other than age.pub's (review R6)" {
  setup_store
  kc_populate_stdin >/dev/null 2>&1 || true
  local other="$BATS_TEST_TMPDIR/other.key" svc
  age-keygen -pq -o "$other" 2>/dev/null
  svc="$(bash -c ". '$REPO_ROOT/lib/common.sh'; printf '%s' \"\$AGENT_SECRETS_KC_SERVICE\"")"
  printf 'add-generic-password -U -a t -s "%s" -w "%s"\n' "$svc" "$(grep '^AGE-SECRET-KEY-' "$other")" | security -i
  run bash "$REPO_ROOT/bin/agent-secrets" doctor --json
  printf '%s\n' "$output" | tail -1 | jq -e '[.checks[] | select(.category=="custody" and .check=="keychain custody")][0].status == "bad"' >/dev/null
}

# Round-1 re-audit: doctor in the middle of a rekey or rollback (S1, S2) and the Keychain fix (S3).
_doctor_rows() { run bash "$REPO_ROOT/bin/agent-secrets" doctor --json; rows="$(printf '%s\n' "$output" | tail -1)"; }
_rekey_answers() {
  export AGSEC_CONFIRM_SRC="$AGENT_SECRETS_HOME/answers"; printf '%b' "$1" >"$AGSEC_CONFIRM_SRC"
  mkdir -p "$AGENT_SECRETS_HOME/capbin"
  printf '#!/usr/bin/env bash\nv="$(cat)"; case "$v" in AGE-SECRET-KEY-*) printf "%%s\\n" "$v" >>"$AGSEC_CONFIRM_SRC" ;; esac\n' \
    >"$AGENT_SECRETS_HOME/capbin/pbcopy"
  chmod +x "$AGENT_SECRETS_HOME/capbin/pbcopy"; export PATH="$AGENT_SECRETS_HOME/capbin:$PATH"
}

@test "doctor mid-rollback names rekey --rollback, never --finish, setup --restore or a bare rekey" {
  setup_store classical
  kc_populate_stdin >/dev/null 2>&1 || true
  unset CLAUDECODE CLAUDE_CODE CURSOR_AGENT CURSOR_TRACE_ID TERM_PROGRAM
  _rekey_answers 'y\n\n'
  run bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  _rekey_answers ''
  run env AGSEC_TEST_REKEY_CRASH=pub bash "$REPO_ROOT/bin/agent-secrets" rekey --rollback
  [ "$status" -eq 137 ]
  _doctor_rows
  printf '%s' "$rows" | jq -e '[.checks[] | select(.check=="rekey")][0].detail | endswith("run: agent-secrets rekey --rollback")' >/dev/null
  printf '%s' "$rows" | jq -e '[.checks[] | select(.detail | test("rekey --finish|setup --restore"))] | length == 0' >/dev/null
  printf '%s' "$rows" | jq -e '[.checks[] | select(.detail | endswith("run: agent-secrets rekey"))] | length == 0' >/dev/null
}

@test "doctor mid-rekey shows the resume row and no false public-key alarm" {
  setup_store classical
  unset CLAUDECODE CLAUDE_CODE CURSOR_AGENT CURSOR_TRACE_ID TERM_PROGRAM
  _rekey_answers 'y\n\n'
  run env AGSEC_TEST_REKEY_CRASH=pub bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 137 ] || { echo "$output"; return 1; }
  _doctor_rows
  printf '%s' "$rows" | jq -e '[.checks[] | select(.check=="rekey")][0].detail | endswith("run: agent-secrets rekey")' >/dev/null
  printf '%s' "$rows" | jq -e '[.checks[] | select(.check=="public key")] | length == 0' >/dev/null
}

@test "a Keychain item on another key: doctor names setup --keychain, and setup --keychain fixes it" {
  setup_store
  kc_populate_stdin >/dev/null 2>&1 || true
  local svc; svc="$(bash -c ". '$REPO_ROOT/lib/common.sh'; printf '%s' \"\$AGENT_SECRETS_KC_SERVICE\"")"
  age-keygen -pq -o "$BATS_TEST_TMPDIR/other.key" 2>/dev/null
  printf 'add-generic-password -U -a t -s "%s" -w "%s"\n' "$svc" "$(grep '^AGE-SECRET-KEY-' "$BATS_TEST_TMPDIR/other.key")" | security -i
  _doctor_rows
  printf '%s' "$rows" | jq -e '[.checks[] | select(.check=="keychain custody")][0].detail | endswith("run: agent-secrets setup --keychain")' >/dev/null
  run bash "$REPO_ROOT/bin/agent-secrets" setup --keychain
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  _doctor_rows
  printf '%s' "$rows" | jq -e '[.checks[] | select(.check=="keychain custody")][0].status == "ok"' >/dev/null
}

@test "mid-rekey, doctor's Keychain row names the resume, and setup --keychain refuses to touch the Keychain" {
  setup_store classical
  kc_populate_stdin >/dev/null 2>&1 || true
  unset CLAUDECODE CLAUDE_CODE CURSOR_AGENT CURSOR_TRACE_ID TERM_PROGRAM
  _rekey_answers 'y\n\n'
  run env AGSEC_TEST_REKEY_CRASH=pub bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 137 ] || { echo "$output"; return 1; }
  local kc; kc="$(kc_pub)"
  _doctor_rows
  printf '%s' "$rows" | jq -e '[.checks[] | select(.detail | endswith("run: agent-secrets setup --keychain"))] | length == 0' >/dev/null
  run bash "$REPO_ROOT/bin/agent-secrets" setup --keychain
  [ "$status" -ne 0 ]
  [[ "$output" == *"unfinished"* ]] || return 1
  [ "$(kc_pub)" = "$kc" ]
}

@test "a leftover age.key.legacy with no rekey under way names no command that refuses (R2-S3)" {
  setup_store
  cp "$AGENT_SECRETS_HOME/.config/secrets/age.key" "$AGENT_SECRETS_HOME/.config/secrets/age.key.legacy"
  _doctor_rows
  printf '%s' "$rows" | jq -e '[.checks[] | select(.check=="previous key")][0].detail | endswith("rekey --finish") | not' >/dev/null
}

# Round 15 (R15-S1): every rekey mode refuses while a restore is unfinished (R14-K1), so doctor's rekey rows
# must name the restore then, never a rekey command that would refuse.
@test "with a restore unfinished, doctor's rekey rows name setup --restore, never a rekey command (R15-S1)" {
  setup_store classical
  kc_populate_stdin >/dev/null 2>&1 || true
  unset CLAUDECODE CLAUDE_CODE CURSOR_AGENT CURSOR_TRACE_ID TERM_PROGRAM
  _rekey_answers 'y\n\n'
  run bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  : >"$AGENT_SECRETS_HOME/.config/secrets/.restore-pending"
  _doctor_rows
  printf '%s' "$rows" | jq -e '[.checks[] | select(.check=="previous key")][0].detail | endswith("run: agent-secrets setup --restore")' >/dev/null \
    || { echo "$rows"; return 1; }
  printf '%s' "$rows" | jq -e '[.checks[] | select(.detail | test("run: agent-secrets rekey"))] | length == 0' >/dev/null \
    || { echo "$rows"; return 1; }
  # Without the marker the same state names the finish.
  rm -f "$AGENT_SECRETS_HOME/.config/secrets/.restore-pending"
  _doctor_rows
  printf '%s' "$rows" | jq -e '[.checks[] | select(.check=="previous key")][0].detail | endswith("run: agent-secrets rekey --finish")' >/dev/null \
    || { echo "$rows"; return 1; }
}

# Round 16 (R16-K1): the classical store's "key class" and "former primary" rows named rekey too.
@test "with a restore unfinished on a classical store, the key-class and former-primary rows name setup --restore (R16-K1)" {
  setup_store classical
  local cfg="$AGENT_SECRETS_HOME/.config/secrets"
  cp "$cfg/recovery.pub" "$cfg/former-primary.pub"
  : >"$cfg/.restore-pending"
  _doctor_rows
  printf '%s' "$rows" | jq -e '[.checks[] | select(.check=="key class")][0].detail | endswith("run: agent-secrets setup --restore")' >/dev/null \
    || { echo "$rows"; return 1; }
  printf '%s' "$rows" | jq -e '[.checks[] | select(.check=="former primary")][0].detail | endswith("run: agent-secrets setup --restore")' >/dev/null \
    || { echo "$rows"; return 1; }
  printf '%s' "$rows" | jq -e '[.checks[] | select(.detail | test("run: agent-secrets rekey"))] | length == 0' >/dev/null \
    || { echo "$rows"; return 1; }
  rm -f "$cfg/.restore-pending"
  _doctor_rows
  printf '%s' "$rows" | jq -e '[.checks[] | select(.check=="former primary")][0].detail | endswith("run: agent-secrets rekey")' >/dev/null \
    || { echo "$rows"; return 1; }
}

@test "doctor --summary still shows how to resume an interrupted rekey (R3-S1)" {
  setup_store classical
  unset CLAUDECODE CLAUDE_CODE CURSOR_AGENT CURSOR_TRACE_ID TERM_PROGRAM
  _rekey_answers 'y\n\n'
  run env AGSEC_TEST_REKEY_CRASH=pub bash "$REPO_ROOT/bin/agent-secrets" rekey
  [ "$status" -eq 137 ] || { echo "$output"; return 1; }
  run bash "$REPO_ROOT/bin/agent-secrets" doctor --summary
  [[ "$output" == *"agent-secrets rekey"* ]] || { echo "$output"; return 1; }
}

@test "doctor names a leftover renamed rekey staging dir, which may hold a private key (R7-S2)" {
  setup_store
  local cfg; cfg="$(agsec_config_dir)"
  mkdir -p "$cfg/.rekey.gone.4242"; cp "$cfg/age.key" "$cfg/.rekey.gone.4242/age.key"
  run bash "$REPO_ROOT/bin/agent-secrets" doctor --summary
  [[ "$output" == *"rekey leftover"* ]] || { echo "$output"; return 1; }
  [[ "$output" != *"AGE-SECRET-KEY"* ]] || return 1
}

@test "doctor calls a staged rekey whose lock a live process holds running, and offers no discard (R10-K2)" {
  setup_store
  local cfg; cfg="$(agsec_config_dir)"
  mkdir -p "$cfg/.rekey" "$cfg/.rekey.lock"; age-keygen -pq -o "$cfg/.rekey/age.key" 2>/dev/null
  printf '%s\n' "$$" >"$cfg/.rekey.lock/pid"
  run bash "$REPO_ROOT/bin/agent-secrets" doctor --summary
  [[ "$output" == *"running in another terminal"* ]] || { echo "$output"; return 1; }
  [[ "$output" != *"discard it"* ]] || return 1
  sh -c 'exit 0' & local dead=$!; wait "$dead"; printf '%s\n' "$dead" >"$cfg/.rekey.lock/pid"   # a killed rekey's lock
  run bash "$REPO_ROOT/bin/agent-secrets" doctor --summary
  [[ "$output" != *"running in another terminal"* ]] || { echo "a dead lock read as running: $output"; return 1; }
}

# The weekly smoke, on a store with every wrapper in place: _smoke_fixture links the repo's wrappers.
_smoke_fixture() {
  setup_store
  local bd; bd="$(agsec_bin_dir)"; mkdir -p "$bd"
  local w; for w in claude-agent cursor-agent apiKeyHelper; do ln -sfn "$REPO_ROOT/bin/$w" "$bd/$w"; done
}

@test "doctor names a lock whose owner is gone, and stays quiet about one that is held or was just taken (F2)" {
  setup_store
  local cfg state dead l one; cfg="$(agsec_config_dir)"; state="$(agsec_state_dir)"; one="$cfg/.store.lock"; mkdir -p "$state"
  sh -c 'exit 0' & dead=$!; wait "$dead"
  for l in "$one" "$cfg/.rekey.lock" "$state/.install-manifest.lock" "$state/.settings.lock" "$state/install.lock"; do
    mkdir "$l"; printf '%s\n' "$dead" >"$l/pid"
  done
  run agsec doctor --json
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(jq -r '.checks[] | select(.check == "stale lock") | .status' <<<"$output" | sort | uniq -c | tr -s ' ')" = " 5 attn" ] || { echo "$output"; return 1; }
  for l in .store.lock .rekey.lock .install-manifest.lock .settings.lock install.lock; do
    [[ "$output" == *"left $l;"* ]] || { echo "$l: $output"; return 1; }
  done
  rm -r "$cfg/.rekey.lock" "$state/.install-manifest.lock" "$state/.settings.lock"
  mv "$cfg/secrets.env" "$cfg/kept"                              # a first install killed before it made a store
  run agsec doctor --json
  [[ "$output" == *"left install.lock;"* ]] || { echo "$output"; return 1; }
  mv "$cfg/kept" "$cfg/secrets.env"; rm -r "$state/install.lock"
  printf '%s\n' "$$" >"$one/pid"                                 # held
  run agsec doctor --json
  [[ "$output" != *"stale lock"* ]] || { echo "$output"; return 1; }
  rm "$one/pid"                                                  # just taken, its pid not written yet
  run agsec doctor --json
  [[ "$output" != *"stale lock"* ]] || { echo "$output"; return 1; }
  touch -t 202001010000 "$one"                                   # killed before it wrote its pid
  run agsec doctor --json
  [[ "$output" == *"stale lock"* ]] || { echo "$output"; return 1; }
}

# setup_store keeps the key in its file only; kc_populate_stdin is what puts it in the (mock) Keychain.
@test "smoke warns when the key is in its file only, passes with the Keychain copy, and fails with neither (F11)" {
  _smoke_fixture
  run agsec smoke
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"⚠ keychain read: file only"* && "$output" != *"✓ keychain read"* ]] || { echo "$output"; return 1; }
  kc_populate_stdin
  run agsec smoke
  [ "$status" -eq 0 ]
  [[ "$output" == *"✓ keychain read"* && "$output" != *"file only"* ]] || { echo "$output"; return 1; }
  : >"$(agsec_age_key_file)"
  AGENT_SECRETS_MOCK_KC_FAIL=1 run agsec smoke
  [ "$status" -eq 1 ]
  [[ "$output" == *"Keychain read failed"* && "$output" != *"file only"* ]] || { echo "$output"; return 1; }
}

@test "smoke skips the apiKeyHelper check while no ANTHROPIC_API_KEY is stored, and exits 0 (Q5)" {
  _smoke_fixture
  run agsec smoke
  [ "$status" -eq 0 ]
  [[ "$output" == *"apiKeyHelper (skipped: no ANTHROPIC_API_KEY stored)"* ]] || return 1
  [[ "$output" != *"apiKeyHelper empty/missing"* ]] || return 1
}

@test "smoke still runs the apiKeyHelper check once ANTHROPIC_API_KEY is stored (Q5)" {
  _smoke_fixture
  printf '%s' 'sk-ant-fake-smoke-value' | agsec add ANTHROPIC_API_KEY >/dev/null 2>&1
  run agsec smoke
  [[ "$output" != *"apiKeyHelper (skipped"* ]] || return 1
  [[ "$output" == *"✓ apiKeyHelper"* ]] || return 1
  [[ "$output" != *"sk-ant-fake-smoke-value"* ]] || return 1
}

# The skip covers only the designed, unwired state. A settings.json still wired to our helper with no key
# stored is doctor's core ✗ (Claude Code auth fails), so the weekly smoke alerts on it.
@test "smoke alerts when the helper is wired but no ANTHROPIC_API_KEY is stored" {
  _smoke_fixture
  local bd; bd="$(agsec_bin_dir)"; mkdir -p "$AGENT_SECRETS_HOME/.claude"
  printf '{"apiKeyHelper":"%s"}\n' "$bd/apiKeyHelper" >"$AGENT_SECRETS_HOME/.claude/settings.json"
  run agsec smoke
  [ "$status" -eq 1 ] || { echo "smoke exited $status: $output"; return 1; }
  [[ "$output" != *"apiKeyHelper (skipped"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"wired but no ANTHROPIC_API_KEY stored"* ]] || { echo "$output"; return 1; }
}

@test "smoke still skips the apiKeyHelper check when settings.json points at a different helper" {
  _smoke_fixture
  mkdir -p "$AGENT_SECRETS_HOME/.claude"
  printf '{"apiKeyHelper":"/usr/local/bin/my-own-helper"}\n' >"$AGENT_SECRETS_HOME/.claude/settings.json"
  run agsec smoke
  [ "$status" -eq 0 ] || { echo "smoke exited $status: $output"; return 1; }
  [[ "$output" == *"apiKeyHelper (skipped: no ANTHROPIC_API_KEY stored)"* ]] || { echo "$output"; return 1; }
}

# A lock whose pid is alive but started at another time than the lock records was left by a dead owner:
# it neither hides a plaintext leftover nor reads as a running rekey.
@test "doctor treats a lock whose pid now belongs to a process started at another time as stale" {
  setup_store
  local cfg; cfg="$(agsec_config_dir)"
  printf 'KEEP_ONE=v-one\n' >"$cfg/.agsec-add.Pp3Ll4"
  mkdir -p "$cfg/.rekey" "$cfg/.rekey.lock" "$cfg/.store.lock"; age-keygen -pq -o "$cfg/.rekey/age.key" 2>/dev/null
  sleep 30 >/dev/null 2>&1 3>&- & local other=$!
  local l; for l in .store.lock .rekey.lock; do
    printf '%s\n' "$other" >"$cfg/$l/pid"; printf 'Thu Jan  1 00:00:00 1970\n' >"$cfg/$l/started"
  done
  run bash "$REPO_ROOT/bin/agent-secrets" doctor --summary
  kill "$other" 2>/dev/null || true
  [[ "$output" == *"plaintext leftover"* ]] || { echo "$output"; return 1; }
  [[ "$output" != *"running in another terminal"* ]] || { echo "a stale rekey lock read as running: $output"; return 1; }
}

# Core review F5: a store encrypted to the primary key alone (a setup that died between the two key mints)
# had no doctor row, so nothing said the two-key model did not apply.
@test "doctor flags a store with one recipient (no recovery key), and not a two-key store (core F5)" {
  setup_store
  run bash "$REPO_ROOT/bin/agent-secrets" doctor
  [[ "$output" != *"no recovery key"* ]] || { echo "$output"; return 1; }
  rm -f "$(agsec_config_dir)/recovery.pub"
  printf 'fake-one' | agsec add ONE_RECIPIENT >/dev/null 2>&1
  [ "$(store_recorded_recipients | grep -c .)" -eq 1 ]
  run bash "$REPO_ROOT/bin/agent-secrets" doctor
  [[ "$output" == *"recovery key"*"no recovery key"* ]] || { echo "$output"; return 1; }
  run bash "$REPO_ROOT/bin/agent-secrets" doctor --json
  printf '%s' "$output" | jq -e '[.checks[] | select(.check=="recovery key" and .status=="attn")] | length == 1' >/dev/null \
    || { echo "$output"; return 1; }
}
