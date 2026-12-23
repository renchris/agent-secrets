# Key store lifecycle test pass, 2026-12-22

One store followed through setup, add, run, list, rekey, share, receive, backup, restore on a clean second
machine, rekey again and uninstall. Tested on `25644de`. No product code was changed.

**Result: 18 new passing tests, 13 bugs found.** Each bug has a skipped test named `LC-nn`. No test lost or
changed a stored secret through rekey, share, restore, parallel adds or a killed add. The bugs are in the
edges: an interrupted setup, two machines sharing one backup, and uninstall.

> **For the maintainer:** this repository is public, and `docs/plans/IMPROVEMENT_LEDGER.md` keeps unfixed
> *security* findings private. This report and its skipped tests were asked for on the branch, so they are
> here. LC-07 (a private key left on disk after a purge) is the one closest to that rule. Decide whether to
> hold it back before the branch lands on `main`. The ledger was not edited.

## What the repo has for this flow

| Step | What it does |
|---|---|
| Setup | Makes a primary and a recovery key (post-quantum); the store is encrypted to both |
| Add, run, list | Single-line values, whole store injected into one child process, names only in output |
| Share, receive | One secret, encrypted once to one person's key, pasted as text |
| Backup | Copies the encrypted store to one private GitHub repo; git history keeps the old copies |
| Restore | Copy `secrets.env` into place by hand, then `setup --restore` with a saved key |
| Rekey | Classical to post-quantum only, with `--rollback` and `--finish` |
| Uninstall | Undoes recorded changes; asks whether to keep or purge the store |

Behaviors in the brief that do not exist here:

- **Removing a colleague:** colleagues never have access to the store, so there is no one to remove. The test checks instead that they never gain access.
- **Rekeying a post-quantum store:** it is a no-op, so a lost Mac's key cannot be removed from such a store. Restore's warning only offers `rekey` for classical stores.
- **Multi-line values:** refused by design, so newlines are only tested as refusals.
- **Syncing two machines:** there is none, only the shared backup repo (see LC-04).

## Results

Test files: **L** = `tests/lifecycle.bats`, **F** = `tests/lifecycle_faults.bats`, **U** = `tests/lifecycle_uninstall.bats`.

### Behaviors that hold

| Behavior | Test | Result |
|---|---|---|
| Quotes, unicode, leading dashes, spaces, backslashes, 7 KB values reach the child unchanged after add, rekey, backup, restore and a second rekey | L "awkward values reach the child…" | pass |
| Rekey, rollback, rekey keeps every value; retired keys open nothing | L "rekey, rollback, rekey again…" | pass |
| Values survive share and receive between two machines | L "awkward values survive share…" | pass |
| A colleague opens only what they were sent, before and after rotation and rekey | L "a colleague who was sent one secret…" | pass |
| Every pushed backup opens with a recovery key the user was told to keep | L "every backup ever pushed…" | pass |
| No value in output, process arguments, logs or leftover files | L "no value in any output…" | pass |
| Eight adds and a receive at once all land | F "eight adds and a receive…" | pass |
| Add killed at 7 points: old store or new store, next add works | F "an add killed at any step…" | pass |
| Receive killed while storing: the next receive completes | F "a receive killed…" | pass |
| Backup killed at its push claims nothing; the next one pushes | F "a backup killed at its push…" | pass |
| Uninstall killed halfway is finished by the next one | F "an uninstall killed halfway…" | pass |
| Full disk: add, receive, share, rekey and backup fail and change nothing | F "on a full disk…" | pass |
| Full disk: setup and restore fail, and a re-run succeeds | F "a setup and a restore…" | pass |
| Read-only store folder: add and receive fail, `run` still works | F "a read-only store folder…" | pass (skips as root) |
| Uninstall, keep: the user's files stay, no broken wrapper, a new setup reads the store | U "keeping the store…" | pass |
| Uninstall, purge: keys and store gone, the backup still opens with the saved key | U "answering y on a terminal…" | pass |
| Upgrade from the v0.1.4 layout | U "a v0.1.4 layout…" | pass |
| Upgrade from a v0.1.3 store with a plaintext entry | U "a v0.1.3 store…" | pass |

### Bugs

Ordered by how much a user could lose. All 13 tests fail today and are skipped.

| Behavior | Test | Severity | Defect | File:line | Suggested fix |
|---|---|---|---|---|---|
| Killed command leaves a bad store | F LC-01 | high | Setup killed while making keys, then re-run, says "You're set up". Killed early, no recovery key is ever made. Killed later, it tells the user to save a recovery key that **opens nothing**. | `cmd/setup.sh:67-75`, `:119` | On resume with no store yet and an empty `recovery.pub`, make the recovery key if missing and derive `recovery.pub` from it |
| Old backup opens with no saved key | U LC-03 | high | Purging after headless setup deletes the never-saved recovery key and the primary. The pushed backup can then never be opened, and nothing says so. | `cmd/uninstall.sh:55`, `:75` | Before the purge question, warn if `recovery.key` is on disk or `backup-repo` is set |
| Secret lost between machines | L LC-04 | high | Mac B restores, adds a secret and backs up. Mac A's next backup replaces it, so the latest backup lacks B's secret, with no warning. It survives only in git history. | `cmd/backup.sh:119` | Compare names with the cloned `secrets.env`; refuse or warn, naming what would drop out |
| Old backup opens with no saved key | L LC-02 | medium | If `recovery.pub` is missing, the next add drops the recovery key from the store without a word. | `lib/store.sh:86` | Warn or refuse when the store has two recipients and `recovery.pub` is absent |
| Uninstall removes the user's things | U LC-08 | medium | Purge deletes every file in `~/.config/secrets`, including ones the user put there. The question mentions only the store and keys. | `cmd/uninstall.sh:75` | Delete only the tool's files, or list the others in the question |
| Uninstall removes the user's things | U LC-05 | medium | `apiKeyHelper` or `cleanupPeriodDays` values the user set after install are deleted. | `lib/manifest.sh:419` | Remove the key only if it still holds the value the tool wrote |
| Uninstall leaves things broken | U LC-06 | medium | A symlinked `settings.json` is replaced by a plain file. The linked file keeps an `apiKeyHelper` that no longer exists. | `lib/manifest.sh:417`, `:425` | Use `agsec_commit`, which writes through the link |
| Uninstall leaves a private key | U LC-07 | medium | With a symlinked `age.key`, purge deletes only the link and reports "store purged". | `cmd/uninstall.sh:75` | Delete the link's target too, or name it as left behind |
| Broken wrapper on PATH | U LC-09 | low | After setup from the installed copy and then from a checkout, uninstall restores links into the folder it then deletes. | `lib/manifest.sh:439`, `:328` | Do not back up or restore links into an agent-secrets folder |
| Value changed on the way in | L LC-10 | low | A NUL byte is dropped and the shortened value is reported as stored. | `lib/store.sh:276` | Refuse input containing NUL |
| Failure misreported | F LC-12 | low | With an unwritable `manifest.toml`, add stores the secret but exits 1 with a raw shell error. | `lib/store.sh:403` | Warn and exit 0, as the sharing row already does |
| Failure misreported | F LC-13 | low | In a read-only folder, add waits about 10 s, then blames another agent-secrets process. | `lib/store.sh:373`, `lib/common.sh:539` | Check that the folder is writable before taking the lock |
| Misleading message | L LC-11 | low | Add's multi-line refusal points to share/receive, which refuse multi-line values too. | `lib/store.sh:282` | Drop that sentence |

## How the tests were checked

- **Passing tests can fail.** Each of the 18 was run against a copy with its guard broken, and each failed. Two disk-full breaks first went unnoticed, so that test was tightened.
- **Bug tests fail for the right reason.** Unskipped, all 13 fail on today's code. Each passes in a scratch copy with a rough version of the suggested fix.
- **Real old releases.** `v0.1.3` and `v0.1.4` were also run from their tags by hand, then upgraded: add, setup, run and uninstall worked. The permanent tests rebuild those layouts, because CI does not fetch tags.
- **ShellCheck 0.11.0**, run the way CI does, is clean, and so is the telemetry gate. CI does not lint `tests/`; the new files have no warnings.

## Limits

- **Not run on macOS.** This ran on Linux with bash 5.2, bats 1.10, age 1.4.0 and sops 3.13.2, plus small stand-ins for `base64 -D` and a `git` outside `/usr/bin`. CI's macOS run is still needed.
- **The whole suite was not run.** Only the eight files nearest this flow were, before the new tests. Their failures there come from Linux differences (`script`, `date -v`, `sed -i`, locale, `git` path); product code is unchanged.
- **Disk full is simulated** with a file size limit, not a real full volume. The read-only tests skip as root; they were run as an ordinary user.
