# Diagnostics, logging and support reports

TVR must make compatibility failures explainable without exporting private device/network information. Diagnostics are read-only; repair is a separate approved command.

## 1. Check result model

Every check returns a stable machine-readable internal result:

| Field | Purpose |
|---|---|
| `check_id` | Stable identifier such as `runtime.loader.exists`. |
| `status` | `PASS`, `WARN`, `FAIL`, `UNKNOWN` or `SKIP`. |
| `summary` | Short human-readable result. |
| `detail` | Technical reason without secret values. |
| `evidence` | Safe facts such as version, architecture, hash or return code. |
| `remediation` | Concrete next step. |
| `owner` | Exactly one token from: `TVR`, `Termux`, `Android`, `OpenSSH`, `Microsoft`, `community-runtime`, `user`. |

Do not use a free-form success string as the only representation. Stable check IDs allow tests and local agents to reason about failures. The owner list above is the closed token enum for machine-readable output; extend it only through a documented change to this section and the tests that enforce it.

## 2. Diagnostic groups

### Platform
- Running inside Termux.
- Android release/API level.
- CPU architecture.
- `$HOME`/`$PREFIX` are set and valid.
- Required utilities and Bash version exist.
- Writable state/backup storage and available space.

### Repository and package provenance
- glibc packages installed or missing.
- repository origin is known and matches an approved canonical URL.
- the feed metadata verifies against the device's existing trusted APT keyring (amended 2026-12-28; see the decision log).
- package signatures are being verified.
- package version is compatible with the current runtime profile.

Unknown provenance is `WARN` or `FAIL` according to whether TVR is about to make a trust decision; it must never be silently treated as trusted.

### Runtime
- glibc loader exists and is an executable regular file.
- architecture matches the detected platform.
- library directory exists and expected libraries are resolvable.
- glibc `patchelf` version meets the current Microsoft recommendation.
- `getconf GNU_LIBC_VERSION` works under the intended loader environment.
- `libstdc++` includes the required `GLIBCXX` symbol level from current Microsoft requirements.
- glibc Node test starts with scoped `LD_PRELOAD` removal.
- native Termux commands still work with the normal environment.

### SSH
- active SSH config path identified.
- Include chain resolves to the TVR drop-in.
- no conflicting duplicate SetEnv values.
- `sshd -t` passes.
- effective `sshd -T` output contains all three required variables (where the installed version supports it).
- main daemon is identified and running.
- fresh SSH session receives all three values.

### Server
- server root exists.
- commit directories are enumerated and validated.
- launcher file is present, regular, readable and contained inside the expected commit root.
- launcher profile recognized.
- patch count and placement are correct.
- original backup exists and hash matches.
- patched launcher has expected file mode and hash.
- end-to-end server process starts; this is a separate integration result.

### Transactions
- state schema valid.
- ownership ledger consistent.
- no unresolved transaction.
- lock absent or belongs to a live verified transaction.
- backups readable and hash-valid.

## 3. Example report shape

```text
TVR Doctor
==========
Platform          PASS   Android / ARM64 / native Termux
Package source    WARN   community source present; trust metadata not recorded
glibc loader      PASS   discovered and executable
patchelf          PASS   version satisfies current policy
Termux Bionic     PASS   native command regression checks passed
SSH Include       PASS   drop-in directory is included
SSH syntax        PASS   sshd -t
SSH SetEnv        PASS   all three names are effective
Fresh SSH session UNKNOWN not tested by this diagnostic run
Server commits    PASS   1 commit discovered
Launcher profile  WARN   no reviewed profile for this commit
Overall           WARN   do not patch unknown launcher
```

This is illustrative, not a report from an existing TVR implementation.

## 4. Logging policy

- Local path: `$HOME/.local/state/tvr/logs/`.
- Local-only by default.
- Restrictive permissions; no global writable mode.
- Rotate by size/count; never rotate away the only transaction evidence.
- Log transaction IDs, check IDs, operation name, return codes, hashes and safe version facts.
- Never write secrets, raw `env`, private key data, network identifiers or unredacted full process arguments.
- Use stderr for errors and stdout for normal result output where practical.
- Preserve a clear distinction between a failed check and a failed mutation.

## 5. Exported diagnostics

Export must be opt-in. Before writing, show the user a redaction summary. Export contains no raw personal absolute paths, usernames, IP/MAC, SSID, alias, tokens or private key information. A public issue template should request only the sanitized report, relevant versions, command, steps to reproduce and whether the problem is reproducible.

## 6. Exit and severity

The CLI exit code describes command completion, while check statuses describe environment health. Read-only `status` and `doctor` commands exit 0 with warnings or even FAIL rows when the report itself was produced successfully; a machine-readable report must retain individual WARN/FAIL statuses. A `verify` command may return non-zero when required checks fail.


## Fresh SSH session status

Report static SSH configuration and actual session propagation as separate checks:

- `SSH_CONFIG_VALID`: `sshd -t` and effective configuration checks passed.
- `SSH_SESSION_VERIFIED`: `tvr ssh verify-session` ran inside a fresh OpenSSH session, saw the server-provided `SSH_CONNECTION` marker, verified all three variable values against expected discovered paths, and recorded the current managed drop-in SHA-256 without logging the values.
- `SSH_SESSION_FAILED`: the SSH marker or one or more expected values were missing/mismatched.
- `SSH_SESSION_UNVERIFIED`: no valid session receipt exists, or the managed drop-in hash has changed since that receipt.

Never infer `SSH_SESSION_VERIFIED` from `sshd -T` alone. `verify-session` writes only local evidence state under the mutation lock; it does not change SSH configuration.

## Package provenance and external effects

Diagnostics report package format/manager, configured feed identity, repository verification result and package versions. Report the APT signer fingerprint when the verified metadata exposes one and signature verification passed; otherwise use `UNKNOWN` and block automated installation on verification failure. Package installation effects are explicitly labeled external/non-reversible by TVR. Never print APT credentials, repository auth headers, full environment or private identifiers.
