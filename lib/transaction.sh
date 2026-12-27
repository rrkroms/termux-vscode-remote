# lib/transaction.sh — mutation lock and transaction engine skeleton
# (docs/DATA_CONTRACTS.md §7/§11, docs/STATE_MACHINES.md §2, docs/SECURITY.md §8).
#
# Trusted installed module (docs/STRUCTURE.md §5).
#
# Lock contract :
#   - One application-wide mutation lock: atomic `mkdir` of
#     <state-root>/locks/mutation, then an owner.v1 record written inside it.
#   - A held lock is NEVER removed by acquire; stale removal happens only
#     through `tvr lock recover` with proven staleness and explicit approval.
#   - Identity evidence: /proc/<pid>/stat field 22 (process start time,
#     parsed after the last ')' so spaces/parens in comm cannot shift it) and
#     /proc/sys/kernel/random/boot_id, both probed (docs/CONTEXT.md §12).
#     A '-' or unreadable identity is AMBIGUOUS: recovery is refused even
#     with --yes (API_SPEC §3: ambiguous identity is never overridden).
#   - `lock recover` is the one TVR operation that manipulates the mutation
#     lock without holding it (it cannot acquire the lock it is repairing).
#     This exemption from the AGENTS.md mutation sequence is recorded in
#     the accepted design rule and applies only to TVR-owned lock state under the state root.
#   - Removal uses a quarantine-rename sequence so a concurrent acquirer can
#     never lose its fresh lock to a racing recovery.
#
# Shared-file discipline: every state.v1/ownership.v1 write happens only with
# TVR_LOCK_HELD=1 (tvr_lock_assert_held). Transaction manifests are unique
# per transaction ID and serialized by that uniqueness; the lock is still
# required for the commit step because it updates state.v1.

# ---------------------------------------------------------------------------
# Lock plumbing.
# ---------------------------------------------------------------------------
TVR_LOCK_HELD=0
TVR_LOCK_PATH=''
TVR_LOCK_PURPOSE=''

tvr_lock_dir_path() {
    local -n __out=$2
    __out="$1/locks/mutation"
}

# tvr_lock_process_start_identity <pid> <out-var> — field 22 of
# /proc/<pid>/stat; '-' when unreadable (ambiguous evidence).
tvr_lock_process_start_identity() {
    local -n __out=$2
    local __content __rest
    [ -e "/proc/$1" ] || { __out='-'; return 1; }
    __content=$(cat "/proc/$1/stat" 2>/dev/null) || { __out='-'; return 1; }
    __rest=${__content##*) }
    # After the last ')': field 3 (state) is token 1, so field 22 is token 20.
    local -a __tokens
    read -r -a __tokens <<< "$__rest"
    if [ "${#__tokens[@]}" -ge 20 ]; then
        __out=${__tokens[19]}
        return 0
    fi
    __out='-'
    return 1
}

# tvr_lock_boot_id <out-var> — opaque boot token or '-' when unreadable.
tvr_lock_boot_id() {
    local -n __out=$1
    local __bid
    __bid=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null) || { __out='-'; return 1; }
    case $__bid in
        [0-9a-f-]*) [ -n "$__bid" ] || __bid='-' ;;
        *) __bid='-' ;;
    esac
    __out=$__bid
    [ "$__bid" != '-' ]
}

# tvr_lock_owner_write <lock-dir> <purpose> <tx-id-or-dash>
# Writes owner.v1 inside an already-created lock directory (temp + rename).
tvr_lock_owner_write() {
    local lock_dir=$1 purpose=$2 tx_id=$3
    local pid identity boot now records
    pid=$$
    tvr_lock_process_start_identity "$pid" identity
    tvr_lock_boot_id boot || boot='-'
    tvr_now_utc now || return 1
    tvr_same_dir_temp "$lock_dir" '.tvr-owner' records || return 1
    {
        printf 'owner\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$pid" "${identity:--}" "${boot:--}" "$now" "${tx_id:--}" \
            "$TVR_VERSION" "$purpose"
    } > "$records" || return 1
    tvr_state_write_atomic "$lock_dir/owner.v1" "$records" \
        "$TVR_HDR_LOCK_OWNER" lock-owner
}

# tvr_lock_classify [root] <out-status> <out-detail>
# status: absent | live-verified | stale-evidenced | ambiguous
# detail: reason tokens (boot-id-mismatch | process-absent | pid-reuse |
# metadata-missing | metadata-invalid | proc-unreadable | owner-live)
tvr_lock_classify() {
    local tvr_root=${1:-} out_status=$2 out_detail=$3
    tvr_state_root tvr_root "$tvr_root"
    local lock_dir owner_file
    tvr_lock_dir_path "$tvr_root" lock_dir
    owner_file="$lock_dir/owner.v1"
    if [ ! -d "$lock_dir" ]; then
        printf -v "$out_status" '%s' 'absent'
        printf -v "$out_detail" '%s' '-'
        return 0
    fi
    if [ ! -f "$owner_file" ]; then
        printf -v "$out_status" '%s' 'ambiguous'
        printf -v "$out_detail" '%s' 'metadata-missing'
        return 0
    fi
    local records
    records=$(mktemp "${TMPDIR:-/tmp}/tvr-lock-cls.XXXXXX") || {
        printf -v "$out_status" '%s' 'ambiguous'
        printf -v "$out_detail" '%s' 'metadata-invalid'
        return 0
    }
    tvr_register_cleanup "$records"
    tvr_state_read "$owner_file" "$TVR_HDR_LOCK_OWNER" lock-owner "$records"
    local rc=$?
    if [ "$rc" -ne 0 ]; then
        printf -v "$out_status" '%s' 'ambiguous'
        printf -v "$out_detail" '%s' 'metadata-invalid'
        return 0
    fi
    local line IFS=$'\t'
    line=$(head -n 1 -- "$records")
    local -a f
    read -r -a f <<< "$line"
    IFS=$' 	
'
    local pid=${f[1]} recorded_identity=${f[2]} recorded_boot=${f[3]}

    # Precedence : recorded '-' start-identity is AMBIGUOUS before
    # any other check — with no recorded identity, nothing can prove
    # staleness, not even an absent process (the PID may have been reused
    # while the true owner mutates). DATA_CONTRACTS §11: '-' disables
    # recovery.
    if [ "$recorded_identity" = '-' ]; then
        printf -v "$out_status" '%s' 'ambiguous'
        printf -v "$out_detail" '%s' 'metadata-invalid'
        return 0
    fi

    # Boot identity: a mismatch proves the lock predates this boot.
    local current_boot boot_readable=1
    tvr_lock_boot_id current_boot || { current_boot='-'; boot_readable=0; }
    if [ "$recorded_boot" != '-' ] && [ "$boot_readable" -eq 1 ] \
            && [ "$recorded_boot" != "$current_boot" ]; then
        printf -v "$out_status" '%s' 'stale-evidenced'
        printf -v "$out_detail" '%s' 'boot-id-mismatch'
        return 0
    fi

    # Process identity: absent process proves staleness; a live process with
    # a different start identity proves PID reuse; matching identity is live.
    if [ ! -e "/proc/$pid" ]; then
        printf -v "$out_status" '%s' 'stale-evidenced'
        printf -v "$out_detail" '%s' 'process-absent'
        return 0
    fi
    local current_identity
    if tvr_lock_process_start_identity "$pid" current_identity; then
        if [ "$recorded_identity" = "$current_identity" ]; then
            printf -v "$out_status" '%s' 'live-verified'
            printf -v "$out_detail" '%s' 'owner-live'
            return 0
        fi
        printf -v "$out_status" '%s' 'stale-evidenced'
        printf -v "$out_detail" '%s' 'pid-reuse'
        return 0
    fi
    printf -v "$out_status" '%s' 'ambiguous'
    printf -v "$out_detail" '%s' 'proc-unreadable'
    return 0
}

# tvr_lock_acquire [root] <purpose> <tx-id-or-dash>
# Atomic claim; a held or unprovable existing lock exits TVR_EXIT_LOCK_HELD.
tvr_lock_acquire() {
    local root=${1:-} purpose=${2:-} tx_id=${3:--}
    tvr_state_root root "$root"
    if [ "$TVR_LOCK_HELD" -eq 1 ]; then
        tvr_err "internal: mutation lock already held by this process"
        return "$TVR_EXIT_LOCK_HELD"
    fi
    case $purpose in
        install|runtime-install|ssh-configure|server-patch|server-restore|sync-apply|repair|rollback|uninstall|transaction) ;;
        *)
            tvr_err "internal: unknown lock purpose: $purpose"
            return "$TVR_EXIT_FAIL"
            ;;
    esac
    local lock_dir
    tvr_lock_dir_path "$root" lock_dir
    mkdir -p -- "$root/locks" 2>/dev/null
    if mkdir -- "$lock_dir" 2>/dev/null; then
        if ! tvr_lock_owner_write "$lock_dir" "$purpose" "$tx_id"; then
            rm -rf -- "$lock_dir"
            tvr_err "could not record lock ownership; mutation aborted"
            return "$TVR_EXIT_FAIL"
        fi
        TVR_LOCK_HELD=1
        TVR_LOCK_PATH="$lock_dir"
        TVR_LOCK_PURPOSE="$purpose"
        return 0
    fi
    # Distinguish an existing lock (concurrency, exit 7) from any other
    # mkdir failure (operational, exit 1) — docs/API_SPEC.md §7.
    if [ ! -d "$lock_dir" ]; then
        tvr_err "could not create the mutation lock under the TVR state root; check state-root writability and disk space"
        return "$TVR_EXIT_FAIL"
    fi
    # Lock exists: classify for the message; never remove it here.
    local status detail
    tvr_lock_classify "$root" status detail
    case $status in
        live-verified)
            tvr_err "mutation lock held by a live process (purpose: $(tvr_lock_purpose_of "$root" 2>/dev/null || printf '?')); run 'tvr lock inspect'"
            ;;
        stale-evidenced)
            tvr_err "mutation lock is stale ($detail); run 'tvr lock recover --dry-run' to review"
            ;;
        *)
            tvr_err "mutation lock owner identity is ambiguous ($detail); manual review required, 'tvr lock recover' will refuse"
            ;;
    esac
    return "$TVR_EXIT_LOCK_HELD"
}

tvr_lock_purpose_of() {
    local root=$1 records line IFS=$'\t' f
    tvr_state_root root "$root"
    local lock_dir
    tvr_lock_dir_path "$root" lock_dir
    records=$(mktemp "${TMPDIR:-/tmp}/tvr-lock-p.XXXXXX") || return 1
    tvr_register_cleanup "$records"
    tvr_state_read "$lock_dir/owner.v1" "$TVR_HDR_LOCK_OWNER" lock-owner "$records" || return 1
    line=$(head -n 1 -- "$records")
    read -r -a f <<< "$line"
    printf '%s' "${f[7]}"
}

tvr_lock_assert_held() {
    [ "$TVR_LOCK_HELD" -eq 1 ] && [ -n "$TVR_LOCK_PATH" ] && [ -d "$TVR_LOCK_PATH" ]
}

tvr_lock_release() {
    if [ "$TVR_LOCK_HELD" -eq 1 ] && [ -n "$TVR_LOCK_PATH" ]; then
        rm -rf -- "$TVR_LOCK_PATH"
    fi
    TVR_LOCK_HELD=0
    TVR_LOCK_PATH=''
    TVR_LOCK_PURPOSE=''
}

# ---------------------------------------------------------------------------
# Lock reporting and recovery. Internal functions take an injectable root
# (tests use fixtures); the CLI wrappers derive the real state root.
# ---------------------------------------------------------------------------

# tvr_lock_report [root] — human-readable lock classification (read-only).
tvr_lock_report() {
    local tvr_root=${1:-}
    tvr_state_root tvr_root "$tvr_root"
    local status detail purpose
    tvr_lock_classify "$tvr_root" status detail
    tvr_out "TVR mutation lock"
    case $status in
        absent)
            tvr_out "  state:      absent (no mutation in progress)"
            tvr_out "  owner:      -"
            ;;
        live-verified)
            purpose=$(tvr_lock_purpose_of "$tvr_root" 2>/dev/null || printf '-')
            tvr_out "  state:      live-verified (a mutation may be running)"
            tvr_out "  owner:      verifiable (purpose: $purpose)"
            tvr_out "  action:     wait; recovery is not applicable"
            ;;
        stale-evidenced)
            purpose=$(tvr_lock_purpose_of "$tvr_root" 2>/dev/null || printf '-')
            tvr_out "  state:      stale-evidenced ($detail)"
            tvr_out "  owner:      recorded purpose: $purpose"
            tvr_out "  action:     run 'tvr lock recover --dry-run' to review, then recover"
            ;;
        *)
            tvr_out "  state:      ambiguous ($detail)"
            tvr_out "  owner:      NOT verifiable"
            tvr_out "  action:     manual review required; 'tvr lock recover' will refuse (docs/SECURITY.md §8)"
            ;;
    esac
    return "$TVR_EXIT_OK"
}

# tvr_lock_recover <root> <dry-run|approved|unapproved>
# Returns: 0 recovered/reported/nothing-to-do; 7 live-verified; 6 ambiguous;
# 4 declined (stale + unapproved); 1 operational failure. Only a
# stale-evidenced lock in approved mode is removed, via the
# quarantine-rename sequence . Every mode classifies first: live
# and ambiguous locks are never touched, regardless of approval.
tvr_lock_recover() {
    local tvr_root=${1:-} mode=${2:-}
    tvr_state_root tvr_root "$tvr_root"
    case $mode in
        dry-run|approved|unapproved) ;;
        *) return "$TVR_EXIT_USAGE" ;;
    esac
    local status detail
    tvr_lock_classify "$tvr_root" status detail
    case $status in
        absent)
            tvr_out "nothing to recover: no mutation lock exists"
            return "$TVR_EXIT_OK"
            ;;
        live-verified)
            tvr_err "lock is held by a live, verifiable process; recovery refused"
            return "$TVR_EXIT_LOCK_HELD"
            ;;
        ambiguous)
            tvr_err "lock owner identity is ambiguous ($detail); recovery refused even with --yes; manual intervention required"
            return "$TVR_EXIT_ROLLBACK_INCOMPLETE"
            ;;
        stale-evidenced)
            ;;
    esac

    if [ "$mode" = 'dry-run' ]; then
        tvr_out "dry-run: would recover stale mutation lock ($detail)"
        return "$TVR_EXIT_OK"
    fi
    if [ "$mode" = 'unapproved' ]; then
        tvr_err "recovering a stale lock is a mutation; re-run with --yes after reviewing 'tvr lock inspect'"
        return "$TVR_EXIT_DECLINED"
    fi

    # Quarantine-rename sequence : never rm the live path after a
    # time-of-check gap; a racing acquirer's fresh lock is detected and kept.
    local lock_dir quarantine
    tvr_lock_dir_path "$tvr_root" lock_dir
    local owner_file="$lock_dir/owner.v1"
    local pre_hash
    tvr_sha256_file "$owner_file" pre_hash || return "$TVR_EXIT_FAIL"
    quarantine="$lock_dir.recovered-$$"
    tvr_failpoint before_recover_rename && return "$TVR_EXIT_FAIL"
    mv -- "$lock_dir" "$quarantine" || return "$TVR_EXIT_FAIL"
    local post_hash
    if ! tvr_sha256_file "$quarantine/owner.v1" post_hash \
            || [ "$post_hash" != "$pre_hash" ]; then
        mv -- "$quarantine" "$lock_dir" 2>/dev/null
        tvr_err "lock changed during recovery; operation aborted, lock restored"
        return "$TVR_EXIT_LOCK_HELD"
    fi
    rm -rf -- "$quarantine"
    tvr_out "stale mutation lock recovered ($detail)"
    return "$TVR_EXIT_OK"
}

# ---------------------------------------------------------------------------
# CLI commands: `tvr lock inspect` (read-only) and `tvr lock recover`.
# ---------------------------------------------------------------------------
lock_cmd_inspect() {
    if [ "$#" -gt 0 ]; then
        tvr_die "$TVR_EXIT_USAGE" "lock inspect takes no options"
    fi
    tvr_lock_report
    return "$TVR_EXIT_OK"
}

lock_cmd_recover() {
    local dry_run=0 approved=0
    while [ "$#" -gt 0 ]; do
        case $1 in
            --dry-run) dry_run=1 ;;
            --yes) approved=1 ;;
            *) tvr_die "$TVR_EXIT_USAGE" "unknown option for lock recover: $1" ;;
        esac
        shift
    done
    local root mode
    tvr_state_root root
    if [ "$dry_run" -eq 1 ]; then
        mode='dry-run'
    elif [ "$approved" -eq 1 ]; then
        mode='approved'
    else
        mode='unapproved'
    fi
    tvr_lock_recover "$root" "$mode"
}

# ---------------------------------------------------------------------------
# Transaction lifecycle (docs/STATE_MACHINES.md §2). Manifest is written
# before any apply step and updated after each completed step; an
# interrupted APPLYING transaction is never assumed rolled back.
# ---------------------------------------------------------------------------

# tvr_tx_manifest_path [root] <tx-id> <out-var>
tvr_tx_manifest_path() {
    local -n __out=$3
    local __mroot
    tvr_state_root __mroot "$1"
    __out="$__mroot/transactions/$2/manifest.v1"
}

# tvr_tx_rewrite <tx-id> [root] — rewrites the manifest from the records
# file in $TVR_TX_RECORDS (set by the modify helpers), validating fully.
tvr_tx_rewrite() {
    local tx_id=$1 root=${2:-}
    local manifest
    tvr_tx_manifest_path "$root" "$tx_id" manifest
    tvr_state_write_atomic "$manifest" "${TVR_TX_RECORDS:-}" \
        "$TVR_HDR_TRANSACTION" transaction
}

# tvr_tx_modify <tx-id> [root] <modifier-function> [args...]
# Loads the manifest records into $TVR_TX_RECORDS, runs the modifier function
# (which may edit the records file), then rewrites atomically. Strict read
# first: a corrupt manifest is never silently modified.
tvr_tx_modify() {
    local tx_id=$1 root=${2:-} modifier=$3
    shift 3
    local manifest records
    tvr_tx_manifest_path "$root" "$tx_id" manifest
    [ -f "$manifest" ] || return 2
    records=$(mktemp "${TMPDIR:-/tmp}/tvr-tx-mod.XXXXXX") || return 1
    tvr_register_cleanup "$records"
    tvr_state_read "$manifest" "$TVR_HDR_TRANSACTION" transaction "$records"
    local rc=$?
    [ "$rc" -eq 0 ] || return "$rc"
    TVR_TX_RECORDS="$records"
    "$modifier" "$@"
    local mrc=$?
    [ "$mrc" -eq 0 ] || return "$mrc"
    tvr_tx_rewrite "$tx_id" "$root"
    local wrc=$?
    unset TVR_TX_RECORDS
    return "$wrc"
}

# --- modifier helpers (operate on $TVR_TX_RECORDS; internal) ---
tvr_tx_mod_meta() {
    # The records file is provided by tvr_tx_modify via TVR_TX_RECORDS.
    local key=$1 value_enc=$2 records=${TVR_TX_RECORDS:-}
    local tmp
    tvr_same_dir_temp "$(dirname -- "$records")" '.tvr-tx-meta' tmp || return 1
    local found=0 line
    while IFS= read -r line; do
        case $line in
            "meta"$'\t'"$key"$'\t'*)
                printf 'meta\t%s\t%s\n' "$key" "$value_enc" >> "$tmp"
                found=1
                ;;
            *)
                printf '%s\n' "$line" >> "$tmp"
                ;;
        esac
    done < "$records"
    [ "$found" -eq 1 ] || { rm -f -- "$tmp"; return 1; }
    mv -f -- "$tmp" "$records"
}

tvr_tx_mod_target_state() {
    local target_id=$1 field_index=$2 value=$3 records=${TVR_TX_RECORDS:-}
    local tmp
    tvr_same_dir_temp "$(dirname -- "$records")" '.tvr-tx-target' tmp || return 1
    local found=0 line IFS=$'\t' f
    while IFS= read -r line; do
        case $line in
            target$'\t'"$target_id"$'\t'*)
                read -r -a f <<< "$line"
                f[$field_index]=$value
                printf 'target\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                    "${f[1]}" "${f[2]}" "${f[3]}" "${f[4]}" "${f[5]}" \
                    "${f[6]}" "${f[7]}" "${f[8]}" "${f[9]}" "${f[10]}" >> "$tmp"
                found=1
                ;;
            *)
                printf '%s\n' "$line" >> "$tmp"
                ;;
        esac
    done < "$records"
    IFS=$' 	
'
    [ "$found" -eq 1 ] || { rm -f -- "$tmp"; return 1; }
    mv -f -- "$tmp" "$records"
}

tvr_tx_mod_add_target() {
    local target_id=$1 rtype=$2 lp_enc=$3 pre_sha=$4 mode_before=$5
    local records=${TVR_TX_RECORDS:-} now
    tvr_now_utc now || return 1
    printf 'target\t%s\t%s\t%s\t%s\t-\t%s\t-\t-\tpending\tnot-validated\n' \
        "$target_id" "$rtype" "$lp_enc" "$pre_sha" "$mode_before" >> "$records"
}

tvr_tx_mod_add_step() {
    local operation=$1 target_id=$2 result=$3 exit_code=$4
    local records=${TVR_TX_RECORDS:-}
    local last=0 seq line f
    local IFS=$'\t'
    while IFS= read -r line; do
        case $line in
            step$'\t'*)
                read -r -a f <<< "$line"
                if [ "${f[1]}" -gt "$last" ]; then
                    last=${f[1]}
                fi
                ;;
        esac
    done < "$records"
    IFS=$' \t\n'
    seq=$((last + 1))
    [ "$seq" -le 9999 ] || return 1
    printf 'step\t%04d\t%s\t%s\t%s\t%s\n' \
        "$seq" "$operation" "${target_id:--}" "$result" "${exit_code:--}" >> "$records"
}

tvr_tx_add_step() {
    local tx_id=$1 operation=$2 target_id=$3 result=$4 exit_code=$5 root=${6:-}
    tvr_tx_modify "$tx_id" "$root" tvr_tx_mod_add_step 
        "$operation" "$target_id" "$result" "$exit_code"
}

# tvr_tx_set_target_field <tx-id> <target-id> <post-sha> <mode-after> <backup-id>
tvr_tx_set_target_field() {
    local tx_id=$1 target_id=$2 post_sha=$3 mode_after=$4 backup_id=$5
    tvr_tx_modify "$tx_id" "" tvr_tx_mod_target_field_value "$target_id" 5 "$post_sha"
    tvr_tx_modify "$tx_id" "" tvr_tx_mod_target_field_value "$target_id" 7 "$mode_after"
    tvr_tx_modify "$tx_id" "" tvr_tx_mod_target_field_value "$target_id" 8 "$backup_id"
}

tvr_tx_mod_target_field_value() {
    local target_id=$1 field_idx=$2 value=$3
    local records=${TVR_TX_RECORDS:-}
    local tmp line IFS=$'	' f found=0
    tvr_same_dir_temp "$(dirname -- "$records")" '.tvr-tx-tgt' tmp || return 1
    while IFS= read -r line; do
        case $line in
            target$'	'"$target_id"$'	'*)
                read -r -a f <<< "$line"
                f[$field_idx]=$value
                printf 'target	%s	%s	%s	%s	%s	%s	%s	%s	%s	%s
' 
                    "${f[1]}" "${f[2]}" "${f[3]}" "${f[4]}" "${f[5]}" 
                    "${f[6]}" "${f[7]}" "${f[8]}" "${f[9]}" "${f[10]}" >> "$tmp"
                found=1
                ;;
            *) printf '%s
' "$line" >> "$tmp" ;;
        esac
    done < "$records"
    IFS=$' 	
'
    [ "$found" -eq 1 ] || { rm -f -- "$tmp"; return 1; }
    mv -f -- "$tmp" "$records"
}

tvr_tx_add_step() {
    local operation=$1 target_id=$2 result=$3 exit_code=$4
    local records=${TVR_TX_RECORDS:-}
    # Sequence: 0001 onward, no gaps (docs/DATA_CONTRACTS.md §7).
    local last=0 seq line IFS=$'\t' f
    while IFS= read -r line; do
        case $line in
            step$'\t'*)
                read -r -a f <<< "$line"
                if [ "${f[1]}" -gt "$last" ]; then
                    last=${f[1]}
                fi
                ;;
        esac
    done < "$records"
    IFS=$' 	
'
    seq=$((last + 1))
    [ "$seq" -le 9999 ] || return 1
    printf 'step\t%04d\t%s\t%s\t%s\t%s\n' \
        "$seq" "$operation" "${target_id:--}" "$result" "${exit_code:--}" >> "$records"
}

# tvr_tx_mod_step_state (additive, the implementation stage): update one step record's result
# and exit-code fields in place (result enum: planned/started/succeeded/
# failed/skipped/unknown). Called through tvr_tx_modify; strictly validated
# on rewrite.
tvr_tx_mod_step_state() {
    local seq=$1 result=$2 exit_code=$3
    local records=${TVR_TX_RECORDS:-}
    case $result in
        planned|started|succeeded|failed|skipped|unknown) ;;
        *) return 2 ;;
    esac
    local tmp line IFS=$'\t' f found=0
    tvr_same_dir_temp "$(dirname -- "$records")" '.tvr-tx-step' tmp || return 1
    while IFS= read -r line; do
        case $line in
            step$'\t'"$seq"$'\t'*)
                read -r -a f <<< "$line"
                f[4]=$result
                f[5]=${exit_code:--}
                printf 'step\t%s\t%s\t%s\t%s\t%s\n' \
                    "${f[1]}" "${f[2]}" "${f[3]}" "${f[4]}" "${f[5]}" >> "$tmp"
                found=1
                ;;
            *)
                printf '%s\n' "$line" >> "$tmp"
                ;;
        esac
    done < "$records"
    IFS=$' 	
'
    [ "$found" -eq 1 ] || { rm -f -- "$tmp"; return 1; }
    mv -f -- "$tmp" "$records"
}

# tvr_tx_set_step_state <tx-id> <sequence> <result> <exit-code> [root]
tvr_tx_set_step_state() {
    local tx_id=$1 seq=$2 result=$3 exit_code=$4 root=${5:-}
    tvr_tx_modify "$tx_id" "$root" tvr_tx_mod_step_state "$seq" "$result" "$exit_code"
}

# --- public transaction API ---
tvr_tx_begin() {
    local tvr_command=$1 tvr_root=${2:-} outvar=${3:-}
    case $tvr_command in
        ''|*[!A-Za-z0-9-]*) return 2 ;;
    esac
    tvr_state_root tvr_root "$tvr_root"
    local tvr_tx_dir tvr_txdir_root tvr_tx_id tvr_now tvr_arch tvr_platform='termux'
    tvr_txdir_root="$tvr_root/transactions"
    mkdir -p -- "$tvr_txdir_root" || return 1
    tvr_gen_id TX "$tvr_txdir_root" tvr_tx_id || return 1
    tvr_tx_dir="$tvr_txdir_root/$tvr_tx_id"
    mkdir -- "$tvr_tx_dir" || return 1
    tvr_now_utc tvr_now || { rm -rf -- "$tvr_tx_dir"; return 1; }
    local tvr_machine
    tvr_machine=$(uname -m 2>/dev/null) || tvr_machine='unknown'
    local tvr_arch_class
    tvr_arch_class=$(tvr_platform_arch_classify "$tvr_machine" 2>/dev/null || printf 'fail')
    case $tvr_arch_class in
        pass) tvr_arch=$tvr_machine ;;
        *) tvr_arch=unknown ;;
    esac
    local tvr_records
    tvr_same_dir_temp "$tvr_tx_dir" '.tvr-manifest' tvr_records || { rm -rf -- "$tvr_tx_dir"; return 1; }
    local tvr_cmd_enc
    tvr_codec_encode "$tvr_command" tvr_cmd_enc || { rm -rf -- "$tvr_tx_dir"; return 1; }
    {
        printf 'meta\ttransaction_id\t%s\n' "$tvr_tx_id"
        printf 'meta\tcommand\t%s\n' "$tvr_cmd_enc"
        printf 'meta\tcreated_utc\t%s\n' "$tvr_now"
        printf 'meta\ttvr_version\t%s\n' "$TVR_VERSION"
        printf 'meta\tplatform\t%s\n' "$tvr_platform"
        printf 'meta\tarchitecture\t%s\n' "$tvr_arch"
        printf 'meta\tpackage_effect\tnone\n'
        printf 'meta\tapproval\tpending\n'
        printf 'meta\tfinal_state\tplanned\n'
        printf 'meta\trecovery_note\t-\n'
    } > "$tvr_records" || { rm -rf -- "$tvr_tx_dir"; return 1; }
    if ! tvr_state_write_atomic "$tvr_tx_dir/manifest.v1" "$tvr_records" \
            "$TVR_HDR_TRANSACTION" transaction; then
        rm -rf -- "$tvr_tx_dir"
        return 1
    fi
    [ -n "$outvar" ] && { local -n __txout=$outvar; __txout=$tvr_tx_id; }
    return 0
}

tvr_tx_set_meta() {
    local tx_id=$1 key=$2 value=$3 root=${4:-}
    local value_enc
    tvr_codec_encode "$value" value_enc || return 2
    tvr_tx_modify "$tx_id" "$root" tvr_tx_mod_meta "$key" "$value_enc"
}

tvr_tx_add_target() {
    local tx_id=$1 target_id=$2 rtype=$3 lp=$4 pre_sha=$5 mode_before=$6 root=${7:-}
    local lp_enc
    tvr_codec_encode "$lp" lp_enc || return 2
    case $pre_sha in
        '-') ;;
        *) tvr_valid_sha256 "$pre_sha" || return 2 ;;
    esac
    tvr_tx_modify "$tx_id" "$root" tvr_tx_mod_add_target \
        "$target_id" "$rtype" "$lp_enc" "$pre_sha" "$mode_before"
}

tvr_tx_add_step() {
    local tx_id=$1 operation=$2 target_id=$3 result=$4 exit_code=$5 root=${6:-}
    tvr_tx_modify "$tx_id" "$root" tvr_tx_mod_add_step \
        "$operation" "$target_id" "$result" "$exit_code"
}

tvr_tx_set_target_apply_state() {
    local tx_id=$1 target_id=$2 state=$3 root=${4:-}
    tvr_tx_modify "$tx_id" "$root" tvr_tx_mod_target_state "$target_id" 9 "$state"
}

tvr_tx_set_target_validation() {
    local tx_id=$1 target_id=$2 state=$3 root=${4:-}
    tvr_tx_modify "$tx_id" "$root" tvr_tx_mod_target_state "$target_id" 10 "$state"
}

tvr_tx_set_approval() {
    local tx_id=$1 approval=$2 root=${3:-}
    case $approval in
        approved|declined) ;;
        *) return 2 ;;
    esac
    tvr_tx_set_meta "$tx_id" approval "$approval" "$root"
}

tvr_tx_set_final_state() {
    local tx_id=$1 state=$2 root=${3:-}
    tvr_tx_set_meta "$tx_id" final_state "$state" "$root"
}

# tvr_tx_commit <tx-id> [root] — requires the mutation lock; updates
# state.v1 (initializing it with the 12 required keys when absent — the accepted design rule
# assigns state initialization to mutating commands).
tvr_tx_commit() {
    local tx_id=$1 root=${2:-}
    tvr_valid_tx_id "$tx_id" || return 2
    tvr_lock_assert_held || {
        tvr_err "internal: commit attempted without the mutation lock"
        return "$TVR_EXIT_FAIL"
    }
    tvr_tx_set_final_state "$tx_id" committed "$root" || return 1

    tvr_state_root root "$root"
    local state_file="$root/state.v1"
    local records
    if [ -f "$state_file" ]; then
        records=$(mktemp "${TMPDIR:-/tmp}/tvr-commit.XXXXXX") || return 1
        tvr_register_cleanup "$records"
        tvr_state_read "$state_file" "$TVR_HDR_STATE" state "$records" || return "$TVR_EXIT_STATE_INTEGRITY"
        tvr_tx_update_state_key "$records" last_transaction_id "$tx_id"
    else
        records=$(mktemp "${TMPDIR:-/tmp}/tvr-commit.XXXXXX") || return 1
        tvr_register_cleanup "$records"
        local now machine arch_class arch
        tvr_now_utc now || now='-'
        machine=$(uname -m 2>/dev/null) || machine='unknown'
        arch_class=$(tvr_platform_arch_classify "$machine" 2>/dev/null || printf 'fail')
        case $arch_class in pass) arch=$machine ;; *) arch=unknown ;; esac
        {
            printf 'field\ttvr_version\t%s\n' "$TVR_VERSION"
            printf 'field\tinstall_status\tnot-installed\n'
            printf 'field\tpackage_format\tunknown\n'
            printf 'field\tpackage_manager\tunknown\n'
            printf 'field\tarchitecture\t%s\n' "$arch"
            printf 'field\truntime_status\tabsent\n'
            printf 'field\tssh_status\tunconfigured\n'
            printf 'field\tserver_status\tnot-installed\n'
            printf 'field\tlast_transaction_id\t%s\n' "$tx_id"
            printf 'field\tlast_doctor_utc\t-\n'
            printf 'field\tssh_session_result_utc\t-\n'
            printf 'field\tssh_session_result_dropin_sha256\t-\n'
        } > "$records"
    fi
    tvr_state_write_atomic "$state_file" "$records" "$TVR_HDR_STATE" state || return "$TVR_EXIT_STATE_INTEGRITY"
    return 0
}

tvr_tx_update_state_key() {
    # Internal: rewrite one field record inside a state records file.
    local records=$1 key=$2 value_enc=$3 tmp line
    tvr_same_dir_temp "$(dirname -- "$records")" '.tvr-state-key' tmp || return 1
    local found=0
    while IFS= read -r line; do
        case $line in
            "field"$'\t'"$key"$'\t'*)
                printf 'field\t%s\t%s\n' "$key" "$value_enc" >> "$tmp"
                found=1
                ;;
            *)
                printf '%s\n' "$line" >> "$tmp"
                ;;
        esac
    done < "$records"
    [ "$found" -eq 1 ] || { rm -f -- "$tmp"; return 1; }
    mv -f -- "$tmp" "$records"
}

tvr_tx_abort() {
    local tx_id=$1 root=${2:-}
    tvr_tx_set_final_state "$tx_id" aborted "$root"
}

# tvr_tx_scan_incomplete [root] — detection primitive for doctor (P8):
# emits transaction IDs whose manifest has final_state=applying.
tvr_tx_scan_incomplete() {
    local root=${1:-}
    tvr_state_root root "$root"
    local transactions_dir="$root/transactions"
    [ -d "$transactions_dir" ] || return 0
    local manifest records line IFS=$'\t' f tx_dir
    records=$(mktemp "${TMPDIR:-/tmp}/tvr-tx-scan.XXXXXX") || return 1
    tvr_register_cleanup "$records"
    for tx_dir in "$transactions_dir"/*/; do
        [ -d "$tx_dir" ] || continue
        manifest="${tx_dir}manifest.v1"
        [ -f "$manifest" ] || continue
        if tvr_state_read "$manifest" "$TVR_HDR_TRANSACTION" transaction "$records"; then
            while IFS= read -r line; do
                read -r -a f <<< "$line"
                if [ "${f[1]}" = 'final_state' ]; then
                    local decoded
                    if tvr_codec_decode "${f[2]}" decoded && [ "$decoded" = 'applying' ]; then
                        printf '%s\n' "$(basename -- "$tx_dir")"
                    fi
                    break
                fi
            done < "$records"
        fi
    done
    return 0
}

# tvr_tx_set_target_field <tx-id> <target-id> <field-index> <value>
# Updates one field of a target record. Public API for module callers.
tvr_tx_set_target_field() {
    local tx_id=$1 target_id=$2 field_idx=$3 value=$4
    tvr_tx_modify "$tx_id" "" tvr_tx_mod_target_field_value "$target_id" "$field_idx" "$value"
}
