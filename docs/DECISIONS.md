# Architecture decision record

This file records accepted choices and the reasoning behind them. A change to an accepted decision requires updating affected specifications and adding an implementation/test plan.

## ADR-001 — Product is a Termux-native Remote-SSH compatibility manager

**Status:** Accepted  
**Decision:** Build a local Termux tool that prepares native Termux for Microsoft's VS Code Server launched through the official Remote-SSH extension.  
**Rationale:** The objective is to use desktop Microsoft VS Code against files and processes on Termux without migrating to a Linux distribution.  
**Rejected:** Ubuntu, Debian, Proot, chroot, container, VM, server fork, browser-only code-server replacement.  
**Consequences:** Android/Termux remains an unsupported Microsoft host workaround; preserve clear limits and per-profile test evidence. [R-01] [R-03]

## ADR-002 — TVR v1 is Bash-only at runtime

**Status:** Accepted  
**Decision:** Implement `tvr` as a modular Bash application using native Termux utilities. No Python, jq, Node.js or database is required to run it.  
**Rationale:** Core work is package management, filesystem configuration, SSH validation, process handling and launcher patching—all directly integrated with Termux shell utilities.  
**Rejected:** Python-first installed runtime; a monolithic shell script.  
**Consequences:** Bash needs disciplined parsing, quoting, return codes, test fixtures and strict data contracts. Optional contributor tools are allowed but cannot become runtime dependencies. [R-17]

## ADR-003 — Keep Bionic and glibc isolated

**Status:** Accepted  
**Decision:** Do not replace Android Bionic or make glibc global. Keep glibc in the package provider's Termux prefix tree and use it only for the server runtime.  
**Rationale:** The historical global `$PREFIX/glibc/bin` PATH insertion broke native Termux commands. The normal Termux preload is needed by native behavior. [R-14] [R-16]  
**Consequences:** Never globally modify `PATH` or `LD_PRELOAD`; validate glibc commands with an explicit loader/environment.

## ADR-004 — Use Microsoft's custom-glibc contract

**Status:** Accepted  
**Decision:** Set the three documented environment variables for the Microsoft server launcher: custom linker, custom library path, and patchelf path.  
**Rationale:** Microsoft documents this mechanism for a custom glibc sysroot and defines the variable meanings. [R-03]  
**Consequences:** Runtime paths must be discovered and passed to the SSH session. `patchelf` version is release-gated against Microsoft's current recommendation.

## ADR-005 — Use one OpenSSH SetEnv directive

**Status:** Accepted  
**Decision:** Place all three `NAME=value` assignments on one `SetEnv` line in a dedicated SSH drop-in.  
**Rationale:** In the manually working environment, separate lines exposed only the first setting; one line exposed all three. OpenSSH config ordering and first-obtained-value behavior must be considered. [R-07]  
**Consequences:** TVR must inspect existing `SetEnv` directives and verify a fresh connection, not just file contents.

## ADR-006 — Clear LD_PRELOAD only inside the server launcher

**Status:** Accepted  
**Decision:** Add `unset LD_PRELOAD` to the recognized Microsoft launcher after `ROOT` is established and before Microsoft patchelf operations.  
**Rationale:** Bionic preload can conflict with glibc commands, but global removal breaks normal Termux environment assumptions. The scoped correction was successful in the reference setup. [R-14]  
**Consequences:** User shell files and SSH environment retain `LD_PRELOAD`; only the VS Code server launcher child environment changes.

## ADR-007 — Microsoft owns server download/update

**Status:** Accepted  
**Decision:** Let Remote-SSH download and maintain its own matching VS Code Server. TVR scans installed server commits and manages only a compatible launcher adjustment.  
**Rationale:** Remote-SSH explicitly installs a separate server on the remote host. [R-01] [R-04]  
**Consequences:** TVR cannot patch before the first server installation; bootstrap may require a first connection followed by patch and reconnect. Server updates require re-scan.

## ADR-008 — Launcher patching is profile-based and fail-closed

**Status:** Accepted  
**Decision:** Only patch launchers matching a reviewed versioned profile; unknown structures fail without modification.  
**Rationale:** Microsoft launcher source can change, and a mutable `main` link is not a reliable patch contract. [R-05]  
**Consequences:** Each server update may require a new fixture/profile review. Never patch Node or modify other Microsoft files.

## ADR-009 — No background watcher in v1

**Status:** Accepted  
**Decision:** Detect new server commits with explicit `tvr sync` / `tvr server scan`. No resident daemon, Android service, boot task or periodic process.  
**Rationale:** Background execution on Android is not guaranteed and would add lifecycle/permission complexity.  
**Consequences:** Users run sync after a client/server update; docs state that new commits may require patch and reconnect.

## ADR-010 — Transactions, backups and rollback are mandatory

**Status:** Accepted  
**Decision:** Every mutation is planned, approved, locked, backed up, applied, validated and committed/rolled back.  
**Rationale:** The tool touches SSH configuration and an executable launcher.  
**Consequences:** Mutations must fail if backup or ownership cannot be proven; rollback must not overwrite later user edits.

## ADR-011 — Public project docs use anonymized environment facts

**Status:** Accepted  
**Decision:** Document only generic profile traits and technical versions; exclude device product, user, private path, IP, SSID and SSH alias.  
**Rationale:** TVR is a public reusable project, not a personal configuration export.  
**Consequences:** Examples use `$HOME`, `$PREFIX` and placeholders. Contributors must sanitize diagnostics and fixtures.

## ADR-012 — Treat glibc package source as community and trust-sensitive

**Status:** Accepted  
**Decision:** Do not describe `termux-pacman/glibc-packages` as Termux core or Microsoft software. Repository/key trust must be reviewed and approved explicitly.  
**Rationale:** The community package repo is maintained separately from Termux's core package project. [R-11] [R-13]  
**Clarification:** This ADR identifies the separate Pacman-oriented community route; it does not prove that this route installed the historical reference runtime. A separate APT route is documented through `glibc-repo` and the `termux-glibc` feed. The original test's package format/source/key provenance remains unknown. See ADR-014 and `CONTEXT.md`.

**Consequences:** The original package source must be established before automated installation; no invented command or silent key import. (The fingerprint was historically unpreserved; the trust anchor is now the device's existing trusted APT keyring — docs/DECISIONS.md ADR-027.)

## ADR-013 — No private telemetry or external API

**Status:** Accepted  
**Decision:** TVR is local/offline-first after dependencies exist. No cloud, dashboard, API or telemetry.  
**Rationale:** The job is local configuration and verification.  
**Consequences:** Reports stay on device and export only after redaction and explicit user action.

## Changing decisions

For a new decision, record context, alternatives, accepted choice, consequences, references, date and affected docs. Never rewrite an earlier decision as if it had always been accepted; supersede it with a new ADR.


## ADR-014 — APT-only automated package installation in v1

**Status:** Accepted for v1; package-signature verification remains a release gate.\
**Decision:** Detect Termux package format. Automate the Debian/APT glibc-repo path only. For Pacman-format installations, v1 may inspect an existing runtime read-only but must not install packages, migrate package managers, enable `gpkg`/`gpkg-dev`, or combine package sources.\
**Rationale:** Termux `pkg` wraps APT or Pacman depending on the installed rootfs. The `glibc-repo` recipe configures an APT feed, while the separate community Pacman wiki describes `gpkg` and `gpkg-dev` and warns not to mix them. [R-18] [R-20] [R-22] [R-25]\
**Consequences:** Verify actual package format. APT installation uses the existing trusted APT keyring and normal signature validation; TVR confirms the feed metadata against the device keyrings before installing runtime packages (ADR-027 amended the earlier release-pinned fingerprint requirement). No insecure APT options or ad-hoc key import. Package operations are external effects and cannot be promised as file-level rollback.

## ADR-015 — One strict TSV persistence format

**Status:** Accepted.\
**Decision:** All machine-readable TVR state/config/manifest/profile files use the versioned TSV + `%HH` encoding defined in `DATA_CONTRACTS.md`. No `key=value` or shell-source format.\
**Rationale:** Mixed formats and undefined escaping leave too much ambiguity for a Bash-only parser and independent implementation agent.\
**Consequences:** Exact headers, record types, field counts, enum validation, duplicate rejection and parser tests are mandatory before state mutation.

## ADR-016 — Package-manager side effects are not transactionally reversible by TVR

**Status:** Accepted.\
**Decision:** TVR may record a package operation inside a transaction, but must classify it as an external package-manager side effect. TVR does not restore or delete package-managed libraries manually and does not automatically downgrade/uninstall packages as rollback.\
**Rationale:** Package managers may update dependency state and execute maintainer scripts beyond TVR's filesystem manifest.\
**Consequences:** A failed install may end in `partially-reverted` or `external-state-unknown`, not falsely `rolled-back`. Shared runtime packages remain installed during TVR uninstall.

## ADR-017 — Sync is read-only unless `--apply` is specified

**Status:** Accepted.\
**Decision:** `tvr sync` scans and prints a plan only. `tvr sync --apply` performs eligible patches after approval.\
**Rationale:** A command named sync should not silently mutate newly discovered Microsoft server directories.\
**Consequences:** Unknown/unprofiled commits remain untouched; `--yes` cannot bypass profile or hash gates.

## ADR-018 — Fresh SSH session evidence is separate from static config evidence

**Status:** Accepted.\
**Decision:** `sshd -t` and `sshd -T` prove static configuration only. A remote client check is required to prove that all three variables reach a fresh SSH session.\
**Rationale:** The server-side CLI cannot assume it has the desktop's SSH alias, credentials or network route.\
**Consequences:** `tvr ssh test-command` emits a generic desktop command that invokes `tvr ssh verify-session` on the remote host. The remote command requires `SSH_CONNECTION`, verifies values without printing them, and records timestamp plus the managed drop-in hash. A changed drop-in invalidates the receipt; until a new test succeeds, status is `config-valid-session-unverified`.

## ADR-019 — Public distribution requires licensing review

**Status:** Release gate.\
**Decision:** Do not claim that TVR is licensed or endorsed by Microsoft. Before public product distribution, review Microsoft's current Remote Development/Server licensing language specifically for a local CLI that modifies a Microsoft-managed server launcher.\
**Rationale:** Microsoft FAQ restricts public/commercial services built on Remote Development components and describes Server management/licensing boundaries. [R-23]\
**Consequences:** TVR does not bundle/repackage Microsoft components. This documentation does not decide the legal question; obtain qualified review or clarification before public product promotion.

## ADR-020 — Bash v1 baseline

**Status:** Accepted provisionally; device verification required before release.\
**Decision:** Target Bash 5.1 or newer for the v1 implementation. Runtime dependencies are Bash and explicitly probed Termux commands only; Python, jq, Node, Perl, Ruby and `flock` are not required.\
**Rationale:** Pinning a tested minimum prevents accidental reliance on untested shell semantics.\
**Consequences:** Record exact target Bash and utility versions. If a supported Termux distribution does not meet this baseline, revise the ADR and tests before release.

## ADR-021 — Platform-discovery boundary and deferred preflight checks

**Status:** Accepted (2026-12-25).\
**Decision:** platform detection implements the documented preflight steps (multi-signal Termux confirmation, path validation, architecture and Bash checks, conservative root-status detection via `id -u` with no escalation) plus path-level existence discovery only for the SSH config paths and the server root. Include-chain resolution and daemon identification belong to the SSH module (`lib/ssh.sh`); launcher inspection belongs to the server module (`lib/server.sh`), per the `STRUCTURE.md` §4 module ownership. Available-storage, Android API/release, and Termux package-version checks are reported `UNKNOWN`/`SKIP` with remediation until their utilities are added through a documented `TESTING.md` §2 amendment. State-dependent status areas (package format, runtime, SSH status, last transaction) are explicit `UNKNOWN`/`SKIP` placeholder rows attributed to their implementing modules.\
**Rationale:** Pulling include-graph or launcher parsing forward would violate module ownership, outpace fixture readiness, and exceed the minimal approved utility set. Single-signal Termux detection is a documented failure mode.\
**Consequences:** the detection boundary is documented in the implementation notes; FR-01 preflight persistence waits for the state-engine stage; the placeholder rows must be replaced as the corresponding work lands.

## ADR-022 — Diagnostic evidence and read-only state policy

**Status:** Accepted (2026-12-25).\
**Decision:** (a) Toolchain/platform probe evidence is recorded as a dated, anonymized matrix in `CONTEXT.md` — no separate tooling-probe document and no fixture-tree changes. (b) Read-only commands never initialize, migrate, or write persistent state; missing state is reported as a check, corrupt or newer-schema state is a read-only failure (exit 8), and state initialization belongs to mutating commands. (c) The `status`/`doctor` TSV summary is stdout diagnostic output with the fixed column set in `API_SPEC.md` §6 (UTF-8, TAB/CR/LF sanitized, not percent-encoded); read-only `status`/`doctor` exit 0 when the report is produced, even with FAIL rows (`OBSERVABILITY.md` §6).\
**Rationale:** `CONTEXT.md` is the mandated home for verified project observations; separating static evidence from persisted state prevents read-only commands from mutating anything; fixing the stdout columns early keeps machine consumers stable.\
**Consequences:** Probe results in `CONTEXT.md` are reference-device evidence, not universal compatibility claims; the exit-0 semantics must be preserved when `doctor`/`verify` land; TSV column changes require an `API_SPEC.md` §6 update plus test updates in the same change.

## ADR-023 — No version release until end-to-end Remote-SSH works; maintainer decides

**Status:** Accepted (2026-12-25, maintainer directive).\
**Decision:** TVR publishes no version release, tag, or packaged artifact until the product provides the working desktop VS Code → official Remote-SSH → native Termux → Microsoft server workflow (`PROJECT_SPEC.md` §10 acceptance). When that acceptance passes, the implementation agent must notify the maintainer, and the version/release decision — including numbering and the licensing-review gate — belongs to the maintainer alone.\
**Rationale:** A compatibility tool must not advertise a version before its core promise (the VS Code SSH remote connection) is demonstrated end-to-end on a documented test profile.\
**Consequences:** `TVR_VERSION` remains an internal dev placeholder (currently `0.1.0-dev`); no git tags or release artifacts are created before the end-to-end connection works; release-gate items in `TESTING.md` §11 still apply after the maintainer's go decision.

## ADR-024 — Lock recovery exemption from the transaction lifecycle

**Status:** Accepted (2026-12-25).\
**Decision:** `lock recover` is the one TVR operation that manipulates the mutation lock without holding it — it cannot acquire the lock it is repairing. It is therefore exempt from the AGENTS.md preflight→plan→approval→lock→backup→apply→validation→commit sequence for that scope only, and touches only TVR-owned lock state under the TVR state root. Staleness is decided exclusively by recorded-vs-observed process identity, in this precedence: a recorded `-` start-identity is **ambiguous** before any other check (nothing can prove staleness without it — a reused PID may belong to the still-mutating true owner), so it is refused (exit 6) even with `--yes`, per `DATA_CONTRACTS.md` §11; then boot-id mismatch → stale; then `/proc/<pid>` absent (with a recorded identity) → stale; then a live process with matching start identity → live, refuse (exit 7); then a live process with a different start identity → stale (PID reuse); then unreadable identity evidence → ambiguous, refuse (exit 6). Removal uses a quarantine-rename sequence (hash the owner record, rename the lock directory aside, re-hash the moved record, delete only on match; restore and abort on mismatch) so a racing acquirer's fresh lock is never removed. Exit codes: 0 recovered/dry-run/absent, 7 live, 6 ambiguous, 4 declined without approval, 1 operational failure.\
**Rationale:** The mutation sequence's lock/backup stages are inapplicable to the lock itself; refusing to repair a provably dead lock would make the tool unusable, while auto-removal would violate SECURITY §8.\
**Consequences:** `STATE_MACHINES.md` §2 records the exemption; `API_SPEC.md` §3 carries the exit semantics; a lock whose owner record is missing or malformed is never removable automatically and requires manual intervention (surfaced by `lock inspect`).

## ADR-025 — Storage layout, state roots, and helper output discipline

**Status:** Accepted (2026-12-25).\
**Decision:** (a) Backup layout is flat — `<state-root>/backups/<backup-id>/{original,manifest.v1}` — with resource type and logical path recorded in the manifest; `DATA_CONTRACTS.md` §1 is the declared source of truth and `STRUCTURE.md`/`CONFIGURATION.md` are aligned. (b) State roots are fixed to `$HOME/.config/tvr` and `$HOME/.local/state/tvr`; `$XDG_CONFIG_HOME`/`$XDG_STATE_HOME` are explicitly ignored. (c) Atomic state writes preserve an existing target's file mode; newly created files are owner-only (600); symlink targets are refused. (d) Out-parameters use Bash namerefs (`local -n`); `__`-prefixed identifiers are reserved for helper internals and callers must never pass them as out-variable names — a collision surfaces as an unbound-variable error under `set -u` and is caught by the test suite.\
**Rationale:** One flat layout avoids redundant nesting (the manifest already identifies the resource); fixed roots give deterministic behavior on Termux where XDG variables are rarely set; namerefs eliminate a whole class of silent variable-shadowing bugs the test suite caught twice.\
**Consequences:** `CONFIGURATION.md` §2 documents the XDG choice; later phases (ssh/server modules) must use the same helper discipline; changing the layout later requires migrating on-disk state and updating §1 first.

## ADR-026 — Release-pin storage, package-format detection, and the pre-pin install gate

**Status:** Accepted (2026-12-26).\
**Decision:** (a) [AMENDED 2026-12-28 by ADR-027: the compiled pin and its gate were removed — the device's existing trusted APT keyring is the trust anchor.] The APT feed signer fingerprint pin lived as a compiled release-gating constant in `lib/runtime.sh`, read only through a named accessor (`tvr_runtime_pinned_fingerprint`) that the test suite overrode in-process; a file-based TSV release profile is deferred until a second profile value needs shipping, and would require a `DATA_CONTRACTS.md` section first. (b) Package-format detection is computed live with zero command execution: the family database is a mandatory signal (no database provable → `unknown`), supporting signals are file-existence only, and the `pkg` dispatcher is corroborating — a contradiction forces `unknown`; its absence is unevaluable, never disagreement (API_SPEC §4; TESTING §5 wording aligned). (c) While the pin is empty, `runtime install` prints the plan plus the blocking gate and exits 10 — no transaction, no lock, no package action, no index refresh, no network; `--yes` cannot bypass. The full SECURITY §4 sequence is implemented and reachable only through the pin accessor. (d) No unconditional `apt update`: the `glibc-repo` post-install refresh (R-18) is relied upon, and an explicitly recorded refresh step runs only when no verified feed InRelease exists. (e) The signer fingerprint is captured from APT's own verification evidence for the exact feed InRelease; no direct `gpgv` dependency is introduced (avoiding a TESTING §2 amendment). If APT's evidence path proves unreliable during release QA, that QA captures the tested method and the §2 amendment happens then.\
**Rationale:** Keeps the pre-pin build exactly doc-compliant (API_SPEC §4 "blocked, diagnostic-only"); deterministic fixture tests require zero-execution detection; avoiding a new binary dependency keeps the approved utility set intact.\
**Consequences:** [AMENDED 2026-12-28 by ADR-027 — see below.] Production could not install packages until release QA recorded and pinned the reviewed fingerprint into the compiled constant; the pin-present path was fully unit-tested through the accessor override; `apt-cache policy` parsing and the `pkg` dispatcher content are mutable upstream surfaces and must fail closed (probed and recorded in `CONTEXT.md` §12, re-probed at QA).

## ADR-027 — The existing trusted APT keyring is the trust anchor; the compiled signer-fingerprint pin is removed

**Status:** Accepted (2026-12-28). Amends ADR-014 (evidence requirement) and ADR-026 (a)–(c).\
**Decision:** `tvr runtime install` treats the device's existing trusted APT keyring (`$PREFIX/etc/apt/trusted.gpg.d/`) as the trust anchor — the same anchor every normal `pkg install` relies on. TVR adds no key, imports nothing, and pins no fingerprint in source. Before any runtime package is installed, TVR confirms the feed metadata (InRelease) with gpgv against the device's trusted keyrings and records the verification result plus the signer fingerprint when the verified metadata exposes one (`-` otherwise) in the provenance ledger. Verification failure is fail-closed (exit 10) before any runtime package action; apt's own signature enforcement is unchanged. The earlier pre-pin gate (empty compiled constant → plan-only, exit 10) is removed; the plan-only diagnostic output remains for `--dry-run`.\
**Rationale:** The pinned-constant layer narrowed trust from the device's eight existing trusted keys to one, at the cost of a hard-coded constant that key rotation would break in released builds and a gate users could not reason about. The glibc feed's signer is already inside the device's trusted keyring (verified live 2026-12-28: the termux-glibc feed InRelease verifies Good against `termux-autobuilds.gpg`, the same Termux automatic-builds key that signs the official repos), so the pin added no protection against a realistic threat that apt's own enforcement does not already cover. Fail-closed gpgv confirmation keeps an honest, recorded trust decision.\
**Consequences:** Installation works out of the box on any APT-format Termux device without a maintainer pin step. Key rotation is absorbed by the keyring package update, not by TVR releases. The gpgv confirmation is a new explicit dependency on `gpgv` at install time only (present wherever apt is, verified on test devices); `tvr_runtime_verify_feed_signature` is the single implementation point and is test-overridable (`TVR_RUNTIME_VERIFY_IMPL`). The fingerprint evidence field may now be `-` when the verified metadata exposes no labeled fingerprint.
