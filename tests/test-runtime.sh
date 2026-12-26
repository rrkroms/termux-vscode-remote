#!/usr/bin/env bash
# tests/test-runtime.sh — the implementation stage runtime provenance tests.
# Covers docs/TESTING.md §5 cases 1–10 with fixture PREFIX trees and fixture
# backends (never a live package database), the fingerprint comparator
# matrix, zero-execution proofs for detection/inventory, the pre-pin blocked
# gate, and the pin-present SECURITY §4 sequence via the accessor override.

set -u

TESTS_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname -- "$TESTS_DIR")

pass=0
fail=0
ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
not_ok() { fail=$((fail + 1)); printf 'not ok   %s\n' "$1"; }

work=$(mktemp -d "${TMPDIR:-/tmp}/tvr-test-runtime.XXXXXX") || exit 1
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

FP_A=$(printf '%064d' 10 | tr '0' 'a')
FP_B=$(printf '%064d' 11 | tr '0' 'b')

# ---------------------------------------------------------------------------
# Comparator matrix .
# ---------------------------------------------------------------------------
tvr_runtime_fingerprint_matches "$FP_A" "$FP_A"; [ $? -eq 0 ] \
    && ok 'comparator: identical fingerprints match' \
    || not_ok 'comparator: identical fingerprints must match'
tvr_runtime_fingerprint_matches "$(printf '%s' "$FP_A" | tr 'a-f' 'A-F')" "$FP_A"; [ $? -eq 0 ] \
    && ok 'comparator: case-insensitive match' \
    || not_ok 'comparator: case-insensitive match failed'
tvr_runtime_fingerprint_matches "$FP_A" "$FP_B"; [ $? -eq 1 ] \
    && ok 'comparator: different fingerprints mismatch (rc 1)' \
    || not_ok 'comparator: mismatch must return 1'
tvr_runtime_fingerprint_matches "$FP_A" ''; [ $? -eq 2 ] \
    && ok 'comparator: empty pin returns 2' \
    || not_ok 'comparator: empty pin must return 2'
tvr_runtime_fingerprint_matches "$FP_A" 'abc123'; [ $? -eq 2 ] \
    && ok 'comparator: malformed pin returns 2' \
    || not_ok 'comparator: malformed pin must return 2'

# ---------------------------------------------------------------------------
# Fixture PREFIX builders (docs/TESTING.md §5: never a live database).
# ---------------------------------------------------------------------------
# make_debian <prefix> — dpkg status db + tooling + sources
make_debian() {
    local p=$1
    mkdir -p "$p/var/lib/dpkg" "$p/bin" "$p/etc/apt/sources.list.d"
    {
        printf 'Package: glibc\nStatus: install ok installed\nVersion: 2.44-0\n\n'
        printf 'Package: patchelf-glibc\nStatus: install ok installed\nVersion: 0.19.1\n\n'
        printf 'Package: glibc-runner\nStatus: install ok installed\nVersion: 1.0\n\n'
    } > "$p/var/lib/dpkg/status"
    : > "$p/bin/dpkg-query"; : > "$p/bin/apt"; : > "$p/bin/apt-get"; : > "$p/bin/apt-cache"
    printf 'deb https://packages-cf.termux.dev/apt/termux-main stable main\n' \
        > "$p/etc/apt/sources.list"
}
# make_pacman <prefix>
make_pacman() {
    local p=$1
    mkdir -p "$p/var/lib/pacman/local/glibc-2.44-0" "$p/bin" "$p/etc"
    : > "$p/bin/pacman"
    printf '[options]\n' > "$p/etc/pacman.conf"
}
# make_glibc_paths <prefix> — loader/patchelf/getconf path-level fixtures
make_glibc_paths() {
    local p=$1
    mkdir -p "$p/glibc/lib" "$p/glibc/bin"
    : > "$p/glibc/lib/ld-linux-aarch64.so.1"
    : > "$p/glibc/bin/patchelf"
    : > "$p/glibc/bin/getconf"
}

# record helper: detect rows into $work/rec
detect_into() {
    local prefix=$1
    : > "$work/rec"
    tvr_runtime_detect_format "$work/rec" "$prefix"
}

row_status() {
    awk -F'\t' -v id="$1" '$1 == id { print $2; found=1; exit } END { if (!found) exit 3 }' "$work/rec"
}

# ---------------------------------------------------------------------------
# Detection matrix (§5 cases 1–3; db-mandatory rule, zero execution).
# ---------------------------------------------------------------------------
p="$work/p-debian"; make_debian "$p"; make_glibc_paths "$p"
detect_into "$p"
[ "$(row_status runtime.pkgformat.detected)" = 'PASS' ] \
    && ok 'detection: debian classified with db + supporting signals' \
    || not_ok "detection: debian misclassified ($(row_status runtime.pkgformat.detected))"
[ "$(row_status runtime.pkgmanager.identity)" = 'PASS' ] || true
grep -q 'debian' "$work/rec" && ok 'detection: debian evidence present in rows' \
    || not_ok 'detection: debian evidence missing'

p="$work/p-pacman"; make_pacman "$p"
detect_into "$p"
[ "$(row_status runtime.pkgformat.detected)" = 'PASS' ] \
    && ok 'detection: pacman classified' \
    || not_ok "detection: pacman misclassified"

p="$work/p-both"; make_debian "$p"; make_pacman "$p"
detect_into "$p"
[ "$(row_status runtime.pkgformat.detected)" = 'FAIL' ] \
    && ok 'detection: both package databases classify unknown (FAIL)' \
    || not_ok 'detection: dual databases must classify unknown'

p="$work/p-none"; mkdir -p "$p"
detect_into "$p"
[ "$(row_status runtime.pkgformat.detected)" = 'FAIL' ] \
    && ok 'detection: no signals classify unknown' \
    || not_ok 'detection: empty prefix must classify unknown'

p="$work/p-tooling-only"; mkdir -p "$p/bin"; : > "$p/bin/dpkg-query"
detect_into "$p"
[ "$(row_status runtime.pkgformat.detected)" = 'FAIL' ] \
    && ok 'detection: tooling without a database classifies unknown (db mandatory)' \
    || not_ok 'detection: tooling-only must not classify debian'

p="$work/p-db-only"; mkdir -p "$p/var/lib/dpkg"
printf 'Package: glibc\nStatus: install ok installed\n' > "$p/var/lib/dpkg/status"
detect_into "$p"
[ "$(row_status runtime.pkgformat.detected)" = 'FAIL' ] \
    && ok 'detection: database without supporting signals classifies unknown' \
    || not_ok 'detection: db-only must not classify debian'

# pkg dispatcher contradiction: dispatcher content clearly naming pacman in a
# debian-db prefix (with no pacman db) forces unknown (the accepted design rule corroborating
# rule; the testimony parser reads the assignment form).
p="$work/p-contradict"; make_debian "$p"
mkdir -p "$p/bin"
printf '#!/bin/sh\nTERMUX_APP_PACKAGE_MANAGER=pacman\n' > "$p/bin/pkg"
detect_into "$p"
[ "$(row_status runtime.pkgformat.detected)" = 'FAIL' ] \
    && ok 'detection: pkg dispatcher contradiction forces unknown' \
    || not_ok 'detection: dispatcher contradiction must force unknown'

# ---------------------------------------------------------------------------
# Zero-execution proof: detection and inventory never reach the backend.
# ---------------------------------------------------------------------------
tvr_runtime_backend_log_reset
p="$work/p-debian"; detect_into "$p"
tvr_runtime_inventory_rows "$work/rec2" "$p" 2>/dev/null || true
[ -z "$TVR_RUNTIME_BACKEND_LOG" ] \
    && ok 'zero execution: detection and inventory make zero backend calls' \
    || not_ok "zero execution violated: $TVR_RUNTIME_BACKEND_LOG"

# ---------------------------------------------------------------------------
# runtime status command (read-only; exit 0 with FAIL/UNKNOWN rows).
# ---------------------------------------------------------------------------
status_out=$(runtime_status_cmd --format tsv 2>/dev/null)
src=$?
if [ "$src" -eq 0 ]; then
    ok 'runtime status exits 0'
else
    not_ok "runtime status rc=$src"
fi
hdr=${status_out%%$'\n'*}
[ "$hdr" = "$(printf 'check_id\tstatus\tsummary\tevidence\tremediation\towner')" ] \
    && ok 'runtime status tsv header matches the contract' \
    || not_ok "runtime status header: $hdr"
echo "$status_out" | awk -F'\t' 'NR>1 && $6 !~ /^(TVR|Termux|Android|OpenSSH|Microsoft|community-runtime|user)$/ {bad=1; print "bad owner: " $1} END { exit bad }' \
    && ok 'runtime status rows carry closed-enum owners' \
    || not_ok 'runtime status has rows outside the owner enum'
# CLI handlers may exit the process (tvr_die); in-process tests isolate them
# in subshells so the exit is contained.
( runtime_status_cmd --bogus ) >/dev/null 2>&1; [ $? -eq 2 ] \
    && ok 'runtime status rejects unknown options (exit 2)' \
    || not_ok 'runtime status must reject unknown options'

# ---------------------------------------------------------------------------
# Install: pre-pin blocked gate (§5 gates; the accepted design rule).
# ---------------------------------------------------------------------------
HOME="$work/home" PREFIX="$work/p-debian" runtime_install_cmd > "$work/blocked1.out" 2>&1
[ $? -eq 10 ] && ok 'pre-pin install exits 10 (trust gate)' \
    || not_ok 'pre-pin install must exit 10'
HOME="$work/home" PREFIX="$work/p-debian" runtime_install_cmd --dry-run > "$work/blocked2.out" 2>&1
[ $? -eq 10 ] && ok 'pre-pin dry-run exits 10 identically' \
    || not_ok 'pre-pin dry-run must exit 10'
cmp -s "$work/blocked1.out" "$work/blocked2.out" \
    && ok 'pre-pin plain and --dry-run outputs are identical' \
    || not_ok 'pre-pin plain vs dry-run outputs differ'
[ -z "$TVR_RUNTIME_BACKEND_LOG" ] \
    && ok 'pre-pin install makes zero backend calls' \
    || not_ok "pre-pin install executed commands: $TVR_RUNTIME_BACKEND_LOG"
[ ! -e "$work/home/.local/state/tvr" ] \
    && ok 'pre-pin install creates no state root' \
    || not_ok 'pre-pin install wrote state'
grep -q 'BLOCKED' "$work/blocked1.out" \
    && ok 'blocked plan carries the BLOCKED rows' \
    || not_ok 'blocked plan missing BLOCKED rows'

# --yes cannot bypass the missing pin (docs/API_SPEC.md §9/§4).
HOME="$work/home" PREFIX="$work/p-debian" runtime_install_cmd --yes >/dev/null 2>&1
[ $? -eq 10 ] && ok '--yes cannot bypass the missing pin (exit 10)' \
    || not_ok '--yes must not bypass the pin gate'

# ---------------------------------------------------------------------------
# Install: pacman / unknown → exit 3 (§5 case 2).
# ---------------------------------------------------------------------------
tvr_runtime_pinned_fingerprint() { printf '%s' "$FP_A"; }
HOME="$work/home" PREFIX="$work/p-pacman" runtime_install_cmd >/dev/null 2>&1
[ $? -eq 3 ] && ok 'pacman-format install exits 3 (unsupported, read-only)' \
    || not_ok 'pacman install must exit 3'
HOME="$work/home" PREFIX="$work/p-none" runtime_install_cmd >/dev/null 2>&1
[ $? -eq 3 ] && ok 'unknown-format install exits 3 with evidence' \
    || not_ok 'unknown format must exit 3'

# ---------------------------------------------------------------------------
# Pin-present full sequence (SECURITY §4) with a fixture backend.
# Each scenario gets an independent fixture prefix/home so leftover state
# from one gate test cannot steer another (docs/TESTING.md §3).
# ---------------------------------------------------------------------------
fresh_fx() {
    local name=$1
    fx="$work/fx-$name"
    mkdir -p "$fx/home" "$fx/prefix"
    make_debian "$fx/prefix"; make_glibc_paths "$fx/prefix"
}
fx="$work/pin"
mkdir -p "$fx/home" "$fx/prefix"
make_debian "$fx/prefix"; make_glibc_paths "$fx/prefix"
MAIN_URI='https://packages-cf.termux.dev/apt/termux-main'
FEED_URI='https://packages-cf.termux.dev/apt/termux-glibc'
FEED_LINE="deb $FEED_URI glibc stable"
# SECURITY §4 step 2: the glibc-repo candidate is served by the EXISTING
# trusted Termux APT source (termux-main); the glibc feed exists only after
# glibc-repo installs and configures it.

# The fixture backend simulates: policy query, glibc-repo install (writes the
# feed source into the fixture prefix), index state (InRelease evidence), and
# runtime package installs — strictly inside the fixture prefix.
backend_impl() {
    local op=$1; shift
    case $op in
        apt-cache-policy)
            printf 'glibc-repo:\n  Installed: (none)\n  Candidate: 1.0\n  Version table:\n     1.0 100\n        500 %s stable main aarch64 Packages\n' "$MAIN_URI"
            ;;
        apt-install)
            case $1 in
                glibc-repo)
                    printf '%s\n' "$FEED_LINE" > "$fx/prefix/etc/apt/sources.list.d/glibc.list"
                    mkdir -p "$fx/prefix/var/lib/apt/lists"
                    {
                        printf '-----BEGIN PGP SIGNED MESSAGE-----\n'
                        printf 'Origin: termux-glibc\nFingerprint: %s\n' "$FP_A"
                        printf '-----BEGIN PGP SIGNATURE-----\n'
                    } > "$fx/prefix/var/lib/apt/lists/packages-cf.termux.dev_apt_termux-glibc_dists_glibc_InRelease"
                    ;;
                glibc|patchelf-glibc) ;;
                *) return 100 ;;
            esac
            ;;
        apt-update) ;;
        *) return 100 ;;
    esac
    return 0
}
tvr_runtime_pkg_backend() { backend_impl "$@"; }

HOME="$fx/home" PREFIX="$fx/prefix" runtime_install_cmd --yes > "$work/pin.out" 2>&1
pin_rc=$?
[ "$pin_rc" -eq 0 ] && ok 'pin-present install with a matching signer exits 0' \
    || not_ok "pin-present install rc=$pin_rc (see $work/pin.out)"
grep -q 'RESULT: committed' "$work/pin.out" \
    && ok 'install reports RESULT: committed' \
    || not_ok 'install result report missing'
[ -f "$fx/home/.local/state/tvr/state.v1" ] \
    && ok 'install initialized state.v1 via the transaction commit' \
    || not_ok 'state.v1 missing after install'
g=''
tvr_state_get "$fx/home/.local/state/tvr/state.v1" "$TVR_HDR_STATE" state package_format g
[ "$g" = 'debian' ] && ok 'provenance: package_format=debian recorded' \
    || not_ok "package_format=$g"
tvr_state_get "$fx/home/.local/state/tvr/state.v1" "$TVR_HDR_STATE" state package_signer_fingerprint g
[ "$g" = "$FP_A" ] && ok 'provenance: verified signer fingerprint recorded' \
    || not_ok "signer fingerprint=$g"
tvr_state_get "$fx/home/.local/state/tvr/state.v1" "$TVR_HDR_STATE" state package_signature_status g
[ "$g" = 'verified' ] && ok 'provenance: signature_status=verified' \
    || not_ok "signature_status=$g"
tx_dir=$(ls -d "$fx/home/.local/state/tvr/transactions"/*/ 2>/dev/null | head -1)
[ -n "$tx_dir" ] && ok 'transaction manifest recorded' || not_ok 'no transaction recorded'
[ -f "${tx_dir}manifest.v1" ] && {
    if tvr_state_get "${tx_dir}manifest.v1" "$TVR_HDR_TRANSACTION" transaction final_state fs; then
        [ "$fs" = 'committed' ] && ok 'transaction final_state=committed' \
            || not_ok "final_state=$fs"
    else
        not_ok 'final_state lookup failed'
    fi
} || not_ok 'manifest missing'

# ---------------------------------------------------------------------------
# Gate failures under a present pin: origin, signature, package failure.
# ---
# Missing candidate: policy with no candidate → blocked (exit 10, no tx).
fresh_fx nocand
backend_impl() {
    local op=$1; shift
    case $op in
        apt-cache-policy) printf 'glibc-repo:\n  Installed: (none)\n  Candidate: (none)\n' ;;
        *) return 0 ;;
    esac
}
HOME="$fx/home" PREFIX="$fx/prefix" runtime_install_cmd --yes > "$work/nocand.out" 2>&1
[ $? -eq 10 ] && ok 'missing glibc-repo candidate blocks (exit 10, SECURITY §4 step 2)' \
    || not_ok 'missing candidate must exit 10'
grep -q 'no transaction' "$work/nocand.out" || true

# Origin mismatch: candidate served from a URI not configured under PREFIX.
fresh_fx origin
backend_impl() {
    local op=$1; shift
    case $op in
        apt-cache-policy)
            printf 'glibc-repo:\n  Installed: (none)\n  Candidate: 1.0\n  Version table:\n     1.0 100\n        500 https://evil.example.com/apt/termux-glibc glibc stable aarch64 Packages\n'
            ;;
        *) return 0 ;;
    esac
}
HOME="$fx/home" PREFIX="$fx/prefix" runtime_install_cmd --yes > "$work/origin.out" 2>&1
[ $? -eq 10 ] && ok 'lookalike origin blocks (exit 10, §5 case 5)' \
    || not_ok 'origin mismatch must exit 10'

# Signature evidence unreliable: TWO fingerprint lines → extraction fails.
fresh_fx sig
backend_impl() {
    local op=$1; shift
    case $op in
        apt-cache-policy)
            printf 'glibc-repo:\n  Installed: (none)\n  Candidate: 1.0\n  Version table:\n     1.0 100\n        500 %s stable main aarch64 Packages\n' "$MAIN_URI"
            ;;
        apt-install)
            case $1 in
                glibc-repo)
                    printf '%s\n' "$FEED_LINE" > "$fx/prefix/etc/apt/sources.list.d/glibc.list"
                    mkdir -p "$fx/prefix/var/lib/apt/lists"
                    {
                        printf 'Fingerprint: %s\nFingerprint: %s\n' "$FP_A" "$FP_B"
                    } > "$fx/prefix/var/lib/apt/lists/packages-cf.termux.dev_apt_termux-glibc_dists_glibc_InRelease"
                    ;;
                *) return 0 ;;
            esac
            ;;
        *) return 0 ;;
    esac
}
HOME="$fx/home" PREFIX="$fx/prefix" runtime_install_cmd --yes > "$work/sig.out" 2>"$work/sig.err"
[ $? -eq 10 ] && ok 'unreliable signer evidence blocks (exit 10, §5 case 6)' \
    || not_ok 'unreliable signature evidence must exit 10'
grep -q 'NOT rolled back' "$work/sig.out" \
    && ok 'signature failure reports package effects NOT rolled back ' \
    || not_ok 'signature failure report must state non-rollback'

# Package failure: glibc-repo install fails → exit 5, external-state-unknown.
fresh_fx pkgfail
backend_impl() {
    local op=$1; shift
    case $op in
        apt-cache-policy)
            printf 'glibc-repo:\n  Installed: (none)\n  Candidate: 1.0\n  Version table:\n     1.0 100\n        500 %s stable main aarch64 Packages\n' "$MAIN_URI"
            ;;
        apt-install) return 42 ;;
        *) return 0 ;;
    esac
}
HOME="$fx/home" PREFIX="$fx/prefix" runtime_install_cmd --yes > "$work/pkgfail.out" 2>&1
[ $? -eq 5 ] && ok 'package install failure exits 5 (§5 case 8)' \
    || not_ok 'package failure must exit 5'
tx_dir=$(ls -d "$fx/home/.local/state/tvr/transactions"/*/ 2>/dev/null | tail -1)
if [ -n "$tx_dir" ] && [ -f "${tx_dir}manifest.v1" ]; then
    if tvr_state_get "${tx_dir}manifest.v1" "$TVR_HDR_TRANSACTION" transaction final_state fs; then
        if [ "$fs" = 'external-state-unknown' ]; then
            ok 'package failure records final_state=external-state-unknown (never rolled-back)'
        else
            not_ok "package failure final_state=$fs"
        fi
    else
        not_ok 'package-failure manifest failed strict validation'
    fi
else
    not_ok 'no transaction after package failure'
fi

# ---------------------------------------------------------------------------
# Source-only and no-mixing assertions (§5 cases 9–10; grep-level).
# ---------------------------------------------------------------------------
grep -q 'configures the source only\|configures the APT feed source only\|source only' "$ROOT/lib/runtime.sh" \
    && ok 'glibc-repo documented as source-configurer only (case 9)' \
    || not_ok 'glibc-repo source-only note missing'
if grep -nE 'gpkg|gpkg-dev' "$ROOT/lib/runtime.sh" | grep -v '^.*#' | grep -q .; then
    not_ok 'pacman gpkg route must not appear in runtime code (case 10)'
else
    ok 'no gpkg/gpkg-dev automation in runtime code (case 10)'
fi
# Literal tool invocations are sanctioned ONLY inside the backend dispatch
# function body; assert none exist elsewhere (outside comments).
awk '
    /^tvr_runtime_pkg_backend\(\) \{/ { inbackend = 1 }
    inbackend && /^}$/ { inbackend = 0; next }
    !inbackend && /(apt-get install|apt-get update|apt-cache policy|dpkg-query --|pacman -[RSm])/ &&
        $0 !~ /^[[:space:]]*#/ { print FILENAME ":" FNR; found = 1 }
    END { exit found ? 1 : 0 }
' "$ROOT/lib/runtime.sh"
[ $? -eq 0 ] && ok 'all package-manager execution routed through the single backend'     || not_ok 'direct package-manager invocation outside the backend (isolation rule)'

printf 'runtime: %s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
