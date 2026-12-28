# CLI API specification

**Executable:** `tvr` · **Runtime:** Bash-only · **Status:** approved v1 contract; not implemented.

## 1. Command behavior principles

- Commands are classified as read-only, mutating, or informational. Read-only means no package installs, config writes, reloads, patches, deletes, lock cleanup, or silent repairs.
- Read-only commands never initialize, migrate, or write persistent state. Missing state is reported as a check result (`UNKNOWN`/`SKIP` with a remediation hint), never created. Corrupt or newer-schema state is a read-only failure (exit 8). State initialization belongs to mutating commands and is introduced with the state engine.
- Every mutation has a preflight, a deterministic plan, explicit approval, mutation lock, backup (where applicable), apply, validation, and recorded result.
- `--dry-run` never mutates. `--yes` approves only the exact displayed deterministic plan; it never overrides a safety gate.
- Package-manager side effects are not byte-level reversible. Do not report the whole transaction as `rolled-back` when packages may have been installed or dependencies changed.
- No command accepts or evaluates shell snippets. No TVR command manages Windows SSH configuration, private keys, authentication policy, router or firewall, Microsoft VS Code installation, or the Remote-SSH extension.

## 2. Command tree

```text
tvr [--help] [--version]
├── version
├── status [--verbose] [--format text|tsv]
├── doctor [--verbose] [--format text|tsv]
├── verify [--scope all|runtime|ssh|server]
├── install [--dry-run] [--yes]
├── runtime
│   ├── status
│   ├── install [--dry-run] [--yes]
│   └── verify [--verbose]
├── ssh
│   ├── status
│   ├── configure [--dry-run] [--yes]
│   ├── verify [--verbose]
│   ├── test-command
│   └── verify-session
├── server
│   ├── scan
│   ├── patch <commit> [--dry-run] [--yes]
│   ├── patch --all [--dry-run] [--yes]
│   ├── verify [<commit>]
│   └── restore <commit> [--dry-run] [--yes]
├── sync [--dry-run] [--apply] [--yes]
├── repair [--dry-run] [--yes]
├── rollback <transaction-id> [--dry-run] [--yes]
├── lock
│   ├── inspect
│   └── recover [--dry-run] [--yes]
└── uninstall [--dry-run] [--yes]
```

## 3. Command classes and exact semantics

| Command | Class | Contract |
|---|---|---|
| `tvr`, `--help`, `version` | Read-only | Print usage/version and schema compatibility. |
| `status` | Read-only | Summarize platform, package format, runtime, SSH status, server commits, last transaction. Redact private values. |
| `doctor` | Read-only | Run checks and report `PASS`, `WARN`, `FAIL`, `UNKNOWN`, or `SKIP` with evidence and safe remediation. Never repair. |
| `verify` | Read-only | Run selected checks. `all` means runtime, SSH static config, and all discovered launcher profiles; it cannot claim fresh-session verification unless that evidence was independently supplied. |
| `install` | Mutating | Orchestrate platform check, supported runtime setup, SSH integration and TVR state. Does not patch or download Microsoft's server. |
| `runtime status` | Read-only | Show package manager/format, package origin if provable, package versions, loader, libraries and tool availability. |
| `runtime install` | Mutating | V1 automatic installation is limited to Debian/APT-format Termux. After proving the package format and the existing Termux APT candidate origin, it may install `glibc-repo`. That package configures the separate glibc APT source and its post-install action invokes `apt update`; APT must validate signed metadata with the existing trust configuration. TVR then verifies that the feed identity and actual signer match the independently reviewed fingerprint pinned in the TVR release profile **before installing any package from that feed**. Only then may it propose `glibc` and `patchelf-glibc`; `glibc-runner` is optional and is not assumed to exist in this feed. Until the signer fingerprint is pinned into the release profile, automated installation remains blocked. Never switch to Pacman or mix `gpkg`/`gpkg-dev`. If package format, source origin or signature trust is unknown, stop without changing the package manager. [R-18] [R-19] [R-20] [R-22] [R-25] |
| `runtime verify` | Read-only | Verify loader, glibc version (via the scoped loader `env -u LD_PRELOAD` invocation), GLIBCXX symbol generation (byte-presence proxy), glibc `patchelf` version, kernel release, scoped server-Node test when a server is installed, native Termux regression, and PATH/LD_PRELOAD non-interference. Direct loader invocation; `glibc-runner` is optional. Release minimums (R-02/R-03, re-checked 2026-12-26): kernel >= 4.18, glibc >= 2.28, GLIBCXX >= 3.4.25, patchelf >= 0.18. |
| `ssh status` | Read-only | Show `Include` chain, drop-in ownership, syntax status, effective assignment presence and daemon discovery state. Do not expose the values in exported output. |
| `ssh configure` | Mutating | Create/adopt one drop-in with exactly one `SetEnv` directive carrying all three variables. Run `sshd -t` before reload; identify and verify the live main daemon; reload only after validation. Never edit auth settings. |
| `ssh verify` | Read-only | Verify config syntax and `sshd -T`/effective assignment presence. It reports fresh-session propagation as `NOT_TESTED` unless separately confirmed. |
| `ssh test-command` | Informational | Print a generic desktop-side SSH command template that invokes `tvr ssh verify-session` on the remote host; use placeholders, not a stored user alias. |
| `ssh verify-session` | Session-scoped state update | Require OpenSSH's server-provided `SSH_CONNECTION` marker, a valid current TVR-managed drop-in, and all three variables to match the expected discovered paths. Do not print their values. Record result, timestamp and current drop-in SHA-256 under the mutation lock. A local invocation without an SSH session marker cannot mark propagation verified. |
| `server scan` | Read-only | Discover `$HOME/.vscode-server/bin/<commit>` directories, inspect file type/mode/hash and classify launcher profile. |
| `server patch` | Mutating | Patch only the exact selected commit with an enabled reviewed profile. Profile absent, disabled, commit mismatch, hash mismatch, unexpected anchor, symlink or backup conflict means no mutation. |
| `server verify` | Read-only | Verify current launcher hash, exact patch count, original backup hash/mode, expected environment contract and recorded test state. It must not claim server runtime success without a startup test. |
| `server restore` | Mutating | Restore the exact original launcher only if the live launcher matches TVR's recorded post-patch hash and the backup matches its manifest. |
| `sync` | Read-only by default | Scan and print a plan for new commits. `sync --apply` applies eligible reviewed-profile patches after plan/approval. It is foreground and one-shot; no watcher. |
| `repair` | Mutating | Re-diagnose, list individually safe repairs, and apply only selected approved actions. Unknown states remain untouched. |
| `rollback` | Mutating | Reverse only eligible TVR-owned file/config changes after post-hash and ownership checks. Never uninstall/downgrade packages automatically. |
| `lock inspect` | Read-only | Show lock state and whether owner identity can be verified. Exits 0. |
| `lock recover` | Mutating | Remove only a lock proven stale by PID/boot/process identity checks and explicit approval. Exit semantics: 0 on successful recovery, dry-run report, or absent lock; 7 when the lock is live and verified (concurrent mutation semantics); 6 when identity is ambiguous (manual recovery required; `--yes` cannot override); 4 when a stale-lock recovery is attempted without approval; 1 for operational failure. |
| `uninstall` | Mutating | Remove TVR-owned files/config/state only when ownership is proven. Retain shared glibc packages, user files and Microsoft's server tree by default. |

## 4. Package-manager support contract

- `pkg` is not itself proof of an APT installation; it wraps APT or Pacman depending on Termux package format. Detect using at least two independent signals: package database layout/content (for example, the active dpkg status database versus Pacman's local database), matching package query tooling, and the actual `pkg` dispatcher behavior. If signals disagree, both managers appear active, or no database can be proven, classify the format as `unknown` and do not mutate package state. The implementation must validate the exact paths/commands on supported Termux releases instead of assuming host-Linux locations. [R-20] [R-25]
- V1 automated package installation supports Debian/APT format only. For Pacman format, TVR may provide read-only detection/diagnostics but `runtime install` returns unsupported (exit 3). No migration or switch is attempted.
- APT route: `glibc-repo` must be installed from the existing trusted Termux APT source and its candidate origin verified first. Its package post-install configures the separate glibc feed and invokes `apt update`; APT must validate the feed metadata using the existing trusted APT keyring. TVR must independently identify the signer and compare the complete fingerprint with the independently reviewed fingerprint pinned in the TVR release profile before installing `glibc` or `patchelf-glibc`. Do not run a redundant index refresh without a reason; verify whether the package post-install already refreshed the index. Until the fingerprint is pinned, the v1 `runtime install` operation is blocked and may only print a dry-run/diagnostic: it creates no transaction, takes no lock, runs no package action, and performs no index refresh (`--yes` cannot bypass the missing pin). The full install sequence is implemented and becomes reachable exactly when a reviewed fingerprint exists in the release profile. Package-format detection is computed live from prefix-scoped file evidence with zero command execution: the family database is a mandatory signal (no database provable → `unknown`), supporting signals are existence-only, and the `pkg` dispatcher is corroborating only — a contradiction forces `unknown`; its absence is unevaluable, never disagreement. No `trusted=yes`, `AllowUnauthenticated`, `AllowInsecureRepositories`, arbitrary key URL, or `termux-pacman.gpg` import into APT is allowed. [R-18] [R-19]
- If signature verification fails, a key is missing, the source URL/origin differs, or package metadata is unauthenticated, stop. `--yes` cannot override this gate.
- Runtime installation may change package dependencies or execute maintainer scripts. The transaction log must mark package effects as external/non-reversible by TVR. Never claim full rollback after package installation.

## 5. SSH fresh-session proof

`sshd -t`, `sshd -T`, and file inspection are static evidence, not proof that a new client session receives the variables. `tvr ssh test-command` emits a generic desktop-side command template whose remote command is `tvr ssh verify-session`. The user substitutes their own destination and runs it from the desktop so the remote TVR process inherits the actual SSH session environment. `verify-session` requires `SSH_CONNECTION`, checks all three variable values against the expected paths without displaying them, and records the result, timestamp and managed-drop-in hash under the state lock. A direct local invocation must not mark propagation verified. `tvr status` considers the receipt valid only while the recorded drop-in hash still matches the current file; otherwise `ssh_status` is `config-valid-session-unverified`. This is setup evidence, not a cryptographic attestation of the client device.

## 6. Output and privacy contract

Each check is one of `PASS`, `WARN`, `FAIL`, `UNKNOWN`, or `SKIP`. Human-readable output is the default; `status` and `doctor` may also emit the stable TSV summary format. The TSV summary emits exactly one header line and one line per check, TAB-separated in this column order: `check_id`, `status`, `summary`, `evidence`, `remediation`, `owner`. These columns are a subset of the `OBSERVABILITY.md` §1 check-model fields; `detail` appears only in verbose text output. Values must not contain TAB, CR, or LF bytes (sanitized to spaces); an absent evidence value is `-`. The TSV summary is UTF-8 stdout diagnostic output and may contain non-ASCII characters; it is not a persisted TVR data file and does not use the `DATA_CONTRACTS.md` percent codec. A mutation plan must show:

- transaction ID and requested operation;
- owner classification (`TVR`, Termux/package manager, Microsoft, or user);
- logical target and a redacted path when display is necessary;
- current state and proposed operation (never dump secret values);
- pre-change hash, backup identity/path and backup hash;
- validation checks and expected result;
- external side effects such as APT index/package changes;
- exactly what rollback can restore and what cannot be reversed.

`--yes` accepts only the exact deterministic plan shown or generated in that invocation. It cannot bypass missing/unknown package signer pins, unsupported package format, unknown launcher profiles, ownership ambiguity, hash conflicts or a required manual recovery gate.

Never export usernames, device/product names, host aliases, IP addresses, SSIDs, MAC addresses, SSH private-key material, passphrases, auth tokens, arbitrary command lines, full environment dumps or literal Android app-data prefixes. Interactive local diagnostics may show a path only when necessary; exported output redacts path prefixes by default.

## 7. Exit codes

| Code | Meaning |
|---:|---|
| 0 | Command completed; any non-failing warnings are explicitly reported. |
| 1 | General operational failure. |
| 2 | Invalid command/arguments. |
| 3 | Unsupported platform/package format or missing prerequisite. `runtime install` uses 3 for pacman-format (read-only only) and for unknown/undetectable package format (evidence rows explain the signals evaluated). |
| 4 | User declined approval or non-interactive approval missing. |
| 5 | Validation failed and TVR-owned file changes were safely reverted; external package effects are separately reported. A `runtime install` failure after the first external package effect exits 5 with `final_state=external-state-unknown` — TVR owns no revertible files in that flow. |
| 6 | Rollback incomplete, target modified externally, or manual recovery required. |
| 7 | Mutation lock held/concurrent mutation. |
| 8 | State, ownership or backup integrity failure. |
| 9 | Unknown/disabled Microsoft launcher profile. |
| 10 | Repository metadata signature/trust failure. `runtime install` exits 10 when the feed metadata does not verify against the device's existing trusted APT keyring (checked before any runtime package action; recorded as a transaction failure). |

Exit code 0 never means Microsoft officially supports Android/Termux.

## 8. Argument and path validation

Commit IDs must be hexadecimal and match a discovered direct child directory under the known server root. Transaction IDs must match the v1 generated format and exist in state. No user-supplied string may be evaluated as a command. Canonicalize target parents, reject traversal/symlink escape and special files, and re-check all hashes immediately before write or restore.

## 9. Interactive and non-interactive approval

Interactive commands print a deterministic plan then request approval. Non-interactive mode requires `--yes` for ordinary mutations. `--yes` cannot approve unknown repository trust, missing/changed package signer, unknown launcher profile, ownership ambiguity, hash mismatch, or external changes. Those conditions block the operation; they are not override prompts.

## 10. Versioning

The CLI contract and persistent-data schema are separately versioned. Command semantics changes update this file, `DECISIONS.md`, lifecycle/data contracts and tests in the same change. Unknown newer state schema fails read-only; never reset state automatically.
