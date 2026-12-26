# State machines and lifecycle rules

This document defines the legal lifecycle transitions for installation, transactions, runtime, SSH integration, launcher patching, synchronization, repair and uninstall. Uppercase labels in diagrams are conceptual state names; persistent values use the exact lowercase enums in `DATA_CONTRACTS.md`.

## 1. Installation lifecycle

```text
ABSENT
  | tvr install preflight
  v
PREFLIGHTED --unsupported/unknown--> BLOCKED
  | APT source and signer match the reviewed release profile; explicit user approval
  v
TRUSTED (or an existing runtime independently verified and accepted read-only)
  | plan displayed + user approval
  v
PLANNED
  | transaction lock + backups
  v
APPLYING
  | runtime + SSH steps validated
  +------------------------------+
  | all pass                     | any failure after external package effects
  v                              v
INSTALLED                     ROLLING_BACK_TVR_FILES
                                 |
                    +------------+------------+
                    | files restored; no package effect | package state may have changed
                    v                                    v
              ROLLED_BACK (files only)      PARTIALLY_REVERTED / EXTERNAL_STATE_UNKNOWN
```

No state transition may silently skip the trust/approval stage when adding a third-party package source.

## 2. Transaction lifecycle

`NEW -> PREFLIGHTED -> PLANNED -> APPROVED -> LOCKED -> BACKED_UP -> APPLYING -> VALIDATING -> COMMITTED`

`lock recover` (API_SPEC §3) is a maintenance operation outside this lifecycle: it cannot acquire the mutation lock it repairs, touches only TVR-owned lock state, removes only a lock proven stale by process/boot identity, and refuses ambiguous identities even with approval.

Failure transitions:
- preflight/plan failure -> `ABORTED` with no mutation;
- approval declined -> `ABORTED` with no mutation;
- lock unavailable -> `ABORTED` with no mutation;
- backup failure -> `ABORTED` before target mutation;
- apply/validation failure -> `ROLLING_BACK` for TVR-owned files/config only;
- safe rollback succeeds and `package_effect=none` -> `ROLLED_BACK`;
- TVR-owned files are restored but package indexes/packages/dependencies may have changed -> `PARTIALLY_REVERTED` or `EXTERNAL_STATE_UNKNOWN`, never `ROLLED_BACK`;
- rollback blocked by hash mismatch, permission or external change -> `ROLLBACK_INCOMPLETE` and manual report.

The manifest is written before apply and updated after each completed step; commit writes `final_state=committed` before the `state.v1` cache update, so a failed state update can leave a committed manifest with a stale cache — state is a cache, never proof (§5 above), and P8 rollback eligibility must re-validate live state rather than trusting `final_state` alone. An interrupted `APPLYING` transaction is not assumed rolled back. On next start, `tvr doctor` reports an incomplete transaction; `tvr repair` shows recovery options. Package-manager effects are external; TVR does not try to reverse them by copying/deleting package-owned files.

## 3. Runtime lifecycle

```text
ABSENT -> SOURCE_CHECK -> TRUST_PENDING -> SOURCE_TRUSTED
  -> PACKAGE_PLAN -> USER_APPROVED -> INSTALLING -> VERIFYING
  -> READY
```

Alternative terminal states: `BLOCKED_SOURCE`, `BLOCKED_ARCH`, `INSTALL_FAILED`, `VERIFY_FAILED`, `UNKNOWN`.

- A package in the package database is not automatically trusted; repository origin must be determined.
- Repository/key changes are independent security-sensitive transitions.
- A package operation may install packages, modify dependency state and run maintainer scripts. TVR cannot reverse those effects by restoring files. A failed sequence after package mutation is `PARTIALLY_REVERTED` or `EXTERNAL_STATE_UNKNOWN`, even if TVR-owned SSH files were restored. TVR must not manually replace/delete package-owned files or automatically downgrade/uninstall packages.
- Runtime verification includes normal Termux regression checks to prove the Bionic shell remains usable.

## 4. SSH integration lifecycle

```text
UNINSPECTED -> CONFIG_DISCOVERED -> INCLUDE_VERIFIED
  -> DROPIN_PLAN -> APPROVED -> BACKUP/ADOPT -> CONFIG_WRITTEN
  -> SSHD_CONFIG_VALIDATED -> MAIN_DAEMON_IDENTIFIED -> RELOADED
  -> CONFIG_VALID_SESSION_UNVERIFIED
  -> FRESH_SESSION_VERIFIED -> READY
```

Failure handling:
- Include absent/ambiguous -> `BLOCKED_INCLUDE`; do not edit the main config.
- Existing conflicting drop-in -> `CONFLICT`; do not overwrite.
- `sshd -t` failure -> restore/drop the just-created file through the current transaction; never reload.
- Daemon identity uncertain -> keep config in a pending state and request manual reload; never signal by guessed PID.
- `sshd -t` and `sshd -T` establish static config only. After successful reload, state is `CONFIG_VALID_SESSION_UNVERIFIED` until a separate desktop-originated fresh SSH session confirms each variable is non-empty.
- Fresh session missing any variable, mismatch with expected path, or missing `SSH_CONNECTION` -> `PROPAGATION_FAILED`; record a failed receipt and do not mark SSH ready.
- A successful receipt records timestamp and the current managed-drop-in SHA-256. If that file later changes or disappears, the evidence is stale and status returns to `CONFIG_VALID_SESSION_UNVERIFIED`.
- TVR cannot assume access to the desktop's private SSH alias/credential. `tvr ssh test-command` emits a generic client-side command that invokes `tvr ssh verify-session` remotely.

## 5. Launcher lifecycle

Each commit directory has an independent state:

```text
NOT_DISCOVERED
  -> DISCOVERED
  -> INCOMPLETE | NO_LAUNCHER | UNKNOWN_PROFILE | PROFILE_MATCHED
  -> BACKUP_VERIFIED
  -> PATCH_PLANNED
  -> PATCHED
  -> PATCH_VERIFIED
  -> SERVER_RUNTIME_VERIFIED
```

Other states: `ALREADY_PATCHED`, `BACKUP_CONFLICT`, `HASH_CHANGED`, `PATCH_FAILED`, `RESTORE_AVAILABLE`, `RESTORED`, `USER_MODIFIED`, `UNSUPPORTED`.

- `PROFILE_MATCHED` requires exact reviewed profile acceptance.
- `PATCHED` requires one exact patch insertion and atomic replacement.
- `PATCH_VERIFIED` requires post-write content/hash/mode checks and a verified original backup.
- `SERVER_RUNTIME_VERIFIED` requires a successful server startup test; patch file validation alone is insufficient.
- A new Microsoft commit starts at `DISCOVERED`, never inherits the previous commit's patched state.

## 6. Sync lifecycle

`tvr sync` is read-only by default. It performs one foreground scan:
1. discover all commit directories;
2. compare commit/profile/hash against local records;
3. classify each as verified, pending, already patched, incomplete or unknown;
4. display a plan for eligible pending commits;
5. stop unless the user explicitly invokes `tvr sync --apply`;
6. on apply, patch only eligible reviewed profiles after approval;
7. verify each independently and summarize partial outcomes.

There is no background watcher in v1.

There is no automatic background state transition in v1.

## 7. Repair lifecycle

`doctor` is read-only. `repair` starts from a fresh diagnostic snapshot, determines which known safe repairs are possible, and shows a plan. Each repair step is its own recorded transaction or a clearly atomic multi-step transaction. Repair never guesses what an unknown file should contain.

## 8. Rollback lifecycle

Before rollback:
- transaction exists and is in a rollback-eligible state;
- backup hash verifies;
- target remains inside permitted root;
- live target hash equals recorded post-apply hash;
- no user change or external owner update has occurred.

If any precondition fails, do not overwrite. Mark `ROLLBACK_INCOMPLETE` or `CONFLICT`, preserve backup, and report manual steps.

## 9. Uninstall lifecycle

`INSTALLED -> UNINSTALL_PLAN -> APPROVED -> OWNERSHIP_CHECK -> RESTORE_PATCHED_LAUNCHERS -> RESTORE_OR_REMOVE_TVR_SSH_DROPIN -> REMOVE_TVR_FILES -> VERIFY_CLEAN -> UNINSTALLED`.

A patched launcher is restored only when its current hash matches the exact post-patch hash TVR recorded. If it was modified after TVR's patch, leave it untouched, preserve the backup and report a conflict/manual recovery requirement. A TVR-created drop-in may be removed after ownership/hash validation; an adopted pre-existing file is preserved unless the user separately approves its removal. Shared glibc packages are retained by default. The uninstall operation does not remove Microsoft's server tree, Termux itself, SSH keys, authentication config, user shell files or browser-based code-server. Any future runtime package removal must be an explicit separate command with dependency and provenance checks.


## 10. External package effects

Package operations are not filesystem-level TVR transactions. APT/Pacman may alter package database state, dependencies and maintainer-script effects. V1 only automates the Debian/APT flow. If a later step fails after package changes, TVR may roll back its own SSH/config/temp files but must record the transaction as `PARTIALLY_REVERTED` or `EXTERNAL_STATE_UNKNOWN`; it must not claim `ROLLED_BACK`. No automatic package downgrade/removal is part of rollback or uninstall.
