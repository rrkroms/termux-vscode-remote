#!/usr/bin/env bash
# tests/test-verify.sh — the implementation stage runtime verification tests.
#
# Unit-level: version comparators, row structure under fixture prefixes
# (absent runtime → WARN/SKIP, never FAIL), drift assertions, comparator
# edge cases. Integration-level (guarded SKIP when the real runtime is
# absent): the scoped loader invocation against the real glibc runtime on
# this device — read-only probes only (docs/TESTING.md §6).

set -u

TESTS_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname -- "$TESTS_DIR")

pass=0
fail=0
ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
not_ok() { fail=$((fail + 1)); printf 'not ok   %s\n' "$1"; }

work=$(mktemp -d "${TMPDIR:-/tmp}/tvr-test-verify.XXXXXX") || exit 1
trap 'rm -rf -- "$work"' EXIT

# shellcheck source=lib/common.sh
. "$ROOT/lib/common.sh"
# shellcheck source=lib/state.sh
. "$ROOT/lib/state.sh"
# shellcheck source=lib/platform.sh
. "$ROOT/lib/platform.sh"
# shellcheck source=lib/transaction.sh
. "$ROOT/lib/transaction.sh"
# shellcheck source=lib/diagnostics.sh
. "$ROOT/lib/diagnostics.sh"
# shellcheck source=lib/runtime.sh
. "$ROOT/lib/runtime.sh"

# ---------------------------------------------------------------------------
# Version comparator (R-02/R-03 minimums).
# ---------------------------------------------------------------------------
ge() {
    if tvr_runtime_version_ge "$1" "$2"; then
        ok "version_ge: $1 >= $2"
    else
        not_ok "version_ge: $1 should satisfy >= $2"
    fi
}
lt() {
    if tvr_runtime_version_ge "$1" "$2"; then
        not_ok "version_ge: $1 should NOT satisfy >= $2"
    else
        ok "version_ge: $1 < $2 correctly rejected"
    fi
}
ge 2.44 2.28
ge 2.28 2.28
lt 2.27 2.28
ge 0.19.1 0.18
lt 0.17.1 0.18
ge 5.15.104-android13 4.18
lt 4.14.180 4.18
ge 4.18 4.18
ge 10 9
lt 9 10
lt 4.19 10.0

# ---------------------------------------------------------------------------
# Fixture: prefix with NO glibc runtime — every functional row degrades to
# WARN/SKIP/UNKNOWN, never FAIL (normal pre-setup; docs/TESTING.md §6).
# ---------------------------------------------------------------------------
p_empty="$work/prefix-empty"
mkdir -p "$p_empty"
record="$work/rec-empty"
: > "$record"
HOME="$work/home-empty" PREFIX="$p_empty" tvr_runtime_verify_collect "$record" || true

row() {
    awk -F'\t' -v id="$1" '$1 == id { print $2; found=1; exit } END { if (!found) exit 3 }' "$record"
}
[ "$(row runtime.verify.loader)" = 'WARN' ] \
    && ok 'empty prefix: loader row is WARN (normal pre-setup)' \
    || not_ok "empty prefix loader row: $(row runtime.verify.loader)"
[ "$(row runtime.verify.glibc.version)" = 'UNKNOWN' ] \
    && ok 'empty prefix: glibc version row is UNKNOWN (loader absent)' \
    || not_ok "empty prefix glibc.version: $(row runtime.verify.glibc.version)"
[ "$(row runtime.verify.glibc.minimum)" = 'SKIP' ] \
    && ok 'empty prefix: glibc minimum row is SKIP' \
    || not_ok "empty prefix glibc.minimum: $(row runtime.verify.glibc.minimum)"
[ "$(row runtime.verify.libstdcxx)" = 'WARN' ] \
    && ok 'empty prefix: libstdc++ row is WARN' \
    || not_ok "empty prefix libstdcxx: $(row runtime.verify.libstdcxx)"
[ "$(row runtime.verify.patchelf)" = 'WARN' ] \
    && ok 'empty prefix: patchelf row is WARN' \
    || not_ok "empty prefix patchelf: $(row runtime.verify.patchelf)"
[ "$(row runtime.verify.node)" = 'SKIP' ] \
    && ok 'empty prefix: node row is SKIP (no server installed)' \
    || not_ok "empty prefix node: $(row runtime.verify.node)"
[ "$(row runtime.verify.libc.script)" = 'SKIP' ] \
    && ok 'empty prefix: libc.script row is SKIP' \
    || not_ok "empty prefix libc.script: $(row runtime.verify.libc.script)"

# ---------------------------------------------------------------------------
# Row hygiene: all verify rows carry closed-enum owners and statuses.
# ---------------------------------------------------------------------------
echo "$record" | awk -F'\t' 'NR>1 {
    if ($2 !~ /^(PASS|WARN|FAIL|UNKNOWN|SKIP)$/) { print "bad status " $1; bad=1 }
    if ($7 !~ /^(TVR|Termux|Android|OpenSSH|Microsoft|community-runtime|user)$/) { print "bad owner " $1; bad=1 }
} END { exit bad }' "$record" \
    && ok 'verify rows carry valid statuses and owners' \
    || not_ok 'verify row hygiene violated'
grep -q 'runtime.verify.termux.regression' "$record" \
    && ok 'native Termux regression row present' \
    || not_ok 'regression row missing'
grep -q 'runtime.verify.env.drift' "$record" \
    && ok 'environment drift row present' \
    || not_ok 'drift row missing'

# ---------------------------------------------------------------------------
# GLIBCXX byte-presence proxy: fixture library with/without the symbol.
# ============================================================================
p_sym="$work/prefix-sym"
mkdir -p "$p_sym/glibc/lib" "$p_sym/glibc/bin"
printf 'GLIBCXX_3.4.30\nGLIBCXX_3.4.25\nGLIBCXX_3.4\n' > "$p_sym/glibc/lib/libstdc++.so.6.0.34"
ln -sf libstdc++.so.6.0.34 "$p_sym/glibc/lib/libstdc++.so.6"
: > "$p_sym/glibc/lib/ld-linux-aarch64.so.1"; chmod 755 "$p_sym/glibc/lib/ld-linux-aarch64.so.1"
mkdir -p "$p_sym/glibc/bin"
printf '#!/bin/sh\necho "glibc 2.44-0"\n' > "$p_sym/glibc/bin/getconf"; chmod 755 "$p_sym/glibc/bin/getconf"
printf '#!/bin/sh\necho "patchelf 0.19.1"\n' > "$p_sym/glibc/bin/patchelf"; chmod 755 "$p_sym/glibc/bin/patchelf"
record="$work/rec-sym"
: > "$record"
HOME="$work/home-sym" PREFIX="$p_sym" tvr_runtime_verify_collect "$record" || true
[ "$(row runtime.verify.libstdcxx)" = 'PASS' ] \
    && ok 'libstdc++ byte-presence: symbol chain satisfied (3.4.30 defines 3.4.25)' \
    || not_ok "libstdcxx with symbol: $(row runtime.verify.libstdcxx)"

p_nosym="$work/prefix-nosym"
mkdir -p "$p_nosym/glibc/lib"
printf 'GLIBCXX_3.4.19\n' > "$p_nosym/glibc/lib/libstdc++.so.6"
record="$work/rec-nosym"
: > "$record"
HOME="$work/home-nosym" PREFIX="$p_nosym" tvr_runtime_verify_collect "$record" || true
[ "$(row runtime.verify.libstdcxx)" = 'FAIL' ] \
    && ok 'libstdc++ byte-presence: older-only symbol chain fails closed' \
    || not_ok "libstdcxx without symbol: $(row runtime.verify.libstdcxx)"

# ---------------------------------------------------------------------------
# Integration-level: the REAL runtime on this device (guarded SKIP).
# Skipped automatically when the isolated glibc runtime is absent so the
# suite stays green on targets without it (docs/TESTING.md §6).
# ============================================================================
if [ -f "${PREFIX:-}/glibc/lib/ld-linux-aarch64.so.1" ]; then
    record="$work/rec-real"
    : > "$record"
    tvr_runtime_verify_collect "$record" || true
    [ "$(row runtime.verify.loader)" = 'PASS' ] \
        && ok 'integration: real loader detected' \
        || not_ok "integration loader: $(row runtime.verify.loader)"
    v=$(row runtime.verify.glibc.version)
    case $v in
        PASS) ok 'integration: glibc version reported through the scoped loader' ;;
        *) not_ok "integration glibc.version: $v" ;;
    esac
    # Spot-check the version against the R-02 minimum on this device.
    gv=$(awk -F'\t' '$1=="runtime.verify.glibc.version"{print $5}' "$record" | sed 's/.*version=//')
    if tvr_runtime_version_ge "$gv" 2.28; then
        ok "integration: device glibc ($gv) satisfies >= 2.28"
    else
        not_ok "integration: device glibc ($gv) below the R-02 minimum"
    fi
    [ "$(row runtime.verify.env.drift)" != 'FAIL' ] \
        && ok 'integration: no environment drift on this device' \
        || not_ok 'integration: environment drift detected'
else
    printf 'skip integration verify rows (no isolated glibc runtime on this target)\n'
fi

# ---------------------------------------------------------------------------
# Scoped invocation never leaks: the env -u LD_PRELOAD funnel is per-child.
# ============================================================================
ld_before=${LD_PRELOAD:-}
loader_probe="${PREFIX:-}/glibc/lib/ld-linux-aarch64.so.1"
if [ -f "$loader_probe" ] && [ -f "${PREFIX:-}/glibc/bin/getconf" ]; then
    out=$(tvr_runtime_loader_env "$loader_probe" "${PREFIX:-}/glibc/lib" "${PREFIX:-}/glibc/bin/getconf" GNU_LIBC_VERSION 2>/dev/null)
    case $out in
        glibc\ *) ok "scoped loader invocation works ($out)" ;;
        *) not_ok "scoped loader invocation failed: ${out:-<empty>}" ;;
    esac
    [ "${LD_PRELOAD:-}" = "$ld_before" ] \
        && ok 'scoped invocation leaves the session LD_PRELOAD untouched' \
        || not_ok 'scoped invocation modified the session environment'
else
    printf 'skip scoped-loader probe (no isolated runtime on this target)\n'
fi

printf 'verify: %s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
