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
