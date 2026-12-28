# lib/server.sh — Microsoft server discovery, launcher classification, and
# the profile-gated patch/restore engine (.
#
# Trusted installed module (docs/STRUCTURE.md §5).
#
# Ownership rules (docs/ARCHITECTURE.md §9, docs/SECURITY.md §7):
#   - Microsoft Remote-SSH owns the server tree
#     ($HOME/.vscode-server/bin/<commit>/). TVR only discovers and classifies.
#   - TVR modifies exactly ONE file per commit: the launcher script, and only
#     when an ENABLED reviewed profile matches it exactly (hash + structure).
#   - No enabled profile ships in this build: the profiles directory ships
#     empty, so every real launcher is refused (exit 9) until a maintainer
#     captures a QA fixture and enables a profile. The patch engine is fully
#     exercised through synthetic fixture profiles in the test suite.
#   - The patch inserts exactly one block after the launcher's ROOT
#     assignment and before its patchelf operations:
#         # Termux: isolate glibc server processes from Bionic preload.
#         unset LD_PRELOAD
#   - Never patch the Node ELF binary, server-main.js, or any other file.
#   - Fail closed on: unknown structure, zero/multiple anchors, hash
#     mismatch, symlink, backup conflict, or an already-patched shape that
#     differs from the profile.

TVR_SERVER_PATCH_LINES='# Termux: isolate glibc server processes from Bionic preload.
unset LD_PRELOAD'
# Scratch record path used by profile reads (set per call by the callers).
tvr_server_work_rec=$(mktemp "${TMPDIR:-/tmp}/tvr-srv-prof.XXXXXX" 2>/dev/null) || tvr_server_work_rec=''
# Profile ids this build accepts (docs/DATA_CONTRACTS.md §9: "V1 accepts
# only profile ids compiled into the release"). The synthetic id is for the
# test suite. `real-aarch64-1-151-1` covers the live-captured launcher of
# the 1.151.1 server build on AArch64 (fixture evidence: docs/CONTEXT.md
# QA record); the production profile file is installed locally, never
# shipped in the public repository.
TVR_SERVER_PROFILE_IDS='synthetic-test real-aarch64-1-151-1'

# ---------------------------------------------------------------------------
# Discovery (docs/IDENTITY_MODEL.md §3).
# ---------------------------------------------------------------------------

# tvr_server_bin_root <home> <out> — the per-user server bin root.
tvr_server_bin_root() {
    local -n __out=$2
    __out="$1/.vscode-server/bin"
}

# tvr_server_list_commits <bin-root> <out-list> — newline list of commit
# directory NAMES (hex tokens only; anything else is ignored, never guessed).
tvr_server_list_commits() {
    local bin_root=$1 outvar=$2
    local -n __out=$outvar
    __out=''
    [ -d "$bin_root" ] || return 0
    local d name
    for d in "$bin_root"/*; do
        [ -d "$d" ] || continue
        name=${d##*/}
        case $name in
            [0-9a-f]*) [ "${#name}" -ge 8 ] && [ "${#name}" -le 64 ] || continue ;;
            *) continue ;;
        esac
        __out="${__out:+$__out$'\n'}$name"
    done
    return 0
}

# tvr_server_launcher_rel <commit-dir> <out> — the launcher's relative name.
# Microsoft renamed the launcher across server versions ('bin/code-server-
# linux.sh' upstream, 'bin/code-server' in current builds); the installed
# name is discovered per commit, never hard-coded (R-05 maintenance rule).
tvr_server_launcher_rel() {
    local -n __out=$2
    if [ -f "$1/bin/code-server-linux.sh" ]; then
        __out='bin/code-server-linux.sh'
    elif [ -f "$1/bin/code-server" ]; then
        __out='bin/code-server'
    else
        __out='bin/code-server-linux.sh'
    fi
}

# tvr_server_launcher_path <commit-dir> <out> — the expected launcher path.
tvr_server_launcher_path() {
    local -n __out=$2
    local __rel
    tvr_server_launcher_rel "$1" __rel
    __out="$1/$__rel"
}

# ---------------------------------------------------------------------------
# Launcher classification (docs/STATE_MACHINES.md §5).
# tvr_server_classify <commit-dir> <profile-path-or-''> <out-state> <out-detail>
# States: NOT_DISCOVERED, NO_LAUNCHER, INCOMPLETE, UNKNOWN_PROFILE,
#         PROFILE_MATCHED, ALREADY_PATCHED, STRUCTURE_MISMATCH
# ---------------------------------------------------------------------------
tvr_server_classify() {
    # tvr_server_profile_load needs its own scratch record file; a stale or
    # unset path would mix records across scenarios.
    if [ -z "${tvr_server_work_rec:-}" ] || [ -e "${tvr_server_work_rec:-}" ]; then
        tvr_server_work_rec=$(mktemp "${TMPDIR:-/tmp}/tvr-srv-prof.XXXXXX") 2>/dev/null \
            || { tvr_err 'classify: cannot create a scratch record file'; return "$TVR_EXIT_FAIL"; }
        tvr_register_cleanup "$tvr_server_work_rec"
    fi
    local commit_dir=$1 profile_path=${2:-}
    local -n __state=$3
    local -n __detail=$4
    __state='NOT_DISCOVERED'
    __detail=''

    local launcher launcher_rel=''
    tvr_server_launcher_path "$commit_dir" launcher
    if [ ! -d "$commit_dir" ]; then
        __detail='commit directory absent'
        return 0
    fi
    __state='DISCOVERED'
    if [ ! -f "$launcher" ]; then
        __state='NO_LAUNCHER'
        __detail="launcher=HOME/.vscode-server/<commit>/{bin/code-server-linux.sh|bin/code-server}(both absent)"
        return 0
    fi
    # Node sits at the commit root in current builds and under bin/ in the
    # upstream layout; accept either (the launcher resolves $ROOT/... the
    # same way at runtime).
    if [ ! -f "$commit_dir/out/server-main.js" ] \
            || { [ ! -f "$commit_dir/node" ] && [ ! -f "$commit_dir/bin/node" ]; }; then
        __state='INCOMPLETE'
        __detail='the commit lacks node (root or bin/) or out/server-main.js (installation incomplete)'
        return 0
    fi
    if [ -L "$launcher" ]; then
        __state='STRUCTURE_MISMATCH'
        __detail='the launcher is a symlink; refused (docs/SECURITY.md §5)'
        return 0
    fi

    # Profile gate: exactly one profile file, id compiled in, status enabled.
    if [ -z "$profile_path" ] || [ ! -f "$profile_path" ]; then
        __state='UNKNOWN_PROFILE'
        __detail='no enabled profile covers this launcher; the patch engine refuses (exit 9)'
        return 0
    fi
    local prof_id='' prof_status='' prof_sha=''
    local rec="$tvr_server_work_rec"
    if ! tvr_state_read "$profile_path" "$TVR_HDR_LAUNCHER_PROFILE" profile "$rec"; then
        __state='UNKNOWN_PROFILE'
        __detail='the profile file failed strict validation'
        return 0
    fi
    local line IFS=$'\t' f
    while IFS= read -r line; do
        read -r -a f <<< "$line"
        case ${f[1]} in
            profile_id) tvr_codec_decode "${f[2]}" prof_id ;;
            profile_status) tvr_codec_decode "${f[2]}" prof_status ;;
            fixture_sha256) tvr_codec_decode "${f[2]}" prof_sha ;;
        esac
    done < "$rec"
    IFS=$' 	
'
    case " $TVR_SERVER_PROFILE_IDS " in
        *" $prof_id "*) ;;
        *)
            __state='UNKNOWN_PROFILE'
            __detail="profile id '$prof_id' is not compiled into this build"
            return 0
            ;;
    esac
    [ "$prof_status" = 'enabled' ] || {
        __state='UNKNOWN_PROFILE'
        __detail="profile '$prof_id' status is $prof_status, not enabled"
        return 0
    }

    # Structure gate: exactly one ROOT assignment, exactly one custom-glibc
    # condition line after it.
    local n_root=0 n_cond=0 n_patched=0 line
    while IFS= read -r line || [ -n "$line" ]; do
        case $line in
            ROOT=*) n_root=$((n_root + 1)) ;;
            *VSCODE_SERVER_CUSTOM_GLIBC_LINKER*VSCODE_SERVER_CUSTOM_GLIBC_PATH*) n_cond=$((n_cond + 1)) ;;
            *'unset LD_PRELOAD'*) n_patched=$((n_patched + 1)) ;;
        esac
    done < "$launcher"
    if [ "$n_root" -ne 1 ] || [ "$n_cond" -ne 1 ]; then
        __state='STRUCTURE_MISMATCH'
        __detail="structure anchors wrong: ROOT assignments=$n_root custom-glibc conditions=$n_cond (need exactly 1 each)"
        return 0
    fi

    # Already-patched check BEFORE the hash gate: a patched launcher has
    # different bytes than the original profile — that is expected and must
    # be reported as ALREADY_PATCHED, not refused as a hash mismatch.
    if [ "$n_patched" -ge 1 ]; then
        __state='ALREADY_PATCHED'
        __detail='the launcher already contains the patch insertion'
        return 0
    fi

    # Hash gate: the launcher bytes must equal the reviewed fixture bytes.
    local sha
    tvr_sha256_file "$launcher" sha || {
        __state='STRUCTURE_MISMATCH'
        __detail='the launcher hash could not be computed'
        return 0
    }
    if [ "$sha" != "$prof_sha" ]; then
        __state='UNKNOWN_PROFILE'
        __detail="launcher sha256 does not match the reviewed profile fixture (launcher=$sha profile=$prof_sha)"
        return 0
    fi
    __state='PROFILE_MATCHED'
    __detail="profile '$prof_id' matches: hash and structure verified"
    return 0
}

# ---------------------------------------------------------------------------
# tvr_server_collect_scan_rows <record-file> — the `server scan` rows.
# ---------------------------------------------------------------------------
tvr_server_collect_scan_rows() {
    local record=$1
    local home=${HOME:-}
    local bin_root commits commit launcher
    tvr_server_bin_root "$home" bin_root
    if [ ! -d "$bin_root" ]; then
        tvr_diag_add "$record" server.scan SKIP \
            "no server installed (normal before the first Remote-SSH connection)" \
            "server root=HOME/.vscode-server/bin(absent); the desktop extension downloads its server (R-01/R-04)" \
            '-' 'connect once from the desktop client, then run tvr server scan' Microsoft
        return 0
    fi
    tvr_server_list_commits "$bin_root" commits
    if [ -z "$commits" ]; then
        tvr_diag_add "$record" server.scan WARN \
            'the server root exists but contains no commit directories' \
            "server root=HOME/.vscode-server/bin" '-' \
            'connect from the desktop client; if a connection just failed, capture a sanitized report' Microsoft
        return 0
    fi
    local n=0
    while IFS= read -r commit; do
        [ -n "$commit" ] || continue
        n=$((n + 1))
        local state='' detail=''
        # The scan contract (API_SPEC §3) classifies against the configured
        # launcher profile; with no profile configured every launcher is
        # UNKNOWN_PROFILE (fail closed).
        tvr_server_classify "$bin_root/$commit" "${tvr_server_profile_path:-}" state detail
        tvr_diag_add "$record" "server.commit.$commit" "$state" \
            "commit $commit: $detail" \
            "commit=$commit state=$state" \
            "state=$state" \
            'patching requires an enabled reviewed profile; unknown launchers are never modified' Microsoft
    done <<< "$commits"
    if [ "$n" -gt 0 ]; then
        tvr_diag_add "$record" server.scan.summary PASS \
            "$n commit directory(ies) discovered and classified" \
            "commits=$n" "commits=$n" '-' Microsoft
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Profile loading (strict TSV; docs/DATA_CONTRACTS.md §9).
# tvr_server_profile_load <path> <out-id> <out-sha> <out-status> <out-mode>
# ---------------------------------------------------------------------------
tvr_server_profile_load() {
    local path=$1
    local -n __id=$2
    local -n __sha=$3
    local -n __status=$4
    local -n __mode=$5
    __id=''; __sha=''; __status=''; __mode=''
    [ -f "$path" ] || return 1
    local rec="$tvr_server_work_rec"
    tvr_state_read "$path" "$TVR_HDR_LAUNCHER_PROFILE" profile "$rec" || return 1
    local line IFS=$'\t' f
    while IFS= read -r line; do
        read -r -a f <<< "$line"
        case ${f[1]} in
            profile_id)     tvr_codec_decode "${f[2]}" __id ;;
            fixture_sha256) tvr_codec_decode "${f[2]}" __sha ;;
            profile_status) tvr_codec_decode "${f[2]}" __status ;;
            fixture_mode)   tvr_codec_decode "${f[2]}" __mode ;;
        esac
    done < "$rec"
    IFS=$' 	
'
    case " $TVR_SERVER_PROFILE_IDS " in
        *" $__id "*) ;;
        *) return 1 ;;
    esac
    [ "$__status" = 'enabled' ] || return 1
    tvr_valid_sha256 "$__sha" && [ "$__sha" != '-' ] || return 1
    return 0
}

# tvr_server_patch_cmd <commit> [--dry-run] [--yes]
server_patch_cmd() {
    local commit=${1:-}
    [ -n "$commit" ] || tvr_die "$TVR_EXIT_USAGE" 'server patch requires a commit id'
    shift
    local dry_run=0 approved=0
    while [ "$#" -gt 0 ]; do
        case $1 in
            --dry-run) dry_run=1 ;;
            --yes) approved=1 ;;
            *) tvr_die "$TVR_EXIT_USAGE" "unknown option for server patch: $1" ;;
        esac
        shift
    done
    case $commit in
        [0-9a-f]*) [ "${#commit}" -ge 8 ] && [ "${#commit}" -le 64 ] || tvr_die "$TVR_EXIT_USAGE" 'malformed commit id' ;;
        *) tvr_die "$TVR_EXIT_USAGE" 'malformed commit id' ;;
    esac

    local home=${HOME:-}
    local bin_root commit_dir launcher
    tvr_server_bin_root "$home" bin_root
    commit_dir="$bin_root/$commit"
    tvr_server_launcher_path "$commit_dir" launcher
    tvr_server_launcher_rel "$commit_dir" launcher_rel

    local state='' detail=''
    tvr_server_classify "$commit_dir" "${tvr_server_profile_path:-}" state detail
    case $state in
        PROFILE_MATCHED) : ;;
        ALREADY_PATCHED)
            tvr_err "server patch: the launcher is already patched; nothing to do (idempotent)"
            return "$TVR_EXIT_OK"
            ;;
        UNKNOWN_PROFILE)
            tvr_err "server patch: $detail"
            return "$TVR_EXIT_UNKNOWN_LAUNCHER"
            ;;
        STRUCTURE_MISMATCH)
            tvr_err "server patch: $detail"
            return "$TVR_EXIT_UNKNOWN_LAUNCHER"
            ;;
        *)
            tvr_err "server patch: cannot patch a $state launcher"
            return "$TVR_EXIT_UNKNOWN_LAUNCHER"
            ;;
    esac

    # Profile facts.
    local prof_id='' prof_sha='' prof_status='' prof_mode=''
    tvr_server_profile_load "${tvr_server_profile_path:-}" prof_id prof_sha prof_status prof_mode || {
        tvr_err 'server patch: the profile could not be loaded'
        return "$TVR_EXIT_UNKNOWN_LAUNCHER"
    }

    if [ "$dry_run" -eq 1 ]; then
        tvr_out 'server patch — plan (dry-run: no action will be taken)'
        tvr_out "  commit: $commit"
        tvr_out "  launcher: HOME/.vscode-server/bin/$commit/$launcher_rel"
        tvr_out "  profile: $prof_id (enabled; fixture sha256 and structure verified)"
        tvr_out '  insertion: exactly one block after the ROOT assignment:'
        printf '%s\n' "$TVR_SERVER_PATCH_LINES" | sed 's/^/    | /'
        tvr_out '  validation: single insertion, post-write hash, backup hash, mode preserved'
        tvr_out '  rollback: transaction-backed; the backup restores the exact prior bytes'
        return "$TVR_EXIT_OK"
    fi

    # ---- Mutating path: transaction -> lock -> backup -> apply -> verify --
    local tx_id=''
    if ! tvr_tx_begin server-patch '' tx_id; then
        tvr_err 'server patch: could not create the transaction manifest'
        return "$TVR_EXIT_FAIL"
    fi
    local pre_sha=''
    tvr_sha256_file "$launcher" pre_sha || { tvr_tx_abort "$tx_id"; return "$TVR_EXIT_FAIL"; }
    local mode_before=''
    tvr_file_mode "$launcher" mode_before || { tvr_tx_abort "$tx_id"; return "$TVR_EXIT_FAIL"; }
    tvr_tx_add_target "$tx_id" 't-launcher' server-launcher \
        "VSCODE_SERVER:$commit/$launcher_rel" "$pre_sha" "$mode_before"
    tvr_tx_add_step "$tx_id" 'backup:launcher' 't-launcher' planned '-'
    tvr_tx_add_step "$tx_id" 'patch:launcher' 't-launcher' planned '-'
    tvr_tx_add_step "$tx_id" 'verify:launcher' 't-launcher' planned '-'
    tvr_tx_set_approval "$tx_id" approved

    tvr_lock_acquire '' 'server-patch' "$tx_id"
    local lrc=$?
    if [ "$lrc" -ne 0 ]; then
        tvr_tx_set_final_state "$tx_id" aborted
        return "$lrc"
    fi

    local state_root
    tvr_state_root state_root
    local bk_id=''
    if ! tvr_backup_create "$state_root" "$launcher" server-launcher \
            "VSCODE_SERVER:$commit/bin/code-server-linux.sh" "$tx_id" bk_id; then
        tvr_err 'server patch: backup failed; target untouched'
        tvr_tx_set_final_state "$tx_id" aborted
        tvr_lock_release
        return "$TVR_EXIT_FAIL"
    fi
    tvr_tx_set_step_state "$tx_id" 0001 succeeded 0
    tvr_tx_set_target_state "$tx_id" 't-launcher' backed_up_target 2>/dev/null || true
    tvr_tx_set_step_state "$tx_id" 0002 started '-'

    # Apply: insert the block after the ROOT assignment line.
    local tmp
    tvr_same_dir_temp "$(dirname -- "$launcher")" '.tvr-patch' tmp || {
        tvr_err 'server patch: could not create the temp file; target untouched'
        tvr_tx_set_final_state "$tx_id" aborted
        tvr_lock_release
        return "$TVR_EXIT_FAIL"
    }
    local line inserted=0
    while IFS= read -r line || [ -n "$line" ]; do
        printf '%s\n' "$line" >> "$tmp"
        case $line in
            ROOT=*)
                printf '%s\n' "$TVR_SERVER_PATCH_LINES" >> "$tmp"
                inserted=$((inserted + 1))
                ;;
        esac
    done < "$launcher"
    if [ "$inserted" -ne 1 ]; then
        rm -f -- "$tmp"
        tvr_err "server patch: the insertion point matched $inserted time(s); target untouched"
        tvr_tx_set_final_state "$tx_id" aborted
        tvr_lock_release
        return "$TVR_EXIT_UNKNOWN_LAUNCHER"
    fi
    chmod "$mode_before" -- "$tmp" 2>/dev/null
    if ! mv -f -- "$tmp" "$launcher"; then
        rm -f -- "$tmp"
        tvr_err 'server patch: atomic rename failed; target untouched'
        tvr_tx_set_final_state "$tx_id" aborted
        tvr_lock_release
        return "$TVR_EXIT_FAIL"
    fi
    tvr_tx_set_step_state "$tx_id" 0002 succeeded 0
    local post_sha_tmp=''
    tvr_sha256_file "$launcher" post_sha_tmp
    tvr_tx_set_target_field "$tx_id" 't-launcher' 5 "$post_sha_tmp"
    tvr_tx_set_target_field "$tx_id" 't-launcher' 8 "$bk_id"

    # Verify: exactly one insertion, post hash, mode, backup integrity.
    # The restore precondition uses the patch-insertion presence check
    # (not a recorded post-sha), so no target-record update is needed here.
    if ! tvr_tx_set_step_state "$tx_id" 0003 started '-'; then
        tvr_err 'server patch: manifest update failed after the patch (target patched)'
        tvr_tx_set_final_state "$tx_id" external-state-unknown
        tvr_lock_release
        return "$TVR_EXIT_FAIL"
    fi
    local post_sha='' post_mode='' n_patch=0 vline
    tvr_sha256_file "$launcher" post_sha || post_sha=''
    tvr_file_mode "$launcher" post_mode || post_mode=''
    while IFS= read -r vline; do
        case $vline in *'unset LD_PRELOAD'*) n_patch=$((n_patch + 1)) ;; esac
    done < "$launcher"
    if [ "$n_patch" -ne 1 ] || [ -z "$post_sha" ] || [ "$post_mode" != "$mode_before" ] \
            || ! tvr_backup_verify "$state_root" "$bk_id"; then
        # Roll back only the launcher: exact original bytes from the backup.
        if tvr_backup_restore "$state_root" "$bk_id" "$launcher" "$pre_sha" 2>/dev/null; then
            tvr_err 'server patch: validation failed; the launcher was restored to the exact original bytes'
            tvr_tx_set_final_state "$tx_id" aborted
        else
            tvr_err 'server patch: validation failed AND the restore failed; manual recovery required (the backup is intact)'
            tvr_tx_set_final_state "$tx_id" rollback-incomplete
        fi
        tvr_tx_set_step_state "$tx_id" 0003 failed 1
        tvr_lock_release
        return "$TVR_EXIT_VALIDATION_ROLLED_BACK"
    fi
    tvr_tx_set_step_state "$tx_id" 0003 succeeded 0
    tvr_tx_set_target_validation "$tx_id" 't-launcher' passed

    tvr_tx_commit "$tx_id"
    tvr_lock_release
    tvr_out 'server patch — RESULT: committed'
    tvr_out "  commit: $commit (profile $prof_id)"
    tvr_out "  launcher patched with exactly one insertion; backup $bk_id verifies"
    tvr_out '  next: reconnect from the desktop so Microsoft launcher runs the patched script'
    return "$TVR_EXIT_OK"
}

# ---------------------------------------------------------------------------
# server verify <commit> (read-only).
# ---------------------------------------------------------------------------
server_verify_cmd() {
    local commit=${1:-}
    [ -n "$commit" ] || tvr_die "$TVR_EXIT_USAGE" 'server verify requires a commit id'
    local home=${HOME:-}
    local bin_root commit_dir launcher
    tvr_server_bin_root "$home" bin_root
    commit_dir="$bin_root/$commit"
    tvr_server_launcher_path "$commit_dir" launcher
    tvr_server_launcher_rel "$commit_dir" launcher_rel

    local tmp record
    tmp=$(tvr_make_temp_root) || tvr_die "$TVR_EXIT_FAIL" 'cannot create a temporary root'
    tvr_register_cleanup "$tmp"
    record=$tmp/checks.tsv
    : > "$record" || tvr_die "$TVR_EXIT_FAIL" 'cannot write the check record'

    local state='' detail=''
    tvr_server_classify "$commit_dir" "${tvr_server_profile_path:-}" state detail
    tvr_diag_add "$record" "server.verify.$commit" "$state" \
        "commit $commit: $detail" \
        "commit=$commit state=$state" \
        "state=$state" \
        'unknown launchers are never modified; see docs for the profile gate' Microsoft

    if [ -f "$launcher" ]; then
        local sha='' mode='' n_patch=0 line
        tvr_sha256_file "$launcher" sha || sha='-'
        tvr_file_mode "$launcher" mode || mode='-'
        while IFS= read -r line; do
            case $line in *'unset LD_PRELOAD'*) n_patch=$((n_patch + 1)) ;; esac
        done < "$launcher"
        tvr_diag_add "$record" "server.verify.$commit.launcher" PASS \
            'launcher facts collected' \
            "sha256=$sha mode=$mode patch_insertions=$n_patch size=$(wc -c < "$launcher" 2>/dev/null | tr -d ' ')" \
            "sha256=$sha" '-' Microsoft
    fi
    tvr_diag_render "$record" text 0
    return "$TVR_EXIT_OK"
}

# ---------------------------------------------------------------------------
# server restore <commit> (mutating; conditional).
# ---------------------------------------------------------------------------
server_restore_cmd() {
    local commit=${1:-}
    [ -n "$commit" ] || tvr_die "$TVR_EXIT_USAGE" 'server restore requires a commit id'
    shift
    local dry_run=0 approved=0
    while [ "$#" -gt 0 ]; do
        case $1 in
            --dry-run) dry_run=1 ;;
            --yes) approved=1 ;;
            *) tvr_die "$TVR_EXIT_USAGE" "unknown option for server restore: $1" ;;
        esac
        shift
    done

    local home=${HOME:-}
    local bin_root commit_dir launcher
    tvr_server_bin_root "$home" bin_root
    commit_dir="$bin_root/$commit"
    tvr_server_launcher_path "$commit_dir" launcher
    tvr_server_launcher_rel "$commit_dir" launcher_rel

    # Find the newest verified backup for this launcher.
    local state_root
    tvr_state_root state_root
    local bk_dir bk_id='' bk_manifest
    for bk_dir in "$state_root/backups"/*/; do
        [ -d "$bk_dir" ] || continue
        bk_manifest="${bk_dir}manifest.v1"
        [ -f "$bk_manifest" ] || continue
        if grep -q "server-launcher" "$bk_manifest" 2>/dev/null \
                && grep -q "VSCODE_SERVER:$commit/$launcher_rel" "$bk_manifest" 2>/dev/null; then
            bk_id=${bk_dir%/}
            bk_id=${bk_id##*/}
        fi
    done
    if [ -z "$bk_id" ]; then
        tvr_err "server restore: no verified launcher backup found for commit $commit"
        return "$TVR_EXIT_FAIL"
    fi

    if [ "$dry_run" -eq 1 ]; then
        tvr_out "server restore — plan (dry-run): would restore $launcher from backup $bk_id"
        return "$TVR_EXIT_OK"
    fi
    if [ "$approved" -ne 1 ]; then
        tvr_out "server restore — plan: restore the original launcher bytes from backup $bk_id"
        tvr_out '  approval required: re-run with --yes after reviewing'
        return "$TVR_EXIT_DECLINED"
    fi

    local tx_id=''
    tvr_tx_begin server-restore '' tx_id || { tvr_err 'server restore: transaction failed'; return "$TVR_EXIT_FAIL"; }
    tvr_lock_acquire '' 'server-restore' "$tx_id" || {
        tvr_tx_set_final_state "$tx_id" aborted
        return "$TVR_EXIT_LOCK_HELD"
    }
    # The expected current hash is the launcher's post-patch hash recorded in
    # the backup flow; the backup manifest carries the ORIGINAL sha, so the
    # restore preconditions are enforced by tvr_backup_restore via the
    # expected-current hash captured from the ownership flow: we pass the
    # CURRENT hash only if a patch is present; otherwise refuse.
    local cur_sha=''
    tvr_sha256_file "$launcher" cur_sha 2>/dev/null || cur_sha=''
    local orig_sha
    orig_sha=$(tvr_backup_manifest_read "$state_root" "$bk_id" 2>/dev/null | cut -f5)
    if [ -z "$cur_sha" ]; then
        tvr_err 'server restore: the launcher is missing; nothing to restore'
        tvr_tx_abort "$tx_id"
        tvr_lock_release
        return "$TVR_EXIT_FAIL"
    fi
    if [ "$cur_sha" = "$orig_sha" ]; then
        tvr_out 'server restore: the launcher already holds the original bytes; nothing to do'
        tvr_tx_abort "$tx_id"
        tvr_lock_release
        return "$TVR_EXIT_OK"
    fi
    # Restore precondition (docs/STATE_MACHINES.md §8): the launcher must
    # still contain the TVR patch insertion. If it does, the current hash
    # IS the post-patch hash. If the insertion is gone, the launcher was
    # modified and the restore refuses (never overwrite user edits).
    local post_sha=''
    post_sha=$(tvr_server_find_post_sha "$state_root" "$commit" "$orig_sha")
    if [ -z "$post_sha" ]; then
        tvr_err 'server restore: the post-patch hash was not recorded; manual review required'
        tvr_tx_abort "$tx_id"
        tvr_lock_release
        return "$TVR_EXIT_ROLLBACK_INCOMPLETE"
    fi
    if tvr_backup_restore "$state_root" "$bk_id" "$launcher" "$post_sha"; then
        tvr_tx_set_final_state "$tx_id" committed
        tvr_lock_release
        tvr_out "server restore — RESULT: the original launcher bytes were restored (commit $commit)"
        return "$TVR_EXIT_OK"
    fi
    tvr_err 'server restore: refused or failed; the target was not modified (docs/STATE_MACHINES.md §8)'
    tvr_tx_abort "$tx_id"
    tvr_lock_release
    return "$TVR_EXIT_ROLLBACK_INCOMPLETE"
}



# tvr_server_find_post_sha <state-root> <commit> <orig-sha>
# Locates the patch-time transaction target record for this launcher and
# prints the recorded post-patch sha256. Empty output means not recorded.
tvr_server_find_post_sha() {
    local state_root=$1 commit=$2 orig_sha=$3
    local lp_enc='' launcher_rel=''
    tvr_server_launcher_rel "$HOME/.vscode-server/bin/$commit" launcher_rel
    tvr_codec_encode "VSCODE_SERVER:$commit/$launcher_rel" lp_enc || return 0
    local tx_dir manifest line f
    local IFS=$'\t'
    for tx_dir in "$state_root/transactions"/*/; do
        [ -d "$tx_dir" ] || continue
        manifest="${tx_dir}manifest.v1"
        [ -f "$manifest" ] || continue
        grep -qF "$lp_enc" "$manifest" 2>/dev/null || continue
        grep -qF "$orig_sha" "$manifest" 2>/dev/null || continue
        while IFS= read -r line; do
            case $line in
                target$'\t'*)
                    read -r -a f <<< "$line"
                    if [ "${#f[@]}" -eq 11 ] && [ "${f[3]}" = "$lp_enc" ] \
                        && [ "${f[4]}" = "$orig_sha" ] && [ "${f[5]}" != '-' ]; then
                        printf '%s\n' "${f[5]}"
                        return 0
                    fi
                    ;;
            esac
        done < "$manifest"
    done
    return 0
}

# ---------------------------------------------------------------------------
# server scan (read-only entry).
# ---------------------------------------------------------------------------
server_scan_cmd() {
    local verbose=0 format=text
    while [ "$#" -gt 0 ]; do
        case $1 in
            --verbose) verbose=1 ;;
            --format)
                shift
                [ "$#" -gt 0 ] || tvr_die "$TVR_EXIT_USAGE" '--format requires a value (text|tsv)'
                case $1 in text|tsv) format=$1 ;; *) tvr_die "$TVR_EXIT_USAGE" "invalid --format value: $1" ;; esac
                ;;
            --format=text|--format=tsv) format=${1#--format=} ;;
            *) tvr_die "$TVR_EXIT_USAGE" "unknown option for server scan: $1" ;;
        esac
        shift
    done

    local tmp record
    tmp=$(tvr_make_temp_root) || tvr_die "$TVR_EXIT_FAIL" 'cannot create a temporary root'
    tvr_register_cleanup "$tmp"
    record=$tmp/checks.tsv
    : > "$record" || tvr_die "$TVR_EXIT_FAIL" 'cannot write the check record'
    tvr_server_collect_scan_rows "$record"
    tvr_diag_render "$record" "$format" "$verbose"
    return "$TVR_EXIT_OK"
}
