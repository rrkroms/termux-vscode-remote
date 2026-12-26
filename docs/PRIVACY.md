# Privacy and data handling

TVR is a local Termux utility. V1 has no cloud account, telemetry endpoint, network API, web dashboard or remote control plane. Network traffic required by the user remains limited to package operations and the SSH/Remote-SSH connection they initiate.

## 1. Data TVR may inspect

- Android release/API and CPU architecture.
- Termux package/version information and `$HOME`/`$PREFIX` presence.
- glibc package identity/version/source and runtime paths.
- OpenSSH configuration structure, effective `SetEnv` names/values and daemon status.
- VS Code Server commit IDs, launcher hashes and file modes.
- Process metadata needed to identify the main SSH daemon.
- Transaction IDs, timestamps, hashes and validation results.

## 2. Data TVR must not collect or persist

- SSH private keys, public-key contents unless explicitly needed for a user-local diagnostic (v1 does not need them), passphrases or passwords.
- VS Code, Git, GitHub or other service access tokens.
- Raw complete environment output.
- Wi-Fi SSID/password, MAC address, private/public IP address, device hostname or personal SSH host alias.
- Device serial number, IMEI, advertising ID, Android account identifiers, personal device model tied to the user.
- User workspace file content or Git credentials.

## 3. Logs and reports

Logs are local by default and contain command name, result, transaction ID, redacted logical path, package/server versions, hashes and error class. Do not log secret values or full command lines unless sanitized. Avoid recording usernames and absolute app-data paths.

Exported diagnostics must redact:
- path prefixes under `$HOME` and `$PREFIX`;
- usernames and hostnames;
- network addresses and ports when they could identify the user's deployment;
- SSH aliases and environment values beyond the names required for verification.

The report may retain non-identifying technical data such as Android API level, architecture, Termux version, glibc version, patchelf version, VS Code commit and test result.

## 4. Retention

- Logs should be size-bounded and rotated by TVR, not grow indefinitely.
- Backups remain until explicitly removed by a user or safe retention policy; never auto-delete the only original backup.
- Transactions and ownership records are local and may be deleted on uninstall only after showing exactly what will be removed.
- No background telemetry, periodic upload or automatic issue submission.

## 5. Consent

Repository installation/key trust, configuration writes, launcher changes, restore, rollback and uninstall require user approval as defined by the CLI and security model. A generic first-run consent must not authorize future unknown repository keys or future server launcher layouts.

## 6. Public repository policy

All public examples and test fixtures use neutral placeholders. Before committing diagnostic logs, screenshots or bug reports, contributors must inspect them for IPs, usernames, aliases, Android data paths, device identifiers and secrets. The project must never publish a real user's configuration verbatim.


## Public diagnostics and test artifacts

Public diagnostics must be redacted before export. Never include a device marketing name, Termux login name, Android package-data path, home-directory prefix, IP address, hostname, SSH alias, Wi-Fi SSID, MAC address, SSH key, passphrase, auth token or full environment dump. Keep server commit, software versions, architecture and package versions only when they are needed for reproducibility and do not identify the user. Do not commit the exact Microsoft Server launcher or server payload; use synthetic fixtures publicly and keep exact local QA captures private unless licensing explicitly permits publication. [R-23]
