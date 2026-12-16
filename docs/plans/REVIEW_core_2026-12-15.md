---
status: open
---

# Core review (crypto, storage, CLI) — 2026-12-15 @ `25644de`

Report-only. No code changed. One reviewer read the subsystem end to end and checked each claim
against the code at `25644de`; most claims were also run (see "How it was verified").

**This repository is public.** Following `IMPROVEMENT_LEDGER.md`, a finding that is security or privacy
in character and not yet fixed is not named here. **2 findings are held privately**; the detail went to
the maintainer in the review session, not into this file. Both touch how secrets are received or how
custody is checked. One of them is new evidence on plan item F9 (`cli-conventions.md` C2/C4).

## Result in one table

| Outcome | Count |
|---|---|
| Findings named below | 15 (3 medium, 12 low) |
| Findings held privately | 2 |
| Reproduced by running the code | 9 of the 15 named, both of the held |
| Confirmed by reading only | 5 |
| Plausible, needs a macOS check | 1 (F10) |
| Candidates dropped after a test refuted them | 5 (listed at the end) |
| Ledger rows re-raised | 0 |

Nothing found loses a stored secret or prints a value. The three medium findings are a silently
replaced backup, a store that can end up with no recovery key and no reminder, and an `add` that
exits 1 after it has stored the secret.

## Scope

Read in full: `bin/agent-secrets`, `bin/apiKeyHelper`, `bin/claude-agent`, `bin/cursor-agent`,
`lib/common.sh`, `lib/store.sh`, `lib/keychain.sh`, `lib/recovery.sh`, `lib/restore.sh`,
`lib/egress.sh`, `lib/egress-proxy.pl`, `lib/ui.sh`, `lib/wire.sh`, `lib/ladder.sh`, and every
`cmd/*.sh`. Read for reconciliation: `IMPROVEMENT_LEDGER.md` and the plan items it cites.

Not read line by line: `install.sh`, `lib/manifest.sh` (only the keychain and append paths),
`lib/deps.sh`, `lib/discovery.sh`, `lib/help.sh`, `lib/help_search.sh`, `scripts/`. Tests were
searched for coverage of each finding, not read in full.

## How it was verified

A Linux container, bash 5.2, sops 3.13.2 (the pinned version), age 1.3.1, the suite's mock
`security` on `PATH`, and a throwaway `AGENT_SECRETS_HOME`. Limits of that setup:

- Not macOS and not bash 3.2. Anything that depends on BSD userland or the real Keychain was read,
  not run. F10 is marked for that reason.
- `bats` is not installed here, so the suite was not run. No finding depends on a suite result.
- `rekey` and `setup --restore` were read, not driven through their crash points.

## Medium

### F4. `backup` from a second Mac silently replaces the first Mac's backup

`cmd/backup.sh:55-59`, `:117-120`, `:176-191`. Confirmed by reading.

With no `--repo`, the target is `<login>/agent-secrets-store` on every machine. Each Mac mints its
own keys, so two Macs hold two unrelated stores. `backup` on Mac B clones the repo and copies its
own `secrets.env`, `age.pub`, `recovery.pub` and `.sops.yaml` over Mac A's, then pushes. Nothing
compares the clone's existing recipients with the local ones before the copy.

Failure: Mac A dies. The user clones the backup and runs `setup --restore` with A's recovery key.
The key is not a recipient of HEAD, so the restore reports a wrong key. A's store is still in git
history, but nothing tells the user that. The only signal was a generic "backup history" line on
Mac B, printed after the push.

Fix sketch: before the copy loop, read the recipients of the clone's `secrets.env`. If they share
none with the local store and no local rekey record explains it (`.rekey/pre/age.pub`,
`age.key.legacy`, `former-primary.pub`), stop with exit 2 and name both choices: `--repo
<owner>/<other-name>`, or a flag that confirms the replacement. Consider a per-machine default
name.

### F5. A store can end up with no recovery key, and nothing says so afterwards

`cmd/setup.sh:107-119`, `:67-84`, `lib/store.sh:252`, `cmd/doctor.sh:136-175`. Reproduced.

The first run mints the primary key at `:107` and the recovery key at `:119`. If the run dies in
between (a signal, a failed second keygen), the next `setup` takes the "key already exists" branch.
That branch never mints a recovery key. `store_init` prints one `WARN recovery.pub absent` line and
encrypts to the primary alone. `doctor` has no row for a store with a single recipient.

Run: a home holding only `age.key` and `age.pub`, then `setup --headless`. The store had one
recipient, and `doctor` printed no line containing "recover".

Failure: the user believes the two-key model applies. The Mac dies and there is no offline key. A
`rekey --rollback` to a pre-rekey store without a recovery key lands in the same state and does say
so once, on screen.

Fix sketch: a `doctor` row (`attn`, core tier) when the store records exactly one recipient and no
rekey is in flight. In `_key_ceremony`'s existing-key branch, when `recovery.pub` is absent and the
store has one recipient, mint the recovery pair and re-encrypt, then run the normal handoff.

### F1. `add` exits 1 after storing when the manifest row cannot be written

`lib/store.sh:363`, `:402-403`. Reproduced with an immutable `manifest.toml`.

`_store_manifest_upsert` runs after the store commit and before the traps are cleared and the lock
released. Its append is the function's last command. Under the callers' `set -e` a failed append
ends the process there.

Observed: a raw bash error (`manifest.toml: Operation not permitted`), exit 1, no receipt, no NAME
on stdout, `.store.lock` left behind, and the secret present in `list`.

Failure: a caller reads exit 1 as "not stored". For `receive --yes-i-reviewed` the retry then hits
the name-collision refusal. The leftover lock is stolen by the next writer, so it costs nothing
more than the wrong exit code.

Fix sketch: clear the traps and release the lock first, then
`_store_manifest_upsert "$name" || agsec_warn "stored $name, but could not update manifest.toml"`.
Same shape as the sharing-row fix in ledger row Q4.

## Low

| # | Where | What and when it bites | Fix sketch | Verified |
|---|---|---|---|---|
| F2 | `lib/common.sh:488-496`, `:556`, `:561` | A stealer killed between `mkdir "$dir.steal"` and its `rmdir` leaves `.steal` forever. Every later steal returns 1, so a stale lock is never cleared and every writer waits 10 s and reports "another agent-secrets process is writing it". Applies to all four locks. `doctor` has no row for it. | Judge `.steal` like the lock: record the stealer's pid in it and remove it when that pid is dead, or ignore one older than a few seconds. Add a `doctor` row for a lock whose owner is dead. | Run: stale lock + `.steal` gave a 10.4 s failure; removing `.steal` fixed it |
| F3 | `lib/store.sh:336`, `:341`, `:352`, `:354`, `:356`, `:360`, `:362`; `cmd/rekey.sh:282-319` | These paths unlock and then die with the signal traps still armed. A signal in that window runs the trap, which unlocks again and can remove a lock another process just took. `a95188d` fixed this for one path (`:346`) only. | One abort helper per function: shred, `trap -`, unlock, die. Use it on every path. | Read |
| F6 | `lib/store.sh:276`; reached from `cmd/receive.sh:197` | bash `read` drops NUL bytes. `printf 'ab\0cd' \| add X` stores `abcd` and reports success. The multi-line and `\n` cases fail closed; this one does not. | Stage stdin to the 0600 temp first and refuse when it holds a NUL (`LC_ALL=C tr -dc '\000' \| wc -c`). | Run |
| F7 | `lib/store.sh:276-307` | `add` has no size limit, while `receive` caps ciphertext at 32 KB (`cmd/receive.sh:17`). A 300 KB value was stored, and every `run` then failed with "argument list too long", for all secrets. | Cap a value in `store_add` (64 KB is generous for an env var). A `doctor` row when the total size nears `getconf ARG_MAX`. | Run on Linux; the macOS threshold was not measured |
| F8 | `bin/agent-secrets:127-159` | No verb removes a secret. A mistyped NAME, a value added under the wrong name, or an unwanted `receive` stays in the store and is injected by every `run`. The only way out is hand-editing with `sops`, which leaves the `manifest.toml` row behind. No plan or doc mentions a remove verb. | `agent-secrets rm <NAME>`: same lock, decrypt, filter, count check and commit as `store_add`, plus the manifest row. Refuse the canary. | Read; help and docs searched |
| F9 | `lib/store.sh:272`, `cmd/add.sh:24-26` | A NAME starting with `sops_` passes the grammar and then fails in sops with a nine-line banner that suggests `sops edit`, followed by "sops encrypt failed", exit 1. The store is unchanged. | Reject `sops_*` in the name grammar (add, receive, `share --rename`, `--import-env`) with a usage error. | Run |
| F10 | `lib/keychain.sh:28`; `cmd/rekey.sh:339-357`, `:599`; `tests/mocks/security` | The item is written with `-U -a "${USER:-agent}"`. `-U` updates only the item with that account. If `USER` differs between two runs (unset in one harness, set in a terminal), a second item is added and `find-generic-password -s` keeps returning the older one. `rekey` would then report "the Keychain still holds the previous key" on every retry and `--finish` would refuse. The mock ignores `-a` and returns the newest item, so the suite cannot see this. | Use `id -un`, not `$USER`. Or delete by service (the loop `lib/manifest.sh:265` already has) before adding. Make the mock key on account and return the first match. | Plausible; needs a run against a real Keychain |
| F11 | `cmd/smoke.sh:35`, `lib/keychain.sh:64-67` | Smoke check (1) "keychain read" calls `kc_read`, which falls back to `cat age.key`. It passes whenever the key file exists, so the weekly job cannot notice a lost or unreadable Keychain item. | Test the Keychain alone (`kc_status` = primary, or the public-half comparison `doctor` uses) and report file custody as `attn`. | Read |
| F12 | `lib/store.sh:474-475`, `:459`, `:403` | `store_manifest_purge_sharing` runs `grep -v … >tmp \|\| true` and then `mv`. A grep error (exit 2) leaves an empty temp, which replaces the manifest. `backup` handles the same filter correctly. Separately, manifest rewrites use `mv`, so a symlinked `manifest.toml` becomes a regular file, unlike the store, which goes through `agsec_commit`. | Accept only grep exit 0 or 1. Route the rewrites through `agsec_commit`. | Read |
| F13 | `lib/egress.sh:50`, `:110`; `lib/egress-proxy.pl:74-91`, `:167-174` | (a) The proxy is reaped by an EXIT trap only. If the `run` shell is killed with SIGKILL the proxy keeps listening on loopback forever. (b) `relay` closes both sockets when either side reaches EOF, so a client that half-closes after sending its request gets a truncated response. | (a) In the accept loop, `select` with a timeout and exit when `getppid() == 1`. (b) On EOF from one side, `shutdown($other, 1)` and keep relaying the other direction. | Read |
| F14 | `lib/egress.sh:87` | `command -v "$1"` also succeeds for a shell keyword and for any function `agent-secrets` itself defines. `run -- if` and `run -- agsec_home` exit 127 with a raw `/bin/sh` error, not the documented exit 2. | `type -P "$1"`, or accept a path containing `/` that is executable. | Run |
| F15 | `cmd/rekey.sh:445-453`, `lib/recovery.sh:99` | The verified handoff deletes the staged `recovery.key`. `rekey` writes the `recovery.saved` marker only after the handoff returns. A death in between leaves "gone but never proven saved", and the message tells the user to start over and save a second new key. Nothing live has changed at that point. | Write the marker from inside the verified branch before the `rm`, for example through an optional callback argument to `_recovery_handoff`. | Read |

## Design debt worth a decision

- **Remove verb (F8).** The store can only grow. This also raises the cost of F7 and of anything
  stored under a name that should not be injected.
- **Multi-machine backup (F4).** The backup has no notion of which machine a copy belongs to.
- **Two manifest writers.** `store.sh` appends with `>>` and rewrites with `mv`; everything else
  that matters goes through `agsec_commit`. One helper would also remove F12.
- **Abort paths written out by hand.** `store_add` has eight copies of "shred, unlock, die" and
  `_rk_swap` has nine of "unlock, die". F3 and the fixes `a9b9dde` and `a95188d` are all this one
  pattern drifting. A helper removes the class.

Known and not re-raised: PQ-to-PQ rekey is an open ruling (`post-quantum-keys-plan.md:201`); reserved
names are plan item F9; start-failure of the egress proxy is documented fail-open
(`SECURITY.md:130`); ledger rows R1-R46.

## Missing tests

Each of these has no case in `tests/` (searched by keyword):

1. A stale `.store.lock.steal` beside a stale lock (F2). `install_writes.bats` checks only that the
   installer leaves none.
2. A manifest that cannot be written during `add` and `receive` (F1): exit code, receipt, lock.
3. A value containing NUL (F6) and an oversized value followed by `run` (F7).
4. A NAME starting with `sops_` (F9).
5. A store with one recipient: the `setup` re-run and the `doctor` output (F5).
6. `backup` into a repo that already holds a store with unrelated recipients (F4).
7. The Keychain mock keyed by account, returning the first match as `security` does (F10).
8. A signal delivered between unlock and exit on a failing `add` (F3).
9. CI runs macOS 15 with the system bash only (`.github/workflows/ci.yml:14-29`). A second leg
   with Homebrew bash 5 would cover the 3.2 versus 5.x differences the source comments call out
   (`agsec_js`, `_store_shquote`, here-strings).

## Dropped after testing

- A `sops_`-prefixed NAME corrupting the store: sops refuses to encrypt it, the store is unchanged
  (this became F9, a message problem only).
- Values changed by the dotenv round trip (leading and trailing spaces, quotes, backslashes, `#`,
  `=`, tabs, invalid UTF-8, an interior CR): byte-identical through encrypt, decrypt, `--extract`
  and `exec-env` on sops 3.13.2.
- A stale or garbage Keychain value breaking decrypt while the key file is good: sops pools the key
  sources; decrypt succeeded with a wrong key, with garbage and with empty output from the selector.
- Lost updates under concurrent `add`: 12 parallel adds all landed.
- `run` losing the child's exit code behind the egress proxy (a second `wait` on a reaped pid):
  returned the real code on bash 5.2. Not run on 3.2.

## Suggested order

1. F1 and F3 together (one abort helper, manifest upsert after unlock).
2. F5's `doctor` row, then the mint-on-resume.
3. F4's pre-copy recipient check.
4. F2, F6, F7, F9 (small, each with its test).
5. F10 after a check on a real Keychain.
6. Decide F8.
