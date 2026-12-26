# Development guide

## 1. Development principles

- Keep the runtime implementation Bash-only.
- Develop against temporary test roots and fixtures; do not test by editing the developer's active Termux SSH configuration.
- Keep modules small with explicit inputs, return codes and side effects.
- Follow `AGENTS.md` and the accepted ADRs.
- Treat Android/Termux as a constrained target, not desktop GNU/Linux with identical tool behavior.

## 2. Required developer environment

At minimum, contributors need:
- Bash (same major/minimum version as declared by the project once established);
- Git;
- a POSIX-like development shell for tests;
- Termux device for opt-in integration tests;
- a desktop Microsoft VS Code Stable installation with official Remote-SSH for end-to-end tests.

Optional tools such as ShellCheck and a test runner may be used in development/CI, but must not become runtime requirements. If Bash test fixtures use GNU-specific utilities, the tests must label that dependency and separately verify the production path on Termux.

## 3. Coding style

- Prefix functions with their module (`tvr_runtime_*`, `tvr_ssh_*`).
- Quote variable expansions and use arrays for command invocations.
- Do not use `eval` or strings that are later executed by another shell.
- Avoid hidden global state and subshell side effects.
- Use explicit `if command; then ... else rc=$?; ... fi` handling instead of assuming `set -e` correctly handles every context.
- Every mutating helper requires an active transaction/approval context and must validate ownership.
- Every public command has a help description, side-effect classification and documented exit codes.
- Do not print secrets or unredacted raw environment data.
- Out-parameters use Bash namerefs (`local -n __out=$N`) so a caller-chosen
  variable name can never collide with helper internals; `__`-prefixed
  identifiers are reserved for helper internals and callers must never pass
  them as out-variable names (out-parameter discipline).

## 4. Local test workflow

1. Run Bash syntax checks over all shell files.
2. Run unit tests with temporary directories and synthetic state/config/launcher fixtures.
3. Run static checks (ShellCheck when available).
4. Run fault-injection tests: permission denied, insufficient space, interrupted write, concurrent lock, malformed file, changed hash, symlink escape and restore failure.
5. Run integration tests only on an explicitly prepared Termux test environment.
6. Before release, repeat the client connection with desktop VS Code Stable and record versions/commit/profile/hash.

## 5. Test fixture privacy

Fixtures must contain only synthetic usernames, paths, host aliases, IP addresses and keys. Avoid copying the real tester's config or launcher path. Microsoft server fixture contents should be stored only if compatible with the repository's licensing and distribution policy; otherwise store structural excerpts/hashes plus a reproducible capture procedure.

## 6. Change workflow

For each change:
1. identify affected spec and accepted ADR;
2. update docs before/with implementation where behavior changes;
3. write tests for expected and failure paths;
4. implement the smallest safe change;
5. run unit/static tests;
6. inspect `git diff` for unrelated formatting, personal identifiers and secrets;
7. record limitations and test evidence.

A feature is not complete because its happy-path command works once. It is complete when failure, ownership conflict, rollback and privacy paths are tested.


## Test-first requirement

Read `TESTING.md` before implementing any manager. V1 targets Bash 5.1+ as a provisional design baseline; feature-probe every external command and option on the actual Termux target. ShellCheck is optional for contributors/CI, not a runtime dependency. No unit test may mutate a real home, Prefix, package database, SSH daemon or Microsoft server tree.

## Repository change hygiene

When modifying an existing documentation set, preserve unrelated sections and inspect both staged and unstaged diffs. Do not use `git add`, `git reset`, `git restore --staged`, `git commit`, or broad regeneration unless the maintainer explicitly asks. A documentation agent must report when it cannot inspect the real Git index/repository metadata rather than implying that it did.
