#!/usr/bin/env bash
# tests/run.sh — TVR test runner (docs/STRUCTURE.md §6, docs/DEVELOPMENT.md §4).
#
# 1. Bash syntax gate (`bash -n`) over every shell file.
# 2. Run each tests/test-*.sh unit test file.
#
# Tests use synthetic fixtures under throwaway temporary directories and
# never modify a real $HOME, $PREFIX/etc/ssh, .vscode-server tree, or package
# database (docs/TESTING.md §3). The repository root is never treated as
# $HOME by the tests themselves.

set -u

TESTS_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname -- "$TESTS_DIR")

fail=0

# Guardrail: the suite must never modify the working tree. Snapshot the
# tracked-file state and verify it again at the end (docs/TESTING.md §3).
tree_before=$(git -C "$ROOT" status --porcelain 2>/dev/null | sort | sha256sum | cut -d' ' -f1)

printf '== syntax gate ==\n'
syntax_err=$(mktemp "${TMPDIR:-/tmp}/tvr-syntax.XXXXXX") || exit 1
trap 'rm -f -- "$syntax_err"' EXIT
for f in "$ROOT"/tvr "$ROOT"/lib/*.sh "$TESTS_DIR"/test-*.sh; do
    [ -e "$f" ] || continue
    if bash -n "$f" 2>"$syntax_err"; then
        printf 'ok   bash -n %s\n' "${f#"$ROOT"/}"
    else
        printf 'FAIL bash -n %s\n' "${f#"$ROOT"/}" >&2
        cat "$syntax_err" >&2
        fail=1
    fi
done

for t in "$TESTS_DIR"/test-*.sh; do
    [ -e "$t" ] || continue
    printf '== %s ==\n' "${t#"$ROOT"/}"
    if bash "$t"; then
        :
    else
        printf 'FAIL %s\n' "${t#"$ROOT"/}" >&2
        fail=1
    fi
done

tree_after=$(git -C "$ROOT" status --porcelain 2>/dev/null | sort | sha256sum | cut -d' ' -f1)
if [ "$tree_before" != "$tree_after" ]; then
    printf 'GUARDRAIL: the test suite changed the working tree\n' >&2
    git -C "$ROOT" status --porcelain >&2
    fail=1
fi
printf 'guardrail: %s\n' "$([ "$tree_before" = "$tree_after" ] && printf 'working tree unchanged' || printf 'CHANGED')"

if [ "$fail" -eq 0 ]; then
    printf 'ALL TESTS PASSED\n'
else
    printf 'TESTS FAILED\n' >&2
fi
exit "$fail"
