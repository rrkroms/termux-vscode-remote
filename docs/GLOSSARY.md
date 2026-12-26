# Glossary

| Term | Meaning in TVR |
|---|---|
| Android | Host operating system running the Termux application. |
| ARM64 / AArch64 | 64-bit ARM instruction-set architecture targeted by the initial reference test. It is not a guarantee that every ARM64 Android device is compatible. |
| Bionic | Android's native C library and dynamic-linker environment. Termux native utilities rely on Android's runtime model. [R-16] |
| glibc | GNU C Library. TVR uses a separately installed glibc runtime for Microsoft's Linux server Node process; it does not replace Bionic. |
| Termux | Android terminal environment and package ecosystem. Its runtime paths are discovered through `$HOME` and `$PREFIX`. [R-10] |
| `$PREFIX` | Active Termux package prefix, discovered from the environment. Do not hard-code the default absolute directory. |
| `$HOME` | Active Termux user's home directory, discovered at runtime. Do not publish a user's literal home path. |
| `LD_PRELOAD` | Dynamic-loader environment variable used in the native Termux environment for preload behavior. A Bionic preload can conflict with glibc executables. TVR preserves it globally and clears it only for the server-launch process. [R-14] |
| `glibc-runner` / `grun` | Community package utility for running glibc-based commands in Termux with an adapted environment. TVR may use it for diagnostics, but must verify actual behavior and cannot assume it replaces direct loader validation. [R-14] |
| ELF interpreter | Dynamic loader path recorded in an ELF executable's program headers. The server Node binary initially referenced a conventional Linux loader path unavailable in the Android filesystem namespace. |
| RPATH | ELF runtime library search path manipulated by `patchelf`. Microsoft's launcher may set this to the supplied glibc library directory. [R-03] [R-05] |
| `patchelf` | Utility that edits ELF metadata, including interpreter and RPATH. TVR verifies the glibc-linked binary used by Microsoft's launcher. [R-15] |
| VS Code Stable | Microsoft's production VS Code client channel. TVR v1 does not require Insiders. |
| Remote-SSH | Official VS Code extension that connects to an SSH host and installs/runs Microsoft's VS Code Server there. [R-01] |
| VS Code Server | Microsoft's server-side component installed by Remote-SSH. TVR does not redistribute or replace it. [R-04] |
| Server commit | Build identity used by VS Code to select the matching server installation directory. TVR discovers commit directories rather than hard-coding one. |
| Launcher | Microsoft's shell script that starts its server-side Node process and, when configured, performs custom-glibc `patchelf` operations. |
| Launcher profile | TVR's reviewed, versioned description of a known launcher structure, exact insertion point, hash/signature rules and verification procedure. |
| `SetEnv` | OpenSSH server directive that sets environment variables for session processes. TVR uses one directive with all three Microsoft glibc variables. [R-07] |
| SSH drop-in | A separate configuration file included by the main `sshd_config`, allowing narrowly scoped TVR ownership. |
| Control plane | TVR CLI and management modules. It configures and validates but does not proxy the Remote-SSH data connection. |
| Execution plane | OpenSSH session and Microsoft's VS Code Server process on Termux. |
| Transaction | One approved TVR mutation with preflight, backup, apply, validation, commit or rollback. |
| Ownership ledger | State describing exactly which paths/entries TVR created, adopted or modified. |
| Adopt | Explicitly record an existing matching file as managed only after checking its content, ownership and backup/recovery requirements. |
| Sync | One-shot scan and handling of newly installed server commit directories. It is not a background daemon. |
| Verified | Demonstrated in the recorded reference test environment. |
| Planned | Designed but not yet implemented/tested as TVR functionality. |
| Unsupported | Outside product scope or not established by available compatibility evidence. |


| Term | Meaning |
|---|---|
| `glibc-repo` | Termux package that configures the separate APT glibc feed; it is not the glibc runtime itself. [R-18] |
| `gpkg` / `gpkg-dev` | Separate community Pacman-oriented glibc package sources. They must not be combined; TVR v1 does not automate either route. [R-22] |
| Package format | Termux rootfs format (`debian` or `pacman`) that determines whether `pkg` wraps APT or Pacman. [R-20] [R-25] |
| Session propagation | Proof that `SetEnv` variables are present in an actual fresh SSH login session, separate from static `sshd -T` output. |
| Launcher profile | TVR-reviewed, versioned data declaration for an exact Microsoft Server launcher structure/commit; not a shell script. |
