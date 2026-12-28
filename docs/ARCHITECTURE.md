# System architecture

**Pattern:** layered, modular Bash CLI with isolated managers and a transaction engine.  
**Execution model:** one-shot foreground CLI; no resident service or background watcher in v1.

## 1. Architectural objective

The project has two planes:

- **Control plane:** TVR inspects, installs, configures, patches, verifies and repairs the compatibility environment.
- **Execution plane:** desktop VS Code Remote-SSH communicates with Microsoft's server over OpenSSH. TVR is not in the SSH data path.

The design must preserve three independent owners:

1. Termux and Android own the native Bionic environment and Termux package/filesystem model.
2. The glibc package provider owns package-managed glibc files.
3. Microsoft/Remote-SSH owns downloading and maintaining the matching server payload. TVR owns only its own configuration plus an explicitly recorded launcher insertion/backup.

## 2. Runtime architecture

```text
CLIENT MACHINE (outside TVR ownership)
+-----------------------------------------------------------+
| Microsoft VS Code Stable                                  |
|  + official Remote-SSH extension                          |
|  + OpenSSH client + user-owned ~/.ssh/config alias         |
+---------------------------+-------------------------------+
                            |
                            | encrypted SSH transport
                            v
ANDROID / NATIVE TERMUX
+-----------------------------------------------------------+
| Android app sandbox                                       |
|                                                           |
|  Native Termux process environment (Bionic)               |
|  +-----------------------+                                 |
|  | OpenSSH `sshd`        |                                 |
|  | - listens on user     |                                 |
|  |   configured port     |                                 |
|  | - authenticates user  |                                 |
|  | - creates session env |                                 |
|  +-----------+-----------+                                 |
|              | one SetEnv directive                         |
|              | passes 3 custom glibc variables              |
|              v                                             |
|  Microsoft server launcher under $HOME/.vscode-server/     |
|  +-------------------------------------------------------+ |
|  | determine ROOT                                        | |
|  | TVR compatibility line: unset LD_PRELOAD              | |
|  | Microsoft's custom glibc patchelf operations          | |
|  | execute Microsoft's Node and server-main.js            | |
|  +---------------------------+---------------------------+ |
|                              |                             |
|              +---------------+----------------+            |
|              | isolated glibc runtime         |            |
|              | $PREFIX/glibc/lib/loader       |            |
|              | $PREFIX/glibc/lib libraries    |            |
|              | glibc-linked patchelf          |            |
|              +--------------------------------+            |
|                                                           |
|  Native Termux Bionic commands remain unchanged           |
+-----------------------------------------------------------+

SEPARATE CONTROL PLANE
+-----------------------------------------------------------+
| `tvr` Bash CLI                                             |
|  platform -> preflight -> plan/approval -> transaction     |
|  runtime / ssh / server / compatibility / backup / state  |
|  diagnostics -> local report                               |
+-----------------------------------------------------------+
```

Remote-SSH installs the matching server on the remote host; the server is independent of any VS Code installation on the host. TVR therefore must not become a server downloader or updater. [R-01] [R-04]

## 3. Process/environment boundary

### 3.1 Native side

The `tvr` CLI, normal Termux shell, Termux package manager, OpenSSH daemon and Bionic-based utilities execute in the normal Termux environment. They retain the environment required by Termux, including its regular `LD_PRELOAD` setup.

### 3.2 glibc side

The glibc runtime is a separate sysroot under the active Termux prefix. The server process uses the configured glibc loader and libraries. The variables documented by Microsoft describe:

| Variable | Meaning |
|---|---|
| `VSCODE_SERVER_CUSTOM_GLIBC_LINKER` | Absolute path to the glibc dynamic linker used by `patchelf --set-interpreter`. |
| `VSCODE_SERVER_CUSTOM_GLIBC_PATH` | Absolute glibc library directory used by `patchelf --set-rpath`. |
| `VSCODE_SERVER_PATCHELF_PATH` | Absolute path to the glibc-compatible `patchelf` executable. |

These variables must exist in the SSH session environment before the server launcher runs. Microsoft documents this mechanism and recommends `patchelf >= 0.18`; its FAQ warns about `0.17.x`. [R-03]

### 3.3 `LD_PRELOAD` boundary

The Bionic preload helper is required by parts of Termux's native environment. A community glibc-runner explanation documents how it can interfere with glibc executables. [R-14] TVR therefore scopes the correction to the Microsoft server launch process:

```text
normal Termux process:      LD_PRELOAD unchanged
sshd session environment:  LD_PRELOAD unchanged
Microsoft launcher:        ROOT determined, then unset LD_PRELOAD
Microsoft Node process:    no inherited Bionic preload; glibc loader used
```

Never add a global environment edit to make this work.

## 4. OpenSSH integration

The design uses a dedicated drop-in under `$PREFIX/etc/ssh/sshd_config.d/`, but only if the main `sshd_config` includes that directory. It must not assume the include exists. If it is missing, v1 stops and prints a manual prerequisite; it does not rewrite the main SSH configuration.

The managed file contains a single `SetEnv` directive with all three assignments. A prior manual experiment showed separate directives did not expose every value; a single line worked. OpenSSH configuration semantics use the first obtained value for each keyword, so TVR must inspect ordering and existing directives. [R-07]

Reload process:

1. Validate the exact active config with `sshd -t`.
2. Inspect effective `SetEnv` with `sshd -T` where supported.
3. Identify the actual listener/parent daemon; distinguish it from session children.
4. Verify process owner, executable and start identity immediately before signaling.
5. Send `SIGHUP` only to the verified main daemon.
6. Open a fresh SSH session and inspect the three expected values.

OpenSSH documents that the daemon rereads its config on `SIGHUP`. [R-08] A successful `sshd -T` alone does not prove a fresh SSH session has the expected environment.

## 5. Server launcher patch architecture

Microsoft's launcher checks whether all custom-glibc variables exist. If they do, it uses the provided `patchelf` to set Node's RPATH and ELF interpreter, then executes Node. [R-03] [R-05]

TVR's only planned source-level change is:

```sh
ROOT="..."

# Termux-only compatibility adjustment
unset LD_PRELOAD

# The Microsoft custom-glibc block follows.
```

This is the shape observed in one real launcher. It is **not** a generic patch recipe. Every launcher update must be matched to a reviewed launcher profile with a server commit, hash or structural signature, exact anchor, expected surrounding code and tests. If the structure is different, stop.

TVR must not:
- patch the Node ELF itself;
- set or rewrite the ELF interpreter in a separate TVR code path;
- rewrite Microsoft's launcher wholesale;
- alter `server-main.js`, extension scripts or other server files;
- edit the launcher before a matching Microsoft server installation exists.

## 6. TVR module architecture

| Module | Responsibility | Allowed side effects |
|---|---|---|
| `cli` | Parse command/arguments; print help; route to command handler. | None by itself. |
| `platform` | Detect Termux/Android, architecture, paths, Bash and tool availability. | Read-only. |
| `compatibility` | Evaluate runtime and launcher profiles against a versioned requirement set. | Read-only. |
| `runtime` | Inspect/install/verify community glibc packages and locate runtime components. | Package operations only with approval. Never edit package-managed files directly. |
| `ssh` | Read config/include graph, create/adopt drop-in, validate, reload and verify environment. | May manage only the recorded TVR drop-in; daemon reload after validation. |
| `server` | Discover Microsoft server commits, inspect launchers, patch, verify and restore. | May modify only an approved launcher and TVR backup. |
| `backup` | Create and verify exact-byte backups plus metadata. | Writes to TVR state area. |
| `transaction` | Plan, lock, apply, validate, commit and rollback operations. | Orchestrates approved mutations. |
| `state` | Parse/write strict state and ownership ledger. | Writes TVR-owned state only. |
| `diagnostics` | Produce status, doctor, verification and redacted reports. | Read-only except optional explicit log export. |

Modules communicate through explicit function arguments and return codes. Avoid global mutable shell variables except documented read-only configuration constants. Avoid `source`ing data files. Shell modules are trusted code within the installed TVR package; state/config values are untrusted data parsed as text.

## 7. Installation and first connection flow

```text
User runs `tvr install`
        |
        v
Preflight Termux / architecture / storage / packages / SSH / state
        |
        v
Inspect community repository provenance and signing key
        |
        +-- approval missing or trust unresolved --> STOP
        |
        v
Build read-only plan and display package/config/file changes
        |
        v
User approves
        |
        v
Install/verify runtime packages; keep global Bionic env intact
        |
        v
Create or adopt SSH drop-in -> sshd -t -> reload verified daemon
        |
        v
User connects from desktop VS Code Stable using Remote-SSH
        |
        v
Remote-SSH downloads its matching Microsoft server
        |
        v
User runs `tvr server scan` / `tvr server patch --all`
        |
        v
TVR validates launcher signature -> backup -> patch -> verify
        |
        v
User reconnects; run end-to-end verify
```

TVR cannot patch a server commit directory before Microsoft Remote-SSH has installed it. The first connection may therefore be a bootstrap attempt, followed by a TVR patch and reconnect. The CLI must explain this clearly and never claim the server is ready before its launcher passes verification.

## 8. Update lifecycle

Microsoft may install a new server commit after the desktop client updates. TVR discovers directories under `$HOME/.vscode-server/bin/`; it does not infer server versions from a hard-coded commit. `tvr sync` is explicit and one-shot. In v1 there is no watcher, daemon, Android service, Termux:Boot integration or scheduled background job.

For a newly discovered commit:
1. identify whether it is fully installed;
2. locate expected launcher;
3. calculate metadata and compare to reviewed profiles;
4. report `supported`, `already-patched`, `pending`, `incomplete` or `unknown`;
5. patch only supported profiles and only after approval;
6. preserve prior commits untouched unless user selects one explicitly.

## 9. Trust boundaries and ownership

| Resource | Owner | TVR rule |
|---|---|---|
| Android/Bionic runtime | Android OS | Never replace or globally reconfigure. |
| Termux core packages and filesystem | Termux | Use supported package tools; discover paths. |
| APT glibc feed | Termux `glibc-repo` source-enabler + separately maintained `termux-glibc` APT feed | Verify package origin and signed metadata through existing APT trust; record the actual signer. Do not confuse source-enabler with runtime packages. [R-18] [R-19] [R-21] |
| Pacman glibc sources | `termux-pacman/glibc-packages` community project | Separate `gpkg` / `gpkg-dev` routes; v1 detects read-only and does not automate either. Never mix them. [R-13] [R-22] |
| Main `sshd_config` and authentication files | User / Termux OpenSSH | Read and validate; don't rewrite. |
| TVR SSH drop-in | TVR only if created/adopted with ledger | Own only exact file. |
| Windows SSH config/keys | User / Windows | Never modify. |
| Microsoft server tree | Microsoft Remote-SSH | Preserve; patch only one approved launcher. |
| TVR state/backups/logs | TVR | Restrictive local permissions; no credentials. |

## 10. Failure and recovery principles

- Unknown runtime or launcher: report and stop.
- Invalid SSH config: do not reload daemon.
- Backup failure: do not mutate target.
- Validation failure: rollback only if target is still the transaction's version.
- Concurrent mutation: lock or abort.
- Changed file after plan: invalidate plan and require a new plan.
- Unverifiable daemon identity: do not send signal.
- User-modified managed file: do not overwrite during rollback or uninstall.

## 11. Uninstall and restoration

The launcher file is Microsoft's file with a TVR-owned patch; it is not a TVR-created file. Uninstall must restore the exact original launcher from the verified backup if, and only if, its current bytes still match the recorded TVR post-patch hash. If Microsoft or the user changed it after TVR patched it, leave it untouched and report a conflict. A TVR-created SSH drop-in can be removed if ownership and hash verify; a pre-existing/adopted file is preserved unless the user explicitly approves removal. Shared glibc packages are retained by default. Never delete Microsoft's full server commit directory.

See `STATE_MACHINES.md`, `DATA_CONTRACTS.md` and `SECURITY.md` for normative details.


## 12. V1 package-manager boundary

`runtime` first identifies the active Termux package format/manager. The `pkg` wrapper may invoke APT or Pacman; package manager identity is discovered, not guessed. [R-20] [R-25]

- Debian/APT format: v1 may configure the separate glibc APT feed through the Termux `glibc-repo` package, after explicit approval and normal APT signature verification against the device's existing trusted keyring; TVR confirms the feed metadata with gpgv against that keyring and fails closed when nothing verifies. `glibc-repo` is a source-enabler; `glibc` and `patchelf-glibc` are separate packages. `glibc-runner` is optional. [R-18] [R-19] (amended 2026-12-28; see the decision log)
- Pacman format: v1 does not add `gpkg` or `gpkg-dev`, does not switch package manager and does not install packages. Existing runtime can be diagnosed read-only if provenance is known. The two community sources must not be mixed. [R-22]
- Package manager effects are external side effects. The transaction engine can restore TVR-owned config/files but cannot guarantee package database/dependency rollback.

## 13. Network and licensing boundary

Remote-SSH owns Server download. It normally tries remote download and may fall back to downloading on the desktop and transferring to the host. Extension installation may need Marketplace/CDN endpoints; the authenticated SSH tunnel carries the established client/server communication. TVR does not act as proxy or payload mirror. [R-24]

TVR does not bundle Microsoft Server or Remote-SSH. Because it modifies a Microsoft-managed launcher, public product distribution is subject to a licensing review gate; do not claim Microsoft endorsement or legal clearance. [R-23]
