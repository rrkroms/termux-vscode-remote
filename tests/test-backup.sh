#!/usr/bin/env bash
# tests/test-backup.sh — backup engine tests (docs/TESTING.md §4
# "Backup/restore" row): corrupt backup, existing backup conflict, source
# changes after plan, destination changes after restore-plan, mode
# preservation, symlink refusal, failpoints.

set -u

TESTS_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname -- "$TESTS_DIR")

pass=0
fail=0
ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
not_ok() { fail=$((fail + 1)); printf 'not ok   %s\n' "$1"; }

work=$(mktemp -d "${TMPDIR:-/tmp}/tvr-test-backup.XXXXXX") || exit 1
trap 'rm -rf -- "$work"' EXIT

# shellcheck source=lib/common.sh
. "$ROOT/lib/common.sh"
# shellcheck source=lib/state.sh
. "$ROOT/lib/state.sh"
# shellcheck source=lib/backup.sh
. "$ROOT/lib/backup.sh"

root="$work/state"
mkdir -p "$root"
TX='TX-20261225T000000Z-000000aa'

# ---------------------------------------------------------------------------
# Create + verify round trip.
# ---------------------------------------------------------------------------
src="$work/resource.conf"
printf 'original content v1\n' > "$src"
chmod 640 "$src"
bk=''
if tvr_backup_create "$root" "$src" config-file 'TVR_CONFIG:config.v1' "$TX" bk; then
    ok 'backup create succeeds with a backup id'
else
    not_ok 'backup create failed'; bk=''
fi
case $bk in
    BK-*) ok "backup id has the contract shape ($bk)" ;;
    *) not_ok "backup id malformed: $bk" ;;
esac
bdir="$root/backups/$bk"
[ -f "$bdir/original" ] && [ -f "$bdir/manifest.v1" ] \
    && ok 'backup directory holds original + manifest' \
    || not_ok 'backup directory incomplete'
if tvr_backup_verify "$root" "$bk"; then
    ok 'backup verify passes on a fresh backup'
else
    not_ok 'backup verify failed on a fresh backup'
fi
cmp -s "$src" "$bdir/original" && ok 'original is byte-identical to the source' \
    || not_ok 'original differs from source'
m=''; tvr_file_mode "$bdir/original" m
[ "$m" = '640' ] && ok 'original preserves the source mode' || not_ok "mode $m != 640"

# Manifest records verification=verified with the right hashes.
line=$(head -n 2 "$bdir/manifest.v1" | tail -n 1)
case $line in
    *verified) ok 'manifest records verification=verified' ;;
    *) not_ok "manifest verification field wrong: $line" ;;
esac
src_sha=$(sha256sum "$src" | cut -d' ' -f1)
case $line in
    *"$src_sha"*) ok 'manifest records the source sha256' ;;
    *) not_ok 'manifest sha mismatch' ;;
esac

# ---------------------------------------------------------------------------
# Corrupt backup detected (tampered original).
# ---------------------------------------------------------------------------
printf 'tampered\n' >> "$bdir/original"
if tvr_backup_verify "$root" "$bk" 2>/dev/null; then
    not_ok 'verify must fail on a tampered original'
else
    ok 'tampered original fails verification'
fi

# ---------------------------------------------------------------------------
# Restore: happy path, mode preserved, hash precondition enforced.
# ---------------------------------------------------------------------------
src2="$work/resource2.conf"
printf 'restore me\n' > "$src2"
chmod 600 "$src2"
bk2=''
tvr_backup_create "$root" "$src2" config-file 'TVR_CONFIG:config.v1' "$TX" bk2 || not_ok 'second create failed'
# Simulate TVR's operation: the target now holds the applied bytes and the
# transaction recorded their hash as post-apply state.
printf 'applied content\n' > "$src2"
post_sha=$(sha256sum "$src2" | cut -d' ' -f1)
if tvr_backup_restore "$root" "$bk2" "$src2" "$post_sha"; then
    ok 'restore succeeds when the target matches the recorded post-apply hash'
else
    not_ok 'restore failed on matching post-apply hash'
fi
cmp -s "$src2" "$root/backups/$bk2/original" && ok 'restore returns the exact original bytes' \
    || not_ok 'restored bytes differ'
m=''; tvr_file_mode "$src2" m
[ "$m" = '600' ] && ok 'restore preserves the original mode' || not_ok "restored mode $m"

# ---------------------------------------------------------------------------
# User-modified target: restore must refuse (never overwrite user edits).
# ---------------------------------------------------------------------------
printf 'user edited this\n' > "$src2"
user_sha=$(sha256sum "$src2" | cut -d' ' -f1)
if [ "$user_sha" = "$post_sha" ]; then
    not_ok 'test setup: user edit unexpectedly matches post hash'
elif tvr_backup_restore "$root" "$bk2" "$src2" "$post_sha" 2>/dev/null; then
    not_ok 'restore must refuse a user-modified target'
else
    cur=$(sha256sum "$src2" | cut -d' ' -f1)
    [ "$cur" = "$user_sha" ] && ok 'user-modified target untouched by refused restore' \
        || not_ok 'refused restore modified the target'
fi

# ---------------------------------------------------------------------------
# Symlink refusal and missing file.
# ---------------------------------------------------------------------------
ln -s "$src2" "$work/link.conf"
if tvr_backup_restore "$root" "$bk2" "$work/link.conf" "$post_sha" 2>/dev/null; then
    not_ok 'restore must refuse a symlink target'
else
    ok 'restore refuses a symlink target'
fi
if tvr_backup_create "$root" "$work/missing.conf" config-file 'TVR_CONFIG:x' "$TX" bk3 2>/dev/null; then
    not_ok 'create must refuse a missing source'
else
    ok 'create refuses a missing source'
fi

# ---------------------------------------------------------------------------
# Failpoints: create and restore fail closed without leaving partial state.
# ---------------------------------------------------------------------------
TVR_FAILPOINT=before_backup
if tvr_backup_create "$root" "$src2" config-file 'TVR_CONFIG:config.v1' "$TX" bk4 2>/dev/null; then
    not_ok 'failpoint before_backup must fail create'
else
    ok 'failpoint before_backup fails closed'
fi
TVR_FAILPOINT=after_backup
if tvr_backup_create "$root" "$src2" config-file 'TVR_CONFIG:config.v1' "$TX" bk4 2>/dev/null; then
    not_ok 'failpoint after_backup must fail create'
else
    n=$(ls "$root/backups" 2>/dev/null | wc -l | tr -d ' ')
    [ "$n" = '2' ] && ok 'after_backup failpoint cleaned its partial directory' \
        || not_ok "partial backup directories left: $n"
fi
TVR_FAILPOINT=before_restore_rename
if tvr_backup_restore "$root" "$bk2" "$src2" "$(sha256sum "$src2" | cut -d' ' -f1)" 2>/dev/null; then
    not_ok 'failpoint before_restore_rename must fail restore'
else
    ok 'failpoint before_restore_rename fails closed'
fi
unset TVR_FAILPOINT

# A directory without a valid manifest is never treated as a backup.
mkdir -p "$root/backups/BK-20261225T000000Z-000000zz"
printf 'orphan bytes\n' > "$root/backups/BK-20261225T000000Z-000000zz/original"
if tvr_backup_verify "$root" 'BK-20261225T000000Z-000000zz' 2>/dev/null; then
    not_ok 'manifest-less backup directory must not verify'
else
    ok 'manifest-less backup directory refused (never auto-completed)'
fi

printf 'backup: %s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
