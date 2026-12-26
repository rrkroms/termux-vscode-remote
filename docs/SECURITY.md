# Security model and requirements

TVR modifies SSH configuration and a program launcher. These operations affect remote access and code execution, so the tool must fail closed on ambiguous inputs.

## 1. Assets

- SSH daemon availability and authentication integrity.
- Android/Termux native runtime integrity.
- glibc package integrity and repository signing trust.
- Microsoft server launcher integrity.
- User files and source workspaces.
- TVR backups, transaction manifests and ownership records.
- User identity/network metadata that may appear in diagnostics.

## 2. Threats

- Malicious or compromised package repository or signing key.
- Stale/changed upstream launcher being patched using an obsolete anchor.
- Malicious files or symlinks in server directories.
- State/manifest tampering causing TVR to modify or remove an unrelated file.
- PID reuse or selecting an SSH session child instead of the listener daemon.
- Concurrent TVR processes racing to edit the same target.
- Partial writes, low storage or process termination during a mutation.
- User changes after TVR installation being overwritten during repair/uninstall.
- Sensitive identifiers or environment values leaking into public logs/reports.

## 3. Trust model

Trusted inputs are limited to:
- installed TVR code from a verified project distribution;
- platform package manager and its validated signing chain;
- current user approval for repository trust and each mutation;
- a launcher profile reviewed and tested against a captured exact server artifact.

Untrusted inputs include:
- user configuration and state files;
- process output and filenames;
- downloaded/installed server directory content until verified;
- environment variables;
- external repository metadata until signing key/fingerprint is verified;
- mutable upstream `main` branch content.

Never `source` or execute config, manifests, logs, profile files, server scripts during inspection, or repository metadata. Launcher scripts are executable by Microsoft Remote-SSH as part of normal server startup; TVR must edit only after a static content inspection and must not run them in a privileged context.

## 4. Repository trust and package installation

Termux `pkg` is a wrapper around APT or Pacman depending on the installed rootfs/package format. Detect the actual manager before invoking it; never infer APT from the existence of `pkg`. [R-20] [R-25]

V1 automatically installs packages only on Debian/APT-format Termux. The current Termux `glibc-repo` package recipe writes an APT source pointing at the separate glibc package feed and runs an index refresh for Debian-format installs. It configures a source; it does not install glibc. [R-18]

APT installation sequence contract:

1. Verify the existing Termux APT installation and package database are healthy.
2. Confirm `glibc-repo` candidate is from the existing trusted Termux APT source, not a lookalike source.
3. Show that installing `glibc-repo` adds the separate `termux-glibc` source and its post-install action invokes `apt update`; APT may fetch and validate that source's signed index during this step.
4. Require explicit user approval before enabling that source.
5. After the package action completes, inspect the resulting source stanza and APT verification evidence. Confirm the feed URI/distribution/component and extract the actual signer fingerprint using a method proven to expose the signer of the exact feed metadata APT accepted. Compare the complete fingerprint with the independently reviewed fingerprint pinned in the TVR release profile. Do not infer the fingerprint from a key filename, repository owner, or `GOODSIG` short ID. If the output does not reliably identify the signer, stop. Record the source tuple, complete fingerprint and package metadata. Until the fingerprint is pinned, installation is blocked.
6. Only after the signer match is proven, install `glibc` and `patchelf-glibc` from the verified feed. Do not run a redundant `apt update` if the source-enabler post-install already refreshed indexes, unless a later explicit refresh is required and verified. `glibc-runner` is optional; it is not assumed to be present in the APT feed and must not be installed from a different ecosystem without a separately reviewed profile. Direct use of the glibc loader is the validated runtime path. [R-14]
7. Stop on missing key, `NO_PUBKEY`, `BADSIG`, unsigned/expired metadata, source-origin mismatch, TLS failure, or any unauthenticated warning. No override is allowed.

The current Termux keyring recipe deliberately skips linking `termux-pacman.gpg` into APT's trusted-key directory. Do not import the Pacman organization key into APT as a workaround. This recipe alone does not prove the signer for the current glibc feed. The actual signed metadata must validate using the installed APT trust chain, and its complete signer fingerprint must independently be reviewed and pinned in the TVR release profile. Until that profile value exists, automated runtime installation remains disabled. [R-19]

The separate `termux-pacman/glibc-packages` route documents `gpkg` and `gpkg-dev` and says to use only one. TVR v1 does not automate either Pacman route, does not add Pacman repositories, and does not migrate an APT installation to Pacman. Existing Pacman runtime may be inspected read-only when paths and package provenance can be proven. [R-13] [R-22]

Never use `trusted=yes`, `AllowUnauthenticated`, `AllowInsecureRepositories`, `--allow-unauthenticated`, curl-to-shell, or an arbitrary third-party key URL. No repository/key action may be bypassed with `--yes`.

Package transactions may change dependency state and execute maintainer scripts. TVR records these as external package side effects. TVR cannot claim to reverse them by restoring files, cannot manually delete package-owned files, and does not automatically downgrade/uninstall packages during rollback.

## 5. Path and filesystem safety

- Resolve all managed roots from `$HOME` and `$PREFIX` and verify expected directories.
- Canonicalize target paths; ensure they remain within allowed roots.
- Reject traversal, path escape, unexpected symlinks, non-regular files, unsupported hard links, device files and special files.
- Open/inspect the actual target after preflight and re-check before write.
- Use a same-directory temp file and atomic rename.
- Preserve file mode; fail if it cannot be preserved safely.
- Verify backups by SHA-256 and byte count before mutation.
- Re-check target hash immediately before rollback/uninstall.
- Never overwrite an existing backup whose content differs from the expected original.

## 6. SSH safety

- Never create a weak SSH configuration to make Remote-SSH connect.
- Do not change authentication methods, password login, public-key settings, host keys, authorized keys, users, bind address, port or firewall.
- Only add the three Microsoft environment variables in a dedicated drop-in after confirming the Include chain.
- Use one `SetEnv` directive with all three assignments. [R-03] [R-07]
- Run `sshd -t` before any reload; failure means no reload.
- Inspect effective settings and verify a fresh session.
- Never send `SIGHUP` to a process solely because it has `sshd` in its command name. Revalidate PID, owner, executable, argv and start-time metadata.
- If the daemon cannot be safely identified, stop and tell the user how to reload it manually.

## 7. Launcher patch safety

- Patching must be driven by a reviewed profile, not fuzzy text search.
- Require exact commit/structure/hash criteria. If only a structural profile is feasible, it must still require a unique `ROOT` assignment and known Microsoft patchelf block with validated neighboring context.
- Back up exact bytes/mode and hash before patching.
- Insertion must be exactly once and idempotent.
- Do not patch Node or any other ELF file. Microsoft owns `patchelf` operations for its Node payload. [R-03] [R-05]
- Verify original backup, patched file and expected mode after atomic rename.
- On unknown launcher change, do not try alternate anchors automatically.

## 8. Locking and transaction integrity

- All mutating commands acquire a single application lock under TVR state.
- Lock metadata includes a random transaction ID, PID, start timestamp and process start identity; PID alone is insufficient.
- A stale lock is never auto-deleted solely by age. `doctor` classifies it and offers explicit recovery after rechecking process identity.
- Each target is protected by pre/post hashes.
- Do not roll back a path that the user modified after TVR's operation.
- Incomplete rollback is an explicit error and requires manual review.

## 9. Least privilege

TVR should operate as the normal Termux application user and must not require root. Do not request broad Android permissions. Do not use `su`, `tsu`, `sudo` or Android debugging privileges.

## 10. Uninstall and ownership safety

Uninstall must restore a TVR-patched Microsoft launcher only if the live file hash still matches the transaction's recorded post-patch hash and the original backup verifies. If the user or a Microsoft update changed the launcher, do not overwrite it; retain the backup and report a conflict. A TVR-created SSH drop-in may be removed only after path and hash verification. A pre-existing/adopted file is preserved unless the user explicitly chooses removal. Shared glibc packages and Microsoft's server directory are retained by default.

## 11. Security release gates

Before release, tests must cover repository-key mismatch, malformed repository metadata, symlink/path escape, malicious state data, hash mismatch, corrupted backup, concurrent operation, interrupted atomic replacement, SSH config failure, incorrect daemon PID, unknown launcher, and user modification after patching.


## 12. Microsoft licensing and distribution boundary

TVR must not bundle, redistribute, mirror, replace or independently launch a Microsoft Server payload; the user's own VS Code client and Remote-SSH extension install/manage their matching Server. Microsoft's FAQ documents limits on public/commercial services built on Remote Development components and restrictions on manipulating those components through other extensions. TVR is a local CLI, not a VS Code extension or hosted service, but it modifies a Microsoft-managed launcher. Obtain legal/licensing review before public product distribution and do not claim Microsoft endorsement or permission. [R-23] The license for TVR's own repository is a separate unresolved maintainer decision; do not add a LICENSE file or describe the project as open source under a specific license until selected.
