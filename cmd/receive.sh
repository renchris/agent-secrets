#!/usr/bin/env bash
# cmd/receive.sh — `receive [--rename NEW] [-y | --yes | --yes-i-reviewed]`: ingest a pasted share envelope (v1 or v2) on
# STDIN, decrypt it to the local age key, and store it names-only. NOT env-gated (design §3.10): the
# protection is the /dev/tty confirm seam (an agent with no tty hits a hard-refuse), never the env guard.
# The blob occupies STDIN, so every confirm/re-prompt reads from ${AGSEC_CONFIRM_SRC:-/dev/tty} — an
# exhausted STDIN must never silently default the recipient/collision gate (design §3.7, load-bearing).
set -euo pipefail
. "${AGENT_SECRETS_LIB:?run via bin/agent-secrets}/common.sh"
case "${1:-}" in -h|--help) . "$AGENT_SECRETS_LIB/help.sh"; agsec_help_render receive; exit 0 ;; esac
# shellcheck source=lib/store.sh
. "$AGENT_SECRETS_LIB/store.sh"
# shellcheck source=lib/keychain.sh
. "$AGENT_SECRETS_LIB/keychain.sh"

# --- byte caps (design §3.7 dual caps) ------------------------------------------
AGSEC_RECEIVE_MAX_ENVELOPE=65536   # raw pasted envelope, capped BEFORE base64-decode
AGSEC_RECEIVE_MAX_CIPHERTEXT=32768 # decoded age ciphertext, capped BEFORE decrypt

# --- flags ----------------------------------------------------------------------
rename=""
yes_reviewed=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --rename) shift; rename="${1:-}"; [ -n "$rename" ] || agsec_die "--rename needs a NAME" 2;;
    --rename=*) rename="${1#--rename=}";;
    # -y/--yes are plain aliases (operator ruling ad226c7513ea): same effect, no deprecation.
    -y|--yes|--yes-i-reviewed) yes_reviewed=1;;
    -*) agsec_unknown_option receive "$1";;
    *) agsec_unexpected_argument receive;;
  esac
  shift
done
agsec_parse_only_exit
[ -f "$(agsec_store_file)" ] || agsec_die "no store yet — run: agent-secrets setup"

# --- confirm-source seam (design §3.7) ------------------------------------------
# Every human confirm reads from here — NOT STDIN (the blob occupies STDIN).
CONFIRM_SRC="${AGSEC_CONFIRM_SRC:-/dev/tty}"

# Ask one question on the confirm source (never STDIN): _receive_ready, print the question, _receive_read. The
# source is opened once, on fd 8, so two questions read two lines; no answer leaves REPLY empty.
_confirm_open=""   # never from the environment: a set value would skip the open and read the caller's fd 8
_receive_ready() {
  if [ -z "$_confirm_open" ]; then exec 8<"$CONFIRM_SRC"; _confirm_open=1; fi
  [ ! -t 8 ] || _drop_typeahead 8 \
    || agsec_die "could not clear the terminal's pending input before a question — nothing stored"
}
_receive_read() { REPLY=""; IFS= read -r REPLY <&8 || true; }

# A pasted block can contain a Ctrl-D. The terminal ends the envelope there and keeps the rest of the paste
# waiting as if it had been typed: it would answer the next question, or be run by the shell after receive
# exits. Throw away whatever is waiting: read without line mode until 0.5 s pass with nothing arriving. Before a
# question this runs before it is printed, so an answer to the question itself is never thrown away.
_tty_saved=""; _tty_fd=""
_tty_restore() { [ -z "$_tty_saved" ] || stty "$_tty_saved" <&"$_tty_fd" 2>/dev/null || true; _tty_saved=""; }
_drop_typeahead() {  # FD of a terminal; rc 1 = it could not be cleared
  local n=1 i=0
  # Ctrl-O in the paste makes the terminal hide all output (flusho): undo it before the settings are saved.
  stty -flusho <&"$1" 2>/dev/null || true
  # -isig: a control byte in the paste must not interrupt or suspend the clearing itself.
  _tty_fd="$1"; _tty_saved="$(stty -g <&"$1" 2>/dev/null)" || _tty_saved=""
  [ -n "$_tty_saved" ] || return 1
  stty -icanon -isig -iexten -echo min 0 time 5 <&"$1" 2>/dev/null || { _tty_restore; return 1; }
  while [ "$n" -gt 0 ] && [ "$i" -lt 4096 ]; do
    i=$((i + 1)); n="$(dd bs=4096 count=1 <&"$1" 2>/dev/null | wc -c | tr -d ' ')"
  done
  _tty_restore
  [ "$n" -eq 0 ]
}

# No CONTROLLING TERMINAL and no CI escape → hard-refuse (never auto-default the gate). A genuine tty is
# required, not mere openability: `( : < file )` passes for any readable "y" file, which an agent could
# point AGSEC_CONFIRM_SRC at to slip the confirm. agsec_src_is_tty tests `[ -t ]` on the opened fd.
# CI / AGENT_SECRETS_NONINTERACTIVE refuse here as well: non-interactive mode never grants consent.
if [ -z "$yes_reviewed" ] && { agsec_noninteractive_requested || ! agsec_src_is_tty "$CONFIRM_SRC"; }; then
  agsec_fail missing_input "receive needs a controlling terminal (or pass --yes-i-reviewed for CI)"
fi

# --- secure temps + shred-on-every-exit (design §3.7: value/key never persist) --
# Register the plaintext/key temps with an EXIT trap up front: a SIGINT or a store_add agsec_die
# (sops-encrypt failure, custody race) must never strand the decrypted VALUE or the age private key
# on disk. mktemp lands them in the 0700 config dir under a 0077 umask.
agsec_secure_umask
rawf=""; dbody=""; idf=""; armor_tmp=""; pt=""; _paste_tty=""
_receive_exit() {
  trap '' INT TERM HUP QUIT TSTP   # a second signal must not cut this short: the terminal is put back below
  rm -f "$rawf" "$dbody" "$idf" "$armor_tmp" "$pt" 2>/dev/null || true
  _tty_restore
  [ -z "$_paste_tty" ] || _drop_typeahead 0 || true   # what is left of the paste must not reach the shell
}
trap _receive_exit EXIT
# bash 3.2 runs no EXIT trap when an untrapped SIGQUIT (Ctrl-\) kills it, which left the key copy and the
# value on disk (RQ-r9): every fatal signal exits through the EXIT trap instead.
trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP; trap 'exit 131' QUIT
# An uncatchable death (SIGKILL, a crash) still leaves them: they have their own prefix, a receive takes
# seconds, so one older than 10 minutes is a leftover; sweep those now (doctor reports them too, M2-r10).
/usr/bin/find -H "$(agsec_config_dir)" -maxdepth 1 -name '.agsec-recv.*' -type f -mmin +10 -exec rm -f {} + 2>/dev/null || true

# --- ingest the blob from STDIN (mirror restore.sh:21-25) -----------------------
# The blob is envelope TEXT (not a secret value), so holding it in a var is fine; the decrypted VALUE
# is what must stay out of vars/argv (below). tty-vs-cat branch survives bracketed-paste corruption.
# The read stops one byte past twice the cap, so an endless stream is refused without being buffered.
# 2× because a CRLF chat paste can exceed the cap raw yet fit under it once normalized (cap 1 below).
read_max=$((AGSEC_RECEIVE_MAX_ENVELOPE * 2))
if agsec_stdin_is_tty; then
  _paste_tty=1
  # A Ctrl-Z in the paste would stop receive with no trap run, and the shell would then run the rest of it.
  trap '' TSTP
  printf 'Paste the share envelope, then press Ctrl-D:\n' >&2
fi
# Into a file, so the size and the NUL check see every byte: $(…) drops NULs and trailing newlines, and an
# envelope cut off by the cap while padding hid that would be a different one from the file that was verified.
rawf="$(mktemp "$(agsec_config_dir)/.agsec-recv.XXXXXX")"; chmod 600 "$rawf"
head -c "$((read_max + 1))" >"$rawf"
[ -z "$_paste_tty" ] || stty -flusho 2>/dev/null || true   # so the warnings below are seen (see _drop_typeahead)
read_bytes="$(wc -c <"$rawf" | tr -d ' ')"
[ "$read_bytes" -le "$read_max" ] \
  || agsec_die "envelope too large (more than $read_max bytes) — refusing before decode"
[ "$(LC_ALL=C tr -d '\000' <"$rawf" | wc -c | tr -d ' ')" -eq "$read_bytes" ] \
  || agsec_die "the pasted text holds NUL bytes, which no share envelope has — ask the sender for it again"
blob="$(cat "$rawf")"
rm -f "$rawf"; rawf=""
# Normalize CRLF: a Windows/cross-platform chat paste carries \r, which the anchored `^…-----$` parses
# below would reject outright (the whole flow is "paste through chat"). Strip carriage returns.
blob="${blob//$'\r'/}"

# --- cap 1: raw envelope BEFORE decode ------------------------------------------
raw_bytes="$(printf '%s' "$blob" | wc -c | tr -d ' ')"
[ "$raw_bytes" -le "$AGSEC_RECEIVE_MAX_ENVELOPE" ] \
  || agsec_die "envelope too large ($raw_bytes bytes > $AGSEC_RECEIVE_MAX_ENVELOPE) — refusing before decode"

# --- parse + version-check (design §3.2 EXACT format) ---------------------------
# Every pipe reader below consumes its whole input (sed -n 1p; never head): under pipefail an early exit
# kills the writer with SIGPIPE, which failed a valid ~56 KB envelope at random on CI (2026-12-06), and
# inside $(…) under set -e aborts with no message. The grep checks take a here-string, not a pipe: the
# grep on PATH may stop at the first match (ugrep does) even with stdout on /dev/null. LC_ALL=C: a pasted
# byte that is not valid UTF-8 must not stop a tool part-way.
_count() { LC_ALL=C grep -c -- "$1" <<<"$2" || true; }   # REGEX TEXT -> matching lines
# Everything is read from between ONE pair of markers, the lines `share --sign` tells the recipient to
# verify: a name taken from anywhere else in the paste would be a name nobody signed.
begins="$(_count '^-----BEGIN AGENT-SECRETS SHARE ' "$blob")"
ends="$(_count '^-----END AGENT-SECRETS SHARE ' "$blob")"
if [ "$begins" -gt 1 ] || [ "$ends" -gt 1 ]; then
  agsec_die "the pasted text holds more than one share envelope — paste one block at a time"
fi
envelope="$(LC_ALL=C sed -n '/^-----BEGIN AGENT-SECRETS SHARE /,/^-----END AGENT-SECRETS SHARE /p' <<<"$blob")"
ver="$(LC_ALL=C sed -n 's/^-----BEGIN AGENT-SECRETS SHARE \(.*\)-----$/\1/p' <<<"$envelope")"
case "$ver" in v1 | "$AGSEC_SHARE_ENVELOPE_VERSION") ;; *) agsec_die "unknown or unsupported share envelope" ;; esac
[ "$(_count "^-----END AGENT-SECRETS SHARE $ver-----\$" "$envelope")" -eq 1 ] \
  || agsec_die "unknown or unsupported share envelope"

# Age armor WITH its BEGIN/END markers (age -d needs them) + the base64 body alone (for the digest).
[ "$(_count '^-----BEGIN AGE ENCRYPTED FILE-----$' "$envelope")" -eq 1 ] \
  && [ "$(_count '^-----END AGE ENCRYPTED FILE-----$' "$envelope")" -eq 1 ] \
  || agsec_die "unknown or unsupported share envelope"
armor="$(LC_ALL=C sed -n '/^-----BEGIN AGE ENCRYPTED FILE-----$/,/^-----END AGE ENCRYPTED FILE-----$/p' <<<"$envelope")"
[ "$(_count '^-----END AGE ENCRYPTED FILE-----$' "$armor")" -eq 1 ] \
  || agsec_die "unknown or unsupported share envelope"
# base64 body alone = the armor with its BEGIN/END markers stripped (first + last line).
body="$(LC_ALL=C sed '1d;$d' <<<"$armor")"

# The fields sit above the armor, once each: with two `name:` lines the sender and the recipient could each
# be looking at a different one.
header="$(LC_ALL=C sed '/^-----BEGIN AGE ENCRYPTED FILE-----$/,$d' <<<"$envelope")"
if [ "$(_count '^name: ' "$header")" -gt 1 ] || [ "$(_count '^digest: ' "$header")" -gt 1 ]; then
  agsec_die "the envelope repeats its name or digest line — ask the sender for it again"
fi
env_name="$(LC_ALL=C sed -n 's/^name: //p' <<<"$header")"
embedded_digest="$(LC_ALL=C sed -n 's/^digest: //p' <<<"$header")"

# Effective NAME: --rename wins, else the envelope name.
name="${rename:-$env_name}"
[ -n "$name" ] || agsec_die "envelope has no name and no --rename given"
case "$name" in
  [A-Za-z_]*[!A-Za-z0-9_]* | [!A-Za-z_]*)
    # An envelope name is untrusted pasted text (it can carry ESC sequences), so it is never echoed.
    [ -n "$rename" ] || agsec_die "the envelope's name isn't a valid secret name — re-run with --rename NEW (letters, digits, underscore; start with a letter/_)"
    agsec_die "invalid name '$name' — use letters, digits, underscore (start with a letter/_)";;
esac

# --- decode the age body ONCE (binary → temp; NUL-safe single decode) -----------
# base64 -D fails on chat-mangled armor (a stray non-base64 byte); route THAT to the same curated
# fail-closed message age -d emits — never a silent `set -e` abort (a bare command-substitution
# assignment would swallow the failure and exit 1 with no diagnostic).
dbody="$(mktemp "$(agsec_config_dir)/.agsec-recv.XXXXXX")"; chmod 600 "$dbody"
printf '%s\n' "$body" | base64 -D >"$dbody" 2>/dev/null \
  || agsec_die "could not decrypt — the envelope may be corrupt or not encrypted to your key"

# --- local digest recompute (design §3.4) over the decoded ciphertext bytes -----
# Reflow-stable, advisory ONLY: compare it to the block's own `digest:` line (a paste-integrity
# check); a sender running `share --verify` reads this same value to you out-of-band.
# v2 covers the envelope's name too, so a changed name is a mismatch like a changed byte.
if [ "$ver" = v1 ]; then local_digest="$(agsec_digest <"$dbody")"
else local_digest="$(agsec_share_digest "$env_name" <"$dbody")"; fi
# Only claim a match when the in-band digest actually equals the local one — the old note asserted
# "matches" unconditionally, contradicting the mismatch warning below on a corrupt envelope.
# A v2 mismatch is refused: nothing a chat client does to the line breaks causes one.
if [ "$ver" != v1 ] && [ "$embedded_digest" != "$local_digest" ]; then
  agsec_die "the envelope was changed or damaged after it was made: its digest does not match its name and contents (local value $local_digest) — ask the sender for it again"
elif [ -z "$embedded_digest" ]; then
  agsec_plan "digest $local_digest — no in-band 'digest:' line to compare; have the sender read theirs to you (share --verify)"
elif [ "$embedded_digest" = "$local_digest" ]; then
  agsec_plan "digest $local_digest — matches the 'digest:' line in the block you pasted (a --verify sender reads it aloud)"
elif ! [[ "$embedded_digest" =~ ^sha256:[0-9a-f]{12}$ ]]; then
  # Untrusted pasted text: echo it only once it has the digest's exact shape.
  agsec_warn "envelope 'digest:' line is malformed — possible corruption (local value $local_digest)"
else
  agsec_warn "envelope digest hint ($embedded_digest) differs from the locally computed value ($local_digest) — possible corruption"
fi

# --- cap 2: decoded ciphertext BEFORE decrypt -----------------------------------
dec_bytes="$(wc -c <"$dbody" | tr -d ' ')"
[ "$dec_bytes" -le "$AGSEC_RECEIVE_MAX_CIPHERTEXT" ] \
  || agsec_die "ciphertext too large ($dec_bytes bytes > $AGSEC_RECEIVE_MAX_CIPHERTEXT) — refusing before decrypt"

# --- sender-auth (design §3.4; unsigned allowed, loud warning) ------------------
agsec_warn "sender unverified — you are trusting whoever pasted this (how to check a --sign signature: agent-secrets receive --help)"
[ "$ver" != v1 ] || [ -n "$rename" ] \
  || agsec_warn "older envelope: its digest and any signature do not cover the name — check with the sender that it is $name"

# --- canary refuse (hard, no confirm — runs even under --yes-i-reviewed) --------
[ "$name" != "$AGENT_SECRETS_CANARY_NAME" ] \
  || agsec_die "refusing to receive the in-store canary name ($AGENT_SECRETS_CANARY_NAME) — sharing the tripwire poisons whole-store-sweep detection"

# --- the name's class (agsec_name_class) ----------------------------------------
# Whoever made the envelope chose this name, and `run` will set it for every program it launches. --rename
# is checked the same way, because the message that brings an envelope can also say which name to give it.
name_plain=1
case "$(agsec_name_class "$name")" in
  credential) ;;
  setting)
    agsec_die "refusing to receive a secret named $name: programs read that variable as a setting, and some settings make them run or load something. Store it under a credential name with --rename NEW (ending in _KEY, _TOKEN, _SECRET or _PASSWORD)" ;;
  *)
    [ -z "$yes_reviewed" ] || agsec_fail confirmation_required "$name does not look like a credential name, so receive stores it only when you type it at a terminal. Without one, give it a credential name with --rename NEW (ending in _KEY, _TOKEN, _SECRET or _PASSWORD)"
    name_plain="" ;;   # asked about below, together with the value
esac

# --- existing-NAME hard-stop (design §3.7) --------------------------------------
rc=0; store_has "$name" || rc=$?
[ "$rc" -ne 2 ] || agsec_die_undecryptable
if [ "$rc" -eq 0 ]; then
  if [ -n "$yes_reviewed" ]; then
    agsec_die "$name already exists — refusing to overwrite under --yes-i-reviewed (use --rename NEW)"
  fi
  _receive_ready
  agsec_warn "$name already exists in your store — overwrite?"
  _receive_read
  case "$REPLY" in
    [Yy] | [Yy][Ee][Ss]) ;;
    *) agsec_canceled "aborted — $name left unchanged (use --rename NEW to keep both)" ;;
  esac
fi

# --- decrypt → store (names-only; value never in a shell var/argv) --------------
# umask + the EXIT trap covering dbody/idf/armor_tmp/pt are already in place (above).
idf="$(mktemp "$(agsec_config_dir)/.agsec-recv.XXXXXX")"; chmod 600 "$idf"
kc_read >"$idf" 2>/dev/null || agsec_die "no local age key available — run: agent-secrets setup"
armor_tmp="$(mktemp "$(agsec_config_dir)/.agsec-recv.XXXXXX")"; chmod 600 "$armor_tmp"
printf '%s\n' "$armor" >"$armor_tmp"
pt="$(mktemp "$(agsec_config_dir)/.agsec-recv.XXXXXX")"; chmod 600 "$pt"

# stderr discipline (design §3.7): discard raw age/sops diagnostics (a corrupt blob's fragments can
# leak into agent-readable scrollback) and emit ONE curated fail-closed message.
if ! age -d -i "$idf" "$armor_tmp" 2>/dev/null >"$pt"; then
  agsec_die "could not decrypt — the envelope may be corrupt or not encrypted to your key"
fi
rm -f "$idf" "$armor_tmp" "$dbody"; idf=""; armor_tmp=""; dbody=""

# v0.1 stores SINGLE-LINE values only — a value is injected as an env var, and multi-line values do not
# round-trip through run/share (multi-line/file secrets are a v0.2 item). Refuse a multi-line envelope
# here; the EXIT trap shreds the decrypted 0600 temp on the die, so no plaintext persists.
nl_count="$(LC_ALL=C tr -dc '\n' <"$pt" | wc -c | tr -d ' ')"   # bytes, whatever the value's encoding
trailing=0
if [ -s "$pt" ] && [ "$(tail -c1 "$pt" | wc -l | tr -d ' ')" -eq 1 ]; then trailing=1; fi
effective_nl=$(( nl_count - trailing ))
if [ "$effective_nl" -ge 1 ]; then
  agsec_die "this envelope carries a MULTI-LINE value (e.g. a PEM/JSON blob); agent-secrets ${AGENT_SECRETS_VERSION} stores single-line secrets only — they inject as env vars and multi-line values don't round-trip through run/share. Ask the sender for a single-line secret, or handle this key outside agent-secrets for now." 2
fi

# The value is the sender's too. make expands an environment variable like its own, so $(…) in it runs a command;
# quotes, spaces or semicolons escape into a script that pastes it into a command line; and in a URL such as
# https://TOKEN@host/… or postgresql://app:PASSWORD@host/…, a value with its own host sends the request (a git clone,
# a pip install, a database login) there instead. So only the characters tokens are made of pass unasked.
# rc 1 = not plain, or the check could not run.
_value_plain() {  # FILE
  # Counted, not `| grep -q`: under pipefail an early exit there would read as "nothing found".
  local odd; odd="$(LC_ALL=C tr -d 'A-Za-z0-9._~+/=:\n-' <"$1" | wc -c | tr -d ' ')" || return 1
  [ "$odd" = 0 ] || return 1
  # With a / in it, what comes before the first one must have a letter and no dot or colon, and not be a 0x number:
  # it must not read as a host, nor as a port. After another secret in https://KEY:SECRET@host/…, a port would end
  # the address there and make KEY the host. So a 1//0… token or a base64 key that starts with / is asked about too.
  LC_ALL=C awk '{ i = index($0, "/"); if (i) { h = substr($0, 1, i - 1)
      if (h !~ /[A-Za-z]/ || h ~ /[.:]/ || h ~ /^[^A-Za-z]*0[xX]/) bad = 1 } }
    END { exit bad ? 1 : 0 }' "$1"
}
value_plain=1; _value_plain "$pt" || value_plain=""
typed=""
if [ -z "$name_plain" ] || [ -z "$value_plain" ]; then
  # Under --yes only the value gets here; an odd name was refused above.
  [ -z "$yes_reviewed" ] || agsec_fail confirmation_required "the value of $name has characters that a token does not (punctuation, spaces, or a web address), and some programs act on them, so receive stores it only when you type its name at a terminal"
  _receive_ready
  [ -n "$name_plain" ] || agsec_warn "$name does not look like a credential name (…_KEY, _TOKEN, _SECRET, _PASSWORD). Programs started by agent-secrets run may read it as a setting, and some settings run commands. Store it only if you expected exactly this name."
  [ -n "$value_plain" ] || agsec_warn "the value of $name (not shown) has characters that a token does not: punctuation, spaces, or a web address. Some programs act on them, so it could run a command or send your requests elsewhere. A password or connection string can have them; an API key or token does not. Store it only if you trust the sender."
  printf 'Type the name to store it, or press Enter to cancel: ' >&2
  _receive_read
  [ "$REPLY" = "$name" ] || agsec_canceled "aborted — the name was not typed, nothing stored (--rename NEW gives it another name)"
  typed=1
fi
store_add "$name" <"$pt"
rm -f "$pt"; pt=""

# --- manifest (design §3.8; values-free) ----------------------------------------
# Provenance is best-effort: the secret is already stored above, so a manifest-rewrite hiccup must not
# make receive exit non-zero (a caller would retry and hit the NAME-collision refusal). The updater exits
# its shell on lock contention, so it runs in a subshell and contention is a warning. Match share's guard.
( store_manifest_set_sharing "$name" direction="received" source="received:${typed:+typed-}peer" ) 2>/dev/null \
  || agsec_warn "stored $name, but could not record it as received in the manifest (another agent-secrets run held the store)"

agsec_receipt "received $name (value never shown)"
printf '%s\n' "$name"
