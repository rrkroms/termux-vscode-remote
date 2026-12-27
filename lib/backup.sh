# lib/backup.sh — exact-byte backup engine (docs/DATA_CONTRACTS.md §8).
#
# Trusted installed module (docs/STRUCTURE.md §5). Backup layout is FLAT:
#   <state-root>/backups/<backup-id>/{original,manifest.v1}
# (DATA_CONTRACTS §1 is the declared source of truth for on-disk formats;
# resource type and logical path live in the manifest fields — the accepted design rule).
#
# Ordering contract: the original is written and read-back verified FIRST
# (sha256 + byte size + mode); the manifest is written LAST and only after
# verification succeeded, so a persisted manifest always records
# verification=verified. A backup directory without a valid manifest is a
# conflict and is never auto-completed (docs/DATA_CONTRACTS.md §8).
#
# The backup engine does not enforce the mutation lock itself; its callers
# (transaction code) assert the lock before invoking it (STRUCTURE §4:
# transaction orchestrates backup).

# tvr_backup_dir <root> <out-var> — flat backups directory.
tvr_backup_dir() {
    local -n __out=$2
    __out="$1/backups"
}

# tvr_backup_manifest_read <root> <backup-id>
# Emits the 10 manifest fields TAB-joined on stdout for the caller to split
# with IFS=$'\t' (paths with spaces stay intact inside fields). Strict full
# read; integrity failure is exit-code 8 territory.
tvr_backup_manifest_read() {
    local root=$1 bk_id=$2
    local bdir manifest records
    tvr_backup_dir "$root" bdir
    bdir="$bdir/$bk_id"
    manifest="$bdir/manifest.v1"
    [ -f "$manifest" ] || return 2
    records=$(mktemp "${TMPDIR:-/tmp}/tvr-bk-read.XXXXXX") || return 1
    tvr_register_cleanup "$records"
    tvr_state_read "$manifest" "$TVR_HDR_BACKUP" backup "$records"
    local rc=$?
    [ "$rc" -eq 0 ] || return "$rc"
    local line
    line=$(head -n 1 -- "$records")
    local -a f
    local IFS=$'\t'
    read -r -a f <<< "$line"
    IFS=$' 	
'
    [ "${#f[@]}" -eq 10 ] || return 8
    [ "${f[1]}" = "$bk_id" ] || return 8
    local joined
    joined=$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' \
        "${f[0]}" "${f[1]}" "${f[2]}" "${f[3]}" "${f[4]}" "${f[5]}" \
        "${f[6]}" "${f[7]}" "${f[8]}" "${f[9]}")
    printf '%s\n' "$joined"
}

# tvr_backup_create <root> <resource-path> <resource-type> <logical-path>
#                   <transaction-id> <out-backup-id-var>
# Creates backups/<id>/{original,manifest.v1} for a regular, non-symlink
# source file. Read-back verification happens before the manifest exists.
tvr_backup_create() {
    local -n __out=$6
    local __root=$1 __src=$2 __rtype=$3 __lp=$4 __tx_id=$5
    local __bk_id __id_dir __bdir __records __now __lp_enc
    local __src_sha __src_mode __src_size __bak_sha __bak_mode __bak_size
    tvr_failpoint before_backup && return 9

    [ -f "$__src" ] || return 2
    [ ! -L "$__src" ] || return 5
    tvr_valid_logical_path "$__lp" || return 2
    tvr_valid_tx_id "$__tx_id" || return 2
    case $__rtype in
        ssh-dropin|server-launcher|tvr-installed-file|config-file) ;;
        *) return 2 ;;
    esac

    # Capture source facts before any write.
    local src_sha src_mode src_size bak_sha bak_mode bak_size
    tvr_sha256_file "$__src" __src_sha || return 1
    tvr_file_mode "$__src" __src_mode || return 1
    __src_size=$(wc -c < "$__src" 2>/dev/null | tr -d ' ') || return 1
    case $__src_size in
        ''|*[!0-9]*) return 1 ;;
    esac

    tvr_backup_dir "$__root" __bdir
    mkdir -p -- "$__bdir" || return 1
    tvr_gen_id BK "$__bdir" __bk_id || return 1
    __id_dir="$__bdir/$__bk_id"
    mkdir -- "$__id_dir" || return 1

    # Original first; verified before anything can depend on it.
    if ! cp -- "$__src" "$__id_dir/original" 2>/dev/null; then
        rm -rf -- "$__id_dir"
        return 1
    fi
    chmod "$__src_mode" -- "$__id_dir/original" 2>/dev/null
    tvr_sha256_file "$__id_dir/original" __bak_sha || { rm -rf -- "$__id_dir"; return 1; }
    tvr_file_mode "$__id_dir/original" __bak_mode || { rm -rf -- "$__id_dir"; return 1; }
    __bak_size=$(wc -c < "$__id_dir/original" 2>/dev/null | tr -d ' ') || { rm -rf -- "$__id_dir"; return 1; }
    [ "$__bak_sha" = "$__src_sha" ] || { rm -rf -- "$__id_dir"; return 1; }
    [ "$__bak_size" = "$__src_size" ] || { rm -rf -- "$__id_dir"; return 1; }
    [ "$__bak_mode" = "$__src_mode" ] || { rm -rf -- "$__id_dir"; return 1; }
    tvr_failpoint after_backup && { rm -rf -- "$__id_dir"; return 9; }

    # Manifest last; only verification=verified is ever persisted.
    tvr_now_utc __now || { rm -rf -- "$__id_dir"; return 1; }
    tvr_codec_encode "$__lp" __lp_enc || { rm -rf -- "$__id_dir"; return 1; }
    tvr_same_dir_temp "$__id_dir" '.tvr-bk-manifest' __records || { rm -rf -- "$__id_dir"; return 1; }
    {
        printf 'backup\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$__bk_id" "$__rtype" "$__lp_enc" "$__src_sha" "$__src_mode" \
            "$__src_size" "$__tx_id" "$__now" 'verified'
    } > "$__records" || { rm -rf -- "$__id_dir"; return 1; }
    if ! tvr_state_write_atomic "$__id_dir/manifest.v1" "$__records" \
            "$TVR_HDR_BACKUP" backup; then
        rm -rf -- "$__id_dir"
        return 1
    fi

    __out=$__bk_id
    return 0
}

# tvr_backup_verify <root> <backup-id> — re-verify the stored original
# against its manifest (sha256, byte size, mode). rc 0 = verified.
tvr_backup_verify() {
    local root=$1 bk_id=$2
    tvr_valid_bk_id "$bk_id" || return 2
    local joined
    joined=$(tvr_backup_manifest_read "$root" "$bk_id")
    local rc=$?
    [ "$rc" -eq 0 ] || return "$rc"
    local -a f
    local IFS=$'\t'
    read -r -a f <<< "$joined"
    IFS=$' 	
'
    local bdir
    tvr_backup_dir "$root" bdir
    local original="$bdir/$bk_id/original"
    [ -f "$original" ] || return 8
    [ ! -L "$original" ] || return 8
    local sha mode size
    tvr_sha256_file "$original" sha || return 8
    [ "$sha" = "${f[4]}" ] || return 8
    tvr_file_mode "$original" mode || return 8
    [ "$mode" = "${f[5]}" ] || return 8
    size=$(wc -c < "$original" 2>/dev/null | tr -d ' ') || return 8
    [ "$size" = "${f[6]}" ] || return 8
    return 0
}

# tvr_backup_restore <root> <backup-id> <target-path> <expected-current-sha>
# Restores the exact original bytes and mode ONLY when the live target still
# matches the expected (post-apply) hash — a user-modified target is never
# overwritten (docs/STATE_MACHINES.md §8). Same-directory temp + atomic
# rename; re-verified after the rename.
tvr_backup_restore() {
    local root=$1 bk_id=$2 target=$3 expected_sha=$4
    [ -n "$expected_sha" ] && [ "$expected_sha" != '-' ] || return 2
    tvr_backup_verify "$root" "$bk_id"
    local vrc=$?
    [ "$vrc" -eq 0 ] || return "$vrc"

    local joined
    joined=$(tvr_backup_manifest_read "$root" "$bk_id") || return 8
    local -a f
    local IFS=$'\t'
    read -r -a f <<< "$joined"
    IFS=$' 	
'
    local bdir
    tvr_backup_dir "$root" bdir
    local original="$bdir/$bk_id/original"

    # Target safety: regular, non-symlink, still the transaction's version.
    [ -f "$target" ] || return 2
    [ ! -L "$target" ] || return 5
    local cur_sha
    tvr_sha256_file "$target" cur_sha || return 1
    [ "$cur_sha" = "$expected_sha" ] || return 6

    tvr_failpoint before_restore && return 9
    local dir tmp
    dir=$(dirname -- "$target") || return 2
    tvr_same_dir_temp "$dir" '.tvr-restore' tmp || return 2
    cp -- "$original" "$tmp" 2>/dev/null || { rm -f -- "$tmp"; return 1; }
    chmod "${f[5]}" -- "$tmp" 2>/dev/null || { rm -f -- "$tmp"; return 1; }
    tvr_failpoint before_restore_rename && { rm -f -- "$tmp"; return 9; }
    mv -f -- "$tmp" "$target" || { rm -f -- "$tmp"; return 1; }

    # Re-read and verify the restored target.
    local new_sha new_mode
    tvr_sha256_file "$target" new_sha || return 1
    [ "$new_sha" = "${f[4]}" ] || return 1
    tvr_file_mode "$target" new_mode || return 1
    [ "$new_mode" = "${f[5]}" ] || return 1
    tvr_failpoint after_restore && return 9
    return 0
}
