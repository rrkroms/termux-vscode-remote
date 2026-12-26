# Product specification

**Product:** Termux VS Code Remote  
**Command:** `tvr`  
**Status:** design approved; implementation not started.  
**Initial scope:** native Termux on Android ARM64; desktop Microsoft VS Code Stable client using official Remote-SSH.

## 1. Problem statement

Microsoft's Remote-SSH workflow expects a remote SSH host on which the matching Microsoft VS Code Server can run. Termux is an Android environment with Bionic rather than a conventional glibc Linux distribution. A server Node executable built for GNU/Linux may therefore contain an ELF interpreter path that Android does not provide, and the normal Termux preload environment can interfere with glibc executables.

A manual compatibility setup has been demonstrated using a separately installed glibc runtime, Microsoft's documented custom-glibc environment variables, an OpenSSH `SetEnv` directive, and a narrow Termux-specific launcher adjustment that clears `LD_PRELOAD` only in the server launch process. Microsoft's own launcher then uses `patchelf` to set the Node binary's RPATH and interpreter. [R-03] [R-05] [R-14]

TVR packages those steps into a safe, repeatable, inspectable, reversible Termux-native management tool.

## 2. Product outcome

A user should be able to prepare a native Termux environment and then connect from a desktop VS Code Stable installation through the official Remote-SSH extension. The extension downloads and maintains the matching Microsoft server. TVR ensures that the environment and supported launcher structure are compatible without taking ownership of Microsoft's server payload. [R-01] [R-04]

## 3. Target users and environment

Primary user: an Android/Termux user who has a separate desktop/laptop, wants to edit files stored on the Android device from desktop VS Code, and accepts that Android/Termux is an unsupported community workaround.

Initial technical target:
- Android with native Termux installed and working.
- 64-bit ARM (`aarch64`) as the first tested architecture.
- No root requirement.
- Termux OpenSSH server available.
- A community glibc package source that supports the detected architecture, explicitly identified and approved before use.
- Desktop VS Code Stable plus official Remote-SSH extension and OpenSSH-compatible client.

The user must provide their own network reachability, SSH authentication setup, and client-side host entry. TVR v1 does not configure a router, expose SSH to the public internet, or manage desktop SSH keys.

## 4. Goals

- Detect whether the environment is a supported TVR target before changing it.
- Discover Termux paths through `$HOME` and `$PREFIX`; never hard-code a particular app-data path. [R-10]
- Install or verify the required community glibc runtime packages only after repository provenance and trust are understood.
- Validate the actual glibc loader, libraries, `getconf`, `patchelf`, and C++ runtime symbol requirements.
- Add or adopt one narrow OpenSSH drop-in with the three custom-glibc variables on a single `SetEnv` directive. [R-03] [R-07]
- Discover installed Microsoft server commit directories and recognize only reviewed launcher layouts.
- Patch the launcher in a minimal, idempotent, reversible way.
- Provide read-only diagnosis and explicit repair/sync flows.
- Maintain an ownership ledger, checksums, backups and transaction history.
- Preserve native Termux command execution and all unrelated user configuration.
- Keep the installed v1 runtime Bash-only, offline-capable after prerequisites are present, and free from Python/jq/Node dependencies.
- Produce portable, redacted reports useful for bug reports and future compatibility work.

## V1 support and package-manager matrix

| Dimension | V1 policy |
|---|---|
| Host environment | Native Termux on Android; no alternate distribution/container layer. |
| Architecture | AArch64 (`aarch64`) is the initial implementation target. Other architectures are detected and reported unsupported until separately tested. |
| Android release | Android 13 is the anonymized historical reference profile. Other releases require test evidence; no unverified minimum is asserted. |
| Package format | Automated installation: Debian/APT package format inside native Termux only. This does not install a Debian distribution/userspace. Pacman is detect/read-only for v1. No package-manager migration and no mixing `gpkg`/`gpkg-dev`. [R-18] [R-20] [R-22] [R-25] |
| Runtime | Isolated glibc sysroot inside Termux; Bionic remains native/default. |
| Client | Microsoft VS Code Stable on desktop with official Remote-SSH. Insiders is not a dependency. |
| Server | Matching Microsoft-managed server installed by Remote-SSH; TVR never bundles or redistributes it. |
| Automation | Shell and file configuration managers; no root, Proot, systemd, daemon or background watcher. |

One reference-device success is `end-to-end-tested` for that test profile only; it is not a universal Android compatibility statement. See `TESTING.md` for evidence levels and required matrix fields.

## Microsoft licensing and public-distribution gate

TVR is designed as a separate local CLI and does not include a VS Code client, Remote-SSH extension, Server payload, or Microsoft executable. Microsoft documents restrictions on public/commercial services built on Remote Development components and states that the Server is managed by its VS Code client. Because TVR modifies a Microsoft-managed launcher, the project must obtain a clear legal/licensing review before promoting or distributing TVR as a public product. Do not claim Microsoft endorsement or that this design has been cleared by Microsoft. [R-23]

## 5. Non-goals

- Installing another Linux distribution or emulating a desktop Linux root filesystem.
- Replacing Android Bionic or turning Termux into a global glibc environment.
- Maintaining or redistributing Microsoft's VS Code Server or Node binary.
- Patching server components other than the one verified launcher script.
- Replacing Remote-SSH with code-server, SSHFS, a web IDE, or a custom protocol.
- VS Code Insiders support as a requirement.
- Modifying Windows VS Code settings, Windows SSH config, SSH keys, host keys, `authorized_keys`, authentication policy, port, router/firewall or public DNS.
- Editing user `.bashrc`, `.profile`, global Termux shell rc, or shell `PATH`/`LD_PRELOAD` globally.
- A background watcher, Android service, daemon, scheduled job, UI/dashboard, cloud API, telemetry or account system.
- Guaranteeing every extension works on ARM64 Android.
- Supporting arbitrary Android architectures in v1 without a dedicated runtime/launcher test profile.

## 6. Support boundary

Microsoft's currently published Remote-SSH host list names supported Linux distributions/platforms and does not list Android or Termux. The Microsoft custom-glibc FAQ explicitly labels its custom-sysroot approach as a technical workaround that is not an officially supported usage scenario, and notes that a banner about unsupported use may appear. Therefore TVR must call this an **unsupported-platform compatibility workaround**, not official Microsoft support. [R-01] [R-03]

Even if the core server starts, extension compatibility is separate. Extensions with native components may require binaries that exist only for x86 or supported Linux distributions. [R-01]

## 7. Functional requirements

### FR-01 — Platform preflight

Detect and record (without personal identifiers): Android API/release, CPU architecture, Termux version, Bash version, `$HOME`, `$PREFIX`, available storage, root status where reliably detectable, installed required packages, SSH config path and current server commit directories. Stop on unsupported architecture or missing critical information. Do not infer device model.

### FR-02 — Repository provenance and runtime installation

Identify whether glibc packages are present and which repository/key supplied them. The reference environment confirms that `glibc`, `glibc-runner`, and `patchelf-glibc` were installed, but the historical record does not prove whether the active package format was Debian/APT or Pacman, or which source/key supplied them. Do not retrospectively assign the reference installation to either repository based on package names. The project currently documents two distinct community routes: the APT `glibc-repo` source-enabler and the separate Pacman `gpkg`/`gpkg-dev` ecosystem. [R-13] [R-18] [R-22] The actual runtime requirements are an appropriate glibc loader/sysroot and compatible `patchelf`. `glibc-runner` is a helper and is not a hard dependency unless package metadata or tests prove it is required.

Before adding a repository or key, show exact owner, URL, fingerprint, package scope, trust implications and removal action. Require explicit approval. The original manual setup did not preserve the exact bootstrap procedure/key fingerprint, so an implementation must retrieve and independently verify the current upstream instructions; do not invent an installation command from this specification.

### FR-03 — Runtime verification

At the 2026-12-25 documentation check, Microsoft's general Linux prerequisite table states: kernel >= 4.18, glibc >= 2.28, `libstdc++` >= 3.4.25, and `tar`; Remote-SSH additionally requires an OpenSSH server, `bash`, and `curl` or `wget`. The current FAQ's VS Code >= 1.99 base-requirements table also lists binutils >= 2.29 for the custom-sysroot context. Treat these as release-sensitive baselines, not a promise that Android/Termux is supported. [R-02] [R-03]

The current Microsoft requirements helper also checks whether `VSCODE_SERVER_CUSTOM_GLIBC_LINKER` is set and can skip the ordinary prerequisite check in that custom-runtime scenario. Skipping a check is not proof that the supplied sysroot satisfies the requirements; TVR must independently verify the runtime and must not misuse the skip behavior as a way to hide missing dependencies. [R-06]

Discover and validate:
- kernel release against the current Microsoft minimum;
- glibc package version and loader path;
- glibc library directory and required linked libraries;
- glibc-linked `patchelf` version and execution environment;
- `getconf` and glibc version output;
- `libstdc++` availability and required `GLIBCXX_3.4.25` or newer symbol;
- the ability to execute a test binary using the glibc loader with a process-local environment that excludes Bionic `LD_PRELOAD`.

Microsoft's current Linux requirements and patchelf recommendation are external release-sensitive gates; read R-02 and R-03 at implementation time. The originally tested runtime version is evidence only, not a pin.

### FR-04 — OpenSSH environment configuration

Verify the main configuration includes the drop-in directory. Create or explicitly adopt a dedicated file under `$PREFIX/etc/ssh/sshd_config.d/` with one `SetEnv` directive containing all three Microsoft variables. Never overwrite a pre-existing unknown file or rewrite the main config. Run `sshd -t`; identify the main daemon safely; reload only after validation; verify a fresh SSH session contains all three variables. [R-07] [R-08]

### FR-05 — Server discovery

Find server commit directories under the standard per-user server area. Handle absence, incomplete install, multiple commits, stale commit directories, already patched launchers, unknown layout and missing executable separately. Never infer a commit from current client version alone.

### FR-06 — Launcher compatibility

Maintain reviewed launcher profiles. Each profile contains upstream server commit/version, launcher path relative to commit root, expected SHA-256 or structural signature, exact anchor, insertion bytes, expected surrounding operations, permissions policy, backup requirements and verification procedure. A changed or unknown structure must fail closed. The known observed shape is described in `CONTEXT.md`; it is not a universal pattern.

### FR-07 — Launcher patch

For a compatible launcher only, insert `unset LD_PRELOAD` after the launcher has computed `ROOT` and before Microsoft's custom-glibc `patchelf` operations. Do not patch the Node ELF binary. Preserve original bytes and mode. Use same-directory temporary file and atomic replacement. Verify exactly one patch and a matching backup hash.

### FR-08 — Synchronization

`tvr sync` is an explicit one-shot scan for newly installed commits. It reports pending, supported, already patched and unknown launchers. It never runs persistently in the background in v1.

### FR-09 — Diagnostics

`status`, `doctor`, `verify`, `runtime verify`, `ssh verify`, `server scan` and `server verify` are read-only. Reports use `PASS`, `WARN`, `FAIL`, `UNKNOWN`, include a remediation hint and never expose private paths or credentials in export mode.

### FR-10 — Transactions and repair

All mutations follow the transaction model in `STATE_MACHINES.md`. `repair` first produces a plan and requires approval. Rollback is conditional on current hashes matching the transaction's post-apply hashes. Never overwrite later user modifications.

### FR-11 — Uninstall

Remove TVR-owned executable/modules/state and the verified TVR-managed SSH drop-in. For each Microsoft launcher patched by TVR, offer to restore the original bytes from the verified backup when the current launcher still matches TVR's recorded post-patch hash. If the launcher has changed since TVR patched it, do not overwrite it; leave the backup and report a conflict. Do not remove shared glibc packages, the Microsoft server tree, user's authorized keys, `sshd_config`, Bash config, or existing `code-server` by default. A pre-existing/adopted SSH file or manual backup must not be deleted unless the user explicitly chooses that action.

## 8. Non-functional requirements

- **Safety:** fail closed on unknown state, files, repository trust, launcher layouts or process identity.
- **Least privilege:** operate as the normal Termux user; no root requirement and no privilege escalation.
- **Portability:** use `$HOME`, `$PREFIX`, architecture detection and verified capabilities instead of a device-specific path or IP.
- **Idempotency:** repeated successful runs do not duplicate lines, backups, patches or managed entries.
- **Auditability:** every change has a plan, pre/post hash, backup, timestamp, result and rollback metadata.
- **Recoverability:** partial failure is visible and never hidden as success.
- **Minimal runtime:** Bash and Termux utilities only; optional diagnostics may report absent utilities without installing them silently.
- **Privacy:** logs are local, bounded, redacted and do not collect telemetry.
- **Maintainability:** launcher signatures are explicit and versioned; upstream changes require fixture review.

## 9. CLI contract summary

The intended command groups are `runtime`, `ssh`, `server`, plus top-level `install`, `status`, `doctor`, `verify`, `sync`, `repair`, `rollback`, `uninstall` and `version`. Exact argument and exit behavior is in `API_SPEC.md`. These commands are specifications and do not exist yet.

## 10. Acceptance criteria

A v1 release requires all of the following on at least one published, anonymized test profile:

1. Native Termux `ls`, Git and other Bionic-based tools still work after installation and after a server connection.
2. Global `PATH`, `LD_PRELOAD`, user shell startup files and main SSH authentication configuration remain unchanged.
3. Runtime loader and libraries are discovered and verified; the server Node binary runs under the intended glibc runtime.
4. Required C++ symbol and patchelf version checks pass against the then-current Microsoft requirements.
5. The three Microsoft variables reach a brand-new SSH session.
6. An invalid SSH configuration never triggers daemon reload.
7. An exact supported launcher receives exactly one patch, original backup verifies, and restore returns the exact original hash/mode.
8. Windows desktop VS Code Stable connects through official Remote-SSH and opens a workspace.
9. Remote terminal and Git operations work.
10. An unseen server launcher fails safely with actionable diagnostics.
11. New server commit detection works through explicit sync.
12. Rollback and uninstall do not remove or overwrite unrelated files or shared runtime packages.
13. The installed TVR CLI has no Python/jq/Node/cloud/API runtime dependency.

## 11. Open release gates

Before implementation can safely automate installation, resolve and test:
- current glibc package repository bootstrap instructions and signing-key fingerprint, including the verified mapping between the signed APT feed metadata and the trusted key;
- current Android kernel version in the anonymized reference environment;
- actual Bash and Termux package versions/minimums;
- exact tested Microsoft server launcher fixture and SHA-256;
- reliable Termux OpenSSH process discovery and reload behavior across supported package versions;
- available core utility behavior for checksums, atomic rename, file modes, locking and process metadata;
- TVR repository license selection (the project license is not yet chosen) and Microsoft's licensing review for modifying a Microsoft-managed launcher.
