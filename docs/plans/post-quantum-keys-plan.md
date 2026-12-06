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

## Phase 3 — independent review, fixes, re-audit, v0.1.4 prep — DONE 2026-12-06 (branch `pq-hardening`)

Fired 2026-12-06 from session agent-secrets-71 (locus S; lead-inline inside it, because every fix touched
the same four files). **Scope (frozen):** fix every confirmed finding of the six independent reviews of
`ec1adb5..d108359`, one commit per root cause with a test that fails without it; re-audit with fresh
read-only reviewers until a round has no confirmed high or medium; pin age v1.4.0 (Sigsum-checked);
report retired-recipient backup commits in `backup` (or record why not); docs and findings table; VERSION
and pins to 0.1.4 plus `docs/releases/v0.1.4.md`; gate shellcheck + bats under age 1.3.1 and 1.4.0; land
with `/ship`. No tag, no GitHub release, no `scripts/release.sh`: publishing is the operator's.

Outcome:
- Review triage: 42 merged rows from 6 reviews (R, F, X, RS, T, I) consolidated into 31 findings: 10 high,
  13 medium, 8 low, all FIXED, one commit per root cause, each with a test red on the pre-fix tree or a
  mutant. Fix pass `d33b348`..`e38753d` plus `bc5ae28`, `25cd549`, `e5f43da`, `fd552fd`; docs `f83245f`.
- Re-audit: 16 rounds of four fresh read-only reviewers (high/medium/low as reported): 1: 6/15/23,
  2: 1/8/24, 3: 1/7/19, 4: 2/6/18, 5: 1/2/10, 6: 0/1/17, 7: 0/3/12, 8: 1/0/11, 9: 2/0/5, 10: 0/2/8,
  11: 1/3/11, 12: 0/1/10, 13: 0/1/8, 14: 0/3/11, 15: 0/1/4, 16: 0/0/2. Round 16 was the first with no
  confirmed high or medium; its low R16-K1 was fixed after it (`980e7f2`, doctor advice only). Every
  round's fixes and commits: `docs/research/post-quantum-review-2026-12-06.md` § Re-audit rounds.
- Release prep (no tag, no release): age pin v1.4.0, digests checked against GitHub and the Sigsum proofs
  with sigsum-verify v0.13.1; backup reports history commits still wrapped to retired keys; VERSION and
  every pin 0.1.4; `docs/releases/v0.1.4.md`. Final gate on the landed tip: shellcheck clean and bats
  green under age 1.3.1 and age 1.4.0 (counts in the closing report to agent-secrets-71).
- Operator items: the round-5 incident below (backlog 734019f9aa31) and an untracked `grep` symlink a
  round-8 reviewer left in the pq-hardening worktree (deleting or excluding it was refused; backlog
  c7c28a9bcc18).
- INCIDENT (round 5, 2026-12-06): the store reviewer built a scratch copy with `git archive` (no tests/,
  so no mock) and its repro ran `kc_populate_stdin` against the REAL login Keychain: the item
  `agent-age-key` most likely now holds a throwaway classical key. ~/.config/secrets was not touched; the
  item mirrors age.key, so `bash /tmp/pq-keychain-repair.sh --confirm agent-age-key` (operator-run,
  filed as backlog 734019f9aa31) rebuilds it. Every later brief makes the reviewer source a safe-env
  script that refuses unless `security` resolves to the mock.
- CI-only failures (run 47673174646, macos-15, whose `env bash` is /bin/bash 3.2; local runs were bash 5.3):
  `PIPESTATUS` reads emptied by bats' DEBUG trap under 3.2 (store_names, _deps_curl, _rk_kc_read; now
  pipefail subshells, `428e1eb`); a 3.2 `bash -c` test wrapper dying of Ctrl-\ while its child trapped it
  (tests 685/690; wrapper now catches QUIT, `7f04254`); and a 1-in-30 flake in test 468, `printf | grep -q`
  under pipefail SIGPIPE-ing the writer on a 56 KB envelope (readers now run to EOF, `0877e96`).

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
- Secret values and the store file are bytes: every text tool over decrypted values or the store file runs
  with `LC_ALL=C`, or macOS sed/grep/tr in a UTF-8 locale stop at an invalid byte and a fail-closed check
  reads as empty (rounds 11-14 were all this one class).
- Signals under bash 3.2: an EXIT trap does not run on SIGQUIT, a backgrounded job starts with QUIT
  ignored, and PATH's bash may be a wrapper; trap INT/TERM/HUP/QUIT explicitly and measure under /bin/bash.
- A mid-test `[ a ] && [ b ]` (or `[[ ]]` under bash 3.2) cannot fail a bats test; the same inert-test
  defect recurred in rounds 7, 13 and 15. Put each check on its own line.
- Reviewer safety: a scratch copy without tests/ has no mock `security`, so a reviewer's repro wrote the
  real login Keychain (round 5). Every brief must make the reviewer source a check that refuses unless
  `security` resolves to the mock, and must say "create nothing in the worktree".
- The round-2 seam fix broke seam-dependent tests whenever the checkout sits under a symlinked path
  (/tmp is one): run the full gate from a /tmp worktree to catch that.
- A fix to one advice row tends to miss its siblings (R15-S1, then R16-K1): when a refusal is added, grep
  every place that names the refused command.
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
