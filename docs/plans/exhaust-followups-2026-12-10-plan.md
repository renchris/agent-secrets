---
status: open
---

# Exhaust follow-ups (2026-12-10) — the behavioral queue

The 2026-12-10 exhaust-improvements pass ([report](EXHAUST_IMPROVEMENTS_2026-12-10.md),
[ledger](IMPROVEMENT_LEDGER.md)) verified nine behavioral defects that are not security findings and
are too behavioral to land mid-sweep. This plan is their fix list: each item names where the defect
is, the fix direction, and the bats case that proves it. Line numbers are at `c922266`.

**Scope (frozen):** fix Q1-Q7, Q9 and Q10 below, each with its test, and settle Q8 by its decision; no
change to how secrets are encrypted, injected or allowed out (those wait on filed decisions and are
not in this plan).

## Status (2026-12-15, cloud session)

| Item | State | Commit |
|---|---|---|
| Q1 | landed: a `file` record is keyed by path; rollback keeps a path whose link target or bytes changed | `e986c81` |
| Q2 | landed: the append holds a lock dir beside the manifest | `7ba6ce4` |
| Q3 | landed: a re-add rewrites only that row's `rotate_by` | `cc9393d` |
| Q4 | landed: the sharing update runs in a subshell; a failure warns, exit stays 0 | `4c87012` |
| Q5 | landed: smoke prints a skipped ✓ with no `ANTHROPIC_API_KEY` stored | `ad5a801` |
| Q6 | landed: row (e) is `attn` with `AGENT_SECRETS_NO_EGRESS` or an `HTTPS_PROXY` set | `1280bd3` |
| Q7 | landed: a line-ending CR is dropped on both sides of the integrity hash | `c951504` |
| Q8 | open: waits on the maintainer's restore-or-stop-pushing decision | — |
| Q9 | landed: temp file, `-o`, `--connect-timeout 15 --max-time 120`, non-empty check | `2558eb3` |
| Q10 | open: outside this session's Q1-Q9 brief | — |

CORRECTED (2026-12-15): the commit column named the cloud session's pre-land shas, which are not on
trunk; it now names the trunk shas they landed as.

Gates ran on Linux with BSD shims for `stat`, `date`, `base64` and `sed`: `shellcheck`,
`scripts/telemetry-gate.sh`, and the bats files covering each change, compared with the full suite
at `1192ff9`. Each new case failed before its fix; no existing case newly failed. The 101 baseline failures are PTY and macOS-only cases, so
the macOS CI run on the landed sha is the gate of record.

## Phase 0 — Agent Team Orchestration

- **Execution locus per wave:** **S** (a dispatched session) for both waves. No T or L.
- **Task size per unit:** each unit 40-150K output tokens, 3-6 files, one task.
- **Unit roster:**

| Unit | Items | Owns | LOC (est.) | Depends on |
|---|---|---|---|---|
| U1 manifest | Q1, Q2 | `lib/manifest.sh`, `tests/uninstall.bats` | ~120 | — |
| U2 store and sharing | Q3, Q4 | `lib/store.sh` (manifest-row helpers only), `cmd/receive.sh`, `cmd/share.sh`, `tests/store.bats`, `tests/share.bats` | ~100 | — |
| U3 doctor, smoke, discovery, readers | Q5, Q6, Q7, Q10 | `cmd/smoke.sh`, `cmd/doctor.sh`, `lib/discovery.sh`, `cmd/receive.sh` (armor checks only), `lib/recovery.sh:155`, `tests/doctor.bats`, `tests/discovery.bats`, `tests/foundation.bats` | ~110 | — |
| U4 installer and backup | Q9, Q8 (after its decision) | `install.sh`, `cmd/backup.sh`, `tests/install.bats`, `tests/backup.bats` | ~80 | Q8 decision |

- **Worktrees:** one per unit, branch `followups-<unit>`; units share no file, so they run in
  parallel. Merge smallest diff first, `shellcheck` + `scripts/telemetry-gate.sh` + the unit's bats
  files before each land.
- **Lead context budget + succession point:** the lead only writes briefs and merges; hold ≥50% of
  its window; recycle after the U1-U3 wave lands.
- **Build readiness:** n/a — maintenance fixes inside an existing tool, no new system or platform.
- **Side asks:** none.
- **Landmines** (from `.claude/commands/exhaust-improvements.md`): bash 3.2 only, `PIPESTATUS` read
  in the same statement, `[ ]` not `[[ ]]` as a bats assertion, keep every `LC_ALL=C`, tests run only
  under the throwaway home with the mock `security` first on `PATH`, never against the real store.

## The items

### Q1 — stale install-manifest `file` records after an upgrade (U1)

- **Where:** `lib/manifest.sh:45` (append), `:57-64` (record), `:329-341` (rollback of a `file`).
- **Defect:** an upgrade that rewrites a wrapper leaves the old `file` record; a later `uninstall`
  can remove a file the user has since restored at that path. The record's `sha256` and `mode` are
  written and never read.
- **Fix direction:** at rollback, compare the file's current `sha256` with the recorded one and skip
  (with a receipt naming the path) a file whose bytes no longer match; on re-record, replace an
  existing record for the same path rather than appending a second.
- **Test:** record a file, change its bytes, roll back: the file stays and the receipt says why.

### Q2 — install-manifest append has no lock (U1, low)

- **Where:** `lib/manifest.sh:33-46`.
- **Defect:** the read-modify-write can lose a record when `add ANTHROPIC_API_KEY` runs at the same
  moment as `setup`, `setup --keychain` or `setup --discovery`.
- **Fix direction:** take the existing `agsec_lock` around the append (a sibling lock dir beside the
  manifest), with the same pid-staleness rule as the store lock.
- **Test:** two background appends of distinct records; both are present afterwards.

### Q3 — `rotate_by` is never refreshed on re-add (U2)

- **Where:** `lib/store.sh:386-393` (`_store_manifest_upsert` returns early when the name exists).
- **Defect:** rotating a secret with `add` leaves the old `rotate_by`, so `doctor` and the weekly
  smoke keep calling it overdue.
- **Fix direction:** on re-add of an existing name, rewrite only that row's `rotate_by` with the
  in-place updater the file already has; leave every other field.
- **Test:** add, set `rotate_by` to a past date, add again: the date is today + the default days.

### Q4 — inert `|| true` around the sharing update (U2)

- **Where:** `cmd/receive.sh:199-202`, `cmd/share.sh:225-228`, `lib/store.sh:406-408`.
- **Defect:** the callee exits the shell on lock contention, so `2>/dev/null || true` never runs;
  `receive` can exit 1 after the secret is already stored.
- **Fix direction:** run the sharing update in a subshell (or give the callee a return-code mode)
  so contention is a warning, and keep the exit 0 for a stored secret.
- **Test:** hold the store lock with a live pid during the sharing update: the secret is stored,
  the command exits 0 and warns.

### Q5 — weekly smoke alerts on a designed state (U3)

- **Where:** `cmd/smoke.sh:44-47`; the designed state is in `cmd/doctor.sh:351-355`.
- **Defect:** with no `ANTHROPIC_API_KEY` stored, the `apiKeyHelper` check fails and the user gets a
  weekly alert.
- **Fix direction:** skip the helper check (an `ok`/`skip` line) when the store has no
  `ANTHROPIC_API_KEY`, matching doctor.
- **Test:** smoke on a store without that name exits 0.

### Q6 — `doctor --gates` row (e) overstates the egress bound (U3, low)

- **Where:** `cmd/doctor.sh:510-512`.
- **Defect:** it says the allowlist is active when `run` will skip the proxy (`HTTPS_PROXY` already
  set, or `AGENT_SECRETS_NO_EGRESS`).
- **Fix direction:** read the same two conditions `run` reads and report `attn` with the reason.
  Wording only; `run`'s behavior does not change.
- **Test:** with `AGENT_SECRETS_NO_EGRESS=1`, row (e) is not `ok`.

### Q7 — a CRLF save reads as TAMPERED (U3, low)

- **Where:** `lib/discovery.sh:250-255` (the extractor strips `\r`, the hash input does not agree).
- **Defect:** a benign save with CRLF line endings makes `doctor` exit 1 with "TAMPERED".
- **Fix direction:** normalize CR the same way on both sides of the integrity hash; a hidden
  character still flags.
- **Test:** write the block, convert the file to CRLF: status is `in-sync`.

### Q8 — `backup` pushes `manifest.toml`, nothing restores it (U4, decide)

- **Where:** `cmd/backup.sh:109-112`.
- **Decision:** restore it in `setup --restore`, or stop pushing it. Recommended: restore it (the
  rotation dates and sharing records are otherwise lost on a new Mac). Land after the maintainer
  picks.
- **Test:** whichever way is picked, a backup-then-restore round trip asserts it.

### Q9 — POSIX re-fetch has no `-o` and no time budget (U4)

- **Where:** `install.sh:127`, `tests/install.bats:382-411`; open item B12.1 of `cli-conventions.md`.
- **Fix direction:** download to a temp file with `-o`, `--max-time` and `--connect-timeout`, check
  it is non-empty, then exec it.
- **Test:** extend the existing re-fetch case to assert the flags and the temp-file path.

### Q10 — the `grep … >/dev/null` reader idiom may depend on BSD grep (U3)

- **Where:** `cmd/receive.sh:84`, `:92`, `:94`; `lib/recovery.sh:155`. `lib/store.sh` `store_has` uses
  the same idiom. All of these came from `0877e96`.
- **Claim (from the security review of `b69578b`, not verified on this machine, which has no GNU
  grep):** GNU grep 2.27 and later stops at the first match when its stdout is `/dev/null`, as `-q`
  does. With GNU grep first on `PATH`, the `printf` writer can still die of SIGPIPE under `pipefail`.
  BSD `/usr/bin/grep` reads to EOF; this was measured (exit `0 0` on 300,000 lines).
- **Fix direction:** first verify the claim with GNU grep (`brew install grep`, then run
  `seq 1 300000 | ggrep 1 >/dev/null` under `set -o pipefail`). If it holds, give each site a
  here-string (`grep -q … <<<"$var"`), as `18e9c53` did for the blank and hidden-character checks.
- **Test:** the `store_has` case in `tests/foundation.bats`, re-run with a GNU grep shim first on
  `PATH`.

## Status (2026-12-15, local wave)

- **Q10 landed** (`c68ebe3`, `e3b0675`). Verified first, as the plan asked: GNU grep 3.12 read to EOF with
  stdout on `/dev/null` (`seq 1 1000000 | ggrep 1 >/dev/null` under `pipefail`: exit `0 0`, five runs), so
  the claim does not hold for GNU grep. The sites changed anyway, because the `grep` on `PATH` can be another
  tool (this Mac has ugrep first): the envelope checks take a here-string, and `store_has` and restore's
  recovery-key check match whole lines in memory (a bash 3.2 here-string needs a temp file). The test is
  the `store_has` case under an early-exit `grep` shim.
- **Q8 open**, filed as decision `52482b78d42f`: restoring `manifest.toml` means `setup --restore` adopts a
  file from the backup copy, the same trust question as the open restore decision on the recovery key. The
  recommended course: hold until that decision is answered, then restore only `rotate_by` rows for names
  the restored store holds.
- This wave built Q1-Q7 and Q9 in parallel with the cloud session; its copies were dropped as duplicates
  of the landed commits above. Four privately held findings landed alongside and are in the ledger's
  landed table.

