#!/usr/bin/env bash
# tests/test-transaction.sh — transaction lifecycle + fault injection
# (docs/TESTING.md §4 "Transaction" row, §10 boundaries) plus the SIGKILL
# chaos loop evidencing "interrupted writes preserve the prior state".
#
# Interruption limitation (documented per): SIGKILL lands
# between Bash commands, not inside the mv syscall; mid-syscall windows rely
# on POSIX same-filesystem rename atomicity (docs/DATA_CONTRACTS.md §2 rule 10).

set -u

TESTS_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname -- "$TESTS_DIR")

pass=0
fail=0
ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
not_ok() { fail=$((fail + 1)); printf 'not ok   %s\n' "$1"; }

work=$(mktemp -d "${TMPDIR:-/tmp}/tvr-test-tx.XXXXXX") || exit 1
trap 'rm -rf -- "$work"' EXIT

# shellcheck source=lib/common.sh
. "$ROOT/lib/common.sh"
# shellcheck source=lib/state.sh
. "$ROOT/lib/state.sh"
# shellcheck source=lib/platform.sh
. "$ROOT/lib/platform.sh"
# shellcheck source=lib/transaction.sh
. "$ROOT/lib/transaction.sh"
# shellcheck source=lib/backup.sh
. "$ROOT/lib/backup.sh"

root="$work/state"
mkdir -p "$root"

# ---------------------------------------------------------------------------
# Begin: manifest exists before any apply, valid, planned.
# ---------------------------------------------------------------------------
tx=''
if tvr_tx_begin test-command "$root" tx; then
    ok 'tx_begin creates the transaction and returns an id'
else
    not_ok 'tx_begin failed'
fi
case $tx in
    TX-*) ok "transaction id has the contract shape ($tx)" ;;
    *) not_ok "transaction id malformed: $tx" ;;
esac
manifest="$root/transactions/$tx/manifest.v1"
[ -f "$manifest" ] && ok 'manifest written before any apply step' || not_ok 'manifest missing'
g=''
tvr_state_get "$manifest" "$TVR_HDR_TRANSACTION" transaction final_state g
[ "$g" = 'planned' ] && ok 'initial final_state=planned' || not_ok "final_state=$g"
tvr_state_get "$manifest" "$TVR_HDR_TRANSACTION" transaction approval g
[ "$g" = 'pending' ] && ok 'initial approval=pending' || not_ok "approval=$g"
tvr_state_get "$manifest" "$TVR_HDR_TRANSACTION" transaction package_effect g
[ "$g" = 'none' ] && ok 'initial package_effect=none ' || not_ok "package_effect=$g"

# ---------------------------------------------------------------------------
# Targets, steps, meta updates: strict, sequenced, validated.
# ---------------------------------------------------------------------------
sha_zero=$(printf '%064d' 0 | tr '0' 'a')
if tvr_tx_add_target "$tx" 't-001' config-file 'TVR_CONFIG:config.v1' "$sha_zero" '600' "$root"; then
    ok 'target added with pending/not-validated defaults'
else
    not_ok 'tvr_tx_add_target failed'
fi
if tvr_tx_add_step "$tx" 'backup' 't-001' 'succeeded' '0' "$root" \
    && tvr_tx_add_step "$tx" 'apply' 't-001' 'started' '-' "$root"; then
    ok 'steps added with gap-free sequences'
else
    not_ok 'tvr_tx_add_step failed'
fi
seqs=$(grep '^step' "$manifest" | cut -f2 | tr -d '\n')
[ "$seqs" = '00010002' ] && ok 'step sequence is 0001,0002 (no gaps)' \
    || not_ok "sequences: $seqs"
tvr_tx_set_approval "$tx" approved "$root"
tvr_state_get "$manifest" "$TVR_HDR_TRANSACTION" transaction approval g
[ "$g" = 'approved' ] && ok 'approval update recorded' || not_ok "approval=$g"
if tvr_tx_set_approval "$tx" maybe "$root" 2>/dev/null; then
    not_ok 'invalid approval enum must be rejected'
else
    ok 'invalid approval enum rejected'
fi
# duplicate target id must fail (validator sees it on rewrite)
if tvr_tx_add_target "$tx" 't-001' config-file 'TVR_CONFIG:other' "$sha_zero" '600' "$root" 2>/dev/null; then
    not_ok 'duplicate target-id must be rejected'
else
    ok 'duplicate target-id rejected'
fi

# ---------------------------------------------------------------------------
# Fault injection at the §10 boundaries: every failpoint fails closed and
# leaves the manifest consistent.
# ---------------------------------------------------------------------------
for fp in write_entry before_validate before_rename after_rename; do
    TVR_FAILPOINT=$fp
    if tvr_tx_set_meta "$tx" recovery_note 'checkpoint' "$root" 2>/dev/null; then
        not_ok "failpoint $fp must fail the manifest rewrite"
    else
        ok "failpoint $fp fails closed"
    fi
    unset TVR_FAILPOINT
    # manifest still strictly valid after each failed rewrite
    recs="$work/chk.records"
    if tvr_state_read "$manifest" "$TVR_HDR_TRANSACTION" transaction "$recs"; then
        ok "manifest still valid after $fp failure"
    else
        not_ok "manifest corrupted by $fp failure"
    fi
done

# ---------------------------------------------------------------------------
# Commit: requires the lock; initializes state.v1 with 12 keys .
# ---------------------------------------------------------------------------
if tvr_tx_commit "$tx" "$root" 2>/dev/null; then
    not_ok 'commit without the lock must be refused'
else
    ok 'commit refused without the mutation lock'
fi
tvr_lock_acquire "$root" transaction "$tx" || not_ok 'lock acquire failed in test'
if tvr_tx_commit "$tx" "$root"; then
    ok 'commit succeeds under the lock'
else
    not_ok 'commit failed under the lock'
fi
tvr_state_get "$manifest" "$TVR_HDR_TRANSACTION" transaction final_state g
[ "$g" = 'committed' ] && ok 'final_state=committed recorded' || not_ok "final_state=$g"
[ -f "$root/state.v1" ] && ok 'commit initialized state.v1' || not_ok 'state.v1 not initialized'
n=$(grep -c '^field' "$root/state.v1")
[ "$n" -eq 12 ] && ok 'initialized state.v1 has exactly 12 keys' || not_ok "state keys: $n"
tvr_state_get "$root/state.v1" "$TVR_HDR_STATE" state last_transaction_id g
[ "$g" = "$tx" ] && ok 'last_transaction_id recorded in state' || not_ok "last_tx=$g"
tvr_lock_release

# Second commit updates (does not re-initialize) state.v1.
tx2=''
tvr_tx_begin second "$root" tx2
tvr_lock_acquire "$root" transaction "$tx2"
n_before=$(grep -c '^field' "$root/state.v1")
tvr_tx_commit "$tx2" "$root" || not_ok 'second commit failed'
n_after=$(grep -c '^field' "$root/state.v1")
[ "$n_before" = "$n_after" ] && ok 'second commit updates without duplicating keys' \
    || not_ok "state grew $n_before -> $n_after"
tvr_state_get "$root/state.v1" "$TVR_HDR_STATE" state last_transaction_id g
[ "$g" = "$tx2" ] && ok 'last_transaction_id advanced' || not_ok "last_tx=$g"
tvr_lock_release

# ---------------------------------------------------------------------------
# Abort path.
# ---------------------------------------------------------------------------
tx3=''
tvr_tx_begin third "$root" tx3
tvr_tx_set_approval "$tx3" declined "$root"
tvr_tx_abort "$tx3" "$root"
tvr_state_get "$root/transactions/$tx3/manifest.v1" "$TVR_HDR_TRANSACTION" transaction final_state g
[ "$g" = 'aborted' ] && ok 'declined transaction ends aborted' || not_ok "final_state=$g"

# ---------------------------------------------------------------------------
# Incomplete-transaction detection primitive (doctor consumes this in P8).
# ---------------------------------------------------------------------------
tx4=''
tvr_tx_begin fourth "$root" tx4
tvr_lock_acquire "$root" transaction "$tx4"
tvr_tx_set_meta "$tx4" final_state applying "$root"
found=$(tvr_tx_scan_incomplete "$root" | grep -c "^$tx4$" || true)
[ "$found" -eq 1 ] && ok 'scan detects an APPLYING transaction' || not_ok 'scan missed the applying tx'
tvr_tx_set_meta "$tx4" final_state committed "$root"
found=$(tvr_tx_scan_incomplete "$root" | grep -c "^$tx4$" || true)
[ "$found" -eq 0 ] && ok 'scan clears a committed transaction' || not_ok 'scan still reports committed tx'
tvr_lock_release

# ---------------------------------------------------------------------------
# SIGKILL chaos loop: interruption at command boundaries preserves state.
# ---------------------------------------------------------------------------
chaos="$work/chaos.sh"
cat > "$chaos" <<'EOF'
#!/usr/bin/env bash
set -u
root=$1
. "$2/lib/common.sh"
. "$2/lib/state.sh"
. "$2/lib/platform.sh"
. "$2/lib/transaction.sh"
while :; do
    tx=''
    tvr_tx_begin chaos "$root" tx || { sleep 0.001; continue; }
    tvr_lock_acquire "$root" transaction "$tx" 2>/dev/null || { sleep 0.001; continue; }
    tvr_tx_commit "$tx" "$root" 2>/dev/null
    tvr_lock_release
done
EOF
chmod +x "$chaos"
chaos_root="$work/chaos-root"
mkdir -p "$chaos_root"
chaos_fail=0
round=0
while [ "$round" -lt 12 ]; do
    round=$((round + 1))
    "$chaos" "$chaos_root" "$ROOT" &
    cpid=$!
    sleep "0.0$((RANDOM % 9))"
    kill -9 "$cpid" 2>/dev/null
    wait "$cpid" 2>/dev/null
    # state.v1 must parse strictly or be absent — never partial.
    if [ -f "$chaos_root/state.v1" ]; then
        recs="$work/chaos.records"
        if ! tvr_state_read "$chaos_root/state.v1" "$TVR_HDR_STATE" state "$recs" 2>/dev/null; then
            chaos_fail=1
            cp "$chaos_root/state.v1" "$work/chaos-broken-state.$round"
        fi
    fi
    # every manifest must parse with a legal final_state.
    for m in "$chaos_root"/transactions/*/manifest.v1; do
        [ -f "$m" ] || continue
        recs="$work/chaos.records"
        if tvr_state_read "$m" "$TVR_HDR_TRANSACTION" transaction "$recs" 2>/dev/null; then
            fs=$(tvr_state_get "$m" "$TVR_HDR_TRANSACTION" transaction final_state - 2>/dev/null || printf '?')
            case $fs in
                planned|applying|committed|aborted) ;;
                *) chaos_fail=1 ;;
            esac
        else
            chaos_fail=1
            cp "$m" "$work/chaos-broken-manifest.$round"
        fi
    done
    # a leftover lock must classify as stale or ambiguous — never live.
    status=''; detail=''
    tvr_lock_classify "$chaos_root" status detail
    case $status in
        absent|stale-evidenced|ambiguous) ;;
        live-verified) chaos_fail=1 ;;
    esac
done
# The next run must work after all the kills (tolerates leftover temps). A
# SIGKILL inside the owner-write window leaves an ownerless lock that
# classifies ambiguous and MUST refuse recovery (fail-closed, the accepted design rule) —
# that is the safe behavior, so the run continues only after the test
# simulates the documented manual intervention on its own fixture.
tx5=''
if tvr_tx_begin after-chaos "$chaos_root" tx5 && tvr_lock_acquire "$chaos_root" transaction "$tx5" \
        && tvr_tx_commit "$tx5" "$chaos_root"; then
    tvr_lock_release
    ok 'chaos loop: operations continue after 12 SIGKILLs'
else
    tvr_lock_release
    status=''; detail=''
    tvr_lock_classify "$chaos_root" status detail
    if [ "$status" = 'ambiguous' ]; then
        if tvr_lock_recover "$chaos_root" approved 2>/dev/null; then
            not_ok 'chaos: recovery must refuse an ambiguous leftover lock'
        else
            ok 'chaos: ownerless leftover lock refuses recovery (fail-closed)'
            rm -rf -- "$chaos_root/locks/mutation" # test fixture: manual-intervention simulation
            tx5=''
            if tvr_tx_begin after-chaos "$chaos_root" tx5 && tvr_lock_acquire "$chaos_root" transaction "$tx5" \
                    && tvr_tx_commit "$tx5" "$chaos_root"; then
                tvr_lock_release
                ok 'chaos loop: operations continue after manual lock clearing'
            else
                tvr_lock_release
                not_ok 'chaos loop: next run broken even after manual clearing'
            fi
        fi
    else
        not_ok "chaos loop: next run broken after SIGKILLs (lock: $status/$detail)"
    fi
fi
if [ "$chaos_fail" -eq 0 ]; then
    ok 'chaos loop: state/manifests always valid; locks never falsely live'
else
    not_ok 'chaos loop found an interruption-safety violation'
fi

printf 'transaction: %s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
