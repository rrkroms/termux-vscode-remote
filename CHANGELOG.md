# Changelog

All notable changes to TVR are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project
versions follow [Semantic Versioning 2.0.0](https://semver.org/spec/v2.0.0.html).

## [1.0.0-beta.1] — 2026-12-28

Feature-complete first release. **Beta**: the complete fresh-device path
(bare Termux → runtime install → SSH configure → first connection) has been
exercised end-to-end only on a virtual machine whose exec layer cannot run
the glibc runtime; on real hardware it is verified up to the runtime
boundary on the reference device, whose working setup pre-dated TVR and was
preserved untouched. Stable `1.0.0` follows when the fresh-device path is
proven on real hardware.

### Added

- Platform detection (Bionic/Termux path discovery, package-format
  provenance with Debian/APT and Pacman classification).
- State engine: `state.v1`, transaction manifests, atomic validated writes,
  mutation lock with owner evidence and stale-lock recovery.
- Runtime provenance and package installation through the existing trusted
  APT keyring (no pinned fingerprints, no insecure flags), with recorded
  provenance and rollback limits; runtime verification (loader, glibc
  version, libstdc++ symbols, patchelf, kernel, Node-through-loader,
  Bionic regression, environment-drift checks).
- OpenSSH integration: include-chain analysis, managed drop-in with one
  `SetEnv` directive, adoption/conflict classification, `sshd -t` gating,
  verified daemon reload, and the desktop-originated fresh-session proof.
- Launcher compatibility: commit discovery (both `code-server-linux.sh`
  and `code-server` layouts), structural classification, compiled profile
  IDs with locally installed profile files, profile-gated patching
  (transaction, lock, backup, atomic insert, verification) and conditional
  restore that refuses user-modified launchers.
- Lifecycle commands: `sync` (read-only plan; `--apply` for eligible
  commits), `doctor` (read-only checks), `repair` (stale-lock release,
  interrupted-transaction abort), `rollback` (post-hash and ownership
  gated), `uninstall` (ownership-proven removal only), `verify --scope`.

### Verified

- End-to-end acceptance on the reference AArch64 device (CONTEXT.md §17):
  desktop VS Code Stable 1.151.1 → official Remote-SSH → server through
  the glibc runtime; workspace, remote terminal with the three variables
  from the managed drop-in, Git operations; fresh-session receipt recorded.
- 391 assertions across 13 suites passing at release time.
- Fault recovery exercised live: stale-lock repair, interrupted-transaction
  abort, resumed-install stanza proof.

### Known limitations

- Android-in-Android VM environments (VMOS-class) cannot start the glibc
  loader (CONTEXT.md §15) — unsupported device class.
- The fresh-device path on real hardware remains to be proven (this beta).
- TVR is not endorsed by or affiliated with Microsoft; the unsupported-host
  banner is expected and recorded, never suppressed.
