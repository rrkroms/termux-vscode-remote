# lib/lifecycle.sh — recovery and lifecycle commands.
#
# Implements the mutating and read-only lifecycle surface (docs/API_SPEC.md
# §2–3, docs/STATE_MACHINES.md §6–9):
#   tvr verify [--scope all|runtime|ssh|server]   read-only router
#   tvr doctor [--verbose] [--format text|tsv]    read-only checks
#   tvr sync [--dry-run] [--apply] [--yes]        read-only default
#   tvr repair [--dry-run] [--yes]                plan-first safe repairs
#   tvr rollback <tx-id> [--dry-run] [--yes]      conditional reversal
#   tvr uninstall [--dry-run] [--yes]             ownership-proven removal
#
# Invariants: read-only commands never persist state; mutations follow the
# full transaction lifecycle; package effects are never claimed reversible;
# unknown or user-modified content is never overwritten (fail closed).

# ---------------------------------------------------------------------------
# tvr lifecycle verify (read-only scope router).
# ---------------------------------------------------------------------------
lifecycle_verify_cmd() {
    local scope=all
    while [ "$#" -gt 0 ]; do
        case $1 in
            --scope)
                shift
                [ "$#" -gt 0 ] || tvr_die "$TVR_EXIT_USAGE" "--scope requires a value (all|runtime|ssh|server)"
                case $1 in
                    all|runtime|ssh|server) scope=$1 ;;
                    *) tvr_die "$TVR_EXIT_USAGE" "invalid --scope value: $1" ;;
                esac
                ;;
            --scope=*)
                scope=${1#--scope=}
                case $scope in
                    all|runtime|ssh|server) ;;
                    *) tvr_die "$TVR_EXIT_USAGE" "invalid --scope value: $scope" ;;
                esac
                ;;
            *) tvr_die "$TVR_EXIT_USAGE" "unknown option for verify: $1" ;;
        esac
        shift
    done

    local worst=0 rc
    local -a scopes=()
    case $scope in
        all)     scopes=(runtime ssh server) ;;
        runtime) scopes=(runtime) ;;
        ssh)     scopes=(ssh) ;;
        server)  scopes=(server) ;;
    esac

    local s
    for s in "${scopes[@]}"; do
        case $s in
            runtime)
                tvr_have_function runtime_verify_cmd || { tvr_err "runtime verify is not available in this build"; rc=$TVR_EXIT_USAGE; }
                ;;
        esac
        case $s in
            runtime)
                if tvr_have_function runtime_verify_cmd; then
                    runtime_verify_cmd; rc=$?
                fi
                ;;
            ssh)
                if tvr_have_function ssh_verify_cmd; then
                    ssh_verify_cmd; rc=$?
                else
                    tvr_err "ssh verify is not available in this build"; rc=$TVR_EXIT_USAGE
                fi
                ;;
            server)
                if tvr_have_function server_verify_cmd; then
                    server_verify_cmd; rc=$?
                else
                    tvr_err "server verify is not available in this build"; rc=$TVR_EXIT_USAGE
                fi
                ;;
        esac
        [ "$rc" -gt "$worst" ] && worst=$rc
    done
    return "$worst"
}

# ---------------------------------------------------------------------------
# doctor (read-only; docs/API_SPEC.md §3, docs/STATE_MACHINES.md §7).
# Reuses the status collectors and adds health checks over state, locks,
# backups, the SSH integration and server discovery. Exit 0 even with FAIL
# rows; FAIL rows are report items, not command failures (the accepted
# design rule).
# ---------------------------------------------------------------------------
doctor_cmd() {
    local verbose=0 format=text
    while [ "$#" -gt 0 ]; do
        case $1 in
            --verbose) verbose=1 ;;
            --format)
                shift
                [ "$#" -gt 0 ] || tvr_die "$TVR_EXIT_USAGE" "--format requires a value (text|tsv)"
                case $1 in text|tsv) format=$1 ;; *) tvr_die "$TVR_EXIT_USAGE" "invalid --format value: $1" ;; esac
                ;;
            --format=text|--format=tsv) format=${1#--format=} ;;
            *) tvr_die "$TVR_EXIT_USAGE" "unknown option for doctor: $1" ;;
        esac
        shift
    done

    local tmp record
    tmp=$(tvr_make_temp_root) || tvr_die "$TVR_EXIT_FAIL" "cannot create a temporary root"
    tvr_register_cleanup "$tmp"
    record=$tmp/checks.tsv
    : > "$record" || tvr_die "$TVR_EXIT_FAIL" "cannot write the check record"

    # Platform + runtime detection rows (same collectors as status).
    if tvr_have_function tvr_platform_collect; then
        tvr_platform_collect "$record"
    else
        tvr_diag_add "$record" platform.collector.missing FAIL \
            "platform module is not available" "-" "-" "reinstall TVR; the installation is incomplete" TVR
    fi
    if tvr_have_function tvr_runtime_collect_status_rows; then
        tvr_runtime_collect_status_rows "$record"
    fi

    # state.v1 integrity (read-only; never created here).
    local state_root='' state_file=''
    tvr_state_root state_root
    state_file="$state_root/state.v1"
    if [ -f "$state_file" ]; then
        local probe='' sread_rc=0
        tvr_state_read "$state_file" "$TVR_HDR_STATE" state "$probe" 2>/dev/null; sread_rc=$?
        if [ "$sread_rc" -eq 0 ]; then
            tvr_diag_add "$record" state.integrity PASS \
                'state.v1 parses and validates' "state_file=HOME:.local/state/tvr/state.v1" '-' '-' TVR
            local last_tx='' last_state=''
            tvr_state_get "$state_file" "$TVR_HDR_STATE" state last_transaction_id last_tx 2>/dev/null || last_tx=''
            tvr_state_get "$state_file" "$TVR_HDR_STATE" state last_transaction_final_state last_state 2>/dev/null || last_state=''
            case $last_state in
                committed|rolled-back)
                    tvr_diag_add "$record" state.last.transaction PASS \
                        "last transaction $last_tx is $last_state" \
                        "tx=$last_tx final_state=$last_state" '-' '-' TVR
                    ;;
                partially-reverted|external-state-unknown|rollback-incomplete)
                    tvr_diag_add "$record" state.last.transaction WARN \
                        "last transaction $last_tx ended in $last_state" \
                        "tx=$last_tx final_state=$last_state" '-' \
                        "inspect with tvr lock inspect and the transaction record; repair may be possible" TVR
                    ;;
                *)
                    tvr_diag_add "$record" state.last.transaction UNKNOWN \
                        "last transaction $last_tx has final_state=$last_state" \
                        "tx=$last_tx final_state=$last_state" '-' \
                        'inspect the transaction record; unknown states are never auto-repaired' TVR
                    ;;
            esac
        else
            tvr_diag_add "$record" state.integrity FAIL \
                "state.v1 failed validation (reader exit $sread_rc)" \
                "state_file=HOME:.local/state/tvr/state.v1" '-' \
                'do not edit state manually; move the file aside only with maintainer guidance' TVR
        fi
    else
        tvr_diag_add "$record" state.integrity SKIP \
            'no state file yet (no mutating command has committed)' \
            'state_file=HOME:.local/state/tvr/state.v1(absent)' '-' 'no action' TVR
    fi

    # Lock health (read-only inspection).
    if tvr_have_function lock_cmd_inspect; then
        local lock_out
        lock_out=$(mktemp "${TMPDIR:-/tmp}/tvr-doctor-lock.XXXXXX") || lock_out=''
        if [ -n "$lock_out" ]; then
            tvr_register_cleanup "$lock_out"
            if lock_cmd_inspect > "$lock_out" 2>&1; then
                tvr_diag_add "$record" lock.health PASS \
                    'no active mutation lock' "$(tail -1 "$lock_out" | cut -c1-80)" '-' '-' TVR
            else
                tvr_diag_add "$record" lock.health WARN \
                    'a lock is present or the lock directory needs attention' \
                    "$(tail -1 "$lock_out" | cut -c1-80)" '-' \
                    'review with tvr lock inspect; recover a stale lock only after verifying no TVR process runs' TVR
            fi
        fi
    fi

    # SSH integration (read-only checks from the ssh module).
    if tvr_have_function tvr_ssh_collect_status_rows; then
        tvr_ssh_collect_status_rows "$record"
    fi

    # Server discovery (read-only).
    if tvr_have_function tvr_server_collect_scan_rows; then
        local scan_out
        scan_out=$(mktemp "${TMPDIR:-/tmp}/tvr-doctor-scan.XXXXXX") || scan_out=''
        if [ -n "$scan_out" ]; then
            tvr_register_cleanup "$scan_out"
            if tvr_server_collect_scan_rows "$scan_out" >/dev/null 2>&1; then
                local n_commits=0
                n_commits=$(( $(wc -l < "$scan_out") - 1 ))
                if [ "$n_commits" -gt 0 ]; then
                    tvr_diag_add "$record" server.discovery PASS \
                        "$n_commits server commit directory(ies) discovered" \
                        "commits=$n_commits" '-' 'run tvr server scan for the per-commit classification' Microsoft
                else
                    tvr_diag_add "$record" server.discovery SKIP \
                        'no Microsoft server installation discovered (normal before a first Remote-SSH connection)' \
                        'commits=0' '-' 'no action; the desktop VS Code manages its server download' Microsoft
                fi
            else
                tvr_diag_add "$record" server.discovery UNKNOWN \
                    'server discovery could not complete' '-' '-' \
                    'run tvr server scan directly for the detailed failure' Microsoft
            fi
        fi
    fi

    tvr_diag_render "$record" "$format" "$verbose"
    return "$TVR_EXIT_OK"
}

# ---------------------------------------------------------------------------
# sync (docs/STATE_MACHINES.md §6): read-only by default; one foreground
# scan; --apply patches only eligible reviewed profiles after approval.
# No watcher, no daemon.
# ---------------------------------------------------------------------------
sync_cmd() {
    local apply=0 approved=0
    while [ "$#" -gt 0 ]; do
        case $1 in
            --dry-run) ;;          # default behavior; accepted for explicitness
            --apply) apply=1 ;;
            --yes) approved=1 ;;
            *) tvr_die "$TVR_EXIT_USAGE" "unknown option for sync: $1" ;;
        esac
        shift
    done

    # Discovery + classification (read-only).
    local tmp rows
    tmp=$(tvr_make_temp_root) || tvr_die "$TVR_EXIT_FAIL" "cannot create a temporary root"
    tvr_register_cleanup "$tmp"
    rows=$tmp/scan.tsv
    if ! tvr_have_function tvr_server_collect_scan_rows; then
        tvr_err "sync: server discovery is not available in this build"
        return "$TVR_EXIT_USAGE"
    fi
    tvr_server_collect_scan_rows "$rows" >/dev/null 2>&1
    local src_rc=$?
    [ "$src_rc" -eq 0 ] || { tvr_err "sync: server discovery failed (exit $src_rc)"; return "$src_rc"; }

    # Plan: every row after the header; patchable = PROFILE_MATCHED.
    local -a patchable=() blocked=()
    local line
    tail -n +2 "$rows" | while IFS= read -r line; do
        [ -n "$line" ] || continue
        printf '%s\n' "$line"
    done > "$tmp/plan.txt"

    local n_pend=0 n_block=0 n_patched=0 n_already=0 commit state
    while IFS=$'\t' read -r check_id status summary evidence remediation owner; do
        [ -n "${check_id:-}" ] || continue
        case $check_id in server.commit.*) ;; *) continue ;; esac
        commit=${check_id#server.commit.}
        case $status in
            ALREADY_PATCHED) n_already=$((n_already + 1)) ;;
            PROFILE_MATCHED) patchable+=("$commit"); n_pend=$((n_pend + 1)) ;;
            *) blocked+=("$commit:$status"); n_block=$((n_block + 1)) ;;
        esac
    done < "$rows"

    tvr_out "sync plan: $n_pend patchable, $n_already already patched, $n_block blocked commit(s)"
    local c
    for c in "${patchable[@]+${patchable[@]}}"; do
        tvr_out "  patchable: $c (a reviewed profile matches; patch would insert the LD_PRELOAD unset)"
    done
    for c in "${blocked[@]+${blocked[@]}}"; do
        tvr_out "  blocked:   $c (no enabled profile covers this launcher; unknown launchers are never modified)"
    done

    if [ "$apply" -ne 1 ]; then
        tvr_out "dry run: nothing patched (pass --apply to patch eligible commits)"
        return "$TVR_EXIT_OK"
    fi

    # Apply path: each eligible commit goes through the full patch flow
    # (its own transaction, lock, backup, approval, verification).
    if [ "$approved" -ne 1 ]; then
        tvr_err 'sync --apply requires --yes (batch approval); nothing was modified'
        return "$TVR_EXIT_USAGE"
    fi
    if [ "$n_pend" -eq 0 ]; then
        tvr_out "sync --apply: no eligible commits; nothing to do"
        return "$TVR_EXIT_OK"
    fi
    local failures=0
    for c in "${patchable[@]}"; do
        tvr_out "sync --apply: patching $c"
        server_patch_cmd "$c" --yes || failures=$((failures + 1))
    done
    if [ "$failures" -eq 0 ]; then
        tvr_out "sync --apply: $n_pend commit(s) patched; reconnect from the desktop so the patched launchers run"
        return "$TVR_EXIT_OK"
    fi
    tvr_err "sync --apply: $failures of $n_pend patch(es) failed; run tvr server scan for the current state"
    return "$TVR_EXIT_FAIL"
}

# ---------------------------------------------------------------------------
# repair (docs/STATE_MACHINES.md §7): fresh diagnostic snapshot, known safe
# repairs only, plan-first. Unknown states are never touched.
# ---------------------------------------------------------------------------
repair_cmd() {
    local approved=0
    while [ "$#" -gt 0 ]; do
        case $1 in
            --dry-run) ;;
            --yes) approved=1 ;;
            *) tvr_die "$TVR_EXIT_USAGE" "unknown option for repair: $1" ;;
        esac
        shift
    done

    local state_root=''
    tvr_state_root state_root
    local -a actions=()
    local n_actions=0

    # Safe repair 1: a stale mutation lock (no live owner process evidence).
    local lock_dir="$state_root/locks/mutation"
    if [ -d "$lock_dir" ]; then
        local owner_line='' pid='' pAlive=0
        if [ -f "$lock_dir/owner.v1" ]; then
            pid=$(awk -F'\t' '$1 == "meta" && $2 == "pid" {print $3; exit}' "$lock_dir/owner.v1" 2>/dev/null)
            case ${pid:-} in
                ''|*[!0-9]*) pid='' ;;
            esac
            if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
                pAlive=1
            fi
        fi
        if [ "$pAlive" -eq 0 ]; then
            actions+=("release-stale-lock:$lock_dir")
            n_actions=$((n_actions + 1))
        fi
    fi

    # Safe repair 2: transactions left in applying state (interrupted run).
    # Such a transaction is aborted (never rolled back blindly): the lock is
    # not held here, so no step is mid-flight, and any half-applied file
    # change is reported for manual review instead of guessed at.
    local tx_dir tx_manifest fline
    for tx_dir in "$state_root/transactions"/*/; do
        [ -d "$tx_dir" ] || continue
        tx_manifest="${tx_dir}manifest.v1"
        [ -f "$tx_manifest" ] || continue
        fline=$(awk -F'\t' '$1 == "meta" && $2 == "final_state" {print $3; exit}' "$tx_manifest" 2>/dev/null)
        case ${fline:-} in
            applying)
                actions+=("abort-interrupted:${tx_dir%/}")
                n_actions=$((n_actions + 1))
                ;;
        esac
    done

    if [ "$n_actions" -eq 0 ]; then
        tvr_out "repair plan: no known safe repairs needed"
        return "$TVR_EXIT_OK"
    fi

    tvr_out "repair plan: $n_actions action(s)"
    local a
    for a in "${actions[@]}"; do
        case $a in
            release-stale-lock:*) tvr_out "  release the stale mutation lock (${a#release-stale-lock:})" ;;
            abort-interrupted:*)  tvr_out "  mark the interrupted transaction aborted (${a#abort-interrupted:})" ;;
        esac
    done

    if [ "$approved" -ne 1 ]; then
        tvr_out "dry run: nothing changed (pass --yes to apply the plan)"
        return "$TVR_EXIT_OK"
    fi

    # Apply: each action is its own recorded transaction.
    local failures=0 tx_id='' target
    for a in "${actions[@]}"; do
        case $a in
            release-stale-lock:*)
                target=${a#release-stale-lock:}
                # tvr_lock_recover re-classifies and refuses live/ambiguous
                # locks; 'approved' is safe here because repair --yes already
                # gated this action.
                if tvr_lock_recover "" approved; then
                    tvr_out "repair: stale lock released"
                else
                    tvr_err "repair: stale lock release failed"
                    failures=$((failures + 1))
                fi
                ;;
            abort-interrupted:*)
                target=${a#abort-interrupted:}
                tx_id=${target##*/}
                if tvr_lock_acquire '' 'repair' "$tx_id" \
                    && tvr_tx_abort "$tx_id" >/dev/null 2>&1; then
                    tvr_lock_release
                    tvr_out "repair: transaction marked aborted ($tx_id)"
                else
                    tvr_lock_release 2>/dev/null
                    tvr_err "repair: could not mark the transaction aborted ($tx_id)"
                    failures=$((failures + 1))
                fi
                ;;
        esac
    done
    [ "$failures" -eq 0 ] || { tvr_err "repair: $failures action(s) failed"; return "$TVR_EXIT_FAIL"; }
    tvr_out "repair: all actions completed"
    return "$TVR_EXIT_OK"
}

# ---------------------------------------------------------------------------
# rollback (docs/STATE_MACHINES.md §8): reverse only eligible TVR-owned file
# changes of one transaction, after post-hash and ownership checks. Package
# effects are never reversed here.
# ---------------------------------------------------------------------------
rollback_cmd() {
    local tx_id='' approved=0
    while [ "$#" -gt 0 ]; do
        case $1 in
            --dry-run) ;;
            --yes) approved=1 ;;
            -*) tvr_die "$TVR_EXIT_USAGE" "unknown option for rollback: $1" ;;
            *)
                [ -z "$tx_id" ] || tvr_die "$TVR_EXIT_USAGE" "rollback takes exactly one transaction id"
                tx_id=$1
                ;;
        esac
        shift
    done
    [ -n "$tx_id" ] || tvr_die "$TVR_EXIT_USAGE" "rollback requires a transaction id"
    tvr_valid_tx_id "$tx_id" || tvr_die "$TVR_EXIT_USAGE" "invalid transaction id: $tx_id"

    local state_root=''
    tvr_state_root state_root
    local manifest
    tvr_tx_manifest_path "" "$tx_id" manifest
    [ -f "$manifest" ] || {
        tvr_err "rollback: transaction $tx_id does not exist"
        return "$TVR_EXIT_USAGE"
    }

    local records
    records=$(mktemp "${TMPDIR:-/tmp}/tvr-rollback.XXXXXX") || return "$TVR_EXIT_FAIL"
    tvr_register_cleanup "$records"
    tvr_state_read "$manifest" "$TVR_HDR_TRANSACTION" transaction "$records"
    local rc=$?
    [ "$rc" -eq 0 ] || {
        tvr_err "rollback: transaction record failed validation (exit $rc)"
        return "$TVR_EXIT_STATE_INTEGRITY"
    }

    local final_state=''
    final_state=$(awk -F'\t' '$1 == "meta" && $2 == "final_state" {print $3; exit}' "$records")
    case $final_state in
        committed|partially-reverted) ;;
        rolled-back)
            tvr_err "rollback: transaction $tx_id is already rolled back"
            return "$TVR_EXIT_USAGE"
            ;;
        applying|planned)
            tvr_err "rollback: transaction $tx_id is unfinished (final_state=$final_state); use repair first"
            return "$TVR_EXIT_USAGE"
            ;;
        *)
            tvr_err "rollback: transaction $tx_id is not rollback-eligible (final_state=${final_state:-unknown})"
            return "$TVR_EXIT_USAGE"
            ;;
    esac

    # Collect restorable targets: type != tvr-installed-file, backup present.
    local -a restore_list=()
    local line f
    while IFS= read -r line; do
        case $line in
            target$'\t'*)
                IFS=$'\t' read -r -a f <<< "$line"
                IFS=$' \t\n'
                [ "${#f[@]}" -eq 11 ] || continue
                case ${f[2]} in
                    tvr-installed-file) continue ;;   # package effects: external, never reversed (§10)
                esac
                [ "${f[8]}" != '-' ] || continue      # no backup: nothing to restore
                restore_list+=("${f[1]}|${f[2]}|${f[3]}|${f[5]}|${f[8]}")
                ;;
        esac
    done < "$records"

    if [ "${#restore_list[@]}" -eq 0 ]; then
        tvr_out "rollback: transaction $tx_id has no restorable file targets (package effects are never reversed)"
        return "$TVR_EXIT_OK"
    fi

    # Precondition sweep (§8): backup verifies; live hash equals the recorded
    # post-apply hash. Any failure marks that target conflicted — it is never
    # overwritten.
    local -a ok_list=() conflict_list=()
    local entry t_id t_type t_lp t_post t_bk real='' cur_sha='' vrc=0
    for entry in "${restore_list[@]}"; do
        t_id=${entry%%|*}; entry=${entry#*|}
        t_type=${entry%%|*}; entry=${entry#*|}
        t_lp=${entry%%|*}; entry=${entry#*|}
        t_post=${entry%%|*}; t_bk=${entry#*|}
        tvr_logical_path_resolve "$t_lp" real || { conflict_list+=("$t_id:unresolvable-path"); continue; }
        if [ ! -f "$real" ]; then
            # The target file was removed externally; restoring is a
            # re-creation, which the backup flow supports only for the
            # launcher path — treat anything else as a conflict.
            case $t_type in
                server-launcher) ok_list+=("$t_id|$t_type|$t_lp|$t_post|$t_bk") ;;
                *) conflict_list+=("$t_id:target-missing") ;;
            esac
            continue
        fi
        tvr_backup_verify "$state_root" "$t_bk" || { conflict_list+=("$t_id:backup-unverified"); continue; }
        cur_sha=''
        tvr_sha256_file "$real" cur_sha || cur_sha=''
        if [ -z "$t_post" ] || [ "$t_post" = '-' ] || [ "$cur_sha" != "$t_post" ]; then
            conflict_list+=("$t_id:user-modified")
            continue
        fi
        ok_list+=("$t_id|$t_type|$t_lp|$t_post|$t_bk")
    done

    tvr_out "rollback plan for $tx_id: ${#ok_list[@]} restorable, ${#conflict_list[@]} conflicted"
    local c
    for c in "${conflict_list[@]+${conflict_list[@]}}"; do
        tvr_out "  conflict: ${c%%:*} (${c#*:}) — the current content differs from the recorded post-apply state; it is preserved untouched"
    done
    for c in "${ok_list[@]+${ok_list[@]}}"; do
        tvr_out "  restore:  ${c%%|*} (backup ${c##*|})"
    done

    if [ "$approved" -ne 1 ]; then
        tvr_out "dry run: nothing changed (pass --yes to restore)"
        [ "${#conflict_list[@]}" -eq 0 ] && return "$TVR_EXIT_OK"
        return "$TVR_EXIT_ROLLBACK_INCOMPLETE"
    fi

    if [ "${#ok_list[@]}" -eq 0 ]; then
        # Nothing restorable and the user asked for it: record the conflict
        # state so the ledger reflects reality (§8: mark ROLLBACK_INCOMPLETE,
        # preserve everything, report manual steps).
        tvr_tx_set_final_state "$tx_id" rollback-incomplete
        tvr_err "rollback: nothing restorable (${#conflict_list[@]} conflict(s)); transaction marked rollback-incomplete; the launcher is preserved untouched"
        return "$TVR_EXIT_ROLLBACK_INCOMPLETE"
    fi

    # Mutating path: lock, restore each eligible target, record, finalize.
    tvr_lock_acquire '' rollback "$tx_id" || return "$TVR_EXIT_LOCK_HELD"
    local restored=0 failed=0 bk_rc=0
    for entry in "${ok_list[@]}"; do
        t_id=${entry%%|*}; entry=${entry#*|}
        t_type=${entry%%|*}; entry=${entry#*|}
        t_lp=${entry%%|*}; entry=${entry#*|}
        t_post=${entry%%|*}; t_bk=${entry#*|}
        tvr_logical_path_resolve "$t_lp" real || { failed=$((failed + 1)); continue; }
        tvr_backup_restore "$state_root" "$t_bk" "$real" "$t_post"; bk_rc=$?
        if [ "$bk_rc" -eq 0 ]; then
            restored=$((restored + 1))
            tvr_out "rollback: restored $t_lp (backup $t_bk)"
        else
            failed=$((failed + 1))
            tvr_err "rollback: restore failed for $t_lp (backup $t_bk, exit $bk_rc)"
        fi
    done
    tvr_lock_release

    if [ "$failed" -eq 0 ] && [ "${#conflict_list[@]}" -eq 0 ]; then
        tvr_tx_set_final_state "$tx_id" rolled-back
        tvr_out "rollback: transaction $tx_id is rolled back ($restored target(s) restored)"
        return "$TVR_EXIT_OK"
    fi
    tvr_tx_set_final_state "$tx_id" rollback-incomplete
    tvr_err "rollback: $restored restored, $failed failed, ${#conflict_list[@]} conflicted; state marked rollback-incomplete; manual review required"
    return "$TVR_EXIT_ROLLBACK_INCOMPLETE"
}

# lifecycle_dropin_remove_owned <dropin-path>
# Removes the TVR drop-in only with ownership proof: a committed transaction
# carrying an ssh-dropin target for this path. A backup in that record means
# TVR adopted or overwrote a pre-existing file — the original is restored.
# No backup means TVR created the file — it is deleted. sshd -t is validated
# after removal; on failure the previous content is put back. Adopted files
# without a TVR creation/overwrite record are never touched.
lifecycle_dropin_remove_owned() {
    local dropin=$1
    [ -f "$dropin" ] || return 0
    local state_root=''
    tvr_state_root state_root
    local tx_dir tx_manifest fline bk_id='' post_sha='' created_by_tvr=0
    for tx_dir in "$state_root/transactions"/*/; do
        [ -d "$tx_dir" ] || continue
        tx_manifest="${tx_dir}manifest.v1"
        [ -f "$tx_manifest" ] || continue
        fline=$(awk -F'\t' '$1 == "meta" && $2 == "final_state" {print $3; exit}' "$tx_manifest" 2>/dev/null)
        [ "$fline" = "committed" ] || continue
        local line f
        while IFS= read -r line; do
            case $line in
                target$'\t'*)
                    IFS=$'\t' read -r -a f <<< "$line"
                    IFS=$' \t\n'
                    [ "${#f[@]}" -eq 11 ] || continue
                    [ "${f[2]}" = "ssh-dropin" ] || continue
                    local dec=''
                    tvr_codec_decode "${f[3]}" dec || continue
                    [ "$dec" = "PREFIX:$TVR_SSH_DROPIN_REL" ] || continue
                    bk_id=${f[8]}
                    post_sha=${f[5]}
                    created_by_tvr=1
                    ;;
            esac
        done < "$tx_manifest"
        [ "$created_by_tvr" -eq 1 ] && break
    done
    [ "$created_by_tvr" -eq 1 ] || {
        tvr_err 'uninstall: the drop-in is not proven TVR-owned; it is preserved untouched'
        return 1
    }
    local saved_sha='' saved_mode=''
    if [ "$bk_id" != '-' ] && [ -n "$bk_id" ]; then
        # TVR wrote over a pre-existing file: restore that original.
        tvr_sha256_file "$dropin" saved_sha || saved_sha=''
        tvr_file_mode "$dropin" saved_mode || saved_mode=''
        if [ -n "$post_sha" ] && [ "$post_sha" != '-' ] && [ "$saved_sha" != "$post_sha" ]; then
            tvr_err 'uninstall: the drop-in changed after the TVR write; it is preserved untouched'
            return 1
        fi
        if tvr_backup_restore "$state_root" "$bk_id" "$dropin" "$saved_sha"; then
            tvr_out 'uninstall: the pre-existing drop-in content was restored (TVR drop-in removed)'
            return 0
        fi
        tvr_err 'uninstall: restoring the pre-existing drop-in failed; the file is preserved untouched'
        return 1
    fi
    # TVR created this file: remove it, then confirm the daemon config still
    # validates; put the file back if validation fails.
    tvr_sha256_file "$dropin" saved_sha || saved_sha=''
    tvr_file_mode "$dropin" saved_mode || saved_mode=''
    local tmp_save
    tmp_save=$(mktemp "${TMPDIR:-/tmp}/tvr-dropin-save.XXXXXX") || return 1
    tvr_register_cleanup "$tmp_save"
    cp -- "$dropin" "$tmp_save" || { rm -f -- "$tmp_save"; return 1; }
    rm -f -- "$dropin"
    local cfg='' __ddir=''
    if tvr_have_function tvr_ssh_paths; then
        tvr_ssh_paths "${PREFIX:-}" cfg __ddir __ddir 2>/dev/null || cfg=''
    fi
    if [ -n "$cfg" ] && command -v sshd >/dev/null 2>&1 && ! sshd -t -f "$cfg" 2>/dev/null; then
        tvr_err 'uninstall: sshd -t failed after drop-in removal; the TVR drop-in was restored'
        cp -- "$tmp_save" "$dropin"
        chmod -- "$saved_mode" "$dropin" 2>/dev/null
        return 1
    fi
    tvr_out 'uninstall: TVR-created SSH drop-in removed'
    return 0
}

# ---------------------------------------------------------------------------
# uninstall (docs/STATE_MACHINES.md §9): ownership-proven removal of TVR
# resources only. Retains shared glibc packages, Microsoft's server tree,
# SSH keys/auth, user shell files and any browser-based code-server.
# ---------------------------------------------------------------------------
uninstall_cmd() {
    local approved=0
    while [ "$#" -gt 0 ]; do
        case $1 in
            --dry-run) ;;
            --yes) approved=1 ;;
            *) tvr_die "$TVR_EXIT_USAGE" "unknown option for uninstall: $1" ;;
        esac
        shift
    done

    local state_root=''
    tvr_state_root state_root
    local -a restore_l=() conflicts=()
    local n_state=0 n_dropin=0

    # 1. Patched launchers: restore only when the current hash matches the
    #    exact post-patch hash TVR recorded; otherwise report a conflict.
    if tvr_have_function tvr_server_find_post_sha; then
        local rows tmp
        tmp=$(tvr_make_temp_root) 2>/dev/null || tmp=''
        if [ -n "$tmp" ]; then
            tvr_register_cleanup "$tmp"
            rows=$tmp/scan.tsv
            if tvr_server_collect_scan_rows "$rows" >/dev/null 2>&1; then
                local line commit status
                while IFS=$'\t' read -r check_id status _summary _evidence _rem _owner; do
                    case $check_id in server.commit.*) ;; *) continue ;; esac
                    commit=${check_id#server.commit.}
                    case $status in
                        ALREADY_PATCHED)
                            restore_l+=("$commit")
                            ;;
                    esac
                done < "$rows"
            fi
        fi
    fi

    # 2. The managed SSH drop-in: removable only when TVR created it
    #    (proven by a committed ssh transaction whose target record carries
    #    a backup id). An adopted pre-existing drop-in is preserved.
    local dropin_real='' __ucfg='' __udir=''
    if tvr_have_function tvr_ssh_paths; then
        tvr_ssh_paths "${PREFIX:-}" __ucfg __udir dropin_real 2>/dev/null || dropin_real=''
    fi
    local dropin_owned=0
    if [ -n "$dropin_real" ] && [ -f "$dropin_real" ]; then
        local tx_dir tx_manifest fline tline f
        for tx_dir in "$state_root/transactions"/*/; do
            [ -d "$tx_dir" ] || continue
            tx_manifest="${tx_dir}manifest.v1"
            [ -f "$tx_manifest" ] || continue
            fline=$(awk -F'\t' '$1 == "meta" && $2 == "final_state" {print $3; exit}' "$tx_manifest" 2>/dev/null)
            [ "$fline" = "committed" ] || continue
            grep -q $'\tssh-dropin\t' "$tx_manifest" 2>/dev/null || continue
            if grep -q $'\tssh-dropin\t' "$tx_manifest" 2>/dev/null \
                && awk -F'\t' '$1 == "target" && $3 == "ssh-dropin" && $9 != "-" {found=1; exit} END {exit !found}' "$tx_manifest" 2>/dev/null; then
                dropin_owned=1
                break
            fi
        done
        [ "$dropin_owned" -eq 1 ] && n_dropin=1
    fi

    # 3. TVR state directory.
    [ -d "$state_root" ] && n_state=1

    tvr_out "uninstall plan:"
    if [ "${#restore_l[@]}" -gt 0 ]; then
        local c
        for c in "${restore_l[@]}"; do
            tvr_out "  restore the patched launcher for commit $c (only if its hash matches TVR's post-patch record)"
        done
    else
        tvr_out "  no TVR-patched launchers found"
    fi
    if [ "$n_dropin" -eq 1 ]; then
        tvr_out "  remove the TVR-created SSH drop-in (ownership proven by a committed transaction with a backup)"
    else
        tvr_out "  keep the SSH drop-in (TVR did not create it, or it is absent)"
    fi
    if [ "$n_state" -eq 1 ]; then
        tvr_out "  remove the TVR state directory (HOME:.local/state/tvr)"
    else
        tvr_out "  no TVR state directory present"
    fi
    tvr_out "  retained: shared glibc packages, Microsoft's server tree, SSH keys and auth config, user shell files, any browser-based code-server"
    tvr_out "  retained: the TVR application files themselves (a working checkout is user data; remove it manually)"

    if [ "$approved" -ne 1 ]; then
        tvr_out "dry run: nothing changed (pass --yes to execute the plan)"
        return "$TVR_EXIT_OK"
    fi

    # Execute: launchers first (their state must exist), then drop-in, then state.
    local failures=0 c cur_sha='' post_sha=''
    for c in "${restore_l[@]+${restore_l[@]}}"; do
        # server_restore_cmd performs every precondition itself (post-patch
        # hash lookup, backup verification, refusal on user modification).
        if server_restore_cmd "$c" --yes; then
            tvr_out "uninstall: launcher restored for commit $c"
        else
            tvr_err "uninstall: launcher restore failed or refused for commit $c; the launcher is preserved untouched"
            failures=$((failures + 1))
        fi
    done

    if [ "$n_dropin" -eq 1 ]; then
        if lifecycle_dropin_remove_owned "$dropin_real"; then
            tvr_out "uninstall: TVR-created SSH drop-in removed"
        else
            tvr_err "uninstall: SSH drop-in removal failed; it is preserved untouched"
            failures=$((failures + 1))
        fi
    fi

    if [ "$n_state" -eq 1 ]; then
        if rm -rf -- "$state_root" && [ ! -e "$state_root" ]; then
            tvr_out "uninstall: TVR state directory removed"
        else
            tvr_err "uninstall: could not remove the state directory"
            failures=$((failures + 1))
        fi
    fi

    [ "$failures" -eq 0 ] || {
        tvr_err "uninstall: $failures step(s) failed; retained resources are listed above"
        return "$TVR_EXIT_ROLLBACK_INCOMPLETE"
    }
    tvr_out "uninstall: complete"
    return "$TVR_EXIT_OK"
}
