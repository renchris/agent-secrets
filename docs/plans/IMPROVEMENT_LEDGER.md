---
status: open
---

# Improvement ledger — agent-secrets

The dedup record for `/exhaust-improvements` and any other review pass. **Read the Pass log first:**
it says what each lens covered, at which commit, and what it did not. A row in the rejected table is
not raised again without new evidence; a row in the open table is known work, not a new finding.

This repository is public. An unfixed security finding is never written here: the open table counts
them and the maintainer holds the detail privately until the fix lands, when the row moves to the
landed table with its commit.

## Pass log

| Date | Scanned sha | Lenses run | Security-lens enumeration | NOT covered |
|---|---|---|---|---|
| 2026-12-10 | `c922266` | A (by hand), C, D, F, G, H, K attempted. B, E, I, J not applicable (no React or Next.js: `package.json` has one dev dependency, `beautiful-mermaid`) | **G Cloudflare security-audit: partial** over the whole repository (24 coverage units: 15 covered, 5 candidate, 4 deferred; its critics and independent verifiers did not run). **H Codex Security: partial** over the whole repository (12 surfaces; deferrals `deferred_dispatcher_unread`, `deferred_line_by_line`). **K GPT-6-Astra: none** (all 5 shards stopped by the vendor's safeguard before review). **D** first-principles review: whole repository, 18 files in full, the rest by grep. | `bin/agent-secrets` (read by no lens: a permission rule denies the path). Line-by-line reads of `install.sh`, `cmd/setup.sh`, `cmd/rekey.sh:260-618`, `cmd/doctor.sh`, `lib/manifest.sh`, `lib/help.sh`. `scripts/`. `tests/` beyond isolation checks. Dependency advisories for age, sops, jq. Rekey crash interleavings. A local full run of the bats suite (CI run 47680395035 is green on this sha). |
| 2026-12-10 | `c922266` (pass 4: land) | none new; the land-now list from the row above | unchanged from the row above | the full bats suite locally (load average above 600; the new and adjacent tests ran locally, CI runs the whole suite on the landed sha) |

**What this means for the next pass.** No security lens has a complete enumeration of this repository,
so G, H and K run **full** again (a delta needs a complete enumeration by the same tool). The cheap
lenses (C) re-run whole. Lens A reconciles against this file and `docs/plans/`.

Report for this pass: [`EXHAUST_IMPROVEMENTS_2026-12-10.md`](EXHAUST_IMPROVEMENTS_2026-12-10.md).

## Landed

| Date | Commit | What | Found by |
|---|---|---|---|
| 2026-12-10 | `b69578b`, `18e9c53` | L1: `uninstall`'s blank check no longer reads a tool-created file over 64 KB as blank and deletes it; the discovery hidden-character check no longer reads a padded block as clean (both take a here-string, so no `printf` writer can die of SIGPIPE under `pipefail`, with BSD or GNU grep) | A, F |
| 2026-12-10 | `c238676` | `doctor --redact` prints the home path as `~` and digests the backup repository, in text and JSON, as the docs that call its output safe to paste promise | F, G |
| 2026-12-10 | `19736a3` | usage errors no longer echo a token that may be a value: `add`'s invalid-name error, an unknown option not shaped like an option name, a stray positional to `setup` | F |
| 2026-12-10 | `aed7937` | L2-L8: FAQ mirror tag, the removed canary offer, the custody wording, `add` and `run` help, the `store_add_multiline` and discovery comments | A, F |
| 2026-12-10 | `561dccd` | L9: six plan status headers match the work they log | A |
| 2026-12-10 | `33a0724` | the `/exhaust-improvements` adapter is tracked and export-ignored from the install tarball (tarball listing unchanged) | pass 5 |
| 2026-12-15 | `e986c81` | Q1: `uninstall` keeps a recorded file whose bytes or link target changed since install (counted skipped); a re-recorded path keeps one `file` record | F |
| 2026-12-15 | `7ba6ce4` | Q2: the install-manifest append holds a lock beside the manifest | F |
| 2026-12-15 | `cc9393d` | Q3: re-adding a secret refreshes only that row's `rotate_by` | F |
| 2026-12-15 | `4c87012` | Q4: a failed sharing-row update warns; a stored `receive` or a printed `share` still exits 0 | F |
| 2026-12-15 | `ad5a801` | Q5: the weekly smoke skips the `apiKeyHelper` check while no `ANTHROPIC_API_KEY` is stored | F |
| 2026-12-15 | `1280bd3` | Q6: `doctor --gates` row (e) is `attn` when `run` will skip the allowlist (opt-out set, or an existing `HTTPS_PROXY`) | F |
| 2026-12-15 | `c951504` | Q7: a CRLF save of a rules block reads in sync; an edit or a hidden character still reads tampered | F |
| 2026-12-15 | `2558eb3` | Q9: the POSIX re-fetch downloads to a private temp file with `-o`, `--connect-timeout 15 --max-time 120` and a non-empty check (the re-fetch part of `cli-conventions.md` B12.1) | A |
| 2026-12-15 | `c68ebe3`, `e3b0675` | Q10: no name, envelope or recipient check pipes into `grep` any more (envelope checks take a here-string; `store_has` and restore's recovery-key check match whole lines in memory). The claim itself measured false for GNU grep 3.12, which reads to EOF with stdout on `/dev/null`; the `grep` on `PATH` can be another tool | pass-4 security review |
| 2026-12-15 | `6822a7d` | `backup` refuses, before writing anything, when a path it would write in the cloned backup repository is a symlink or not a regular file | F (held privately until fixed) |
| 2026-12-15 | `575d5b7` | discovery status and `doctor` report each Claude rules file the writer writes (the `CLAUDE_CONFIG_DIR` copy and the literal `~/.claude` copy), not only the first | F (held privately until fixed) |
| 2026-12-15 | `a9b9dde`, `a95188d` | `add` shreds its plaintext temp, drops its signal traps and releases the store lock when it cannot write its decrypted copy | F (held privately until fixed) |
| 2026-12-15 | `d696f95`, `8f9bc0f`, `df9fac3`, `746a960` | a lock records its owner's start time (read in UTC, best effort); a pid now held by a process started at another time reads as stale; a waiter judges the owner record it read and steals only that lock | F (held privately until fixed); review fixes from a GPT Sol pass |
| 2026-12-15 | `662ecb9` | test: R9-R1 holds the decrypt on a signal file instead of a fixed 4 s sleep (it failed on trunk at high load) | this pass |
| 2026-12-24 | `12faa19` | `doctor --redact` numbers secret names and leaves out the backup repository; the short digests it printed could be matched against a word list | outside review |
| 2026-12-24 | `a0cad59`, `6bf8a36`, `aa27a86`, `619209a`, `7bb82d3` | share envelope v2 binds the name into the digest and the signature; `receive` stores a secret unasked only when its name and value are plain, refuses names known to be settings, and clears what is left of a paste; `run` refuses a received setting from an older version (decision `d44e4f53a1a5`: which received names to refuse or ask about) | outside review, F, four rounds of independent review |
| 2026-12-24 | `6aca1f8`, `e9ad5fa` | trunk lints clean under shellcheck 0.12 (SC2031); the concurrent manifest test no longer depends on machine load | CI |

## Open

**4 open findings are held privately** (security or privacy in character; all 4 wait on 2 maintainer
decisions because they touch how secrets are encrypted or allowed out). 8 more were fixed (3 in
pass 4, 4 in the 2026-12-15 follow-ups, 1 on 2026-12-24) and are named in the landed table.

Open and public. Fix plan: [`exhaust-followups-2026-12-10-plan.md`](exhaust-followups-2026-12-10-plan.md)
(Q1-Q7, Q9 and Q10 landed, see above).

| # | Where | What | Class | Found by |
|---|---|---|---|---|
| Q8 | `cmd/backup.sh:109-112` | `manifest.toml` is pushed and never restored; held behind the open restore-trust decision (what restore may adopt from a backup copy), filed as decision `52482b78d42f` | decide | F |

## Plan status (reconciled by content on 2026-12-10)

| Plan | Status | Note |
|---|---|---|
| `AGENT_ENTRYPOINT_HEADLESS.md` | landed | header still says the `v0.1.3` release is pending |
| `cli-conventions.md` | partly open | waves A and B landed; wave C landed its decision-free part; the rest waits on its decisions D1 to D26; B12.1's POSIX re-fetch part landed (`2558eb3`), the rest of B12.1 is open and not decision-gated |
| `colleague-sharing-v0.2-plan.md` | landed | — |
| `FINAL_ONBOARDING.md` | landed | — |
| `harness-agnostic-discovery-plan.md` | landed | Phase 0 table stale; the MCP wave was dropped by design |
| `ONBOARDING_UX_REBUILD.md` | landed | — |
| `ONE_COMMAND_SETUP_V2.md` | landed | names `tests/one_command.exp`; shipped as `.bats` |
| `post-quantum-keys-plan.md` | landed | four carried items stay carried by the plan's own decision; frontmatter stale |
| `v0.1-audit-findings.md` | landed | all 49 closed; header stale |
| `v0.1-remediation-plan.md` | landed | phase headers stale |

## Rejected, by design, or duplicate (do NOT re-surface without new evidence)

Verdicts: BD by design · FP false positive · DUP duplicate of an item a plan already adjudicated ·
LV low value (true, not worth a change).

| # | Where | Claim | Verdict | Why |
|---|---|---|---|---|
| R1 | `lib/store.sh:506-512` | `run` injects every stored entry into the child | BD | whole-store injection is the design (`SECURITY.md` § The honest ceiling) |
| R2 | `cmd/add.sh:24-26` | `add` accepts any environment-variable name | BD | the name comes from the local user; reserved names are plan item F9 |
| R3 | `cmd/receive.sh:164-165` | `-y` skips the collision confirm | FP | under `--yes-i-reviewed` a collision is a hard refusal |
| R4 | `lib/store.sh:325` | `store_add` arms no EXIT trap | BD | every failure path between the temp file and the shred cleans up and unlocks; signals are trapped |
| R5 | `lib/store.sh:144` | `_store_shred` is a plain `rm` | BD | adjudicated in `v0.1-audit-findings.md`; FileVault gives the erasure |
| R6 | `lib/store.sh:320` | every `add` stages the whole store as a `0600` plaintext temp file | BD | the documented add design (`lib/store.sh:268-269`) |
| R7 | `lib/common.sh:513-515` | the store lock is stolen only when its pid is dead | BD | the planned staleness rule |
| R8 | `lib/store.sh:311-319` | the leftover sweep runs only after the lock is taken | BD | sweeping without the lock would race a live `add` |
| R9 | `cmd/doctor.sh:287-289` | `doctor` hides the leftover row while the lock pid is alive | BD | a live `add` owns that file; decided in the post-quantum review |
| R11 | `cmd/receive.sh:173-184` | `receive` keeps a copy of the age key on disk until exit | BD | the copy is removed right after decryption, not at exit |
| R12 | `cmd/receive.sh:177-197` | the decrypted value stays on disk until exit | BD | removed right after `store_add`; the `0600` temp is the documented design |
| R13 | `cmd/receive.sh:119-121` | a SIGKILL leaves `receive`'s temp files for up to 10 minutes | BD | documented decision; the next `receive` and `doctor` sweep them |
| R14 | `cmd/receive.sh:174` | pipe the key into `age` to avoid the copy | LV | possible, small gain |
| R15 | `lib/manifest.sh:37-45` | the install-manifest append takes no lock | BD | scope documented in the plan (the concurrent-`add` case is open row Q2) |
| R16 | `install.sh:783` | the installer lock covers only installer runs | BD | documented scope |
| R17 | `cmd/setup.sh:66`, `:111` | first-time `setup` takes no lock; two parallel headless setups collide | DUP | recorded in the plan; only a 0-byte key file is ever deleted |
| R18 | `cmd/setup.sh:118` | that race leaves a `recovery.pub` that does not match `recovery.key` | FP | `recovery.pub` is derived from the key in the same run |
| R19 | `lib/recovery.sh:33` | the recovery handoff does not check the key against `recovery.pub` | LV | true; the recipient check runs elsewhere |
| R20 | `cmd/rekey.sh:288-315` | a crash mid-swap under file custody takes the store offline until a human resumes | BD | the resumable swap is the design; `doctor` reports it |
| R21 | `cmd/rekey.sh:461` | the Keychain is rewritten last, outside the lock | BD | deliberate ordering; `doctor` flags the lag |
| R22 | `cmd/rekey.sh:143-147` | `rekey --check` deletes `.rekey/.names` in its exit trap | LV | needs a `--check` during a live rekey |
| R23 | `cmd/rekey.sh:274-276` | SIGQUIT is not trapped in the swap | LV | the swap resumes after any uncatchable death |
| R24 | `lib/common.sh:59`, `lib/manifest.sh:291`, `install.sh:236` | the Keychain service name and launchd label are global, not per home | BD | one real installation per user is the supported shape; `AGENTS.md` says the Keychain is not scoped by `AGENT_SECRETS_HOME` |
| R25 | `cmd/uninstall.sh:47-69` | docs call `uninstall` human-gated, yet with nobody to ask it keeps the store and rolls back | DUP | a `cli-conventions.md` decision item (uninstall consent) |
| R26 | `lib/help.sh:128-129` | `share --verify` is "required" but skipped under `AGENT_SECRETS_UNATTENDED` | BD | that variable is the tests-and-CI consent, documented |
| R27 | `cmd/doctor.sh:442-443` | stale and tampered rows say "re-run the installer" | DUP | recorded in the plan |
| R28 | `cmd/doctor.sh:42-43` | `AGENT_SECRETS_LAUNCHD_LABEL` is read only by `doctor` | LV | see the report's Direction section |
| R29 | `lib/store.sh:465-466` | `AGENT_SECRETS_DEBUG` is undocumented | BD | a developer switch the plan specified |
| R30 | `lib/discovery.sh:61-65` | the discovery `kind=file` branch is dead | LV | every registry row is `block` today |
| R31 | `lib/deps.sh:231-234` | the deps "optional" tier has no members | LV | the source says so itself |
| R32 | `lib/common.sh:532-538`, `lib/manifest.sh:172` | four helpers have no production caller | LV | see the report's Direction section |
| R33 | `lib/store.sh:253-256` | `.sops.yaml` is write-only for the tool | BD | written for a human running `sops` by hand; the tool passes recipients explicitly |
| R34 | `lib/egress.sh:106-127` | `run` has two signal contracts, with and without the proxy | BD | INT is not forwarded on purpose (the terminal already delivered it to the group) |
| R35 | `lib/egress-proxy.pl:37-56` | the allowlist is re-read per connection from a file the child could edit | BD | same-user ceiling; the allowlist is a bound, not a jail |
| R36 | `lib/discovery.sh:203-232` | the integrity marker is an unkeyed self-hash; a deleted marker reads as stale | BD | a writer who can edit the file can recompute any marker; the marker detects accidents and hidden characters |
| R37 | `lib/discovery.sh:50`, `:98` | `AGSEC_DISCOVERY_KEYS` and `AGENT_SECRETS_MANAGED_DIR` can silence the check | BD | documented test and override variables; same-user ceiling |
| R38 | `install.sh:723-736` | the baked digest covers only the tarball | FP | `install.sh` is delivered at the pinned tag and is export-ignored, so the digest cannot cover it |
| R39 | `lib/deps.sh:107-114`, `:213` | a carried-over `vendor/` or a `PATH` copy is accepted without re-checking the pin | BD | presence and version are the check for an existing copy; pins guard downloads |
| R40 | `install.sh:1007` | `setup`, run as the installer's child, writes the manifest with no lock | BD | the parent's install lock is held for the whole run, `setup` included |
| R41 | `lib/common.sh:347` | the test-only confirm seam vets links and identity, not file contents | BD | exploiting it needs a same-user process that could read the key directly |
| R42 | `cmd/share.sh` | the tty gate can be met with a pseudo-terminal and an unset session variable | BD | deliberate exfiltration by a process that controls the environment is outside every gate (`SECURITY.md` § Sharing) |
| R43 | `install.sh` | the installer's `eval` call sites | FP | every one takes `%q`-quoted paths only |
| R44 | `.github/workflows/` | CI secret exposure | FP | `pull_request` trigger with `contents: read`; no `${{ }}` in run steps |
| R45 | `install.sh:650-656` | an empty expected digest | DUP | `v0.1-audit-findings.md` `install.sh:22`; it refuses on the default URL |
| R46 | `lib/deps.sh` | toolchain pins are maintainer-asserted | BD | documented ceiling (`SECURITY.md` § The honest ceiling) |

Sub-claims that only restate a row above (the consequence of R17, the symptom of Q3, the retry after
Q4, restatements of plan item F9) are not listed separately; the pass's verify records hold them.
