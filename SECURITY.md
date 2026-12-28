# Security model

This document states plainly what `agent-secrets` protects, what it does **not**, and how to report
a problem.

## The names-only guarantee

The tool is built so a secret **value** is never displayed, logged, or written in plaintext outside
the encrypted store. `list` and `doctor` print only names and status. A value crosses a boundary in
exactly two sanctioned places — injected into a launched process's environment (`run`, the wrappers)
and returned to Claude Code's `apiKeyHelper` on demand — and never to a terminal or a log.

## What it protects you from

- **Plaintext sprawl** — one sops+age–encrypted store instead of scattered `.env` files.
- **Secrets in transcripts** — `~/.claude/projects/**/*.jsonl` is treated as secret-bearing; values
  are injected into processes, never echoed, so they don't land there. Retention is kept short.
- **Ambient exposure** — no `launchctl setenv`, no session-wide exports. Injection is per-launch,
  process-scoped, and dies with the process tree. The launched program is not told where the store's key is,
  and a stored `PATH` does not decide which program `run` starts. (It gets back the `SOPS_AGE_KEY_FILE` and
  `SOPS_AGE_KEY_CMD` you had set yourself, if any. It runs as you, so it can still look for the key file.) The
  tool's own processes write no core file while they handle a value; a program started by `run` keeps the limit
  you set, so if you switched core files on, its crash can write its environment to disk.
- **At-rest theft** — the store is encrypted; the age key sits in the login Keychain on a FileVault
  volume, with a `0600` file fallback for resilience against Keychain regressions.

## The honest ceiling (what it does NOT do)

- **All-or-nothing blast radius.** Anything running as your user that can read the age key can
  decrypt the entire store — the same ceiling a password-manager vault has. Per-secret isolation is
  not provided.
- **Same-machine supply chain.** A malicious `postinstall` script in a dependency runs *as you*,
  inside the trust boundary. The design mandates `ignore-scripts` and sandboxed installs to bound
  this, and the canary to detect a whole-store sweep — but a package that survives to runtime still
  executes with the injected environment. This is bounded and detected, not eliminated.
- **Toolchain provenance (no-Homebrew install).** When neither Homebrew nor an existing copy is
  present, the installer downloads `age`, `sops`, and `jq` as static binaries and verifies each
  against a **SHA-256 digest pinned in `lib/deps.sh`** (fail-closed — a mismatch aborts, and a custom
  `AGENT_SECRETS_DEPS_BASE_URL` mirror cannot substitute a different binary because the pin, not the
  mirror's own checksum file, is the check). Honest ceiling: those pins are the maintainer's assertion
  of the correct bytes. `sops`/`jq` publish upstream checksums (and cosign/attestation) the pins were
  cross-checked against. `age` publishes no checksum file, but its releases from v1.3.1 on carry a
  Sigsum transparency-log `.proof` per asset; the pinned v1.4.0 digests (arm64 and amd64) match GitHub's
  published asset digests and verify against their Sigsum proofs with `sigsum-verify` v0.13.1 and the key in
  age's SIGSUM.md (checked 2026-12-06).
  A downloaded unsigned Go binary runs because `curl` sets no `com.apple.quarantine` xattr (Gatekeeper
  is never consulted); a binary-allowlisting agent (Santa/EDR lockdown) will block it — as it would a
  Homebrew bottle — and the installer fails loud rather than working around it.
- **No free-tier audit trail.** The $0 design has no per-access log. Detection rests on the in-store
  canary, firewall egress logs, and short secret-rotation windows. A real audit trail requires the
  paid upgrade path (1Password Business Events API).
- **Exfiltration via an allowed host.** The egress allowlist (below) and any system-wide firewall
  bound where a compromised agent can send data, but cannot stop exfiltration through a host the agent
  legitimately needs — nor a client that ignores `HTTPS_PROXY` and opens a raw socket. This is why
  detection (the canary) is paired with the bound.

## Machine-wide agent discovery — advisory, and why MCP is not shipped

The installer can (opt-in) write a short **advisory** rules block into the machine-wide instruction
files coding agents read (`~/.claude/CLAUDE.md` for Claude Code + VS Code Copilot; the tool's own file
for Codex/Gemini/Zed/Cline). Treat this honestly:

- **It is advisory, never the guarantee.** The rules *make an agent aware* of `agent-secrets`; prose
  adherence is probabilistic, not enforced. The **encrypted store + the custody of its age key (login Keychain, or the
  `0600` FileVault-backed file) are the sole security invariant** — the discovery file is a defense-in-depth affordance.
- **An instruction file is not inert data.** It is latent instructions a capable agent executes at the
  user's full privilege, and it is **bidirectional** — an attacker who can write as you can also author
  hostile standing orders. Mitigations shipped: every block is **abs-path-pinned** (an agent invokes the
  real binary, not a `PATH` impostor), carries a **self-guard** (inert if synced to a machine without the
  tool), and an invisible **version+integrity marker** so `agent-secrets doctor` flags a **tampered** or
  hidden-Unicode-laced block (a `bad` row that flips the exit code), distinct from a benign version
  **stale**. Writes are never silent, and reversible. On the interactive (wizard) path they are opt-in:
  the installer offers them after setup, per-file consented (each file named + previewed). On the
  headless path (an agent session, CI, no terminal, or `--headless` / `--import-env`) setup writes
  them by default and names each file as it writes it; `--no-discovery` skips them. (`curl | bash` at
  a terminal reattaches to the terminal, so it takes the interactive path.)
- **Managed fleets:** on an org/MDM-managed machine the installer **defers** and writes nothing — the
  machine-wide invariant belongs in the managed-policy tier your IT deploys. See
  [docs/enterprise-deployment.md](docs/enterprise-deployment.md).

### MCP is intentionally NOT shipped by default

`agent-secrets` ships **no MCP server** in the one-command install — a deliberate security decision, not
an omission:

- **Config-time registration is itself the RCE primitive.** Registering *any* command in an MCP client
  config (`~/.cursor/mcp.json`, VS Code `mcp.json`) maps directly to subprocess execution regardless of
  what the server returns — so a "names-only" server does not shrink the surface that matters. Proven
  live by **CurXecute (CVE-2025-54135)** — prompt-injection writes `mcp.json` and executes before you can
  reject — and **MCPoison (CVE-2025-54136)** — trust is bound to the server *name*, not its contents, so
  an approved entry can be swapped for a malicious payload and silently re-executed. The vendor treats
  the config→exec mapping as *expected*, so it is a permanent architectural property, not a patchable bug.
- **Additional surfaces:** a persistent stdio server is a long-lived process EDR/allowlisting flags; and
  settings-sync/git propagation of the command reference plants a pre-approved, hijackable entry on other
  machines. The gain (file-automated Cursor discovery) is already covered advisorily by the clipboard
  path. The trade is wrong under lockdown.

If an org wants an agent-secrets MCP surface, treat it as a **governed, allowlisted** server deployed
deliberately — never a default.

## Detection: the in-store canary

The store seeds one plausibly-named **decoy** secret. It ships **INERT** — it provides breach
detection only once you **arm** it by replacing the placeholder value with a real tripwire token
(e.g. a [canarytokens.org](https://canarytokens.org) honeytoken bound to your own alert channel):
run `agent-secrets add AWS_BACKUP_ACCESS_KEY_ID` and paste your token (`doctor` reminds you with that
command until you do).
Once armed, any process that decrypts the whole store and *uses* what it found trips your out-of-band
alert. It is listed in the manifest among the real entries on purpose, so a manifest-guided
exfiltration loop grabs it first. `doctor` reports `attn` while it is still the unarmed placeholder.

## Bounding: the egress allowlist

`run` (and the `claude-agent` / `cursor-agent` wrappers) can bound where the child sends data. Add
hosts to `~/.config/secrets/egress.allow` (one `host`, `host:port` — scoped to that port — or `*.suffix` per line); `run`
then starts a small **CONNECT proxy in core Perl** (`/usr/bin/perl` — always present on macOS, no CPAN,
corporate-safe) on a random loopback port and sets the child's `HTTPS_PROXY`/`HTTP_PROXY` so
proxy-honoring clients can reach **only** allowlisted hosts — everything else gets `403`. It is
**opt-in**: with no allowlist, `run` behaves exactly as before (no bound is invented behind your back),
and `--no-egress` (or `AGENT_SECRETS_NO_EGRESS=1`, no other value) skips it for a tool that breaks behind a
proxy. An existing `HTTPS_PROXY` is deferred to; one set only as `HTTP_PROXY` or `ALL_PROXY` is replaced, with
a `WARN`. A rule that can never match (a URL, a path, an IPv6 address) is named in a `WARN` and allows nothing.
Plain HTTP passes one request per connection, so each request is judged by its own host, and the server is told
that host whatever the client's `Host`, `Forwarded` or `X-Forwarded-Host` header says. A request whose target or
body length is unclear is refused, and `Proxy-Authorization` is not passed on. (Inside an HTTPS tunnel the proxy sees nothing after the
`CONNECT` target, so a server shared by many sites can still be asked for another one.) The proxy ends with its
`run`, also when that is killed.

How a rule is read:

- **By name, not by address.** Case does not matter, and one dot at the end of a name changes nothing, in a rule or
  in a request. An IPv4 address matches only when written the same way. The proxy connects to whatever address the
  allowed name resolves to, private and loopback ones included, so allow only names whose DNS you trust.
- **A redirect is a new request** and is judged again.
- **An edit counts from the next connection on**, in a run that has already started too. If the file is deleted,
  emptied or unreadable during a run, nothing more is allowed. A program you run can edit the file, as you can.
- **A file with no rule in it is no allowlist**: a `run` started then has no bound. `doctor --gates` says so.
- **`127.0.0.1` and `localhost` are not bounded** (`NO_PROXY`), so a forwarder listening there is a way out.

**Honest ceiling.** This is a bound, **not a kernel jail.** It constrains clients that honor
`HTTPS_PROXY` (curl, git, most SDKs); a process that ignores the proxy environment or opens a raw
socket bypasses it entirely. That residual case is *why* the bound is paired with the canary — the
allowlist shrinks the easy egress paths, and the canary detects a sweep that takes another route.
`doctor --gates` reports gate `(e)`: the allowlist (active / rules) plus any system-wide firewall app
(LuLu / Little Snitch) as a defense-in-depth layer.

**Degradation is fail-open at start, fail-closed after.** An `egress.allow` that exists but cannot be read
stops `run`: it is a request for a bound whose rules are unknown. If the proxy cannot *start* (`/usr/bin/perl`
missing, a loopback bind failure, no answer within 30 seconds), `run` prints a `WARN` to stderr and runs the child **without** the
bound rather than refusing to run — deliberate: the allowlist is a bound, not an availability gate, and
an agent mid-task should not be bricked by a degraded environment. Once started, a proxy that dies
mid-run leaves proxy-honoring clients pointed at a dead loopback port — they get connection-refused,
not open egress. If you need start-failure to be fatal, gate the run yourself on `doctor --gates`.

## Sharing (`share` / `receive` / `pubkey`)

Sending a secret to a colleague inherits the same honest-ceiling discipline — here is exactly what it
does **not** buy you:

- **No offline revocation or ephemerality.** A `share` blob is `age`-encrypted to the recipient's key;
  once they `receive` it, they hold a durable copy. Nothing in this tool can reach out and unshare it.
  **Rotating the secret at the provider is the only revocation** — the shared copy simply stops
  authenticating. There is no expiry, no "burn after reading."
- **Sender authentication is opt-in — and, in v0.1, emit-only.** A plain blob proves *nothing* about
  who produced it; an unsigned `receive` is trusting whoever pasted the text (it says so loudly:
  "sender unverified"). The digest covers the envelope's **name and ciphertext**, and `receive` refuses
  one whose digest does not match, but it is 48 bits and unkeyed: it catches an **accidental**
  change, and it can **never** catch substitution — an attacker who swaps the blob or the name swaps the
  digest with it. When the sender's identity matters, `share --sign` attaches a detached `ssh-keygen -Y sign`
  signature over the **whole envelope**: name, digest and ciphertext. **`receive` does not auto-verify it
  in v0.1** — the recipient saves the block to a file, verifies it **manually** with the command in their own
  `agent-secrets receive --help` (not one pasted beside the envelope, which its relay could change), against their own `allowed_signers` roster, and then receives **that same file**.
  That opt-in sidecar is the sole offline defense against substitution.
- **Envelopes made by 0.1.4 and earlier (`SHARE v1`) do not cover the name.** Their digest and signature
  cover the ciphertext alone, so whoever relays one can change its name and both still check out. `receive`
  still reads them, says so, only warns when their digest does not match, and applies the name rule below. A v1 signature does not verify under the v2
  namespace (`share-v2@agent-secrets`), and an envelope that was signed as v2 cannot be passed off as v1
  with its signature intact. An older `receive` refuses a v2 envelope: the recipient needs 0.1.5 or later.
- **A received secret's name and value are not trusted.** The sender chooses both, and `run` sets the name as
  an environment variable for every program it starts. Many variables make a program run, load or connect to
  something, and some programs act on the value too: `make` runs a `$(…)` it finds in the environment, and
  a value pasted into `https://TOKEN@host/…` or `postgresql://app:PASSWORD@host/…` can bring its own host. So
  `receive` stores a secret without asking only when both are plain:
  - the name is shaped like a credential: all upper case, ending in `_KEY`, `_KEY_ID`, `_TOKEN`, `_SECRET`,
    `_PASSWORD`, `_PASSPHRASE`, `_PASS` or `_PAT`;
  - the value has only the characters tokens use: letters, digits and `. _ ~ + / = : -`. If it has a `/`, what
    comes before the first one must have a letter and no dot or colon, and must not be a `0x` number.

  Anything else is stored only when you type the name at the terminal, and `--yes` refuses it. A name known to
  be a setting is refused outright, `--rename` included. That refusal list is a convenience and is not
  complete; the two shape rules do the work. They remove the ways we know a plain-looking secret can steer a
  program, and they cannot promise there is no other.
- **Secrets received by 0.1.4 and earlier did not pass those checks.** `run` and the wrappers do not start
  while the store holds a received name known to be a setting, and `doctor` names it. `doctor` also lists other
  received names that are not credential-shaped, for you to judge; `run` still passes those on, and old values
  are not checked. All of this reads the manifest's record of where a value came from, which `backup` and an
  `uninstall` that keeps the store both strip.
- **What the checks do not cover.** A plain token under a credential name can still be the sender's own
  account: your program then acts there, and some tokens also choose the server (a Sentry token carries its
  URL) or supply cached build output (an Nx Cloud token). Receive secrets only from people you trust with that.
  `add`, `setup --import-env` and a restored store accept any name and value, because you chose those.
- **No delivery proof.** The tool cannot tell you the blob arrived, was received once, or was received
  by the intended person. Delivery and its confidentiality in transit are the paste channel's problem.
- **The manifest becomes a values-free social graph.** `share` records the recipient key's
  **fingerprint**, a direction and a date; `receive` records that the secret came from a peer, and whether you
  typed its name. Neither records a value. That leaks *relationships* —
  who you shared which named secret with — even though it never leaks the secret. It is purged with the
  rest of the manifest on `uninstall`, **including keep-mode** (the store may be kept; the relationship
  graph is not).
- **The canary is hard-refused in both verbs.** You cannot `share` the decoy honeytoken and a `receive`
  cannot overwrite or import it — a hard error, never a confirm-through — so the detection guarantee
  can't be defeated or defused through the sharing path.
- **Both verbs require a real controlling terminal** (except `receive --yes`, which asks nothing and refuses
  whatever would need an answer). `share` (which extracts a plaintext value) and
  `receive` (which confirms an import) each demand a genuine tty for their confirm — the gate tests
  `[ -t ]` on the opened fd, not mere file-openability, so a *compliant* agent or an unattended pipe
  with no terminal cannot slip the boundary and print ciphertext into a transcript. The file-based
  `AGSEC_CONFIRM_SRC` seam is honored **only** under `AGSEC_TEST_CONFIRM=1` **and** a synthetic
  `AGENT_SECRETS_HOME` (canonicalized to a directory that is not your real `$HOME`), so it steers a test
  bypass onto a throwaway store rather than your real one. **The honest ceiling still governs and is the
  real story:** an attacker who already runs as you — who can set env vars and invoke the binary — can
  read the whole store directly from the age key, so *no* gate in a "runs-as-you" tool is a boundary
  against them, and this one does not pretend to be. What the tty check actually buys is stopping the
  *accidental / no-tty / compliant-agent* exfil-to-transcript path, the vector the sharing design is
  built to defend; deliberate exfiltration by a process that fully controls your environment is out of
  scope for every control here (see the honest-ceiling section above).

## Custody and recovery

The bootstrap age key is custodied behind one selector script with two paths. Every `setup` —
attended or headless — populates the login Keychain **over a pipe**: the `AGE-SECRET-KEY` line is
read from the `0600` file in-process and handed to `security -i` on stdin, so it is never in `ps`,
on the clipboard, or on a terminal (primary custody; prompt-free thereafter). If that write does not
take, custody stays on the `0600` FileVault-backed file — a normal, `doctor`-tracked state shown as
"file custody", fully supported, not an outage; `setup --keychain` retries. Only the test mode
(`AGENT_SECRETS_UNATTENDED`) deliberately skips the Keychain. Key rotation is event-driven, not
scheduled: `agent-secrets rekey` (attended) replaces both keys and re-encrypts the store; `rotate` stays
a reserved, refused verb. A manifest `rotate_by` row tracks when to rotate each **secret** at its
provider, not the key. Your **recovery key** (a second age
recipient) is what makes a full-machine restore possible — the `agent-secrets setup --restore` path
(paste the saved key over a restored store copy) and the documented restore drill verify it.

**A restore does not trust the backup's list of keys.** `sops` does not authenticate the recipients a file
names, so whoever can write the copy you restore (the backup repository) can add their own public key to
it. When the restored store names any key besides the one you restored with, `setup --restore` asks you to
paste the recovery key you saved, keeps only the key that matches it, and re-encrypts the store. With no terminal, an agent
session, an empty answer or a mismatch, every other key is left out: the store is encrypted to the
restored key alone, before any `add`. This holds even if a `recovery.pub` is already there, since it may have
come with the same copy. The pasted key is read hidden and is never on argv, in the output or in a file. A
store left with no recovery key gets a `recovery key` row in `doctor`. What a changed copy already gave
away stays given away: rotate those secrets at their provider.

An attended setup offers to save the recovery key off-machine on the spot; a headless setup **keeps it on disk**
(`0600`, beside the primary) and `doctor` reminds until a human runs `setup` and proves the save.

### Headless setup inside an agent session

`setup` used to refuse inside a coding-agent session because the wizard put key material on the
clipboard and read a secret from a hidden prompt, and an agent's pty is transcript-captured. The
headless mode has neither: keys are minted to files, the Keychain takes its key over a pipe, a first
secret enters only via `--import-env` from a variable already in the caller's environment (the value
moves `${!NAME}` → pipe → store, never argv), and the output is names, paths and status. Nothing in
that path reaches a file descriptor the harness records, so the refusal's premise is gone and an agent
may run it. `share` keeps its refusal: it extracts a plaintext value by design.

## Post-quantum keys — what they protect, and what they do not

A new store gets **post-quantum hybrid** keys (ML-KEM-768 + X25519, `age1pq1…` recipients), chosen by
`setup` itself rather than by whichever `age` is on `PATH`. `doctor` shows the store's key class.

- **What they protect:** copies of the ciphertext that leave the Mac **without** the private key — the
  `backup` repository and `share` blobs pasted into chat. Those are what an attacker can record now and
  try to decrypt later with a quantum computer ("harvest now, decrypt later").
- **What they do not:** the local store. The `0600` key file and the Keychain item sit beside the
  ciphertext, so anything that can read the store can read the key (the honest ceiling above), whatever
  the key class. Nor do they change the symmetric layers (sops AES-256-GCM, age ChaCha20-Poly1305).
- **Recorded copies stay what they were.** A backup commit or share blob made under classical (X25519)
  keys stays X25519-wrapped forever; re-encrypting the store later does not reach it. **Only rotating the
  secret at its provider retires a copy that already left.** A store created before post-quantum keys
  keeps working unchanged on classical keys; `doctor` names it, and `agent-secrets rekey` moves it.
- **`rekey` is attended.** It refuses inside an agent session and without a terminal (`rekey --check`
  is read-only and works anywhere), because it invalidates a recovery key a human saved: nothing live
  changes until the new one is proven saved, and that proof is recorded before the staged copy of the key
  is deleted, so a run killed in between resumes with the key you just saved. It re-encrypts from
  plaintext over a pipe (no plaintext file)
  to exactly the new pair, never `sops updatekeys` (which keeps the old data key) nor `sops rotate` (whose
  removal list keeps any recipient it was not told about). The swap runs under the store lock and resumes
  after a crash; the previous key stays in `age.key.legacy` for `--rollback` until `--finish`. It ends by
  naming the secrets that already left under the old keys.
- **Never mixed.** A store's two keys must be the same class: a classical key beside a post-quantum one
  would open the store alone, so `add` refuses that set.
- **Sharing.** `share` names the recipient's key class in its confirm and notes a classical recipient
  once; it does not refuse one. A colleague sending to your `age1pq1…` key needs `age` 1.3.0 or later.

## Reporting a vulnerability

Please report privately (open a **draft security advisory** on the repository, or email the
maintainer) rather than a public issue. **Redact first:** never paste a real secret value, secret
name set, username, hostname, or path. Run `agent-secrets doctor --redact` and share that output —
it is designed to be safe to paste: secret names are replaced by numbers and the backup repository is left
out, never printed as a digest, which could be matched against a list of likely names. It does still say
whether `ANTHROPIC_API_KEY` is stored, and which tools are installed.
