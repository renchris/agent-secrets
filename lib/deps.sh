# shellcheck shell=bash
# lib/deps.sh — no-sudo dependency resolver for age / sops / jq.
# gum was resolved here until 2026-09-11. It is gone: lib/ui.sh no longer uses it (its
# full-screen widget dropped our declared defaults, truncated prompts on resize, and blocked on
# terminal capability queries — docs/plans/ONE_COMMAND_SETUP_V2.md B3/B4), so fetching it was a
# download on the install critical path that bought nothing.
# Sourced by install.sh AFTER lib/common.sh. Names-only (never handles a secret value).
#
# WHY this exists: the original installer required Homebrew, whose bootstrap needs an interactive
# `sudo` password — the #1 blocker on a fresh/brew-less corporate Mac (ONE_COMMAND_INSTALL_FEEDBACK.md).
# age/sops/jq are each a single static binary, so we resolve each WITHOUT sudo, in this order:
#   1. already on PATH and adequate (age: can mint post-quantum keys; sops: >= the PQ floor) → use it
#   2. Homebrew present (no install of brew itself) → `brew install <tool>` (still no sudo)
#   3. else → download a PINNED, SHA-256-verified static binary into <install>/vendor/bin
# The pinned digests below were computed by downloading each official GitHub release asset and
# `shasum -a 256`-ing it (verified 2026-07-13 on macOS 15.6.1 arm64). Bumping a dep = re-pin here.
#
# Corporate-hardening baked in (from the install red-team):
#   • curl -fL  — follow the github.com → objects.githubusercontent.com 302 (bare curl saves the
#                 redirect HTML as a "binary"); the SHA-256 gate then also catches a DLP-tampered body.
#   • arch via `sysctl hw.optional.arm64` — `uname -m` reports x86_64 under a Rosetta-translated shell.
#   • ad-hoc codesign only if a binary won't exec — a truly-unsigned arm64 Mach-O is SIGKILLed by AMFI;
#     Go binaries (age/sops/jq here) are already linker-ad-hoc-signed, so this is a rarely-taken safety net.
#   • curl sets NO com.apple.quarantine xattr, so Gatekeeper never gates these — no "unidentified
#     developer" wall (that is exactly why rustup/deno/bun curl-installers work). We still strip it,
#     belt-and-suspenders, for the mirror/Finder-download path.
# The one blocker with no userland fix is a binary-allowlisting agent (Santa/EDR) in lockdown mode —
# which blocks Homebrew bottles too; deps_ensure fails LOUD with the exact host to allowlist.

# --- minimum versions -----------------------------------------------------------
# sops added SOPS_AGE_KEY_CMD (the env var this tool decrypts through) in v3.10.0 (2025-03-30). An
# older sops silently ignores it and the store won't decrypt via the Keychain selector — the feedback's
# BLOCKER #4. A PATH sops below this is treated as "not adequate" and we vendor 3.13.2 instead.
# shellcheck disable=SC2034  # read by cmd/doctor.sh (the classical-store floor)
DEPS_SOPS_MIN="3.10.0"
# Post-quantum (hybrid ML-KEM-768 + X25519) keys need a sops that links age >= 1.3. sops v3.12.0 was the
# first such tag but has no published release, so 3.12.1 is the first usable one; 3.10/3.11 fail on a
# hybrid store (getsops/sops #2057). New installs require this floor, because setup mints hybrid keys.
# 3.10.0 stays the hard floor for an existing classical store (doctor reports this one only when the
# store or a public key is hybrid).
DEPS_SOPS_PQ_MIN="3.12.1"

# --- pinned release coordinates (bump = re-pin the sibling SHA) ------------------
DEPS_AGE_VER="v1.4.0"
DEPS_SOPS_VER="v3.13.2"
DEPS_JQ_VER="jq-1.8.2"

# Source host — overridable for an internal mirror / air-gapped install (mirror the release assets
# under the same <org>/<repo>/releases/download/<tag>/ layout). Distinct from AGENT_SECRETS_BASE_URL
# (which points at the agent-secrets tarball mirror) so the two can live on different hosts.
_deps_base() { printf '%s\n' "${AGENT_SECRETS_DEPS_BASE_URL:-https://github.com}"; }

# Where vendored binaries land. install.sh sets AGENT_SECRETS_VENDOR_BIN=<install>/vendor/bin; at
# runtime common.sh derives the same path and prepends it to PATH.
_deps_vendor_bin() {
  if [ -n "${AGENT_SECRETS_VENDOR_BIN:-}" ]; then printf '%s\n' "$AGENT_SECRETS_VENDOR_BIN"; return; fi
  local root; root="$(cd -P "$(dirname "${BASH_SOURCE[0]:-$0}")/.." >/dev/null 2>&1 && pwd)"
  printf '%s\n' "${root:-$PWD}/vendor/bin"
}

# --- arch (Rosetta-proof) -------------------------------------------------------
# Canonical: arm64 | amd64. Per-tool asset tokens differ — mapped in each fetcher.
deps_arch() {
  if [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = 1 ]; then printf 'arm64\n'; return; fi
  case "$(uname -m 2>/dev/null)" in arm64|aarch64) printf 'arm64\n' ;; *) printf 'amd64\n' ;; esac
}

# --- version compare: `_deps_ver_ge A B` → 0 iff A >= B (dotted numeric) ---------
# Pure parameter-expansion (no arrays / no IFS games) so it behaves identically under bash 3.2, a newer
# bash, and zsh. Compares field-by-field left to right; a non-numeric or missing field counts as 0.
_deps_ver_ge() {
  local a="$1" b="$2" x y
  while [ -n "$a" ] || [ -n "$b" ]; do
    x="${a%%.*}"; y="${b%%.*}"                                   # leading field of each
    case "$a" in *.*) a="${a#*.}" ;; *) a="" ;; esac            # advance past it (or exhaust)
    case "$b" in *.*) b="${b#*.}" ;; *) b="" ;; esac
    case "$x" in ''|*[!0-9]*) x=0 ;; esac
    case "$y" in ''|*[!0-9]*) y=0 ;; esac
    if [ "$x" -gt "$y" ]; then return 0; fi
    if [ "$x" -lt "$y" ]; then return 1; fi
  done
  return 0   # all fields equal
}

# --- adequacy per tool (presence, + version where it matters) -------------------
# The version sops reports, a leading "v" stripped ("" when sops is absent or will not run).
deps_sops_version() {
  local v; v="$(sops --version 2>/dev/null | head -1 | awk '{print $2}')" || v=""
  printf '%s\n' "${v#v}"
}
# deps_sops_ok [MIN] — sops present and >= MIN (default: the post-quantum floor new installs need).
deps_sops_ok() {
  agsec_have sops || return 1
  local v; v="$(deps_sops_version)"
  [ -n "$v" ] || return 1
  _deps_ver_ge "$v" "${1:-$DEPS_SOPS_PQ_MIN}"
}
# age can mint post-quantum keys iff `age-keygen` knows the -pq flag (age >= 1.3.0). A CAPABILITY probe,
# not a version compare: distro builds of 1.3.0 print "(devel)" and `_deps_ver_ge` reads "v1.3.1" as 0.
# Captured, not piped into grep -q, so an early grep exit cannot SIGPIPE the probe under pipefail.
deps_age_pq_ok() {
  agsec_have age-keygen || return 1
  local h; h="$(age-keygen --help 2>&1)" || true
  case "$h" in *-pq*) return 0 ;; esac
  return 1
}
_deps_ok() {
  case "$1" in
    age)  agsec_have age && agsec_have age-keygen && deps_age_pq_ok ;;
    sops) deps_sops_ok ;;
    jq)   agsec_have jq ;;
    *)    return 1 ;;
  esac
}

# --- download + verify primitive (the security-critical, unit-tested core) ------
# -L follows the release 302 to the CDN. Timeouts are sized for the ~50 MB sops binary (600 s is ~84 KB/s);
# --retry backs off and retries only transient errors, never a 404 (so no --retry-all-errors), and
# --retry-max-time caps the total wait. --no-progress-meter (curl 7.67+) keeps curl's "Will retry" notice,
# which -sS silences; older curl falls back to -sS. Exit codes pass through the stderr filter unchanged.
_DEPS_CURL_QUIET=""
_deps_retry_notice() {
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in *"Will retry"*) printf '%s\n' "Retrying automatically…" ;; *) printf '%s\n' "$line" ;; esac
  done
}
_deps_curl() {
  if [ -z "$_DEPS_CURL_QUIET" ]; then
    if curl --no-progress-meter --version >/dev/null 2>&1; then _DEPS_CURL_QUIET=--no-progress-meter
    else _DEPS_CURL_QUIET=-sS; fi
  fi
  # pipefail in a subshell, not `return ${PIPESTATUS[0]}`: under bash 3.2 a DEBUG trap resets PIPESTATUS
  # before the return runs, which turned a failed download into rc 0. The filter itself always exits 0.
  ( set -o pipefail
    curl -fL "$_DEPS_CURL_QUIET" --proto '=https' --tlsv1.2 \
      --connect-timeout 15 --max-time 600 --retry 3 --retry-connrefused --retry-max-time 900 \
      "$@" 2>&1 1>&3 3>&- | _deps_retry_notice >&2 ) 3>&1
}

# _deps_download_verify URL EXPECTED_SHA256 DEST — fetch to a temp, verify, then atomically move to
# DEST. FAILS CLOSED: on download failure OR any SHA mismatch, DEST is NOT written and we return 1.
_deps_download_verify() {
  local url="$1" want="$2" dest="$3" tmp got
  tmp="$(mktemp "${dest}.dl.XXXXXX")" || return 1
  if ! _deps_curl "$url" -o "$tmp"; then rm -f "$tmp"; return 1; fi
  got="$(shasum -a 256 "$tmp" 2>/dev/null | awk '{print $1}')"
  if [ "$got" != "$want" ]; then
    rm -f "$tmp"; agsec_warn "dependency SHA-256 mismatch — refusing ${url##*/} (got ${got:-none})"; return 1
  fi
  mv -f "$tmp" "$dest"
}

# Make a placed binary runnable, without sudo: exec bit, drop any quarantine (no-op for curl; belt for
# a mirror/Finder download), and ad-hoc self-sign ONLY if it won't already execute (rare — all current
# assets are linker-ad-hoc-signed). Verifies-by-execution, which also catches a wrong-arch download.
_deps_finalize() {
  local dest="$1"
  chmod +x "$dest" 2>/dev/null || true
  xattr -d com.apple.quarantine "$dest" 2>/dev/null || true
  if ! "$dest" --version >/dev/null 2>&1; then
    codesign -s - --force "$dest" >/dev/null 2>&1 || true
    "$dest" --version >/dev/null 2>&1
  fi
}

# --- per-tool fetchers (pinned SHA-256 inline; each returns 0 on a verified install) --------------
deps_fetch_age() {   # tar.gz → binaries at age/age and age/age-keygen
  local arch sha url vbin tmp; arch="$(deps_arch)"; vbin="$(_deps_vendor_bin)"; mkdir -p "$vbin"
  case "$arch" in
    arm64) sha="4df1e454ac5385da12332df159e74c1c834cd59aac80dc084d0dcac3a9ce4876" ;;
    *)     sha="1e85787809b37cd1917f67029f47f47ee9c9940545beb1f60e08ee5feac3fade" ;;
  esac
  url="$(_deps_base)/FiloSottile/age/releases/download/${DEPS_AGE_VER}/age-${DEPS_AGE_VER}-darwin-${arch}.tar.gz"
  tmp="$(mktemp -d)" || return 1
  _deps_download_verify "$url" "$sha" "$tmp/age.tgz" || { rm -rf "$tmp"; return 1; }
  tar -xzf "$tmp/age.tgz" -C "$tmp" age/age age/age-keygen 2>/dev/null \
    || tar -xzf "$tmp/age.tgz" -C "$tmp" 2>/dev/null || { rm -rf "$tmp"; return 1; }
  if ! cp "$tmp/age/age" "$vbin/age" || ! cp "$tmp/age/age-keygen" "$vbin/age-keygen"; then
    rm -rf "$tmp"; return 1
  fi
  rm -rf "$tmp"; _deps_finalize "$vbin/age"; _deps_finalize "$vbin/age-keygen"
}

deps_fetch_sops() {   # raw binary
  local arch sha url vbin; arch="$(deps_arch)"; vbin="$(_deps_vendor_bin)"; mkdir -p "$vbin"
  case "$arch" in
    arm64) sha="412c475b52f167f1facd75d564422ffd1fa5302aaa7a404bdf4e30087e04b5a8" ;;
    *)     sha="5a66836229ff4a73779b19644b6db28fd574a6b995c15fc333469b2f93ee2acd" ;;
  esac
  url="$(_deps_base)/getsops/sops/releases/download/${DEPS_SOPS_VER}/sops-${DEPS_SOPS_VER}.darwin.${arch}"
  _deps_download_verify "$url" "$sha" "$vbin/sops" || return 1
  _deps_finalize "$vbin/sops"
}

deps_fetch_jq() {   # raw binary (arch token amd64, like age/sops)
  local arch sha url vbin; arch="$(deps_arch)"; vbin="$(_deps_vendor_bin)"; mkdir -p "$vbin"
  case "$arch" in
    arm64) sha="2d75340ba57a4b4b4c8708a21c2dc8e958a48aaa8bba13b27f77f6e4c0eca07e" ;;
    *)     sha="e94b266e3c26690550006abe63152b782280f4e14374accdf04cbde844f00bc0" ;;
  esac
  url="$(_deps_base)/jqlang/jq/releases/download/${DEPS_JQ_VER}/jq-macos-${arch}"
  _deps_download_verify "$url" "$sha" "$vbin/jq" || return 1
  _deps_finalize "$vbin/jq"
}

# --- orchestration --------------------------------------------------------------
# _deps_resolve TOOL required|optional FETCH_FN — PATH → brew → pinned download; die (required) or
# warn (optional) if all three miss. Homebrew is skipped when AGENT_SECRETS_DEPS_NO_BREW is set
# (force the pinned path). Every tool below is now REQUIRED — the optional tier has no members.
_deps_resolve() {
  local tool="$1" need="$2" fetch="$3"
  if _deps_ok "$tool"; then agsec_note "  $tool: using $(command -v "$tool")"; return 0; fi
  if agsec_have brew && [ -z "${AGENT_SECRETS_DEPS_NO_BREW:-}" ]; then
    agsec_note "  $tool: brew install…"
    brew install "$tool" >/dev/null 2>&1 || true
    hash -r 2>/dev/null || true
    _deps_ok "$tool" && { agsec_note "  $tool: installed via Homebrew"; return 0; }
  fi
  agsec_note "  $tool: fetching pinned, SHA-256-verified binary (no sudo)…"
  if "$fetch" && _deps_ok "$tool"; then agsec_receipt "$tool ready (vendored)"; return 0; fi
  # A vendored copy that cannot run (blocked by policy) must not shadow the PATH one we would keep.
  if [ "$need" = required ] && _deps_store_is_classical; then
    case "$tool" in age) _deps_drop_dead "$(_deps_vendor_bin)/age" "$(_deps_vendor_bin)/age-keygen" ;;
                    sops) _deps_drop_dead "$(_deps_vendor_bin)/sops" ;; esac
  fi
  if [ "$need" = required ] && _deps_store_is_classical && _deps_classical_ok "$tool"; then
    agsec_warn "the pinned $tool download failed; keeping $(command -v "$tool"), which is below the post-quantum floor: your store is classical (X25519), which it still serves. Post-quantum keys (agent-secrets rekey) need age >= 1.3.0 and sops >= $DEPS_SOPS_PQ_MIN."
    return 0
  fi
  if [ "$need" = optional ]; then
    agsec_warn "$tool is optional and could not be installed — continuing (plain-text UI fallback)"
    return 0
  fi
  agsec_die "could not install required dependency: $tool.
  The pinned download from $(_deps_base) may be blocked. On a corporate Mac the usual causes:
    • egress allows github.com but NOT objects.githubusercontent.com (the release-asset CDN) —
      ask IT to allow *.githubusercontent.com, or set a proxy: export HTTPS_PROXY=…
    • a binary-allowlisting agent (Santa / EDR) in lockdown mode blocks un-notarized binaries
      (note: this blocks Homebrew bottles too — brew is not a workaround here)
    • air-gapped: mirror the release assets and set AGENT_SECRETS_DEPS_BASE_URL=<mirror>
  Or install $tool yourself$(case "$tool" in sops) printf ' (>= %s)' "$DEPS_SOPS_PQ_MIN" ;; age) printf ' (>= 1.3.0, for post-quantum keys)' ;; esac) onto PATH, then re-run."
}

# An existing CLASSICAL store (no post-quantum public key or recipient anywhere) keeps working with tools
# below the post-quantum floor, so an UPGRADE that cannot reach that floor (no brew, the release host
# blocked) keeps them rather than dying half-installed. A fresh install and rekey keep the hard floor.
_deps_store_is_classical() {
  [ -s "$(agsec_store_file)" ] || return 1
  ! grep -qE '(^|=)[[:space:]]*age1(tag)?pq1' "$(agsec_store_file)" "$(agsec_age_pub_file)" \
      "$(agsec_config_dir)/recovery.pub" 2>/dev/null
}
# Remove vendored binaries that do not run (`--version` or `--help` fails), so PATH resolves past them.
_deps_drop_dead() {
  local b
  for b in "$@"; do
    [ -e "$b" ] || continue
    "$b" --version >/dev/null 2>&1 || "$b" --help >/dev/null 2>&1 || rm -f "$b"
  done
  hash -r 2>/dev/null || true
}
_deps_classical_ok() {
  case "$1" in
    # They must RUN: a vendored copy that Santa/EDR blocks sits first on PATH and would shadow a working one.
    age)  age --version >/dev/null 2>&1 && age-keygen --help >/dev/null 2>&1 ;;
    sops) deps_sops_ok "$DEPS_SOPS_MIN" ;;
    *)    return 1 ;;
  esac
}

# deps_ensure — resolve the whole toolchain. Prepends vendor/bin so anything fetched here is visible
# to the rest of the install (and matches the runtime PATH common.sh sets for the wrappers).
deps_ensure() {
  local vbin; vbin="$(_deps_vendor_bin)"
  case ":$PATH:" in *":$vbin:"*) : ;; *) PATH="$vbin:$PATH"; export PATH ;; esac
  agsec_log "Ensuring toolchain (age, sops, jq) — no sudo, no Homebrew required:"
  _deps_resolve age  required deps_fetch_age
  _deps_resolve sops required deps_fetch_sops
  _deps_resolve jq   required deps_fetch_jq
}
