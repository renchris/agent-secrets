# Run and egress test pass, 2026-12-23

`agent-secrets run`, the three wrappers, `lib/egress.sh` and `lib/egress-proxy.pl`, tested on `25644de`. No
product code was changed.

**Result: 28 new passing tests, 14 bugs found.** Each bug has a skipped test named `RE-nn`. The most serious
one, RE-01, sends a plain-HTTP request for one host to a different host, headers included. RE-05 turns the
allowlist off without saying so.

> **For the maintainer:** this repository is public, and `docs/plans/IMPROVEMENT_LEDGER.md` keeps unfixed
> *security* findings private. This report was asked for on the branch, so they are written here. RE-01 and
> RE-05 are the two closest to that rule. Decide whether to hold them back before the branch lands on `main`.
> The ledger was not edited.

## What the repo has for this flow

| Part | What it does |
|---|---|
| `run` without an allowlist | Becomes the child (`exec`), so signals, terminal and exit code are the child's own |
| `run` with an allowlist | Starts a proxy on a random loopback port, stays beside the child, forwards TERM and HUP, returns its exit code, stops the proxy |
| `claude-agent`, `cursor-agent` | `run` for one fixed program |
| `apiKeyHelper` | Prints one secret; starts no child and no proxy |
| Allowlist rules | `host`, `host:port`, `*.suffix`, `#` comments; read again for every connection |

Behaviors in the brief that do not exist here:

- **Asking for particular secrets:** `run` always injects the whole store, by design (ledger R1). The test checks that every entry arrives and nothing else does.
- **IPv6:** the proxy has no IPv6 support. An IPv6 target is refused with 405, and an IPv6 rule matches nothing (see RE-09).
- **Enforcement on a program that ignores the proxy variables:** a documented limit, not tested.
- **Refusing to run when the proxy cannot start:** `run` warns and continues without the bound, as `SECURITY.md` documents. The test checks the warning.

Not repeated: SR-1 (a stored secret named like a proxy variable), SR-2 (`SOPS_AGE_KEY_*` reaching the child) and
SR-3 (`kill -9` leaving the proxy) from the 2026-12-22 security review.

## Results

Test files: **C** = `tests/run_child.bats`, **E** = `tests/run_egress.bats`, **R** = `tests/run_relay.bats`.
"Both" means the test ran with and without an allowlist.

### Behaviors that hold

| Behavior | Test | Result |
|---|---|---|
| Every stored secret arrives exactly; no undocumented variable appears (both) | C "the child gets every stored secret…" | pass |
| A store that cannot be decrypted never starts the child (both) | C "a store that cannot be decrypted…" | pass |
| Exit codes, and deaths by signal as 128+n (both) | C "exit codes and deaths by signal…" | pass |
| TERM and HUP reach the child, and its own exit code comes back (both) | C "TERM and HUP sent to run…" | pass |
| A child that ignores TERM is killed after 10 s, with its proxy | C "a bounded child that ignores TERM…" | pass |
| A child that leaves a daemon: `run` returns at once; the daemon cannot connect out | C "a child that leaves a daemon…" | pass |
| 1 MB of binary through stdin and stdout; stdout holds only the child's output; closed stdin (both) | C "a megabyte of binary…" | pass |
| Terminal input, terminal on all three streams, window size and resize (both) | C "on a terminal the child…" | pass |
| Ctrl-C arrives exactly once (both) | C "Ctrl-C reaches the child…" | pass |
| Ctrl-\ reaches the child and leaves no proxy (both) | C "Ctrl-\ reaches the child…" | pass |
| Ctrl-Z stops the child, `fg` continues it, the proxy still works (both) | C "Ctrl-Z stops the job…" | pass |
| Directory with spaces, deleted directory, install path with spaces (both) | C "run works from a directory…" | pass |
| Wrappers pass arguments, secrets and exit codes (both) | C "claude-agent and cursor-agent…" | pass |
| `apiKeyHelper` without a key fails with empty stdout | C "apiKeyHelper with no…" | pass |
| Two runs have separate proxies; one ending leaves the other's working | E "two runs at once…" | pass |
| A run inside a run stays behind the outer proxy | E "a run inside a run…" | pass |
| Proxy killed mid-run: requests fail, nothing goes out directly | E "a proxy that dies mid-run…" | pass |
| Allowlist edited, replaced or deleted mid-run applies to the next connection | E "an allowlist edited mid-run…" | pass |
| The caller's `NO_PROXY=*` cannot exempt hosts | E "the caller's NO_PROXY…" | pass |
| Lower-case `https_proxy` is deferred to, with a notice | E "a lower-case https_proxy…" | pass |
| A proxy that cannot start gives a warning | E "a proxy that cannot start…" | pass |
| The proxy process holds no secret | E "the proxy process never…" | pass |
| Rules match across case, ports, wildcards, comments, spaces, CRLF | R "allow rules match the host…" | pass |
| Rules do not match lookalike names, other ports or commented lines | R "allow rules match nothing else…" | pass |
| 24 MB down to a slow reader, and 24 MB up to a late one, arrive whole | R "a 24 MB response…", "a 24 MB request…" | pass |
| Trickled request, 3 s answer, silent clients: all work, nobody is blocked | R "a trickled request…" | pass |
| 200 connections reset at once leave the proxy serving | R "200 connections…" | pass |

### Bugs

Ordered by severity. All 14 tests fail today and are skipped.

| Behavior | Test | Severity | Defect | File:line | Suggested fix |
|---|---|---|---|---|---|
| Rules matching too much | R RE-01 | high | On a reused plain-HTTP proxy connection only the first request is checked. Later ones go to the **first** host, whatever host they name, with their headers. One `curl` command naming an allowed and a denied URL reproduces it: the denied host's request, headers and all, reached the allowed server. Allowed hosts are mixed up the same way. HTTPS is not affected. | `lib/egress-proxy.pl:149-161` | One request per connection: drop the client's `Connection` headers, send `Connection: close` upstream, and forward no further request |
| Bound off without a notice | E RE-05 | medium | An `egress.allow` that exists but cannot be read (mode 000, or a dangling symlink) counts as no allowlist. `run` goes out unbounded and says nothing. | `lib/egress.sh:24-25`, `:88` | If the path exists or is a symlink but is not readable, refuse, or at least warn |
| Large connection hangs | R RE-03 | medium | If both ends send a lot at once and one of them writes before it reads, the proxy blocks for good. The same exchange works on a direct connection. | `lib/egress-proxy.pl:83-87` | Non-blocking sockets with a buffer per direction, selecting for write as well as read |
| Half-closed connection cuts data | R RE-02 | medium | When a client closes its sending side, the proxy closes both sides and the answer is lost. | `lib/egress-proxy.pl:81` | On end of input, `shutdown` the other side's writing half and keep relaying until both have ended |
| Child stops itself | C RE-12 | medium | With an allowlist, a program that suspends only itself (not its whole group, as Ctrl-Z does) leaves the terminal stuck: `run` keeps waiting and the shell never gets its prompt back. Without an allowlist it works. | `lib/egress.sh:118-127` | Notice the stopped child, stop `run` too, and continue the child when `run` is continued |
| Wrapper calls itself | C RE-13 | medium | If `claude` on `PATH` is a link to `claude-agent`, the wrapper runs itself forever, decrypting the store each time and printing nothing. `CURSOR_BIN` pointing at `cursor-agent` takes the same path (not tested). | `bin/claude-agent:19`, `bin/cursor-agent:24` | Refuse when the resolved command is the wrapper itself |
| Signal lost | C RE-10 | low | With an allowlist, USR1 or USR2 sent to `run` kills `run`, not the child. The child keeps running with its secrets and a dead proxy. | `lib/egress.sh:110-113` | Forward both, without starting the 10 s timer |
| Child killed wrongly | C RE-11 | low | With an allowlist, HUP starts the same 10 s timer as TERM, so a server that reloads on HUP is killed 10 s later. | `lib/egress.sh:140` | Start the timer for TERM only |
| Proxy left behind | E RE-08 | low | TERM while the proxy is starting leaves it running with no owner, because the cleanup is set up only after it starts. SR-3 needs `kill -9`; this does not. | `lib/egress.sh:98`, `:110` | Set the traps before `egress_start` |
| Proxy variable dropped silently | E RE-06 | low | A caller's proxy set only as `HTTP_PROXY` or `ALL_PROXY` is replaced without a word, although `run` says it never overrides a corporate proxy. | `lib/egress.sh:94`, `:99-100` | Defer to those too, or print what was replaced |
| Bound off without a notice | E RE-07 | low | `AGENT_SECRETS_NO_EGRESS=0` turns the bound off. Help documents only `1`. | `lib/egress.sh:88`, `cmd/doctor.sh:528` | Compare with `1` |
| Rules matching too little | E RE-09 | low | Rules that can never match (`https://host`, `host/`, `[::1]:443`, `*`, a first line with a byte-order mark) are counted as active. The user sees only 403s. | `lib/egress.sh:32`, `lib/egress-proxy.pl:39-49` | Warn at start, naming the rule, and leave it out of the count |
| Rules matching too little | R RE-04 | low | `host.` and `host` are treated as different names. This denies too much, never too little. | `lib/egress-proxy.pl:53-66` | Strip one trailing dot from both |
| Wrong exit code | C RE-14 | low | A shell word that is not a program (`shopt`, a keyword) passes the "command not found" check and exits 127 instead of the documented 2. | `lib/egress.sh:87` | `type -P` instead of `command -v` |

## How the tests were checked

- **Passing tests can fail.** Each of the 28 failed when a line it guards was broken in a scratch copy, about 40 breaks in all. Three breaks went unnoticed at first. Two led to tighter tests (extra variables, Ctrl-Z). The third removed a line that changes nothing on this platform, so different breaks were used for Ctrl-\.
- **Bug tests fail for the right reason.** Unskipped, all 14 fail on today's code. All 14, and the 28 others, pass on a scratch copy with rough versions of the fixes above.
- **Not flaky here.** Three copies of all three files ran at once on 4 cores, all clean, with no process left behind. They also pass as an ordinary user, and the mode-000 half of RE-05 was reproduced that way.
- **ShellCheck 0.11.0**, run the way CI does, is clean, and so is the telemetry gate. CI does not lint `tests/`; the new files are clean too.

## Limits

- **Not run on macOS**, which is what CI and users run. This was Linux with bash 5.2, bats 1.12, age 1.4.0 and sops 3.13.2. Signal and terminal behavior is where macOS and its bash 3.2 are most likely to differ.
- **The tests need `python3`** for the loopback servers and the terminal, and skip without it.
- **The whole suite was not run.** Of the existing files, `egress`, `dispatcher`, `store` and `audit_regressions` were run before the new tests. Nine of their tests fail on this Linux machine without any change here. `egress` was run again afterwards, with the same single failure.

To run the skipped tests: `AGSEC_RUN_REVIEW_REPROS=1 bats -f '^RE-' tests/run_child.bats tests/run_egress.bats tests/run_relay.bats`
