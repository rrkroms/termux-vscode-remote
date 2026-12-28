# Configuration and managed files

This document defines the files and environment TVR may inspect or manage. `$HOME` and `$PREFIX` are discovered from the active Termux runtime; no default Android app-data path is assumed. [R-10]

## 1. Ownership classes

| Class | Meaning | Example | TVR behavior |
|---|---|---|---|
| TVR-owned | Created by TVR and recorded in its ledger | `$PREFIX/bin/tvr`, `$PREFIX/lib/tvr/`, state files | May update/remove through transactions. |
| Adopted | Pre-existing file explicitly accepted into TVR management | Matching SSH drop-in or prior launcher backup | Must record pre-adoption hash and user consent; do not claim TVR created it. |
| External-managed | Owned by another package/project | `$PREFIX/glibc/` libraries, Termux OpenSSH binaries | Inspect and verify; change only via owning package manager. |
| Microsoft-managed | Installed by VS Code Remote-SSH | `$HOME/.vscode-server/bin/<commit>/` | Discover; modify only the exact approved launcher insertion and keep original backup. |
| User-owned | User settings, SSH keys, source code, shell startup | `.bashrc`, `.ssh/`, projects | Read-only; never overwrite or remove. |

## 2. TVR install paths

Proposed default layout:

```text
$PREFIX/bin/tvr
$PREFIX/lib/tvr/
  tvr.sh
  modules/*.sh

$HOME/.config/tvr/
  config.v1

$HOME/.local/state/tvr/
  state.v1
  ownership.v1
  transactions/<transaction-id>/manifest.v1
  backups/<backup-id>/{original,manifest.v1}
  locks/mutation/owner.v1
  logs/tvr.log
```

The layout is fixed to the `$HOME` locations above. If `$XDG_CONFIG_HOME` or `$XDG_STATE_HOME` is set, v1 explicitly ignores them and always uses the `$HOME`-derived roots above; it never partially honors XDG conventions. The backups layout is flat, matching `DATA_CONTRACTS.md` §1.

State and backup directories must have restrictive permissions (normally owner-only where supported). No private credentials are stored in these directories.

## 3. Termux path discovery

At startup, validate that the process is running in Termux and that `$PREFIX` and `$HOME` are non-empty, absolute, existing directories with expected ownership/permissions. Use these values to derive:

- package prefix: `$PREFIX`;
- SSH config root: `$PREFIX/etc/ssh/`;
- SSH drop-in directory: `$PREFIX/etc/ssh/sshd_config.d/`;
- glibc package root if installed: `$PREFIX/glibc/`;
- user server root: `$HOME/.vscode-server/`;
- TVR config/state roots.

Do not synthesize the prefix by concatenating `/data/data/...`; Termux path layout varies with installation and environment. [R-10]

## 4. Glibc runtime paths

The reference package layout used:

```text
$PREFIX/glibc/lib/ld-linux-aarch64.so.1
$PREFIX/glibc/lib/
$PREFIX/glibc/bin/patchelf
$PREFIX/glibc/bin/getconf
```

These are observations, not universal constants. TVR must discover the loader for the active architecture, query package ownership and verify executable/library metadata. It must not create symlinks or copy runtime files to mimic these paths when the package layout changes.

The custom-glibc variables are generated from discovered paths:

```text
VSCODE_SERVER_CUSTOM_GLIBC_LINKER=<discovered loader>
VSCODE_SERVER_CUSTOM_GLIBC_PATH=<discovered library directory>
VSCODE_SERVER_PATCHELF_PATH=<discovered glibc-compatible patchelf>
```

Microsoft documents the meaning of these variables. [R-03]

## 5. OpenSSH configuration

### 5.1 Required precondition

Inspect `$PREFIX/etc/ssh/sshd_config` and its supported include chain. A dedicated drop-in is valid only when the main configuration actually includes its directory. Do not infer this from the directory's existence.

If include is absent, malformed, conditional in a way TVR cannot evaluate, or overridden by a command-line config path, TVR must stop and report the exact blocker. v1 must not inject an Include into the user's main config automatically.

### 5.2 Managed drop-in

Proposed path:

```text
$PREFIX/etc/ssh/sshd_config.d/90-vscode-glibc.conf
```

Proposed content (all three values on one directive):

```sshconfig
SetEnv VSCODE_SERVER_CUSTOM_GLIBC_LINKER=<absolute-loader-path> VSCODE_SERVER_CUSTOM_GLIBC_PATH=<absolute-library-directory> VSCODE_SERVER_PATCHELF_PATH=<absolute-patchelf-path>
```

Do not split assignments across multiple SetEnv lines. OpenSSH configuration uses first-obtained-value behavior, and the historical Termux test showed one combined line was required for all three values to be visible. [R-07]

### 5.3 Conflict rules

- If the candidate path does not exist, TVR may create it after backup/transaction planning.
- If it exists and exactly matches the generated content, offer explicit adoption.
- If it exists with different content, do not rewrite it; report a conflict.
- If the same variables appear elsewhere, inspect ordering and effective config; do not append duplicate assignments.
- If TVR detects values supplied through command-line options or another config source, report the effective value and stop if safety cannot be proven.

### 5.4 Validation and reload

Run `sshd -t` using the same config selection as the live daemon. If available, inspect `sshd -T`; then find and validate the main daemon process. Send `SIGHUP` only after rechecking process identity. Verify in a new SSH session. [R-07] [R-08]

TVR does not create SSH keys, edit `authorized_keys`, enable password login, alter host keys, change the listening port, or install Windows client configuration.

## 6. User shell files

`$HOME/.bashrc`, `$HOME/.profile`, `$PREFIX/etc/bash.bashrc` and other shell startup files are not the supported propagation mechanism for non-interactive SSH server startup in this design. TVR may inspect presence for diagnostics but must not edit them. The verified session propagation uses the SSH daemon's `SetEnv` mechanism.

Never globally:
- add `$PREFIX/glibc/bin` to `PATH`;
- unset or replace `LD_PRELOAD`;
- export Microsoft server variables from a user startup file;
- change shell interpreter or login shell.

## 7. Microsoft server directories

Remote-SSH maintains its server under the user's server root, observed as:

```text
$HOME/.vscode-server/bin/<commit>/
```

The exact directory structure is Microsoft-managed and version-dependent. TVR only uses it for discovery. The one planned managed child file is the validated launcher script. A TVR backup must be outside the Microsoft server directory and indexed by commit and original hash.

If a pre-existing manual backup such as `code-server.termux-original` is detected, do not overwrite or automatically claim it. Verify the bytes/hash and ask to adopt it into TVR's ownership ledger.

## 8. User-facing config file

`config.v1` uses the exact versioned TSV format in `DATA_CONTRACTS.md`; there is no `key=value` alternative. V1 allows only `log_level`, `redact_exported_paths` and `server_root_policy=default`. No custom repository URL, signing key, server-root path, credentials, IP, SSH alias or shell snippet is accepted. Do not `source` or execute configuration data.

Do not store key material, passwords, SSH tokens, raw environment dumps or network credentials.

## 9. Package-manager and repository ownership

Termux's `pkg` command wraps APT or Pacman depending on the package format in the installed Termux rootfs. TVR must detect the underlying manager before any package operation. [R-20] [R-25]

**V1 automated package installation is APT/Debian-format only.** “Debian-format” refers only to the package management format used by the existing Termux rootfs, not to installing Debian, a Debian userspace, Proot or another distribution. When APT is detected, the documented `glibc-repo` package configures a separate glibc APT source; it does not install the runtime itself. The current recipe names the `termux-glibc` source and triggers an APT index refresh in Debian-format installs. [R-18] The runtime packages `glibc` and `patchelf-glibc` are then installed using the existing Termux package manager after source/signature verification. `glibc-runner` is optional. [R-14]

For Pacman-format Termux, TVR v1 must not install, switch managers, add `gpkg` or `gpkg-dev`, or mix sources. It may report existing runtime facts read-only. The community wiki says to use only one of `gpkg` and `gpkg-dev`; TVR v1 does not automate either route. [R-22] The package route used in the historical reference test is unknown; this APT-only policy is a new v1 product decision, not a retrospective description of that test.

Do not add an APT key manually. `termux-keyring` currently excludes the `termux-pacman` key from APT trusted-key links, so the Pacman organization key must not be imported into APT as a shortcut. APT must verify the glibc feed's signed metadata through the existing Termux APT trust chain; TVR additionally confirms the metadata with gpgv against the device's trusted keyrings and blocks installation when nothing verifies. No fingerprint is pinned in TVR source. [R-19] (amended 2026-12-28; see the decision log)

Package-manager operations may change dependencies and run maintainer scripts. They are recorded as external effects and are not rolled back by restoring files. TVR leaves installed shared glibc packages in place during normal uninstall.

## 10. Launcher profile storage

The launcher profile file is TVR-owned configuration, installed locally per
device at `$PREFIX/etc/tvr/launcher-profile` (mode 600). It is never shipped
in the public repository: profile IDs are compiled into the release
(`DATA_CONTRACTS.md §9`), and the fixture evidence lives in the local QA
record (`CONTEXT.md`). The entry point uses this path only when the file
exists; without it, no production profile is enabled and every launcher is
`UNKNOWN_PROFILE` (fail closed).
