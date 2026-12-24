#!/usr/bin/env bats
# tests/envelope_binding.bats — a v2 share envelope binds the NAME: the digest and the --sign signature both
# cover it. A v1 envelope (0.1.4 and earlier) is still read, and is said not to cover the name. The signature
# tests use the real ssh-keygen with a throwaway key, because the mock accepts anything.
bats_require_minimum_version 1.5.0
load test_helper

NS=share-v2@agent-secrets
_real_ssh_keygen() {
  [ -x /usr/bin/ssh-keygen ] || skip "ssh-keygen not available"
  mkdir -p "$BATS_TEST_TMPDIR/bin"; ln -sf /usr/bin/ssh-keygen "$BATS_TEST_TMPDIR/bin/ssh-keygen"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  ssh-keygen -q -t ed25519 -N '' -f "$BATS_TEST_TMPDIR/signer"
  printf 'dana %s\n' "$(cat "$BATS_TEST_TMPDIR/signer.pub")" >"$BATS_TEST_TMPDIR/allowed"
  export AGSEC_SIGN_KEY="$BATS_TEST_TMPDIR/signer"
}
# _share_self ARGS… — share MY_TOKEN to our own key; stdout to $BATS_TEST_TMPDIR/out, stderr to …/err.
_share_self() {
  setup_store
  printf 'fake-shared-value' | store_add MY_TOKEN
  printf 'y\ny\n' >"$BATS_TEST_TMPDIR/confirm"
  env -u CLAUDECODE -u CLAUDE_CODE -u CURSOR_AGENT -u CURSOR_TRACE_ID -u TERM_PROGRAM \
    AGSEC_CONFIRM_SRC="$BATS_TEST_TMPDIR/confirm" bash "$REPO_ROOT/bin/agent-secrets" \
    share MY_TOKEN --to self --rename PEER_TOKEN "$@" >"$BATS_TEST_TMPDIR/out" 2>"$BATS_TEST_TMPDIR/err"
}
_recv() { run bash "$REPO_ROOT/bin/agent-secrets" receive --yes <"$1"; }
_absent() { local rc=0; store_has "$1" || rc=$?; [ "$rc" -eq 1 ]; }
# What the printed instructions tell the recipient to verify: the envelope's own lines, read on stdin.
_block() { LC_ALL=C sed -n '/^-----BEGIN AGENT-SECRETS SHARE /,/^-----END AGENT-SECRETS SHARE /p' | tr -d '\r'; }
_sig() { sed -n '/^-----BEGIN SSH SIGNATURE-----$/,/^-----END SSH SIGNATURE-----$/p' "$BATS_TEST_TMPDIR/out" >"$BATS_TEST_TMPDIR/sig"; }
_verify() { _block <"$1" | ssh-keygen -Y verify -f "$BATS_TEST_TMPDIR/allowed" -I dana -n "$NS" -s "$BATS_TEST_TMPDIR/sig" >/dev/null 2>&1; }

@test "a signature from share --sign verifies over the pasted block, and not after the name is changed" {
  _real_ssh_keygen
  _share_self --sign
  _sig
  _verify "$BATS_TEST_TMPDIR/out"
  sed 's/^name: .*/name: OTHER_TOKEN/' "$BATS_TEST_TMPDIR/out" >"$BATS_TEST_TMPDIR/relabeled"
  run _verify "$BATS_TEST_TMPDIR/relabeled"
  [ "$status" -ne 0 ]
  # The command share prints is the one checked here.
  grep -qF -- "-n $NS" "$BATS_TEST_TMPDIR/err"
}

@test "a v2 envelope round-trips, reflowed and with CRLF line ends" {
  _share_self
  grep -q '^-----BEGIN AGENT-SECRETS SHARE v2-----$' "$BATS_TEST_TMPDIR/out"
  sed $'s/$/\r/' "$BATS_TEST_TMPDIR/out" >"$BATS_TEST_TMPDIR/crlf"
  _recv "$BATS_TEST_TMPDIR/crlf"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(store_extract PEER_TOKEN)" = fake-shared-value ]
}

@test "receive refuses a v2 envelope whose name was changed, or whose digest line is missing or malformed" {
  _share_self
  sed 's/^name: .*/name: OTHER_TOKEN/' "$BATS_TEST_TMPDIR/out" >"$BATS_TEST_TMPDIR/b"
  _recv "$BATS_TEST_TMPDIR/b"
  [ "$status" -eq 1 ] || { echo "$output"; return 1; }
  _absent OTHER_TOKEN
  sed '/^digest: /d' "$BATS_TEST_TMPDIR/out" >"$BATS_TEST_TMPDIR/b"
  _recv "$BATS_TEST_TMPDIR/b"; [ "$status" -eq 1 ]
  sed 's/^digest: .*/digest: nope/' "$BATS_TEST_TMPDIR/out" >"$BATS_TEST_TMPDIR/b"
  _recv "$BATS_TEST_TMPDIR/b"; [ "$status" -eq 1 ]
  _absent PEER_TOKEN
}

@test "the recipient's --rename keeps the digest check on the sender's name" {
  _share_self
  run bash "$REPO_ROOT/bin/agent-secrets" receive --yes --rename LOCAL_TOKEN <"$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(store_extract LOCAL_TOKEN)" = fake-shared-value ]
}

@test "the digest read aloud by share --verify is the one receive shows" {
  _share_self --verify
  local d; d="$(sed -n 's/^digest: //p' "$BATS_TEST_TMPDIR/out")"
  grep -qF "$d" "$BATS_TEST_TMPDIR/err"
  grep -q 'PEER_TOKEN' "$BATS_TEST_TMPDIR/err"
  _recv "$BATS_TEST_TMPDIR/out"
  [[ "$output" == *"digest $d"* ]] || { echo "$output"; return 1; }
}

@test "a v1 envelope is still read, and receive says its name is not covered" {
  _share_self
  # Rebuilt as 0.1.4 wrote it: the v1 marker and a digest over the ciphertext alone.
  local d; d="$(sed -n '/^-----BEGIN AGE ENC/,/^-----END AGE ENC/p' "$BATS_TEST_TMPDIR/out" | sed '1d;$d' | base64 -D | agsec_digest)"
  sed -e 's/SHARE v2-----/SHARE v1-----/' -e "s/^digest: .*/digest: $d/" "$BATS_TEST_TMPDIR/out" >"$BATS_TEST_TMPDIR/v1"
  _recv "$BATS_TEST_TMPDIR/v1"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"matches the 'digest:' line"* ]] || return 1
  [[ "$output" == *"older envelope"*"PEER_TOKEN"* ]] || return 1
  [ "$(store_extract PEER_TOKEN)" = fake-shared-value ]
}

# The verify command reads only the lines inside the envelope, so receive must take the name from there too.
@test "a name line outside the envelope is ignored, and a repeated field or a second envelope is refused" {
  _share_self
  { printf 'name: OTHER_TOKEN\ndigest: sha256:000000000000\n'; cat "$BATS_TEST_TMPDIR/out"; } >"$BATS_TEST_TMPDIR/b"
  _recv "$BATS_TEST_TMPDIR/b"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  _absent OTHER_TOKEN
  store_has PEER_TOKEN
  sed $'s/^name: PEER_TOKEN$/name: OTHER_TOKEN\\\nname: PEER_TOKEN/' "$BATS_TEST_TMPDIR/out" >"$BATS_TEST_TMPDIR/b"
  [ "$(grep -c '^name: ' "$BATS_TEST_TMPDIR/b")" -eq 2 ]
  _recv "$BATS_TEST_TMPDIR/b"; [ "$status" -eq 1 ]
  cat "$BATS_TEST_TMPDIR/out" "$BATS_TEST_TMPDIR/out" >"$BATS_TEST_TMPDIR/b"
  _recv "$BATS_TEST_TMPDIR/b"; [ "$status" -eq 1 ]
  _absent OTHER_TOKEN
}
