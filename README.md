# Termux VS Code Remote (TVR)

**CLI:** `tvr`  
**Project status:** approved documentation baseline; Phases 0–4 implemented and unit-tested (read-only CLI, state/transaction engine, package-format provenance, runtime verification); live package installation stays blocked until the community feed's signer fingerprint is pinned.  
**Documentation baseline:** 2026-12-25  
**Target runtime:** native Termux on Android; Bash-only TVR runtime.

## Purpose

TVR is a local compatibility manager intended to let Microsoft's unmodified VS Code Stable client connect over the official Remote-SSH extension to Microsoft's own VS Code Server running in a native Termux environment. The target architecture uses Termux OpenSSH plus an isolated glibc runtime to satisfy the server's GNU/Linux runtime expectations. TVR configures and validates the compatibility boundary; it does not replace the editor, extension, SSH implementation, or server payload.

The license for TVR's own source code and documentation has not yet been selected. Do not assume or advertise a license until the maintainer makes and records that decision.

This is an Android/Termux compatibility workaround. Microsoft's published Remote-SSH host list does not list Android or Termux. Do not describe Termux as an officially supported Microsoft host. Read [the support boundary](docs/PROJECT_SPEC.md#6-support-boundary) and the [source register](docs/REFERENCES.md).

## Connection model

```text
Desktop / laptop client
  Microsoft VS Code Stable
  Official Remote-SSH extension
  OpenSSH client configuration (owned by the user)
                |
                | SSH transport over the user's chosen network and port
                v
Android device
  Native Termux / Bionic userspace
  OpenSSH daemon (`sshd`)
       |  one SSH SetEnv directive supplies Microsoft's three glibc variables
       v
Microsoft server launcher in ~/.vscode-server/bin/<commit>/bin/
       |  TVR-owned, narrowly scoped compatibility insertion:
       |      unset LD_PRELOAD
       |  Microsoft's own launcher then invokes its configured patchelf
       v
Microsoft VS Code Server Node process
  custom glibc ELF interpreter + glibc library path
  remote extensions / terminal / workspace / Git

TVR (`tvr`) is a separate control-plane utility. It does not proxy SSH,
run as a daemon, or sit in the VS Code client/server data path.
```

The desktop client and Remote-SSH extension install/manage Microsoft's server on the remote host; TVR must allow that lifecycle to remain Microsoft-owned. [R-01] [R-04]

## What TVR manages

1. Native Termux and architecture preflight.
2. Discovery and management of a separately maintained Termux glibc package source, including explicit repository trust approval.
3. glibc loader, libraries and glibc-linked `patchelf` verification; inspect `glibc-runner` as an optional helper rather than an automatic hard dependency.
4. A narrowly scoped OpenSSH drop-in containing the three custom-glibc `SetEnv` values.
5. Discovery and version-aware patching of the Microsoft server launcher, after verifying its exact structure.
6. Transactional backups, state, diagnostics, repair, sync, restore, and uninstall.

## Non-goals

- Ubuntu, Debian, Proot, chroot, containers, VMs, or a second Linux distribution.
- VS Code Insiders as a required client.
- A fork, repackaging, redistribution, or manual replacement of Microsoft's VS Code Server.
- Replacing Termux Bionic or changing the global Termux runtime environment.
- A cloud service, API, dashboard, telemetry backend, or background watcher.
- Managing the user's Windows SSH keys, Windows VS Code installation, or workspace code.
- Guaranteeing compatibility for every Android device, Termux package revision, server commit, or Marketplace extension.

## Project status and evidence labels

- **Verified:** demonstrated in the anonymized reference test profile described in [`docs/CONTEXT.md`](docs/CONTEXT.md).
- **Planned:** specified for TVR but not implemented or tested as a TVR feature.
- **Assumption:** requires an implementation spike or further test.
- **Unsupported:** explicitly outside scope or not established by available evidence.

The existing end-to-end manual setup worked in one native Termux environment. That does not imply that TVR is implemented or that other devices are already supported.

## Start here

1. [`docs/00_DOCS_INDEX.md`](docs/00_DOCS_INDEX.md) — reading order and document ownership.
2. [`docs/PROJECT_SPEC.md`](docs/PROJECT_SPEC.md) — requirements, non-goals, support and acceptance criteria.
3. [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) — processes, runtime boundary, module responsibilities and lifecycle.
4. [`docs/API_SPEC.md`](docs/API_SPEC.md) — intended `tvr` command contract.
5. [`docs/CONTEXT.md`](docs/CONTEXT.md) — anonymized verified setup, exact technical findings and failed approaches.
6. [`docs/DECISIONS.md`](docs/DECISIONS.md) — accepted decisions and rationale.
7. [`docs/REFERENCES.md`](docs/REFERENCES.md) — external primary sources and claim mapping.
9. [`docs/TESTING.md`](docs/TESTING.md) — mandatory test matrix and release gates.

[`AGENTS.md`](AGENTS.md) is mandatory for agents and contributors.

## Non-negotiable invariants

1. Termux remains an Android/Bionic environment. The glibc runtime is isolated for the Microsoft server process only.
2. Never prepend `$PREFIX/glibc/bin` to global `PATH`.
3. Never unset `LD_PRELOAD` globally or in user shell startup files. Clear it only in the validated Microsoft server launcher process.
4. Pass `VSCODE_SERVER_CUSTOM_GLIBC_LINKER`, `VSCODE_SERVER_CUSTOM_GLIBC_PATH`, and `VSCODE_SERVER_PATCHELF_PATH` through one OpenSSH `SetEnv` directive. [R-03] [R-07]
5. Microsoft Remote-SSH owns downloading, replacing and updating the server. TVR discovers and adapts only recognized launchers. [R-01] [R-04]
6. Never blindly modify an unknown launcher. Match a tested versioned signature and exact insertion anchor.
7. Every TVR mutation is planned, approved, backed up, validated, recorded and reversible.
8. Do not modify SSH authentication, keys, host keys, user `.bashrc`, global shell startup, or SSH port in v1.
9. TVR v1 is Bash-only at runtime. Python, jq, Node.js, a database, cloud services and network APIs are not runtime dependencies.
10. Do not expose personal addresses, usernames, device names, host aliases, or private absolute paths in public docs, test fixtures, logs, or issue templates.

## References

The central register is [`docs/REFERENCES.md`](docs/REFERENCES.md). At minimum, re-check Microsoft's Remote-SSH, Linux requirements, custom-glibc FAQ, and the actual installed server launcher before each compatibility release. Upstream launcher sources on `main` are mutable and are not a substitute for a captured fixture from the exact tested server commit. [R-01] [R-02] [R-03] [R-05]


## Package-manager support in v1

TVR detects the actual Termux package format because `pkg` may wrap APT or Pacman. Automated runtime installation is limited to Debian/APT-format Termux. Here, “Debian/APT-format” describes the package database/tooling inside the existing Termux rootfs; TVR does not install a Debian distribution or userspace. V1 does not migrate to Pacman, install `gpkg`/`gpkg-dev`, or mix repository sources. On Pacman-format installations, existing runtime checks may be read-only. The APT route uses the `glibc-repo` source-enabler and requires normal signature verification through the existing Termux APT trust chain plus a release-pinned signer fingerprint; until that fingerprint is independently verified and pinned, automated installation remains blocked. No insecure APT option or ad-hoc key import is permitted. [R-18] [R-19] [R-20] [R-22] [R-25]

## Microsoft Server and network boundary

The official Remote-SSH extension downloads and manages the matching Server. It normally tries a remote download and can fall back to downloading on the desktop and transferring it. TVR does not download, package, rehost or redistribute Microsoft components. [R-01] [R-04] [R-24]

Microsoft documents licensing limits for Remote Development components and public/commercial services built on them. TVR is a local CLI, but its launcher modification needs licensing review before public product distribution. This project does not claim Microsoft endorsement or legal clearance. [R-23]

## License and usage notice

TVR is distributed as its own source code only. It contains no Microsoft
software: the Remote-SSH extension and the VS Code Server are downloaded
and managed by Microsoft's own tooling on your devices, and TVR never
redistributes, rehosts or replaces them.

Microsoft's Remote Development FAQ permits using the extensions, for
personal or corporate use, to connect to your own machines, and permits
documenting how other tooling is used in conjunction with them. It
prohibits building public or commercial products or services on top of
the Remote Development components and prohibits other VS Code extensions
that extend or manipulate them.

TVR is not a VS Code extension and is not a service built on the Server:
it is a host-side preparation and recovery tool for the workaround
Microsoft itself documents for custom-glibc hosts. You run it on your
own device, for your own client connections, at your own discretion.

- TVR is not endorsed by, affiliated with, or cleared by Microsoft.
- Android/Termux is not a Microsoft-supported SSH host; expect the
  unsupported-connection banner and accept the workaround's terms.
- You are responsible for complying with the license terms of the
  Microsoft products you use with TVR on your devices.
- A launcher modification performed by TVR is transactional: backed up,
  verified, and restorable; a pre-existing manual launcher modification
  is never claimed or overwritten.

## Testing and evidence

Read [`docs/TESTING.md`](docs/TESTING.md) before implementation. Current reference-device observations do not prove a universal Android compatibility matrix. Package-source signer, actual kernel version, and exact Microsoft launcher fixture/hash remain release evidence gates.
