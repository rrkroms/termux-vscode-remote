# Resource identity and ownership model

TVR must identify managed resources from stable technical properties and ownership records, not from a user's device name, IP address, username or remembered path.

## 1. Resource types

| Resource | Stable identity | Owner | TVR operation |
|---|---|---|---|
| Termux installation | Runtime detection, `$PREFIX`, `$HOME`, package database | Termux | Inspect only. |
| glibc runtime | Package names, package version/source, loader/library locations, architecture | Community package provider | Verify and request package-manager operations. |
| Repository trust | Canonical repository URL, signing-key fingerprint, package signing metadata | Repository operator/user trust decision | Present and record explicit approval. |
| SSH daemon config | Main config path plus include graph and active daemon args | User/Termux OpenSSH | Read/validate; own one isolated drop-in only. |
| TVR SSH drop-in | Exact path, original/managed hash, ledger record | TVR if created/adopted | Create, verify, restore/remove conditionally. |
| SSH daemon process | PID plus `/proc` identity, executable, arguments, UID and start-time snapshot | Termux/OpenSSH | Validate then signal only the main daemon. Never persist PID as identity. |
| VS Code Server commit | Commit directory under discovered server root | Microsoft Remote-SSH | Discover and classify. |
| Server launcher | Commit ID + relative launcher path + hash/profile ID | Microsoft, with one recorded TVR patch | Backup, patch, verify, restore conditionally. |
| Transaction | Generated TVR transaction ID | TVR | Commit, inspect, rollback. |
| Backup | Backup ID + original hash + resource identity | TVR | Verify and restore conditionally. |

## 2. Platform identity

The platform profile may record Android release/API level, CPU architecture, Termux package version and relevant tool versions. It must not include serial number, device name/model, Android user ID, Termux account name, IP, MAC, Wi-Fi SSID, hostname or unique advertising/device identifiers.

Paths are represented logically using variables/root-relative paths. When a system call requires an absolute path, discover it at runtime and keep it in process memory. Persist only what is necessary, and redact path prefixes from exported reports.

## 3. Server commit identity

A commit directory name is a build identifier, not proof of compatibility. Compatibility identity is the tuple:

```text
(server_commit, launcher_relative_path, launcher_sha256, launcher_profile_id)
```

TVR must not patch a directory merely because it is under `.vscode-server/bin/`. It must check the directory is a real expected installation, ensure the launcher resolves inside that commit root, and reject traversal/symlink escape.

Multiple commits can remain installed. Each launcher is evaluated independently. A profile that matches one commit cannot be presumed to match a later commit.

## 4. Process identity for reload

A PID can be reused and is not a durable identifier. Immediately before SIGHUP, TVR captures and re-checks:
- PID;
- process owner/UID;
- executable identity;
- normalized argument vector;
- process start-time metadata where available;
- listener role where it can be safely established.

The target must be the main listening `sshd` daemon, not an `sshd-session` child or arbitrary process with a similar name. If process metadata is inaccessible or ambiguous, do not signal. OpenSSH's SIGHUP behavior is documented in R-08.

## 5. Ownership transitions

- **Unmanaged -> TVR-created:** TVR creates a new file inside its allowed path and records original absence plus resulting hash.
- **Unmanaged -> Adopted:** user explicitly approves a pre-existing matching resource; TVR captures its hash/mode and records that it did not create it.
- **TVR-managed -> Modified:** only through a new transaction; previous managed hash becomes the new precondition and rollback record.
- **TVR-managed -> User-modified:** live file no longer matches the ledger's managed hash. TVR changes status to conflict and refuses overwrite/removal.
- **TVR-managed -> Restored:** exact original bytes/mode are restored after verifying the current target matches the expected TVR-managed hash.
- **TVR-managed -> Removed:** allowed only for TVR-created resources or adopted resources whose removal has explicit approval and safe ownership semantics.

## 6. Identity anti-patterns

Never identify a resource by:
- one hard-coded device model or IP;
- a historical SSH alias or username;
- a fixed private Android app-data path;
- a single VS Code commit hard-coded into code;
- a stored daemon PID;
- matching only a substring such as `ROOT=` anywhere in a shell file;
- presence of one Microsoft variable without checking all required values.
