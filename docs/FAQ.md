# FAQ

### I don't write code — is this for me?

Yes. If you use Claude Code or Cursor, this keeps your application programming interface (API) keys safe without you ever editing a file
or knowing a format. The setup wizard asks one plain-English question at a time, shows you every
change before it makes it, and can undo everything with one command. You never type or see a secret
value on screen.

### What if I lose my Mac, or the key?

During setup the tool creates a **recovery key** in addition to your main key and encrypts your store
to both. Save the recovery key where you keep important things (a password manager, or a printed
sheet in a safe). To restore on a new machine: install the tool, copy your backed-up encrypted store
into place (`~/.config/secrets/secrets.env`), run `agent-secrets setup --restore`, and paste your
saved key — your store decrypts. (There's a tested "restore drill" for exactly this.)

If the store is also encrypted to a second key, restore asks you to paste the **recovery key you saved**,
and keeps the second key only if it matches. Anyone who can change your backup could have put their own
key there. If you press Enter twice, paste something else, or run it with no terminal, that key is left out and
the store is encrypted to the key you restored with alone. If you restored with the recovery key itself,
just press Enter twice: the second key should be your old Mac's. To keep a recovery key that was left out, copy the
backup into place again before you add anything, run the restore in a terminal, and paste it.
`agent-secrets doctor` shows a "recovery key" line while the store has none.

### Do I need to back up my store?

Yes — keep one off-machine copy. The easy path: **`agent-secrets backup`** pushes your **encrypted**
store (ciphertext only — never your age private key) to a private GitHub repo via `gh`, so a lost or
dead Mac stays recoverable. `agent-secrets doctor` reports whether that off-machine copy is configured.
Prefer to do it by hand? Keep a copy of `~/.config/secrets/` somewhere safe. Either way, restore on a
new machine with `agent-secrets setup --restore` and your password-manager-saved key. Losing **both**
the store and your key means the secrets are unrecoverable — which is the point: no one else can read
them either.

### Why does my Dock Cursor not have my secrets?

On purpose. Launching Cursor from the Dock (or `open -a`) is the **secret-free** interactive mode.
Agent work that needs secrets goes through the `cursor-agent` command, which injects them just for
that launch. If you run `cursor-agent` while a Dock Cursor is already open, it will tell you to quit
that one first — otherwise the new secrets wouldn't reach the running app.

### Corporate machine, firewall, or air-gapped?

If your network filters egress (Cisco Umbrella, Zscaler, a TLS-inspecting proxy), give IT this
**allowlist** — every host the installer touches:

| Host | Why |
|---|---|
| `raw.githubusercontent.com` | fetches `install.sh` |
| `github.com`, `objects.githubusercontent.com` | the pinned release tarball **and** the pinned `age` / `sops` / `jq` static binaries (all GitHub Releases 302-redirect to `objects.githubusercontent.com` — allow it, not just `github.com`) |
| `github.com/Homebrew`, `formulae.brew.sh`, `ghcr.io` | **only if Homebrew is already installed** — an accelerator. The installer needs no Homebrew and no `sudo`; without brew it uses the pinned downloads above. |
| `canarytokens.org` | runtime only, and only if you arm the in-store canary with a token you mint there |

**No Homebrew, no `sudo`.** The toolchain (`age`, `sops`, `jq`) is resolved without admin: any
copy already on your `PATH` is reused, Homebrew is used only if it's already present, and otherwise the
installer downloads **pinned, SHA-256-verified** static binaries into `~/.agent-secrets/vendor/`. If a
strict binary-allowlisting agent (Santa / EDR in lockdown) blocks un-notarized binaries, it blocks
Homebrew bottles too — ask IT to allowlist the tools, or place them on `PATH` yourself and re-run.

**Proxy + TLS inspection work with no changes:** `install.sh` uses `curl`, which honors
`HTTPS_PROXY` / `HTTP_PROXY` / `NO_PROXY`; and as long as your corporate root CA is trusted (Jamf/MDM
installs it into the System keychain) system `curl` validates the inspected TLS transparently — set
`CURL_CA_BUNDLE=/path/to/corp-ca.pem` only if it is not.

**Internal mirror / air-gapped (no public egress):** mirror the release assets (`install.sh` +
`agent-secrets-<tag>.tar.gz` + `.sha256`, under a `releases/download/<tag>/` path, where `<tag>` is
the `AGSEC_PINNED_TAG` set near the top of that `install.sh`) onto your
internal Git / Artifactory / Nexus, fetch `install.sh` from there, and point it back at the mirror.
To also mirror the toolchain, host the `age` / `sops` / `jq` release assets under the same
`<org>/<repo>/releases/download/<tag>/` layout and set `AGENT_SECRETS_DEPS_BASE_URL`:

```sh
AGENT_SECRETS_BASE_URL=https://git.internal.example/mirror/agent-secrets \
AGENT_SECRETS_DEPS_BASE_URL=https://git.internal.example/mirror \
  bash install.sh
```

The installer verifies each downloaded dependency binary against a **pinned SHA-256** regardless of
source, so a mirror can't substitute a different binary. The release tarball is checked against the
digest baked into a released `install.sh`; an `install.sh` with no baked digest checks a mirror's
tarball only against the mirror's own `.sha256`, which proves transport integrity, not tamper
evidence. `AGENT_SECRETS_DEPS_NO_BREW=1` forces the pinned downloads even when Homebrew is present.

`AGENT_SECRETS_INSTALL_URL` sets where a run under `sh` re-fetches `install.sh` before re-running it
under `bash`. That re-fetched copy runs **unverified**: the installer is itself the trust root, so
pointing this variable elsewhere replaces the trust root with whatever that URL serves. Set it only
to a mirror you control as tightly as the release itself.

**Never put credentials in a mirror URL** (`https://user:token@…`): a URL can end up in shell
history, process listings and logs. If your mirror needs authentication, put it in `~/.curlrc` (or
`$CURL_HOME/.curlrc`) with a `netrc` line, and the credentials in `~/.netrc`, because `install.sh`
passes no `--netrc` of its own.

Get IT/security approval first; keep your store + manifest on the **internal** git host (names-only
is still internal-sensitive); and note that corporate endpoint detection and response (EDR) or an
egress proxy may already provide a network bound — if so, integrate with it rather than double-building.
agent-secrets also ships its own opt-in, process-scoped bound: add hosts to `~/.config/secrets/egress.allow`
and `run` routes the child's HTTP(S) through a loopback allowlist proxy (core Perl, no extra installs).

### Does Touch ID work?

The login Keychain read is prompt-free for the normal logged-in, screen-locked case, so agents run
without interruption. Touch ID / password prompts appear only in the situations macOS itself gates
(some post-reboot and cross-user cases). If the Keychain path ever fails, custody falls back to the
`0600` key file automatically and `doctor` reports "degraded (file custody)".

### How do I send a secret to a colleague?

**First ask whether you have to.** The best "share" is no share: most services (GitHub, cloud CLIs,
Anthropic) can issue a per-person credential, so your colleague mints their own scoped key that you
can't leak and the provider can revoke. Only when a value genuinely has to travel do you reach for
the last rung: your colleague runs `agent-secrets pubkey` and gives you their `age1…` recipient
string; you run `agent-secrets share <NAME>`, pick their key, and confirm on the terminal; the tool
prints a fenced blob. Send them that whole block (chat, ticket, wherever). They paste it into
`agent-secrets receive` and eyeball the digest read-back against the one you read aloud. If the name does
not look like a credential (`DATABASE_URL`, say), `receive` asks them to type it before it is stored —
the secret lands in their store having never been shown or written to a plaintext file.

### Why can't I recall a shared secret?

You can't — there is no "unshare." Once a colleague has `receive`d the blob they hold a durable,
decryptable copy, and nothing offline can reach into their machine to revoke it. The only real
take-back is to **rotate the secret at the provider**: re-issue the token, and the copy you shared
simply stops authenticating. Treat every share as permanent until you rotate.

### The recipient doesn't have agent-secrets — how do they open it?

They install it (the one-line installer, which runs setup itself — in a terminal as the wizard,
inside a coding-agent session headless), then `agent-secrets receive` **in Terminal.app** and paste
your blob. **Do not** talk them through `age -d` into a plaintext
file — that dumps the decrypted secret straight to disk, exactly the leak this tool exists to
prevent. `receive` decrypts only into a private `0600` temp inside the encrypted-config dir that is
removed the instant the value lands in their sops store (on a FileVault volume `rm` gives cryptographic
erasure) — no durable plaintext file to forget, and nothing in their scrollback, stdout, or argv.

### Are my secrets safe against a quantum computer?

For the copies that matter, yes on a new install. `setup` gives a new store **post-quantum hybrid**
keys (ML-KEM-768 + X25519, an `age1pq1…` public key), whichever `age` version you have. That protects
the copies that leave your Mac without the key: your `backup` repository and any `share` blob sitting in
chat history. It changes nothing for the store on your Mac, where the key sits beside the ciphertext.

Five things to know:

- **A store made before this keeps classical keys** and works exactly as before. `agent-secrets doctor`
  shows which you have. To move it, run `agent-secrets rekey` in a terminal: you save one new recovery
  key, and nothing changes until that save is proven. Keep your old recovery key; it still opens backups
  made before the move.
- **A copy already made under classical keys stays classical.** Old backup commits and blobs you already
  sent cannot be re-encrypted after the fact. If one of those secrets matters, rotate it at the provider:
  that is the only thing that retires a copy that already left.
- **Sending to a post-quantum key needs `age` 1.3.0 or later** on the sender's Mac (agent-secrets
  installs it). `share` tells you when the person you are sending to has a classical key; it still sends.
- **Opening a blob sent to a post-quantum key** needs `age` 1.3.0+, `rage` 0.13.0+ or typage
  (`age-encryption` on npm) 0.3.0+. Older `rage`, `pyrage` 1.4.0 and other tools built on the Rust `age`
  crate 0.12 or older cannot open it. One blob cannot mix the two key kinds, so a colleague on such a tool
  needs a separate share to a classical key.
- **A post-quantum store needs `sops` 3.12.1 or later.** sops 3.10 and 3.11 cannot read it, and if their
  key file (or `SOPS_AGE_KEY_CMD` output) holds even one post-quantum identity line, they stop reading
  classical stores too ("unknown identity type"). agent-secrets installs a current sops.

### How do I remove everything?

`agent-secrets uninstall` — it reverses every recorded change and then asks whether to keep or delete
your encrypted store and keys. Add `--dry-run` to preview the full plan first.
