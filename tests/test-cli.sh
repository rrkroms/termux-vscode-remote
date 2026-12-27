#!/usr/bin/env bash
# tests/test-cli.sh — CLI parser unit tests.
# Covers docs/TESTING.md §4 "CLI parser" row: missing args, unknown
# commands/flags, conflicting options, spaces, glob characters, leading
# hyphen. Asserts deterministic usage/error behavior, exit codes 0/2, and
# zero side effects (runs against a sandboxed HOME/PREFIX that must remain
# untouched).

set -u

TESTS_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname -- "$TESTS_DIR")
TVR="$ROOT/tvr"

pass=0
fail=0

# ---------------------------------------------------------------------------
# Sandbox: override HOME/PREFIX so the test proves the CLI does not depend on
# them (the implementation stage) and never writes outside throwaway temp dirs.
# ---------------------------------------------------------------------------
sandbox=$(mktemp -d "${TMPDIR:-/tmp}/tvr-test-cli.XXXXXX") || exit 1
trap 'rm -rf -- "$sandbox"' EXIT
mkdir -p "$sandbox/home" "$sandbox/prefix"

# t <description> <expected-rc> <args...>
t() {
    local desc=$1 expected=$2
    shift 2
    local out rc
    out=$(env HOME="$sandbox/home" PREFIX="$sandbox/prefix" "$TVR" "$@" 2>&1)
    rc=$?
    if [ "$rc" -eq "$expected" ]; then
        pass=$((pass + 1))
        printf 'ok   %s\n' "$desc"
    else
        fail=$((fail + 1))
        printf 'not ok   %s (rc=%s, expected %s; output: %s)\n' "$desc" "$rc" "$expected" "$out"
    fi
}

# --- help/version: exit 0 (docs/API_SPEC.md §3) -----------------------------
t "no arguments prints usage, exits 0"        0
t "--help exits 0"                            0 --help
t "-h exits 0"                                0 -h
t "--version exits 0"                         0 --version
t "version exits 0"                           0 version

# --- strictness: implemented commands reject unexpected arguments ------------
t "version rejects extra args (exit 2)"       2 version extra
t "--help rejects extra args (exit 2)"        2 --help extra
t "--version rejects extra args (exit 2)"     2 --version extra

# --- unknown and not-yet-implemented commands: exit 2 ------------------------
t "unknown command exits 2"                   2 definitely-not-a-command
# status is phase-dependent: in a phase-0-only build it
# exits 2 as not implemented; once lib/platform.sh exists it is a read-only
# command that must exit 0 and emit check rows (docs/API_SPEC.md §3).
sout=$(env HOME="$sandbox/home" PREFIX="$sandbox/prefix" "$TVR" status 2>&1)
src=$?
if [ "$src" -eq 2 ] && printf '%s' "$sout" | grep -q 'not implemented'; then
    pass=$((pass + 1))
    printf 'ok   status not implemented in this build (exit 2)\n'
elif [ "$src" -eq 0 ] && [ -n "$sout" ]; then
    pass=$((pass + 1))
    printf 'ok   status runs read-only and emits check rows\n'
else
    fail=$((fail + 1))
    printf 'not ok   status behavior unexpected (rc=%s; output: %s)\n' "$src" "$sout"
fi
t "doctor runs read-only and exits 0"         0 doctor
t "status rejects unknown option (exit 2)"    2 status --bogus
t "status rejects bad --format value (2)"     2 status --format bogus
t "unimplemented install exits 2"             2 install
t "unknown flag after version exits 2"        2 version --bogus

# --- hostile argument shapes: never evaluated, deterministic exit 2 ----------
t "spaces in command name exit 2"             2 'a b'
t "glob character command exits 2"            2 '*'
t "glob-like command exits 2"                 2 '?x'
t "leading-hyphen unknown flag exits 2"       2 -x
t "semicolon metachar exits 2"                2 'a;b'
t "backtick metachar exits 2"                 2 '`id`'
t "dollar metachar exits 2"                   2 '$(id)'
t "empty-string argument exits 2"             2 ''

# --- version output content --------------------------------------------------
ver=$("$TVR" --version 2>/dev/null)
case $ver in
    "tvr "*)
        pass=$((pass + 1))
        printf 'ok   --version output starts with "tvr "\n'
        ;;
    *)
        fail=$((fail + 1))
        printf 'not ok   --version output unexpected: %s\n' "$ver"
        ;;
esac
case $ver in
    *"TVR-STATE 1"*)
        pass=$((pass + 1))
        printf 'ok   --version reports state-schema compatibility\n'
        ;;
    *)
        fail=$((fail + 1))
        printf 'not ok   --version does not report schema compatibility\n'
        ;;
esac

# --- TSV summary format (docs/API_SPEC.md §6) ---------------------------------
# Only meaningful once status is implemented; skipped adaptively otherwise.
tsv=$(env HOME="$sandbox/home" PREFIX="$sandbox/prefix" "$TVR" status --format tsv 2>/dev/null)
tsv_rc=$?
if [ "$tsv_rc" -eq 0 ]; then
    tsv_header=${tsv%%$'\n'*}
    expected_header=$(printf 'check_id\tstatus\tsummary\tevidence\tremediation\towner')
    if [ "$tsv_header" = "$expected_header" ]; then
        pass=$((pass + 1))
        printf 'ok   status --format tsv emits the contract header\n'
    else
        fail=$((fail + 1))
        printf 'not ok   tsv header mismatch: %s\n' "$tsv_header"
    fi
else
    printf 'skip status --format tsv (status not implemented in this build)\n'
fi

# --- zero side effects: sandbox must contain exactly the two dirs we made ----
created=$(find "$sandbox" -mindepth 1 -not -path "$sandbox/home" -not -path "$sandbox/prefix" | wc -l)
if [ "$created" -eq 0 ]; then
    pass=$((pass + 1))
    printf 'ok   no files created in sandboxed HOME/PREFIX\n'
else
    fail=$((fail + 1))
    printf 'not ok   %s unexpected file(s) created in sandbox\n' "$created"
    find "$sandbox" -mindepth 1 >&2
fi

printf 'cli: %s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
