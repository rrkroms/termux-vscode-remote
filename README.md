# Termux VS Code Remote (TVR)

Run Microsoft's own **VS Code Server** natively on your Android phone with
Termux — no proot, no Ubuntu, no VSCodium fork — and connect to it from your
desktop with the official **Remote-SSH** extension.

`tvr` is a Bash CLI that prepares your device, keeps the server running
across Microsoft's updates, and can undo everything it did.

---

## What it does

- **Installs and verifies the glibc runtime** the VS Code Server needs
  (Android uses Bionic; the server needs GNU/Linux libraries — TVR sets up
  the isolated runtime and proves it works, without touching your Termux).
- **Wires the environment through SSH** so the server gets what it needs on
  every connection (one managed drop-in file, validated before any reload).
- **Keeps the server working when Microsoft updates it.** Each desktop VS
  Code update ships a fresh server whose launcher breaks under Bionic — TVR
  detects the new version and patches exactly one launcher file, with a
  backup and a way back.
- Everything is transactional: planned → approved → backed up → applied →
  verified → recorded, with rollback.

## Requirements

| | |
|---|---|
| Android device | **Real hardware**, AArch64. Android-in-Android VMs (VMOS-class) cannot run the glibc runtime. |
| Termux | Debian/APT package format (the standard Termux). |
| OpenSSH | `sshd` running in Termux, reachable from your desktop. |
| Desktop | Windows/macOS/Linux **VS Code Stable** with the official **Remote-SSH** extension. |

## Quick start

On the Android device, inside Termux:

```bash
pkg install -y git openssh
git clone https://github.com/rrkroms/termux-vscode-remote.git
cd termux-vscode-remote
chmod +x tvr                   # zip downloads drop the exec bit; harmless otherwise

./tvr runtime install --yes    # glibc runtime, signature-verified, provenance recorded
./tvr ssh configure --yes      # SSH drop-in with the three server variables
./tvr doctor                   # health check — everything should read PASS
```

On the desktop, connect once (`Remote-SSH → your device`). Microsoft's
extension downloads its server automatically — **TVR never downloads it**.
Expect an "unsupported host" banner: Android is not on Microsoft's supported
list. That is expected and accepted.

After the first connection:

```bash
./tvr server scan              # classifies the installed server
./tvr runtime verify           # proves Node runs through the glibc runtime
```

## Keeping it working across VS Code updates

Each desktop VS Code update ships a **fresh, unpatched server** to the
device. The loop:

```bash
tvr sync                       # shows the new commit (blocked until reviewed)
tvr server verify <commit>     # fixture facts for the new launcher
# enable the new commit's profile, then:
tvr server patch <commit> --yes
```

Full details — including recovery, rollback and uninstall — in
[`docs/OPERATIONS.md`](docs/OPERATIONS.md).

## What TVR never touches

- Your SSH keys, `authorized_keys`, host keys or `sshd` main configuration.
- Your `.bashrc`, `.profile` or any shell startup file.
- Microsoft's server payload: Node, `server-main.js`, extensions — only one
  approved launcher file is ever modified, and only after its exact
  structure and hash match a reviewed profile.
- The global Termux environment: no `PATH` changes, no global `LD_PRELOAD`
  changes — the glibc runtime is isolated to the server process.

## Status: beta

- The full workflow is **accepted end-to-end** on a real AArch64 device with
  a desktop VS Code Stable 1.151.1 client (see `docs/CONTEXT.md` §17).
- **Beta** because the complete fresh-device path (bare Termux → install →
  configure → connect) has not yet been proven on real hardware — the
  reference device had a working setup that TVR preserved untouched.
- 391 assertions across 13 test suites pass; every mutation is a recorded,
  reversible transaction.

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

TVR's own code is licensed under the [MIT License](LICENSE).

## Documentation

| Document | Contents |
|----------|----------|
| [`docs/OPERATIONS.md`](docs/OPERATIONS.md) | The maintenance runbook: updates, health checks, recovery, uninstall |
| [`docs/PROJECT_SPEC.md`](docs/PROJECT_SPEC.md) | Requirements, scope, acceptance criteria |
| [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) | Component and process boundaries |
| [`docs/API_SPEC.md`](docs/API_SPEC.md) | Every command and its exit semantics |
| [`docs/SECURITY.md`](docs/SECURITY.md) | The security model and trust decisions |
| [`docs/TESTING.md`](docs/TESTING.md) | Test matrix, evidence model, release checklist |
| [`docs/CONTEXT.md`](docs/CONTEXT.md) | Verified observations and the acceptance record |
| [`docs/REFERENCES.md`](docs/REFERENCES.md) | External sources behind every technical claim |
