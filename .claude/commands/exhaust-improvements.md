---
description: Exhaustive multi-lens security and correctness review of agent-secrets (plan reconcile, the repo's own gates, a first-principles security pass, grok-wiki, Cloudflare security-audit, Codex Security, a cross-vendor hunt), adversarially verified into one ranked backlog. Thin adapter over the maintainer's canonical command.
argument-hint: "[all|gather-only|consolidate|<lens-name>] [--implement-safe|--plan-only]"
allowed-tools: ["Bash", "Glob", "Grep", "Read", "Edit", "Task", "Skill", "Workflow"]
---

# /exhaust-improvements — agent-secrets adapter

**The method is not here.** It is the maintainer's canonical `/exhaust-improvements` command, kept
outside this repository. This file holds only what differs for agent-secrets: the stack, the gates,
the landing policy and the landmines.

## What differs here

- **Stack:** a bash 3.2-compatible shell CLI for macOS (`bin/`, `cmd/`, `lib/`, `install.sh`,
  `scripts/`), one core-Perl CONNECT proxy (`lib/egress-proxy.pl`), `sops` + `age` for the store.
  Node is used only to render diagrams. No React, no Next.js, no web server: the React, Next.js and
  composition lenses do not apply.
- **Dedup ledger:** `docs/plans/IMPROVEMENT_LEDGER.md`. Also dedup against
  `docs/plans/v0.1-audit-findings.md` (49 findings, adjudicated and remediated) and the threat model
  in `SECURITY.md`: a documented ceiling there is by design, not a finding.
- **Lens C (the repo's own gates)** is what CI runs (`.github/workflows/ci.yml`): `shellcheck` over
  `bin cmd lib scripts install.sh`, `scripts/telemetry-gate.sh`, `bats -r tests`,
  `npm run diagrams:check`, and the asset checks.
- **Security surface:** secret values and the age private key in transit (`add`, `run`, the
  wrappers, `apiKeyHelper`, `share`, `receive`, `rekey`, `backup`, `setup --import-env`, restore),
  the store lock and manifest, the egress proxy and its allowlist, Keychain custody, the installer's
  download, digest check and rollback, and the discovery files written into agent instruction files.
- **Public repository.** The committed report and ledger name only fixed or rejected items. An
  unfixed security finding is held outside the repository until its fix lands.

## Pass kind

- **P1** The first pass of a security tool over a scope is always a full enumeration; a delta needs a
  recorded complete enumeration by that same tool.
- **P2** Only a positive observation suppresses a unit; "nothing found by a search" suppresses nothing.
- **P3** A changed tool, version or attack-class roster invalidates that tool's coverage, and no tool
  inherits another's.
- **P4** A delta is counted in coverage units (the ledger's Pass log names them), never a commit range.
- **P5** Measure coverage from this repo's own Pass log, not from a tool's freshness claim.

## DO-NOT-FIX landmines

- **No lens, verifier or fixer may read, list or run any command against the real store or the real
  Keychain:** `~/.config/secrets`, `~/.agent-secrets`, `~/bin/agent-secrets`, an `agent-secrets` on
  `PATH`, or `/usr/bin/security`. Review the source; never the machine's state.
- **Do not execute this repository's code to confirm a finding unless the shell first sources a
  safe-env preamble** that sets a throwaway `AGENT_SECRETS_HOME`, puts `tests/mocks` first on `PATH`
  and refuses unless `command -v security` is the mock; run the code from the working tree, never
  from a `git archive` copy (`tests/` is export-ignored, so a copy has no mocks). Never run
  `install.sh`, `setup`, `uninstall`, `rekey`, `backup`, or a real `gh` or `curl`, outside it.
- **Never create, edit or symlink a file inside the working tree while reviewing;** scratch files go
  under `/tmp`.
- **Never write an unfixed security finding into a file inside this repository** (it is public).
- **Any change to how secrets are encrypted, injected or allowed out is an escalation surface:**
  sops/age recipients and `rekey`, the injection in `run`, the wrappers and `apiKeyHelper`, the
  egress allowlist (`lib/egress.sh`, `lib/egress-proxy.pl`, `egress.allow`), and Keychain custody.
  Report it and file a decision; never land it as a mechanical fix.
- **The all-or-nothing blast radius is by design.** A process running as the user that can read the
  age key decrypts the whole store; no gate in the tool is a boundary against a same-user attacker
  (`SECURITY.md` § The honest ceiling). Do not report it.
- **The egress allowlist is a proxy bound, not a jail.** A client that ignores `HTTPS_PROXY`, and a
  run that continues unbounded with a `WARN` when the proxy cannot start, are documented behavior. Do
  not make start failure fatal.
- **`share --sign` is emit-only and `receive` does not verify the signature;** an unsigned receive
  is "sender unverified" and the digest read-back catches accidents only. By design in v0.1.
- **The canary ships inert until armed, no MCP server is shipped, and `rotate` and `demo` are
  reserved verbs that exit 2.** All deliberate.
- **Headless setup keeps the recovery key on disk (`0600`) and writes the discovery rules by
  default.** Deliberate (`SECURITY.md` § Headless setup).
- **The `AGSEC_CONFIRM_SRC` / `AGSEC_TEST_CONFIRM` test seam is honored only under a synthetic
  home.** The seam itself is by design; a way to use it against a real home is a finding.
- **bash 3.2 compatibility is mandatory** (macOS `/bin/bash`). Never recommend associative arrays,
  `${var,,}`, `mapfile`, `&>>` or other bash 4 features; read `PIPESTATUS` in the same statement;
  in bats use `[ ]` or a real command, because a failing `[[ ]]` does not fail a test under 3.2.
- **The `LC_ALL=C` prefixes on `sed`, `grep` and `tr` over plaintext are load-bearing** (secret
  values are bytes, not UTF-8). Never remove one, and never export `LC_ALL` globally instead.
- **The toolchain pins in `lib/deps.sh` are maintainer-asserted digests** and a curl-downloaded
  binary carries no quarantine attribute; both are documented ceilings.
- **`.gitattributes` export-ignore rules define the install tarball.** A new tracked top-level path
  that the installed tool does not run must be export-ignored, or it ships to every user.

## Landing

Landing to `main` is free. A release (a tag, `scripts/release.sh`, the digest baked into
`install.sh`) is the maintainer's call and is never part of a sweep.
