# Technical references and claim register

**Checked:** 2026-12-26 (R-01/R-03 re-verified live; R-18 fetch unavailable — see CONTEXT.md §13). **Maintenance rule:** references to mutable `main`/`master` sources are discovery links, not immutable contracts. Re-check sources before each compatibility release.

This file is the single source of truth for externally-derived technical requirements. A claim in another document must cite one or more IDs from this register. Project observations belong in `CONTEXT.md`, not in this external-source register.

## Source classifications

- **Official product documentation:** published by Microsoft, Termux or the upstream project responsible for the behavior.
- **Official project source:** code or package recipe maintained in the owning project's repository. It explains current implementation but may change independently of a release.
- **Community source:** third-party package repository, wiki, or workaround; it is not an official Microsoft compatibility guarantee.
- **Manual/standard:** authoritative command or configuration manual.

## References

| ID | Publisher / type | Source | Supports | Limitations / use rules |
|---|---|---|---|---|
| R-01 | Microsoft, official | [Remote Development using SSH](https://code.visualstudio.com/docs/remote/ssh) | Remote-SSH workflow, client/host roles, Server installation by the extension, supported host list, ARM extension caveats. | Termux/Android is not listed as a supported SSH host in the checked page. Re-check the live list for releases. |
| R-02 | Microsoft, official | [Remote Development with Linux](https://code.visualstudio.com/docs/remote/linux) | Current remote Linux prerequisites. The checked page lists general kernel >= 4.18, glibc >= 2.28, libstdc++ >= 3.4.25, `tar`; Remote-SSH additionally needs OpenSSH server, Bash and `curl` or `wget`. | These are Microsoft requirements for supported Linux hosts; satisfying them does not make Termux supported. Values can change. |
| R-03 | Microsoft, official | [Remote Development FAQ](https://code.visualstudio.com/docs/remote/faq) | Three custom-glibc environment variables; their meanings; `patchelf >= 0.18` recommendation; unsupported-environment warning after custom-glibc setup. | The FAQ describes a custom glibc sysroot workaround, not an Android/Termux support commitment. Re-checked 2026-12-28 (page dated 2026-12-15): requirements table unchanged — kernel >= 4.18, glibc >= 2.28, libstdc++ >= 3.4.25, binutils >= 2.29 (VS Code >= 1.99 base table), patchelf >= 0.18 (0.17.x segfaults); prebuilt servers require glibc >= 2.28 hosts; 32-bit ARM servers dropped after VS Code 1.123 (ARM64 remains available). |
| R-04 | Microsoft, official | [Visual Studio Code Server](https://code.visualstudio.com/docs/remote/vscode-server) | Relationship between the desktop client, remote extensions and the server component. | Not a guide to the TVR Termux workaround. |
| R-05 | Microsoft, upstream source | [Current Linux server launcher](https://github.com/microsoft/vscode/blob/main/resources/server/bin/code-server-linux.sh) | Current launcher implementation, including root discovery, optional `patchelf` operations and Node launch. | Mutable `main`. Never treat it as the exact fixture for an installed server commit. Capture and hash the actual installed launcher. |
| R-06 | Microsoft, upstream source | [Linux server requirement helper](https://github.com/microsoft/vscode/blob/main/resources/server/bin/helpers/check-requirements-linux.sh) | Current requirement-check implementation and custom linker handling. | Mutable `main`; inspect source matching the tested client/server commit. Never bypass a check merely because a custom variable is present. |
| R-07 | OpenBSD/OpenSSH, manual | [`sshd_config(5)`](https://man.openbsd.org/sshd_config) | `Include`, `SetEnv`, configuration ordering and first-obtained-value behavior. | Confirm behavior against the OpenSSH version packaged for the target Termux release. |
| R-08 | OpenBSD/OpenSSH, manual | [`sshd(8)`](https://man.openbsd.org/sshd) | `sshd -t` validation and daemon re-read behavior on `SIGHUP`. | TVR must identify the live main daemon on Android; do not assume systemd or desktop process layout. |
| R-09 | OpenBSD/OpenSSH, manual | [`ssh_config(5)`](https://man.openbsd.org/ssh_config) | Client-side `Host`, host alias and connection options. | Windows SSH config is user-owned and outside TVR management. |
| R-10 | Termux, project documentation | [Termux filesystem layout](https://github.com/termux/termux-packages/wiki/Termux-file-system-layout) | `$HOME`, `$PREFIX`, app-private filesystem and path model. | Examples in the wiki are not hard-coded defaults. Discover active values. |
| R-11 | Termux, project | [Termux packages](https://github.com/termux/termux-packages) and [package wiki](https://github.com/termux/termux-packages/wiki) | Core package source, packaging and package recipe context. | The presence of a repository-enabler recipe in this repository does not mean every enabled repository is a core package repository. |
| R-12 | Termux, official app project | [Termux app](https://github.com/termux/termux-app) | Official app source and installation provenance. | Do not mix incompatible Termux app builds or repository channels. |
| R-13 | Community, Pacman package ecosystem | [`termux-pacman/glibc-packages`](https://github.com/termux-pacman/glibc-packages) | Community glibc packages for Termux and the `gpkg` repository path. | Separate from the APT feed described by R-18/R-21. Do not mix package feeds. Its published organization key is for its documented Pacman route; do not import it into APT. |
| R-14 | Community, package documentation | [glibc-runner (`grun`) wiki](https://github.com/termux-pacman/glibc-packages/wiki/About-glibc-runner-%28grun%29) | Purpose of the runner and Bionic preload interaction. | Optional helper, not a requirement for direct loader invocation. Never infer that global `LD_PRELOAD` removal is safe. |
| R-15 | Upstream project | [NixOS `patchelf`](https://github.com/NixOS/patchelf) | ELF interpreter and RPATH editing functionality. | The Microsoft minimum recommendation is defined by R-03; re-check both tool and version. |
| R-16 | Android Open Source Project | [Bionic source](https://android.googlesource.com/platform/bionic/) | Android's Bionic libc and dynamic linker implementation. | Android platform source, not a complete Termux package/API contract. |
| R-17 | GNU, official manual | [Bash Reference Manual](https://www.gnu.org/software/bash/manual/bash.html) | Bash language semantics used by the CLI. | TVR also pins an explicit minimum Bash version and tests Termux's build. |
| R-18 | Termux, package recipe | [`glibc-repo` package build recipe](https://raw.githubusercontent.com/termux/termux-packages/master/packages/glibc-repo/build.sh) | Current recipe writes the APT source `https://packages-cf.termux.dev/apt/termux-glibc/` with distribution `glibc`, component `stable`; its Debian-format post-install script triggers `apt update`. | Recipe is mutable. `glibc-repo` configures a source; it does not itself install the glibc runtime. Check current recipe and package origin at install time. |
| R-19 | Termux, package recipe | [`termux-keyring` build recipe](https://github.com/termux/termux-packages/blob/master/packages/termux-keyring/build.sh) | Current keyring packaging installs official maintainer/automation keys and deliberately skips `termux-pacman.gpg` when creating APT trusted-key links. | This does not by itself prove which key signs the glibc APT feed. Verify the actual signed repository metadata through APT's configured trust chain. |
| R-20 | Termux, project wiki | [Termux execution environment](https://github.com/termux/termux-packages/wiki/Termux-execution-environment) | Native Bionic execution, Termux environment variables and `pkg` acting as a wrapper around APT or Pacman depending on the installed package format. | Mutable wiki. Detect actual package manager; do not infer it from the `pkg` command name alone. |
| R-21 | Termux, glibc package repository mirror | [`termux/glibc-packages`](https://github.com/termux/glibc-packages) | APT-oriented glibc package repository mirror and its relationship to the Termux glibc package set. | Community-maintained packages; repository content and signing state can change. It is not part of Microsoft's software. |
| R-22 | Community, Pacman repository documentation | [`termux-pacman/glibc-packages` installation wiki](https://github.com/termux-pacman/glibc-packages/wiki) | Distinguishes `gpkg` and `gpkg-dev`; warns to use only one source; describes dependency differences and the recommended Pacman route for `gpkg`. | The wiki is community-maintained and its instructions may change. TVR v1 does not automate this route. |
| R-23 | Microsoft, official licensing FAQ | [Remote Development FAQ — usage and licensing](https://code.visualstudio.com/docs/remote/faq) | Server is managed by a VS Code client; not intended/licensed as a standalone product for other clients; limits on public/commercial services built on Remote Development components and on other extensions manipulating them. | TVR is a separate local CLI, not a VS Code extension or hosted service, but it modifies a Microsoft-managed launcher. **Re-checked live 2026-12-28 (page dated 12/15/2026):** the FAQ states personal/corporate use to connect to your own machines is free; public/commercial services on top of the server and other extensions that manipulate the Remote Development extensions are not permitted; documenting how to use the extensions in conjunction with other tooling is explicitly permitted; repackaging or redistributing the server is prohibited. Public distribution of TVR still requires the maintainer's legal review of the launcher-modification boundary; do not assert Microsoft endorsement or clearance. |
| R-24 | Microsoft, official connectivity docs | [Remote-SSH connectivity requirements](https://code.visualstudio.com/docs/remote/ssh) | Server download hosts, remote-first download with local-download/transfer fallback, Marketplace/CDN requirements for extension installs, SSH tunnel communication. | Required endpoints and flow are subject to change; extension-specific downloads may need additional endpoints. |
| R-25 | Termux, package build implementation | [Termux package format setup](https://github.com/termux/termux-packages/blob/master/scripts/build/termux_step_setup_variables.sh) | Termux package format distinguishes `debian` and `pacman`; package manager maps to APT or Pacman. | Upstream build implementation can change. Runtime detection should use installed system evidence, not build-time variables that may not exist at runtime. |

## Claim-to-source map

| Claim used in TVR docs | Primary source(s) |
|---|---|
| Remote-SSH uses a desktop client and installs/manages a matching remote Server | R-01, R-04, R-23 |
| Termux/Android is not in Microsoft's listed SSH host support matrix | R-01, R-02 |
| Current general Linux requirements are kernel >= 4.18, glibc >= 2.28, libstdc++ >= 3.4.25 and `tar`; SSH adds OpenSSH server, Bash and curl/wget | R-02 |
| Custom-glibc integration requires the three documented `VSCODE_SERVER_*` variables | R-03 |
| Microsoft recommends `patchelf >= 0.18` and documents an unsupported warning | R-03 |
| Microsoft launcher performs its own Node RPATH/interpreter patch operation | R-03, R-05 |
| A mutable upstream launcher is not an exact installed-version fixture | R-05, R-06 |
| OpenSSH `Include`, `SetEnv`, validation and daemon reload behavior | R-07, R-08 |
| `$HOME` and `$PREFIX` must be discovered from the active Termux environment | R-10, R-20 |
| `pkg` can wrap APT or Pacman, so package manager detection is mandatory | R-20, R-25 |
| APT `glibc-repo` recipe configures the glibc APT feed and triggers package-list update | R-18 |
| The Termux keyring recipe excludes `termux-pacman.gpg` from APT trust links | R-19 |
| `gpkg` and `gpkg-dev` are distinct community sources and must not be mixed | R-22 |
| Bionic is Android's native libc; glibc must remain isolated | R-16, R-20 |
| Microsoft's Server licensing/usage limits require caution for a public TVR release | R-23 |
| Server download fallback and extension Marketplace connectivity | R-24 |

## Project test evidence versus external authority

`CONTEXT.md` records one anonymized manually tested Termux setup. It is project evidence, not an upstream guarantee. In particular:

- Native Termux + isolated glibc + SSH `SetEnv` + launcher-scoped `unset LD_PRELOAD` was manually observed to connect from Windows VS Code Stable using Remote-SSH.
- The exact original launcher bytes/hash and exact repository bootstrap/key fingerprint from that successful run were not preserved in the documentation input.
- The exact Android kernel version was not preserved.
- The package-manager format and source provenance used in the original run are not conclusively recorded. Do not retrospectively assign it to APT or Pacman based only on package names.

These gaps are explicit test/release gates. They must not be filled by guessing.

## Package-source policy derived from references

1. Termux `pkg` is a wrapper. Determine whether the installation uses Debian/APT or Pacman before any package operation. [R-20] [R-25]
2. TVR v1 automates only the Debian/APT route after validating that the installed Termux package environment is APT-based. It does not migrate package managers. [R-18] [R-20] [R-25]
3. In the APT route, the `glibc-repo` package configures the glibc feed. It is not itself the glibc runtime. The package manager must verify repository metadata using its existing trusted APT keyring; no insecure override or ad-hoc key import is allowed. [R-18] [R-19]
4. The full signing fingerprint of the exact historical feed metadata is not in the project evidence. The implementation/release test must extract the signer of the live signed repository metadata, map it to the trusted key, independently review it, and pin that exact fingerprint into the TVR release profile. Until this is completed, automated installation remains blocked. If normal APT signature verification fails or the fingerprint differs, TVR stops. [R-19]
5. The separate Pacman `gpkg`/`gpkg-dev` route is outside automated v1 installation. Do not mix the routes or switch a user's package manager. Existing Pacman-based glibc installations may be inspected read-only if all required evidence is available. [R-13] [R-22]

## Maintenance policy

- Re-check all Microsoft requirements before each release; record page retrieval date and exact applicable version.
- Pin mutable source-code references to a commit when creating launcher profiles.
- Record `pkg`, package format, source URL, package versions, APT signer fingerprint (APT path), and package metadata in a local anonymized test report.
- Capture the exact installed Microsoft launcher and server commit in a local test fixture. Do not redistribute Microsoft binaries or server payloads. [R-23]
- Update this register and all dependent specifications together whenever the package source, keyring, OpenSSH behavior, launcher structure or Microsoft requirements change.
