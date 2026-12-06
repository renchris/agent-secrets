---
status: in-progress
---

# Post-quantum keys — deterministic key class, the defects it exposed, and re-key

**Trigger:** operator request 2026-12-05 — research "100th percentile actionable implementation
improvements, if there are any applicable and appropriate (don't force it …)" for post-quantum in
agent-secrets. Research and red-team: `docs/research/post-quantum-readiness-2026-12-05.md` (cited below
as R§n). Re-key design judgment and acceptance tests:
`docs/research/post-quantum-rekey-design-2026-12-05.md`.

**Scope (frozen):** (1) the key class of a new store is chosen by the tool, hybrid by default, never by
which `age` is on PATH; (2) every code path that assumed X25519 keys handles hybrid keys or refuses
loudly; (3) the two pre-existing store defects found on the way are closed (R§4.7, R§4.8); (4) an
attended `rekey` command moves an existing store to hybrid keys; (5) the docs state exactly what hybrid
keys do and do not protect. Every existing invariant holds: names-only, fail-closed store writes,
manifest-complete uninstall, the agent-session refusal for `share`.

**Out of scope, decided (R§6):** ML-KEM-1024 or pure post-quantum recipients, classical interim
recipients (P-384, RSA), post-quantum signatures for `share --sign`, post-quantum TLS requirements,
changes to symmetric layers or the egress proxy, backup-history rewriting as a default, silent
auto-migration, `AGE_PQC_REQUIRED` enforcement, refusing classical `share` recipients.

## Phase 0 — Agent Team Orchestration

**Execution locus per wave**

| Wave | Locus | Work |
|---|---|---|
| Phase 1 | **S** — one dispatched session, worktree `pq-phase1` | The do-now set (tasks 1.0-1.7) |
| Phase 2 | **S** — one dispatched session, worktree `pq-rekey`, fired by the Phase 1 session after Phase 1 lands | The `rekey` command |

Lead (the research session, on the frontier model) writes documents only and edits no code. Its
context budget is spent; succession point is this plan plus the two research documents, which hold
everything a successor needs. Inside each dispatched session: tasks touch overlapping files
(`lib/store.sh`, `cmd/setup.sh`, `cmd/doctor.sh` and their tests), so run them sequentially in one
agent, one atomic commit per task; teammates only for the test-writing that touches disjoint files.

**Gate (both phases), from `.github/workflows/ci.yml`:** `shellcheck` over `bin cmd lib scripts
install.sh`, then `bats -r tests`. Run the suite twice: with an `age` that mints classical by default
(1.3.1) and with one that mints hybrid by default (1.4.0, Homebrew stable). Both must pass. CI installs
age from Homebrew, so it is already red at `tests/headless.bats:198` until task 1.1 lands.

**Landing:** `/ship` per phase. A release (tag, GitHub release, version pins) is not part of this plan
and stays operator-gated.

**Baseline correction (2026-12-05).** The research and the task tables below cite line numbers read at
commit `5266599`; trunk was 28 commits ahead (head `ec1adb5`). Every defect was re-confirmed on `ec1adb5`.
Use the refreshed-site table at the top of `docs/research/post-quantum-readiness-2026-12-05.md`, and
re-grep each site before editing. Two deltas change the work: a store lock now exists (`_store_lock`,
`lib/store.sh:134`), so Phase 2 takes it for the swap; and task 1.5's restore strand (R§4.8) must be
re-reproduced against the rewritten installer (`install.sh:1007`) before it is fixed. The Phase 1 worktree
was branched from the stale base and was told to rebase onto `origin/main` before continuing.

## Phase 1 — do-now set — DONE (`9fb3b57`..`7b0d7ad`, landed on origin/main 2026-12-05)

Ran in worktree `pq-phase1`, rebased onto `ec1adb5`+docs before any code landed. One commit per task;
1.2 and 1.3 together, as required (a `-pq` mint against an old sops leaves `setup` stuck, R§5). Gate on
`7b0d7ad`: shellcheck clean, telemetry gate PASS, `bats -r tests` **552/552 under age v1.3.1 and
552/552 under age v1.4.0** (release tarball, sha256 `4df1e454…4876` matching GitHub's published asset
digest, first on PATH for that run only; the installed age untouched).

| Task | Commit | What landed |
|---|---|---|
| 1.0 | `9fb3b57` | `_store_encrypt` (always `--config /dev/null`) and `_store_assert_ciphertext` (MAC present, every name `ENC[`) before the commit replaces the store |
| 1.1 | `0ef08bf` | `AGENT_SECRETS_PRIVKEY_ERE` (lib/common.sh) in the backup guard with `--exclude-dir=.git`; same shape in CI's asset check and `tests/headless.bats` |
| 1.2+1.3 | `46ded2b` | `age-keygen -pq` at the mint; `_pq_preflight` refuses to mint without an age that knows `-pq` and sops ≥ 3.12.1; `deps_age_pq_ok` / `deps_sops_version` / `DEPS_SOPS_PQ_MIN`; doctor's hybrid floor only when keys are hybrid; `setup_store classical` fixture |
| 1.4 | `ac42532` | `_store_recipients` rc 3 (with a fix) on mixed classes, age.pub ≠ derive(age.key), multi-line age.pub; `store_key_class`, `store_recorded_recipients`; doctor `key class` row (post-quantum / classical informational / MIXED bad) and `public key` row |
| 1.5 | `f8d021c` | Non-canonical line read until an identity; `_restore_identity` (shape, CR-stripped); `_restore_repair_pubkeys` after a verified restore |
| 1.6 | `69aba2c` | Key class in the confirm; one note for a classical recipient; `AGE_PQC_WARNINGS=SILENCE_I_KNOW_ITS_NOT_SAFE` on share's own age call only; `-pq` probe before encrypting to `age1pq1`; `age1pq1…<last 8>` label; sender requirement in `pubkey` and help |
| 1.7 | `7b0d7ad` | SECURITY.md post-quantum section and corrections; FAQ entry; backup help and new-repo README key-class note; dated correction in the colleague-sharing design. README, llms.txt, AGENTS.md describe no key type, so no edit |

Learnings:
- **Owed verification done:** age 1.4.0 warns on stderr whenever it encrypts or decrypts with a classical
  key (measured). No test broke: `receive` already discards age's stderr, `share` silences its own call,
  and sops uses age as a library with no warning. `AGE_PQC_WARNINGS` accepts only `VERBOSE` and
  `SILENCE_I_KNOW_ITS_NOT_SAFE`; any other value is a hard error in 1.4.0 (1.3.1 ignores the variable).
- The test-suite default flipped to hybrid keys (`setup_store`); a baseline timing could not be taken
  (the bats slot wrapper deferred it under load), so no before/after speed claim is made.
- `age-keygen --help` on 1.4.0 lists `-pq=false`, on 1.3.1 `-pq`; the capability probe matches both.
- The store-file `.agsec.*` temp became `.secrets.env.XXXXXX` (`agsec_tmp_sibling`) on trunk before this
  phase; R§4.7's "mv" is now `agsec_commit` under `_store_lock`.
- A sops key ending in `_unencrypted` (sops's default unencrypted suffix) used to be stored in plaintext;
  `add` now refuses it via the ciphertext assertion.
- Under machine load 70-130 a single doctor call took ~3 min and each full suite run over an hour; the
  `cc-bats` wrapper refuses when its slots are busy, so dev runs used a recorded waiver.

Known issues carried forward (not fixed here; each would change behavior this plan does not describe):
- **DONE in Phase 2 (`54f011d`).** After a restore over a **headless** install, the stray pair's
  `recovery.key` stays on disk (0600), so doctor's "recovery key on disk" row and a later `setup` handoff
  refer to a key that no longer opens the store. Candidate fix: `_restore_repair_pubkeys` moves a
  `recovery.key` whose public half is not a store recipient aside, with a message. Landed as
  `recovery_set_aside_stray` (`lib/recovery.sh`) → `recovery.key.unused`, never deleted; two
  `tests/flows.bats` cases (stray moved aside and doctor quiet; a real recipient kept).
- **DONE in Phase 2 (`d42d5fa`).** README's toolchain diagram (`assets/diagrams/reversible*.svg` and its
  mermaid source) still lists `gum`; correcting it needs a re-render of the committed SVGs. Re-rendered
  with `npm run diagrams`; `npm run diagrams:check` clean; README alt text fixed too.
- With more than one non-primary recipient recorded in a restored store, `recovery.pub` is dropped with a
  warning rather than rebuilt (`_store_recipients` supports one recovery key).

## Phase 2 — `rekey` — DONE (`88a4983`..`72c693d`, landed on origin/main 2026-12-06)

Ran in worktree `pq-rekey` (locus S, fired one-way by the Phase 1 session). Built to design §4 of
`docs/research/post-quantum-rekey-design-2026-12-05.md`, including `--rollback` and `--finish`. Gate on
`72c693d`: shellcheck clean, telemetry gate PASS, `bats -r tests` **569/569 under age v1.3.1 and 569/569
under age v1.4.0** (release tarball, sha256 `4df1e454…4876` matching GitHub's published asset digest,
first on PATH for that run only; the installed age untouched).

| Commit | What landed |
|---|---|
| `88a4983` | `_two_key_model` / `_recovery_handoff` moved to `lib/recovery.sh`; headline and resume command are parameters |
| `6d3a712` | `_store_reencrypt RECIPS OUT`: plaintext on stdin → `sops --config /dev/null encrypt --filename-override secrets.env --age` |
| `d08727a` | `cmd/rekey.sh` (`--check`, attended mutate, `--rollback`, `--finish`), help rows and `Keys` group, doctor `key class` points at `rekey` plus a `previous key` attn row, `tests/rekey.bats` (design §6 items 1-15) |
| `e81e09b` | README, AGENTS.md, llms.txt, FAQ, SECURITY.md (event-driven key rotation replaces the 180-day claim) |
| `9b1ef82` | second 11-command count (`tests/onboarding.bats`) moved to 12 |
| `655f4d2` | dispatcher `rekey)` arm (added by the operator's script; see learnings) |
| `72c693d` | `rekey --help --json` prints the command's manifest entry instead of colored text |
| `54f011d`, `d42d5fa` | the two carried Phase 1 issues (above) |

How it works, in one pass: gate (agent session or no tty → exit 1, nothing written) → preflight (age `-pq`,
sops ≥ 3.12.1, store decrypts, no pending `recovery.key`) → stage in `$cfg/.rekey` (0700): snapshot of the
public files and ciphertext, two `-pq` keys minted once, the store re-encrypted over a pipe to exactly
the new pair and verified (exact recipient set, every value `ENC[`, both new keys give the same plaintext
digest, the old keys and `age.key.legacy` fail) → recovery handoff on the staged recovery key, gated on the
file being gone → swap under `_store_lock`: compare-and-swap re-stage if an `add` ran during the gate,
`age.key` → `age.key.legacy` (copy) then new key, public keys and `.sops.yaml`, store, verify → Keychain via
`kc_populate_stdin`, checked through `age-keygen -y` against `age.pub` → report of names that left under
the old keys (backup repo, `direction = "sent"` manifest rows). Every swap step is idempotent; a re-run
resumes from any crash window. Decryption during a rekey uses a 0600 identities file in `.rekey`, so it
does not depend on which custody sink holds which key mid-swap.
CORRECTED (2026-12-06, Phase 3): two of these claims were wrong. A re-run did NOT resume under file custody
or a locked Keychain (its preflight decrypted through custody), and the pooled identities file survived a
crash. Rekey now decrypts with whichever single key file opens the store and writes no pooled copy. The
store lock also did not keep an `add` off the half-swapped key set (`add` read the recipients before the
lock).

**Decision recorded:** the open decision (twelfth command vs `setup --rekey` vs `rotate`) took its default:
`rekey`. No ruling against it was on disk. Why (design judge, 80%): `setup --rekey` breaks setup's "never
mints a second key" contract and its headless auto-answering; `rotate` is used everywhere else for a secret
value, so taking it makes "rotate my leaked token" a key ceremony. `rotate` stays reserved and refused.

Learnings:
- **The agent cannot touch `bin/agent-secrets`.** The operator's settings deny `Read(./**/*secret*)`, and the
  harness also refused an in-place write. The dispatcher arm was added by an operator-run script that
  edits by pattern, proves `rekey --check` reaches `cmd/rekey.sh` and every other verb still routes, and
  restores on failure. Any future verb needs the same hand-off; plan for it at intake.
- `<verb> --help --json` for the other verbs is answered outside `cmd/` (the dispatcher, which could not be
  read); `rekey` answers it in its own help guard from `agsec_help_json`, byte-identical in shape to
  `pubkey`'s. The colored-help mode-matrix test is what caught it.
- A test pbcopy shim that appends the copied key to the confirm-seam answer file drives the whole
  recovery handoff in one run: bash's `read` on a regular file sees bytes appended after it was opened.
  The same shim runs a concurrent `add` while the gate is open (the compare-and-swap test).
- Crash windows are tested with a SIGKILL hook (`AGSEC_TEST_REKEY_CRASH=key|pub`) honored only on a
  synthetic store, the same guard as the confirm seam. The fixture puts the old primary in the mock
  Keychain (production custody), which is what keeps `run` working after a crash right after the key-file
  swap; on pure file custody that window is unavailable until a re-run finishes it.
- Full suites took about an hour each at machine load 70-130; the two age versions ran in parallel.

## Phase 3 — independent review, fixes, re-audit, v0.1.4 prep — IN PROGRESS (branch `pq-hardening`)

Fired 2026-12-06 from session agent-secrets-71 (locus S; lead-inline inside it, because every fix touched
the same four files). **Scope (frozen):** fix every confirmed finding of the six independent reviews of
`ec1adb5..d108359`, one commit per root cause with a test that fails without it; re-audit with fresh
read-only reviewers until a round has no confirmed high or medium; pin age v1.4.0 (Sigsum-checked);
report retired-recipient backup commits in `backup` (or record why not); docs and findings table; VERSION
and pins to 0.1.4 plus `docs/releases/v0.1.4.md`; gate shellcheck + bats under age 1.3.1 and 1.4.0; land
with `/ship`. No tag, no GitHub release, no `scripts/release.sh`: publishing is the operator's.

Status at the time of writing (update as it moves):
- Review triage: 42 merged rows from 6 reviews (R, F, X, RS, T, I). Fix pass `d33b348`..`e38753d` plus
  `bc5ae28`, `25cd549`, `e5f43da`, `fd552fd`; docs `f83245f`. Full gate on `f83245f`: shellcheck clean,
  618/618 under age 1.3.1.
- Re-audit round 1 (4 reviewers): 6 high / 15 medium / 23 low; fixed in `33af5a4`..`666462d`.
- Re-audit round 2 (4 fresh reviewers): 1 high / 8 medium / 24 low; fixed in `501d352`..`40b66ca` (the
  high: backup's ciphertext guard, a two-grep pipe under pipefail, failed open on a large store).
- Re-audit round 3: common 0/3/4, store 0/1/5, rekey 0/1/5, restore 1/2/5 (high/medium/low; total
  1/7/19); fixed in `67562de`, `76bc57d`, `6fde57e`, `5dedc41` (the high: Ctrl-Z then fg at a hidden key
  prompt turned echo back on). The round-2 seam fix had broken seam-dependent tests whenever the
  checkout sits under a symlinked path (/tmp): a full gate must run from a /tmp worktree to catch that.
- Re-audit round 4: common 0/2/5, store 0/2/4, rekey 1/1/5, restore 1/1/4 (total 2/6/18; distinct 1
  high, 4 medium); fixed in `71c4e3f` (seam real-config check by device:inode, plus the two untested seam
  cases), `33dbd6c` (the high: the Ctrl-Z guard sat in the reader's `$(…)` subshell, so Ctrl-Z then fg at
  the recovery paste-back, setup's value screen or `add` showed the paste; the calling shell now ignores
  TSTP), `3f831d8` (a staged-only rekey no longer blocks restore; `store_rekey_state`), `3372c3d` (add
  refuses a value holding backslash-n, which sops's dotenv turned into a newline; present since v0.1.0).
  Full gate on `96c60fb` (round-3 fixes): shellcheck clean, 658/658 under age 1.3.1.
- Re-audit round 5: 1 high / 2 medium / 10 low; fixed in `93e2703` (the seam identity check parsed a
  PATH `stat`, so GNU coreutils opened it; rebuilt on `-ef` ancestor walks), `6747e4b` (the high: a parent
  that does not exec, as install.sh runs setup, still stopped on Ctrl-Z; hidden reads now turn the
  terminal's suspend keys off), lows `d52cfaf`, `5cd8869`, `90136f4`. Full gate on `dd114b0`: 664/664
  under age 1.3.1.
- Re-audit round 6: 0 high / 1 medium / 17 low. The medium (the seam vetted a resolved home while
  commands used the raw text; on main since 92c23ba) fixed in `0529f36`; lows fixed in `5904a1b` (the
  staging dir is renamed aside before deletion), `5713815` (hidden reads use `stty -echo` + `read -r`,
  since bash's `read -s` re-applied its saved modes after a signal trap; add and setup guard the terminal
  in their own shell), `8283aa3`. Full gate on `8283aa3`: 666/666 under age 1.3.1.
- Re-audit round 7: 0 high / 3 medium / 12 low. Fixed in `76d7e88` (backup's two pre-push guards read a
  PATH grep's error, e.g. ugrep's "exceeds complexity limits", as clean; now /usr/bin/grep and only exit 1
  passes), `6093345` and `c59948d` (two tests that could not fail), low `b045d20`.
- Re-audit round 8: 1 high / 0 medium / 11 low. The high (on main too): store_add shredded its
  whole-store plaintext temp on INT/TERM/HUP but not QUIT, and bash 3.2 dies on Ctrl-\ at once; fixed in
  `5bf7abd` (QUIT trap, own `.agsec-add.` prefix swept under the lock, doctor row); low `6473093` (NUL).
- Re-audit round 9: 2 distinct highs / 0 medium / 5 low: deleting a running add's temp (as round 8's new
  doctor row advised) made add re-encrypt the store to the new entry alone, `49c5c55`; receive's key copy
  and value survived SIGQUIT (EXIT-trap-only cleanup), `f7d2666`.
- Re-audit round 10: 0 high / 2 distinct medium / 8 low: doctor's leftover row was hidden by a dead add's
  stale lock (`21aecd5`, which also calls a live rekey "running" and makes add's entry count exact);
  receive's temps left by SIGKILL were never swept or reported (`12d31b9`: own prefix, 10-minute sweep,
  doctor row).
- Re-audit round 11: 1 high / 3 medium / 11 low, one cause (on main too): a stored value that is not
  valid UTF-8 made macOS sed stop listing names in a UTF-8 locale, so receive --yes-i-reviewed overwrote a
  later secret and restore replaced an armed canary (`bd9c73a`, LC_ALL=C); restore read the old primary
  after a re-encrypting repair (`3fadfe0`); stale temp-name checks in tests (`7b15c5a`); lows `2499571`,
  `5f58882`. Full gate on `12d31b9`: 677/677 under age 1.3.1.
- Re-audit round 12: 0 high / 1 distinct medium / 10 low: rekey's staging (and the ciphertext assertion
  and receive's newline count) still read decrypted values in the user's locale, so a non-UTF-8 value
  blocked rekey and rollback (`b520846`); lows `79346c9` (backup's key guard missed a key after an invalid
  byte, on main), `0f5e4ee`.
- Re-audit round 13: 0 high / 1 medium / 8 low: a restore stopped before writing the public keys let
  add/setup re-derive age.pub and re-encrypt to the primary alone, dropping the saved recovery key
  (`aa1b5f2`: refuse while .restore-pending; the repair clears it before store_init); low `87e1de0`.
- Re-audit round 14: 0 high / 3 distinct medium / 11 low: rekey --rollback/--finish ignored an
  unfinished restore (`46f1a49`); the foreign key-group count still read the store file in the user's
  locale, a fail-open doctor row (`01ed373`); a failing restore removed a marker an earlier run left
  (`67c8ecf`); test `5ce6a2d`.
- Re-audit round 15: 0 high / 1 distinct medium / 4 distinct low: the R14-K1 test's "changes nothing"
  check sat as the first operand of a mid-test `&&` and could not fail (`75cebcb`, now a whole-config
  snapshot); lows `ddc958a` (doctor's rekey rows name setup --restore while a restore is unfinished) and
  `5b07c02` (test). Carried as a known low: restore and rekey share no lock, so a restore run while a
  rekey or rollback runs in another terminal can race (R15-K2) or leave a marker beside an unfinished
  rollback that no command names a way out of (R15-R3); the fix is restore taking `.rekey.lock`.
  Round 16 launched on `5b07c02`, briefs in /tmp/pq-reaudit-r16/ (four unnamed deep-research agents,
  each told "Read <brief> and follow it exactly, including its HARD PRECONDITION; your only deliverable
  is the file it names; create nothing in the worktree"). Append each round's row to /tmp/pqh/rounds.md.
- Finishing checklist once a round has no confirmed high/medium (each step is mechanical):
  1. `cd .worktrees/pq-hardening-rel && git rebase pq-hardening` (on a backup.bats append conflict keep
     both tests AND re-add the shared `  _rm_remote` / `}` close between them).
  2. Fill `{ROUND9}` in /tmp/pqh/findings-final.md with rows 9..N of /tmp/pqh/rounds.md, commit it as
     `docs/research/post-quantum-review-2026-12-06.md` on that branch; close this Phase 3 (status DONE,
     final round counts, learnings: locale, signals, seam, test-reviewer safety).
  3. Gates on the branch tip, in parallel: `bash /tmp/pqh/gate.sh final131 <sha>` and
     `bash /tmp/pqh/gate.sh final140 <sha> /tmp/pqh-age14bin.PeKO2d/age`.
  4. In this worktree: `git merge --ff-only pq-hardening-rel`, then /ship. Leave the untracked `grep`
     symlink alone (operator's, backlog c7c28a9bcc18).
- Release prep is ready on branch `pq-hardening-rel` (worktree .worktrees/pq-hardening-rel): age pin,
  backup report, 0.1.4 pins, release notes; rebase it onto this branch after a clean round. The findings
  doc draft with rounds filled is /tmp/pqh/findings-final.md ({ROUND9} placeholder = the last rows).
  Age 1.4.0 gate on that branch at `655b653`: 670/670.
- A round-8 reviewer left an untracked `grep` symlink in this worktree; deleting or git-excluding it was
  refused (operator's call, backlog c7c28a9bcc18). /ship stages explicit paths, so it does not block.
- INCIDENT (round 5, 2026-12-06): the store reviewer built a scratch copy with `git archive` (no tests/,
  so no mock) and its repro ran `kc_populate_stdin` against the REAL login Keychain: the item
  `agent-age-key` most likely now holds a throwaway classical key. ~/.config/secrets was not touched; the
  item mirrors age.key, so `bash /tmp/pq-keychain-repair.sh --confirm agent-age-key` (operator-run,
  filed as backlog 734019f9aa31) rebuilds it. Every later brief makes the reviewer source a safe-env
  script that refuses unless `security` resolves to the mock.
- Working files (this machine): /tmp/pqh/ (triage.md, rounds.md, findings-doc.md = the findings doc
  draft with {ROUNDS} to fill, release-notes-draft.md, p4b.py + p4b-test.bats = the backup report,
  gate.sh TAG SHA [AGE_DIR] = full gate in a detached worktree, red.sh/mut.sh/mut2.sh), the reviewers'
  files in /tmp/pq-reaudit-r{1,2,3}/, the verified age v1.4.0 binaries in /tmp/pqh-age14bin.PeKO2d/age.
- Next: round 15 → if clean: age pin, backup
  report, findings doc, VERSION 0.1.4 + release notes, gate under 1.3.1 and 1.4.0 → /ship. Rounds and the full findings table go to `docs/research/post-quantum-review-2026-12-06.md`.
- Remaining after a clean round: `chore(deps)` age pin v1.4.0 (both digests verified against GitHub and
  Sigsum proofs with sigsum-verify v0.13.1: arm64 `4df1e454…4876`, amd64 `1e857878…fade`); backup's
  retired-recipient report (drafted, `/tmp/pqh/p4b.py` was the working copy); findings doc; release
  notes; VERSION 0.1.4 pins (VERSION, common.sh, install.sh, README badge and one-liners, help see-also,
  AGENTS.md; drop the two "arrive with the next release" notes); gate under both ages; `/ship`.

Carried (not fixed here, with why):
- Restoring with the RECOVERY key leaves the old Mac's primary as the store's other recipient. Restore now
  warns; dropping that key or minting a new pair is a design change this plan does not describe, and
  `rekey` refuses an already post-quantum store. Needs a ruling.
- An exported tracing option still traces the dispatcher's own argument loop before common.sh turns
  tracing off (round-1 C5, low): the fix is one `set +o xtrace` line at the top of each `bin/` script,
  and the agent cannot read or write `bin/` (Phase 2 learning). Operator-applied.
- Ordinary reads (`run`) stay down in the key-file-swap window under file custody until a rekey re-run;
  putting the previous key into the `SOPS_AGE_KEY_CMD` output would hand old sops a hybrid line.
- Restore and rekey share no lock (round-15 R15-K2/R15-R3, low): each checks the other's state once, at
  its start, so a restore run while a rekey or rollback runs in another terminal can race, or leave
  `.restore-pending` beside an unfinished rollback where every command refuses until the marker is removed
  by hand. Nothing is lost and every command fails closed. The fix is restore taking `.rekey.lock` for its
  whole run, a locking change across restore and rekey that a later release should make with its own tests.

Learnings:
- Six reviewers found what two self-gated sessions did not, and each fix round found new defects in the
  previous round's fixes (round 1 found 6 highs in fixes, among them a seam check that path aliases
  defeated and a crash-safety fix that still truncated on ENOSPC). Budget at least two re-audit rounds.
- Test seams that weaken a security gate must be impossible in the installed artifact, not merely hard
  to reach: tie them to files the release tarball excludes, and compare paths by identity (`-ef`).
- bats owns fd 3; a test that spawns a background reader must close it (`3>&-`) or a failing assertion
  hangs the run. `SHELLOPTS` is readonly inside bash, so tests must pass it with `env`.
- A red check against the pre-fix tree is necessary but not sufficient for a test that guards an already
  fixed property: check those against a mutant instead (the tests audit's method).
- Round-1 fixes were committed by area (six commits listing their findings) rather than strictly one per
  root cause, because each fix touched shared files several findings also touched.

## Known unknowns carried forward

- Which primitive the undisclosed December 2026 findings affect. Nothing in this plan depends on it.
- sops 3.10/3.11 against a hybrid store was read from source, not run. **Closed 2026-12-06** (run, release
  binaries): neither reads or writes a hybrid store, and one hybrid identity line in a key source stops them
  reading classical stores too. The 3.12.1 floor stands. Research doc §8.
- Interoperability of hybrid recipients with rage and typage for `share` recipients. **Closed 2026-12-06**
  (release notes and tagged source, not a cross-tool decrypt): age 1.3.0+, rage 0.13.0+ and typage 0.3.0+
  open a hybrid blob; older rage, pyrage 1.4.0 and Rust `age` crate ≤0.12 users do not. Now in docs/FAQ.md.
