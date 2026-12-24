#!/usr/bin/env bash
# cmd/share.sh — `share <NAME> --to <recipient>`: encrypt ONE secret to a colleague's age key and print
# a paste-able v1 envelope. The don't-share ladder (lib/ladder.sh) runs FIRST; only its terminal rung
# produces the blob. Names-only: the value flows STDIN → `age` → armor, never into a var/argv/stdout.
set -euo pipefail
. "${AGENT_SECRETS_LIB:?run via bin/agent-secrets}/common.sh"
case "${1:-}" in -h|--help) . "$AGENT_SECRETS_LIB/help.sh"; agsec_help_render share; exit 0 ;; esac
# shellcheck source=lib/store.sh
. "$AGENT_SECRETS_LIB/store.sh"
# shellcheck source=lib/ladder.sh
. "$AGENT_SECRETS_LIB/ladder.sh"
# shellcheck source=lib/deps.sh
. "$AGENT_SECRETS_LIB/deps.sh"

# --- parse ----------------------------------------------------------------------
name="" to="" singleton="" verify="" sign="" rename=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --to)        [ "$#" -ge 2 ] || agsec_die "share: --to <recipient> is required" 2; to="$2"; shift 2 ;;
    --to=*)      to="${1#--to=}"; shift ;;
    --singleton) singleton=1; shift ;;
    --verify)    verify=1; shift ;;
    --sign)      sign=1; shift ;;
    --rename)    [ "$#" -ge 2 ] || agsec_die "share: --rename <NEW> requires a value" 2; rename="$2"; shift 2 ;;
    --rename=*)  rename="${1#--rename=}"; shift ;;
    # (--rename value is grammar-checked after the loop, once we know whether it was given)
    -*)          agsec_unknown_option share "$1" ;;
    *)           if [ -z "$name" ]; then name="$1"; else agsec_unexpected_argument share; fi; shift ;;
  esac
done
[ -n "$name" ] || agsec_die "usage: agent-secrets share <NAME> --to <age1…|github:user|self> [--singleton] [--verify] [--sign] [--rename NEW]" 2
[ -n "$to" ]   || agsec_die "share: --to <recipient> is required" 2
# Validate --rename against the store-NAME grammar NOW (same as the positional NAME below). Without this
# an invalid label is emitted in the envelope and the recipient's receive rejects it — a fail-LATE error
# the sender never sees while still reporting success.
if [ -n "$rename" ]; then
  case "$rename" in
    [A-Za-z_]*[!A-Za-z0-9_]* | [!A-Za-z_]*) agsec_die "share: --rename '$rename' is not a valid name — use letters, digits, underscore (start with a letter/_)" 2 ;;
  esac
fi
agsec_parse_only_exit

# --- work area (0700; holds only the temp github keyfile + armor) ---------------
workdir="$(mktemp -d "${TMPDIR:-/tmp}/agsec-share.XXXXXX")"; chmod 700 "$workdir"
trap 'rm -rf "$workdir"' EXIT

# --- 2. agent-session refuse + interactive confirm source -----------------------
agsec_in_agent_session && agsec_die "share refuses inside an agent session (transcripts are secret-bearing)"
confirm_src="${AGSEC_CONFIRM_SRC:-/dev/tty}"
# The REAL agent-exfil boundary (design §3.10): require a genuine CONTROLLING TERMINAL (agsec_src_is_tty
# tests `[ -t ]` on the opened fd), NOT mere openability — `( : < file )` passes for any readable "y"
# file, so an `env -u CLAUDECODE …` agent could set AGSEC_CONFIRM_SRC to one and slip past, printing the
# ciphertext into its transcript. NOT gated by AGENT_SECRETS_UNATTENDED — that flag only auto-answers
# the y/N confirm (step 7), never this gate. CI / AGENT_SECRETS_NONINTERACTIVE turn the confirm into this
# refusal too: non-interactive mode never grants consent.
if agsec_noninteractive_requested || ! agsec_src_is_tty "$confirm_src"; then
  agsec_fail missing_input "share needs an interactive terminal — run it in Terminal.app (no flag skips this gate, by design)"
fi

# --- 3. canary refuse (hard, no confirm) ----------------------------------------
[ "$name" = "$AGENT_SECRETS_CANARY_NAME" ] \
  && agsec_die "refusing to share the canary '$AGENT_SECRETS_CANARY_NAME' — sharing the tripwire poisons breach detection on both machines"

# Reject a syntactically-invalid NAME up front (store names are ^[A-Za-z_][A-Za-z0-9_]*$). Without
# this, a dot-for-underscore typo slips past store_has's grep (^NAME=, where '.' is a wildcard) and
# dies later with a raw sops/age error instead of a clean, fail-fast "no such secret".
case "$name" in
  [A-Za-z_]*[!A-Za-z0-9_]* | [!A-Za-z_]*) agsec_die "no such secret: $name" ;;
esac

# The recipient's receive refuses a label that programs read as a setting, and asks about one that is not
# credential-shaped: say so here, before anything is shared.
env_name="${rename:-$name}"
case "$(agsec_name_class "$env_name")" in
  setting) agsec_die "share: receive refuses the name $env_name, because programs read it as a setting. Label the envelope with a credential name: --rename NEW (ending in _KEY, _TOKEN, _SECRET or _PASSWORD)" 2 ;;
  other)   agsec_note "$env_name does not look like a credential name, so the recipient has to type it to store it (--rename NEW labels it differently)" ;;
esac

# --- determine recipient kind (self vs other) for the ladder, cheaply -----------
pubfile="$(agsec_age_pub_file)"
self_key=""; [ -s "$pubfile" ] && self_key="$(tr -d '[:space:]' <"$pubfile")"
recipient_kind=other
if [ "$to" = self ]; then recipient_kind=self
elif [ -n "$self_key" ] && [ "$to" = "$self_key" ]; then recipient_kind=self; fi

# --- 4. ladder gate (R0–R4) BEFORE name resolution ------------------------------
ladder_gate "$name" "$recipient_kind" "$singleton" || exit 1

# --- 5. name-exists -------------------------------------------------------------
rc=0; store_has "$name" || rc=$?
case "$rc" in
  0) ;;
  2) agsec_die_undecryptable ;;
  *) agsec_die "no such secret: $name" ;;
esac

# --- 6. resolve recipient -------------------------------------------------------
# recip = the recipient string we fingerprint + confirm; age_args = the `age` recipient flags.
recip=""; label="$to"; age_args=()
# Reject SSH certs + sk-FIDO2 hardware keys up front — age cannot use them, whatever the prefix.
case "$to" in
  *-cert-v01@*)        agsec_die "recipient is an SSH certificate — age needs a bare public key, not a cert; paste the underlying key or an age1… string" ;;
  sk-ssh-*|sk-ecdsa-*) agsec_die "recipient is an sk-FIDO2 hardware key — age cannot decrypt to it; ask for a native age1… recipient" ;;
esac
case "$to" in
  self)
    [ -n "$self_key" ] || agsec_die "share --to self: no local public key ($pubfile) — run: agent-secrets setup"
    recip="$self_key"; label="yourself"; recipient_kind=self; age_args=(-r "$recip") ;;
  github:*)
    ghuser="${to#github:}"
    [ -n "$ghuser" ] || agsec_die "share --to github:<user>: empty user"
    # GitHub's login grammar; rejects / ? # . before the handle reaches the fetch URL.
    gh_login_re='^[A-Za-z0-9](-?[A-Za-z0-9]){0,38}$'
    [[ "$ghuser" =~ $gh_login_re ]] || agsec_die "share --to github:<user>: '$ghuser' is not a valid GitHub login" 2
    keyfile="$workdir/gh.keys"; usable="$workdir/gh.usable"
    ( umask 177; : >"$keyfile" )
    curl -fsSL --connect-timeout 5 --max-time 20 "https://github.com/${ghuser}.keys" >"$keyfile" 2>/dev/null \
      || agsec_die "share: could not fetch https://github.com/${ghuser}.keys — check the handle (or a blocked/slow network), or paste an age1… recipient instead"
    # Keep only usable recipient lines (ssh pubkeys / age1); drop certs + sk-FIDO2.
    grep -E '^(ssh-(rsa|ed25519|ecdsa)|age1)' "$keyfile" 2>/dev/null \
      | grep -vE '(-cert-v01@|^sk-ssh-|^sk-ecdsa-)' >"$usable" || true
    [ -s "$usable" ] \
      || agsec_die "share: $ghuser has no age-usable public keys on GitHub (empty/cert/FIDO2-only) — ask them to run 'agent-secrets pubkey' and paste the age1… string"
    recip="$(cat "$usable")"; label="$ghuser"; age_args=(-R "$usable")
    agsec_warn ".keys returns ALL of $ghuser's authorized keys — the blob is decryptable by any of them; prefer a native age1… recipient" ;;
  age1pq1*|age1tagpq1*)
    # A post-quantum recipient is ~1959 chars: show its head and tail; the fingerprint carries identity.
    case "$to" in age1pq1*) label="age1pq1…${to: -8}" ;; *) label="age1tagpq1…${to: -8}" ;; esac
    recip="$to"; age_args=(-r "$recip") ;;
  age1*)
    recip="$to"; label="$to"; age_args=(-r "$recip") ;;
  ssh-*)
    recip="$to"; label="$to"; age_args=(-r "$recip") ;;
  *)
    agsec_die "share: unrecognized recipient '$to' — use an age1… string, github:<user>, or self" 2 ;;
esac

# fingerprint of the resolved recipient (round-trips the resolved key into the confirm; §4 paste-fidelity)
fingerprint="$(printf '%s' "$recip" | agsec_digest)"

# --- key class: post-quantum (hybrid ML-KEM-768 + X25519) or classical -----------------------------
# A share blob is the one copy that leaves the Mac without its key and may sit in chat history, which is
# exactly what a post-quantum key protects. github: keys must ALL be post-quantum to count as one.
recip_pq=0
case "$recip" in age1pq1*|age1tagpq1*) recip_pq=1 ;; esac
if [ "${to%%:*}" = github ]; then recip_pq=0; grep -qv '^age1pq1' "$usable" || recip_pq=1; fi
if [ "$recip_pq" = 1 ]; then
  key_class="post-quantum key"
  # Encrypting TO a post-quantum key needs age >= 1.3.0 here; fail before the confirm, not after it. Probe
  # the `age` that will encrypt, with these recipients and an empty input (public data only): age-keygen
  # may come from another install on PATH.
  # A malformed recipient (a key clipped by a chat client) is named as such, not blamed on age's version.
  if ! probe_err="$(printf '' | age "${age_args[@]}" 2>&1 >/dev/null)"; then
    case "$probe_err" in
      *"malformed recipient"*|*"invalid checksum"*)
        agsec_die "share: age rejects the recipient key as malformed (truncated or mistyped?). Ask for it again: agent-secrets pubkey prints it in one piece" ;;
    esac
    agsec_die "share: your age ($(command -v age)) cannot encrypt to a post-quantum key (needs age >= 1.3.0). Re-run the installer (it vendors age $DEPS_AGE_VER), or: brew upgrade age"
  fi
else
  key_class="classical key"
  agsec_note "\"$label\" is a classical (not post-quantum) key: a blob that stays in chat history could be opened by a future quantum computer. A post-quantum key from \`agent-secrets pubkey\` (age >= 1.3) avoids that."
fi

# --- 7. the ONE confirm (from confirm_src; skipped only under AGENT_SECRETS_UNATTENDED) ---
if [ -z "${AGENT_SECRETS_UNATTENDED:-}" ]; then
  printf 'Share the VALUE of %s → "%s" (%s, %s)? [y/N] ' "$name" "$label" "$fingerprint" "$key_class" >&2
  read -r _ans < "$confirm_src" || _ans=""
  case "$_ans" in [yY]*) : ;; *) agsec_canceled "aborted — nothing shared (canceled; nothing was changed)" ;; esac
fi

# --- 8. encrypt (value: STDIN → age → armor; never argv/var/stdout) -------------
armor="$workdir/blob.age"
# age >= 1.4.0 warns on stderr for a classical recipient; the line above already said so, once, in our
# words, so silence the duplicate on THIS call only (an older age ignores the variable).
if [ "$recip_pq" = 1 ]; then
  store_extract "$name" | age "${age_args[@]}" -a >"$armor" \
    || agsec_die "share: age encryption failed"
else
  store_extract "$name" | AGE_PQC_WARNINGS=SILENCE_I_KNOW_ITS_NOT_SAFE age "${age_args[@]}" -a >"$armor" \
    || agsec_die "share: age encryption failed"
fi

# --- 9. digest over the envelope's NAME + the base64-DECODED ciphertext (reflow-stable) ---
digest="$(sed -n '/-----BEGIN AGE ENCRYPTED FILE-----/,/-----END AGE ENCRYPTED FILE-----/p' "$armor" \
  | sed '1d;$d' | base64 -D 2>/dev/null | agsec_share_digest "$env_name")"

# --- advisory --verify readback (a second y/N over the name + digest) ---------
if [ -n "$verify" ] && [ -z "${AGENT_SECRETS_UNATTENDED:-}" ]; then
  printf 'Read this name and digest to the recipient out-of-band; they must confirm both match: %s %s\nDid the recipient confirm this digest matches? [y/N] ' "$env_name" "$digest" >&2
  read -r _v < "$confirm_src" || _v=""
  case "$_v" in [yY]*) : ;; *) agsec_canceled "aborted — digest not confirmed (canceled; nothing was shared)" ;; esac
fi

# --- 10. emit the envelope inside a code fence ----------------------------------
# Kept as a file because --sign signs exactly these lines: the name, the digest and the ciphertext together.
envelope="$workdir/envelope"
{
  printf -- '-----BEGIN AGENT-SECRETS SHARE %s-----\n' "$AGSEC_SHARE_ENVELOPE_VERSION"
  printf 'name: %s\n' "$env_name"
  printf 'direction: sent\n'
  printf 'digest: %s\n' "$digest"
  cat "$armor"
  printf -- '-----END AGENT-SECRETS SHARE %s-----\n' "$AGSEC_SHARE_ENVELOPE_VERSION"
} >"$envelope"
printf 'Paste the WHOLE block below (including the ``` fences) into chat. The recipient runs:\n' >&2
printf '  agent-secrets receive\n(agent-secrets 0.1.5 or later; an older one says "unknown or unsupported share envelope")\n\n' >&2
{ printf '```\n'; cat "$envelope"; printf '```\n'; }

# --- 12. --sign (opt-in, best-effort; no fail-closed) ---------------------------
# The signature is a detached SSH sig leg (design §3.4). It is emitted as a SEPARATE labeled block so
# it can never perturb the strict envelope receive parses. Unavailable signing key → warn + proceed.
if [ -n "$sign" ]; then
  sigkey="${AGSEC_SIGN_KEY:-$(agsec_home)/.ssh/id_ed25519}"
  if agsec_have ssh-keygen && [ -f "$sigkey" ]; then
    sigfile="$workdir/blob.sig"
    if ssh-keygen -Y sign -n "$AGSEC_SHARE_SIGN_NS" -f "$sigkey" "$envelope" >/dev/null 2>&1 \
       && [ -f "$envelope.sig" ]; then
      mv -f "$envelope.sig" "$sigfile"
      # The sed takes the same lines receive reads, so the name that verifies is the name receive uses.
      printf '\nSender signature (optional). It covers the whole envelope, name included. The recipient saves the block above to a file, checks it, then receives that same file:\n' >&2
      printf "  sed -n '/^-----BEGIN AGENT-SECRETS SHARE /,/^-----END AGENT-SECRETS SHARE /p' <file> | tr -d '\\\\r' | ssh-keygen -Y verify -f <allowed_signers> -I <sender> -n %s -s <this-sig>\n" "$AGSEC_SHARE_SIGN_NS" >&2
      printf '  agent-secrets receive < <file>\n' >&2
      printf '```\n'; cat "$sigfile"; printf '```\n'
    else
      agsec_warn "--sign: ssh-keygen -Y sign failed — proceeding UNSIGNED (recipient sees 'sender unverified')"
    fi
  else
    agsec_warn "--sign: no usable signing key at $sigkey — proceeding UNSIGNED (recipient sees 'sender unverified')"
  fi
fi

# --- 11. manifest sharing row (real recipient only; self writes no row) ---------
# Best-effort: the envelope is already printed. The updater exits its shell on lock contention, so it runs
# in a subshell and contention is a warning, never a failed share.
if [ "$recipient_kind" != self ]; then
  ( store_manifest_set_sharing "$name" \
      shared_with="$fingerprint" shared_at="$(date +%F)" direction="sent" ) 2>/dev/null \
    || agsec_warn "shared $name, but could not record the share in the manifest (another agent-secrets run held the store)"
fi

agsec_receipt "encrypted $name → \"$label\" ($fingerprint) — envelope printed above (no auto-rotate)"
