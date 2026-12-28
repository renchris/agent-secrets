# shellcheck shell=bash
# lib/recovery.sh — the RECOVERY-key handoff shared by `setup` (first keys) and `rekey` (new keys).
# Sourced after common.sh and ui.sh. Names-only: the key transits pbcopy and a hidden read; it is never
# echoed, logged, or put in argv.

# The two-key mental model, stated BEFORE the user is asked to act on it (F6). One job each.
_two_key_model() {  # [HEADLINE]
  ui_say ""
  ui_say "${1:-You now have two keys, one job each:}"
  ui_say "  PRIMARY  — decrypts day-to-day. Lives ON this Mac (file + Keychain)."
  ui_say "             Nothing for you to save; it dies with this Mac."
  ui_say "  RECOVERY — your way back in when this Mac is gone. Only useful OFF"
  ui_say "             this Mac (password manager / printed sheet), paired with"
  ui_say "             an off-machine store copy:  agent-secrets backup"
}

# RECOVERY-key handoff (F1+F2 rebuild). Invariants:
#   * The 0600 file at $1 is the AUTHORITATIVE copy and stays on disk until the user PROVES the
#     offline copy — so a screenshot, a stray Cmd-C, or an interrupt can never destroy the only
#     copy (the measured first-run loss). The clipboard is a CONVENIENCE copy, re-issuable at will.
#   * Deletion fires ONLY on a verified paste-back. The user says when the copy is saved (Enter), and
#     only then is the clipboard scrubbed: every verification read happens with a freshly-SCRUBBED clipboard, so a match proves the key came from somewhere durable (the
#     password manager), not from the copy this wizard just issued — unlike the old public-key
#     echo-back, which verified nothing (F2).
#   * Two empty entries = keep the file and move on (doctor carries the reminder row). Names-only:
#     the key transits pbcopy and a hidden read; it is never echoed, logged, or put in argv.
# Returns 0 on every path: a caller that must know whether the save was proven gates on the file being
# gone ([ ! -e "$1" ]). RESUME_CMD is the command that resumes the handoff (setup's by default; rekey
# passes its own). A caller's `_confirm` (setup's headless-aware one) is used when defined.
# With SAVED_FILE, SAVED_TEXT is written there once the save is proven and BEFORE the key file is deleted, so
# a kill between the two leaves the proof, never a saved key that nothing records (rekey's marker).
_recovery_handoff() {  # FILE [RESUME_CMD] [SAVED_FILE SAVED_TEXT]
  local rec="$1" resume="${2:-agent-secrets setup}" line try pasted was_empty confirm=ui_confirm
  declare -F _confirm >/dev/null 2>&1 && confirm=_confirm
  line="$(grep -m1 '^AGE-SECRET-KEY-' "$rec" 2>/dev/null)" || true
  if [ -z "$line" ]; then ui_warn "recovery.key unreadable at $rec — leaving it in place"; return 0; fi
  ui_say ""
  ui_say "Your RECOVERY key is in a 0600 file on this Mac right now."
  ui_say "That is safe today. It is not safe against this Mac dying."
  ui_say "So: save one copy off this Mac — password manager, or paper."
  ui_say ""
  # An OPT-IN gate, default yes. Before this, the wizard demanded a verified paste-back from a
  # password manager the first-time user had not opened yet, so the common path was two hidden
  # prompts they could only fail, ending in a warning. Declining is now a first-class answer that
  # changes nothing about safety: the file stays, and doctor carries the reminder either way.
  if ! "$confirm" "Save it off this Mac now? (n = later, the file stays put)" y; then
    ui_say ""
    ui_say "Later it is — nothing is lost. The key stays in this file:"
    ui_say "  $rec"
    ui_say "When you have, run this again to prove it and clear the file:"
    ui_say "  $resume"
    return 0
  fi
  # The caller's own handlers come back when the handoff returns. Ctrl-Z is ignored in THIS shell for the
  # whole handoff: the hidden paste-back runs in a $(…) subshell, so a stop of this shell (and `fg`, which
  # hands the terminal back with echo on) would otherwise show the pasted key.
  local _prev_traps; _prev_traps="$(trap -p INT TERM HUP QUIT TSTP)"
  trap '' TSTP
  # A signal (Ctrl-C, Ctrl-\, a closed window) hands the terminal back as it was here (the hidden reads turn
  # echo and the suspend keys off, and a reader's own restore can lose the race to this shell's exit) and
  # scrubs the clipboard, where the key may be, before exiting.
  local _hst; _hst="$(stty -g 2>/dev/null)" || _hst=""
  trap '_recovery_on_signal 130' INT
  trap '_recovery_on_signal 143' TERM
  trap '_recovery_on_signal 129' HUP
  trap '_recovery_on_signal 131' QUIT
  if agsec_have pbcopy; then
    printf '%s' "$line" | pbcopy
    ui_say ""
    ui_say "It is on your clipboard now — paste it where you keep it."
    ui_say "The file above stays until you prove the save, so losing the"
    ui_say "clipboard costs you nothing."
  else
    ui_say ""
    ui_say "Copy the AGE-SECRET-KEY line out of this file:"
    ui_say "  $rec"
    ui_say "It stays there until you prove the save."
  fi
  local _saved
  for try in 1 2; do
    if agsec_have pbcopy; then
      # Wait for the save BEFORE the scrub: cleared straight after the copy, the clipboard was empty by the
      # time the user switched to their password manager. Hidden, in case they paste the key here.
      printf 'Press Enter once it is saved (the clipboard is cleared next): ' >&2
      local _st; _st="$(ui_hidden_off)"
      IFS= read -r _saved || true
      ui_susp_restore "$_st"
      unset _saved
      printf '\n' >&2
      printf '' | pbcopy                        # scrub: the paste-back must come from the SAVED copy
    fi
    ui_say ""
    if agsec_have pbcopy; then ui_say "Clipboard cleared. Prove the save: copy the key from your password"
    else ui_say "Prove the save: copy the key from your password"; fi
    ui_say "manager entry (not this screen) and paste it below."
    pasted="$(ui_read_secret 'RECOVERY key (from where you saved it)')"
    was_empty=0; [ -n "$pasted" ] || was_empty=1
    if [ "$pasted" = "$line" ]; then
      unset pasted
      # The paste-back came from the password manager, so the clipboard holds the key again: clear it first,
      # so a run killed after the marker has already done so.
      agsec_have pbcopy && { printf '' | pbcopy 2>/dev/null || true; }
      if [ -n "${3:-}" ] && ! printf '%s\n' "${4:-}" | agsec_atomic_write "$3" 600; then
        _recovery_restore_traps "$_prev_traps"
        ui_warn "the save is right, but it could not be recorded at $3, so the key stays in its file: $rec"
        return 0
      fi
      ui_ok "recovery key verified saved — removing the on-disk copy (offline is its home)"
      rm -f "$rec"
      _recovery_restore_traps "$_prev_traps"
      return 0
    fi
    unset pasted
    if [ "$try" -eq 1 ]; then
      if [ "$was_empty" -eq 1 ]; then ui_warn "nothing was pasted."; else ui_warn "that didn't match."; fi
      if agsec_have pbcopy; then
        printf '%s' "$line" | pbcopy
        ui_say "  It is back on your clipboard. Save it, then paste it once more."
        ui_say "  To stop and keep the file instead, press Enter at both prompts."
      else
        ui_say "  Copy it again from the file above, save it, then paste once more."
        ui_say "  Press Enter on its own to stop and keep the file instead."
      fi
    fi
  done
  agsec_have pbcopy && printf '' | pbcopy      # scrub — the file remains the retrievable copy
  _recovery_restore_traps "$_prev_traps"
  ui_say ""
  ui_say "Not verified, so the key stays where it is safe — this file:"
  ui_say "  $rec"
  ui_say "Once it really is saved, run this again to prove it and clear"
  ui_say "the file — no rush, and doctor will remind you meanwhile:"
  ui_say "  $resume"
  return 0
}

# The handoff's signal exit: terminal state back (its caller's _hst, by dynamic scope), clipboard scrubbed.
_recovery_on_signal() {  # EXIT_CODE
  [ -z "${_hst:-}" ] || stty "$_hst" 2>/dev/null || true
  agsec_have pbcopy && { printf '' | pbcopy 2>/dev/null || true; }
  printf '\n' >&2
  exit "$1"
}

# Put back the signal handlers the caller had before the handoff (trap -p output), or none.
_recovery_restore_traps() {  # SAVED
  trap - INT TERM HUP QUIT TSTP
  [ -z "${1:-}" ] || eval "$1"
}

# A recovery.key on disk whose public half is not a recipient of the store opens nothing in it: the
# leftover of a key pair that a restore replaced (a headless install keeps its unsaved recovery key on
# disk, and `setup --restore` then puts the saved keys back). Left in place, doctor and setup keep asking
# the human to save a key that protects nothing. Move it aside, never delete it (a private key), and say
# where. LEFT_OUT lists the recipients the restore just took off the store: a recovery.key that is one of them
# still opens every older copy, so its message never says to delete it. rc 0 always; a key that IS a store recipient, or one we cannot read, stays where it is.
recovery_set_aside_stray() {  # [LEFT_OUT]
  local rec pub dest recips
  rec="$(agsec_config_dir)/recovery.key"
  [ -s "$rec" ] || return 0
  pub="$(age-keygen -y "$rec" 2>/dev/null | tr -d '[:space:]')" || pub=""
  [ -n "$pub" ] || return 0
  # A whole-line match in memory, not a pipe into grep (an early-exit grep could SIGPIPE the writer under
  # pipefail) nor a here-string (a temp file in bash 3.2): either could move a live key aside. A failed read
  # is still a miss, as the pipeline under pipefail made it.
  if recips="$(store_recorded_recipients)"; then
    case $'\n'"$recips"$'\n' in *$'\n'"$pub"$'\n'*) return 0 ;; esac
  fi
  dest="$rec.unused"; [ -e "$dest" ] && dest="$rec.unused.$(date +%Y%m%d%H%M%S)"
  mv -f "$rec" "$dest" || { agsec_warn "could not move the unused $rec aside"; return 0; }
  case $'\n'"${1:-}"$'\n' in *$'\n'"$pub"$'\n'*)
    agsec_warn "the recovery.key on disk is a key this restore left out; moved it to $dest. Keep it: it still opens older copies of this store, and it is the key to paste if you restore one again."
    return 0 ;;
  esac
  agsec_warn "the recovery.key on disk belonged to the keys this restore replaced and opens nothing in your store; moved it to $dest — delete it once you are sure"
  return 0
}
