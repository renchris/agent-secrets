# Regression review of the 2026-12-15 fix commits

What this covers: every commit on `origin/main` with a committer date of 2026-12-15 (`de63e49..835ab8a`, 10
commits). Eight are fixes. Each fix cites one item (Q1-Q7, Q9) of
[`docs/plans/exhaust-followups-2026-12-10-plan.md`](../plans/exhaust-followups-2026-12-10-plan.md). One
cloud session (`session_01SktinHrEhAhFnQd8QBARw4`) wrote all eight. The other two commits are that
session's boot commit and its status update to the plan. This review checks what the fixes broke. It does
not re-review older code. No product code was changed.

**Result:** 5 findings: 2 medium, 2 low and 1 nit. Every finding was reproduced on Linux before it was
written down. The reproductions are in the appendix. Two fixes do not fully do what their finding asked
(Q1 and Q5). The other six do what they claim, and each new test fails without its fix.

## Commits reviewed

| Commit | Cites | Subject | Fixes the finding? | Pinned by a test that fails without the fix? |
|---|---|---|---|---|
| `e986c81` | Q1 | uninstall keeps a recorded file that changed since install, one file record per path | partly (finding 3) | yes, 3 cases |
| `7ba6ce4` | Q2 | the install-manifest append holds a lock | yes | yes, 2 cases |
| `cc9393d` | Q3 | re-adding a secret refreshes its rotate_by | yes, but regresses (finding 1) | yes, 1 case |
| `4c87012` | Q4 | a failed sharing-row update warns instead of failing the command | yes | yes, 2 cases |
| `ad5a801` | Q5 | skip the apiKeyHelper check while no ANTHROPIC_API_KEY is stored | overreaches (finding 2) | yes, 1 case (+1 guard case) |
| `1280bd3` | Q6 | gate (e) says when run will skip the egress allowlist | yes; the conditions match `egress_run` in `lib/egress.sh` exactly | yes, 1 case |
| `c951504` | Q7 | a CRLF save of the rules block is in-sync, not TAMPERED | yes | yes, 1 case (+1 guard case) |
| `2558eb3` | Q9 | the POSIX re-fetch downloads to a temp file with a time budget | yes (finding 4 is a small leftover) | yes, 1 case |
| `835ab8a` | — | docs(plans): record the Q1-Q9 follow-up status | — (finding 5) | — |
| `de63e49` | — | chore: cloud session boot (empty) | — | — |

"Pinned" was checked like this: each fix commit's test files were copied onto its parent (`<sha>~1`), then
the `(Qn)` cases were run. Every new case failed except the two guard cases noted above. Those assert
behavior that was already correct.

## Findings

| # | Severity | Commit | File:line | What broke | Reproduction | Suggested fix |
|---|---|---|---|---|---|---|
| 1 | medium | `cc9393d` (Q3) | `lib/store.sh:394` → `:455` | Any re-add of an existing NAME (an ordinary rotation) now rewrites `manifest.toml` with `mv -f "$tmp" "$man"`. A manifest.toml symlinked into a dotfiles repo (`agsec_commit` and `agsec_synthetic_store` support this layout on purpose) becomes a plain file. The tracked copy keeps the old `rotate_by`, so the dotfiles repo and the live manifest drift apart silently. Mode 0644 also becomes 0600. Before this commit only `share` and `receive` reached this rewrite. A plain `add` appended with `>>`, which writes through the link. | `REPO=<worktree at cc9393d> bats repro/q3_symlink.bats`: fails at `cc9393d`, passes at `cc9393d~1` (appendix A) | Commit the rewrite with `agsec_commit "$tmp" "$man"` instead of `mv -f`. That keeps the link and the target's mode. The same change fixes the older `share`/`receive` path. Add a case like A to `tests/store.bats`. |
| 2 | medium | `ad5a801` (Q5) | `cmd/smoke.sh:49` | The smoke now prints `✓ apiKeyHelper (skipped: no ANTHROPIC_API_KEY stored)` and exits 0 whenever the key is absent. It does this even when `~/.claude/settings.json` is still wired to our helper. In that state `doctor` reports a core ✗ ("wired but no ANTHROPIC_API_KEY stored — Claude Code auth will FAIL"). Before the fix the smoke raised its weekly alert. Now it stays silent while Claude Code auth is broken. The commit message says the skip is "matching doctor", but doctor only treats the unwired state as designed. | `REPO=<worktree at ad5a801> bats repro/q5_wired.bats`: at `ad5a801~1` smoke exits 1 with `✗ apiKeyHelper`; at `ad5a801` it exits 0 with the skipped ✓ (appendix B) | Skip only when the helper is NOT wired: read `.apiKeyHelper` from settings.json as `check_injection` does (`cmd/doctor.sh:385-393`). When it equals `$akh` and no key is stored, report ✗ and notify ("wired but no ANTHROPIC_API_KEY stored"). Add case B to `tests/doctor.bats`. |
| 3 | low | `e986c81` (Q1) | `lib/manifest.sh:375-382` (with `_manifest_rb_edit`) | For a path that also has an `edit` record (a user file that setup or install backed up before linking over it), rollback prints `⚠ kept: P (changed since install, so it is not ours to remove)`. The next record, the edit, then runs `reverted edit: P` and copies the pre-install backup over the file it just said it kept. The user's current file is lost, as it was before the fix. What is new is the receipt, which now says the opposite of what happened. | `REPO=<worktree at e986c81> bats repro/q1_kept_then_restored.bats` → output `kept: …/claude-agent`, `reverted edit: …/claude-agent`, `content after: preinstall` (appendix C) | When `_manifest_rb_file` returns 3 for a path, carry that path to the edit pass, and have `_manifest_rb_edit` keep the current file there (back it up beside the pre-install copy, or skip the restore and name both files in the receipt). |
| 4 | low | `2558eb3` (Q9) | `install.sh:129-134` | The re-fetch now creates `${TMPDIR:-/tmp}/agent-secrets-install.XXXXXX` before `curl` runs. This early POSIX-sh stage has no trap, so a Ctrl-C, a hangup or a TERM during the download leaves the file behind (empty or a partial installer, 0600). The old `$(curl …)` capture left nothing behind. | Run the pipe form with `AGSEC_MOCK_CURL_SLEEP=5` under `setsid` and send SIGINT to the group after 1.5 s; a 0-byte `agent-secrets-install.*` stays in TMPDIR (appendix D) | `trap 'rm -f "$_agsec_tmp"; exit 130' INT HUP TERM` before the `curl`, then `trap - INT HUP TERM` after the `rm -f`. |
| 5 | nit | `835ab8a` | `docs/plans/exhaust-followups-2026-12-10-plan.md:20-29` | The status table cites `06b5f5c`, `79d1357`, `79075d1`, `b2b7d33`, `b17c467`, `7e4022c`, `ce95b53` and `3a4b6f1`. Those are the pre-land hashes. None of them is on `main`, and they resolve only while `claude/fire-20261215T053839Z-30128-1` still exists on the remote. | `git merge-base --is-ancestor 06b5f5c origin/main` → not an ancestor (and not a valid object in a fresh clone of `main`) | Replace them with the landed hashes: `e986c81`, `7ba6ce4`, `cc9393d`, `4c87012`, `ad5a801`, `1280bd3`, `c951504`, `2558eb3`. |

## Fixes that do not (fully) fix their finding

- **Q1 (`e986c81`).** The finding is "a user who restored their own file there lost it on uninstall". That
  is still true when the path also has a pre-install backup, which is the usual case for `~/bin` wrappers
  over a user's own file. The file record is skipped, and then the edit record overwrites the file
  (finding 3).
- **Q5 (`ad5a801`).** The plan asked for the smoke to skip "matching doctor". Doctor separates *unwired*
  (⚠, designed) from *wired with no key* (✗, broken auth). The smoke now skips both, so the second
  state lost its only weekly alert (finding 2).
- Not counted (read in the code, not reproduced): Q2 (`7ba6ce4`) locks only `_manifest_append`. The other
  read-modify-write paths for the same file are unlocked: the clear in `manifest_rollback`
  (`lib/manifest.sh:350`) and `_manifest_keep_failed`. So a record appended while `uninstall` runs can
  still be lost. This is outside Q2's stated scope (setup racing `add`). It is noted so that the lock is
  not read as covering the whole file.

## Test suite on `origin/main` (`835ab8a`)

One full run, `bats -r tests`, as `.github/workflows/ci.yml` runs it:

| | Count |
|---|---|
| tests | 710 |
| ok (including 25 skips) | 606 |
| not ok | 104 |

- **Venue:** Linux (cloud VM), not macOS. bats-core 1.11.0, age 1.3.1 (`-pq` capable; apt's 1.1.1 cannot
  mint the post-quantum keys `setup_store` asks for), sops 3.13.3, and shims on `PATH` that turn the BSD
  spellings `stat -f`, `date -v/-j -f`, `base64 -D` and `sed -i ''` into their GNU equivalents. The plan's
  own status note describes the same setup.
- **One hang:** `wizard_interactive.bats` #696, "a hangup while the key is on the clipboard clears the
  clipboard (K5)", made no progress for about 5 minutes. Its PTY child was killed, so the test is counted
  as not ok. It is a PTY case, like most of the failures below.
- **The 104 failures are pre-existing or come from the venue, not from these commits.** The seven bats
  files the fixes touched (uninstall, store, receive, share, doctor, discovery, install) were also run at
  the pre-fix base `de63e49`: 232 cases, 17 not ok. **No case that passed at the base fails on `main`.** All
  14 new `(Qn)` cases pass on `main`. The rest cluster in macOS-only or PTY suites: backup 20, install_plan 7,
  ui 5, flows 4, common 4, and 49 PTY or expect cases with no file line in their TAP output.
- `shellcheck` over `bin cmd lib scripts install.sh` (the CI command): clean. `scripts/telemetry-gate.sh`:
  passes.
- The gate of record is still the macOS CI run on `835ab8a`. Nothing here replaces it.

## Appendix — reproductions

Each file loads the repo's `tests/test_helper` from a worktree named by `$REPO` (`git worktree add
<dir> <sha>`). Run it with the shims and age/sops above on `PATH`: `REPO=<dir> bats <file>`.

### A — `q3_symlink.bats` (finding 1)

```bash
load "$REPO/tests/test_helper"
setup() {
  AGENT_SECRETS_HOME="$(mktemp -d)"; export AGENT_SECRETS_HOME
  REPO_ROOT="$REPO"; export REPO_ROOT
  export PATH="$REPO/tests/mocks:$PATH" AGENT_SECRETS_PLAIN=1 NO_COLOR=1
}
@test "re-add keeps a symlinked manifest.toml a symlink" {
  setup_store
  printf '%s' "v1" | agsec add DEMO_TOKEN
  local man; man="$(agsec_manifest_toml)"
  mkdir -p "$AGENT_SECRETS_HOME/dotfiles"; mv "$man" "$AGENT_SECRETS_HOME/dotfiles/manifest.toml"
  chmod 644 "$AGENT_SECRETS_HOME/dotfiles/manifest.toml"
  ln -s "$AGENT_SECRETS_HOME/dotfiles/manifest.toml" "$man"
  printf '%s' "v2" | agsec add DEMO_TOKEN
  [ -L "$man" ]
}
```

Observed: `cc9393d~1` → ok (still a link). `cc9393d` → not ok, and `manifest.toml` is `-rw-------`, a
regular file.

### B — `q5_wired.bats` (finding 2)

```bash
load "$REPO/tests/test_helper"
setup() { …same as A… }
@test "smoke alerts when the helper is wired but no ANTHROPIC_API_KEY is stored" {
  setup_store
  local bd; bd="$(agsec_bin_dir)"; mkdir -p "$bd"
  local w; for w in claude-agent cursor-agent apiKeyHelper; do ln -sfn "$REPO_ROOT/bin/$w" "$bd/$w"; done
  mkdir -p "$AGENT_SECRETS_HOME/.claude"
  printf '{"apiKeyHelper":"%s"}\n' "$bd/apiKeyHelper" >"$AGENT_SECRETS_HOME/.claude/settings.json"
  run agsec smoke
  [[ "$output" != *"apiKeyHelper (skipped"* ]]
}
```

Observed: doctor says `✗ [injection] settings.json apiKeyHelper — wired but no ANTHROPIC_API_KEY` on both
commits. Smoke at `ad5a801~1` gives `status=1 ✗ apiKeyHelper`. Smoke at `ad5a801` gives
`status=0 ✓ apiKeyHelper (skipped: …)`.

### C — `q1_kept_then_restored.bats` (finding 3)

```bash
load "$REPO/tests/test_helper"
setup() { …same as A…; export AGENT_SECRETS_LIB="$REPO/lib"; . "$REPO/lib/common.sh"; . "$REPO/lib/manifest.sh"; }
@test "a path rollback reports as kept is not then overwritten" {
  local bd="$AGENT_SECRETS_HOME/bin" tgt="$AGENT_SECRETS_HOME/tool"; mkdir -p "$bd"; echo tool >"$tgt"
  echo preinstall >"$bd/claude-agent"
  manifest_backup_user_target "$bd/claude-agent" wrapper-claude-agent.bak "$tgt"
  ln -sfn "$tgt" "$bd/claude-agent"; manifest_record_file "$bd/claude-agent"
  rm -f "$bd/claude-agent"; echo user-current >"$bd/claude-agent"
  run manifest_rollback
  [ "$(cat "$bd/claude-agent")" = user-current ]
}
```

Observed at `e986c81`: `⚠ kept: …/claude-agent (changed since install, so it is not ours to remove)`, then
`✓ reverted edit: …/claude-agent`, and the file contains `preinstall`.

### D — interrupted POSIX re-fetch (finding 4)

```bash
t=$(mktemp -d); PATH=$PWD/tests/mocks:$PATH
( env -u AGSEC_REEXECED TMPDIR="$t" AGSEC_MOCK_CURL_SLEEP=5 AGSEC_MOCK_KEYS_FILE="$PWD/install.sh" \
    AGENT_SECRETS_INSTALL_URL='https://raw.example/install.sh' setsid sh -s -- --dry-run <install.sh \
    >/dev/null 2>&1 & echo $! >"$t.pid"; wait ) &
sleep 1.5; kill -INT -- -"$(cat "$t.pid")"; sleep 1; ls -la "$t"
```

Observed at `835ab8a`: `-rw------- … 0 … agent-secrets-install.BxH6T9` is left in `$t`.
