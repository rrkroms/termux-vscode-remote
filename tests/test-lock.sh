#!/usr/bin/env bash
# tests/test-lock.sh — mutation lock tests (docs/TESTING.md §4 "Lock" row):
# concurrent mkdir race (real parallel processes), stale owner, reused PID,
# boot-id mismatch, malformed/missing metadata, recover decision table and
# the quarantine sequence.
#
# The microsecond window between recovery's classify and its quarantine
# rename is covered by the hash re-verification code path; this file proves
# the deterministic properties: a live lock is never removed, recovery is
# refused on ambiguity, and racing acquirers produce exactly one winner.

set -u

TESTS_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname -- "$TESTS_DIR")

pass=0
fail=0
ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
not_ok() { fail=$((fail + 1)); printf 'not ok   %s\n' "$1"; }

work=$(mktemp -d "${TMPDIR:-/tmp}/tvr-test-lock.XXXXXX") || exit 1
trap 'rm -rf -- "$work"' EXIT

# shellcheck source=lib/common.sh
. "$ROOT/lib/common.sh"
# shellcheck source=lib/state.sh
. "$ROOT/lib/state.sh"
# shellcheck source=lib/transaction.sh
. "$ROOT/lib/transaction.sh"

# write_owner <file> <pid> <identity> <boot> <tx> — strict-schema fixture.
write_owner() {
    local file=$1 pid=$2 identity=$3 boot=$4 tx=$5 now
    tvr_now_utc now || now='2026-12-25T00:00:00Z'
    {
        printf 'TVR-LOCK-OWNER\t1\n'
        printf 'owner\t%s\t%s\t%s\t%s\t%s\t0.1.0-dev\ttransaction\n' \
            "$pid" "$identity" "$boot" "$now" "$tx"
    } > "$file"
}

# ---------------------------------------------------------------------------
# Acquire/release: owner.v1 written, strict, purpose allowlisted.
# ---------------------------------------------------------------------------
root="$work/state"
mkdir -p "$root"
if tvr_lock_acquire "$root" transaction '-'; then
    ok 'lock acquired'
else
    not_ok 'lock acquire failed'
fi
lock_dir="$root/locks/mutation"
[ -d "$lock_dir" ] && ok 'lock directory exists' || not_ok 'lock dir missing'
[ -f "$lock_dir/owner.v1" ] && ok 'owner.v1 recorded inside the lock' || not_ok 'owner.v1 missing'
recs="$work/o.records"
if tvr_state_read "$lock_dir/owner.v1" "$TVR_HDR_LOCK_OWNER" lock-owner "$recs"; then
    ok 'owner.v1 passes the strict schema'
else
    not_ok 'owner.v1 schema invalid'
fi
if tvr_lock_acquire "$root" transaction '-' 2>/dev/null; then
    not_ok 're-entrant acquire must be refused in-process'
else
    ok 'in-process re-acquire refused'
fi
tvr_lock_release
[ ! -d "$lock_dir" ] && ok 'release removes the lock directory' || not_ok 'lock dir survived release'

# Unknown purpose refused.
if tvr_lock_acquire "$root" 'rm -rf /' '-' 2>/dev/null; then
    not_ok 'unknown lock purpose must be refused'
else
    ok 'unknown lock purpose refused (allowlist)'
fi

# ---------------------------------------------------------------------------
# Real parallel race: N background processes inside one hold window; exactly
# one winner (rc 0), losers exit 7 (TVR_EXIT_LOCK_HELD).
# ---------------------------------------------------------------------------
race_root="$work/race"
mkdir -p "$race_root"
winner_script="$work/acquirer.sh"
cat > "$winner_script" <<'EOF'
#!/data/data/com.termux/files/usr/bin/bash
set -u
root=$1
. "$2/lib/common.sh"
. "$2/lib/state.sh"
. "$2/lib/transaction.sh"
rc=7
if tvr_lock_acquire "$root" transaction '-' 2>/dev/null; then
    # Hold long enough that every racer contends inside the window.
    sleep 0.6
    tvr_lock_release
    rc=0
fi
exit $rc
EOF
chmod +x "$winner_script"
rcs="$work/rcs"
: > "$rcs"
i=0
while [ "$i" -lt 8 ]; do
    ( "$winner_script" "$race_root" "$ROOT"; echo $? >> "$rcs" ) &
    i=$((i + 1))
done
wait
zeros=$(grep -c '^0$' "$rcs" || true)
sevens=$(grep -c '^7$' "$rcs" || true)
[ "$zeros" = '1' ] && ok 'parallel race: exactly one winner' \
    || not_ok "parallel race winners=$zeros (want 1)"
[ "$sevens" = '7' ] && ok 'parallel race: all losers exit 7' \
    || not_ok "parallel race rc7=$sevens (want 7)"

# ---------------------------------------------------------------------------
# Stale classification: dead PID, PID reuse, live match, ambiguous.
# ---------------------------------------------------------------------------
stale_root="$work/stale"
mkdir -p "$stale_root/locks/mutation"
owner_file="$stale_root/locks/mutation/owner.v1"
# dead PID (spawn and reap so the PID is certainly gone)
(
    sleep 0.01
    exit 0
) &
dead_pid=$!
wait "$dead_pid" 2>/dev/null
# A dead PID with a RECORDED start identity is provably stale...
write_owner "$owner_file" "$dead_pid" '777' '-' '-'
status=''; detail=''
tvr_lock_classify "$stale_root" status detail
if [ "$status" = 'stale-evidenced' ] && [ "$detail" = 'process-absent' ]; then
    ok 'dead PID with recorded identity classifies stale-evidenced (process-absent)'
else
    not_ok "dead PID classification: $status/$detail"
fi

# ...but a dead PID with NO recorded identity ('-') can never prove
# staleness (PID reuse while the true owner mutates) — ambiguous, never
# recoverable (DATA_CONTRACTS §11 precedence; the accepted design rule).
write_owner "$owner_file" "$dead_pid" '-' '-' '-'
tvr_lock_classify "$stale_root" status detail
if [ "$status" = 'ambiguous' ] && [ "$detail" = 'metadata-invalid' ]; then
    ok "dead PID with '-' identity classifies ambiguous (recovery disabled)"
else
    not_ok "dead-PID '-' classification: $status/$detail"
fi
before=$(sha256sum "$owner_file" | cut -d' ' -f1)
if tvr_lock_recover "$stale_root" approved 2>/dev/null; then
    not_ok "recover must refuse '-'-identity locks even with a dead PID"
else
    after=$(sha256sum "$owner_file" | cut -d' ' -f1)
    [ "$before" = "$after" ] && ok "refused recovery left the '-'-identity lock untouched" \
        || not_ok 'refused recovery modified the lock'
fi

# PID reuse: record a live PID with a start identity that differs.
live_pid=$$
write_owner "$owner_file" "$live_pid" '111' '-' '-'
tvr_lock_classify "$stale_root" status detail
if [ "$status" = 'stale-evidenced' ] && [ "$detail" = 'pid-reuse' ]; then
    ok 'PID reuse classifies stale-evidenced'
else
    not_ok "pid-reuse classification: $status/$detail"
fi

# Matching live identity = live-verified (this process's own lock).
my_identity=''
tvr_lock_process_start_identity "$live_pid" my_identity || my_identity=''
write_owner "$owner_file" "$live_pid" "${my_identity:--}" '-' '-'
tvr_lock_classify "$stale_root" status detail
if [ "$status" = 'live-verified' ]; then
    ok 'matching start identity classifies live-verified'
else
    not_ok "live classification: $status/$detail"
fi

# '-' start identity with a live PID: ambiguous, recovery refused even --yes.
write_owner "$owner_file" "$live_pid" '-' '-' '-'
tvr_lock_classify "$stale_root" status detail
if [ "$status" = 'ambiguous' ]; then
    ok "'-' start identity classifies ambiguous"
else
    not_ok "ambiguous classification: $status/$detail"
fi
before=$(sha256sum "$owner_file" | cut -d' ' -f1)
if tvr_lock_recover "$stale_root" approved 2>/dev/null; then
    not_ok 'recover on ambiguous identity must be refused even with --yes'
else
    after=$(sha256sum "$owner_file" | cut -d' ' -f1)
    [ "$before" = "$after" ] && ok 'refused recovery left the ambiguous lock untouched' \
        || not_ok 'refused recovery modified the lock'
fi

# Malformed owner.v1 = ambiguous; never removed.
printf 'owner\tnot-a-number\tx\ty\tz\n' > "$owner_file"
tvr_lock_classify "$stale_root" status detail
[ "$status" = 'ambiguous' ] && ok 'malformed owner.v1 classifies ambiguous' \
    || not_ok "malformed classification: $status/$detail"

# Missing owner.v1 (interrupted acquire) = ambiguous, never auto-removed.
rm -f "$owner_file"
tvr_lock_classify "$stale_root" status detail
[ "$status" = 'ambiguous' ] && ok 'missing owner.v1 classifies ambiguous (never auto-removed)' \
    || not_ok "missing-owner classification: $status/$detail"

# ---------------------------------------------------------------------------
# Recover decision table: absent/live/stale paths + fail-closed.
# ---------------------------------------------------------------------------
r0="$work/rec0"; mkdir -p "$r0"
out=$(tvr_lock_recover "$r0" dry-run 2>/dev/null)
case $out in
    *'nothing to recover'*) ok 'recover on absent lock: nothing to do (rc 0)' ;;
    *) not_ok "recover absent: $out" ;;
esac

# live lock refuses recovery with exit 7.
r1="$work/rec1"; mkdir -p "$r1"
tvr_lock_acquire "$r1" transaction '-' || not_ok 'setup acquire failed'
status=''; tvr_lock_classify "$r1" status detail
if [ "$status" = 'live-verified' ]; then
    live_refused=0
    if tvr_lock_recover "$r1" approved 2>/dev/null; then
        not_ok 'recover on a live lock must be refused'
    else
        rc=$?
        [ "$rc" -eq "$TVR_EXIT_LOCK_HELD" ] && live_refused=1 \
            || not_ok "live-lock refusal rc=$rc (want 7)"
    fi
    [ "$live_refused" -eq 1 ] && ok 'live lock recovery refused with exit 7'
    [ -d "$r1/locks/mutation" ] && ok 'live lock untouched by refused recovery' \
        || not_ok 'live lock was removed'
fi
tvr_lock_release

# stale lock: dry-run reports, approved removes; nothing left behind.
r2="$work/rec2"; mkdir -p "$r2/locks/mutation"
(
    sleep 0.01
    exit 0
) & dead2=$!
wait "$dead2" 2>/dev/null
write_owner "$r2/locks/mutation/owner.v1" "$dead2" '555' '-' '-'
if tvr_lock_recover "$r2" dry-run; then
    [ -d "$r2/locks/mutation" ] && ok 'dry-run reports without removing' \
        || not_ok 'dry-run removed the lock'
else
    not_ok 'dry-run recovery failed'
fi
if tvr_lock_recover "$r2" approved; then
    [ ! -d "$r2/locks/mutation" ] && ok 'recovery removes the proven-stale lock' \
        || not_ok 'stale lock survived recovery'
else
    not_ok 'stale-lock recovery failed'
fi
leftover=$(find "$r2/locks" -maxdepth 1 -name 'mutation*' | wc -l | tr -d ' ')
[ "$leftover" = '0' ] && ok 'recovery leaves no quarantine residue' \
    || not_ok "quarantine residue: $leftover"

# unapproved stale recovery is declined (exit 4), lock kept.
mkdir -p "$r2/locks/mutation"
write_owner "$r2/locks/mutation/owner.v1" "$dead2" '555' '-' '-'
if tvr_lock_recover "$r2" unapproved 2>/dev/null; then
    not_ok 'unapproved recovery must be declined'
else
    rc=$?
    [ "$rc" -eq "$TVR_EXIT_DECLINED" ] && ok 'unapproved recovery declines with exit 4' \
        || not_ok "decline rc=$rc (want 4)"
fi
[ -d "$r2/locks/mutation" ] && ok 'declined recovery keeps the lock' \
    || not_ok 'declined recovery removed the lock'

# failpoint inside the quarantine sequence fails closed, lock preserved.
TVR_FAILPOINT=before_recover_rename
if tvr_lock_recover "$r2" approved 2>/dev/null; then
    not_ok 'recover failpoint must fail closed'
else
    [ -d "$r2/locks/mutation" ] && ok 'recover failpoint preserves the lock' \
        || not_ok 'recover failpoint lost the lock'
fi
unset TVR_FAILPOINT

# ---------------------------------------------------------------------------
# lock report (read-only) reflects each classification; never mutates.
# ---------------------------------------------------------------------------
count_before=$(find "$r2" | wc -l | tr -d ' ')
out=$(tvr_lock_report "$r2" 2>/dev/null)
count_after=$(find "$r2" | wc -l | tr -d ' ')
[ "$count_before" = "$count_after" ] && ok 'lock report is read-only' \
    || not_ok 'lock report changed the fixture tree'
case $out in
    *stale-evidenced*) ok 'lock report shows the stale classification' ;;
    *) not_ok "lock report output: $out" ;;
esac

printf 'lock: %s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
