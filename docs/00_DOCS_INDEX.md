# Documentation index

This directory is the complete design/handoff baseline for Termux VS Code Remote (TVR). It is written for contributors and local coding agents that do not have the original project conversation. The repository contains the implemented foundation (read-only CLI, state/transaction engine, package-format provenance with the gated install flow, and runtime verification); commands and structures not yet implemented are specifications.

## Read in this order

| Order | File | Owner / question answered |
|---:|---|---|
| 1 | [`PROJECT_SPEC.md`](PROJECT_SPEC.md) | What product is being built, for whom, why, and what counts as done? |
| 2 | [`CONTEXT.md`](CONTEXT.md) | What was actually tested, what failed, and what remains unknown? |
| 3 | [`ARCHITECTURE.md`](ARCHITECTURE.md) | Which processes, modules and trust boundaries make the connection work? |
| 4 | [`DECISIONS.md`](DECISIONS.md) | Which design choices are accepted and why? |
| 5 | [`API_SPEC.md`](API_SPEC.md) | What commands and exit behavior must the public CLI expose? |
| 6 | [`CONFIGURATION.md`](CONFIGURATION.md) | Which files and environment settings exist, and who owns them? |
| 7 | [`DATA_CONTRACTS.md`](DATA_CONTRACTS.md) | What are the persistent state and transaction formats? |
| 8 | [`IDENTITY_MODEL.md`](IDENTITY_MODEL.md) | How does TVR identify a runtime, SSH integration, server commit and patch? |
| 9 | [`STATE_MACHINES.md`](STATE_MACHINES.md) | How do install, transaction, patch, sync, repair and uninstall states transition? |
| 10 | [`SECURITY.md`](SECURITY.md) and [`PRIVACY.md`](PRIVACY.md) | What must never be trusted, exposed or modified? |
| 12 | [`REFERENCES.md`](REFERENCES.md) | Which authoritative sources support each external technical claim? |
| 13 | [`TESTING.md`](TESTING.md) | How are compatibility, safety and rollback claims tested? |

## Remaining documents

| File | Purpose |
|---|---|
| [`GLOSSARY.md`](GLOSSARY.md) | Consistent technical terminology. |
| [`OBSERVABILITY.md`](OBSERVABILITY.md) | Status, diagnostics, log contents and redaction rules. |
| [`STRUCTURE.md`](STRUCTURE.md) | Planned source tree and installed file layout. |
| [`DEVELOPMENT.md`](DEVELOPMENT.md) | Contributor environment, style and test workflow. |
| [`GETTING_STARTED.md`](GETTING_STARTED.md) | User-facing conceptual first-run flow; not a claim that the unimplemented CLI works. |

Repository-level [`README.md`](../README.md) is the public landing page. [`AGENTS.md`](../AGENTS.md) is the mandatory agent handoff contract.

## Evidence language

- **Verified:** observed in the reference environment. It does not automatically imply broad platform support.
- **Planned:** intended TVR behavior, not implemented.
- **Assumption:** plausible but not yet proven. It must be tested before being used as a dependency.
- **Unsupported:** not part of v1 or not established by the cited sources.

When an implementation agent learns something new, it must update `CONTEXT.md`, `DECISIONS.md`, the relevant specification and tests. Do not place new findings only in an issue, commit message or chat.

## Public-data policy

All examples use placeholders such as `$HOME`, `$PREFIX`, `<device-address>`, `<termux-user>`, `<ssh-port>` and `<ssh-alias>`. Never add real device models tied to a person, account names, LAN/WAN addresses, MAC addresses, SSIDs, host aliases, home directory literals or SSH key material.

Implementation agents must read `TESTING.md` before adding system-changing code.
