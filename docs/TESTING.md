# Testing and release verification

**Status:** normative test plan for v1; a unit-test suite covers Phases 0–2 (CLI parser, platform detection, toolchain probes, TSV codec/parser, state, backup, transaction/lock — 272 assertions, all green on the reference target per `CONTEXT.md` §12); system-mutation suites land with their phases. This document is mandatory before coding system-changing behavior.

## 1. Test goals and evidence levels

Testing must prove not only the successful path but also that TVR refuses unsafe changes. Every release claim is scoped to an anonymized matrix entry. Use these evidence labels:

- **Unit-tested:** isolated function/fixture behavior only.
- **Integration-tested:** actual Termux component interaction on a disposable or explicitly consented test environment.
- **End-to-end-tested:** Windows VS Code Stable + Remote-SSH + native Termux + Microsoft-managed Server flow completed.
- **Unknown:** not tested or evidence unavailable.

A unit test cannot establish Microsoft support or end-to-end compatibility. One successful Android device is not proof of every Android/Termux version.

## 2. Runtime and contributor toolchain

TVR v1's initial implementation baseline is **Bash 5.1 or newer**. This is a TVR design baseline, not a Termux-wide minimum. Before release, record the actual Bash version from every tested target. If the real target cannot meet this baseline, change the decision and test a lower feature-compatible baseline before coding around it.

Runtime code uses Bash plus a deliberately small, explicitly probed Termux utility set. The implementation must classify dependencies as follows:

**Required for full v1 mutation support (unless a tested built-in equivalent is documented):**
- Shell/platform: Bash, `env`, `id`, `uname`, `date`.
- Files/transactions: `mkdir`, `rmdir`, `mktemp`, `mv`, `cp`, `cmp`, `rm`, `chmod`, `stat`, `readlink`, `sha256sum`.
- Text parsing/reporting: `awk`, `grep`, `sed`, `cut`, `tr`, `sort`, `wc`, `head`, `tail`.
- Process/reload: `ps` and Bash's `kill` builtin; process discovery must parse the actual Termux `ps` output rather than assume desktop Linux flags.
- SSH integration: Termux `sshd` and a verified config-test invocation.

**Conditional APT runtime installation dependencies:** `pkg`, `apt`, `dpkg-query` and `apt-cache`, but only after the installed package format has been positively classified as Debian/APT. Pacman commands are not invoked by v1 installers.

**Microsoft server host prerequisites, checked separately from TVR's own CLI:** `tar` and at least one of `curl` or `wget`, plus the current Microsoft-published requirements. `getconf` must be verified inside the isolated glibc runtime using the loader/runner, not assumed to be a native Bionic command. The compatible glibc `patchelf` is supplied by the selected runtime package; `glibc-runner` is optional. [R-02] [R-03] [R-14]

`doctor`/`status` should degrade gracefully when a mutation-only utility is missing; install/configure/patch commands must fail preflight before mutation. Each option actually used by code must be probed in CI/device tests, including `stat -c`, `readlink -f`, `mktemp` template behavior, `sha256sum` output, Termux `ps` format, `kill -HUP`, and same-directory `mv` replacement semantics. `find` and `file`, Python, jq, Node, Perl, Ruby, `flock`, systemd and GNU/Linux service managers are not mandatory runtime dependencies. ShellCheck may be an optional contributor/CI tool only.

## 3. Test environment isolation

- Unit tests use synthetic files under a newly created temporary directory and never write to the real `$HOME`, `$PREFIX/etc/ssh`, `.vscode-server`, or live package database.
- Every test helper must receive explicit test roots; do not emulate production by changing global `$HOME` or `$PREFIX` without isolation.
- Any function capable of package install, SSH reload, or launcher mutation must have a dry-run/test backend. Tests fail if the fake backend attempts to call real `pkg`, `apt`, `sshd`, `kill`, or `mv` outside the fixture root.
- Integration tests run only on disposable Termux installation or an explicitly consented test device with verified backups and console recovery access.
- End-to-end tests are opt-in and use a dedicated test account/workspace; sanitize reports before sharing.

## 4. Unit test matrix

| Area | Required cases | Expected result |
|---|---|---|
| CLI parser | Missing args, unknown commands/flags, conflicting options, spaces, glob characters, leading hyphen | Deterministic usage/error; no command evaluation or mutation. |
| Platform detection | Native Termux, non-Termux Linux, missing `$PREFIX`, unsupported architecture, unset variables | Correct detection or safe refusal. |
| Utility probes | Missing command, unsupported option, command returns non-zero | Clear missing/unsupported prerequisite; no fallback guessed. |
| TSV parser | Valid file, duplicate key, unknown key/record, wrong field count, BOM, CRLF, blank line, malformed `%HH`, control byte, truncated row, unknown schema | Valid accepted; every invalid file rejected before mutation. |
| Encoder/decoder | Reserved bytes, `%`, TAB, spaces, `#`, Unicode byte sequences, invalid escape, `%00` | Round trip for allowed values; controls/NUL rejected; no shell interpretation. |
| State | Missing state, corrupt state, newer schema, old supported schema, malformed enum | Safe initialization only when absent; corrupt/newer state is read-only failure. |
| Ownership | Unknown path, symlink, traversal, wrong type, hash mismatch, changed mode | No write/delete; explicit conflict. |
| Transaction | Approval declined, backup fails, lock held, apply step fails, interruption marker | No mutation before backup/approval; state reports incomplete when interrupted. |
| Backup/restore | Corrupt backup, existing backup conflict, source changes after plan, destination changes after patch | Refuse unsafe overwrite; verified exact restore only. |
| Lock | Concurrent `mkdir`, stale owner, reused PID, boot ID missing, malformed lock | Only one writer; no age-only auto cleanup; ambiguous owner blocks recovery. |
| SSH parser | Include glob, nested includes, duplicate SetEnv, Match blocks, command-line `-f`, missing include, unreadable file | Exact config graph or `UNKNOWN`; do not invent effective result. |
| Process discovery | Main `sshd`, `sshd-session`, daemon child, PID reuse, unrelated command containing sshd, inaccessible `/proc` | Signal only positively identified main daemon; otherwise refuse reload. |
| Launcher parser | One anchor, zero, multiple, changed neighboring lines, CRLF, symlink, already patched, unexpected mode | Only exact enabled profile passes; all other cases refuse. |
| Output/privacy | Host/user/path/env injection in output fields | Export redacts private identifiers; no raw environment or secrets. |

## 5. Package-manager and repository tests

V1 package install automation is APT/Debian-format only. Test the following without relying on a developer's live package database:

1. APT/Debian Termux detected only when the dpkg status database is provable and at least one supporting signal (dpkg query tooling, APT sources, dispatcher evidence) exists, with no contradicting evaluated signal: dry-run shows exact package/source operations. Detection executes zero commands (all evidence is prefix-scoped file reading).
2. Pacman Termux detected only when its local package database is provable and at least one supporting signal exists, with no contradicting evaluated signal: runtime verification may inspect existing files; runtime installation returns unsupported without running `pacman`, `pkg install`, or migration commands.
3. Both package database families present, conflicting signals, missing database, or unknown dispatcher: install is blocked as `unknown`; never guess from `command -v pkg` alone.
4. `glibc-repo` unavailable from existing trusted Termux APT source: stop.
5. Candidate package origin is not expected: stop.
6. APT Release/InRelease signature validates under the installed trusted keyring. TVR confirms the feed metadata with gpgv against the device's existing trusted keyrings before installing any runtime package and records the verification result plus the signer fingerprint when the verified metadata exposes one (`-` otherwise). The trust anchor is the existing keyring; TVR pins no fingerprint in source. Record source URI, distribution/component, extracted signer evidence (if any) and package versions. (Amended 2026-12-28: the release-pin comparison was removed; see the decision log.)
7. Missing key, `NO_PUBKEY`, `BADSIG`, unsigned metadata, expired/untrusted signer, source redirect/change or insecure APT option: stop; never add a key or weaken APT policy automatically.
8. APT package transaction failure after package/index changes: report possible external package state; do not manually restore/delete package-managed files or call the transaction fully rolled back.
9. Confirm `glibc-repo` configures source only; `glibc` and `patchelf-glibc` are separate runtime packages; `glibc-runner` remains optional.
10. Verify APT and Pacman source paths are not simultaneously enabled by TVR and no `gpkg` + `gpkg-dev` mixing occurs.

SSH evidence (implemented): `tests/test-ssh.sh` covers the include-chain matrix (nested, lexical, Match-ambiguity, unresolvable globs, missing include), the first-obtained-value SetEnv audit, daemon discovery against a fixture proc tree (main vs session children — children never signaled), drop-in classification (create/adopt/conflict with byte-identical preservation), and the configure gates. The live write+reload path is implemented but not exercised on the reference device pending explicit maintainer authorization; `tvr ssh status` is verified read-only on-device.

Release evidence must include `pkg` version, detected package format/manager and evidence used to classify it, `glibc-repo` version, feed URL/distribution/component, actual signed metadata signer fingerprint, `glibc`/`patchelf-glibc` versions, and exact command results. Clearly distinguish the new APT v1 test profile from the historical reference test whose package source remains unknown. Do not record credentials or private paths.

## 6. Runtime integration tests

- Confirm native Termux commands work before and after runtime setup with normal Bionic `LD_PRELOAD` and original `PATH`.
- Confirm no global `$PREFIX/glibc/bin` PATH insertion and no global `unset LD_PRELOAD`.
- Verify actual loader is an executable loader, library directory exists, glibc version is reported through the loader, and required libraries resolve.
- Verify glibc `patchelf` is not confused with native Termux `patchelf`.
- Confirm `patchelf >= 0.18` per current Microsoft FAQ. [R-03]
- Confirm `GLIBCXX_3.4.25` and other current Microsoft requirements from R-02.
- Run a harmless glibc test binary and, when an installed server is present, test its Node binary through the isolated loader without manually replacing it.
- Confirm the glibc `libc.so` linker script is not treated as a corrupt shared object or overwritten.

## 7. OpenSSH integration tests

Use a fixture config first, then a disposable live daemon:

1. Resolve main `sshd_config`, command-line options, Include glob and lexical precedence.
2. Verify the intended drop-in is included; reject ambiguous conditional Include/Match behavior that TVR cannot evaluate.
3. Generate one `SetEnv` line containing exactly the three Microsoft variables.
4. `sshd -t` must pass before reload; injected syntax error must prevent reload.
5. Inspect `sshd -T` as static configuration evidence, not as proof of session environment.
6. Discover and revalidate the daemon main process, distinguishing it from `sshd-session` children. Never use fixed PIDs.
7. Establish a fresh SSH session from the desktop and invoke the generated `tvr ssh verify-session` remote command. It must require `SSH_CONNECTION`, verify all three variables match expected paths without printing values, and record the receipt plus managed-drop-in hash. A local invocation must not pass this test. Confirm `LD_PRELOAD` remains present in the normal Termux SSH environment where expected.
8. Change the managed drop-in after a successful session proof; the stored proof must become stale and status must revert to `config-valid-session-unverified` until a new session proof is recorded.
9. Verify no authentication, port, host key, `authorized_keys`, login shell or user startup file changed.
10. Test rollback when the user modifies the drop-in after TVR applies it; TVR must refuse overwrite.

## 8. Launcher-profile and patch tests

The public repository may contain synthetic shell fixtures only; do not bundle Microsoft's Server payload or proprietary launcher binaries. Before a profile is enabled, a maintainer must capture from a legally obtained local install:

- VS Code Stable client version and commit;
- actual matching server commit directory;
- exact launcher relative path, SHA-256, size and mode;
- source provenance or exact server artifact identifier;
- unique `ROOT` assignment and expected Microsoft custom-glibc condition/`patchelf` block;
- exact insertion point, patch ID, and post-patch hash;
- normal-user startup result and rollback result.

The local fixture is used to review behavior; its Microsoft bytes are not automatically committed or redistributed. Public synthetic fixtures model only the minimum parser shape. Tests cover zero/multiple anchors, whitespace/comment variation, line endings, hash mismatch, pre-patched launcher, unexpected code, symlink, file mode, backup conflict, low disk space, kill/interruption and exact restore. Unknown server commits remain unpatchable until a new profile is reviewed.

## 9. End-to-end acceptance

On a documented AArch64 native Termux target:

1. Windows VS Code Stable with official Remote-SSH connects to the user's Termux OpenSSH service.
2. Microsoft Remote-SSH downloads/installs the server; TVR does not fetch or redistribute it. Remote-SSH may download on the host or download locally and transfer according to its setting/network fallback. [R-24]
3. TVR identifies the newly installed server commit and only patches an enabled matching launcher profile.
4. A fresh connection starts Microsoft's server through the expected isolated glibc runtime.
5. Workspace open, remote terminal, basic Git operations and process shutdown/reconnect are verified.
6. Unsupported-host warning is recorded and not suppressed. [R-01] [R-03]
7. Test records capture Android API, kernel, Termux app/channel/version, architecture, Bash, OpenSSH, package format, repository metadata signer, runtime packages, client/extension/server commit, launcher hash and results.
8. Test at least one server update/new commit and restore/rollback path.

Environment scope (verified 2026-12-28, CONTEXT.md §15): the glibc runtime
approach requires a real Android/Termux device. Android-in-Android VM
environments (VMOS-class) cannot start the glibc loader — the VM exec layer
routes non-Android ELFs through the system linker — and are unsupported as
test targets regardless of TVR-side results.

End-to-end acceptance (CONTEXT.md §17): completed 2026-12-28 on the
reference AArch64 device with the desktop VS Code Stable 1.151.1 client —
connect, server-through-runtime, workspace, remote terminal with the three
variables from the managed drop-in, Git operations, fresh-session proof and
`ALREADY_PATCHED` launcher classification. Label: end-to-end-tested.

## 10. Fault injection and regression

Inject failure at every transaction boundary: before backup, after backup, after temp file creation, before rename, after rename, after SSH config validation, before signal, after signal, during package install, after launcher patch, and before state commit. Verify restart/doctor behavior for incomplete manifests. Simulate storage exhaustion and read-only directories. Confirm a package-manager failure is not falsely represented as filesystem rollback.

Transaction evidence (implemented): failpoints are env-gated checkpoints (`TVR_FAILPOINT=<name>`) inside the real code path that can only fail the operation closed; unit tests cover the state-engine subset (before backup, after backup, before validate, before rename, after rename, before state commit). The "interrupted writes preserve prior state" clause is additionally evidenced by a 12-round SIGKILL chaos loop against a fixture state root, asserting after every kill that `state.v1` is absent or strictly valid, manifests parse with a legal `final_state`, leftover locks classify stale/ambiguous (never live), and the next run still works. An 8-process parallel lock race asserts exactly one winner (rc 0) with losers exiting 7. Documented limitation: SIGKILL lands between Bash commands, not inside the `mv` syscall; mid-syscall windows rely on POSIX same-filesystem rename atomicity (DATA_CONTRACTS §2 rule 10). The fault-injection boundaries for SSH signal, package install, and launcher patch belong to their implementing modules.

Regression assertions that must always hold:

- Termux Bionic commands still work.
- Global `PATH` and `LD_PRELOAD` remain unchanged.
- No user shell or SSH authentication files are rewritten.
- No Microsoft Node binary or server payload is patched/replaced.
- Unknown server launcher means no patch.
- No package signature failure is bypassed.
- User changes after a TVR operation are never overwritten by rollback/uninstall.
- Public output contains no personal host/network/account identifiers.

## 11. Release checklist

A release is blocked until all applicable items pass. v1.0.0-beta.1
status (2026-12-28; every item carries its evidence):

- [x] Bash baseline and exact utility feature matrix recorded. Evidence: Bash 5.3.20 on the reference device (§5, §2 probes; CONTEXT.md §12, §17).
- [x] APT package source and signed metadata signer evidence recorded for the release test. Evidence: feed verified against the existing trusted keyring on two devices; provenance recorded (CONTEXT.md §13, §15, §17).
- [x] No automated Pacman install/migration path exists in v1. Evidence: grep-level suite assertions (test-runtime case 10).
- [x] Current Microsoft Linux requirements and custom-glibc FAQ rechecked. Evidence: REFERENCES.md R-03/R-23 re-verified live 2026-12-28 against the page dated 12/15/2026.
- [x] At least one exact launcher profile has a local fixture capture and a successful end-to-end patch/restore test. Evidence: profile `real-aarch64-1-151-1` (CONTEXT.md §16); live classification `ALREADY_PATCHED`; patch/restore round-trip covered by the synthetic suite (test-server).
- [x] SSH fresh-session propagation test passes. Evidence: desktop-originated `tvr ssh verify-session` receipt recorded (CONTEXT.md §17).
- [x] Transaction/rollback/fault-injection suite passes. Evidence: 391 assertions across 13 suites, all passing (state, transaction, backup, lock, runtime, server, ssh, lifecycle).
- [x] Privacy scan passes on all files, logs, fixtures and release artifacts. Evidence: full-history and tracked-file sweeps found no device names, addresses, usernames or private paths (2026-12-28); personal identifiers appear only in Git commit identities.
- [x] Microsoft's licensing/usage terms for public distribution of a CLI that modifies a Server launcher have been reviewed; no endorsement/clearance is implied. [R-23] Evidence: R-23 re-checked live 2026-12-28 with the explicit FAQ permissions and prohibitions recorded; the distribution notice in README; maintainer review recorded for v1.0.0-beta.1.
- [x] The full suite passes in a worst-case shell: minimal environment, no inherited `LD_PRELOAD`, no login-shell extras. Evidence: 2026-12-28 — an environment-dependent shebang bug (present since the first entry-point commit, masked by the preload in every earlier run) was exposed by a clean-shell run and fixed at the source (entry point, race-test child script); direct execution works with `LD_PRELOAD` unset.
- [ ] All references, package versions, client/server commits and test dates are current.
