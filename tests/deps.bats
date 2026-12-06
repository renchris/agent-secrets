#!/usr/bin/env bats
# tests/deps.bats — no-sudo dependency resolver (lib/deps.sh): the sops version floor that fixes the
# feedback's silent-decrypt BLOCKER #4, Rosetta-proof arch, and the SHA-256 fail-closed download core.
# Synthetic-HOME + mocked curl (no network). Never touches the real toolchain or Keychain.
bats_require_minimum_version 1.5.0
load test_helper

_source_deps() {
  export AGENT_SECRETS_LIB="$REPO_ROOT/lib"
  # shellcheck source=/dev/null
  . "$REPO_ROOT/lib/common.sh"; . "$REPO_ROOT/lib/deps.sh"
}

@test "deps_ver_ge: 3.10.0 is the SOPS_AGE_KEY_CMD floor (feedback BLOCKER #4)" {
  _source_deps
  _deps_ver_ge 3.13.2 3.10.0        # newer
  _deps_ver_ge 3.10.0 3.10.0        # equal
  _deps_ver_ge 3.10 3.10.0          # short == long.0
  _deps_ver_ge 4 3.10.0             # single field, higher major
  ! _deps_ver_ge 3.9.4 3.10.0       # the feedback's failing sops
  ! _deps_ver_ge 3.9.9 3.10.0
  ! _deps_ver_ge 2.99 3.10.0
}

@test "deps_arch returns a canonical arm64|amd64 (never the raw uname)" {
  _source_deps
  run deps_arch
  [ "$status" -eq 0 ]
  case "$output" in arm64|amd64) : ;; *) printf 'unexpected arch: %s\n' "$output"; false ;; esac
}

@test "download+verify is FAIL-CLOSED: a SHA-256 mismatch writes no file; a match places it" {
  _source_deps
  local mirror; mirror="$(mktemp -d "${TMPDIR:-/tmp}/agsec-depmirror.XXXXXX")"
  printf 'pretend-binary-bytes\n' >"$mirror/asset"
  export AGSEC_MOCK_DL_DIR="$mirror"          # the curl mock serves $mirror/<url-basename> into -o
  local dest="$AGENT_SECRETS_HOME/vend/asset"; mkdir -p "$(dirname "$dest")"
  # Wrong digest → refuse, nothing written (the supply-chain guarantee).
  run _deps_download_verify "https://x.example/asset" "0000000000000000000000000000000000000000000000000000000000000000" "$dest"
  [ "$status" -ne 0 ]
  [ ! -e "$dest" ]
  # Correct digest (of the fixture) → placed atomically.
  local good; good="$(shasum -a 256 "$mirror/asset" | awk '{print $1}')"
  run _deps_download_verify "https://x.example/asset" "$good" "$dest"
  [ "$status" -eq 0 ]
  [ -f "$dest" ]
  rm -rf "$mirror"
}

@test "deps_sops_ok gates on version: sops 3.9.4 fails, 3.13.2 passes" {
  local fake; fake="$(mktemp -d "${TMPDIR:-/tmp}/agsec-fakesops.XXXXXX")"
  printf '#!/bin/sh\necho "sops 3.9.4 (latest)"\n' >"$fake/sops"; chmod +x "$fake/sops"
  PATH="$fake:$PATH" run bash -c ". '$REPO_ROOT/lib/common.sh'; . '$REPO_ROOT/lib/deps.sh'; deps_sops_ok"
  [ "$status" -ne 0 ]
  printf '#!/bin/sh\necho "sops 3.13.2 (latest)"\n' >"$fake/sops"; chmod +x "$fake/sops"
  PATH="$fake:$PATH" run bash -c ". '$REPO_ROOT/lib/common.sh'; . '$REPO_ROOT/lib/deps.sh'; deps_sops_ok"
  [ "$status" -eq 0 ]
  rm -rf "$fake"
}

@test "deps_ensure reuses an already-present sops instead of vendoring it (no download)" {
  _source_deps
  # Real sops is on PATH (CI: brew install age sops). deps_ensure must resolve to it and leave the
  # vendor dir empty. A bogus deps base URL + NO_BREW guarantees no real egress even if a tool is absent.
  export AGENT_SECRETS_VENDOR_BIN="$AGENT_SECRETS_HOME/vendor/bin"
  export AGENT_SECRETS_DEPS_NO_BREW=1
  export AGENT_SECRETS_DEPS_BASE_URL="https://127.0.0.1"   # any fetch dies fast; required tools are on PATH
  if ! command -v sops >/dev/null 2>&1; then skip "sops not on PATH in this environment"; fi
  run deps_ensure
  [ "$status" -eq 0 ]
  [ ! -e "$AGENT_SECRETS_VENDOR_BIN/sops" ]                # present sops used, not re-downloaded
}

_mirror_asset() {  # sets $mirror (served by the curl mock) holding one asset
  mirror="$(mktemp -d "${TMPDIR:-/tmp}/agsec-depmirror.XXXXXX")"
  printf 'pretend-binary-bytes\n' >"$mirror/asset"
  export AGSEC_MOCK_DL_DIR="$mirror"
}

@test "_deps_curl passes connect, max-time and retry options" {
  _source_deps
  local mirror; _mirror_asset
  export AGSEC_MOCK_CURL_LOG="$AGENT_SECRETS_HOME/curl.log"
  run _deps_curl "https://x.example/asset" -o "$AGENT_SECRETS_HOME/asset"
  [ "$status" -eq 0 ]
  local line; line="$(grep 'https://x.example/asset' "$AGSEC_MOCK_CURL_LOG")"
  [[ " $line " == *" --proto =https --tlsv1.2 "* ]] || return 1
  [[ " $line " == *" --connect-timeout 15 "* ]] || return 1
  [[ " $line " == *" --max-time 600 "* ]] || return 1
  [[ " $line " == *" --retry 3 "* ]] || return 1
  [[ " $line " == *" --retry-connrefused "* ]] || return 1
  [[ " $line " == *" --retry-max-time 900 "* ]] || return 1
  [[ " $line " != *"--retry-all-errors"* ]] || return 1      # would retry a 404
  [[ " $line " == *" --no-progress-meter "* ]] || return 1   # the probe passed, so curl keeps its retry notice
  rm -rf "$mirror"
}

@test "_deps_curl rewrites curl's retry notice and keeps the download" {
  _source_deps
  local mirror; _mirror_asset
  export AGSEC_MOCK_CURL_RETRY_NOTE=1
  local good; good="$(shasum -a 256 "$mirror/asset" | awk '{print $1}')"
  local dest="$AGENT_SECRETS_HOME/vend/asset"; mkdir -p "$(dirname "$dest")"
  run --separate-stderr _deps_download_verify "https://x.example/asset" "$good" "$dest"
  [ "$status" -eq 0 ]
  [ -f "$dest" ]
  [[ "$stderr" == *"Retrying automatically…"* ]] || return 1
  [[ "$stderr" != *"Will retry"* ]] || return 1
  rm -rf "$mirror"
}

@test "_deps_curl passes curl's exit code through, and falls back to -sS when the probe fails" {
  _source_deps
  export AGSEC_MOCK_CURL_LOG="$AGENT_SECRETS_HOME/curl.log" AGSEC_MOCK_CURL_EXIT=28
  run _deps_curl "https://x.example/asset" -o "$AGENT_SECRETS_HOME/asset"
  [ "$status" -eq 28 ]
  [ ! -e "$AGENT_SECRETS_HOME/asset" ]
  local line; line="$(grep 'https://x.example/asset' "$AGSEC_MOCK_CURL_LOG")"
  [[ " $line " == *" -sS "* ]] || return 1
  [[ " $line " != *"--no-progress-meter"* ]] || return 1
}

# Task 1.3: age adequacy is a CAPABILITY (age-keygen knows -pq), not a version string; sops new installs
# need the post-quantum floor 3.12.1 while 3.10.0 stays the hard floor for a classical store.
_fake_age() {  # DIR HELP_HAS_PQ(1|0) VERSION_STRING
  mkdir -p "$1"
  if [ "$2" = 1 ]; then printf '#!/bin/sh\necho "Usage: age-keygen [-pq] [-o OUTPUT]" >&2\nexit 0\n' >"$1/age-keygen"
  else printf '#!/bin/sh\necho "Usage: age-keygen [-o OUTPUT]" >&2\nexit 0\n' >"$1/age-keygen"; fi
  printf '#!/bin/sh\necho "%s"\n' "$3" >"$1/age"
  chmod +x "$1/age" "$1/age-keygen"
}

@test "an age whose age-keygen lacks -pq is not adequate; (devel) and v-prefixed builds with -pq are" {
  _fake_age "$BATS_TEST_TMPDIR/old" 0 "v1.2.1"
  PATH="$BATS_TEST_TMPDIR/old:$PATH" run bash -c ". '$REPO_ROOT/lib/common.sh'; . '$REPO_ROOT/lib/deps.sh'; _deps_ok age"
  [ "$status" -ne 0 ]
  _fake_age "$BATS_TEST_TMPDIR/devel" 1 "(devel)"
  PATH="$BATS_TEST_TMPDIR/devel:$PATH" run bash -c ". '$REPO_ROOT/lib/common.sh'; . '$REPO_ROOT/lib/deps.sh'; _deps_ok age"
  [ "$status" -eq 0 ]
  _fake_age "$BATS_TEST_TMPDIR/vpre" 1 "v1.4.0"
  PATH="$BATS_TEST_TMPDIR/vpre:$PATH" run bash -c ". '$REPO_ROOT/lib/common.sh'; . '$REPO_ROOT/lib/deps.sh'; _deps_ok age"
  [ "$status" -eq 0 ]
}

@test "an age without -pq on PATH is replaced by the pinned (vendored) binary" {
  _fake_age "$BATS_TEST_TMPDIR/old" 0 "v1.2.1"
  export AGENT_SECRETS_VENDOR_BIN="$AGENT_SECRETS_HOME/vendor/bin" AGENT_SECRETS_DEPS_NO_BREW=1
  # The pinned fetch is stubbed (its SHA-256 core has its own tests): it must be CALLED, and the capable
  # binaries it places must then satisfy the gate ahead of the inadequate PATH age.
  cat >"$BATS_TEST_TMPDIR/drive.sh" <<'SH'
. "$REPO_ROOT/lib/common.sh"; . "$REPO_ROOT/lib/deps.sh"
_stub_fetch() {
  echo FETCHED
  _fake_age "$AGENT_SECRETS_VENDOR_BIN" 1 v1.3.1
  PATH="$AGENT_SECRETS_VENDOR_BIN:$PATH"; hash -r
}
_deps_resolve age required _stub_fetch
SH
  run env PATH="$BATS_TEST_TMPDIR/old:$PATH" bash -c "$(declare -f _fake_age); . '$BATS_TEST_TMPDIR/drive.sh'"
  [ "$status" -eq 0 ]
  [[ "$output" == *FETCHED* ]] || return 1
  [ -x "$AGENT_SECRETS_VENDOR_BIN/age-keygen" ]
}

@test "deps_sops_ok: new installs need the post-quantum floor 3.12.1; 3.10.0 stays the hard floor" {
  local fake="$BATS_TEST_TMPDIR/fakesops"; mkdir -p "$fake"
  printf '#!/bin/sh\necho "sops 3.11.0 (latest)"\n' >"$fake/sops"; chmod +x "$fake/sops"
  PATH="$fake:$PATH" run bash -c ". '$REPO_ROOT/lib/common.sh'; . '$REPO_ROOT/lib/deps.sh'; deps_sops_ok"
  [ "$status" -ne 0 ]
  PATH="$fake:$PATH" run bash -c ". '$REPO_ROOT/lib/common.sh'; . '$REPO_ROOT/lib/deps.sh'; deps_sops_ok \"\$DEPS_SOPS_MIN\""
  [ "$status" -eq 0 ]
  printf '#!/bin/sh\necho "sops 3.12.1 (latest)"\n' >"$fake/sops"
  PATH="$fake:$PATH" run bash -c ". '$REPO_ROOT/lib/common.sh'; . '$REPO_ROOT/lib/deps.sh'; deps_sops_ok"
  [ "$status" -eq 0 ]
}

# Review P10: an upgrade over a CLASSICAL store, offline and below the post-quantum floor, keeps the tools.
_old_toolchain() {  # → $BATS_TEST_TMPDIR/oldtc on PATH: sops 3.11.0, an age without -pq
  local real; real="$(command -v sops)"
  _fake_age "$BATS_TEST_TMPDIR/oldtc" 0 "v1.2.1"
  printf '#!/bin/sh\n[ "$1" = --version ] && { echo "sops 3.11.0 (latest)"; exit 0; }\nexec "%s" "$@"\n' "$real" >"$BATS_TEST_TMPDIR/oldtc/sops"
  chmod +x "$BATS_TEST_TMPDIR/oldtc/sops"
}
_resolve_offline() {  # TOOL
  run env PATH="$BATS_TEST_TMPDIR/oldtc:$PATH" AGENT_SECRETS_DEPS_NO_BREW=1 AGENT_SECRETS_DEPS_BASE_URL=https://127.0.0.1:9 \
    AGENT_SECRETS_VENDOR_BIN="$AGENT_SECRETS_HOME/vendor/bin" \
    bash -c ". '$REPO_ROOT/lib/common.sh'; . '$REPO_ROOT/lib/deps.sh'; _deps_curl() { return 7; }; _deps_resolve $1 required deps_fetch_$1"
}

@test "an offline upgrade over a classical store keeps sops 3.11 and an age without -pq, with a warning" {
  _old_toolchain
  setup_store classical
  _resolve_offline sops
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"your store is classical"* ]] || return 1
  _resolve_offline age
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "the post-quantum floor still binds a fresh install and a post-quantum store when offline" {
  _old_toolchain
  _resolve_offline sops
  [ "$status" -ne 0 ]
  setup_store
  _resolve_offline sops
  [ "$status" -ne 0 ]
}

@test "a pinned fetch that still leaves an age without -pq fails the gate (the post-fetch re-check)" {
  _fake_age "$BATS_TEST_TMPDIR/old" 0 "v1.2.1"
  export AGENT_SECRETS_VENDOR_BIN="$AGENT_SECRETS_HOME/vendor/bin" AGENT_SECRETS_DEPS_NO_BREW=1
  cat >"$BATS_TEST_TMPDIR/drive.sh" <<'SH'
. "$REPO_ROOT/lib/common.sh"; . "$REPO_ROOT/lib/deps.sh"
_stub_fetch() { _fake_age "$AGENT_SECRETS_VENDOR_BIN" 0 v1.2.1; PATH="$AGENT_SECRETS_VENDOR_BIN:$PATH"; hash -r; }
_deps_resolve age required _stub_fetch
SH
  run env PATH="$BATS_TEST_TMPDIR/old:$PATH" bash -c "$(declare -f _fake_age); . '$BATS_TEST_TMPDIR/drive.sh'"
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not install required dependency: age"* ]] || return 1
}

@test "an offline upgrade never keeps a vendored age that cannot run; the working PATH age is kept (S5)" {
  _old_toolchain
  setup_store classical
  mkdir -p "$AGENT_SECRETS_HOME/vendor/bin"
  printf '#!/bin/sh\necho "blocked by policy" >&2; exit 126\n' >"$AGENT_SECRETS_HOME/vendor/bin/age"
  printf '#!/bin/sh\necho "blocked by policy" >&2; exit 126\n' >"$AGENT_SECRETS_HOME/vendor/bin/age-keygen"
  chmod +x "$AGENT_SECRETS_HOME/vendor/bin/age" "$AGENT_SECRETS_HOME/vendor/bin/age-keygen"
  run env PATH="$AGENT_SECRETS_HOME/vendor/bin:$BATS_TEST_TMPDIR/oldtc:$PATH" AGENT_SECRETS_DEPS_NO_BREW=1 \
    AGENT_SECRETS_DEPS_BASE_URL=https://127.0.0.1:9 AGENT_SECRETS_VENDOR_BIN="$AGENT_SECRETS_HOME/vendor/bin" \
    bash -c ". '$REPO_ROOT/lib/common.sh'; . '$REPO_ROOT/lib/deps.sh'; _deps_curl() { return 7; }; _deps_resolve age required deps_fetch_age && command -v age"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$(printf '%s\n' "$output" | tail -1)" == "$BATS_TEST_TMPDIR/oldtc/age" ]] || { echo "$output"; return 1; }
}
