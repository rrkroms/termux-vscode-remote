#!/usr/bin/env bash
# tests/test-toolchain.sh — P0 toolchain probe harness.
#
# Covers docs/TESTING.md §2 and
# assertions for the exact Termux tool behaviors TVR depends on. All writes
# go ONLY inside a tvr_make_temp_root throwaway directory (docs/TESTING.md
# §3); the real $HOME, $PREFIX/etc, package databases, daemons and the
# repository root are never touched. ps is invoked read-only; sshd and pkg
# are existence-probed only, never invoked.
#
# The concurrent mkdir race itself is not asserted deterministically here;
# the exclusive-create semantics of mkdir on an existing name are asserted
# sequentially and labeled as such.

set -u

TESTS_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname -- "$TESTS_DIR")

# Reuse the production throwaway-root helper.
# shellcheck source=lib/common.sh
. "$ROOT/lib/common.sh"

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

warn_line() {
    printf 'warn %s\n' "$1"
}

temp_root=$(tvr_make_temp_root) || {
    printf 'not ok   toolchain harness could not create a throwaway temp root\n'
    exit 1
}
tvr_register_cleanup "$temp_root"
trap 'tvr_run_cleanup' EXIT

tmp=$temp_root

# ---------------------------------------------------------------------------
# stat -c '%a' works on a file this harness creates; mode round-trips.
# ---------------------------------------------------------------------------
mode_file=$tmp/stat-probe
: > "$mode_file"
chmod 644 "$mode_file"
mode_a=$(stat -c '%a' "$mode_file" 2>/dev/null)
if [ "$mode_a" = '644' ]; then
    ok "stat -c '%a' reports the chmod'd file mode (644)"
else
    not_ok "stat -c '%a' unexpected for mode 644 (got: ${mode_a:-<none>})"
fi
chmod 600 "$mode_file"
mode_b=$(stat -c '%a' "$mode_file" 2>/dev/null)
if [ "$mode_b" = '600' ]; then
    ok "chmod mode round-trips through stat -c (600)"
else
    not_ok "chmod/stat -c mode round-trip failed (got: ${mode_b:-<none>})"
fi

# ---------------------------------------------------------------------------
# readlink -f resolves a symlink and this script's own path.
# ---------------------------------------------------------------------------
printf 'link-target' > "$tmp/link-target"
ln -s "$tmp/link-target" "$tmp/link"
resolved=$(readlink -f -- "$tmp/link" 2>/dev/null)
if [ "$resolved" = "$tmp/link-target" ] && [ -f "$resolved" ]; then
    ok 'readlink -f resolves a created symlink to its target'
else
    not_ok "readlink -f symlink resolution failed (got: ${resolved:-<none>})"
fi
self_resolved=$(readlink -f -- "${BASH_SOURCE[0]}" 2>/dev/null)
case $self_resolved in
    */tests/test-toolchain.sh)
        if [ -f "$self_resolved" ] && [ -r "$self_resolved" ]; then
            ok 'readlink -f resolves this script to a readable physical path'
        else
            not_ok 'readlink -f self-resolution produced an unreadable path'
        fi
        ;;
    *)
        not_ok "readlink -f did not resolve this script (got: ${self_resolved:-<none>})"
        ;;
esac

# ---------------------------------------------------------------------------
# mktemp -d <template> honors the template location.
# ---------------------------------------------------------------------------
mktemp_dir=$(mktemp -d "$tmp/mktemp-probe.XXXXXX" 2>/dev/null)
mktemp_rc=$?
case $mktemp_dir in
    "$tmp"/mktemp-probe.*)
        if [ "$mktemp_rc" -eq 0 ] && [ -d "$mktemp_dir" ]; then
            ok 'mktemp -d honors the requested template location'
        else
            not_ok "mktemp -d returned the template-shaped name but rc=$mktemp_rc"
        fi
        ;;
    *)
        not_ok "mktemp -d ignored the template location (got: ${mktemp_dir:-<none>})"
        ;;
esac

# ---------------------------------------------------------------------------
# sha256sum prints '<64hex>  <path>' for a known-content file.
# Known content/digest pair fixed at authoring time (independent of the
# implementation under test): printf 'tvr-toolchain-probe' -> 7b2c4c...f064.
# ---------------------------------------------------------------------------
known_content='tvr-toolchain-probe'
known_digest='7b2c4cce50dea4a94110ca743828d9abb651aaa72499e64b51a6b6cfcd51f064'
printf '%s' "$known_content" > "$tmp/sha-probe"
sha_line=$(sha256sum "$tmp/sha-probe" 2>/dev/null)
sha_digest=${sha_line%% *}
# Expected exact line: "<64hex>  <path>" (two-space separator, per coreutils
# sha256sum checksum-line format).
expected_sha_line="${known_digest}  $tmp/sha-probe"
if [ "$sha_line" = "$expected_sha_line" ]; then
    ok 'sha256sum output is exactly "<64hex>  <path>" for the known content'
else
    not_ok "sha256sum output mismatch (got: ${sha_line:-<none>})"
fi
case $sha_digest in
    ????????????????????????????????????????????????????????????????)
        case $sha_digest in
            *[!0-9a-f]*) not_ok 'sha256sum hash field is not pure lowercase hex' ;;
            *) ok 'sha256sum prints an exact 64-hex first field' ;;
        esac
        ;;
    *)
        not_ok "sha256sum first field is not 64 characters (got: ${sha_digest:-<none>})"
        ;;
esac
if [ "$sha_digest" = "$known_digest" ]; then
    ok 'sha256sum digest matches the known content'
else
    not_ok "sha256sum digest mismatch (got: ${sha_digest:-<none>})"
fi

# ---------------------------------------------------------------------------
# Same-directory mv replaces an existing file atomically (content after mv
# equals the new content; old source name gone).
# ---------------------------------------------------------------------------
printf 'old-content' > "$tmp/mv-dest"
printf 'new-content' > "$tmp/mv-src"
printf 'new-content' > "$tmp/mv-expected"
mv -f "$tmp/mv-src" "$tmp/mv-dest"
mv_rc=$?
if [ "$mv_rc" -eq 0 ] && cmp -s "$tmp/mv-dest" "$tmp/mv-expected"; then
    ok 'same-directory mv replacement leaves the new content at the destination'
else
    not_ok "same-directory mv replacement failed (rc=$mv_rc or content mismatch)"
fi
if [ ! -e "$tmp/mv-src" ]; then
    ok 'same-directory mv replacement removes the source name'
else
    not_ok 'same-directory mv left the source name behind'
fi

# ---------------------------------------------------------------------------
# mkdir lock atomicity: exclusive-create semantics. Two sequential mkdir
# attempts on the same name; the second must fail. Concurrency itself is
# hard to assert deterministically; this asserts the exclusive-create
# behavior the guarded-mkdir lock relies on (labeled accordingly).
# ---------------------------------------------------------------------------
lock_dir=$tmp/lockdir
mkdir "$lock_dir" 2>/dev/null
mkdir_first_rc=$?
mkdir "$lock_dir" 2>/dev/null
mkdir_second_rc=$?
if [ "$mkdir_first_rc" -eq 0 ] && [ "$mkdir_second_rc" -ne 0 ]; then
    ok 'mkdir lock: second exclusive mkdir on the same name fails (sequential exclusive-create semantics; concurrency not asserted here)'
else
    not_ok "mkdir lock semantics unexpected (first rc=$mkdir_first_rc, second rc=$mkdir_second_rc)"
fi
rmdir "$lock_dir" 2>/dev/null
mkdir "$lock_dir" 2>/dev/null
mkdir_after_rm_rc=$?
if [ "$mkdir_after_rm_rc" -eq 0 ]; then
    ok 'mkdir lock: name is reusable after the lock directory is removed'
else
    not_ok 'mkdir lock: name not reusable after rmdir (rc=? mkdir failed)'
fi

# ---------------------------------------------------------------------------
# ps invocation, read-only: assert only that ps runs and produces parseable
# lines. The observed first line is recorded as evidence, never as a hard
# contract (docs/CONTEXT.md §5: Termux ps differs from desktop ps).
# ---------------------------------------------------------------------------
ps_out=$(ps 2>/dev/null)
ps_rc=$?
ps_first=${ps_out%%$'\n'*}
ps_lines=$(printf '%s\n' "$ps_out" | wc -l | tr -d ' ')
if [ "$ps_rc" -eq 0 ] && [ -n "$ps_first" ] && [ "$ps_lines" -ge 2 ]; then
    ok 'ps runs read-only and produces a header plus parseable lines'
    printf '     evidence: ps first line: %s\n' "$ps_first"
else
    not_ok "ps probe failed (rc=$ps_rc, lines=$ps_lines, first line: ${ps_first:-<none>})"
fi

# ---------------------------------------------------------------------------
# Existence probes for the approved utility set (docs/TESTING.md §2).
# Missing ones are reported as failures, names only.
# ---------------------------------------------------------------------------
approved_utilities='env id uname date mkdir rmdir mktemp mv cp cmp rm chmod stat readlink sha256sum awk grep sed cut tr sort wc head tail ps'
missing_utilities=''
for u in $approved_utilities; do
    command -v "$u" >/dev/null 2>&1 || missing_utilities="$missing_utilities $u"
done
if [ -z "$missing_utilities" ]; then
    ok "approved utility set present (${approved_utilities})"
else
    not_ok "approved utilities missing:${missing_utilities}"
fi

# ---------------------------------------------------------------------------
# Bash version >= 5.1 (the accepted design rule baseline).
# ---------------------------------------------------------------------------
bash_major=${BASH_VERSION%%.*}
bash_minor=${BASH_VERSION#*.}
bash_minor=${bash_minor%%.*}
bash_ok=0
case $bash_major in
    ''|*[!0-9]*) bash_ok=0 ;;
    *)
        case $bash_minor in
            ''|*[!0-9]*) bash_ok=0 ;;
            *)
                if [ "$bash_major" -gt 5 ] || { [ "$bash_major" -eq 5 ] && [ "$bash_minor" -ge 1 ]; }; then
                    bash_ok=1
                fi
                ;;
        esac
        ;;
esac
if [ "$bash_ok" -eq 1 ]; then
    ok "Bash version >= 5.1 (observed: ${BASH_VERSION})"
else
    not_ok "Bash version below the v1 baseline (observed: ${BASH_VERSION:-<unset>})"
fi

# ---------------------------------------------------------------------------
# Existence-only probes (no invocation).
#   getconf: missing natively is a WARN — its functional check happens in P4
#            under the glibc loader (docs/TESTING.md §2).
#   sshd:    existence only, no invocation (P5 owns daemon work).
#   pkg:     existence only, no invocation (P3 owns package operations).
# ---------------------------------------------------------------------------
if command -v getconf >/dev/null 2>&1; then
    ok 'getconf exists (existence-only probe)'
else
    warn_line 'getconf missing natively (expected possible; WARN only) — functional check happens in P4 under the glibc loader'
fi
if command -v sshd >/dev/null 2>&1; then
    ok 'sshd exists (existence-only probe, never invoked)'
else
    warn_line 'sshd not found (existence-only probe; SSH integration checks arrive in P5)'
fi
if command -v pkg >/dev/null 2>&1; then
    ok 'pkg exists (existence-only probe, never invoked)'
else
    warn_line 'pkg not found (existence-only probe; package work arrives in P3)'
fi

# ---------------------------------------------------------------------------
# the implementation stage probes: /proc process-start identity, boot id, SRANDOM, byte-oriented
# control-byte scanning. Read-only; no process is signaled.
# ---------------------------------------------------------------------------
if command -v stat >/dev/null 2>&1 && [ -e /proc/self ]; then
    ident=''
    if sed -n 's/.*) //p' /proc/self/stat 2>/dev/null | awk '{print $20}' | grep -qE '^[0-9]+$'; then
        ok '/proc/<pid>/stat field 22 (starttime) readable and numeric'
    else
        warn_line '/proc starttime probe failed: lock recovery will classify as ambiguous (docs/DATA_CONTRACTS.md §11)'
    fi
else
    warn_line '/proc unavailable: process-start identity evidence degraded'
fi

if [ -r /proc/sys/kernel/random/boot_id ] && grep -qE '^[0-9a-f-]+$' /proc/sys/kernel/random/boot_id 2>/dev/null; then
    ok '/proc/sys/kernel/random/boot_id readable (boot-mismatch staleness evidence available)'
else
    warn_line 'boot_id not readable: boot-mismatch staleness unavailable; recovery relies on /proc identity'
fi

r=''
if [ -n "$SRANDOM" ] 2>/dev/null; then
    r=$(printf '%08x' "$SRANDOM" 2>/dev/null)
fi
case $r in
    [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f])
        ok "SRANDOM yields 8 hex digits (id generation viable; sample $r)"
        ;;
    *)
        not_ok 'SRANDOM unusable: TX/BK id generation would fail'
        ;;
esac

# Byte-oriented control-byte scan (the NUL/CR/BOM pre-scan in lib/state.sh).
scan_file="$tmp/scan.bin"
printf 'ab\tc' > "$scan_file"
printf '\0\003\xef\xbb\xbf' >> "$scan_file"
bad=$(tr -d '\11\12\40-\176' < "$scan_file" 2>/dev/null | wc -c | tr -d ' ')
# 1 NUL + 1 C0 (0x03) + 3 BOM bytes = 5 unexpected bytes.
[ "$bad" = '5' ] && ok 'tr control-byte scan detects NUL/C0/BOM bytes byte-wise' \
    || not_ok "tr scan counted $bad unexpected byte(s) (want 5)"

printf 'toolchain: %s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
