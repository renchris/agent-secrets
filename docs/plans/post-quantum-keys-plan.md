---
status: open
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
- After a restore over a **headless** install, the stray pair's `recovery.key` stays on disk (0600), so
  doctor's "recovery key on disk" row and a later `setup` handoff refer to a key that no longer opens
  the store. Candidate fix: `_restore_repair_pubkeys` moves a `recovery.key` whose public half is not a
  store recipient aside, with a message.
- README's toolchain diagram (`assets/diagrams/reversible*.svg` and its mermaid source) still lists `gum`;
  correcting it needs a re-render of the committed SVGs.
- With more than one non-primary recipient recorded in a restored store, `recovery.pub` is dropped with a
  warning rather than rebuilt (`_store_recipients` supports one recovery key).

## Phase 2 — `rekey` (the release after Phase 1)

Design is settled in `docs/research/post-quantum-rekey-design-2026-12-05.md` §4; its §6 lists the
acceptance tests. Summary of what must hold:

- New top-level verb `rekey`. `rekey --check` is read-only and headless-safe; the mutating form refuses
  in an agent session or without a tty. `rotate` stays reserved and refused.
- Recovery-key handoff happens before any live change. Re-runs reuse staged keys and never re-mint.
- Re-encrypt plaintext-free through a pipe to an exact two-recipient hybrid set
  (`sops -d | sops --config /dev/null encrypt --filename-override secrets.env --age <pair>`), staged,
  digest-checked, compare-and-swapped against the live store, then atomic `mv`. Never `sops updatekeys`;
  not `sops rotate`.
- Swap order: key file → public keys and `.sops.yaml` → store → Keychain. The legacy identity never
  shares `age.key` with the new one.
- On completion, list the secrets that were ever pushed by `backup` or sent by `share` under the old
  keys and say that only provider-side rotation retires those copies.
- Shared refactors: `_two_key_model` and `_recovery_handoff` move from `cmd/setup.sh` to `lib/`;
  `_store_reencrypt <recipients> <out>` is extracted beside `_store_encrypt` in `lib/store.sh`.
- Built on Phase 1 (re-grep for current lines): reuse `_store_encrypt`, `_store_assert_ciphertext`,
  `store_key_class`, `store_any_hybrid`, `store_recorded_recipients` (`lib/store.sh`), `deps_age_pq_ok`,
  `deps_sops_version`, `DEPS_SOPS_PQ_MIN` (`lib/deps.sh`). Take `_store_lock` for the swap. A
  half-swapped key set trips `_store_recipients` rc 3 (age.pub not derived from age.key, or mixed
  classes), so no `add` may run between the key-file swap and the public-key swap: hold the lock across
  both. Test fixture for the source store: `setup_store classical`.
- Locus S, fired by the Phase 1 session after Phase 1 landed: worktree `pq-rekey`, brief
  `/tmp/fire-pq-rekey.txt` (one-way).

**Progress (2026-12-05, worktree `pq-rekey`).** Built and committed on the branch: `88a4983` (handoff
to `lib/recovery.sh`), `6d3a712` (`_store_reencrypt`), `d08727a` (`cmd/rekey.sh`, help rows, doctor
rows, `tests/rekey.bats` covering design §6 items 1-15), `e81e09b` (docs). All 15 acceptance tests pass
under age 1.3.1 and 1.4.0 when `cmd/rekey.sh` is called directly.
**Blocker:** the dispatcher case. The session's permission rules deny reading and writing any path
matching `*secret*`, which includes `bin/agent-secrets`, so the agent cannot add the `rekey)` arm and
`agent-secrets rekey` still exits 2 "unknown command". Operator step `06ce01aa9585`:
`bash /tmp/pq-rekey-dispatcher-case.sh` adds the arm, checks that `rekey --check` reaches
`cmd/rekey.sh` and every other verb still routes, restores the file on failure, and stages it. Until it
runs, `tests/rekey.bats` and `tests/help.bats` fail through the dispatcher. Full-suite scan on the branch
(age 1.3.1, before the dispatcher arm): 584 tests, the only failures the 15 `rekey.bats` cases and two
help cases that route through the dispatcher, plus a second 11-command count (`tests/onboarding.bats`,
fixed in `9b1ef82`). Carried issues 1 (stray `recovery.key` after a restore, `54f011d`) and 2 (gum in the
toolchain diagram, `d42d5fa`, `npm run diagrams:check` clean) are committed on the same branch.

**Open decision (default: proceed as above).** Adding a twelfth command is a change to the CLI surface;
the design judge put it at 80% over `setup --rekey` (refuted: breaks setup's "never mints a second key"
contract) and `rotate` (refuted: every user-facing use means a secret value). Proceed with `rekey`
unless the operator rules otherwise before Phase 2 starts.

## Known unknowns carried forward

- Which primitive the undisclosed December 2026 findings affect. Nothing in this plan depends on it.
- sops 3.10/3.11 against a hybrid store was read from source, not run.
- Interoperability of hybrid recipients with rage and typage for `share` recipients.
