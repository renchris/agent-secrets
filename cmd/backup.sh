#!/usr/bin/env bash
# cmd/backup.sh — push the ENCRYPTED store (ciphertext only) to a private GitHub repo via gh, so a
# lost or dead Mac stays recoverable. This off-machine copy + your password-manager-saved age key =
# a full restore (setup --restore). Names-only AND private-key-safe: only the sops-encrypted
# secrets.env plus PUBLIC metadata ever leave; the age PRIVATE key is never staged, and a hard guard
# refuses the push if any AGE-SECRET-KEY material is detected in the staging area.
set -euo pipefail
. "${AGENT_SECRETS_LIB:?run via bin/agent-secrets}/common.sh"
case "${1:-}" in -h|--help) . "$AGENT_SECRETS_LIB/help.sh"; agsec_help_render backup; exit 0 ;; esac
. "$AGENT_SECRETS_LIB/ui.sh"
. "$AGENT_SECRETS_LIB/store.sh"   # store_file_is_ciphertext (the push guard)

REPO=""
REPLACE=""
ASSUME_YES="${AGENT_SECRETS_UNATTENDED:+1}"   # automation implies "yes" to the create-repo confirm
while [ "${1:-}" != "" ]; do
  case "$1" in
    --repo)    shift; REPO="${1:-}"; [ -n "$REPO" ] || agsec_die "--repo needs an owner/name argument" 2 ;;
    --repo=*)  REPO="${1#--repo=}" ;;
    --yes|-y)  ASSUME_YES=1 ;;
    --replace) REPLACE=1 ;;
    -*)        agsec_unknown_option backup "$1" ;;
    *)         agsec_unexpected_argument backup ;;
  esac
  shift
done
agsec_parse_only_exit

# backup's prerequisite chain is gh → gh auth login → backup. A bare agsec_require gh points at doctor;
# name the actual next step and where the brew-less install recipe lives (P1-5) so the user isn't stuck.
agsec_have gh || agsec_die "backup needs the GitHub CLI (gh), which isn't installed. Install it (brew-less recipe): agent-secrets help onboarding — then run 'gh auth login', then re-run: agent-secrets backup"
agsec_require_devtool git

# Drop OUR OWN egress loopback proxy BEFORE the first gh network call (gh auth status hits GitHub —
# through our allowlist proxy it would be refused unless github.com is allowlisted, killing backup with
# a misleading "not authenticated"). A wrapping claude-agent/run stamps AGENT_SECRETS_EGRESS_PROXY with
# the exact URL it set; backup is a trusted ciphertext-only push, not agent egress, so drop EXACTLY that
# proxy — but KEEP any corporate proxy, INCLUDING a loopback forwarder (Cntlm/px/ZTNA) we did not set.
if [ -n "${AGENT_SECRETS_EGRESS_PROXY:-}" ] && [ "${HTTPS_PROXY:-}" = "$AGENT_SECRETS_EGRESS_PROXY" ]; then
  unset HTTPS_PROXY HTTP_PROXY ALL_PROXY https_proxy http_proxy all_proxy AGENT_SECRETS_EGRESS_PROXY
fi

# Started from a git hook or alias, this inherits GIT_DIR and the like, and they win over `git -C`: the backup was
# then committed to that project, deleting its files there, and pushed to its remote, which may be public.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES \
  GIT_NAMESPACE GIT_PREFIX GIT_GRAFT_FILE GIT_SHALLOW_FILE GIT_REPLACE_REF_BASE GIT_NO_REPLACE_OBJECTS \
  GIT_IMPLICIT_WORK_TREE GIT_INTERNAL_SUPER_PREFIX

# Every gh call gets a 60 s wall-clock bound (stock macOS has no timeout(1)). The alarm survives the
# exec, so a hung gh dies by SIGALRM and the caller sees 142.
_gh_bin="$(command -v gh)"
gh() { /usr/bin/perl -e 'alarm shift; exec { $ARGV[0] } @ARGV; exit 127' 60 "$_gh_bin" "$@"; }

gh auth status >/dev/null 2>&1 || agsec_die "gh is not authenticated — run: gh auth login"

cfg="$(agsec_config_dir)"
[ -f "$(agsec_store_file)" ] || agsec_die "no store to back up — run: agent-secrets setup"
marker="$cfg/backup-repo"

# Resolve the target repo: --repo > saved marker > env > derive <your-login>/agent-secrets-store.
[ -z "$REPO" ] && [ -f "$marker" ] && REPO="$(cat "$marker")"
[ -z "$REPO" ] && [ -n "${AGENT_SECRETS_BACKUP_REPO:-}" ] && REPO="$AGENT_SECRETS_BACKUP_REPO"
if [ -z "$REPO" ]; then
  login="$(gh api user -q .login 2>/dev/null || true)"
  [ -n "$login" ] || agsec_die "could not determine your GitHub login — pass --repo owner/name"
  REPO="$login/agent-secrets-store"
fi
case "$REPO" in */*) : ;; *) agsec_die "--repo must be owner/name (got: $REPO)" 2 ;; esac

errf=""; stage=""
trap 'rm -f "$errf"; [ -z "$stage" ] || rm -rf "$stage"' EXIT
errf="$(mktemp)"

# Ensure the PRIVATE repo exists (creating one is a side effect → confirm unless --yes/UNATTENDED).
# One query, and only GitHub's own "not found" may lead to a create: a network or auth failure must not
# look like a missing repo, and an unreadable isPrivate must not look like a private one.
view_rc=0
is_private="$(gh repo view "$REPO" --json isPrivate -q .isPrivate 2>"$errf")" || view_rc=$?
if [ "$view_rc" -eq 0 ]; then
  case "$is_private" in
    true)  : ;;
    # The ciphertext is safe, but the store's secret-NAME inventory and your age recipients are not for
    # the public — refuse to push into a public repo.
    false) agsec_die "$REPO is PUBLIC — refusing to back up there (the encrypted store's secret-name inventory must stay private). Make it private, or choose another repo with --repo." ;;
    *)     agsec_fail error "Couldn't confirm $REPO is private (gh returned '$is_private')." "gh repo view $REPO" "Check" ;;
  esac
elif grep -q 'Could not resolve to a Repository' "$errf" 2>/dev/null; then
  if [ -z "$ASSUME_YES" ] && agsec_noninteractive; then
    agsec_need_confirmation "create $REPO" --yes "agent-secrets backup --repo $REPO --yes"
  fi
  if [ -z "$ASSUME_YES" ]; then
    ui_confirm "Create PRIVATE GitHub repo $REPO for your encrypted-store backup?" y \
      || agsec_canceled "backup cancelled — nothing was created (pass --yes to skip this prompt)"
  fi
  gh repo create "$REPO" --private >/dev/null 2>&1 || agsec_die "could not create $REPO (check gh permissions)"
  agsec_receipt "created private repo $REPO"
else
  why="$(head -n 1 "$errf" 2>/dev/null || true)"
  [ "$view_rc" -ne 142 ] || why="gh timed out after 60 s"
  agsec_fail network "Couldn't look up $REPO: ${why:-gh exited $view_rc}." "gh auth status" "Check your network and auth, then re-run"
fi

# A stalled transfer (under 1 KB/s for 60 s) aborts instead of hanging; covers the clone's git and the push.
export GIT_HTTP_LOW_SPEED_LIMIT=1000 GIT_HTTP_LOW_SPEED_TIME=60

# Stage CIPHERTEXT ONLY into a fresh clone (gh clone handles auth + the remote URL).
stage="$(mktemp -d)"
gh repo clone "$REPO" "$stage" >/dev/null 2>&1 || agsec_die "could not clone $REPO"
# Use the repo's ACTUAL default branch (empty repo → the clone's unborn branch, usually main). Forcing
# `main` onto a repo whose default is `master` made every subsequent backup a non-fast-forward reject.
branch="$(git -C "$stage" symbolic-ref --short HEAD 2>/dev/null || echo main)"

# Every name written below must be absent or a regular file in the clone. All are checked in one pass
# before the first write, so every write stays inside the clone and nothing is half-written.
for f in secrets.env .sops.yaml manifest.toml manifest.toml.tmp age.pub recovery.pub former-primary.pub README.md; do
  if [ -L "$stage/$f" ] || { [ -e "$stage/$f" ] && [ ! -f "$stage/$f" ]; }; then
    agsec_die "refusing to back up — $f in $REPO is not a regular file; replace it with a regular file (or remove it) in the repo, then re-run"
  fi
done

# Every public key this Mac's store is or was wrapped to: the recorded recipients, the local public keys,
# and what a restore or a rekey leaves behind (former-primary.pub, the staged pre-rekey copies, the legacy
# key kept for --rollback). Public halves only; age-keygen -y never prints the private key.
_backup_local_keys() {
  local f
  store_recorded_recipients
  for f in "$cfg/age.pub" "$cfg/recovery.pub" "$cfg/former-primary.pub" "$cfg/.rekey/pre/age.pub" "$cfg/.rekey/pre/recovery.pub"; do
    [ -s "$f" ] && tr -d '[:space:]' <"$f" && printf '\n'
  done
  [ -s "$cfg/age.key.legacy" ] && age-keygen -y "$cfg/age.key.legacy" 2>/dev/null
  return 0
}
# A clone that already holds a store wrapped to none of those keys is another Mac's backup (each Mac mints
# its own keys, and every Mac defaults to <login>/agent-secrets-store). Copying over it would leave HEAD
# unrestorable with that Mac's saved key, with nothing saying the old store is only in history (core F4).
# A repo this Mac backed up to before (the saved marker) is ours: a finished rekey leaves no record of the
# old keys, so that case must not refuse. Public recipient lines only; nothing is decrypted.
if [ -z "$REPLACE" ] && [ -s "$stage/secrets.env" ] && [ "$(cat "$marker" 2>/dev/null || true)" != "$REPO" ]; then
  theirs="$(LC_ALL=C sed -n 's/^sops_age__list_[0-9]*__map_recipient=//p' "$stage/secrets.env" | sort -u)"
  mine="$(_backup_local_keys | grep . || true)"
  if [ -n "$theirs" ] && { [ -z "$mine" ] || ! grep -qxF -f <(printf '%s\n' "$mine") <<<"$theirs"; }; then
    agsec_fail confirmation_required "$REPO already holds a store encrypted to keys this Mac does not have (another Mac's backup?). Backing up would replace it, and its own saved key could no longer restore the latest copy. Choose another repo, or re-run with --replace to replace it (the old store stays in the repo's history)." \
      "agent-secrets backup --repo <owner>/<other-name>" "Back up to a repo of its own"
  fi
fi

# Names the previous backup holds and this store does not: another machine that shares the repo pushed them,
# and this push replaces the whole file (LC-04). Names only; read before the copy below overwrites it.
_backup_names_in() { LC_ALL=C sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p' "$1" 2>/dev/null | grep -v '^sops_' | LC_ALL=C sort -u; }
dropped="" dropped_rev=""
if [ -s "$stage/secrets.env" ] && [ -s "$cfg/secrets.env" ]; then
  dropped="$(LC_ALL=C comm -23 <(_backup_names_in "$stage/secrets.env") <(_backup_names_in "$cfg/secrets.env") | paste -sd, - | sed 's/,/, /g')"
  dropped_rev="$(git -C "$stage" rev-parse --short HEAD 2>/dev/null)" || dropped_rev=""
fi

# The encrypted store + PUBLIC metadata needed to use it. NEVER age.key / recovery.key (private keys).
copied=0
# former-primary.pub (public) records that the store was restored with its recovery key, so the primary of
# the Mac it came from still opens it; it travels with the backup so the next restore keeps saying so.
for f in secrets.env .sops.yaml manifest.toml age.pub recovery.pub former-primary.pub; do
  [ -f "$cfg/$f" ] || continue
  cp "$cfg/$f" "$stage/$f"; copied=1
done
[ "$copied" = 1 ] || agsec_die "nothing to back up (no store files under $cfg)"

# Strip the colleague-share SOCIAL GRAPH (shared_with/shared_at/direction + received: sources) from the
# PUSHED manifest — pushing it would publish who-shared-with-whom to GitHub. Mirrors uninstall keep-mode.
if [ -f "$stage/manifest.toml" ]; then
  { store_manifest_strip_sharing "$stage/manifest.toml" >"$stage/manifest.toml.tmp" 2>/dev/null \
    && mv "$stage/manifest.toml.tmp" "$stage/manifest.toml"; } \
    || agsec_die "could not take the names of who you shared with out of the backup's manifest.toml, so nothing was pushed (is the disk full?)"
fi

# Hard invariants before anything leaves the Mac (defense in depth):
#  (1) NO private-key material (the file list already excludes age.key; this catches a future mistake).
#      Matched by key SHAPE so a hybrid (AGE-SECRET-KEY-PQ-1…) or plugin identity is caught too; .git is
#      skipped (its objects are compressed, and what matters is the tree about to be committed).
#      /usr/bin/grep, and only its "no match" (exit 1) passes: a grep that cannot run the pattern (ugrep
#      first on PATH exits 2 on it) must refuse, never read as "no key found" (G-r7). LC_ALL=C: in a UTF-8
#      locale a byte that is not valid UTF-8 earlier on the line hid a key from the match (R12-C3).
_krc=0; LC_ALL=C /usr/bin/grep -rqliE --exclude-dir=.git "$AGENT_SECRETS_PRIVKEY_ERE" "$stage" 2>/dev/null || _krc=$?
if [ "$_krc" -ne 1 ]; then
  [ "$_krc" -eq 0 ] || agsec_die "refusing to push — the private-key check could not run (grep exit $_krc); backup is ciphertext-only"
  agsec_die "refusing to push — private age key material detected in staging (backup is ciphertext-only)"
fi
#  (2) secrets.env must be sops CIPHERTEXT on every line: one plaintext entry beside encrypted ones (a name
#      v0.1.3 stored under sops's `_unencrypted` suffix, or a hand edit) would stay in the repo's history.
if [ -f "$stage/secrets.env" ] && ! store_file_is_ciphertext "$stage/secrets.env"; then
  agsec_die "refusing to push — secrets.env is not sops ciphertext on every line; aborting to avoid pushing plaintext. Re-encrypt it with any add (agent-secrets add NAME), then re-run backup"
fi

# A README in the backup repo (written once) so a future you knows what this is and how to restore.
if [ ! -f "$stage/README.md" ]; then
  { printf '# agent-secrets encrypted-store backup\n\n'
    printf 'Ciphertext only, sops+age encrypted. USELESS without your age PRIVATE key (saved in your\n'
    printf 'password manager, NEVER stored here). Restore: copy secrets.env into ~/.config/secrets/,\n'
    printf 'then run:  agent-secrets setup --restore  and paste your saved key. Copy former-primary.pub too\n'
    printf 'if this repo has one: it records that the store was once restored with its recovery key.\n'
    printf 'Run it in a terminal: it asks for your saved RECOVERY key, and keeps it only if it matches.\n\n'
    printf 'Key class: if age.pub here starts with age1pq1 the store is post-quantum (hybrid ML-KEM-768 +\n'
    printf 'X25519); otherwise it is classical X25519. A commit made under classical keys stays classical\n'
    printf 'forever, so only rotating a secret at its provider retires an old copy.\n'; } >"$stage/README.md"
fi

# -f: a global gitignore with `*.env` in it is common, and it left the store out of a backup reported as done.
git -C "$stage" add -A -f || agsec_die "could not stage the backup; nothing was pushed"
[ ! -f "$stage/secrets.env" ] || git -C "$stage" ls-files --error-unmatch secrets.env >/dev/null 2>&1 \
  || agsec_die "git did not take secrets.env into the backup; nothing was pushed"
if git -C "$stage" diff --cached --quiet 2>/dev/null; then
  agsec_receipt "backup already up to date ($REPO)"
else
  git -C "$stage" -c user.email="agent-secrets@localhost" -c user.name="agent-secrets" \
    commit -q -m "backup $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  git -C "$stage" push -q -u origin "HEAD:$branch" 2>/dev/null || agsec_die "push to $REPO failed (check gh auth + repo access)"
  agsec_receipt "encrypted store backed up to $REPO (ciphertext only)"
  [ -z "$dropped" ] || agsec_receipt_attn "the previous backup held secrets this Mac's store does not: $dropped. They are not in the new backup (another machine may have pushed them); commit ${dropped_rev:-before this one} in $REPO still holds them. Add them here and back up again to keep them in the latest copy."
fi

# History check, names and counts only: how many commits of the backup still hold a store wrapped to keys
# other than this store's current ones (a rekey cannot reach them; rotating a secret at its provider is
# what retires an old copy). Reads public recipient lines from the clone's history; nothing is decrypted.
_backup_retired_report() {
  local cur c r total=0 old=0 classical=0
  cur="$(store_recorded_recipients | sort)"
  [ -n "$cur" ] || return 0
  while IFS= read -r c; do
    r="$(git -C "$stage" show "$c:secrets.env" 2>/dev/null | sed -n 's/^sops_age__list_[0-9]*__map_recipient=//p' | sort)"
    [ -n "$r" ] || continue
    total=$((total + 1))
    [ "$r" != "$cur" ] || continue
    old=$((old + 1))
    grep -qv '^age1\(tag\)\{0,1\}pq1' <<<"$r" && classical=$((classical + 1))
  done < <(git -C "$stage" rev-list HEAD -- secrets.env 2>/dev/null)
  [ "$old" -gt 0 ] || return 0
  agsec_receipt_attn "backup history: $old of $total commits hold the store wrapped to keys other than your current ones ($classical with a classical key). Those copies stay readable by the old keys; only rotating a secret at its provider retires them."
}
_backup_retired_report

# Record the target so doctor can report the off-machine second copy.
printf '%s\n' "$REPO" | agsec_atomic_write "$marker" || agsec_die "could not record the backup target in $marker"
printf '%s\n' "$REPO"
