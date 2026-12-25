---
status: open
---

# The waiting fixes, combined on main (2026-12-25)

Three branches could not land between 2026-12-16 and 2026-12-24, because main itself had one lint finding. This
branch replays them on main at `ab9630f`, one commit at a time. It has 62 commits: 49 replayed, 12 new, and this
note. An empty "cloud session boot" commit at its start carries nothing and can be left out.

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

## Gates

On the final tree, on Linux:

- `shellcheck` 0.12 as `ci.yml` calls it, and `scripts/telemetry-gate.sh`: both pass.
- `bats -r tests`, several tests at a time and not as root: 886 tests. A plain Linux machine passes 689, fails 195
  and skips 2, because the tests and the tool use the macOS forms of `base64`, `stat`, `date`, `sed`, `tar`,
  `script` and `xcode-select`. With small stand-ins for those seven (not part of this branch) every test passes
  except the eleven below and the two skipped ones.

**The full Mac list** (195 failed, 2 skipped) is in
[`combined-fixes-2026-12-25-mac-tests.txt`](combined-fixes-2026-12-25-mac-tests.txt). **Run these eleven first:**
they fail here even with the stand-ins, and did so on main without this branch too.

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
- One skipped dispatcher test waits for a change to `bin/agent-secrets`, which this work did not touch. The skipped
  lint test in `tests/common.bats` was skipped on main already.
