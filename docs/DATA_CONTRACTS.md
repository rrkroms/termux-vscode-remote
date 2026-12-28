# Data and persistence contracts

**Status:** normative v1 design; not implemented. **Source of truth for on-disk TVR formats.**

The installed product is Bash-only. State must therefore use a small strict text format that Bash can parse without Python, jq, `eval`, `source`, or a second shell. V1 uses **one format only: versioned tab-separated records (TSV) with percent-encoded values**. There is no `key=value` variant.

## 1. Storage roots

```text
$HOME/.config/tvr/config.v1
$HOME/.local/state/tvr/state.v1
$HOME/.local/state/tvr/ownership.v1
$HOME/.local/state/tvr/transactions/<transaction-id>/manifest.v1
$HOME/.local/state/tvr/backups/<backup-id>/manifest.v1
$HOME/.local/state/tvr/backups/<backup-id>/original
$HOME/.local/state/tvr/locks/mutation/owner.v1
$HOME/.local/state/tvr/logs/tvr.log
```

All roots derive from the active Termux `$HOME` and `$PREFIX` policy in `CONFIGURATION.md`; never persist the user's literal Android app-data path when a logical root key is sufficient.

## 2. File encoding and grammar

Every machine-readable file follows these rules. In examples below, `<TAB>` is explanatory notation for one literal byte `0x09`; it is never the four/five-character text `<TAB>` on disk.

1. Bytes on disk are ASCII, LF line endings, no UTF-8 BOM, no CR bytes, no NUL bytes.
2. Line 1 is the exact schema header for that file, followed by one TAB and version `1`.
3. Every remaining non-empty line is a record with an exact record name and exact field count specified below. No blank lines, comments, inline comments, shell quoting, or unknown record types are allowed in v1.
4. TAB (`0x09`) separates fields. A literal TAB never appears inside a field. Before any Bash `read`/IFS parsing, reject leading/trailing TABs and adjacent TABs (`TAB TAB`), because Bash treats TAB as IFS whitespace and can collapse empty fields. Then enforce the exact field count; never rely on IFS splitting alone to validate row shape.
5. Field values use the percent codec below. The only unescaped bytes permitted inside values are `A-Z a-z 0-9 . _ / : @ + - ~`. Every other byte must be encoded as uppercase `%HH`.
6. `%HH` decodes one byte. Reject malformed/lowercase/incomplete escapes, `%00`, C0 control bytes (`%01`–`%1F`), and `%7F`. Spaces and punctuation may be encoded. V1 values must remain printable ASCII after decoding (`0x20`–`0x7E`): escapes `%80`–`%FF` are rejected, and the encoder refuses non-ASCII input bytes. The final record of a file always ends with one LF; a file missing its trailing LF is invalid.
7. The literal `-` represents a schema-defined absent value only. It is not interchangeable with an empty value. Empty fields are invalid.
8. Duplicate singleton keys, duplicate record IDs, unknown keys, unknown enums, malformed field counts, truncated rows, unsupported schema versions, or invalid checksums cause a read-only error and block mutation.
9. File parsers process records as data. Never use `source`, `eval`, `bash -c`, command substitution on field content, or `printf %b` with untrusted values.
10. A writer creates a same-directory temporary file with restrictive permissions, writes and validates the complete file, then renames it over the target. The old file remains until validation succeeds. Same-filesystem rename provides atomic name replacement; TVR does not claim fsync/power-loss durability unless a tested fsync mechanism is later specified.

The safe parser should read a line, split only on TAB with an exact expected field count, validate each raw token against the allowed character/percent grammar, decode with a dedicated byte-safe routine, then validate the decoded field against its schema. It must not split arbitrary unencoded values on spaces.

## 3. Common validation types

| Type | V1 format |
|---|---|
| Boolean | `true` or `false` |
| SHA-256 | 64 lowercase hexadecimal characters, or `-` where absent |
| File mode | 3 or 4 octal digits, no symbolic mode |
| Architecture | allowlisted token such as `aarch64`; unknown values are preserved only as `unknown` and block unsupported operations |
| UTC timestamp | `YYYY-MM-DDTHH:MM:SSZ` |
| Transaction ID | `TX-YYYYMMDDTHHMMSSZ-<8 lowercase hex>` (compact UTC form; generated without external tools) |
| Backup ID | `BK-YYYYMMDDTHHMMSSZ-<8 lowercase hex>` |
| Server commit | hexadecimal token of the exact length accepted by the discovered server directory; never user-supplied path text |
| Logical path | allowlisted root key plus safe relative path; no `..`, empty component, absolute path or symlink escape |
| Missing optional value | `-` |

V1 must reject decoded control characters and values outside the schema allowlist. Identifiers are not secrets; private paths, usernames, IP addresses and SSH aliases do not belong in exported or shared state.

## 4. `config.v1`

Header:

```text
TVR-CONFIG<TAB>1
```

Record grammar (exactly 3 fields):

```text
setting<TAB><key><TAB><encoded-value>
```

Allowed unique keys in v1:

| Key | Type | Default | Allowed values / meaning |
|---|---|---|---|
| `log_level` | enum | `info` | `error`, `warn`, `info`, `debug` |
| `redact_exported_paths` | boolean | `true` | Redact user-specific path prefixes in exported diagnostics. |
| `server_root_policy` | enum | `default` | Only `default` in v1; server root is discovered as `$HOME/.vscode-server`. |

No custom server root, arbitrary command, repository URL, signing key, SSH alias, IP address, username, credential or `LD_PRELOAD` override is accepted in v1 configuration. Unknown keys are errors, not silently ignored.

## 5. `state.v1`

Header: `TVR-STATE<TAB>1`. Each row has exactly 3 fields:

```text
field<TAB><key><TAB><encoded-value>
```

Allowed keys (all unique). Every file must contain the twelve required keys; the remaining keys are optional and, when present, use `-` for unknown/not applicable:

**Required:**
- `tvr_version`
- `install_status` (`not-installed`, `partial`, `installed`, `blocked`, `uninstalling`)
- `package_format` (`debian`, `pacman`, `unknown`)
- `package_manager` (`apt`, `pacman`, `unknown`)
- `architecture`
- `runtime_status` (`absent`, `partial`, `verified`, `unsupported`, `unknown`)
- `ssh_status` (`unconfigured`, `configured`, `config-valid-session-unverified`, `session-verified`, `session-failed`, `conflict`, `unknown`)
- `server_status` (`not-installed`, `pending`, `partially-patched`, `verified`, `unknown`)
- `last_transaction_id`
- `last_doctor_utc`
- `ssh_session_result_utc` (use `-` before any fresh-session check)
- `ssh_session_result_dropin_sha256` (use `-` before any fresh-session check)

**Optional evidence/provenance fields:**
- `runtime_source_id` (`termux-glibc-apt`, `termux-pacman-gpkg`, `termux-pacman-gpkg-dev`, `pre-existing-unknown`, `none`)
- `package_source_uri` (redacted on export)
- `package_signer_fingerprint` (full verified fingerprint, or `-` when the verified metadata exposes no labeled fingerprint; never infer from a key name; amended 2026-12-28)
- `package_signature_status` (`verified`, `failed`, `unknown`, `not-applicable`)
- `glibc_version`
- `glibc_loader_logical_path`
- `patchelf_glibc_version`
- `bash_version`
- `android_api_level`
- `kernel_release`
These two required receipt fields are a pair. Before any session test, both are `-`. After a completed session test, the timestamp records the UTC time of the check and the hash records the managed SSH drop-in used; a failed check may use `-` for the hash if the file cannot be read. `ssh_status` carries the result (`session-verified` or `session-failed`). A changed or missing drop-in invalidates a prior successful receipt; preserve its timestamp/hash as historical evidence, but the effective status returns to `config-valid-session-unverified`. This is local diagnostic evidence of the tested server-created SSH environment, not a cryptographic attestation of the desktop or user identity.

The header carries schema version; do not duplicate `schema_version` as a field. State is a cache, never proof of the current filesystem. Recompute current hashes and re-validate before every mutation. All schema-defined optional keys that are present must have a value; use `-` when unknown/not applicable. `ssh_status=session-verified` is valid only when the receipt timestamp and SHA-256 are populated and the recorded hash still matches the current managed drop-in. `session-failed` represents the most recent failed fresh-session check. A changed/missing drop-in invalidates any prior receipt and effective status returns to `config-valid-session-unverified`.

## 6. `ownership.v1`

Header: `TVR-OWNERSHIP<TAB>1`. Every row is exactly 11 fields:

```text
resource<TAB><record-id><TAB><resource-type><TAB><logical-path><TAB><owner-class><TAB><original-sha256><TAB><managed-sha256><TAB><mode-before><TAB><mode-after><TAB><transaction-id><TAB><status>
```

Allowlisted `owner-class`: `tvr-created`, `adopted`, `microsoft-patched`. Allowlisted `resource-type`: `ssh-dropin`, `server-launcher`, `tvr-installed-file`. `status` is one of: `active` (managed), `restored` (original bytes put back), `removed` (TVR-created resource deleted), `conflict` (live file no longer matches the ledger's managed hash). External read-only files are not ownership records. `logical-path` is a symbolic root key plus relative path, e.g. `PREFIX:etc/ssh/sshd_config.d/90-vscode-glibc.conf` or `VSCODE_SERVER:<commit>/bin/code-server-linux.sh`; do not store unnecessary absolute home paths. `record-id` must be unique. The ledger is advisory: every filesystem operation rechecks actual canonical path, type, hash and mode.

## 7. Transaction `manifest.v1`

Header: `TVR-TRANSACTION<TAB>1`. It may contain three record types:

```text
meta<TAB><key><TAB><encoded-value>
target<TAB><target-id><TAB><resource-type><TAB><logical-path><TAB><pre-sha256><TAB><post-sha256><TAB><mode-before><TAB><mode-after><TAB><backup-id><TAB><apply-state><TAB><validation-state>
step<TAB><sequence-4-digits><TAB><operation><TAB><target-id-or-dash><TAB><result><TAB><exit-code>
```

- `meta`: exactly 3 fields; unique allowed keys `transaction_id`, `command`, `created_utc`, `tvr_version`, `platform`, `architecture`, `package_effect`, `approval`, `final_state`, `recovery_note`. Required keys: all except `recovery_note` (optional; `-` until needed). A manifest must always carry its own `transaction_id` record.
- `target`: exactly 11 fields; unique `target-id`; hash/mode fields use `-` only when not yet known — for a TVR-created file that had no prior content, `pre-sha256` and `backup-id` are `-`. `apply-state` is one of `pending`, `backed-up`, `applied`, `failed`, `skipped`, `unknown`; `validation-state` is one of `not-validated`, `passed`, `failed`, `skipped`, `unknown`.
- `step`: exactly 6 fields; sequence begins at `0001` and increases without gaps; result enum is `planned`, `started`, `succeeded`, `failed`, `skipped`, `unknown`.
- `package_effect` must distinguish `none`, `index-refresh`, `install-or-dependency-change`, `unknown`. Package manager effects are external side effects and are not represented as byte-level rollback of package files.
- `final_state` is `planned`, `applying`, `committed`, `rolled-back`, `partially-reverted`, `aborted`, `rollback-incomplete`, or `external-state-unknown`.

## 8. Backup `manifest.v1`

Header: `TVR-BACKUP<TAB>1`. One record (exactly 10 fields):

```text
backup<TAB><backup-id><TAB><resource-type><TAB><logical-path><TAB><sha256><TAB><mode><TAB><size-bytes><TAB><transaction-id><TAB><created-utc><TAB><verification>
```

The adjacent `original` file must be byte-identical to the captured original. Read it back and verify SHA-256, byte count and mode before modifying the target. Never overwrite a backup with different contents. `verification` is `verified` in every persisted manifest (writers verify the stored original before writing the manifest; `unverified` and `failed` are not persisted values). The original is written and verified FIRST; the manifest is written last — a backup directory without a valid manifest is a conflict and is never auto-completed. Backups live flat under `<state-root>/backups/<backup-id>/` (§1); resource type and logical path live in the manifest fields.

## 9. Launcher profile files

Profile files are version-controlled **data**, not executable shell. Header: `TVR-LAUNCHER-PROFILE<TAB>1`. Rows use exactly 3 fields:

```text
field<TAB><key><TAB><encoded-value>
```

Required unique keys: `profile_id`, `server_commit`, `server_version`, `launcher_relative_path`, `source_ref`, `fixture_sha256`, `fixture_mode`, `root_anchor_id`, `insertion_anchor_id`, `patch_id`, `profile_status`.

V1 accepts only profile IDs and anchor IDs compiled into the TVR release. A profile file cannot supply regular expressions or shell commands. `profile_status` is `experimental`, `reviewed`, `enabled`, or `retired`. A profile cannot be `enabled` until the exact installed launcher bytes/hash, server commit, mode, expected structural markers and successful runtime test are captured in a local QA record. Do not ship Microsoft Server binaries or full Microsoft launcher payload fixtures in the public repository. Synthetic fixtures are permitted for unit tests.


## 10. Fresh SSH session receipt

The fresh-session receipt is stored in `state.v1`; v1 does not create a separate receipt file. Its canonical fields are `ssh_status`, `ssh_session_result_utc`, and `ssh_session_result_dropin_sha256`. The timestamp and hash fields are required schema keys. They are both `-` before any check; after a check they describe the most recent result. The `ssh_status` enum is the result authority:

- `config-valid-session-unverified`: static SSH configuration is valid but there is no current matching session receipt.
- `session-verified`: a fresh desktop-originated OpenSSH session invoked `tvr ssh verify-session`, the server-provided `SSH_CONNECTION` marker was present, all three Microsoft variables exactly matched TVR's discovered expected paths, and the receipt hash matches the current TVR-managed drop-in.
- `session-failed`: a fresh session check failed. The result timestamp is recorded; the drop-in hash is recorded when it can be read.

A changed or missing drop-in invalidates a prior successful receipt and changes the effective status to `config-valid-session-unverified`. `sshd -t`, `sshd -T`, a local shell invocation, or a manually supplied environment variable is not sufficient evidence. Do not log the values of the Microsoft variables or `SSH_CONNECTION`.

## 11. Lock owner `owner.v1`

Header: `TVR-LOCK-OWNER<TAB>1`. Exactly one record with 8 fields:

```text
owner<TAB><pid><TAB><process-start-identity><TAB><boot-id-or-dash><TAB><created-utc><TAB><transaction-id><TAB><tvr-version><TAB><lock-purpose>
```

PID is a positive decimal integer. `process-start-identity` is the platform-specific process start token when reliably available; otherwise `-` and stale-lock recovery is disabled entirely (both automatic and `lock recover`): a `-` identity is classified ambiguous before any process-existence check, because an absent PID with an unprovable identity cannot rule out that the PID was reused while the true owner still mutates. `boot-id-or-dash` is an opaque token when available. `lock-purpose` is an allowlisted TVR operation name, never a command string. The lock directory is created atomically with `mkdir`; owner metadata is written to a temporary file within it and renamed into place. A lock with incomplete/invalid metadata is treated as live/unknown and is never removed automatically.

## 12. Log record format

The log is append-only ASCII text (an ASCII subset of UTF-8), one JSON-free TSV record per line. Its first line is the schema header `TVR-LOG<TAB>1`; every following record has a fixed 7-field grammar. The active log is bounded to 1 MiB; retain at most three rotated files, and never delete a transaction manifest or sole backup as part of log rotation:

```text
log<TAB><utc-timestamp><TAB><level><TAB><transaction-id-or-dash><TAB><event-code><TAB><result-code><TAB><redacted-message>
```

The message uses the same percent codec as this document. `level` is `debug`, `info`, `warn` or `error`; `event-code` and `result-code` are allowlisted tokens compiled into TVR, not free-form commands. Do not store full environment output, raw process command lines, SSH variable values, credentials, private paths or remote addresses. Logs are diagnostic only and never an ownership/state source. Rotate bounded logs by atomic rename; retention is configured in `OBSERVABILITY.md`.

## 13. Mutation, lock and migration rules

- The v1 mutation lock is an atomic directory created with `mkdir`; this avoids requiring `flock`. Store lock owner PID, process start identity, boot ID (when exposed), start time and transaction ID in a strict `owner.v1` record. A lock without verifiable owner metadata is not auto-deleted. Never clear solely by age.
- Use `sha256sum`, `cmp`, `stat`, `mktemp`, `chmod`, `mv`, and same-directory temporary files only after confirming their option behavior on the target Termux release.
- A package installation is not rolled back by copying old files. Termux's package manager may change dependencies and run package maintainer scripts. Record the effect and report partial/external state honestly. TVR never manually deletes package-owned files to simulate rollback.
- State migration: recognize only explicitly implemented older schema versions; back up, convert to a temporary file, validate, atomically replace, and retain backup. Unknown newer schema means read-only failure. No automatic reset/downgrade.
- Logs are not machine-state authority. Do not parse logs to reconstruct ownership or run commands from them.
