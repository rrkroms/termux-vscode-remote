# Reference test context and technical findings

**Last consolidated:** 2026-12-25  
**Audience:** future contributors and local coding agents.  
**Privacy:** this document intentionally anonymizes the user, device product, account, host, network and filesystem identity.

This is a technical record of one manually working setup and the failures encountered while establishing it. It is not a general compatibility claim and not a record of a public support matrix.

## 1. Anonymized reference profile

| Dimension | Recorded evidence |
|---|---|
| OS | Android 13 / API level 33 |
| CPU architecture | `aarch64` / ARM64 |
| Root | Not rooted |
| Runtime | Native Termux; no Proot, Ubuntu, Debian, chroot, container or VM |
| Desktop client OS | Windows |
| VS Code client channel | Stable |
| VS Code client version tested | 1.151.1 |
| VS Code client commit tested | `5333c1dd678257d8b3d71cbd683e0923ad2d3d0` |
| Remote-SSH extension tested | 0.128.0 |
| Remote SSH transport | OpenSSH over a user-configured LAN connection and custom port; the exact address, port and SSH alias are intentionally omitted |
| glibc version observed | 2.44-0 |
| Node version in installed server | v24.22.3 |
| Server architecture | ARM64 Linux server payload |
| Result | Windows VS Code Stable connected to native Termux and opened the remote workspace/Git environment |

The exact device model, SoC, GPU, user name, IP addresses, SSH alias and absolute Android app-data paths are deliberately omitted. TVR must not depend on them. Paths in all implementation code are derived from `$HOME` and `$PREFIX`. [R-10]

## 2. Package and runtime observations

The manually working environment had these packages installed:

```text
glibc
glibc-runner
patchelf-glibc
```

Observed details:

| Component | Observed value / behavior |
|---|---|
| glibc package | `2.44-0` |
| glibc loader | `$PREFIX/glibc/lib/ld-linux-aarch64.so.1` |
| alternate loader command | `$PREFIX/glibc/bin/ld.so` was a symlink to `../lib/ld-linux-aarch64.so.1` |
| glibc library directory | `$PREFIX/glibc/lib` |
| glibc-linked `patchelf` | `$PREFIX/glibc/bin/patchelf`, version `0.19.1` |
| native Termux `patchelf` | `$PREFIX/bin/patchelf`, version `0.19.3`; do not confuse it with the glibc-linked binary used by Microsoft's launcher |
| `getconf` | `$PREFIX/glibc/bin/getconf` |
| C++ runtime | `libstdc++` package observed as 14.2.1-1 |
| required symbol | `GLIBCXX_3.4.25` was present |
| preload | normal Termux session included the Termux `LD_PRELOAD` helper |
| libc linker script | `$PREFIX/glibc/lib/libc.so` was a GNU linker script, not an ELF shared library |
| C++ library files | `libstdc++.so` and `libstdc++.so.6` were symlinks to `libstdc++.so.6.0.34` in the tested package |
| kernel release | Not captured in the available test record; this is an open verification item |

At the documentation check date, Microsoft's general Linux table specifies kernel >= 4.18, glibc >= 2.28, `libstdc++` >= 3.4.25 and `tar`; its Remote-SSH row additionally lists an OpenSSH server, Bash, and `curl` or `wget`. The FAQ's VS Code >= 1.99 base-requirements table also lists binutils >= 2.29 for the custom sysroot scenario. The reference record confirms the glibc version and C++ symbol but does **not** contain the kernel release or binutils version, so those requirements cannot be marked as verified for this test. [R-02] [R-03]

Package provenance caveat: a community project named `termux-pacman/glibc-packages` publishes a Pacman-oriented route, and a separate APT-oriented route is exposed through Termux's `glibc-repo` package and the `termux-glibc` APT feed. These are distinct package-management paths, not interchangeable instructions. [R-13] [R-18] [R-21] [R-22] The historical record proves only that the three package names were present; it does not prove which route installed them, which source was configured, or which signing key authenticated it. Do not treat the new APT-only v1 design as evidence about the old reference installation. Do not attribute the old test to either route. Do not copy an install command from this historical note or silently enable a third-party repository. V1's new-install policy is APT-only, subject to source/signature verification; the original test's provenance remains unknown unless original package metadata can be recovered.

## 3. Runtime boundary and verified commands

Termux's regular userland relies on Android Bionic and a preload helper. The glibc runner documentation describes conflicts when that Bionic preload is inherited by glibc programs. [R-14] The project must not convert this into a global environment edit.

The direct loader invocation below was verified for the installed Node binary after removing `LD_PRELOAD` only from that process environment:

```bash
env -u LD_PRELOAD \
  "$GLIBC_LOADER" \
  --library-path "$GLIBC_LIBDIR" \
  "$SERVER/node" --version
```

Observed output: `v24.22.3`.

The glibc `getconf` binary was also verified using the same scoped loader model:

```bash
env -u LD_PRELOAD \
  "$GLIBC_LOADER" \
  --library-path "$GLIBC_LIBDIR" \
  "$GLIBC_GETCONF" GNU_LIBC_VERSION
```

Observed output: `glibc 2.44-0`.

The exact variables above represent discovered paths; they are not pre-defined environment variables in the final product. An implementation must discover and validate them rather than reuse personal absolute paths.

The presence of `libc.so` as a linker script is expected in this package layout. An earlier inspection interpreted it as a malformed ELF file; that interpretation was incorrect. Do not replace it, delete it, or try to convert it into a shared object. The package manager owns it and related library links.

`grun --shell` did not behave consistently when called outside its intended runner context (one attempt printed a harmless notice that the shell was not running). The direct loader invocation above was the reliable validation method in this setup. TVR may still inspect `grun`, but must not assume every invocation form behaves equivalently.

The glibc `patchelf` executable was distinct from the native Termux `patchelf`; the Microsoft launcher variable must point to the glibc-compatible binary. Do not select `$PREFIX/bin/patchelf` simply because it appears first in native `PATH`.

## 4. Failures and corrections that must not be repeated

### 4.1 Global glibc PATH broke native Termux

An early attempt put `$PREFIX/glibc/bin` before the native Termux path globally. This caused native commands such as `ls` to select an incompatible glibc-linked program and fail with an invalid ELF header. Removing that global PATH line restored normal Termux operation.

**Rule:** TVR never adds `$PREFIX/glibc/bin` to global `PATH`. Do not modify `.bashrc` or other shell startup files to achieve this.

### 4.2 Global `LD_PRELOAD` removal is unsafe

An early idea was to unset Termux's preload globally. That would affect the normal Bionic environment. The working correction was scoped to the Microsoft server launcher only.

**Rule:** no `unset LD_PRELOAD` in `.bashrc`, `$PREFIX/etc/bash.bashrc`, SSH global environment or general TVR shell. Only the verified server launch process receives the correction.

### 4.3 `.bashrc` is not the SSH environment contract

A user `.bashrc` existed, and the three custom-glibc variables were present in it. They did not appear in a non-interactive SSH command environment. The SSH daemon configuration was the reliable propagation mechanism.

**Rule:** TVR inspects shell startup files only for diagnostics. It does not rely on `.bashrc` to pass server variables and does not rewrite user shell startup files.

The initial Remote-SSH attempt also printed `getconf: command not found` even though the glibc `getconf` binary existed under the isolated runtime prefix. Making `$PREFIX/glibc/bin` globally visible was not an acceptable fix because it broke native command resolution. The successful setup instead passed Microsoft's custom-glibc variables through SSH and relied on the launcher/runtime path. TVR must verify `getconf` explicitly through the isolated glibc loader, not add the glibc directory to global `PATH`.

### 4.4 `libc.so` is a linker script

`$PREFIX/glibc/lib/libc.so` was inspected and found to be a GNU linker script that references the versioned shared library, not a corrupt ELF binary. Replacing it would damage the package-managed sysroot.

**Rule:** inspect file type/contents in context; never rewrite package-owned library scripts or symlinks.

### 4.5 Multiple SetEnv directives did not propagate all values

Separate `SetEnv` lines resulted in only the first assignment being exposed in the tested daemon's effective configuration. Moving the three variable assignments onto one `SetEnv` directive caused `sshd -T` and a fresh SSH session to expose all three values.

**Rule:** produce one directive containing all three `NAME=value` pairs. Validate with `sshd -t`, inspect effective configuration, then open a fresh session and verify actual propagation. OpenSSH's config parser uses first-obtained-value behavior for directives, so order and existing configuration matter. [R-07]

### 4.6 Node existed but did not start directly

The server's Node file was present. The ELF interpreter path recorded in it was the conventional Linux loader path `/lib/ld-linux-aarch64.so.1`, which did not exist in the Termux Android filesystem view. Direct execution reported a missing interpreter / required file not found. Invoking it through the installed glibc loader worked.

**Rule:** distinguish a missing executable from a missing ELF interpreter. Validate the ELF interpreter and loader path; do not delete or re-download an already-present Node payload as the first response.

### 4.7 Launcher custom-glibc mechanism

The tested server directory followed this generic pattern:

```text
$HOME/.vscode-server/bin/<server-commit>/bin/code-server-linux.sh
$HOME/.vscode-server/bin/<server-commit>/node
$HOME/.vscode-server/bin/<server-commit>/out/server-main.js
```

The launcher structure observed in that test was materially equivalent to:

```sh
ROOT="$(dirname "$(dirname "$(readlink -f "$0")")")"

# Set rpath before changing the interpreter path
if [ -n "$VSCODE_SERVER_CUSTOM_GLIBC_LINKER" ] && \
   [ -n "$VSCODE_SERVER_CUSTOM_GLIBC_PATH" ] && \
   [ -n "$VSCODE_SERVER_PATCHELF_PATH" ]; then
    "$VSCODE_SERVER_PATCHELF_PATH" --set-rpath \
        "$VSCODE_SERVER_CUSTOM_GLIBC_PATH" "$ROOT/node"
    "$VSCODE_SERVER_PATCHELF_PATH" --set-interpreter \
        "$VSCODE_SERVER_CUSTOM_GLIBC_LINKER" "$ROOT/node"
fi

"$ROOT/node" ${INSPECT:-} "$ROOT/out/server-main.js" "$@"
```

This is historical observed structure. It must not be treated as an exact byte-for-byte fixture until a real launcher file from that exact server commit is captured, hashed and reviewed. The current Microsoft source is mutable. [R-05]

The tested Microsoft launcher read these variables:

- `VSCODE_SERVER_CUSTOM_GLIBC_LINKER`
- `VSCODE_SERVER_CUSTOM_GLIBC_PATH`
- `VSCODE_SERVER_PATCHELF_PATH`

When all were set, it invoked its configured `patchelf` to set the server Node binary's RPATH and ELF interpreter, then executed Node. This matches Microsoft's custom-glibc FAQ. [R-03] The current upstream requirement helper also checks for the custom linker variable when deciding whether to skip the standard prerequisite check; TVR must not treat that skip as independent proof of compatibility. [R-06] The current upstream launcher source is available as a discovery reference, but its `main` branch is mutable; use the exact installed commit fixture for patching. [R-05]

### 4.8 Working Termux-specific launcher correction

A backup was made of the launcher. The manually created backup used the filename `code-server.termux-original` inside the matching commit's launcher directory. TVR must detect a same-named file as a possible pre-existing backup, verify its contents/hash, and ask before adopting it; never overwrite it. This exact logical change was inserted immediately after its `ROOT=...` assignment and before its custom-glibc patchelf operations:

```sh
# Termux: isolate glibc server processes from Bionic preload.
unset LD_PRELOAD
```

After the environment variables propagated and the scoped correction was added, Windows VS Code Stable Remote-SSH connected successfully. This is one tested launcher layout, not a universal patch template.

**TVR rule:** match an explicit tested launcher signature; insert exactly once; preserve original bytes/mode; back up and hash; fail closed if the structure is different. Never directly patch Node.

## 5. OpenSSH findings

The main Termux OpenSSH configuration included the drop-in glob:

```text
Include <PREFIX>/etc/ssh/sshd_config.d/*.conf
```

A dedicated file named `90-vscode-glibc.conf` was used in the tested setup. Its portable form is:

```sshconfig
SetEnv VSCODE_SERVER_CUSTOM_GLIBC_LINKER=<absolute-glibc-loader-path> VSCODE_SERVER_CUSTOM_GLIBC_PATH=<absolute-glibc-libdir> VSCODE_SERVER_PATCHELF_PATH=<absolute-glibc-patchelf-path>
```

The placeholders must be replaced by discovered absolute paths under the active `$PREFIX`.

Observed validation sequence:
1. `sshd -t` passed.
2. `sshd -T | grep -i '^setenv'` showed the `SetEnv` assignments (case-insensitive matching was required in the test shell).
3. The main SSH daemon was reloaded with `SIGHUP` after its process identity had been checked.
4. A new Windows-initiated SSH session showed all three variables.
5. The session still had Termux `LD_PRELOAD`; it was intentionally left intact until the Microsoft launcher cleared it for the server process.

OpenSSH documents configuration validation and re-reading configuration on `SIGHUP`. [R-07] [R-08] A TVR implementation must find the main daemon dynamically and distinguish it from `sshd-session` children. It must never hard-code the historical PID or process arguments. The Termux `ps` implementation did not accept one desktop-style `ps -A -o PID,ARGS` form during testing; process discovery must probe supported interfaces or read validated `/proc` metadata rather than assume GNU/desktop `ps` behavior. The standalone `file` utility was also not installed in that environment, so it must not be a mandatory diagnostic dependency.

## 6. Microsoft client and server observations

| Item | Historical test value |
|---|---|
| Client | Microsoft VS Code Stable 1.151.1 (Windows x64) |
| Client commit | `5333c1dd678257d8b3d71cbd683e0923ad2d3d0` |
| Extension | Remote-SSH 0.128.0 |
| Server directory pattern | `$HOME/.vscode-server/bin/<commit>/` |
| Server Node version | v24.22.3 |
| Result | Remote-SSH connected; Termux workspace and Git were accessible |

These values document a test event, not pinned dependencies or a support promise. Future clients create different server commit directories. Microsoft Remote-SSH is responsible for downloading the matching server. [R-01] [R-04]

The UI displayed Microsoft's unsupported OS/environment warning. This is expected because Termux is not listed as a standard supported host and the setup relies on a custom runtime workaround. Do not hide, spoof or suppress this warning. [R-01] [R-03]

## 7. Existing components and ownership

- Existing Termux Python, Node.js, Git and OpenCode installations must be left alone; TVR does not depend on them.
- The browser-based `code-server` is a separate product and is not required for desktop Remote-SSH. Do not uninstall or reconfigure it.
- The Windows PC is only the client. TVR is installed on Termux and does not manage Windows SSH keys, VS Code settings or aliases.
- Microsoft owns `$HOME/.vscode-server` except for the exact, documented launcher adjustment and backup that TVR records. The original manual backup may exist already; TVR must detect and offer an explicit adoption flow instead of claiming ownership retroactively.

## 8. Unknowns requiring implementation-time evidence

1. Exact Android kernel release for the reference environment was not preserved.
2. Exact Termux app build/source channel was not preserved in the project record.
3. Original glibc repository bootstrap and signing-key fingerprint were not preserved.
4. Exact complete launcher bytes and SHA-256 were not preserved in this public handoff.
5. Minimum supported Termux/Bash/OpenSSH versions are not established.
6. Reliable process discovery/reload behavior across Termux OpenSSH versions remains to be tested.
7. Compatibility on additional Android releases, CPU architectures, devices and server commits is unverified.
8. Extension support beyond the basic terminal/workspace/Git checks is not established.

Do not fill these gaps by guessing. Capture them in reproducible fixture/test records before a release claim is made.


## 9. Initial Remote-SSH failure evidence

The available troubleshooting record preserves these initial diagnostic lines (not the complete original terminal transcript):

```text
bash: line 127: getconf: command not found
.../node: not found
exitCode==200
```

The exact launcher/download transcript around these lines was not retained. The error did not prove that the Node file itself was absent. Later inspection showed that the Node binary existed but its original ELF interpreter `/lib/ld-linux-aarch64.so.1` was not available in the Android filesystem view. Invoking the existing Node binary through the installed glibc loader succeeded and reported `v24.22.3`.

This distinction is critical: check executable existence, ELF interpreter and loader/library resolution separately before deleting or re-downloading a server payload.

## 10. Package installation provenance — unresolved

The historical notes confirm that `glibc`, `glibc-runner` and `patchelf-glibc` were installed through Termux package tooling, but do not preserve enough command output to prove whether the active rootfs used Debian/APT or Pacman, which repository source was enabled, the exact repository URL, or the signing-key fingerprint. Package names alone do not establish provenance. Do not claim that the successful historical runtime used the APT `glibc-repo` route or the Pacman `gpkg` route.

The current v1 design separately documents the available package routes and chooses APT/Debian-only automation. The original setup should be re-classified only if local package database and source metadata can still be recovered on the test device. Otherwise keep the original test provenance `unknown`.

## 11. Exact launcher artifact — unresolved

The historical launcher shape and the inserted `unset LD_PRELOAD` position are documented above, but the original full launcher bytes, SHA-256, file size and mode were not retained in the public handoff. Therefore this context is not an automatic patch profile. A new local QA capture from a precisely identified server commit is required before enabling any public launcher profile. Do not reconstruct the missing exact fixture from the mutable Microsoft `main` branch.

## 12. Early toolchain and platform evidence (2026-12-25)

**Evidence level:** verified-observation on one anonymized native Termux reference target; not a universal compatibility claim. Reproduction path: `bash tests/test-toolchain.sh` and `bash tests/test-platform.sh` in the repository (both read-only outside throwaway temporary directories).

| Probe / fact | Observed result |
|---|---|
| CPU architecture | `aarch64` (`uname -m`) |
| Bash | 5.3.20(1)-release — satisfies the provisional baseline (>= 5.1) |
| `stat -c '%a'` | Supported; mode round-trips through `chmod` |
| `readlink -f` | Supported; resolves symlinks and the running script's physical path |
| `mktemp -d <template>` | Honors the requested template directory |
| `sha256sum` | Prints `<64 lowercase hex>  <path>` for known content |
| Same-directory `mv` replacement | Replaces the destination atomically; source name removed |
| `mkdir` exclusive create | Second `mkdir` on an existing name fails (sequential semantics asserted; concurrency race not asserted in unit tests) |
| `ps` output | Runs read-only; observed header `PID TTY TIME CMD` — desktop-style `ps -A -o PID,ARGS` parsing remains prohibited (see §5) |
| `getconf` | Absent from the native Bionic PATH (expected); functional check happens under the isolated glibc loader |
| `sshd`, `pkg` | Present (existence-only probes; never invoked by tests) |
| Approved utility set | `env id uname date mkdir rmdir mktemp mv cp cmp rm chmod stat readlink sha256sum awk grep sed cut tr sort wc head tail ps` all present |
| Termux detection signals | `TERMUX_VERSION` non-empty, `$PREFIX/bin/pkg` existence, `$PREFIX/etc/termux` directory — all three fire on this target; detection requires at least two independent signals |
| `/proc/<pid>/stat` field 22 (starttime) | Readable and numeric via the post-`)` token parse — lock start-identity evidence available |
| `/proc/sys/kernel/random/boot_id` | Readable and hex-hyphen shaped — boot-mismatch staleness evidence available |
| `SRANDOM` | Expands to 32-bit values rendering as exactly 8 hex digits — TX/BK id generation viable without external tools |
| `tr` control-byte scan | Byte-oriented: detected NUL + C0 + 3 UTF-8 BOM bytes as exactly 5 unexpected bytes — the state-file raw pre-scan is viable (Bash `read -r` cannot see NUL bytes) |
| Deferred checks | Available storage, Android API/release, Termux package version — `UNKNOWN`/`SKIP` until a documented `TESTING.md` §2 amendment adopts their utilities |

## 13. Package-environment probes (2026-12-26)

**Evidence level:** verified-observation on the same anonymized native Termux APT-format reference target; mutable upstream surfaces (apt output format, `pkg` dispatcher content, `glibc-repo` recipe) must be re-probed at release QA. Reproduction path: `bash tests/test-runtime.sh` (fixtures only; zero live package-database reads).

| Probe / fact | Observed result |
|---|---|
| `$PREFIX/bin/pkg` dispatcher | A shell script that sources a setup helper and branches on `TERMUX_APP_PACKAGE_MANAGER` (values `apt`/`pacman`); static content shows both branches — it cannot decide the installed format by itself (corroborating signal only;) |
| APT tooling | `apt`, `apt-get`, `apt-cache`, `dpkg`, `dpkg-query`, `gpgv` present under `$PREFIX/bin` |
| Pacman tooling | `pacman` absent; no `$PREFIX/var/lib/pacman/local/`; no `$PREFIX/etc/pacman.conf` |
| dpkg status database | `$PREFIX/var/lib/dpkg/status` regular file with parseable `Package:`/`Status:` stanzas — the mandatory debian family signal |
| APT sources | `$PREFIX/etc/apt/sources.list.d/` present with deb entries |
| `apt-cache policy` format | Output is apt-version-dependent (mutable); parsers must fail closed to `unknown`/blocked — the exact format is re-captured at release QA alongside the signer-fingerprint evidence (TESTING §5 item 6) |
| External fetch | The R-18 `glibc-repo` recipe re-check attempted 2026-12-26; network fetch unavailable from the session — the REFERENCES register keeps its 2026-12-25 check date and must be re-verified before any release claim |

## 15. Android-VM exec-layer limitation (2026-12-28, verified on a second device)

A live install-and-verify run on a second, VM-based Android device (an
Android-in-Android virtual machine, kernel reported as `5.4.0-vmos`)
produced the following verified observations:

- The full `tvr runtime install` sequence committed successfully through
  TVR: feed setup, stanza proof (including the resumed-install path),
  signature verification against the device's existing trusted APT
  keyring, package installation and provenance recording. No TVR-side
  defect.
- Every loader-scoped glibc invocation then failed with
  `Could not find a PHDR: broken executable?` (rc 134), including the
  loader's own `--version`, from any path, with `LD_PRELOAD` removed and
  with seccomp disabled.
- The error string exists only in the VM's own `/system/bin/linker64`
  (Bionic), not in the glibc loader, which carries no `PT_INTERP` and is
  byte-identical to the copy that works on real hardware.
- Conclusion: the VM's exec layer routes non-Android ELF execution
  through its system linker; an interpreter-less glibc loader cannot
  start there. Android-in-Android VM environments are **unsupported**
  for the glibc runtime approach — a device-class limitation, not a TVR
  defect. Do not generalize it to real devices.

## 14. Runtime verification record (2026-12-26)

**Evidence level:** integration-tested on the same anonymized reference target; live `tvr runtime verify` run all-PASS. Reproduction: `tvr runtime verify` and `bash tests/test-verify.sh`.

| Check | Observed result |
|---|---|
| Loader | `$PREFIX/glibc/lib/ld-linux-aarch64.so.1` present, executable |
| Scoped loader invocation | `env -u LD_PRELOAD <loader> --library-path <libdir> getconf GNU_LIBC_VERSION` → `glibc 2.44-0` (the CONTEXT §3 verified method); session `LD_PRELOAD` untouched after the probe |
| glibc minimum | 2.44 >= 2.28 (R-02/R-03) |
| GLIBCXX | `GLIBCXX_3.4.25` byte-generation present in the sysroot's libstdc++ (byte-presence proxy for the version table; documented, not a full symbol audit) |
| glibc patchelf | 0.19.1 >= 0.18 (R-03) |
| Kernel | >= 4.18 (R-02; release still uncaptured in the anonymized record) |
| Server Node | SKIP — no Microsoft server installed yet; the row activates when Remote-SSH installs one |
| Native regression | Bionic `ls`/`cat` probes under PREFIX pass with the session PATH and preload intact |
| Environment drift | PATH excludes `PREFIX/glibc/bin`; session preload intact |
| libc.so | GNU linker script (expected shape; never rewritten by TVR) |

Environment note for testers: the tool/session shell must carry the normal Termux `LD_PRELOAD` (`libtermux-exec-ld-preload.so`) for `#!/usr/bin/env` shebangs to resolve; a shell started without it cannot directly exec `./tvr` (kernel returns ENOENT for `/usr/bin/env`) — child bash processes load the preload at startup and are unaffected. This is a session artifact, not a TVR defect.

Test counts at record time: CLI parser 27/27, platform 62/62, toolchain 21/21, transaction 33/33 (including a 12-round SIGKILL chaos loop and an 8-process parallel lock race), TSV codec/parser 63/63, state 18/18, backup 19/19, lock 29/29 (including the `-`-identity recovery-precedence cases) — `bash -n` syntax gate green over all shell files. Android API level and kernel release remain uncaptured for this record; they are release-gate items (see the release-gate notes).

## 16. Live launcher fixture record (2026-12-28, verified on the reference device)

The installed server (VS Code Stable 1.151.1, AArch64) launcher fixture was
captured on the reference AArch64 device and recorded for the production
launcher profile `real-aarch64-1-151-1`:

- server commit directory and launcher relative path match the profile;
- launcher mode `700`; the launcher already contains the accepted insertion
  (`unset LD_PRELOAD` after the root assignment, before the patchelf
  condition), applied before TVR existed and preserved untouched;
- the profile fixture hash equals the current launcher bytes, so `server
  scan` classifies the state `ALREADY_PATCHED` and the patch engine refuses
  further modification (verified live; fail-closed order: structure,
  already-patched, hash);
- launcher name discovery: this build ships `bin/code-server` (not
  `bin/code-server-linux.sh`) and `node` at the commit root; discovery
  accepts both layouts (server module and runtime verify node probe);
- the scoped-loader Node verification passes against the live server binary;
- Android-in-Android VM targets cannot run the glibc loader (§15) — the
  reference device is real hardware.

## 17. End-to-end acceptance record (2026-12-28, end-to-end-tested)

The full official Remote-SSH workflow was accepted live on the reference
AArch64 device (real hardware, the same device as §16) with the user's
desktop VS Code Stable client and the official Remote-SSH extension:

- client: desktop VS Code Stable 1.151.1, Remote-SSH extension;
- host: native Termux, Android 12 (API 33), kernel
  `5.10.168-android12`, aarch64, Bash 5.3.20, OpenSSH 10.6p2,
  glibc package 2.44, Git 2.56.1;
- server: installed and managed by Microsoft's extension (never TVR),
  commit `5333c1dd678257d8b3d71cbd683e0923ad2d3d0d`;
- launcher: `bin/code-server`, classified `ALREADY_PATCHED` against the
  locally enabled profile (§16); the accepted insertion was present from
  the user's pre-TVR manual setup and is preserved untouched;
- fresh-session SSH proof: the desktop client executed
  `tvr ssh verify-session` over SSH; all three custom-glibc variables
  verified, receipt recorded (§14 method);
- in-session proof: the VS Code remote terminal environment carries all
  three variables from the managed drop-in (user-executed, output
  reviewed); the workspace, remote terminal and Git operations run inside
  this session — the acceptance session itself hosts the development of
  the tool being accepted;
- environment boundary: Android-in-Android VM targets cannot run the
  glibc loader (§15) and are excluded from the acceptance scope.

Evidence label: end-to-end-tested. No device names, addresses, ports,
usernames or network identifiers are recorded here.
