# Post-quantum readiness — research and recommendations (2026-12-05)

Status: research complete; recommendations adversarially reviewed (§7). Implementation plan:
`docs/plans/post-quantum-keys-plan.md`.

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
key. `sops rotate` writes in place non-atomically (getsops/sops #2359); the `store_add` path is atomic.

### 4.5 Restore prompt breaks on a pasted hybrid key file

`lib/restore.sh:25` asks for "all lines" and reads with `cat` on a canonical tty. macOS caps a canonical
line at 1024 bytes; the hybrid key file's 1973-char comment line stalls the paste and drops the identity
line after it (reproduced in a pty harness). Pasting only the 77-char identity line works, and that is
what the recovery handoff copies (`cmd/setup.sh:160`).

### 4.6 Documentation that is now wrong or over-claims

- `SECURITY.md:174-175` promises 180-day key rotation "tracked by a `rotate_by` row". `rotate_by` is per
  secret; no age-key rotation exists, and `rotate` is a reserved, refused verb.
- `lib/help.sh:157` and the backup README text (`cmd/backup.sh:108`): "safe even if the repo leaks" needs
  the key-type qualifier and the recorded-history caveat.
- `SECURITY.md:38` says age publishes no signed checksums; the v1.3.1 and v1.4.0 releases carry Sigsum
  `.proof` assets.
- `docs/research/colleague-sharing-design.md:611-613` rejected hybrid sharing because "the ≤180-day
  rotation window already bounds HNDL exposure". Upstream has since made hybrid the default and warns on
  every legacy recipient; that premise needs a dated correction.

## 5. Recommendations

### Do now (one release)

| # | Change | Sites | Conviction |
|---|---|---|---|
| 1 | Widen every private-key guard to `AGE-SECRET-KEY-` and add a backup-guard test | `cmd/backup.sh:97`, `.github/workflows/ci.yml:41`, `tests/headless.bats:198`, `tests/backup.bats` | 95% |
| 2 | Mint both keys with explicit `age-keygen -pq`, so key type never depends on PATH | `cmd/setup.sh:91,108`, `scripts/record-demo.sh:19`, `tests/test_helper.bash:36-39` | 85% |
| 3 | Version floors: `DEPS_AGE_MIN=1.3.0` (strip the `v`), `DEPS_SOPS_MIN=3.12.1`; doctor toolchain rows follow | `lib/deps.sh:34,87`, `cmd/doctor.sh:148-163`, `lib/store.sh:15-20` comment, `tests/deps.bats` | 85% |
| 4 | One key class per store: refuse a mixed set when building recipients; doctor row reading the encrypted file's own `sops_age__list_N__map_recipient` lines with three states (hybrid / classical / MIXED = bad) | `lib/store.sh:26-33,53`, `cmd/doctor.sh` `check_store` | 85% |
| 5 | Restore asks for the `AGE-SECRET-KEY-…` line only and filters input to it | `lib/restore.sh:25-28` | 80% |
| 6 | `share`: say plainly when a recipient is classical (`age1` not `age1pq1`, `ssh-*`, `github:`), and shorten the 1959-char label in the confirm line | `cmd/share.sh:103-117`, `lib/help.sh:114-118` | 70% |
| 7 | Correct the four documentation claims in §4.6 and state the scope of the benefit (§1.3, §1.4) | `SECURITY.md`, `lib/help.sh:157`, `cmd/backup.sh:108`, `docs/research/colleague-sharing-design.md`, `docs/FAQ.md` | 85% |

Existing classical stores keep working unchanged under these: both of their recipients are classical, so
the one-class guard passes, and the doctor row reports `classical` as attention, not failure.

### Do next: re-key for existing installs

An explicit, attended command that moves an existing store to hybrid keys. Verified design constraints:

- Replace **both** keys together (§4.3).
- Crash-safe order, relying on sops pooling the key-command and key-file identities: new identity into
  the `0600` file → new public keys and `.sops.yaml` → re-encrypt from plaintext through the `store_add`
  path (fresh data key, atomic `mv`) → verify every stanza is `age1pq1` → repopulate the Keychain
  (`kc_populate_stdin`) and verify it matches `age.pub` → recovery-key handoff → backup.
- Never keep the legacy identity in `age.key` beside the new one: `_store_recipients` joins lines without
  a comma and sops then fails with "invalid checksum".
- Finish by telling the user which secrets were ever pushed by `backup` or sent by `share` under the old
  keys, because only provider-side rotation retires those copies (§1.4).

Open design choice: the command's name and home. `rotate` is reserved for v0.2 (`lib/help.sh:243`),
`tests/help.bats:52` asserts eleven commands, and `setup` promises never to mint a second key.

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
A red-team pass against this document's recommendations is recorded below.

<!-- red-team results appended after verification -->

## 8. Unknowns

- The NSA advisory text was never fetched directly (403); its quotes come from two independent
  secondary sources that agree.
- Which primitive the undisclosed findings affect. The recommendations hold either way: they make key
  type deterministic and close defects that exist regardless.
- age v1.4.0 was not executed here; its behavior is cited from the release notes and tagged source.
- sops 3.10/3.11 were not executed against a hybrid store; their failure is read from go.mod and issue
  #2057.
- The bats suites have not been run with hybrid test keys. Expected first failure:
  `tests/headless.bats:198`.
