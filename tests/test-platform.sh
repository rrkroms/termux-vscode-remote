#!/usr/bin/env bash
# tests/test-platform.sh — P1 platform detection tests.
#
# Covers docs/TESTING.md §4 rows "Platform detection" and "Utility probes"
# and
# build fake HOME/PREFIX trees under a throwaway root and run
# `tvr status` end to end. The detector must only read under the PREFIX/HOME
# passed via the environment — proven by the plain (non-Termux) fixture,
# where an SSH-config PASS would prove the detector wrongly read the real
# $PREFIX — and by before/after file-count snapshots of the fake trees.
# The real $HOME, $PREFIX/etc, package databases and daemons are never
# touched; the repository root is never used as a workspace.

set -u

TESTS_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname -- "$TESTS_DIR")
TVR="$ROOT/tvr"

pass=0
fail=0

ok() {
    pass=$((pass + 1))
    printf 'ok   %s\n' "$1"
}

not_ok() {
    fail=$((fail + 1))
    printf 'not ok   %s\n' "$1"
}

work=$(mktemp -d "${TMPDIR:-/tmp}/tvr-test-platform.XXXXXX") || exit 1
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work/tmpdir" "$work/empty-bin"

# Helper modules for direct unit tests of the classification helpers
# (pure definitions; sourcing has no side effects).
# shellcheck source=lib/common.sh
. "$ROOT/lib/common.sh"
# shellcheck source=lib/platform.sh
. "$ROOT/lib/platform.sh"

# ---------------------------------------------------------------------------
# Status-run helpers. A "-" sentinel means the variable is removed from the
# child environment (env -u). TMPDIR always points inside $work so TVR's
# throwaway check record can never land in a fake HOME/PREFIX or /tmp.
# out/rc are set for the row helpers below.
# ---------------------------------------------------------------------------
run_status() {
    local home=$1 prefix=$2 tvv=$3
    shift 3
    # Termux coreutils env does not permute options: every option must be
    # emitted before the first NAME=VALUE assignment (verified on this
    # target during test authoring).
    local env_cmd=(env)
    if [ "$home" = '-' ]; then
        env_cmd+=(-u HOME)
    fi
    if [ "$prefix" = '-' ]; then
        env_cmd+=(-u PREFIX)
    fi
    if [ "$tvv" = '-' ]; then
        env_cmd+=(-u TERMUX_VERSION)
    fi
    env_cmd+=("TMPDIR=$work/tmpdir")
    if [ "$home" != '-' ]; then
        env_cmd+=("HOME=$home")
    fi
    if [ "$prefix" != '-' ]; then
        env_cmd+=("PREFIX=$prefix")
    fi
    if [ "$tvv" != '-' ]; then
        env_cmd+=("TERMUX_VERSION=$tvv")
    fi
    out=$("${env_cmd[@]}" "$TVR" "$@" 2>/dev/null)
    rc=$?
}

# row_field <check_id> <field-1..6> — from the tsv in $out.
row_field() {
    printf '%s\n' "$out" | awk -F "$(printf '\t')" -v id="$1" -v f="$2" \
        '$1 == id { print $f; found=1; exit } END { if (!found) exit 3 }'
}

expect_rc() {
    if [ "$rc" -eq "$1" ]; then
        ok "$2"
    else
        not_ok "$2 (rc=$rc, expected $1)"
    fi
}

expect_row() {
    local got
    got=$(row_field "$1" 2) || got='<row-missing>'
    if [ "$got" = "$2" ]; then
        ok "$3"
    else
        not_ok "$3 (status: $got, expected $2)"
    fi
}

expect_evidence() {
    local got
    got=$(row_field "$1" 4 2>/dev/null) || got='<row-missing>'
    if [ "$got" = "$2" ]; then
        ok "$3"
    else
        not_ok "$3 (evidence: $got, expected $2)"
    fi
}

# check_hygiene <desc> — every tsv row in $out: 6 fields, known status,
# non-empty check_id/summary/remediation, known owner.
check_hygiene() {
    local problems
    problems=$(printf '%s\n' "$out" | awk -F "$(printf '\t')" '
        NR == 1 {
            if (NF != 6) { print "header has " NF " fields"; bad = 1 }
            next
        }
        NF != 6 { print "line " NR ": " NF " fields"; bad = 1; next }
        $1 == "" { print "line " NR ": empty check_id"; bad = 1 }
        $2 !~ /^(PASS|WARN|FAIL|UNKNOWN|SKIP)$/ { print "line " NR ": bad status " $2; bad = 1 }
        $3 == "" { print "line " NR ": empty summary"; bad = 1 }
        $5 == "" { print "line " NR ": empty remediation"; bad = 1 }
        $6 !~ /^(TVR|Termux|OpenSSH|Microsoft|user|community-runtime|Android)$/ { print "line " NR ": bad owner " $6; bad = 1 }
        END { exit bad ? 1 : 0 }' 2>&1)
    if [ -z "$problems" ]; then
        ok "$1"
    else
        not_ok "$1 (problems: $problems)"
    fi
}

# tree_count <path> — file-count snapshot helper.
tree_count() {
    find "$1" 2>/dev/null | wc -l | tr -d ' '
}

# ---------------------------------------------------------------------------
# Fixtures.
#   plain  : HOME/PREFIX pointing at an empty temp tree (non-Termux sim)
#   termux : fake PREFIX carrying exactly the markers the detector uses,
#            fake HOME with a two-child .vscode-server tree
# ---------------------------------------------------------------------------
mkdir -p "$work/plain/home" "$work/plain/prefix"
mkdir -p "$work/termux/home/.vscode-server/bin" \
         "$work/termux/home/.vscode-server/cli" \
         "$work/termux/prefix/bin" \
         "$work/termux/prefix/etc/termux" \
         "$work/termux/prefix/etc/ssh/sshd_config.d"
: > "$work/termux/prefix/bin/pkg"
: > "$work/termux/prefix/etc/ssh/sshd_config"

# ---------------------------------------------------------------------------
# TSV contract header (docs/API_SPEC.md §6).
# ---------------------------------------------------------------------------
run_status "$work/termux/home" "$work/termux/prefix" '0.0.0-fixture' status --format tsv
tsv_header=${out%%$'\n'*}
expected_header=$(printf 'check_id\tstatus\tsummary\tevidence\tremediation\towner')
if [ "$tsv_header" = "$expected_header" ]; then
    ok 'tsv header equals the contract header'
else
    not_ok "tsv header mismatch (got: $tsv_header)"
fi
expect_rc 0 'termux-sim status --format tsv exits 0 (read-only diagnostics)'

# All 20 required check rows are present, in a stable order (11 platform
# rows, 7 live the implementation stage runtime rows, 2 remaining state placeholders).
expected_order='platform.termux.detected platform.home.valid platform.prefix.valid platform.arch.supported platform.bash.version platform.ssh.config.present platform.server.root.present platform.root.status platform.storage.available platform.android.api platform.termux.version runtime.pkgformat.detected runtime.pkgmanager.identity runtime.pkgformat.signals runtime.glibc.packages runtime.loader.path runtime.patchelf.path runtime.getconf.path state.runtime.status state.ssh.status state.last.transaction'
actual_order=$(printf '%s\n' "$out" | awk -F "$(printf '\t')" 'NR > 1 { printf "%s ", $1 } END { printf "\n" }' | tr -d '\n')
if [ "$actual_order" = "$expected_order " ]; then
    ok 'all 20 checks emitted in the documented stable order'
else
    not_ok "check order/set mismatch (got: $actual_order)"
fi

# ---------------------------------------------------------------------------
# Termux simulation: exactly the signals the detector relies on are crafted
# inside the fake PREFIX, so this also documents the detector's signal set.
# ---------------------------------------------------------------------------
expect_row platform.termux.detected PASS 'termux simulation: platform.termux.detected PASS (two crafted signals)'
expect_row platform.home.valid PASS 'termux simulation: platform.home.valid PASS'
expect_row platform.prefix.valid PASS 'termux simulation: platform.prefix.valid PASS'
expect_row platform.ssh.config.present PASS 'termux simulation: platform.ssh.config.present PASS (both paths crafted)'
expect_row platform.server.root.present PASS 'termux simulation: platform.server.root.present PASS'
expect_evidence platform.server.root.present 'child_dirs=2' 'termux simulation: server-root evidence counts 2 direct child directories'

# Arch row must agree with the classification helper for the real uname.
machine=$(uname -m 2>/dev/null)
expected_arch_status=$(tvr_platform_arch_classify "$machine")
case $expected_arch_status in
    pass) expected_arch_status=PASS ;;
    warn) expected_arch_status=WARN ;;
    *)    expected_arch_status=FAIL ;;
esac
expect_row platform.arch.supported "$expected_arch_status" 'termux simulation: arch row agrees with the classifier for the real uname'

# Bash row agrees with the baseline helper.
if tvr_platform_bash_ok; then
    expected_bash_status=PASS
else
    expected_bash_status=FAIL
fi
expect_row platform.bash.version "$expected_bash_status" 'termux simulation: bash row agrees with the baseline helper'

# Deferred checks keep their documented statuses.
# Root status is now a real conservative check: the test process runs as the
# normal (non-root) Termux user, so PASS is expected in every simulation.
expect_row platform.storage.available UNKNOWN 'termux simulation: storage check deferred as UNKNOWN'
expect_row platform.android.api UNKNOWN 'termux simulation: android.api check deferred as UNKNOWN'
expect_row platform.termux.version SKIP 'termux simulation: termux.version deferred as SKIP (signal used for detection)'
expect_row platform.root.status PASS 'termux simulation: root.status PASS (normal non-root Termux user)'

# the implementation stage runtime rows are live: the fake PREFIX carries no package
# database, so the db-mandatory detection rule classifies unknown (FAIL)
# and every inventory row reports absent (docs/API_SPEC.md §4).
expect_row runtime.pkgformat.detected FAIL 'termux simulation: package format unknown without a package db (FAIL)'
expect_row runtime.pkgmanager.identity FAIL 'termux simulation: package manager identity unknown (FAIL)'
expect_row runtime.glibc.packages WARN 'termux simulation: no glibc packages present (WARN, normal pre-setup)'
# State-area placeholder rows keep their documented statuses
#.
expect_row state.runtime.status UNKNOWN 'termux simulation: runtime.status unverified until the implementation stage (UNKNOWN)'
expect_row state.ssh.status UNKNOWN 'termux simulation: ssh.status placeholder UNKNOWN (P5)'
expect_row state.last.transaction SKIP 'termux simulation: last.transaction placeholder SKIP (P2)'

check_hygiene 'termux-sim tsv rows pass the row-hygiene contract'

# ---------------------------------------------------------------------------
# Zero-write assertions + non-Termux simulation. The plain run and its
# assertions stay adjacent: $out holds the plain run's output while its rows
# are asserted. The Termux-tree snapshot runs last so it cannot clobber $out.
# ---------------------------------------------------------------------------
plain_count_before=$(tree_count "$work/plain")
run_status "$work/plain/home" "$work/plain/prefix" '-' status --format tsv
plain_count_after=$(tree_count "$work/plain")
if [ "$plain_count_before" = "$plain_count_after" ]; then
    ok 'non-Termux run wrote nothing into the fake HOME/PREFIX trees'
else
    not_ok "non-Termux run changed the fake trees ($plain_count_before -> $plain_count_after)"
fi

# Non-Termux simulation: plain temp tree, TERMUX_VERSION unset, no markers.
# Also proves the detector reads only the passed PREFIX: a PASS for
# ssh.config.present here would mean it read the real $PREFIX/etc/ssh.
expect_row platform.termux.detected FAIL 'non-Termux simulation: platform.termux.detected FAIL'
expect_row platform.home.valid PASS 'non-Termux simulation: HOME still validates PASS'
expect_row platform.prefix.valid PASS 'non-Termux simulation: PREFIX still validates PASS'
expect_row platform.ssh.config.present WARN 'non-Termux simulation: ssh config absent in fake PREFIX (WARN, proving the real $PREFIX was not read)'
expect_row platform.server.root.present WARN 'non-Termux simulation: server root absent (WARN)'
expect_rc 0 'non-Termux simulation: status exits 0 with FAIL rows (OBSERVABILITY §6)'
check_hygiene 'non-Termux tsv rows pass the row-hygiene contract'

# Termux-tree zero-write snapshot (deliberately last; see ordering note above).
termux_count_before=$(tree_count "$work/termux")
run_status "$work/termux/home" "$work/termux/prefix" '0.0.0-fixture' status --format tsv
termux_count_after=$(tree_count "$work/termux")
if [ "$termux_count_before" = "$termux_count_after" ]; then
    ok 'termux-sim run wrote nothing into the fake HOME/PREFIX trees'
else
    not_ok "termux-sim run changed the fake trees ($termux_count_before -> $termux_count_after)"
fi

# ---------------------------------------------------------------------------
# Missing $PREFIX (env -u PREFIX).
# ---------------------------------------------------------------------------
run_status "$work/plain/home" '-' '-' status --format tsv
expect_rc 0 'missing PREFIX: status exits 0'
expect_row platform.prefix.valid FAIL 'missing PREFIX: platform.prefix.valid FAIL'
expect_row platform.termux.detected FAIL 'missing PREFIX: platform.termux.detected FAIL (path signals not evaluable)'
expect_row platform.ssh.config.present UNKNOWN 'missing PREFIX: ssh config check UNKNOWN (not evaluable)'
check_hygiene 'missing-PREFIX tsv rows pass the row-hygiene contract'

# PREFIX set to a nonexistent directory.
run_status "$work/plain/home" "$work/no-such-prefix" '0.0.0-fixture' status --format tsv
expect_rc 0 'nonexistent PREFIX dir: status exits 0'
expect_row platform.prefix.valid FAIL 'nonexistent PREFIX dir: platform.prefix.valid FAIL'
expect_row platform.termux.detected FAIL 'nonexistent PREFIX dir: platform.termux.detected FAIL (single signal only)'

# ---------------------------------------------------------------------------
# Missing $HOME (env -u HOME) and unwritable $HOME.
# ---------------------------------------------------------------------------
run_status '-' "$work/plain/prefix" '-' status --format tsv
expect_rc 0 'missing HOME: status exits 0'
expect_row platform.home.valid FAIL 'missing HOME: platform.home.valid FAIL'
expect_row platform.server.root.present UNKNOWN 'missing HOME: server-root check UNKNOWN (not evaluable)'

mkdir -p "$work/plain/home-ro"
chmod 555 "$work/plain/home-ro"
run_status "$work/plain/home-ro" "$work/plain/prefix" '-' status --format tsv
expect_rc 0 'unwritable HOME: status exits 0'
expect_row platform.home.valid FAIL 'unwritable HOME: platform.home.valid FAIL'
expect_evidence platform.home.valid 'home=not-writable' 'unwritable HOME: evidence records the not-writable verdict'
chmod 755 "$work/plain/home-ro"

# ---------------------------------------------------------------------------
# Text and verbose formats run read-only end to end.
# ---------------------------------------------------------------------------
run_status "$work/termux/home" "$work/termux/prefix" '0.0.0-fixture' status --format text
expect_rc 0 'status --format text exits 0'
text_out=$out
if [ -n "$text_out" ]; then
    ok 'status --format text produces output'
else
    not_ok 'status --format text produced no output'
fi
run_status "$work/termux/home" "$work/termux/prefix" '0.0.0-fixture' status --format text --verbose
expect_rc 0 'status --format text --verbose exits 0'

# ---------------------------------------------------------------------------
# Arch classification helper: called directly with fixture input
# (uname cannot be changed in a test;).
# ---------------------------------------------------------------------------
arch_case() {
    local got
    got=$(tvr_platform_arch_classify "$1")
    if [ "$got" = "$2" ]; then
        ok "arch classifier: '$1' -> $2"
    else
        not_ok "arch classifier: '$1' expected $2, got ${got:-<none>}"
    fi
}
arch_case aarch64 pass
arch_case x86_64 warn
arch_case riscv64 warn
arch_case armv7l warn
arch_case xq99-unknown fail
arch_case sparc64 fail
arch_case '' fail

# ---------------------------------------------------------------------------
# Root-classification helper: conservative root detection without any
# privilege escalation ().
# ---------------------------------------------------------------------------
root_case() {
    local got
    got=$(tvr_platform_root_classify "$1")
    if [ "$got" = "$2" ]; then
        ok "root classifier: '$1' -> $2"
    else
        not_ok "root classifier: '$1' expected $2, got ${got:-<none>}"
    fi
}
root_case 65534 pass
root_case 1000 pass
root_case 0 warn
root_case abc unknown
root_case '' unknown

# ---------------------------------------------------------------------------
# Utility-probe helper: ok/missing classification, including a missing-
# command simulation with a restricted PATH in a subshell (parent PATH and
# environment untouched).
# ---------------------------------------------------------------------------
probe_case() {
    local got prc
    got=$(tvr_platform_probe_utility "$1")
    prc=$?
    if [ "$got" = "$2" ] && [ "$prc" -eq "$3" ]; then
        ok "utility probe: '$1' -> $2 (rc $3)"
    else
        not_ok "utility probe: '$1' expected $2/rc $3, got ${got:-<none>}/rc $prc"
    fi
}
probe_case env ok 0
probe_case uname ok 0
probe_case tvr-no-such-cmd-xyz missing 1

restricted=$(
    PATH="$work/empty-bin"
    export PATH
    probe_out=$(tvr_platform_probe_utility ls)
    probe_rc=$?
    printf '%s/%s' "$probe_out" "$probe_rc"
)
case $restricted in
    'missing/1')
        ok 'utility probe: missing-command simulation under restricted PATH -> missing'
        ;;
    *)
        not_ok "utility probe: restricted-PATH simulation unexpected (got: $restricted)"
        ;;
esac

printf 'platform: %s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
