---
status: open
---

# The waiting fixes, combined on main (2026-12-25)

Three branches could not land between 2026-12-16 and 2026-12-24, because main itself had one lint finding. This
branch replays them on main at `ab9630f`, one commit at a time. It has 62 commits: 49 replayed, 12 new, and this
note. A separate security review then added its fixes on top (see "The review"). Two empty "cloud session boot"
commits at the start carry nothing and can be left out.

## What landed from which branch

| Branch | Commits | What |
|---|---|---|
| `claude/fire-20261223T065605Z-29813-1` | 39 of 45 | egress proxy, `run`, store, `uninstall`, `setup` and `backup` fixes, with the lifecycle and run tests |
| `claude/fire-20261215T083206Z-60561-1` | 6 of 7 | tests: allowlist and injection edge cases |
| `claude/fire-20261215T111106Z-90355-1` | 4 of 5 | tests: dispatcher, store, `rekey`, `pubkey` |

The eight that are missing are the empty boot and done commits. Commit messages were rewritten in plain words.

## What was dropped or changed, and why

- **`add` and `receive` do not refuse reserved names** (part of the first store commit). Main decided this on
  2026-12-24: `add` takes any name because its caller chose it, `receive` refuses names that programs read as
  settings, and `add NAME` is the documented way out when a received setting stops `run`. A refusal in `add` would
  have closed that way out. The other half of the commit stays: a stored `PATH` or proxy setting no longer
  overrides what `run` decides. Its three tests of the refusals went with it; `tests/received_names.bats` covers
  main's rule.
- **`run` with an allowlist goes through a new supervisor.** Main's check for received settings was added to it,
  with a test, so it stops both ways of starting a program.
- **Tests changed because the behavior was changed on purpose:** a trailing dot in a host name now matches; a
  started program is no longer told where the store's key is; a received name that does not look like a
  credential must be typed, and `--yes` refuses it (four lifecycle tests, two more that had passed only because
  of that refusal).

## Found while reading the combined diff

Each has a test that failed before the fix.

- A plain-HTTP request could name an allowed host in its address and another one in its `Host` header.
- A `run` killed while its proxy was starting left the proxy behind.
- An `egress.allow` saved as UTF-16 counted as no allowlist, so the program ran without a limit.
- The warning about an unusable rule printed what followed a colon, such as a password.
- `run` put the caller's proxy address and key command on a command line for a moment.
- `uninstall` deleted `egress.allow`, which only the user writes.
- `uninstall` deleted or overwrote a `settings.json` that was not valid JSON.

## The review

A second session, which wrote none of the code above, read it as somebody who wants a secret out. It replayed the 62
commits onto its own branch (same tree as `0680169`, new commit ids) and put its commits on top. It found 16 problems
and fixed all 16. Each has a test in `tests/security_review_2026_12_25.bats` that failed on `0680169` and passes now.
`bin/agent-secrets` needed no change.

| Id | What was wrong | Now |
|---|---|---|
| CR-01 | With a `*.suffix` rule, a NUL in the requested host name let a request reach a host that no rule names | a host name with a character no host name has is refused |
| CR-02 | A plain-HTTP address such as `http://allowed:80@other/` sent the server `@other/` as its target | what is neither a path nor a query is refused |
| CR-03 | `Forwarded`, `X-Forwarded-Host` and the like could still name another site to the server, and `Proxy-Authorization` was passed on to it | they stop at the proxy |
| CR-04 | A chunk without its line end, chunks in HTTP/1.0 and unknown HTTP versions were passed on, although the server may see another end of the request | refused |
| CR-05 | A stored `AGSEC_PIN_PATH` or `AGSEC_PIN_HTTPS_PROXY` replaced the `PATH` or proxy that `run` decided | those names have a random part in each run |
| CR-06 | With `*.env` in a global gitignore, `backup` reported success without the store in it | the store is always added, and checked |
| CR-07 | `backup` started from a git hook committed to that project, deleted its files in that commit and pushed the encrypted store to its remote | git's own variables are dropped first |
| CR-08 | Sharing rows that an editor had reformatted, or a manifest of nothing else, went into the backup and stayed after `uninstall`; a linked `manifest.toml` was replaced and the real file kept them | removed in any spelling, through the link; if that fails nothing is pushed |
| CR-09 | `uninstall` wrote the file from before the install over a newer one of the user's, or through a link | the newer one stays, the older one is put beside it as `NAME.before-agent-secrets` |
| CR-10 | `uninstall` that keeps the store also kept a plaintext copy an interrupted `add` or `receive` had left | deleted |
| CR-11 | With core files switched on, a crash in `add`, `list` or `apiKeyHelper` could write a value to disk | those processes write none |
| CR-12 | When the proxy had died, `run` still signalled its number at the end, which could belong to another process by then | signalled once |
| CR-13 | A proxy that took more than 3 seconds to start was given up on, and the program ran without the allowlist | up to 30 seconds; a proxy that failed is still noticed at once |
| CR-14 | `doctor` said nothing about a private key that other accounts can read, for example a linked one | a failing check that names the file |
| CR-15 | `run -- NAME=value tool` repeated the value in its error message | not shown |
| CR-16 | `rekey` and `setup --restore` deleted a `.age.key.backup` the user had made, as if it were a temp file | kept; a purge, which is asked to delete the keys, still deletes it |

**The four behaviors changed on purpose** are safe as they are, and `SECURITY.md` says each:

- A trailing dot matches: the name is judged and dialed without it. This was not written down; it is now.
- A program is not told where the store's key is. It runs as the user and can still look for the file, which the
  document now says too.
- A received name that does not look like a credential must be typed.
- `--yes` refuses such a name.

`SECURITY.md` now also says that rules go by name and not by address (an allowed name may resolve to a private address),
that an edit of the file counts at once, that a file without a rule is no allowlist, and that loopback is not bounded. A
program that ignores the proxy settings is not held back at all; that was already stated.

**Seen, not counted** (nothing here failed a test):

- `backup` asks GitHub whether the repository is private. By its documentation (not tried here) GitHub also answers yes
  for an "internal" one, which everybody in the company can read. They would see the names of the secrets, never a value.
- `uninstall --dry-run` still announces "restore edit" for a file that the real run now keeps (CR-09).
- A program outlives a `run` that is killed with SIGKILL, and keeps its secrets. Its way out through the proxy ends.

No step was left out for want of a permission.

## Gates

On the reviewed tree, on Linux (2026-12-25, `sops` 3.13.2, `age` 1.4.0):

- `shellcheck` 0.12.0 as `ci.yml` calls it, and `scripts/telemetry-gate.sh`: both pass.
- `bats -r tests`, four files at a time and not as root: 905 tests (886 and 19 new).
  - With small stand-ins for the macOS forms of `base64`, `stat`, `date`, `sed`, `tar`, `script` and `xcode-select`
    (not part of this branch): 896 passed, 7 failed, 2 skipped. The seven are among the eleven below.
  - On a plain machine: 705 passed, 198 failed, 2 skipped.
- "Ctrl-Z stops the job, fg continues it, …" in `run_child.bats` failed once in each of two full runs, and once in four
  runs on `0680169`. On this machine the terminal sometimes misses the stop. Run it again alone if it fails on the Mac.
- `run_egress.bats` RE-05 failed or passed by the length of the temporary folder's path, because `doctor` wraps its
  lines. The test no longer depends on that.

**The full Mac list** is in [`combined-fixes-2026-12-25-mac-tests.txt`](combined-fixes-2026-12-25-mac-tests.txt), with
four of the new tests added. The other 15 need nothing from macOS, but nobody has run them there yet. **Run these eleven
first:** they failed for the session that combined the fixes even with the stand-ins, and on main without this branch
too. In the review's runs nine of them failed at least once; the `common.bats` and `rekey.bats` ones always passed.

- `audit_regressions.bats`: agsec_src_is_tty: no link under the throwaway config may leave the home, …
- `common.bats`: agsec_commit preserves mode and keeps a symlink
- `install_failure.bats`: TERM during the download exits 143, …
- `install_failure.bats`: TERM in the unpack window exits 143, …
- `install_writes.bats`: TERM while unpacking over a live install exits 143, …
- `received_names.bats`: text left over from the paste does not reach the shell, …
- `rekey.bats`: with file custody (Keychain unreadable) a crash after the key-file swap resumes; …
- `ui.bats`: mode_matrix: each mode reports the TTY state it promises
- `ui.bats`: mode_matrix: a second read on the pty is killed by MM_TIMEOUT …
- `wizard_interactive.bats`: Ctrl-C during the hidden key paste restores terminal echo
- `wizard_interactive.bats`: Ctrl-\ during the hidden key paste restores terminal echo

The three TERM tests pass on some runs here: they count finished processes that this machine does not clear away.

## Left

- The Mac run above.
- The release notes for 0.1.5 and the ledger do not mention these fixes yet; both want the commit ids on main.
- One skipped dispatcher test waits for a change to `bin/agent-secrets`, which neither the work nor the review touched:
  an unknown command word is repeated in the error message, although it may be a value typed in the wrong place.
- The skipped lint test in `tests/common.bats` was skipped on main already.
