#!/usr/bin/env bash
# tests/test-state.sh — state.v1 lifecycle tests (docs/TESTING.md §4 "State"
# and "Ownership" rows). Missing state, corrupt state, newer schema, malformed
# enum, initialization defaults, read-only guarantees, ownership appender.

set -u

TESTS_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname -- "$TESTS_DIR")

pass=0
fail=0
ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
not_ok() { fail=$((fail + 1)); printf 'not ok   %s\n' "$1"; }

work=$(mktemp -d "${TMPDIR:-/tmp}/tvr-test-state.XXXXXX") || exit 1
trap 'rm -rf -- "$work"' EXIT

# shellcheck source=lib/common.sh
. "$ROOT/lib/common.sh"
# shellcheck source=lib/state.sh
. "$ROOT/lib/state.sh"

hdr_state=$(printf 'TVR-STATE\t1')
hdr_own=$(printf 'TVR-OWNERSHIP\t1')
state_root="$work/state"
mkdir -p "$state_root"

# valid_state_records <last-tx> — writes a valid record set to $work/recs
valid_state_records() {
    {
        printf 'field\ttvr_version\t0.1.0-dev\n'
        printf 'field\tinstall_status\tnot-installed\n'
        printf 'field\tpackage_format\tunknown\n'
        printf 'field\tpackage_manager\tunknown\n'
        printf 'field\tarchitecture\taarch64\n'
        printf 'field\truntime_status\tabsent\n'
        printf 'field\tssh_status\tunconfigured\n'
        printf 'field\tserver_status\tnot-installed\n'
        printf 'field\tlast_transaction_id\t%s\n' "$1"
        printf 'field\tlast_doctor_utc\t-\n'
        printf 'field\tssh_session_result_utc\t-\n'
        printf 'field\tssh_session_result_dropin_sha256\t-\n'
    } > "$work/recs"
}

# ---------------------------------------------------------------------------
# Missing state: read-only commands report, never create .
# ---------------------------------------------------------------------------
if [ ! -e "$state_root/state.v1" ]; then
    ok 'missing state: file absent initially'
else
    not_ok 'state.v1 exists before any test created it'
fi
g=''
if tvr_state_get "$state_root/state.v1" "$hdr_state" state 'architecture' g; then
    not_ok 'state_get on missing file must fail'
else
    ok 'state_get on missing state fails (rc reported, nothing created)'
fi
[ ! -e "$state_root/state.v1" ] && ok 'state_get created nothing (read-only guarantee)' \
    || not_ok 'state_get created state.v1'

# ---------------------------------------------------------------------------
# Corrupt state: read-only failure; nothing written.
# ---------------------------------------------------------------------------
printf 'TVR-STATE\t1\nfield\tbogus\tx\n' > "$state_root/state.v1"
before=$(sha256sum "$state_root/state.v1" | cut -d' ' -f1)
if tvr_state_get "$state_root/state.v1" "$hdr_state" state 'architecture' g 2>/dev/null; then
    not_ok 'corrupt state must fail integrity'
else
    after=$(sha256sum "$state_root/state.v1" | cut -d' ' -f1)
    [ "$before" = "$after" ] && ok 'corrupt state: integrity failure, file untouched' \
        || not_ok 'corrupt state file was modified'
fi

# Newer schema: rejected.
printf 'TVR-STATE\t2\nfield\tinstall_status\tpartial\n' > "$state_root/state.v1"
if tvr_state_get "$state_root/state.v1" "$hdr_state" state 'install_status' g 2>/dev/null; then
    not_ok 'newer schema must be a read-only failure'
else
    ok 'newer schema rejected read-only'
fi

# ---------------------------------------------------------------------------
# Initialization defaults: exactly the 12 required keys (writer contract used
# by tvr_tx_commit; verified directly here against the schema).
# ---------------------------------------------------------------------------
valid_state_records '-'
if tvr_state_write_atomic "$state_root/state.v1" "$work/recs" "$hdr_state" state; then
    ok 'state.v1 initialized from a valid 12-key record set'
else
    not_ok 'state.v1 initialization failed'
fi
n=$(grep -c '^field' "$state_root/state.v1")
[ "$n" -eq 12 ] && ok 'initialized state has exactly 12 records' || not_ok "expected 12 records, got $n"
g=''
tvr_state_get "$state_root/state.v1" "$hdr_state" state 'install_status' g
[ "$g" = 'not-installed' ] && ok 'default install_status=not-installed' || not_ok "install_status=$g"

# Missing optional keys are allowed; malformed enums are not.
valid_state_records '-'
printf 'field\truntime_source_id\ttermux-glibc-apt\n' >> "$work/recs"
if tvr_state_write_atomic "$state_root/state.v1" "$work/recs" "$hdr_state" state; then
    ok 'optional provenance key accepted'
else
    not_ok 'optional provenance key rejected'
fi
valid_state_records '-'
printf 'field\truntime_source_id\tmade-up-source\n' >> "$work/recs"
if tvr_state_write_atomic "$state_root/state.v1" "$work/recs" "$hdr_state" state 2>/dev/null; then
    not_ok 'malformed enum in optional key must be rejected'
else
    ok 'malformed enum in optional key rejected'
fi

# ---------------------------------------------------------------------------
# Ownership ledger: append via full read + temp + rename; duplicate record-id
# rejected; logical path validated.
# ---------------------------------------------------------------------------
sha_a=$(printf '%064d' 0 | tr '0' 'a')
sha_b=$(printf '%064d' 0 | tr '0' 'b')
mk_own_rec() {
    printf 'resource\t%s\tssh-dropin\tPREFIX:etc/ssh/sshd_config.d/90-vscode-glibc.conf\ttvr-created\t%s\t%s\t600\t600\t-\tactive\n' \
        "$1" "$sha_a" "$sha_b"
}
own="$state_root/ownership.v1"
printf '%s\n' "$hdr_own" > "$own"
recs="$work/own.recs"
mk_own_rec 'rec-0001' > "$recs"
# append = read existing + new record + atomic write (never >>)
cat "$own" >> /dev/null # existence check
{ tail -n +2 -- "$own"; cat "$recs"; } > "$work/own.new"
if tvr_state_write_atomic "$own" "$work/own.new" "$hdr_own" ownership; then
    ok 'ownership append via atomic rewrite'
else
    not_ok 'ownership append failed'
fi
# duplicate record-id must fail validation on the next rewrite
mk_own_rec 'rec-0001' > "$recs"
{ tail -n +2 -- "$own"; cat "$recs"; } > "$work/own.dup"
before=$(sha256sum "$own" | cut -d' ' -f1)
if tvr_state_write_atomic "$own" "$work/own.dup" "$hdr_own" ownership 2>/dev/null; then
    not_ok 'duplicate ownership record-id must be rejected'
else
    after=$(sha256sum "$own" | cut -d' ' -f1)
    [ "$before" = "$after" ] && ok 'duplicate record-id rejected, ledger untouched' \
        || not_ok 'ledger modified by rejected append'
fi
# bad logical path in an ownership record
printf 'resource\trec-0002\tssh-dropin\tPREFIX:../../escape\ttvr-created\t%s\t%s\t600\t600\t-\tactive\n' \
    "$sha_a" "$sha_b" > "$recs"
{ tail -n +2 -- "$own"; cat "$recs"; } > "$work/own.bad"
if tvr_state_write_atomic "$own" "$work/own.bad" "$hdr_own" ownership 2>/dev/null; then
    not_ok 'traversal logical path must be rejected'
else
    ok 'traversal logical path rejected'
fi

# ---------------------------------------------------------------------------
# Logical path resolution against fixture roots.
# ---------------------------------------------------------------------------
r=''
# TVR_STATE resolves to the canonical state root derived from $HOME (the
# mapping is a pure string transform; fixture roots apply to functions that
# accept an explicit root parameter).
if tvr_logical_path_resolve 'TVR_STATE:transactions/x/manifest.v1' r \
        && [ "$r" = "$HOME/.local/state/tvr/transactions/x/manifest.v1" ]; then
    ok 'TVR_STATE root resolves to the canonical state root'
else
    not_ok "TVR_STATE resolution (got: $r)"
fi
if tvr_logical_path_resolve 'HOME:.vscode-server' r && [ "$r" = "$HOME/.vscode-server" ]; then
    ok 'VSCODE_SERVER/HOME root resolution'
else
    not_ok "HOME resolution (got: $r)"
fi

# ---------------------------------------------------------------------------
# Failpoints fail closed at writer boundaries.
# ---------------------------------------------------------------------------
valid_state_records '-'
TVR_FAILPOINT=before_validate
if tvr_state_write_atomic "$state_root/state.v1" "$work/recs" "$hdr_state" state 2>/dev/null; then
    not_ok 'failpoint before_validate must fail the write'
else
    ok 'failpoint before_validate fails closed'
fi
TVR_FAILPOINT=before_rename
if tvr_state_write_atomic "$state_root/state.v1" "$work/recs" "$hdr_state" state 2>/dev/null; then
    not_ok 'failpoint before_rename must fail the write'
else
    ok 'failpoint before_rename fails closed'
fi
unset TVR_FAILPOINT
# no temp files left behind after failpoint failures
leftovers=$(find "$state_root" -name '.tvr-write.*' | wc -l | tr -d ' ')
[ "$leftovers" -eq 0 ] && ok 'failed writes leave no temp files' \
    || not_ok "$leftovers temp file(s) left after failed writes"

printf 'state: %s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
