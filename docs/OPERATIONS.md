# Operations runbook

The recurring maintenance workflow for a device where TVR is installed.
Everything here uses the commands that are already implemented and tested;
no manual file edits are part of this runbook.

## The maintenance loop (when Microsoft ships a new server)

A desktop VS Code update (or a new server install on the device) creates a
new commit directory under `$HOME/.vscode-server/bin/<commit>/`. The new
launcher is unknown to TVR and is refused until you review and enable its
profile — by design.

1. **See what changed** (read-only):

   ```bash
   tvr sync
   ```

   The plan lists each commit with its classification. A new commit shows
   as blocked (`UNKNOWN_PROFILE` or `NO_LAUNCHER` while the download is
   incomplete).

2. **Wait for the desktop to finish downloading** the new server, then
   capture the new launcher fixture (read-only):

   ```bash
   tvr server verify <new-commit>
   ```

   Record the launcher path, hash and mode from the output.

3. **Create and enable the profile for the new commit** — a copy of the
   installed profile at `$PREFIX/etc/tvr/launcher-profile` with the new
   commit, launcher relative path, fixture hash and mode, reviewed before
   enabling. One profile per commit: an older commit's hash never matches a
   new launcher, and unknown launchers are never modified.

4. **Patch the new launcher** (mutating; the full transaction runs — plan,
   approval, lock, backup, atomic insert, verification):

   ```bash
   tvr server patch <new-commit> --yes
   ```

   Or patch every eligible commit at once:

   ```bash
   tvr sync --apply --yes
   ```

5. **Reconnect from the desktop.** The new server starts through the
   patched launcher with the glibc runtime.

## When something looks wrong

```bash
tvr doctor            # read-only health checks, always exit 0
tvr status            # platform and runtime state
tvr runtime verify    # loader, glibc, patchelf, Node-through-loader checks
tvr server scan       # per-commit launcher classification
tvr ssh status        # drop-in and effective-configuration checks
```

## When an operation was interrupted

A crashed install or patch leaves a lock and an unfinished transaction.
`repair` finds the safe actions and shows them first:

```bash
tvr repair            # plan
tvr repair --yes      # release stale locks, mark interrupted transactions
```

Never edit `$HOME/.local/state/tvr/` by hand; unknown states are reported,
never guessed.

## When you want the previous launcher back

```bash
tvr rollback <transaction-id> --dry-run   # shows what would be restored
tvr rollback <transaction-id> --yes       # restores only if the launcher
                                          # still matches TVR's recorded
                                          # post-patch hash
```

A launcher you edited after TVR patched it is never overwritten — the
rollback marks the conflict and leaves your changes untouched.

## When you want TVR off the device

```bash
tvr uninstall --dry-run   # the plan: what is proven TVR-owned
tvr uninstall --yes       # restores patched launchers, removes the managed
                          # drop-in and TVR state; keeps shared glibc
                          # packages, the server tree, SSH keys and your
                          # files
```

The TVR application files themselves are a working checkout — remove the
directory manually if you want them gone.

## Facts worth knowing

- Read-only commands never create state; only mutating commands write.
- Every mutation is a transaction: plan → approval → lock → backup →
  apply → verify → commit, with rollback on failure limited to TVR-owned
  paths.
- Package installations are recorded as external effects: TVR never claims
  to roll them back.
- The server is always Microsoft's, downloaded by Microsoft's extension.
  TVR patches one approved launcher file and nothing else.
