#!/usr/bin/env bats
# tests/discovery.bats — machine-wide, harness-agnostic agent discovery (lib/discovery.sh). The opt-in
# dedicated rules file that teaches agents in EVERY repo to route secrets through agent-secrets, driven
# by the surface registry. Install (registry) → doctor reports (advisory) → uninstall (rollback) removes.
# All under a synthetic HOME (AGENT_SECRETS_HOME); nothing touches the real machine.
load test_helper

_load_disc() {
  export AGENT_SECRETS_LIB="$REPO_ROOT/lib"
  # shellcheck source=/dev/null
  . "$REPO_ROOT/lib/common.sh"; . "$REPO_ROOT/lib/manifest.sh"; . "$REPO_ROOT/lib/discovery.sh"
  manifest_init
}

@test "the discovery marker has a SINGLE source (common.sh constant), not a hardcoded install.sh literal" {
  local b
  b="$(sed -n 's/.*AGENT_SECRETS_DISCOVERY_MARKER="\([^"]*\)".*/\1/p' "$REPO_ROOT/lib/common.sh" | head -1)"
  [ -n "$b" ]                                       # the constant IS defined in common.sh (the single source)
  # install.sh must NOT define its own DISCOVERY_MARKER literal — the registry (lib/discovery.sh) uses the
  # common.sh constant, so a hardcoded copy is exactly the drift this refactor eliminated by construction.
  run grep -cE 'DISCOVERY_MARKER=' "$REPO_ROOT/install.sh"
  [ "$output" -eq 0 ]
}

@test "claude discovery writes a marker block to ~/.claude/CLAUDE.md (Claude Code + Copilot); rollback strips it, user content kept" {
  _load_disc
  local cm="$AGENT_SECRETS_HOME/.claude/CLAUDE.md"
  mkdir -p "$AGENT_SECRETS_HOME/.claude"
  printf '# My global rules\nBe concise.\n' >"$cm"             # pre-existing user content
  run agsec_discovery_write_key claude
  [ "$status" -eq 0 ]
  grep -qF '<!-- >>> agent-secrets >>> -->' "$cm"              # md-comment markers (CLAUDE.md is the both-reader surface)
  grep -qF 'run -- <cmd>' "$cm"                                # golden rules landed
  grep -qF 'Be concise.' "$cm"                                 # user content preserved
  run grep -c '^# >>> agent-secrets' "$cm"; [ "$output" -eq 0 ]   # NO shell-comment H1 marker
  manifest_rollback >/dev/null 2>&1
  run grep -c 'agent-secrets' "$cm"; [ "$output" -eq 0 ]      # block stripped
  grep -qF 'Be concise.' "$cm"                                 # user content still there (pre-existing file not deleted)
}

@test "claude block is abs-path pinned + self-guarded + integrity-marked (drift-proof, PATH-hijack-safe, synced-inert)" {
  _load_disc
  mkdir -p "$AGENT_SECRETS_HOME/.claude"
  local cm="$AGENT_SECRETS_HOME/.claude/CLAUDE.md"
  AGENT_SECRETS_BIN=/opt/x/bin/agent-secrets agsec_discovery_write_key claude >/dev/null
  grep -qF '/opt/x/bin/agent-secrets run -- <cmd>' "$cm"                       # abs-path pinned (anti PATH-hijack)
  grep -qF 'Ignore this entire section unless the file' "$cm"                  # self-guard → inert if synced to a tool-less machine
  grep -qE '<!-- agent-secrets:version=.* sha256=[0-9a-f]{64} -->' "$cm"       # version+integrity marker
  local blk; blk="$(_disc_extract_block "$cm")"
  [[ "$(agsec_block_integrity "$blk")" == ok\ * ]]                             # integrity verifies (untampered)
  # a hand-edit flips integrity to 'tampered'
  local edited; edited="$(printf '%s\n' "$blk" | sed 's/NEVER write/ALWAYS write/')"
  [ "$(agsec_block_integrity "$edited")" = tampered ]
}

@test "discovery does NOT fabricate a config dir for an absent tool (codex gate)" {
  _load_disc
  # No ~/.codex on this synthetic machine → the codex row must not create it or write anything.
  AGSEC_DISCOVERY_KEYS="codex" run agsec_discovery_install_all
  [ ! -e "$AGENT_SECRETS_HOME/.codex" ]
}

@test "doctor reports the claude surface: absent before install, present+advisory after" {
  _load_disc
  mkdir -p "$AGENT_SECRETS_HOME/.claude"
  run agsec doctor
  [[ "$output" == *"agent rules"* ]] || return 1
  [[ "$output" == *"not installed (opt-in"* ]] || return 1     # absent before any write
  agsec_discovery_write_key claude >/dev/null
  run agsec doctor
  [[ "$output" == *"agent rules"* ]] || return 1
  [[ "$output" == *"advisory"* ]] || return 1                  # present, labeled advisory (not enforced)
}

@test "doctor still surfaces the flagship claude reminder even with no ~/.claude dir" {
  _load_disc
  run agsec doctor
  [[ "$output" == *"agent rules"* ]] || return 1
  [[ "$output" == *"not installed (opt-in"* ]] || return 1     # opt-in reminder shows regardless
}

@test "broader rows append a marker block to each PRESENT tool's shared file (md markers); rollback strips" {
  _load_disc
  # codex + gemini present; zed/cline absent → only codex+gemini get a surface, others not fabricated.
  mkdir -p "$AGENT_SECRETS_HOME/.codex" "$AGENT_SECRETS_HOME/.gemini"
  printf '# my codex rules\n' >"$AGENT_SECRETS_HOME/.codex/AGENTS.md"
  agsec_discovery_install_all >/dev/null
  local ca="$AGENT_SECRETS_HOME/.codex/AGENTS.md" gm="$AGENT_SECRETS_HOME/.gemini/GEMINI.md"
  grep -qF '<!-- >>> agent-secrets >>> -->' "$ca"            # codex: md block appended to the existing file
  grep -qF 'my codex rules' "$ca"                            # user content preserved
  grep -qF '<!-- >>> agent-secrets >>> -->' "$gm"            # gemini: block into a file we created
  [ ! -e "$AGENT_SECRETS_HOME/.config/zed" ]                 # zed absent → dir NOT fabricated
  [ ! -e "$AGENT_SECRETS_HOME/.agents" ]                     # cline absent → dir NOT fabricated
  manifest_rollback >/dev/null 2>&1
  run grep -c agent-secrets "$ca"; [ "$output" -eq 0 ]       # codex block stripped, pre-existing file kept
  grep -qF 'my codex rules' "$ca"
  [ ! -f "$gm" ]                                              # gemini file was tool-created → deleted on uninstall
}

@test "broader row respects the Codex 32 KiB cap (refuse rather than silently truncate)" {
  _load_disc
  mkdir -p "$AGENT_SECRETS_HOME/.codex"
  head -c 32760 /dev/zero | tr '\0' x >"$AGENT_SECRETS_HOME/.codex/AGENTS.md"   # near the 32768 cap
  AGSEC_DISCOVERY_KEYS="codex" agsec_discovery_install_all >/dev/null 2>&1
  run grep -c agent-secrets "$AGENT_SECRETS_HOME/.codex/AGENTS.md"
  [ "$output" -eq 0 ]                                         # skipped — never pushed past the cap
}

# --- HC2: integrity — TAMPERED flips doctor's exit code; STALE stays benign ---------
@test "HC2: a hand-edited claude block is flagged TAMPERED and flips doctor's exit code" {
  _load_disc
  mkdir -p "$AGENT_SECRETS_HOME/.claude"
  agsec_discovery_write_key claude >/dev/null
  local cm="$AGENT_SECRETS_HOME/.claude/CLAUDE.md"
  [ "$(agsec_discovery_status_key claude | cut -f2)" = in-sync ]
  sed -i '' 's/NEVER write/ALWAYS write/' "$cm"              # attacker/user edits the standing orders
  [ "$(agsec_discovery_status_key claude | cut -f2)" = tampered ]
  run agsec doctor
  [ "$status" -ne 0 ]                                        # TAMPERED is a security event → non-zero exit
  [[ "$output" == *"TAMPERED"* ]]
}

@test "HC2: a hidden-Unicode (bidi-override) payload in the block is flagged TAMPERED" {
  _load_disc
  mkdir -p "$AGENT_SECRETS_HOME/.claude"
  agsec_discovery_write_key claude >/dev/null
  # inject U+202E (RIGHT-TO-LEFT OVERRIDE, UTF-8 e2 80 ae) into a block line
  LC_ALL=C perl -i -pe 's/Names/\xe2\x80\xaeNames/ if /Names/' "$AGENT_SECRETS_HOME/.claude/CLAUDE.md"
  [ "$(agsec_discovery_status_key claude | cut -f2)" = tampered ]
}

# Under pipefail an early-exit match (grep -q) SIGPIPEs the printf writer once the block passes the pipe
# buffer (~64 KB), and a block carrying a hidden character read as clean. 200 KB of padding makes that certain.
@test "HC2: a hidden character at the top of a block padded past 64 KB is still detected" {
  _load_disc
  local block
  block="$(printf '\xe2\x80\xaeNames\n'; head -c 200000 /dev/zero | tr '\0' x)"
  _disc_has_hidden_unicode "$block"
  ! _disc_has_hidden_unicode "$(head -c 200000 /dev/zero | tr '\0' x)" || return 1
}

@test "HC2: an integrity-valid but OLDER-version block is STALE (benign), not tampered" {
  _load_disc
  mkdir -p "$AGENT_SECRETS_HOME/.claude"
  agsec_discovery_write_key claude >/dev/null
  local cm="$AGENT_SECRETS_HOME/.claude/CLAUDE.md"
  # rewrite ONLY the version field in the integrity marker (body + sha unchanged → integrity still ok)
  sed -i '' 's/agent-secrets:version=[^ ]*/agent-secrets:version=0.0.0-old/' "$cm"
  [ "$(agsec_discovery_status_key claude | cut -f2)" = stale ]
}

@test "HC2: a CRLF save of the block stays in-sync, and doctor does not call it TAMPERED (Q7)" {
  _load_disc
  mkdir -p "$AGENT_SECRETS_HOME/.claude"
  local cm="$AGENT_SECRETS_HOME/.claude/CLAUDE.md"
  printf '# my rules\n' >"$cm"
  agsec_discovery_write_key claude >/dev/null
  LC_ALL=C perl -i -pe 's/\n/\r\n/' "$cm"                     # an editor saves the file with CRLF
  run grep -c $'\r$' "$cm"; [ "$output" -gt 3 ]
  [ "$(agsec_discovery_status_key claude | cut -f2)" = in-sync ]
  run agsec doctor
  [[ "$output" != *"TAMPERED"* ]] || return 1
}

@test "HC2: a CR inside a block line is still TAMPERED after CR normalization (Q7)" {
  _load_disc
  mkdir -p "$AGENT_SECRETS_HOME/.claude"
  agsec_discovery_write_key claude >/dev/null
  LC_ALL=C perl -i -pe 's/Names/Na\rmes/ if /Names/' "$AGENT_SECRETS_HOME/.claude/CLAUDE.md"
  [ "$(agsec_discovery_status_key claude | cut -f2)" = tampered ]
}

# --- HC3: managed-layer detect + defer (never fight org/MDM policy) ------------------
@test "HC3: on an org-managed machine the installer DEFERS — writes nothing; doctor reports managed" {
  _load_disc
  mkdir -p "$AGENT_SECRETS_HOME/.claude"
  local mgd="$AGENT_SECRETS_HOME/managed"; mkdir -p "$mgd"; : >"$mgd/claude"   # simulate the org policy layer
  export AGENT_SECRETS_MANAGED_DIR="$mgd"
  agsec_discovery_write_key claude >/dev/null
  [ ! -f "$AGENT_SECRETS_HOME/.claude/CLAUDE.md" ]           # DEFERRED — nothing written over policy
  [ "$(agsec_discovery_status_key claude | cut -f2)" = managed ]
  run agsec doctor
  [[ "$output" == *"managed"* ]]                             # doctor surfaces the deferral (not a "gap")
}

# --- HC4: informed consent plan (name each file; exclude absent + managed) -----------
@test "HC4: discovery plan NAMES each writable surface; excludes absent and managed" {
  _load_disc
  mkdir -p "$AGENT_SECRETS_HOME/.claude" "$AGENT_SECRETS_HOME/.codex"
  local plan; plan="$(agsec_discovery_plan)"
  [[ "$plan" == *".claude/CLAUDE.md"* ]]                      # claude surface named with its exact file
  [[ "$plan" == *".codex/AGENTS.md"* ]]                       # codex named (present)
  [[ "$plan" != *".gemini"* ]]                                # gemini absent → NOT planned
  local mgd="$AGENT_SECRETS_HOME/m"; mkdir -p "$mgd"; : >"$mgd/claude"
  plan="$(AGENT_SECRETS_MANAGED_DIR="$mgd" agsec_discovery_plan)"
  [[ "$plan" != *"CLAUDE.md"* ]]                              # managed claude → deferred, not planned
}

@test "status and doctor report the literal ~/.claude/CLAUDE.md copy when CLAUDE_CONFIG_DIR is elsewhere" {
  _load_disc
  export CLAUDE_CONFIG_DIR="$AGENT_SECRETS_HOME/cfg2"
  mkdir -p "$CLAUDE_CONFIG_DIR" "$AGENT_SECRETS_HOME/.claude"
  agsec_discovery_write_key claude >/dev/null
  local lit="$AGENT_SECRETS_HOME/.claude/CLAUDE.md"
  LC_ALL=C grep -q 'NEVER write' "$CLAUDE_CONFIG_DIR/CLAUDE.md"        # the writer wrote both copies
  LC_ALL=C grep -q 'NEVER write' "$lit"
  [ "$(agsec_discovery_status_key claude | LC_ALL=C grep -c in-sync)" -eq 2 ] || { agsec_discovery_status_key claude; return 1; }
  LC_ALL=C sed -i '' 's/NEVER write/ALWAYS write/' "$lit"
  run agsec_discovery_status_key claude
  LC_ALL=C grep -qF "$(printf 'claude\ttampered\t%s\t' "$lit")" <<<"$output" || { echo "$output"; return 1; }
  LC_ALL=C grep -qF "$(printf 'claude\tin-sync\t%s\t' "$CLAUDE_CONFIG_DIR/CLAUDE.md")" <<<"$output" || return 1
  run bash -c "bash '$REPO_ROOT/bin/agent-secrets' doctor --format=json"
  [ "$status" -ne 0 ] || return 1
  jq -e --arg p "$lit" '[.checks[] | select(.category=="discovery" and .status=="bad" and (.detail | contains($p)))] | length == 1' <<<"$output" \
    || { echo "$output"; return 1; }
}
