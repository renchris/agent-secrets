# Post-quantum work: independent review, fixes and re-audit (2026-12-06)

What this covers: commits `ec1adb5..d108359` (post-quantum Phases 1 and 2: hybrid keys for new stores, store,
restore and backup hardening, the attended `rekey` command). Two sessions wrote and self-gated them; six
independent reviews then read them. This document is the consolidated result: every finding, what was done
with it, and the re-audit rounds that followed the fixes. The fixes landed in the same push as this file.

## Sources

| Code | Review | Method | Findings |
|---|---|---|---|
| R | rekey and recovery | read in full, fault and race drivers in synthetic homes | R1-R9 (3 high, 3 medium, 3 low) |
| F | store, deps, doctor, backup | read in full, scripted experiments | F1-F10 (1 high, 3 medium, 6 low) |
| X | cross-vendor (non-Claude model) | source traces only, nothing run | X1-X21 (8 high, 11 medium, 2 low), numbered in file order |
| RS | restore and share | pty drives, piped runs | RS-F1-F7 (1 high, 1 medium, 5 low) |
| T | tests audit | one mutation per test in a temp copy | T1-T11 (1 high, 3 medium, 7 low) |
| I | old sops and interop | ran sops 3.10.2/3.11.0 release binaries; release notes and tagged source | not defects; § Measured interop |

Method for every finding: reproduce it in a synthetic home (or argue it line by line from the code), fix it
most severe first with one commit per root cause, and add a test that goes red against the code before the
fix (each was run against a copy of the tree with the fix reverted and seen to fail).

## Consolidated table

One row per root cause; the reviewers' ids that share it are merged. Severity is the highest any reviewer
gave, after reproduction. Status: FIXED (commit), or REFUTED/NOT DONE with the reason.

| # | Reviewer ids | Sev | Defect | Reproduced | Status |
|---|---|---|---|---|---|
| 1 | R1, R2, X1 | high | `store_add` read age.pub/recovery.pub before taking the store lock, so an `add` that waited on a rekey or rollback committed the store to the retired pair; after a rollback only the post-quantum recovery key the user was told to delete opened it | race test (a `cmp` shim holds the swap open while an `add` waits) | FIXED `d33b348` |
| 2 | R4, F1 | high | sops takes extra key groups from `SOPS_PGP_FP`, `SOPS_KMS_ARN`, `SOPS_VAULT_URIS`, `SOPS_KEYSERVICE` … on every encrypt despite `--config /dev/null`; one classical key alone opened a store reported post-quantum | a refused loopback Vault URI makes the encrypt fail; a synthetic PGP group passes the old checks | FIXED `1246374` |
| 3 | R3, X3, R9, X14 (.ids), X20 | high | a crash between the key-file swap and the store swap stranded every rekey command under file custody or a locked Keychain (preflight decrypted through custody); `.rekey/.ids` held copies of every private key and survived a crash; `--check` demanded the post-quantum toolchain and a decrypt | SIGKILL at the key point with the mock Keychain unreadable | FIXED `9b44999` |
| 4 | X5, X6, RS-F3, RS-F2 | high | restore wrote age.key and the Keychain before verifying; the canary passed through any identity sops found; the repair then pointed age.pub at a non-recipient; only the first pasted identity was tried | an unrelated paste with the real key in `SOPS_AGE_KEY`; a truncated paste; a note with two keys | FIXED `8db03ad` |
| 5 | R6, X7, R1 (cleanup) | high | `--finish` and rollback cleanup never proved that age.key alone opens the live store or that the Keychain item matches: after an interrupted rollback `--finish` deleted the only primary of a post-quantum store; after a failed Keychain write the old key stayed in the Keychain | `security -i` shim; SIGKILL in rollback at the pub point | FIXED `314b9d8`, doctor half `e38753d` |
| 6 | X2 | high | two concurrent rekeys shared one staging file; one could commit a copy verified against an older store | lock held by a live pid | FIXED `23f6eeb` |
| 7 | X4 | high | a symlinked secrets.env was written through with a truncating copy, so a kill could leave it partial | inode unchanged after a commit through a link | FIXED `a75edca` |
| 8 | X8 | high | rollback told the user to delete the post-quantum recovery key that a grace-period backup needs | rollback with a backup configured | FIXED `049328c` |
| 9 | RS-F1, X16, RS-F6 | high | the hidden restore read stopped at the first identity line (or a blank first line) and left the rest of the paste, a second private key included, queued for the user's shell; a paste with no key never ended on Enter | pty drive, then the outer shell reads what is still queued | FIXED `cbf36a8` |
| 10 | F2, X15 | medium | sops's default `_unencrypted` suffix stored such names in plaintext; the assertion checked only an `ENC[` prefix; a v0.1.3 store holding such a name wedged every later add and rekey | raw sops; v0.1.3-shaped store | FIXED `a1f42d3` |
| 11 | F3 | medium | the installer died on an offline upgrade when the post-quantum floor could not be met, even for a classical store its tools still serve | sops 3.11 / age 1.2 shims, refused loopback mirror | FIXED `1186d37` |
| 12 | F4 | medium | backup's plaintext guard needed only one `ENC[` in the file | store with one plaintext entry | FIXED `699c4e7` |
| 13 | X9 | medium | restore wrote age.pub then recovery.pub, unlocked; interrupted between, the next add dropped the backup's recovery recipient | `mv` shim fails the recovery.pub write | FIXED `bff7810` |
| 14 | X10 | medium | rollback rebuilt the old recovery recipient from the sidecar only, not the pre-rekey ciphertext | rekey and rollback with recovery.pub gone | FIXED `cd4f052` |
| 15 | X11, F7 | medium | recovery.pub was not validated: a comma list carried a classical key past the class check, two lines reached sops as one recipient, an unrelated same-class key replaced the saved one | each shape | FIXED `56eb797` |
| 16 | X12 | medium | an absent or empty staged recovery key counted as proof of a save | decline, delete the staged key, re-run | FIXED `51bacef` |
| 17 | X13 | medium | per-key verification also used sops's default keys.txt and ~/.ssh keys, so a classical key kept there blocked rollback | keys.txt under a test `XDG_CONFIG_HOME` | FIXED `48e3705` |
| 18 | X14 (temps), R8, X19 | medium | a kill inside `_rk_copy` left a hidden private-key copy; `--finish` removed `.rekey` before age.key.legacy, so a kill between left a classical key it then refused to delete | `rm` shim that kills its caller | FIXED `b535230`, doctor half `be81777` |
| 19 | X17 | medium | an exported tracing option traced each expanded assignment: add printed the value, the handoff the key | `env SHELLOPTS=…` run of add | FIXED `4a36159` |
| 20 | X18 | medium | the handoff cleared the clipboard right after copying, before the user could paste it into a password manager | output order | FIXED `bc5ae28` |
| 21 | R5 | medium | the test seam's "synthetic store" check compared against `$HOME`, which the caller controls; a fake HOME ran mutating rekey headless against the real store | paths only: fake HOME plus the account's home | FIXED `624dda2` |
| 22 | T1, T2, T9 | high (T1) | `[ a ] && [ b ]` mid-test checked only b: rollback keeping `.rekey`, finish keeping the legacy key stayed green | the auditor's mutants M12, M13 | FIXED `25cd549` |
| 23 | T3, T4, T6, T11 | medium | "same plaintext" compared names only; rekey never ran from a dir with its own .sops.yaml; .sops.yaml "all post-quantum" was "contains one"; crash-window add outcomes unpinned | mutants: digest gate off plus a corrupted value; `--config /dev/null` dropped; a classical key in .sops.yaml | FIXED `25cd549` |
| 24 | R7 | low | a rollback whose Keychain write failed left `swapped`, so `--check` and `rekey` called the classical store re-keyed (and a rekey would have reused the staged keys without a handoff) | `security -i` shim on rollback | FIXED `9e86fd3` |
| 25 | F10, X21, RS-F7 | low | share asked age-keygen whether `age` can encrypt to a post-quantum key; store_any_hybrid missed age1tagpq1 and padded lines | split-PATH shims | FIXED `053c1ce` |
| 26 | F5, F9 | low | doctor's age.pub row could SIGPIPE into a false bad; a missing age.pub printed a raw bash error | 120 long recipient lines; age.pub removed | FIXED `07a328d` |
| 27 | F6 | low | two identities in age.key gave a "stale age.pub" message whose fix looped | second identity appended | FIXED `a547e2d` |
| 28 | F8, T7 | low | the private-key guard was case-sensitive and missed wrapped keys; the plugin branch had no test | lowercased, folded at 40, plugin shapes | FIXED `870dfcc` |
| 29 | RS-F4 | low | with 3+ recorded recipients the repair dropped a recovery.pub that was one of them | three-recipient store | FIXED `9068a99` |
| 30 | RS-F5 | low | SIGQUIT during the hidden read left the tty `-icanon -echo` | pty Ctrl-\ | FIXED `793c806` |
| 31 | T5, T8, T10 | low | tests that could not fail: the vendoring stub proved itself; age 1.4's warning silencing is inert under 1.3.x; a negative-only doctor check | mutants (re-check removed; `AGE_PQC_WARNINGS` dropped) | FIXED `bb4e2e4` |


## Not done, and why

- **Ordinary reads during the key-file-swap window (R3, part 2).** Under file custody `run` still fails
  between the key-file swap and the store swap until `agent-secrets rekey` is re-run (which now works).
  The suggested fix, emitting the previous and staged keys from `age-key-cmd.sh`, would put a hybrid
  identity line into a key source that sops 3.10/3.11 read, which stops them reading any store (§ Measured
  interop). Reads fail closed; no data is at risk.
- **Strip the test seams from release artifacts (R5, part 3).** Done differently: the seams now run only
  when `tests/` sits beside `lib/`, which the release tarball never ships (`.gitattributes`
  export-ignore), so no environment variable can turn them on in an installed copy.
- **`share --to github:` classification (round-1 S8).** Refuted: GitHub serves only SSH public keys, so a
  `github:` recipient list can never hold an `age1pq1` key.
- **Tracing in the dispatcher before common.sh (round-1 C5, low).** Needs one line at the top of each
  `bin/` script, which this agent cannot read or write (an operator permission rule). Carried in the plan.
- **Restoring with the recovery key (round-1 RR-1).** Restore now warns that the old Mac's primary still
  opens the store; removing that recipient or minting a new pair is a design change. Carried in the plan.


## Re-audit rounds

Each round ran four fresh, read-only reviewers (rekey and recovery; store, doctor, backup, deps and share;
restore; lib/common.sh and the test seams), each with a self-contained brief naming the earlier rounds'
findings so a known item was not re-reported. Every confirmed high or medium was fixed with a test that
fails without the fix (checked against the pre-fix tree, or against a mutant for an already-fixed
property), then the next round re-read the fixes. Severity as in the briefs: high loses or strands a key
or secret, puts plaintext or a private key where it should not be, or opens the attended-only gate;
medium is wrong state or guidance, a fail-open check, or a test that cannot fail.

| Round | Reviewers | High | Medium | Low | Result |
|---|---|---|---|---|---|
| 1 | 4 (rekey, store/doctor/backup/deps/share, restore, common) | 6 (5 distinct: interrupted rollback K1=S1; clipboard on signal K5; seam aliases C1; seam via linked files C2=K9; truncating fallback C3) | 15 | 23 | all confirmed high/medium fixed in e5f43da..666462d except as listed under Not done |
| 2 | 4 (same split) | 1 (backup's ciphertext guard failed open under pipefail on a large store, R2-S1) | 8 | 24 | all confirmed high/medium fixed in 501d352..40b66ca |
| 3 | 4 (same split) | 1 (Ctrl-Z then fg unhid a pasted key, R3-R2) | 7 | 19 | all confirmed high/medium fixed in 67562de..5dedc41; R3-R1 partly (record travels with backup; design carried) |
| 4 | 4 (same split) | 2 (1 distinct: the R3-R2 Ctrl-Z guard sat in a `$(…)` subshell, so Ctrl-Z then fg echoed a pasted recovery key, setup value or add value; R4-R1 = rekey H1) | 6 (4 distinct: a staged-only rekey blocked restore with looping guidance R4-S1 = R4-R2 = rekey M1; a value holding `\n` was stored with a real newline R4-S2, pre-existing since v0.1.0; the seam's real-config check compared path text C2-r4; two seam cases untested T-r4) | 18 | all confirmed high/medium fixed in 71c4e3f..3372c3d |
| 5 | 4 (same split; the store reviewer stopped early after writing the real login Keychain, see Incident) | 1 (a parent that does not exec, as install.sh runs setup, still stopped on Ctrl-Z, so fg showed the paste, R5-R1) | 2 (the round-4 seam check parsed a PATH `stat`, so GNU coreutils opened it, C3-r5; two of its legs untested, T-r5) | 10 (rekey 4, store 2 partial, restore 1, common 3) | all confirmed high/medium fixed in 93e2703 and 6747e4b; lows R5-1/R5-2 (terminal left with Ctrl-Z off after a signal, a regression of 6747e4b) and R5-S1/R5-S2 fixed too |
| 6 | 4 (same split; every reviewer sourced the safe-env check first) | 0 | 1 (the seam vetted a resolved home while commands used the raw text: CDPATH, `-` or a trailing newline vetted a decoy, C4-r6; on main since 92c23ba) | 17 (common 2, store 5, rekey 3, restore 4, plus three repeats) | medium fixed in 0529f36; lows fixed: R6-S1 5904a1b (atomic staging delete), R6-1/R6-2/R6-R1/R6-3 5713815 (terminal state after a signal), R6-R4 8283aa3 |
| 7 | 4 (same split) | 0 | 3 (backup's two pre-push guards read a PATH grep's error as "clean", so ugrep as grep pushed a staged key or a plaintext entry, G-r7, also on main; two tests that could not fail, T-r7 and R7-K1) | 12 | mediums fixed in 76d7e88, 6093345, c59948d; low R7-S2 (a leftover renamed staging dir unreported) fixed in b045d20 |
| 8 | 4 (same split) | 1 (add shredded its whole-store plaintext temp on INT/TERM/HUP but not QUIT, and bash 3.2 dies on Ctrl-\ at once, so every value stayed on disk, R8-R1; on main) | 0 | 11 | high fixed in 5bf7abd; low R8-S1 (a NUL byte hid a plaintext line from the ciphertext check) fixed in 6473093 |
| 9 | 4 (same split) | 4 reports, 2 distinct (doctor's new leftover row flagged a running add's temp, and deleting it made add re-encrypt the store to the new entry alone because a grep error read as "no entries", R9-R1 = R9-S2; receive cleaned its key copy and value only from an EXIT trap, which bash 3.2 skips on SIGQUIT, RQ-r9 = R9-S1; both on main too) | 0 | 5 | highs fixed in 49c5c55 and f7d2666 |
| 10 | 4 (same split) | 0 | 6 reports, 2 distinct (doctor's leftover row was hidden by a dead add's stale lock, R10-R1 = R10-K1 = M1-r10 = R10-S1, a regression of 49c5c55; receive's temps left by an uncatchable death were never swept or reported, M2-r10 = R10-S2) | 8 | mediums fixed in 21aecd5 and 12d31b9; lows R10-K2 (a live rekey offered a discard), R10-R2/R10-S3 (exact entry count), R10-S5 fixed too |
| 11 | 4 (same split) | 1 (a stored value that is not valid UTF-8 made macOS sed, in a UTF-8 locale, stop listing names, so receive --yes-i-reviewed overwrote a later secret, R11-X1; on main) | 3 (same cause: restore and setup re-runs replaced an armed canary, R11-R1; restore read the old primary after a re-encrypting repair and lost the recovery-key warning, R11-R2; two no-temp-left checks looked for the old temp name, R11-S1) | 11 | fixed in bd9c73a, 3fadfe0, 7b15c5a; lows L1-r11/R11-S2 (find -H) 2499571 and R11-K2 5f58882 |
| 12 | 4 (same split) | 0 | 3 reports, 1 distinct (rekey's staging read decrypted values with sed in the user's locale, so a non-UTF-8 value blocked rekey and rollback, R12-K1 = R12-C1 = R12-S1; on main since d08727a) | 10 | medium fixed in b520846 (also the ciphertext assertion's sed and receive's tr); lows R12-C3 (backup's key guard missed a key after an invalid byte, on main) 79346c9 and R12-R1 (former-primary.pub written before repairs) 0f5e4ee |
| 13 | 4 (same split; one reviewer overwrote two files in another's scratch copy, which affected only a low) | 0 | 1 (a restore stopped before writing the public keys let add/setup re-derive age.pub and re-encrypt the store to the primary alone, dropping the saved recovery key, R13-R1) | 8 | medium fixed in aa1b5f2; low R13-R3 (recipient lines read as bytes) 87e1de0 |
| 14 | 4 (same split) | 0 | 3 distinct (rollback/finish ignored an unfinished restore, R14-K1; the foreign key-group count still read the store file in the user's locale, a fail-open doctor row, R14-C1 = R14-K2 = R14-S1 = R14-R3; a failing restore removed a marker an earlier run left, R14-R1) | 11 | fixed in 46f1a49, 01ed373, 67c8ecf; test 5ce6a2d |
| 15 | 4 (same split) | 0 | 1 distinct (the R14-K1 test's "changes nothing" check was the first operand of a mid-test `&&`, so a rollback that swapped keys over an unfinished restore passed, R15-K1 = R15-C1 = R15-R2) | 4 distinct (restore and rekey share no lock, so concurrent runs in two terminals can race or dead-end, R15-K2 = R15-R3, carried; doctor's rekey rows named rekey commands that refuse during a restore, R15-S1; 67c8ecf's own-marker removal untested, R15-R1) | medium fixed in 75cebcb; lows R15-S1 ddc958a and R15-R1 5b07c02; R15-K2/R15-R3 carried |
| 16 | 4 (same split) | 0 | 0 | 2 distinct (ddc958a missed the classical "key class" and "former primary" rows, R16-K1 = R16-R1 = R16-S1 = R16-C1; doctor's setup/add arrows also name commands that refuse during an unfinished restore, R16-S2, older, open) | clean round; low R16-K1 fixed after it in 980e7f2 (doctor advice only) |

Round 16 was the first with no confirmed high or medium. The one low it fixed, R16-K1, landed after it
(`980e7f2`, doctor advice only) and is covered by its own test.

What the rounds taught:
- Each fix round introduced defects of its own until round 6, and the class that recurred longest was
  terminal handling around the hidden prompts (Ctrl-Z, Ctrl-C, Ctrl-\ under different parents and bash
  versions: rounds 3-7) and the test-seam guard (rounds 1-7). Both were rebuilt rather than patched in the
  end: hidden reads turn echo and the suspend keys off with stty and the caller restores the saved state
  on any signal; the seam guard compares identities with `-ef`, vets the very home the command uses, and
  calls find, perl and grep by absolute path.
- Several findings were older than this branch (a value holding `\n`, the grep-error fail-open in backup,
  the SIGQUIT plaintext temp, the seam's home resolution); they were fixed here because the reviewers read
  the files in full.

Incident (round 5). One reviewer built its scratch copy with `git archive`, which leaves out tests/ and so
the mock `security`, and its repro wrote the real login-Keychain item `agent-age-key` (a throwaway key).
The store files were not touched; the item mirrors age.key and is rebuilt by
`/tmp/pq-keychain-repair.sh --confirm agent-age-key` (operator-run). From round 5 on every reviewer
sourced a check that refuses unless `security` resolves to the mock.

Low findings left open are recorded in the round files and the plan; none loses a secret or opens the
gate. Among them: terminal modes after Ctrl-\ under a bash 3.2 parent, doctor advice in rare
interrupted-cleanup states, a hidden value over 1023 bytes that macOS's canonical line limit swallows,
a stuck lock-steal directory after two crashes, doctor's setup and add arrows during an unfinished restore
(R16-S2: each command they name refuses and names the restore), and restore and rekey sharing no lock, so
a restore run while a rekey or rollback runs in another terminal can race or dead-end until
`.restore-pending` is removed by hand (R15-K2/R15-R3; the fix is restore taking `.rekey.lock`).

## Measured interop (from review I)

sops, release binaries run with throwaway keys (`env -i`, isolated HOME):

| sops | hybrid store | classical store, key source also holds a hybrid identity | mixed store, classical key only |
|---|---|---|---|
| 3.10.2 | cannot encrypt (`age1pq1…` goes to a missing `age-plugin-pq`) or decrypt (exit 128, "unknown identity type") | fails, from any source (aborts on the first bad source) | decrypts and `set` works; `rotate` fails |
| 3.11.0 | same | fails when the classical key is in the same source; works when it comes from a separate one | same |
| 3.12.1+ | works | works | works |

age-compatible tools opening a hybrid (`mlkem768x25519`) `share` blob, from release notes and tagged
source (same stanza tag, HPKE label and Bech32 prefixes; all run the C2SP CCTV hybrid vectors), not a
cross-tool decrypt: age 1.3.0+, rage 0.13.0+ (2026-12-01), typage 0.3.0+ do; rage before 0.13.0, pyrage
1.4.0 and other Rust `age` crate ≤0.12 users, and Go tools on `filippo.io/age` before 1.3.0 do not. One blob
cannot mix classical and post-quantum recipients (age refuses: "incompatible recipients").
