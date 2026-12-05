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

## Phase 1 — do-now set (one release)

Order matters: 1.0 and 1.1 are independent fixes and land first. 1.2 and 1.3 land in the same commit or
not at all (R§5: `-pq` minting with an old sops on PATH leaves `setup` stuck). If 1.3 cannot be finished,
ship `-pq=false` at the mint instead; never a bare `age-keygen`.

| Task | Change | Sites | Acceptance |
|---|---|---|---|
| 1.0 | `--config /dev/null` on every store encrypt; assert every value in the output is `ENC[` before the `mv` | `lib/store.sh:107`, the `store_init` encrypt | bats: `add` succeeds from a cwd holding a non-matching `.sops.yaml`; with a catch-all `encrypted_regex` rule the store is still ciphertext |
| 1.1 | Private-key guards by shape: `AGE-SECRET-KEY-(PQ-)?1[0-9A-Z]{50,}` and `AGE-PLUGIN-[0-9A-Z-]*1[0-9A-Z]{20,}`, `--exclude-dir=.git` | `cmd/backup.sh:97`, `.github/workflows/ci.yml:41`, `tests/headless.bats:198` | bats: a staged hybrid identity is refused; a classical one is refused; a README containing the bare prefix in prose passes |
| 1.2 | `-pq` on the mint call only; never on `age-keygen -y` | `cmd/setup.sh:91`, `scripts/record-demo.sh:19`, `tests/test_helper.bash:36,38`, `tests/share.bats:16`, `tests/receive.bats:262`, `tests/wizard_interactive.bats:67` (keep one classical fixture via `-pq=false`) | A fresh `setup` yields `age1pq1` for both public keys under age 1.3.1 and under 1.4.0 |
| 1.3 | Capability gate `age-keygen --help 2>&1 \| grep -q -- '-pq'` (version string is display only); sops hybrid floor 3.12.1 for new installs, hard floor stays 3.10.0; doctor reports the hybrid floor `bad` only when the store or a public key is hybrid; fix the `lib/store.sh:15-20` comment | `lib/deps.sh:34,85-91`, `cmd/doctor.sh:146-166`, `tests/deps.bats:49-58` pattern | bats: an age without `-pq` is treated as inadequate and the pinned binary is vendored; `(devel)` and `v`-prefixed version strings pass; doctor stays green on a classical store with sops 3.11 |
| 1.4 | `_store_recipients` refuses mixed classes, `age.pub` not derived from `age.key`, and a multi-line `age.pub`, each naming its fix. Doctor `check_store` row from `sops_age__list_N__map_recipient`: hybrid / classical (informational, names the interim action: rotate at the provider anything already backed up or shared) / MIXED (`bad`); `bad` when `age.pub` is not a store recipient | `lib/store.sh:26-33,53`, `cmd/doctor.sh` | bats: a hybrid `age.pub` with a classical `recovery.pub` refuses `add`; doctor shows each of the three states |
| 1.5 | Restore: non-canonical read until an identity line; extract with `grep -oE 'AGE-SECRET-KEY-(PQ-)?1[0-9A-Z]+'`, strip `\r`; after verification re-derive `age.pub`, rebuild `recovery.pub` from the store's recipients or drop it, run `store_init` (R§4.8) | `lib/restore.sh:22-46` | pty test: pasting a full hybrid key file restores; bats: restore onto a home with freshly minted stray keys, then `add`, leaves a store the restored key and the saved recovery key both open |
| 1.6 | `share`: key class inside the confirm prompt; one informational line for a non-post-quantum recipient; `AGE_PQC_WARNINGS` silenced on share's own `age` call only, after that line is printed; `-pq` capability probe before encrypting to `age1pq1`; label shortened to `age1pq1…<last 8>` plus fingerprint; sender requirement (age ≥ 1.3.0) in `pubkey` and help | `cmd/share.sh:103-124`, `cmd/pubkey.sh`, `lib/help.sh:114-118` | `tests/share.bats:77` still passes; new cases for hybrid and classical recipients |
| 1.7 | Docs per R§4.6 and R§1.3-1.4; dated correction in `docs/research/colleague-sharing-design.md:611-613`; no key-shaped text in the backup README | `SECURITY.md:20,33-38,130,174-175`, `lib/help.sh:157`, `lib/common.sh:56`, `docs/FAQ.md`, `README.md`, `llms.txt`, `AGENTS.md` where they describe key type | `grep` finds no remaining "180-day key rotation" or "publishes no signed checksums" claim |

Verification the research could not do, owed by this phase: run age 1.4.0 itself (the research cited
its source only) and confirm its stderr warnings do not break any test that asserts on stderr.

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
  `_store_reencrypt <recipients> <out>` is extracted from `lib/store.sh:96-109`.

**Open decision (default: proceed as above).** Adding a twelfth command is a change to the CLI surface;
the design judge put it at 80% over `setup --rekey` (refuted: breaks setup's "never mints a second key"
contract) and `rotate` (refuted: every user-facing use means a secret value). Proceed with `rekey`
unless the operator rules otherwise before Phase 2 starts.

## Known unknowns carried forward

- Which primitive the undisclosed December 2026 findings affect. Nothing in this plan depends on it.
- sops 3.10/3.11 against a hybrid store was read from source, not run.
- Interoperability of hybrid recipients with rage and typage for `share` recipients.
