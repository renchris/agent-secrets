# Judge: where the X25519 → hybrid re-key command lives, and how it re-encrypts

Date: 2026-12-05. Repo read-only: no repo file, nothing in `~/.config/secrets`, the login Keychain or the
search list was touched. Sandbox: `/tmp/rekeyjudge.gH0dmP` (throwaway keys only, `HOME`/`XDG_CONFIG_HOME`
redirected into it, `SOPS_AGE_KEY_*` unset). Scripts: `/tmp/rekeyjudge-scripts.icHZPF/{t.sh,t2.sh}`.
Local tools: sops 3.13.2, age v1.3.1 (`sops --version`, `age --version`).

## Verdict

**Home: (i) a new top-level verb `rekey`, attended-only for the swap. Conviction 80%.**
**Mechanism: (y), the `store_add` family: decrypt, then `sops encrypt` to an explicit recipient set, then
staged output, verify, atomic `mv`. Conviction 75%.** One change to (y): pipe the plaintext into
`sops encrypt --filename-override secrets.env` (stdin) instead of writing a 0600 temp file. That keeps
plaintext off disk, which was (x)'s only real advantage (verified below).
**Overall: `agent-secrets rekey` + (y) over a pipe, 75%.**

Why, in one line each:
- `rotate` is not free to take. In this repo, "rotate" means rotating a secret value everywhere a user
  or agent reads it. The migration's own last step tells the user to rotate secrets at the provider.
  A `rotate` that replaces keys and invalidates a saved recovery key is the costly misroute.
- `setup --rekey` breaks setup's headline contract: "never mints a second key", "an agent can run
  this". setup also turns headless and auto-answers prompts in an agent session.
- (x) `sops rotate --add-age/--rm-age` is a delta. sops silently ignores an absent `--rm-age` key and
  keeps any classic recipient not named. It then outputs a mixed file (exit 0) that the stray X25519
  key alone decrypts (measured). (y) sets the exact recipient set every time.
- The research doc's #2359 atomicity argument against (x) is wrong for the staged form. #2359 covers
  only `-i`/in-place writes. `sops rotate … > staged` builds the output in memory and writes it once.
  So atomicity does not separate the two options; recipient semantics do.

## 1. Findings

| # | Finding | Status / evidence |
|---|---|---|
| F1 | Verbs come from one spec. `AGSEC_VERBS` lists 10 verbs. `help --json` emits top-level + those verbs, so a new verb makes 12 | VERIFIED `lib/help.sh:12`, `:279-283` |
| F2 | `tests/help.bats:52-54` asserts `.commands|length==11`, so adding a verb is a one-line test edit. `dispatcher.bats:32-36` asserts `rotate` exits 2 with a "v0.2" note, "no bypass" | VERIFIED file read |
| F3 | Reserved verbs are listed in help (`help.sh:243`), in JSON `reserved_v0_2` (`help.sh:296`), in `README.md:327` and in `AGENTS.md:109-110` ("exit `2` if called") | VERIFIED file read |
| F4 | **No document defines `rotate`'s meaning.** `docs/plans/*.md` mention it only as "reserved-verb line stays `rotate, demo`" (`colleague-sharing-v0.2-plan.md:179,214`). The scaffold commit added it with the hint "For now: manifest 'rotate_by' rows + the weekly smoke job track rotation due-dates", and those rows are **per secret**. In the same commit, `AGENT_SECRETS_ROTATE_DAYS_DEFAULT=180 # age key rotation cadence` labels it as key rotation, and `SECURITY.md:174-175` says "Rotate the key every 180 days (tracked by a `rotate_by` row …)". The scaffold mixed up key rotation and secret rotation | VERIFIED `grep -rn -i rotate docs/plans`; `git show cdd7410` (2026-07-09 scaffold diff); `lib/common.sh:56`; `lib/store.sh:126-133` |
| F5 | Every user- and agent-facing use of "rotate" since then means a **secret value**: the agent rule "To add or rotate a secret, ask the USER to run: add <NAME>" (`lib/common.sh:228`, written into every harness file by discovery), `docs/enterprise-deployment.md:46`, `docs/FAQ.md:103-104` ("rotate the secret at the provider"), `share` "Never auto-rotates" (`help.sh:116`), `list` "rotate dates" (`help.sh:70`) | VERIFIED grep |
| F6 | setup's contract: "Idempotent: re-running never mints a second key" (`cmd/setup.sh:15`); "never mints a second key … AN AGENT CAN RUN THIS" (`help.sh:35`); README "idempotent — safe to re-run" (`README.md:315`); "An agent can install and set it up, too — zero human-in-the-loop" (`README.md:362`); AGENTS.md: setup is "headless in your session (auto)" (`AGENTS.md:97`) | VERIFIED file read |
| F7 | In an agent session or without a tty, setup forces HEADLESS (`setup.sh:547-551`). Headless `_confirm` answers each prompt's declared default (`setup.sh:31-35`). A rekey needs the opposite, a human who must not be auto-answered, so `setup --rekey` would have to opt out of setup's own mode machinery | VERIFIED file read |
| F8 | `_recovery_handoff` returns 0 on every path: unreadable (`:161`), declined (`:177`), verified (`:202`), not verified (`:224`). The only proof signal is that the file is deleted on a verified paste-back (`:201`). Its "run setup again" text (`:175-176, 221-223`) is wrong for a staged rekey key. A caller must gate on `[ ! -e "$rec" ]`, and the function must move to `lib/` with the text made configurable | VERIFIED `cmd/setup.sh:158-225` |
| F9 | `kc_populate_stdin` writes with `-U` (update in place) and returns 0 only if custody reads back primary. `kc_read` is Keychain-first with a file fallback. `setup --keychain` does nothing when custody is already primary (`setup.sh:487-490`), so a rekey must call `kc_populate_stdin` directly and compare the Keychain-derived public key to `age.pub` | VERIFIED `lib/keychain.sh:23-37,55-58`; `cmd/setup.sh:487-490` |
| F10 | `store_add` decrypts to a `0600` temp under the config dir (`store.sh:97,102`), runs `sops -e --age "$recips"` to `$store.new`, then `mv -f` (`:107-109`). A trap shreds the temp on INT/TERM only (`:100`). SIGKILL or power loss leaves plaintext behind, and nothing sweeps stale `.agsec.*` files (grep of `cmd/doctor.sh`, `cmd/smoke.sh`: none). This plaintext exposure already happens on **every** `add` | VERIFIED file read + grep |
| F11 | `_store_recipients` reads the **live** `age.pub`/`recovery.pub` (`store.sh:26-33`). A rekey therefore cannot call `store_add` as-is. Extract `_store_reencrypt <recips> <out>` from `store.sh:96-109` so `add`, `rekey` and `rekey --rollback` share one write path | VERIFIED file read; refactor INFERRED |
| F12 | There is no store write lock anywhere. `store_add` does read → re-encrypt → `mv -f`. A rekey that stages the store, waits minutes at the human gate, then `mv`s the staged file overwrites any `add` made in between (lost update). This applies equally to (x) and (y) | VERIFIED `grep -n -i "flock\|lockf\|\.lock\|shlock" lib/*.sh cmd/*.sh` → no hits; race INFERRED, not reproduced |
| F13 | `backup` copies `secrets.env .sops.yaml manifest.toml age.pub recovery.pub` and has **no** check for an unproven `recovery.key` | VERIFIED `cmd/backup.sh:77-82`, grep |
| F14 | sops `rotate` removes master keys with a plain loop. An `--rm-age` key not present in the file is skipped with no error, and any unnamed recipient stays | VERIFIED `gh api …/cmd/sops/rotate.go?ref=v3.13.2` (removal loop after "Remove master keys") |
| F15 | **#2359 does not apply to staged `sops rotate`.** In-place mode does `os.Create(fileName)` then write (truncate first). Stdout mode writes the fully built output once and returns the write error | VERIFIED `gh api …/cmd/sops/main.go?ref=v3.13.2` lines 1246-1277. Issue #2359 title: "Preserve the original encrypted file if `updatekeys` or `rotate --in-place` fails to save", OPEN. Fix PR #2362 OPEN, not merged (`gh issue view 2359`, `gh pr view 2362`, 2026-12-05) |
| F16 | sops ≥3.10.0 can encrypt from stdin, so the PQ floor (3.12.1) covers the pipe form | VERIFIED CHANGELOG@v3.13.2 line 476 "Allow to encrypt and decrypt from `stdin`…" under `## 3.10.0` |

### Sandbox measurements (all **measured**; commands in the scripts named)

`bash /tmp/rekeyjudge-scripts.icHZPF/t.sh /tmp/rekeyjudge.gH0dmP`. Fixtures: 3-secret dotenv store
encrypted to `x1,x2` (normal), `x1` only (recovery.pub absent at init), and `x1,x2,x3` (an extra classic
recipient). Target: hybrid `p1,p2`. Plaintext digest D0 = `a24b6132962d9783`.

| Case | (x) `sops rotate --add-age p1,p2 --rm-age x1,x2 > staged` | (y) decrypt → 0600 temp → `sops -e --age p1,p2` → `mv` |
|---|---|---|
| store x1,x2 | rc=0, total=2 pq=2, fresh data key, plaintext = D0 | rc=0, total=2 pq=2, fresh data key, plaintext = D0 |
| store x1 only | rc=0, total=2 pq=2 (absent `--rm-age x2` ignored) | rc=0, total=2 pq=2 |
| store x1,x2,x3 | **rc=0, total=3 pq=2 → MIXED. `x3.key` alone decrypts it (plaintext = D0)** | rc=0, total=2 pq=2. `x3.key` fails (empty digest) |
| old key `x1` on migrated file | rc=128 (fails, as it should) | rc=128 |
| plaintext files created in the dir | none (only the staged output) | one 0600 temp (`stat` → 600), removed after |
| rotate with no usable identity | rc=128. Live store unchanged (total=2 pq=0). Staged target truncated to 0 bytes by the shell redirect, which is harmless in staging | n/a |

`bash /tmp/rekeyjudge-scripts.icHZPF/t2.sh /tmp/rekeyjudge.gH0dmP` covers (y) **without** a temp file:

| Form | Result |
|---|---|
| `sops -d … store \| sops --config /dev/null encrypt --input-type dotenv --output-type dotenv --filename-override secrets.env --age p1,p2` | rc=0, total=2 pq=2, plaintext = D0, no file other than the output |
| same, without `--filename-override` | rc=8 "must specify --filename-override when reading from stdin" |
| legacy `sops -e … ` with no file argument | rc=100 "no file specified" |
| `sops -e … /dev/stdin` | rc=0, total=2 pq=2, plaintext = D0 |
| pipe form run from a cwd holding a non-matching `.sops.yaml`, **with** `--config /dev/null` | rc=0, 2/2 PQ |
| same, **without** `--config` | rc=1 "error loading config: no matching creation rules found" (`store_add` has this latent bug today) |

Also measured: `age-keygen -pq=false` on age v1.3.1 → rc=0, `AGE-SECRET-KEY-1` identity, `age1…` recipient.
That is the explicit classical fixture the rekey tests need once `tests/test_helper.bash:36-39` moves
to `-pq`.

## 2. Home: option comparison

| Criterion | (i) `rekey` | (ii) `setup --rekey` | (iii) `rotate` |
|---|---|---|---|
| Surface-area cost (estimated by reading the files) | +1 word `help.sh:12`; ~12 spec rows; 1 dispatcher case (bin/ unreadable, see §7); `help.bats:52-53` 11→12; new `cmd/rekey.sh`; move `_two_key_model`/`_recovery_handoff` to `lib/`; README/AGENTS.md/llms.txt rows | Lowest: a flag in `setup.sh:525-557`, synopsis/desc rewrite `help.sh:33,35`. No count change | Everything (i) needs, **plus** un-reserving: dispatcher `_reserved` arm, `help.sh:243,296`, `dispatcher.bats:32-36`, `README.md:327`, `AGENTS.md:109-110`. Strictly more than (i) |
| Semantic fit | Clear: a key operation with a name no other verb uses. Doubles as the event-driven key rotation that `SECURITY.md:174` promises but never implemented | Bad. Breaks "never mints a second key" (F6), the one promise that makes `setup` agent-safe | Bad. "rotate" means rotating a secret value (F5). The rekey's closing step says "rotate these secrets at the provider" (research doc §5) |
| Misroute harm | Low | High: an agent told "setup is safe to re-run" probes a setup flag | High: a user or agent rotating a leaked API key types `rotate` and gets a key ceremony that invalidates their saved recovery key |
| Attended/headless fit | Own policy: mutation refuses in an agent session or without a tty (exit 1, like `share`, `help.sh:128`). `rekey --check` is read-only and works headless | Conflicts with setup's auto-headless + auto-answer machinery (F7) | Same as (i) once built |
| Reuse | Needs `_recovery_handoff` moved to `lib/` (small) | Gets setup's functions for free | Same as (i) |
| Future-proofing | Leaves `rotate` free for the per-secret workflow the migration itself needs (refresh `rotate_by` on re-add, migration-design R9) | — | Uses up the natural home of per-secret rotation |

A hidden dispatcher verb (like `smoke`, `dispatcher.bats:50`) would avoid the count edit. It would also
hide the one fact an agent most needs from `help --json`: this command needs a human. Rejected.

## 3. Mechanism: option comparison

| Criterion | (x) `sops rotate --add-age/--rm-age > staged` | (y) store_add path (recommended: piped, explicit set) |
|---|---|---|
| Fresh data key | Yes (measured; migration-design F6/F7) | Yes (measured) |
| Plaintext on disk | None | As written in store_add: one 0600 temp (same as every `add`, F10). **Piped form: none** (measured, t2.sh) |
| Atomicity | Atomic when staged + `mv`. #2359 is `-i` only (F15). The `-i` trap remains one flag away for a future maintainer | Atomic: staged + `mv -f`, same filesystem |
| Recipient semantics | **Delta.** Absent `--rm-age` keys are silently ignored (F14). Unnamed classic recipients survive, giving a **mixed file at rc=0** (measured) | **Exact set.** Whatever the live file holds (classic, mixed, partially migrated), the output is the staged pair (measured) |
| Resume after a crash | Fragile. If the run died after the public-key swap, `--rm-age $(cat age.pub)` names the new PQ keys, not the file's classic ones, so the output is mixed. The fix is parsing old recipients from 1959-char metadata lines (INFERRED from F14 + the measured mixed case) | Safe from any state: the input recipients do not matter |
| Rollback | `rotate --add-age classic --rm-age pq`, with the same drift caveats | Same function, old recipient set. It re-encrypts the **current** plaintext, so secrets added after the rekey survive. Restoring the pre-snapshot ciphertext would drop them (INFERRED from `store.sh:101-109` append semantics) |
| Code surface | A second sops subcommand in the codebase | One write path shared by `add`, `rekey`, `rekey --rollback` (F11) |
| Failure modes | Partial output only in staging (measured rc=128 case) | Pipe form: a decrypt that dies mid-stream can feed a truncated plaintext. Needs `set -o pipefail` **and** a mandatory digest check (staged plaintext digest = live digest) before the swap. The design needs that check anyway |

Both mechanisms need `--config /dev/null` (measured) and the "total = PQ count = 2" check. (y) never
trips that check in normal operation. (x) trips it on drift and then needs (y) as the fallback.

## 4. Recommended `rekey` shape (where it touches the weighing criteria)

1. **Preflight (read-only; this is also all `rekey --check` does).** sops ≥3.12.1, age ≥1.3.0. Store
   decrypts. No pending `$cfg/recovery.key` (finish that handoff with `setup` first). Store not already
   2/2 `age1pq1` (if it is: exit 0, no-op). Not in an agent session and a tty is present; otherwise
   exit 1 naming the human command.
2. **Stage** in `$cfg/.rekey` (0700). Snapshot `secrets.env .sops.yaml age.pub recovery.pub age.key`
   for audit and rollback. Mint `age-keygen -pq` primary and recovery there. A re-run reuses staged
   keys and never re-mints, so a recovery key the human already saved is not orphaned.
3. **Stage the store with (y) over a pipe:** decrypt with the live pooled identities, pipe into
   `sops --config /dev/null encrypt --filename-override secrets.env --age "<P>,<R>" > .rekey/secrets.env`.
   Record `L0 = sha256(live secrets.env)`. Verify: total = PQ = 2. Primary-only digest = D0.
   **Recovery-only digest = D0** (the real restore drill, run while the key is still on disk). Old
   primary fails. Write `.rekey/.sops.yaml` from the same recipient string.
4. **Human gate: re-save the recovery key.** Call `_recovery_handoff` (moved to lib, text configurable)
   on `.rekey/recovery.key`. The human gets the new 77-char `AGE-SECRET-KEY-PQ-1…` line on the
   clipboard, the clipboard is scrubbed, and they paste it back from where they saved it. 77 chars
   sits well under the 1024-byte canonical-tty cap (research doc §4.5). The prompt also says: **relabel
   the old entry** "legacy X25519 — opens backups made before <date>", do not delete it. Gate on
   `[ ! -e .rekey/recovery.key ]` (F8). Declined or unproven: exit 1, live state untouched, staging
   kept for resume.
5. **Compare-and-swap.** If `sha256(live) ≠ L0`, an `add` happened during the gate (F12): redo step 3
   (about 40 ms) with primary-only verification. Then swap with `mv -f`, in this order: old `age.key` →
   `age.key.legacy` (a separate file, never a second identity in `age.key`) → new `age.key` → `age.pub`,
   `recovery.pub` → `.sops.yaml` → `secrets.env`. **Public keys before store**, or a crash plus an `add`
   would re-encrypt to classic (`store.sh:26-33`).
6. **Keychain.** Call `kc_populate_stdin`, then check that the Keychain value piped through
   `age-keygen -y` matches `age.pub` (F9).
7. **Report.** If a backup is configured: say that history is X25519-wrapped. List, by name, any
   secrets with `shared_with` rows. Push only after step 4, which has already happened.

**Crash safety with two custody sinks** (`0600` file plus the `agent-age-key` Keychain item). This rests
on sops pooling `SOPS_AGE_KEY_CMD` (Keychain-first selector) with `SOPS_AGE_KEY_FILE` (`store.sh:13-23`;
migration-design F8, measured: pooled decrypt works in every window, KEY_CMD alone fails in one).
- After the key-file swap: Keychain holds the old key, which matches the classic store. Pooled reads
  work.
- After the public-key swap: an `add` finishes the migration itself, with no downgrade.
- After the store swap but before step 6: the file holds the new key, which matches the PQ store.
  Pooled reads work. `receive` (Keychain-only, `receive.sh:149`) cannot open blobs sent to the new
  public key until step 6. That is availability only.

This ordering holds for both mechanisms. Only (y)'s exact-set output makes a resume from any of these
windows safe without parsing old recipients.

CORRECTED (2026-12-06, independent review, `docs/research/post-quantum-review-2026-12-06.md`): the first
bullet holds only while the Keychain holds the old key. Under file custody, or with a locked Keychain, both
sources yield the new key after the key-file swap, so ordinary reads fail until a rekey re-run finishes
the swap; the shipped re-run could not do that either, because its preflight decrypted through the same
sources. The re-run now decrypts with whichever key file (live, staged, previous) opens the store.
Ordinary reads in that window are left failing closed: putting the previous key into the
`SOPS_AGE_KEY_CMD` output would hand sops 3.10/3.11 a hybrid identity line, which stops them reading any
store. And "an `add` finishes the migration" held only because `add` read the recipient files before
taking the store lock: an `add` that waited on the swap could commit to the retired pair. It now reads
them under the lock.

**Attended versus headless.** Keep the swap attended-only. Headless setup can keep `recovery.key` on disk
because no saved key exists yet. A rekey **silently invalidates a key a human already saved**: their
saved key keeps opening the old backups but stops opening anything new. Research doc §6 lists that as a
don't. `backup` has no guard against pushing a store whose recovery key is unproven (F13). Headless gets
`rekey --check` (exit 0, prints the key class) and the doctor `attn` row.

**Rollback.** `rekey --rollback` works during the grace period, while `.rekey/pre` and `age.key.legacy`
still exist. It re-encrypts the current plaintext to the legacy recipient set with the same (y)
function, restores the legacy key file and public keys, then runs `kc_populate_stdin` and the Keychain
match check. The human's relabelled old recovery entry becomes authoritative again; no new save is
needed. `rekey --finish` ends the grace period by deleting `.rekey` and `age.key.legacy`, after which
rollback is refused.

CORRECTED (2026-12-06): "the human's relabelled old recovery entry becomes authoritative again" is true
for the live store, but a `backup` pushed during the grace period is wrapped to the post-quantum pair, and
rollback deletes that pair's primary; the post-quantum recovery entry must then be kept, not deleted.
Rollback and `--finish` also delete a key only after proving, under the store lock, that `age.key` alone
opens the live store (and, for `--finish`, that the Keychain item matches), and the rollback takes the old
recovery recipient from the pre-rekey ciphertext rather than the `recovery.pub` sidecar.

## 5. The two strongest objections to this pick

**Objection 1 (home): "A permanent twelfth verb for a one-time migration is bloat. `rotate` was reserved
for exactly this, and SECURITY.md promises key rotation. Or put it on `setup`, which already owns keys
through `--keychain` and `--restore`."**
Answer:
- It is not one-time. `rekey` is the event-driven key rotation (PQ now; suspected compromise or machine
  retirement later) that replaces the unimplemented 180-day promise at `SECURITY.md:174-175`.
- The reservation never defined `rotate` (F4), and since then the codebase has used "rotate" only for
  secret values, including in the agent rule installed on every harness (F5). Taking the name makes the
  worst misroute cheap: "rotate my leaked token" becomes a key ceremony that invalidates a saved
  recovery key.
- `setup` is the one verb the docs tell agents is safe to re-run (F6). It auto-selects headless and
  auto-answers prompts in agent sessions (F7), which is the opposite of what a rekey needs.
- The extra cost of (i) over (ii) is about three sites: `AGSEC_VERBS`, one dispatcher case and
  `help.bats:52` (estimated by reading).

**Objection 2 (mechanism): "`sops rotate` does it in one call with no plaintext on disk (migration-design
F7), and #2359 only affects `-i`, so staged output plus `mv` is just as atomic. (y) writes the whole
store's plaintext to a file."**
Answer:
- The atomicity point is right; this report corrects the research doc on it (F15).
- The plaintext point is neutralized: (y) can pipe decrypt into `sops encrypt --filename-override`
  with no temp file (measured: rc=0, 2/2 PQ, digest = D0).
- What remains is the difference that matters. `rotate` applies a delta, ignores absent keys (F14) and
  outputs a **mixed, X25519-weak file with exit 0** whenever the file holds a recipient the caller did
  not name (measured: total=3 pq=2, stray key decrypts). That includes a resume after a crash between
  the public-key swap and the store swap.
- (y) sets the exact recipient set. It reuses the one tested write path, and the same function is the
  rollback.
- If the pipe is rejected, the temp form adds no exposure that every `add` does not already have
  (F10), and it still beats (x) on recipient semantics. Conviction drops to about 65%.

## 6. Minimal acceptance tests (bats)

Seams that already exist: `tests/mocks/security` (Keychain), a capturing `pbcopy` shim
(`tests/onboarding.bats:114-117`), `AGSEC_CONFIRM_SRC` + `AGSEC_TEST_CONFIRM` on a synthetic home
(`lib/common.sh:132-153`), `CLAUDECODE=1` for an agent session (`lib/common.sh:158-165`), and PATH shims
for `sops`/`mv` (fault and crash injection). Fixture: a classical store minted with
`age-keygen -pq=false`. Never use bare `age-keygen`: its key type depends on the age version.

1. **Help surface.** `rekey --help` exits 0, prints Usage, and leaves the store's bytes unchanged.
   `help --json` has 12 commands including `rekey` (update `help.bats:52-53`). `rotate` still exits 2
   with "v0.2" (`dispatcher.bats:32` unchanged).
2. **Headless refusal.** With `CLAUDECODE=1`, or no tty, a mutating `rekey` exits 1 and names the human
   command. A sha256 manifest of every file under the config dir is identical before and after; no
   `.rekey` directory is created. `rekey --check` exits 0 and reports `classical (2/2)`.
3. **Happy path.** Store, `.sops.yaml`, `age.pub` and `recovery.pub` are all `age1pq1`. Recipient count
   = PQ count = 2. `age.key` has exactly one `^AGE-SECRET-KEY-PQ-1` line. The plaintext digest is
   unchanged. A pre-copied old `age.key` fails to decrypt the new store. The captured recovery line
   alone (`env -u SOPS_AGE_KEY_CMD SOPS_AGE_KEY_FILE=<it>`) decrypts it.
4. **Keychain mirror.** The mock Keychain value, through `age-keygen -y`, equals `age.pub`.
5. **Recovery gate.** A wrong paste and a declined save each exit non-zero with live files
   byte-identical. Re-running with the right paste completes **without minting a new key**: the
   recovery public key is the same as in the first attempt.
6. **Exact recipient set.** A fixture with a stray third classic recipient (`sops -e --age x1,x2,x3`)
   ends with exactly 2 PQ recipients, and the stray key fails on the result.
7. **Fail-closed encrypt.** A `sops` shim fails on `encrypt`. Exit non-zero, live store byte-identical,
   and no file under the config dir contains a sentinel secret value (`grep -rF`).
8. **Crash windows.** Stop after the key-file swap, then after the public-key swap (crash hook on
   synthetic home only, or `mv` shim). After each: `run -- printenv NAME` still injects; `add NEW`
   leaves the store all-PQ or all-classic, never mixed or downgraded; re-running `rekey` finishes.
9. **Concurrent add.** An `add` made while the gate is open (via the confirm seam) is still present
   after the swap (compare-and-swap, F12).
10. **Idempotent no-op.** On an already-hybrid store, `rekey` exits 0 and `age.key` bytes are unchanged.
11. **Preflight refusals.** A `sops --version` shim reporting 3.11.0 is refused. A pending
    `$cfg/recovery.key` is refused with a pointer to `setup`. Nothing changes in either case.
12. **After the rekey.** `age-keygen -y age.key | wc -l` = 1. `printf v | add X` succeeds when run
    from a cwd that holds a non-matching `.sops.yaml` (`--config /dev/null`).
13. **Rollback.** After rekey followed by `add POST`: `rekey --rollback` gives a store that is classical
    2/2. `POST` is still present. The Keychain mirror matches the restored `age.pub`. The old recovery
    key decrypts. After `rekey --finish`, rollback is refused.
14. **Names-only.** Combined stdout and stderr of the whole run contain no `AGE-SECRET-KEY-` and no
    sentinel value.
15. **setup after a rekey.** Re-running `setup` mints nothing (`age.key` bytes unchanged) and starts no
    recovery handoff.

## 7. Corrections to the research doc and limits of this pass

- Research doc §4.4, "`sops rotate` writes in place non-atomically (#2359); the `store_add` path is
  atomic": true only for `-i`. The staged form is atomic (F15). The real argument against `rotate` is
  delta semantics (F14, measured mixed output).
- Research doc §5 "Do next" order puts the recovery handoff after the live re-encrypt and Keychain.
  Move the gate before any live change (step 4 above, as migration-design §3 does). Add the
  compare-and-swap against concurrent `add` (F12), which neither document covers.
- Migration-design §6 prefers `sops rotate` because it needs "no plaintext temp". The pipe form removes
  that difference (measured).
- Limits:
  - The current `bin/agent-secrets` is in a permission-denied directory and was **not read**. The
    dispatcher-cost estimate uses the scaffold version, which I saw incidentally in `git show cdd7410`
    (2026-07-09; one `case` arm per verb), and hostile-review's citation `bin/agent-secrets:100`.
  - The bats suites were not run. age 1.4.0 was not run.
  - The lost-update race (F12) is inferred from code, not reproduced.
