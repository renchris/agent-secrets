---
status: complete
---

# Exhaust-Improvements Report — 2026-12-10 @ `c922266`

Status: complete. Passes 0 to 3 (gather, fan-out, consolidate) are recorded below; passes 4 and 5
(land, close the ledger) are in [Pass 4 and 5](#pass-4-and-5) at the end. The remaining work is the
queue, planned in [`exhaust-followups-2026-12-10-plan.md`](exhaust-followups-2026-12-10-plan.md).

First multi-lens improvement pass on agent-secrets. Seven lenses ran over the whole repository at
`c922266` (equal to `origin/main`); every finding went through a default-to-refute verification
before it was counted. The dedup ledger this pass created is
[`IMPROVEMENT_LEDGER.md`](IMPROVEMENT_LEDGER.md); the next pass reads its Pass log first.

**This repository is public.** A security finding that is not yet fixed is not named in this file or
in the ledger. **12 open findings are held privately** by the maintainer; each is named here once its
fix lands. Three of them touch an escalation surface (how secrets are encrypted, injected or allowed
out) and wait on a maintainer decision.

## Result in one table

| Outcome | Count |
|---|---|
| Claims raised by all lenses, before verification | 115 (88 from the cross-file lens in 19 groups, 27 from the other lenses in 21 clusters) |
| Verified real, cross-lens (two or more lenses) | 6 (1 named below, 5 held privately) |
| Verified real, single lens | 24 (17 named below, 7 held privately) |
| Rejected: by design, false positive, duplicate of an adjudicated item, or low value | 45 ledger rows (covering 53 cross-file sub-claims, 2 hunt leads and 8 candidates the security review refuted itself) |
| Plans reconciled against the code | 10 (7 landed, 1 partly open, 2 landed with a stale status header) |
| Maintainer decisions filed | 3 |

## Cross-lens convergence (highest confidence — fix first)

- **`uninstall` can delete a tool-created file that now holds the user's own content**
  (`lib/manifest.sh:425`). The blank check is `! printf … | grep -q` under `pipefail`; once the file
  passes the pipe buffer (about 64 KB), `grep -q` exits at its first match, `printf` takes SIGPIPE, the
  pipeline is non-zero and the file reads as blank. Reached by the plan-reconcile lens (which found it
  as a sibling of the two sites fixed in `0877e96`) and by the cross-file lens; one refuter confirmed
  it. Same fix as `0877e96`: test without a pipeline.
- **One existing plan item was reached again by four lenses:** `cli-conventions.md` item F9 (reserved
  environment-variable names), held at today's behavior since 2026-11-21. The new evidence is held
  privately and the decision is re-raised.
- **4 more convergent findings were held privately.** Two have since landed in pass 4 and are named
  now: the discovery hidden-character check had the same pipe defect (`b69578b`, `18e9c53`; lenses A
  and F), and `doctor --redact` left home paths and the backup repository in its output (`c238676`;
  lenses F and G). The other two are still held privately.

## Land now (safe, mechanical, zero-risk, in-scope)

1. `lib/manifest.sh:425`: the blank check above, plus a bats case with a file over 64 KB.
2. Doc-truth:
   - `docs/FAQ.md:59` names the `v0.1.1` tarball and path in the internal-mirror instructions while
     `install.sh` fetches `v0.1.4`; an operator who mirrors as written gets a 404.
   - `SECURITY.md:102` and `README.md:358` say `setup` offers to arm the canary; that offer was
     removed (`cmd/setup.sh:267-271`). The arming command itself still works.
   - `SECURITY.md:60-61` calls "prompt-locked Keychain custody" the invariant while `SECURITY.md:177`
     says the same custody is prompt-free, and the `0600` key file is always written first
     (`lib/keychain.sh:42-53`). One wording, the accurate one.
   - `lib/help.sh:63` says `add` "upserts" the manifest row with `rotate_by`; the row is written once
     (`lib/store.sh:386-393`).
   - `lib/help.sh:92-94` lists `run`'s exit codes with no entry for a store that cannot be decrypted;
     `sops`'s own exit code passes through (`lib/store.sh:511`).
   - `lib/store.sh:373-383`: `store_add_multiline` has no caller and its comment says `receive` uses
     it. Remove the function or correct the comment.
   - `lib/discovery.sh:48`: a comment mentions "an MCP server", which `SECURITY.md` says is not shipped.
3. Plan status headers that contradict their own status logs:
   - `AGENT_ENTRYPOINT_HEADLESS.md:2` and `:156` say the `v0.1.3` release is pending; the tag exists.
   - `v0.1-remediation-plan.md:126`, `:132`, `:163`, `:171` read `[PENDING]`; all four phases landed.
   - `v0.1-audit-findings.md:9-15` still lists remaining work; all 49 are closed.
   - `harness-agnostic-discovery-plan.md` Phase 0 table shows W4b blocked and W5/W6 upcoming; W4b was
     superseded and W5/W6 shipped as `setup --discovery`, the doctor rows and `tests/discovery.bats`.
   - `post-quantum-keys-plan.md` frontmatter says in-progress; all three phases landed and `v0.1.4`
     is tagged (its four carried items stay listed as carried).
   - `ONE_COMMAND_SETUP_V2.md:31` names `tests/one_command.exp`; the harness shipped as
     `tests/one_command.bats`.
4. Three privately held findings are mechanical and land in the same pass.

## Queue (behavioral — a plan, then a change with tests)

Not security findings; each was verified real by a refuter.

| # | Where | What |
|---|---|---|
| Q1 | `lib/manifest.sh:45`, `:57-64`, `:329-341` | An upgrade that changes a wrapper's bytes leaves the old `file` record in the install manifest; a later `uninstall` can remove a file the user restored at that path. The record's `sha256` and `mode` fields are written and never read. |
| Q2 | `lib/manifest.sh:33-46` | The install-manifest append is a read-modify-write with no lock. `add ANTHROPIC_API_KEY` at the same moment as `setup`, `setup --keychain` or `setup --discovery` can lose a record. Low: the plan documents the scope of the installer lock. |
| Q3 | `lib/store.sh:386-393` | Re-adding (rotating) a secret never refreshes its `rotate_by`, so `doctor` and the weekly smoke keep calling it overdue. |
| Q4 | `cmd/receive.sh:199-202`, `cmd/share.sh:225-228`, `lib/store.sh:406-408` | The `2>/dev/null \|\| true` around the manifest sharing update is inert, because the callee exits the shell on lock contention. `receive` can exit 1 after the secret is stored. |
| Q5 | `cmd/smoke.sh:44-47` | The weekly smoke treats an empty `apiKeyHelper` as a failure; having no `ANTHROPIC_API_KEY` in the store is a designed state (`cmd/doctor.sh:351-355`), so those users get a weekly alert. |
| Q6 | `cmd/doctor.sh:510-512` | `doctor --gates` row (e) says the egress allowlist is active even when `run` will skip the proxy (`HTTPS_PROXY` already set, or `AGENT_SECRETS_NO_EGRESS`). |
| Q7 | `lib/discovery.sh:250-255` | A rules block saved with CRLF line endings hashes differently, so `doctor` exits 1 with "TAMPERED" on a benign save. |
| Q8 | `cmd/backup.sh:109-112` | `backup` pushes `manifest.toml`, and no restore path reads it back. Decide: restore it, or stop pushing it. |
| Q9 | `install.sh:127`, `tests/install.bats:382-411` | Open item B12.1 of `cli-conventions.md`: the POSIX re-fetch still uses `curl -fsSL` with no `-o` and no time budget. |

Four more behavioral items are held privately, and five more wait on the three decisions.

## By-design / false-positive (verified — do NOT re-surface)

45 rows, in the ledger's rejected table. The ones a future lens is most likely to raise again:

- Whole-store injection and the all-or-nothing blast radius (`SECURITY.md` § The honest ceiling).
- `add` staging the store as a `0600` plaintext temp file, and `_store_shred` being a plain `rm`
  (adjudicated in `v0.1-audit-findings.md`; FileVault gives the erasure).
- The discovery marker being an unkeyed self-hash, and a deleted marker reading as stale rather than
  tampered (a writer who can edit the file can also recompute any marker).
- The test-only confirm seam not vetting file contents (it needs a same-user process that could read
  the key directly).
- The Keychain service name and launchd label being global rather than per `AGENT_SECRETS_HOME`.
- The egress allowlist being re-read per connection from a file the child could edit (same-user
  ceiling), and `run` having two signal contracts with and without the proxy (deliberate).
- The installer digest covering the tarball only (`install.sh` is delivered at the pinned tag, by
  design), and a carried-over `vendor/` being accepted on presence and version.

## Direction (built-but-unwired) — maintainer options, not auto-planned

- **Install-manifest `sha256` and `mode`** are recorded and never read. Either use them (Q1: skip a
  rollback whose target no longer matches) or stop recording them.
- **`manifest_list`, `agsec_use_plain`, `agsec_interactive`, `agsec_sanitize`** have no production
  caller (tests call `manifest_list`). Keep as API or remove.
- **`AGENT_SECRETS_LAUNCHD_LABEL`** is read by `doctor` only; the installer hardcodes the label.
- **The discovery `kind=file` branch and the deps "optional" tier** have no members today.
- **The planned `agent-secrets discovery {status,install}` subcommand** was replaced in practice by
  `setup --discovery` and the doctor rows; the plan still lists it.

## Per-lens coverage + what was NOT scanned

| Lens | Pass | What ran | Result | NOT covered |
|---|---|---|---|---|
| A plan reconcile | full, by hand | all 10 files in `docs/plans/` judged by content against the code; the two post-audit fix commits and every sibling site of their defect classes | 10 plan statuses, 3 net-new | `tests/*.bats` for inert assertions; GitHub release state of `v0.1.4`; `docs/research/`, `docs/feedback/` |
| C own gates | full | `shellcheck` (CI's file set), `scripts/telemetry-gate.sh`, `npm run diagrams:check`, asset checks: all pass locally. `bats -r tests`: green in CI on this sha (run 47680395035) | 0 findings | the bats suite was not completed locally: the machine was at a load average above 300 and the run was stopped after 20 passing tests |
| D security review | full, first principles | 18 files read in full, the rest by targeted grep; 4 reproductions in a throwaway home with the mock `security` | 3 findings, all held privately | `bin/agent-secrets`; `cmd/rekey.sh:260-618`, `cmd/doctor.sh`, `install.sh` only by grep; `scripts/` |
| F grok-wiki | full, one cross-file ask | data flow, crash consistency, drift, seams; 19 claim groups, each then refuted by 1 or 2 verifiers (28 agents, 0 errors) | 35 of 88 sub-claims survived, 53 rejected | `bin/agent-secrets` |
| G Cloudflare security-audit | full, **partial** | source-only (no sandbox on this host): 24 coverage units, 15 covered, 5 candidate, 4 deferred; both validators pass | 5 leads | its recon agents, coverage critics and independent verifiers did not run (no delegation tool in its slot), so the run records itself incomplete; `bin/agent-secrets`; `lib/help.sh` and `tests/` only by grep; rekey crash interleavings not enumerated |
| H Codex Security | full, **partial** | all 5 lens-G leads validated (3 reproduced at runtime in a throwaway home), then a full scan: 12 surfaces, 6 candidates, sealed bundle | 2 confirmed, 4 rejected by its severity policy | `deferred_dispatcher_unread` (`bin/agent-secrets`); `deferred_line_by_line` (`install.sh`, `cmd/setup.sh`, `cmd/rekey.sh`, `lib/manifest.sh`, `lib/help.sh`, `tests/`); no dependency-advisory lookup |
| K GPT-6-Astra | **no coverage** | 5 shards launched | none | every shard: the vendor's cybersecurity safeguard stopped the run before any review. This is a coverage gap, not a clean result; the prompt was not reworded |
| B, E, I, J | not applicable | — | — | `package.json` has one dev dependency (`beautiful-mermaid`); there is no React or Next.js code |

**One file was read by no lens: `bin/agent-secrets`, the dispatcher (159 lines).** A permission rule
in the reviewing sessions denies reading that path and nobody worked around it. Its verb routing and
any gate that lives only there are unreviewed.

Verification: every open cluster from A, D, G and H got one refuter, two for a security cluster
(39 agents, 0 errors); lens F's claims got the same treatment in a second run.

## Decisions filed

Three, all on escalation surfaces; nothing on those surfaces lands until they are answered. Their
text is in the maintainer's decision queue, not here.

## Notes for the next pass

- Lenses G, H and K have **no complete enumeration** of this repository yet, so their next pass is
  full again, not a delta.
- Run the bats suite on a quiet machine or rely on CI: under heavy load the suite's implicit time
  bounds flake and a full run takes hours.
- `grok-wiki` needs the broken `claude` stub stripped from `PATH` before it can detect an agent.
- The shared workflow wrote lens K's files to a fixed `/tmp` path; this run used a per-repository path.

## Pass 4 and 5

Landed (each commit is in the ledger's landed table):

| Commit | What |
|---|---|
| `b69578b`, `18e9c53` | Land now item 1, plus one privately held finding of the same class: the discovery hidden-character check read a padded block as clean. Both checks now take a here-string. The second commit came from the security review of the first, because GNU grep stops early on `>/dev/null` too. |
| `aed7937` | Land now item 2 (doc-truth, L2-L8). |
| `561dccd` | Land now item 3 (plan status headers, L9). |
| `19736a3` | A privately held finding, now fixed: usage errors no longer echo a token that may be a value. |
| `c238676` | A privately held finding, now fixed: `doctor --redact` covers home paths and the backup repository. |
| `33a0724` | The adapter `.claude/commands/exhaust-improvements.md` is tracked and export-ignored, and the install tarball listing is unchanged. |

All three of the "three privately held findings" in Land now item 4 landed. **9 findings stay held
privately:** 5 wait on the three decisions, and 4 behavioral ones are in the maintainer's private fix
plan.

Queued instead of landed: Q1 to Q9, in
[`exhaust-followups-2026-12-10-plan.md`](exhaust-followups-2026-12-10-plan.md).

Gates run on the pass-4 commits:
- Locally: `shellcheck` on every changed shell file, `scripts/telemetry-gate.sh`, the new bats cases
  and the existing tests next to them.
- The new cases fail before their fix.
- The machine's load average was above 600, so the whole bats suite runs in CI on the landed sha.

