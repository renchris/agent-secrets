# Post-quantum readiness — research and recommendations (2026-12-05)

Status: research complete; recommendations red-teamed and corrected (§7). Implementation plan:
`docs/plans/post-quantum-keys-plan.md`.

> **Baseline correction (2026-12-05).** The research read the code at commit `5266599`; trunk was 28
> commits ahead (CLI-conventions remediation, head `ec1adb5`). Every defect below was re-confirmed on
> `ec1adb5`, but **line numbers in §3-§5 and §7 are from the old base**. Refreshed sites:
>
> | Site in this document | On `ec1adb5` |
> |---|---|
> | `cmd/setup.sh:91` mint, `:108` recovery mint | `cmd/setup.sh:93` (`_keygen`), `:110` |
> | `cmd/backup.sh:97` guard, `:106-108` README | `cmd/backup.sh:124`, `:132-137` |
> | `lib/store.sh:107` encrypt, `:109` mv | `lib/store.sh:122` and following; `_store_recipients` still `:26` |
> | `lib/restore.sh:25-28` tty read | `lib/restore.sh:21-36` (still a canonical `cat`, now with signal traps) |
> | `lib/deps.sh:34,87` | unchanged |
> | `cmd/doctor.sh:146-166` toolchain rows | `cmd/doctor.sh:155-170` |
> | `cmd/share.sh:103-124` | `cmd/share.sh:115-136` |
> | `lib/help.sh:157` "safe even if the repo leaks", `:12` verbs | `lib/help.sh:167`, `:14` |
> | `SECURITY.md:174-175` rotation claim, `lib/common.sh:56` | `SECURITY.md:177`, `lib/common.sh:65` |
> | `tests/headless.bats:198` | `tests/headless.bats:230` |
> | `tests/test_helper.bash:36,38`, `tests/share.bats:16`, `tests/receive.bats:262`, `tests/wizard_interactive.bats:67` | `:40,42`, `:40`, `:313`, `:91` |
> | `tests/help.bats:52-53` | `tests/help.bats:53-55` |
> | `install.sh:384-385` runs `setup` | `install.sh:1007` |
>
> One claim is now wrong: "there is no store lock". A store lock exists (`_store_lock`,
> `lib/store.sh:134`; `agsec_lock`, `lib/common.sh:392`), and `store_add` takes it. §4.8 (restore strand)
> was reproduced on the old base and must be re-run on the new installer before it is fixed. The last CI
> run (2026-11-09, on `ec1adb5`) was green; it pre-dates age 1.4.0, so the next run is the one expected to
> fail at `tests/headless.bats:230`.

## 1. Verdict

There is a small, high-value change set, and it is mostly not about adding cryptography.

1. **The key type of a new store is already an accident.** age v1.4.0 (2026-12-01) made `age-keygen`
   mint post-quantum hybrid keys by default. `setup` calls a bare `age-keygen -o` (`cmd/setup.sh:91`) and
   accepts any `age` on PATH (`lib/deps.sh:87`), so a Homebrew user (age 1.4.0) gets a hybrid key and a
   vendored-pin user (age v1.3.1, `lib/deps.sh:37`) gets X25519. Three parts of the tool were built for
   X25519 and fail quietly with hybrid keys (§4). This needs fixing whatever one believes about the
   threat.
2. **Hybrid keys are worth making the explicit default.** The pinned age v1.3.1 and sops v3.13.2 already
   support them end to end with no code change to the store path (measured, §3). The cost is a larger
   store file (about 3.9 KB per recipient) and no measurable latency.
3. **The benefit is narrow, and the docs should say so.** A hybrid wrap protects only copies of the
   ciphertext that leave the Mac without the private key: the `backup` repository and `share` blobs
   pasted into chat. It does nothing for the local store, where the `0600` key file sits beside the
   ciphertext (SECURITY.md "honest ceiling").
4. **Re-keying does not protect what was already recorded.** Old backup commits keep their X25519-wrapped
   data key forever. Only rotating a secret at its provider retires a recorded copy.

5. **Two defects found on the way matter more than the key type** (§4.7, §4.8): a foreign `.sops.yaml`
   in the working directory can make `add` fail or, worse, write values unencrypted; and restoring onto
   a new Mac after the installer has minted fresh keys strands the store on its next `add`. Neither is
   caused by post-quantum keys.

Everything else that "post-quantum" could suggest for this tool is a don't (§6).

## 2. What happened, from primary sources

| Fact | Source | Status |
|---|---|---|
| US government joint statement: discoveries "impact the security of some cryptography currently in use"; no "immediate and widespread threat"; names no algorithm, sets no deadline | cisa.gov joint statement, 2026-12-02 | fetched |
| NSA advisory tells owners to inventory "elliptic curves other than P-384 or P-521 for ECDH or ECDSA, EdDSA, deprecated Diffie-Hellman groups"; interim base size RSA-3072 or P-384; hybrid ML-KEM key exchange accepted | quoted identically by words.filippo.io/nsa-advisory and schneier.com | secondary only: nsa.gov returned 403 to every fetch |
| Anthropic and OpenAI: weaknesses are "in the underlying mathematics", "do not affect NIST's post-quantum standards", not an immediate public threat; methods unpublished | anthropic.com/news/joint-statement-cryptography, 2026-12-05 | fetched |
| The weakness is classical, not quantum. Which primitive is affected is undisclosed. The reading that 256-bit curves (P-256, X25519, Ed25519) are weakened is expert inference (Valsorda, Schneier); Rob Joyce publicly dissents | as above; The Register 2026-12-04 | commentary |
| No source names AES, ChaCha20-Poly1305, SHA-2/3, HKDF or scrypt as affected | all of the above | fetched |
| age v1.4.0 "post-quantum by default": `age-keygen` defaults to hybrid keys, `age` warns on any legacy key, "you need to re-encrypt files that were encrypted with legacy non-PQ keys" | github.com/FiloSottile/age/releases/tag/v1.4.0; age-encryption.org/pq-warning | fetched |
| age maintainer: a file encrypted to legacy keys that was "public or anyway recorded by an attacker" should be assumed compromisable "regardless of whether it is re-encrypted now" | FiloSottile/age issue #777, 2026-12-02 | fetched |
| Chrome stops trusting ECDSA P-256 CA keys on 2027-03-15. It does not announce an interstitial for sites lacking post-quantum certificates | blog.google/security/keeping-https-connections-safe-in-chrome | fetched |

The web-PKI moves (P-384 certificates, CA distrust dates) do not transfer: agent-secrets has no
certificate chain, only raw age recipients. The transferable lesson is the weakest link, which here is a
mixed recipient set (§4.3).

## 3. Measured tool behavior

All runs used throwaway keys in temp directories, with the local age v1.3.1 and sops 3.13.2.

| Check | Result |
|---|---|
| `age-keygen -pq` | identity `AGE-SECRET-KEY-PQ-1…`, 77 chars (X25519: 74). Recipient `age1pq1…`, 1959 chars (X25519: 62). Key file is 3 lines; its `# public key:` comment line is 1973 chars |
| Construction | ML-KEM-768 + X25519 (X-Wing via HPKE), stanza `mlkem768x25519` (c2sp.org/age). No ML-KEM-1024 variant exists in age |
| Repo store path (`store_init`, `store_add`, `store_extract`, `store_exec`, `kc_populate_stdin`, `restore_flow`) run against hybrid keys with the test `security` mock | every step exit 0; Keychain-only custody decrypts through `SOPS_AGE_KEY_CMD` |
| `share --to age1pq1…` then `receive` | both exit 0. Armored blob 2.4 KB (40 B payload) to 7.9 KB (4 KB payload), against caps of 32,768 / 65,536 (`cmd/receive.sh:16-17`) |
| Store size, 10 secrets, two recipients | 3,253 B classical, 11,059 B hybrid |
| `sops -d --extract` latency | 40-46 ms for both key types (30 runs); no difference |
| `security -i` command line | 139 chars hybrid vs 136 classical; no Keychain concern |
| sops support | sops links age v1.2.1 through v3.11.0 and age v1.3.1 from v3.12.0 (go.mod per tag). v3.12.0 has no published release, so **3.12.1 is the first usable floor**. v3.11.0 fails on hybrid keys (getsops/sops #2057) |

## 4. Defects that hybrid keys expose today

### 4.1 Backup's private-key guard is blind to hybrid identities

`cmd/backup.sh:97` greps the literal `AGE-SECRET-KEY-1`. A hybrid identity is `AGE-SECRET-KEY-PQ-1…`;
`grep -c` on a hybrid key file returns 0, and a staged hybrid `recovery.key` passed the guard in test. The
CI demo-asset check has the same pattern (`.github/workflows/ci.yml:41`), and `tests/headless.bats:198`
asserts `AGE-SECRET-KEY-1*`. No test covers the backup guard.

### 4.2 Version floors are too low or missing

- `DEPS_SOPS_MIN="3.10.0"` (`lib/deps.sh:34`) admits sops 3.10/3.11, which cannot read a hybrid store.
  The comment at `lib/store.sh:15-20` (key-file fallback keeps old sops working) is false for hybrid keys.
- There is no age minimum at all (`lib/deps.sh:87` checks presence only). Hybrid keys need age ≥ 1.3.0.
  `_deps_ver_ge` (`lib/deps.sh:64`) treats a field with a non-digit as 0, so `age --version`'s leading
  `v` must be stripped before comparing.

### 4.3 sops accepts a mixed recipient set that age refuses

`age -r <hybrid> -r <x25519>` fails: "incompatible recipients: can't mix post-quantum and classic
recipients, or the file would be vulnerable to quantum computers". sops wraps the data key once per
recipient, so the same mix under `sops -e --age` exits 0 with no warning, and the X25519 identity alone
decrypts the file. `_store_recipients` (`lib/store.sh:26-33`) would build exactly that mix from a hybrid
`age.pub` and a classical `recovery.pub`. The tool must enforce one key class itself.

### 4.4 `sops updatekeys` is not a migration

`sops updatekeys` re-wraps the existing data key: value ciphertext and MAC were byte-identical before and
after, and an old X25519 stanza spliced onto the "migrated" file still decrypted it. `sops rotate` and the
existing decrypt → `sops -e` → `mv` path in `store_add` (`lib/store.sh:96-109`) both mint a fresh data
key. `sops rotate` has a different flaw for this job: its `--rm-age` list is a delta, and a recipient the
caller did not name is silently kept. On a store holding three classical recipients,
`rotate --add-age <2 hybrid> --rm-age <2 classical>` exited 0 and left a mixed file that the third
classical key alone decrypts. Re-encrypting from plaintext to an exact recipient set avoids that.
(`rotate -i` also writes non-atomically, getsops/sops #2359; staged output does not.)

### 4.5 Restore prompt breaks on a pasted hybrid key file

`lib/restore.sh:25` asks for "all lines" and reads with `cat` on a canonical tty. macOS `MAX_CANON` is
1024: a line of 1024 or more bytes before its newline blocks the read, and every later byte, including
the identity line and Ctrl-D, is discarded (boundary measured in a pty harness: 1023 delivered, 1024
blocked). The hybrid key file's `# public key:` comment line is 1973 chars. The read **hangs**, so a
filter applied after `cat` cannot fix it; the read itself must be non-canonical. Pasting only the 77-char
identity line works, and that is what the recovery handoff copies (`cmd/setup.sh:160`).

### 4.6 Documentation that is now wrong or over-claims

- `SECURITY.md:174-175` promises 180-day key rotation "tracked by a `rotate_by` row". `rotate_by` is per
  secret; no age-key rotation exists, and `rotate` is a reserved, refused verb.
- `lib/help.sh:157`: "safe even if the repo leaks" needs the key-type qualifier and the recorded-history
  caveat. The backup README (`cmd/backup.sh:106-108`) is written once per backup repository, so new text
  never reaches existing ones unless the README section becomes tool-owned.
- `SECURITY.md:33,37` still list `gum`, removed from `lib/deps.sh` on 2026-09-11; `lib/common.sh:56`
  calls the per-secret default the "age key rotation cadence"; `lib/restore.sh:22` names the classical
  identity prefix.
- `SECURITY.md:38` says age publishes no signed checksums; the v1.3.1 and v1.4.0 releases carry Sigsum
  `.proof` assets.
- `docs/research/colleague-sharing-design.md:611-613` rejected hybrid sharing because "the ≤180-day
  rotation window already bounds HNDL exposure". Upstream has since made hybrid the default and warns on
  every legacy recipient; that premise needs a dated correction.

### 4.7 A foreign `.sops.yaml` can make `add` fail, or write plaintext (not a post-quantum issue)

`store_add` never changes directory and its encrypt call (`lib/store.sh:107`) passes no `--config`, so
sops searches the caller's working directory and its parents for a `.sops.yaml`.

- A parent config with no matching creation rule: `sops -e --age …` exits 1, "no matching creation rules
  found". `add`, `receive` and `setup` fail closed when run from inside such a project.
- A parent config with a catch-all rule carrying `encrypted_regex` that matches no key: sops exits **0**
  and emits the values **unencrypted** (measured, sops 3.13.2). `store_add` would then move that file
  over `secrets.env` (`lib/store.sh:109`; the move was inferred from code, the sops step was measured).

`--config /dev/null` on the encrypt call fixes both (measured). Add a post-encrypt assertion that the
output contains `ENC[` for every value before the `mv`.

### 4.8 Restore onto a new Mac strands the store (pre-dates post-quantum keys)

`install.sh:384-385` always runs `setup`, which mints a fresh key pair, and has no `--restore` flag. A user
who then copies the old store in and runs `setup --restore` is told "verified", while `age.pub` and
`recovery.pub` still belong to the freshly minted pair. The next `add` re-encrypts the store to those
public keys; after that `store_extract` fails and the user's saved recovery key cannot open the store
either (reproduced with classical and with hybrid keys). The one-class guard does not catch it, because
both stale public keys are the same class.

Fix: after a verified restore, re-derive `age.pub` from the restored identity, rebuild `recovery.pub` from
the store's own recipient lines (or drop it), and run `store_init`. Independently, `_store_recipients`
should refuse when `age-keygen -y age.key` does not equal `age.pub`.

## 5. Recommendations

### Do now (one release)

Items 2 and 3 ship together or not at all: item 2 alone, with an old sops on PATH, leaves `setup` stuck
(key minted, `store_init` fails, every re-run fails the same way). If item 3 slips, pin `-pq=false`
instead; never ship a bare `age-keygen`. `-pq` is a boolean flag on age 1.3.0, 1.3.1 and 1.4.0 (default
true only in 1.4.0), and `-pq=false` works from 1.3.0.

| # | Change | Sites | Conviction |
|---|---|---|---|
| 0 | Pass `--config /dev/null` on every store encrypt; assert the output is ciphertext before the `mv` (§4.7) | `lib/store.sh:107` and the `store_init` encrypt | 95% |
| 1 | Private-key guards match every identity form by **shape**, not bare prefix: `AGE-SECRET-KEY-(PQ-)?1[0-9A-Z]{50,}` and `AGE-PLUGIN-[0-9A-Z-]*1[0-9A-Z]{20,}`, excluding `.git`. A bare `AGE-SECRET-KEY-` would match README prose and refuse every backup after the first. Add two tests: a staged hybrid identity is refused; a README mentioning the prefix passes | `cmd/backup.sh:97`, `.github/workflows/ci.yml:41`, `tests/headless.bats:198`, `tests/backup.bats` | 95% |
| 2 | Mint with explicit `age-keygen -pq` at the mint call only. Never add `-pq` to an `age-keygen -y` call (it is an error on every version). Pin every test mint explicitly, keeping a classical fixture via `-pq=false` | `cmd/setup.sh:91` (`_keygen`), `scripts/record-demo.sh:19`, `tests/test_helper.bash:36,38`, `tests/share.bats:16`, `tests/receive.bats:262`, `tests/wizard_interactive.bats:67` | 90% |
| 3 | Gate on **capability**, not version string: `age-keygen --help 2>&1 \| grep -q -- '-pq'` (age 1.3.0 distro builds print `(devel)`, and `_deps_ver_ge` reads `v1.3.1` as 0). sops: keep 3.10.0 as the hard floor; add 3.12.1 as the hybrid floor, enforced for new installs and reported `bad` in doctor only when the store or a public key is hybrid | `lib/deps.sh:34,87`, `cmd/doctor.sh:146-166`, `lib/store.sh:15-20` comment, `tests/deps.bats` | 90% |
| 4 | `_store_recipients` refuses when the two public keys are different classes, when `age-keygen -y age.key` does not equal `age.pub`, or when `age.pub` has more than one line; each refusal names its fix. Doctor row from the encrypted file's own `sops_age__list_N__map_recipient` lines (readable without a key, measured): hybrid / classical / MIXED = bad; `bad` also when `age.pub` is not among them. `classical` is informational until the re-key command exists, and names the interim action | `lib/store.sh:26-33,53`, `cmd/doctor.sh` `check_store` | 85% |
| 5 | Restore reads non-canonically (`stty -echo -icanon min 1 time 0`, line by line until a line contains an identity), extracts with `grep -oE 'AGE-SECRET-KEY-(PQ-)?1[0-9A-Z]+'`, strips `\r`; then repairs the public keys from the restored identity and the store's recipients (§4.8). Add a pty test pasting a full hybrid key file | `lib/restore.sh:22-46` | 85% |
| 6 | `share`: put the recipient's key class inside the single confirm prompt; one informational line when it is not post-quantum (`age1` not `age1pq1`/`age1tagpq1`, `ssh-*`, `github:`); silence age 1.4.0's duplicate warning on share's own age call only; probe `-pq` capability before encrypting to `age1pq1`; shorten the label to `age1pq1…<last 8>` plus fingerprint. Stays a warning, not a refusal, until re-key ships and upstream's default flips | `cmd/share.sh:103-124`, `cmd/pubkey.sh`, `lib/help.sh:114-118` | 75% |
| 7 | Correct the documentation claims in §4.6 and state the scope of the benefit (§1.3, §1.4). Never put a literal identity prefix followed by key-shaped text in the backup README | `SECURITY.md`, `lib/help.sh:157`, `lib/common.sh:56`, `docs/research/colleague-sharing-design.md` (dated correction), `docs/FAQ.md` (addition) | 85% |

Existing classical stores keep working unchanged under these: both of their recipients are classical, so
the one-class guard passes.

Compatibility costs to state in the release notes: a colleague sending to an `age1pq1` recipient needs
age ≥ 1.3.0 (age 1.2.x fails with a raw plugin error); a locked-down Mac with an old age or sops and no
download path now fails the install loudly; CI on Homebrew age 1.4.0 already fails
`tests/headless.bats:198` until item 1 lands.

### Do next: re-key for existing installs

An explicit, attended command that moves an existing store to hybrid keys, in the release immediately
after the do-now set. Judged design (§7): a new top-level verb `rekey` (not `setup --rekey`, which breaks
setup's "never mints a second key" contract and its headless auto-answering; not `rotate`, which every
user-facing text uses for secret values). `rekey --check` is read-only and works headless; the mutating
form refuses in an agent session or without a tty. Verified design constraints:

- Replace **both** keys together (§4.3).
- Recovery-key handoff runs **before** any live change, so declining it changes nothing; re-runs reuse
  the staged keys and never re-mint.
- Re-encrypt plaintext-free: `sops -d | sops --config /dev/null encrypt --filename-override secrets.env
  --age <exact hybrid pair>` into a staged file (measured: exit 0, 2 of 2 hybrid stanzas, identical
  plaintext digest, fresh data key). Never `sops updatekeys`, and not `sops rotate` (§4.4).
- Crash-safe order, relying on sops pooling the key-command and key-file identities: new identity into
  the `0600` file → new public keys and `.sops.yaml` → compare-and-swap the staged store against the live
  store's digest under the store lock (`_store_lock`; the recovery gate runs before the lock is held, so
  a concurrent `add` must be detected, not overwritten) → atomic `mv` →
  verify every stanza is hybrid → repopulate the Keychain (`kc_populate_stdin`) and verify it matches
  `age.pub` → backup.
- Never keep the legacy identity in `age.key` beside the new one: `_store_recipients` joins lines without
  a comma and sops then fails with "invalid checksum".
- Finish by telling the user which secrets were ever pushed by `backup` or sent by `share` under the old
  keys, because only provider-side rotation retires those copies (§1.4).

Cost of the new verb: one word in `AGSEC_VERBS` (`lib/help.sh:12`), about a dozen spec rows, one
dispatcher case, and `tests/help.bats:52-53` moving from eleven commands to twelve.

### Do later, if at all

- Bump the vendored age pin to v1.4.0. Not needed for hybrid support; it would add upstream's legacy-key
  warnings to `share`. Check stderr-sensitive tests first.
- Count backup commits still wrapped to retired recipients and report them in doctor.

## 6. Don't (each would be forcing it)

| Idea | Why not |
|---|---|
| ML-KEM-1024, CNSA 2.0 or pure post-quantum recipients | age has no such recipient; CNSA 2.0 binds only National Security Systems; the X25519 half hedges the lattice half |
| P-384 or RSA recipients as a classical interim | The interim guidance applies where post-quantum is not available. Here it is, in the pinned binary |
| Post-quantum signatures for `share --sign` | Forgery cannot be recorded for later; `receive` does not verify signatures; macOS ships OpenSSH 9.9p2, which lacks the ML-DSA key type |
| Post-quantum TLS requirements for installer downloads or backup pushes | Integrity already rests on SHA-256 pins in the repo; github.com HTTPS negotiates X25519 only and that is GitHub's to change |
| Changing symmetric layers (sops AES-256-GCM, age ChaCha20-Poly1305, Keychain, FileVault) or the egress proxy | No source names them; the proxy is a pure CONNECT tunnel |
| Rewriting or squashing backup history as a default | It cannot undo a copy already taken and destroys restore points |
| `AGE_PQC_REQUIRED` enforcement from the wrapper | Needs age ≥ 1.4.0, breaks `github:` shares, and does not cover the sops store |
| Silent auto-migration of existing stores | Changes key custody and invalidates a human's saved recovery key without their involvement |
| Shipping `age-plugin-pq` for old sops | The resolver already vendors a capable sops |

## 7. Adversarial review

A hostile-reviewer pass ran inside the research wave; its objections are folded into §1.3, §1.4 and §6.
Four challengers then attacked the first draft of §5.

| Challenge | Outcome |
|---|---|
| Red-team of the seven do-now items | None refuted; all seven changed. Four changes were correctness: a filter after `cat` cannot fix the restore hang; a bare-prefix guard refuses every backup after the first; a version-string floor rejects working age 1.3.0 builds and would fail doctor on working classical installs; and the new-Mac restore strand (§4.8) was missing |
| "Do less": fix the guard, pin classical | Refuted. Key class is only free at mint (`setup` never mints a second key), `setup` itself steers users to `backup`, and upstream has named refusing classical encryption as a future default. `-pq=false` needs the same age floor as `-pq` |
| "Do more": re-key in the same release | Held in weakened form: keep it out of this release so the guard fix is not delayed, but bind it to the next one and settle name and mechanism now (done, §5) |
| "Do more": `share` refuses classical recipients | Refuted. Upstream only warns today; every existing public key is classical; `github:` and `ssh-*` have no hybrid form; refusal would push users to paste plaintext |
| Five single-source claims re-run | All held: the 1024-byte canonical-line hang, the foreign `.sops.yaml` failure (plus the worse plaintext case, §4.7), age's Sigsum proofs (the pinned v1.3.1 arm64 digest matches GitHub's asset digest and its proof's leaf signature verifies), sops 3.12.1 as the first usable floor, and Homebrew age 1.4.0 minting hybrid keys by default (`keygen.go@v1.4.0:70`) |
| Re-key design fork | `rekey` verb, 80%; plaintext-free pipe re-encrypt to an exact recipient set, 75%; `sops rotate` refuted by a measured mixed-file outcome |

## 8. Unknowns

- The NSA advisory text was never fetched directly (403); its quotes come from two independent
  secondary sources that agree.
- Which primitive the undisclosed findings affect. The recommendations hold either way: they make key
  type deterministic and close defects that exist regardless.
- age v1.4.0 was not executed here; its behavior is cited from the release notes and tagged source.
  Closed 2026-12-06: the Phase 2 and Phase 3 gates ran the whole suite under the v1.4.0 release binary.
- sops 3.10/3.11 were not executed against a hybrid store; their failure is read from go.mod and issue
  #2057. Closed 2026-12-06 by running the sops v3.10.2 and v3.11.0 release binaries (checksums matched each
  release's `checksums.txt`) against hybrid and classical stores. Neither can encrypt to `age1pq1…` (it is
  taken for an `age-plugin-pq` recipient) or parse an `AGE-SECRET-KEY-PQ-1…` identity (exit 128, "unknown
  identity type"). Worse than expected: one hybrid identity line anywhere in a key source makes that whole
  source unusable, so a classical store fails too. 3.11.0 still decrypts when the classical key comes from a
  separate source; 3.10.2 aborts on any bad source. Both still decrypt and `set` a mixed store with the
  classical key alone, and both fail `rotate`. Hybrid support arrived in sops 3.12.0, and 3.12.1 is its first
  usable release, so the `DEPS_SOPS_PQ_MIN` floor stands. Details:
  `docs/research/post-quantum-review-2026-12-06.md` § Measured interop.
- The bats suites have not been run with hybrid test keys. Expected first failure:
  `tests/headless.bats:198`. Closed in Phase 1: every test mint names its class (`-pq` or `-pq=false`).
- Added and closed 2026-12-06: which other age tools open a hybrid (`mlkem768x25519`) `share` blob. age
  1.3.0+, rage 0.13.0+ (released 2026-12-01) and typage 0.3.0+ implement it natively. rage before 0.13.0,
  pyrage 1.4.0 and other users of the Rust `age` crate 0.12 or older, and Go tools built against
  `filippo.io/age` before 1.3.0 do not. Read from release notes and tagged source (same stanza tag, label and
  Bech32 prefixes, and all three run the C2SP CCTV hybrid vectors), not from a cross-tool decrypt.
