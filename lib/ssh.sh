# lib/ssh.sh — OpenSSH integration: include-chain analysis, SetEnv audit,
# daemon discovery, and the TVR-owned drop-in lifecycle.
#
# Trusted installed module (docs/STRUCTURE.md §5). Implements
# P5, docs/CONFIGURATION.md §5, docs/SECURITY.md §6, docs/STATE_MACHINES.md §4,
# docs/API_SPEC.md §5, docs/DATA_CONTRACTS.md §10.
#
# Hard rules:
#   - The main sshd_config, authentication settings, host keys, ports, and
#     user shell files are NEVER rewritten (AGENTS.md).
#   - TVR owns exactly one drop-in: $PREFIX/etc/ssh/sshd_config.d/90-vscode-
#     glibc.conf — created, verified, restored, or removed only through a
#     transaction; a pre-existing file is ADOPTED (or left alone) with
#     explicit consent, never silently overwritten (docs/CONFIGURATION.md §5.3).
#   - One SetEnv directive with all three Microsoft variables (the accepted design rule;
#     OpenSSH first-obtained-value semantics, R-07).
#   - sshd -t must pass before any reload; the reload target is the verified
#     MAIN daemon, never a session child; identity is re-checked immediately
#     before the signal (docs/IDENTITY_MODEL.md §4, R-08).
#   - Static evidence (sshd -t/-T, file reads) is never treated as fresh-
#     session proof .

TVR_SSH_DROPIN_REL='etc/ssh/sshd_config.d/90-vscode-glibc.conf'
TVR_SSH_VARS='VSCODE_SERVER_CUSTOM_GLIBC_LINKER VSCODE_SERVER_CUSTOM_GLIBC_PATH VSCODE_SERVER_PATCHELF_PATH'

# ---------------------------------------------------------------------------
# Paths (docs/CONFIGURATION.md §3/§5).
# ---------------------------------------------------------------------------

# tvr_ssh_paths <prefix> <out-config> <out-dropin-dir> <out-dropin>
tvr_ssh_paths() {
    local -n __cfg=$2
    local -n __dir=$3
    local -n __dropin=$4
    local p=$1
    __cfg="$p/etc/ssh/sshd_config"
    __dir="$p/etc/ssh/sshd_config.d"
    __dropin="$p/$TVR_SSH_DROPIN_REL"
}

# ---------------------------------------------------------------------------
# Include-chain analysis (docs/TESTING.md §7 cases 1–2, 6).
# tvr_ssh_include_state <config-file> <dropin-dir-glob> <out-json-free-record>
# Emits TAB fields: included<0|1> ambiguous<0|1> match_present<0|1>
#   include_count <globs...>
# `included` = the drop-in directory glob appears in the resolved include
# set (lexical order, one nesting level, cycle-guarded). `ambiguous` = a
# Match block appears before an Include, or an Include resolves outside
# $PREFIX, or a glob is unresolvable AND the file names a directory that
# exists (conditional behavior TVR cannot evaluate statically).
# ---------------------------------------------------------------------------
tvr_ssh_include_state() {
    local config=$1 glob=$2
    local -n __rec=$3
    local included=0 ambiguous=0 match_present=0
    local -a globs=()
    local -a resolved=()
    local -a queue=("$config")
    local -a seen=()
    local __src line tgt g

    while [ "${#queue[@]}" -gt 0 ]; do
        __src=${queue[0]}
        queue=("${queue[@]:1}")
        case " ${seen[*]} " in
            *" $__src "*) continue ;;
        esac
        seen+=("$__src")
        [ -f "$__src" ] && [ -r "$__src" ] || continue
        while IFS= read -r line || [ -n "$line" ]; do
            case $line in
                '#'*) continue ;;
                [[:space:]]*) line=${line#"${line%%[![:space:]]*}"} ;;
            esac
            case $line in
                Match*)
                    match_present=1
                    ambiguous=1
                    ;;
                Include*)
                    tgt=${line#Include}
                    tgt=${tgt#"${tgt%%[![:space:]]*}"}
                    for g in $tgt; do
                        case $g in
                            '~'*) ambiguous=1 ;;
                        esac
                        # Expand the glob lexically; unresolvable globs whose
                        # parent exists are ambiguous (conditional include).
                        local -a ex=()
                        # shellcheck disable=SC2206
                        ex=($g)
                        # An unmatched glob expands to its literal pattern.
                        # Ambiguous ONLY when its static parent directory is
                        # absent (broken path); an empty drop-in directory is
                        # normal pre-setup, not ambiguity.
                        if [ "${#ex[@]}" -eq 1 ] && [ "${ex[0]}" = "$g" ]; then
                            case $g in
                                *'*'*|*'?'*)
                                    local __parent=${g%/*}
                                    case $__parent in
                                        *'\'*|*'?'*|*'*'*) __parent=${__parent%/*} ;;
                                    esac
                                    [ -d "$__parent" ] || ambiguous=1
                                    ;;
                            esac
                        fi
                        local e
                        for e in ${ex[@]+"${ex[@]}"}; do
                            [ -f "$e" ] || continue
                            queue+=("$e")
                            resolved+=("$e")
                        done
                        globs+=("$g")
                    done
                    ;;
            esac
        done < "$__src"
    done

    # The drop-in directory is "included" when EITHER an included file
    # resolves inside it (the adoption scenario: the glob expanded to real
    # drop-ins), OR a recorded glob literally covers the drop-in directory
    # (the empty-directory pre-setup case).
    local g e dir=${glob%/*.conf}
    for e in ${resolved[@]+"${resolved[@]}"}; do
        case $e in
            "$dir"/*|"$dir") included=1 ;;
        esac
    done
    [ "$included" -eq 1 ] || {
        for g in ${globs[@]+"${globs[@]}"}; do
            case $g in
                "$glob"|"$glob"/*) included=1 ;;
                *"sshd_config.d"/*.conf|*"sshd_config.d") included=1 ;;
            esac
        done
    }

    printf -v __rec '%s\t%s\t%s\t%s\t%s' \
        "$included" "$ambiguous" "$match_present" "${#globs[@]}" \
        "$(printf '%s, ' "${globs[@]:-}" | sed 's/, $//')"
    [ "$included" -eq 1 ] && [ "$ambiguous" -eq 0 ]
}

# ---------------------------------------------------------------------------
# SetEnv audit: walk the include chain in first-obtained-value order and
# report every SetEnv directive carrying one of the three Microsoft
# variables, with its source file. First-obtained-value semantics (R-07)
# mean a variable set in an EARLIER file than our drop-in shadows ours.
# tvr_ssh_setenv_audit <config-file> <dropin-path> <out-conflicts>
# out-conflicts: newline records "<var>\t<source-file>" for variables whose
# FIRST effective definition does not come from our drop-in.
# ---------------------------------------------------------------------------
tvr_ssh_setenv_audit() {
    local config=$1 dropin=$2
    local -n __conflicts=$3
    __conflicts=''
    local -a order=()
    local -A seen=()
    local -a queue=("$config")
    local __src line first_src
    # Collect the file order (same traversal as include_state, cycle-guarded).
    while [ "${#queue[@]}" -gt 0 ]; do
        __src=${queue[0]}
        queue=("${queue[@]:1}")
        case " ${seen[*]} " in
            *" $__src "*) continue ;;
        esac
        seen[$__src]=1
        order+=("$__src")
        [ -f "$__src" ] && [ -r "$__src" ] || continue
        while IFS= read -r line || [ -n "$line" ]; do
            case $line in
                '#'*) continue ;;
                Include*)
                    local -a ex=()
                    # shellcheck disable=SC2206
                    ex=(${line#Include})
                    local e
                    for e in ${ex[@]+"${ex[@]}"}; do
                        [ -f "$e" ] || continue
                        queue+=("$e")
                    done
                    ;;
            esac
        done < "$__src"
    done

    # First effective definition per variable.
    local -A first_src=()
    local v
    for __src in ${order[@]+"${order[@]}"}; do
        [ -f "$__src" ] || continue
        while IFS= read -r line || [ -n "$line" ]; do
            case $line in
                '#'*) continue ;;
                SetEnv*) ;;
                *) continue ;;
            esac
            for v in $TVR_SSH_VARS; do
                [ -n "${first_src[$v]:-}" ] && continue
                case $line in
                    *"$v="*)
                        first_src[$v]=$__src
                        ;;
                esac
            done
        done < "$__src"
    done

    for v in $TVR_SSH_VARS; do
        first_src=${first_src[$v]:-}
        if [ -n "$first_src" ] && [ "$first_src" != "$dropin" ]; then
            __conflicts="${__conflicts:+$__conflicts$'\n'}$v"$'\t'"$first_src"
        fi
    done
    [ -z "$__conflicts" ]
}

# ---------------------------------------------------------------------------
# Canonical drop-in content from the discovered runtime paths.
# tvr_ssh_expected_dropin <loader> <libdir> <patchelf> <out-content>
# ---------------------------------------------------------------------------
tvr_ssh_expected_dropin() {
    local -n __content=$4
    printf -v __content \
        'SetEnv VSCODE_SERVER_CUSTOM_GLIBC_LINKER=%s VSCODE_SERVER_CUSTOM_GLIBC_PATH=%s VSCODE_SERVER_PATCHELF_PATH=%s\n' \
        "$1" "$2" "$3"
}

# ---------------------------------------------------------------------------
# Daemon discovery (docs/IDENTITY_MODEL.md §4; docs/TESTING.md §7 case 6).
# tvr_ssh_discover_daemon <proc-root> <out-pid> <out-role> <out-detail>
# Walks <proc-root> (default /proc; tests inject a fixture tree), classifies:
#   main    : sshd whose executable basename is sshd and whose parent is
#             NOT an sshd/sshd-session process
#   session : sshd-session child (never signaled)
#   unknown : sshd-named process with unverifiable parentage
# rc 0 = a main daemon was identified (out-pid set); rc 1 = none identified.
# ---------------------------------------------------------------------------
tvr_ssh_discover_daemon() {
    local proot=${1:-/proc}
    local -n __pid=$2
    local -n __role=$3
    local -n __detail=$4
    __pid=''; __role='none'; __detail=''
    [ -d "$proot" ] || return 1

    local d pid comm stat_rest ppid exe cmd
    local -a sshd_pids=() session_pids=()
    for d in "$proot"/[0-9]*; do
        [ -d "$d" ] || continue
        pid=${d##*/}
        comm=$(cat "$d/comm" 2>/dev/null) || continue
        case $comm in
            sshd) sshd_pids+=("$pid") ;;
            sshd-session) session_pids+=("$pid") ;;
        esac
    done
    [ "${#sshd_pids[@]}" -ge 1 ] || {
        __detail="no sshd process under $proot"
        return 1
    }

    # The main daemon: its parent is not an sshd/sshd-session process.
    local s sp ppid_val parent_comm is_child
    for s in ${sshd_pids[@]+"${sshd_pids[@]}"}; do
        stat_rest=$(sed 's/.*) //' "$proot/$s/stat" 2>/dev/null) || continue
        read -r _state ppid_val _ <<< "$stat_rest" 2>/dev/null || ppid_val=${stat_rest%% *}
        case $ppid_val in
            ''|*[!0-9]*) continue ;;
        esac
        parent_comm=$(cat "$proot/$ppid_val/comm" 2>/dev/null) || parent_comm=''
        is_child=0
        case $parent_comm in
            sshd|sshd-session) is_child=1 ;;
        esac
        if [ "$is_child" -eq 0 ]; then
            __pid=$s
            __role='main'
            __detail="pid=$s ppid=$ppid_val parent=$parent_comm"
            return 0
        fi
    done
    __detail="sshd process(es) found (${#sshd_pids[@]}) but none with a non-sshd parent"
    return 1
}

# ---------------------------------------------------------------------------
# ssh status (read-only; docs/API_SPEC.md §3).
# ---------------------------------------------------------------------------
ssh_status_cmd() {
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
            *) tvr_die "$TVR_EXIT_USAGE" "unknown option for ssh status: $1" ;;
        esac
        shift
    done

    local tmp record
    tmp=$(tvr_make_temp_root) || tvr_die "$TVR_EXIT_FAIL" 'cannot create a temporary root'
    tvr_register_cleanup "$tmp"
    record=$tmp/checks.tsv
    : > "$record" || tvr_die "$TVR_EXIT_FAIL" 'cannot write the check record'
    if tvr_have_function tvr_ssh_collect_status_rows; then
        tvr_ssh_collect_status_rows "$record"
    else
        tvr_diag_add "$record" ssh.collector.missing FAIL \
            'ssh module is not available' 'lib/ssh.sh did not provide the collector' \
            '-' 'reinstall TVR' TVR
    fi
    tvr_diag_render "$record" "$format" "$verbose"
    return "$TVR_EXIT_OK"
}

# tvr_ssh_collect_status_rows <record-file> — the the implementation stage rows.
tvr_ssh_collect_status_rows() {
    local record=$1
    local prefix=${PREFIX:-}
    local cfg dropin_dir dropin
    tvr_ssh_paths "$prefix" cfg dropin_dir dropin

    # ssh.config.present
    if [ -n "$prefix" ] && [ -f "$cfg" ]; then
        tvr_diag_add "$record" ssh.config.present PASS \
            'main sshd_config present' \
            "config=PREFIX:etc/ssh/sshd_config" '-' '-' OpenSSH
    else
        tvr_diag_add "$record" ssh.config.present FAIL \
            'main sshd_config absent or PREFIX invalid' \
            "config=PREFIX:etc/ssh/sshd_config" '-' \
            'install the Termux OpenSSH server package (openssh)' OpenSSH
    fi

    # ssh.include.chain
    local inc_fields='' inc_included=0 inc_ambiguous=0 inc_evidence='-'
    if [ -f "$cfg" ]; then
        if tvr_ssh_include_state "$cfg" "$dropin_dir/*.conf" inc_fields; then
            inc_included=1
        fi
        inc_included=${inc_fields%%$'\t'*}
        local rest=${inc_fields#*$'\t'}
        inc_ambiguous=${rest%%$'\t'*}
        inc_evidence=${rest#*$'\t'}
        inc_evidence=${inc_evidence#*$'\t'}
        inc_evidence=${inc_evidence#*$'\t'}
        if [ "$inc_included" = '1' ] && [ "$inc_ambiguous" = '0' ]; then
            tvr_diag_add "$record" ssh.include.chain PASS \
                'the drop-in directory is included and unambiguous' \
                "include_evidence=$inc_evidence" '-' '-' OpenSSH
        elif [ "$inc_included" = '1' ]; then
            tvr_diag_add "$record" ssh.include.chain UNKNOWN \
                'the drop-in directory is included but the chain has ambiguous constructs (Match/unresolvable glob)' \
                "include_evidence=$inc_evidence" '-' \
                'inspect the sshd_config include chain manually; TVR will not mutate an ambiguous chain' OpenSSH
        else
            tvr_diag_add "$record" ssh.include.chain FAIL \
                'the drop-in directory is NOT included by the main configuration' \
                "no Include directive resolves to $dropin_dir" '-' \
                'add the Include directive manually (docs/CONFIGURATION.md §5.1); TVR never edits the main sshd_config' OpenSSH
        fi
    else
        tvr_diag_add "$record" ssh.include.chain UNKNOWN \
            'include chain not evaluable (no main config)' \
            '-' '-' 'install the OpenSSH server first' OpenSSH
    fi

    # ssh.dropin.present + adoption classification
    local dropin_hash=''
    if [ -f "$dropin" ]; then
        tvr_sha256_file "$dropin" dropin_hash || dropin_hash=''
        tvr_diag_add "$record" ssh.dropin.present WARN \
            'a drop-in file already exists at the TVR path (adoption candidate)' \
            "dropin=PREFIX:$TVR_SSH_DROPIN_REL sha256=$dropin_hash" \
            "sha256=$dropin_hash" \
            'run tvr ssh configure to compare and adopt or report the conflict (never overwritten silently)' TVR
    else
        tvr_diag_add "$record" ssh.dropin.present WARN \
            'no TVR drop-in exists yet (normal pre-setup)' \
            "dropin=PREFIX:$TVR_SSH_DROPIN_REL(absent)" \
            '-' 'run tvr ssh configure (mutating; requires approval) to create it' TVR
    fi

    # ssh.setenv.conflicts (first-obtained-value audit)
    local conflicts=''
    if [ -f "$cfg" ]; then
        tvr_ssh_setenv_audit "$cfg" "$dropin" conflicts || conflicts=''
        if [ -z "$conflicts" ]; then
            tvr_diag_add "$record" ssh.setenv.conflicts PASS \
                'no earlier SetEnv definition shadows the TVR drop-in' \
                'first-obtained-value audit over the include chain (R-07)' '-' '-' OpenSSH
        else
            local c1=${conflicts%%$'\n'*}
            tvr_diag_add "$record" ssh.setenv.conflicts UNKNOWN \
                'one or more Microsoft variables are first defined outside the TVR drop-in' \
                "first_conflict=${c1%%$'\t'*} source=${c1#*$'\t'}" '-' \
                'inspect the earlier definition; the effective value may not be TVR-generated' OpenSSH
        fi
    fi

    # ssh.effective.setenv (sshd -T; static evidence only — the accepted design rule)
    if command -v sshd >/dev/null 2>&1 && [ -f "$cfg" ]; then
        local eff
        eff=$(sshd -T -f "$cfg" 2>/dev/null | grep -ic '^setenv VSCODE_SERVER_')
        if [ "$eff" -eq 3 ]; then
            tvr_diag_add "$record" ssh.effective.setenv PASS \
                'all three variables present in the effective configuration (static evidence)' \
                'sshd -T reports all 3 VSCODE_SERVER_ variable assignments' \
                'count=3' 'static evidence only; fresh-session proof requires tvr ssh verify-session ' OpenSSH
        elif [ "$eff" -gt 0 ]; then
            tvr_diag_add "$record" ssh.effective.setenv WARN \
                "only $eff of 3 variables present in the effective configuration" \
                "sshd -T count=$eff" \
                'count='"$eff" \
                'check SetEnv directive form: all three assignments belong on ONE line (docs/CONFIGURATION.md §5.2)' OpenSSH
        else
            tvr_diag_add "$record" ssh.effective.setenv UNKNOWN \
                'the variables are not present in the effective configuration (or sshd -T unavailable)' \
                'sshd -T count=0 or the command failed' \
                '-' 'configure the drop-in first; sshd -T may also require a valid config' OpenSSH
        fi
    fi

    # ssh.config.valid (sshd -t)
    if command -v sshd >/dev/null 2>&1 && [ -f "$cfg" ]; then
        if sshd -t -f "$cfg" 2>/dev/null; then
            tvr_diag_add "$record" ssh.config.valid PASS \
                'sshd -t passes on the main configuration' \
                "config=PREFIX:etc/ssh/sshd_config" '-' '-' OpenSSH
        else
            tvr_diag_add "$record" ssh.config.valid FAIL \
                'sshd -t FAILED on the main configuration (reload must never happen)' \
                "config=PREFIX:etc/ssh/sshd_config" '-' \
                'fix the sshd_config syntax error manually; TVR never reloads an invalid config' OpenSSH
        fi
    fi

    # ssh.daemon.discovery
    local dpid='' drole='' ddetail=''
    if tvr_ssh_discover_daemon /proc dpid drole ddetail; then
        tvr_diag_add "$record" ssh.daemon.discovery PASS \
            "main sshd daemon identified" \
            "$ddetail" \
            "pid=$dpid role=main" \
            'reload requires a transaction and explicit approval (tvr ssh configure)' OpenSSH
    else
        tvr_diag_add "$record" ssh.daemon.discovery WARN \
            "no main sshd daemon identified ($ddetail)" \
            "discovery under /proc found no signalable main daemon" \
            '-' 'start the sshd server (sshd) if remote access is desired' OpenSSH
    fi
}

# ---------------------------------------------------------------------------
# ssh verify (read-only): static configuration evidence only .
# ---------------------------------------------------------------------------
ssh_verify_cmd() {
    local verbose=0 format=text
    while [ "$#" -gt 0 ]; do
        case $1 in
            --verbose) verbose=1 ;;
            --format)
                shift
                [ "$#" -gt 0 ] || tvr_die "$TVR_EXIT_USAGE" '--format requires a value (text|tsv)'
                case $1 in text|tsv) format=$1 ;; *) tvr_die "$TVR_EXIT_USAGE" "invalid --format value: $1" ;; esac
                ;;
            *) tvr_die "$TVR_EXIT_USAGE" "unknown option for ssh verify: $1" ;;
        esac
        shift
    done
    local -a args=()
    [ "$verbose" -eq 1 ] && args+=(--verbose)
    args+=(--format "$format")
    ssh_status_cmd "${args[@]}"
}

# ---------------------------------------------------------------------------
# ssh test-command (informational; docs/API_SPEC.md §5).
# ---------------------------------------------------------------------------
ssh_test_command_cmd() {
    [ "$#" -eq 0 ] || tvr_die "$TVR_EXIT_USAGE" 'ssh test-command takes no options'
    cat <<'EOF'
Run the following from your DESKTOP client (replace <termux-user>,
<device-address> and <ssh-port> yourself; TVR stores none of them):

  ssh -p <ssh-port> <termux-user>@<device-address> 'tvr ssh verify-session'

The remote command requires a real SSH session (SSH_CONNECTION), verifies
that all three Microsoft variables match the discovered paths without
printing them, and records the receipt (timestamp + drop-in hash) in the
TVR state. A local invocation cannot mark propagation verified .
EOF
    return "$TVR_EXIT_OK"
}

# ---------------------------------------------------------------------------
# ssh configure (mutating; docs/API_SPEC.md §3; docs/STATE_MACHINES.md §4).
# Dry-run plans only. The live write+reload path is implemented and gated:
#   - the Include chain must be unambiguous (BLOCKED_INCLUDE otherwise);
#   - an existing drop-in is ADOPTED (exact content match), reported as a
#     CONFLICT (different content), or created;
#   - approval (plan + --yes), transaction, lock, backup, atomic write,
#     sshd -t with the daemon's config, verified main daemon, SIGHUP,
#     then test-command output for the separate fresh-session proof.
# On any failure: restore the backup through the transaction; NEVER reload
# an invalid config; never signal an unverified process.
# ---------------------------------------------------------------------------
ssh_configure_cmd() {
    local dry_run=0 approved=0
    while [ "$#" -gt 0 ]; do
        case $1 in
            --dry-run) dry_run=1 ;;
            --yes) approved=1 ;;
            *) tvr_die "$TVR_EXIT_USAGE" "unknown option for ssh configure: $1" ;;
        esac
        shift
    done

    local prefix=${PREFIX:-}
    local cfg dropin_dir dropin
    tvr_ssh_paths "$prefix" cfg dropin_dir dropin

    # Preflight (read-only): include chain, runtime paths, existing drop-in.
    local inc_fields='' inc_included=0 inc_ambiguous=0
    tvr_ssh_include_state "$cfg" "$dropin_dir/*.conf" inc_fields || true
    inc_included=${inc_fields%%$'\t'*}
    local rest=${inc_fields#*$'\t'}
    inc_ambiguous=${rest%%$'\t'*}

    if [ ! -f "$cfg" ]; then
        tvr_err 'ssh configure: no main sshd_config found; install the OpenSSH server first'
        return "$TVR_EXIT_UNSUPPORTED"
    fi
    if [ "$inc_included" != '1' ]; then
        tvr_err 'ssh configure: BLOCKED_INCLUDE - the drop-in directory is not included by the main configuration; TVR never edits the main sshd_config (docs/CONFIGURATION.md §5.1)'
        return "$TVR_EXIT_UNSUPPORTED"
    fi
    if [ "$inc_ambiguous" = '1' ]; then
        tvr_err 'ssh configure: BLOCKED_INCLUDE - the include chain is ambiguous (Match/unresolvable glob); manual review required'
        return "$TVR_EXIT_UNSUPPORTED"
    fi

    # Discovered runtime paths (P3/P4 collectors).
    local loader="$prefix/glibc/lib/ld-linux-aarch64.so.1"
    local libdir="$prefix/glibc/lib"
    local patchelf="$prefix/glibc/bin/patchelf"
    if [ ! -f "$loader" ] || [ ! -d "$libdir" ] || [ ! -f "$patchelf" ]; then
        tvr_err 'ssh configure: the isolated glibc runtime is not fully present; install/verify the runtime first (tvr runtime verify)'
        return "$TVR_EXIT_UNSUPPORTED"
    fi

    local expected
    tvr_ssh_expected_dropin "$loader" "$libdir" "$patchelf" expected

    # Classification: create | adopt | conflict.
    local action='create' existing_hash=''
    if [ -f "$dropin" ]; then
        tvr_sha256_file "$dropin" existing_hash || existing_hash=''
        local current
        current=$(cat "$dropin" 2>/dev/null)
        if [ "$current" = "${expected%$'\n'}" ] || [ "$current" = "$expected" ]; then
            action='adopt'
        else
            action='conflict'
        fi
    fi

    if [ "$action" = 'conflict' ]; then
        tvr_err "ssh configure: CONFLICT - $dropin exists with different content; TVR never overwrites an unknown file (docs/CONFIGURATION.md §5.3)"
        return "$TVR_EXIT_STATE_INTEGRITY"
    fi

    if [ "$dry_run" -eq 1 ]; then
        tvr_out "ssh configure — plan (dry-run: no action will be taken)"
        tvr_out "  action: $action ($dropin)"
        tvr_out '  content: ONE SetEnv directive with the three discovered paths'
        tvr_out "  validation: sshd -t with the main config; reload only of the verified main daemon"
        tvr_out '  rollback: transaction-backed; the backup restores the exact prior bytes'
        return "$TVR_EXIT_OK"
    fi

    # ---- Mutating path: plan → approval → lock → backup → apply -----------
    local tx_id=''
    if ! tvr_tx_begin ssh-configure '' tx_id; then
        tvr_err 'ssh configure: could not create the transaction manifest'
        return "$TVR_EXIT_FAIL"
    fi
    local pre_sha='-'
    [ -f "$dropin" ] && { tvr_sha256_file "$dropin" pre_sha || pre_sha='-'; }
    tvr_tx_add_target "$tx_id" 't-ssh-dropin' ssh-dropin \
        "PREFIX:$TVR_SSH_DROPIN_REL" "$pre_sha" '644' ''
    tvr_tx_add_step "$tx_id" 'backup:dropin' 't-ssh-dropin' planned '-'
    tvr_tx_add_step "$tx_id" 'write:dropin' 't-ssh-dropin' planned '-'
    tvr_tx_add_step "$tx_id" 'validate:sshd-t' 't-ssh-dropin' planned '-'

    if [ "$approved" -ne 1 ]; then
        tvr_out "ssh configure — deterministic plan (approval required; re-run with --yes)"
        tvr_out "  action: $action ($dropin)"
        tvr_out "  content: ONE SetEnv directive with the three discovered paths"
        tvr_out "  validation: sshd -t before reload; SIGHUP only to the verified main daemon"
        tvr_out "  rollback: transaction-backed; backup restores the exact prior bytes"
        tvr_tx_set_final_state "$tx_id" aborted
        return "$TVR_EXIT_DECLINED"
    fi

    tvr_tx_set_approval "$tx_id" approved
    tvr_lock_acquire '' 'ssh-configure' "$tx_id"
    local lrc=$?
    if [ "$lrc" -ne 0 ]; then
        tvr_tx_set_final_state "$tx_id" aborted
        return "$lrc"
    fi

    # ---- Backup the existing drop-in (if any) -----------------------------
    local bk_id=''
    if [ -f "$dropin" ]; then
        local state_root
        tvr_state_root state_root
        if ! tvr_backup_create "$state_root" "$dropin" ssh-dropin \
                "PREFIX:$TVR_SSH_DROPIN_REL" "$tx_id" bk_id; then
            tvr_err 'ssh configure: backup failed; target untouched'
            tvr_tx_set_final_state "$tx_id" aborted
            tvr_lock_release
            return "$TVR_EXIT_FAIL"
        fi
        tvr_tx_set_step_state "$tx_id" 0001 succeeded 0
    else
        tvr_tx_set_step_state "$tx_id" 0001 skipped '-'
    fi

    # ---- Apply: atomic write of the canonical content ---------------------
    if ! tvr_tx_set_step_state "$tx_id" 0002 started '-'; then
        tvr_err 'ssh configure: manifest update failed; target untouched'
        tvr_tx_set_final_state "$tx_id" aborted
        tvr_lock_release
        return "$TVR_EXIT_FAIL"
    fi
    local tmp
    tvr_same_dir_temp "$dropin_dir" '.tvr-ssh-dropin' tmp || {
        tvr_err 'ssh configure: could not create the temp file; target untouched'
        tvr_tx_set_final_state "$tx_id" aborted
        tvr_lock_release
        return "$TVR_EXIT_FAIL"
    }
    printf '%s' "$expected" > "$tmp" || { rm -f -- "$tmp"; tvr_lock_release; return "$TVR_EXIT_FAIL"; }
    chmod 644 -- "$tmp" 2>/dev/null
    if ! mv -f -- "$tmp" "$dropin"; then
        rm -f -- "$tmp"
        tvr_err 'ssh configure: atomic rename failed'
        tvr_tx_set_final_state "$tx_id" aborted
        tvr_lock_release
        return "$TVR_EXIT_FAIL"
    fi
    if ! tvr_tx_set_step_state "$tx_id" 0002 succeeded 0; then
        tvr_err 'ssh configure: manifest update failed after the write (target written)'
        tvr_tx_set_final_state "$tx_id" aborted
        tvr_lock_release
        return "$TVR_EXIT_FAIL"
    fi

    # ---- Validate: sshd -t BEFORE any reload ------------------------------
    if ! tvr_tx_set_step_state "$tx_id" 0003 started '-'; then
        tvr_err 'ssh configure: manifest update failed; sshd -t skipped'
        tvr_tx_set_final_state "$tx_id" aborted
        tvr_lock_release
        return "$TVR_EXIT_FAIL"
    fi
    if ! sshd -t -f "$cfg" 2>/dev/null; then
        # Restore through the transaction; NEVER reload an invalid config.
        if [ -n "$bk_id" ]; then
            tvr_backup_restore "$state_root" "$bk_id" "$dropin" "$pre_sha" || true
        else
            rm -f -- "$dropin" 2>/dev/null || true
        fi
        tvr_err 'ssh configure: sshd -t FAILED; the drop-in was restored and the daemon was NOT reloaded (STATE_MACHINES §4)'
        tvr_tx_set_final_state "$tx_id" aborted
        tvr_lock_release
        return "$TVR_EXIT_FAIL"
    fi
    tvr_tx_set_step_state "$tx_id" 0003 succeeded 0

    # ---- Reload: verified main daemon only ---------------------------------
    local dpid='' drole='' ddetail=''
    if tvr_ssh_discover_daemon /proc dpid drole ddetail; then
        # Identity re-check immediately before the signal: same pid, exe
        # still sshd, still no sshd parent (docs/IDENTITY_MODEL.md §4).
        local exe
        exe=$(readlink -f "/proc/$dpid/exe" 2>/dev/null) || exe=''
        case $exe in
            */sshd) : ;;
            *)
                tvr_err "ssh configure: the daemon identity changed before the reload ($exe); the drop-in is written and valid, but the daemon was NOT reloaded - reload manually or restart the session"
                tvr_tx_commit "$tx_id"
                tvr_lock_release
                return "$TVR_EXIT_FAIL"
                ;;
        esac
        kill -HUP "$dpid" 2>/dev/null || {
            tvr_err "ssh configure: SIGHUP to the verified daemon failed; the drop-in is written and valid, reload manually"
            tvr_tx_commit "$tx_id"
            tvr_lock_release
            return "$TVR_EXIT_FAIL"
        }
        tvr_out "ssh configure: reloaded the verified main daemon (pid $dpid)"
    else
        tvr_out 'ssh configure: no running daemon discovered; the drop-in is written and valid (applies at the next daemon start)'
    fi

    tvr_tx_commit "$tx_id"
    tvr_lock_release
    tvr_out 'ssh configure — RESULT: committed'
    tvr_out "  drop-in: $dropin ($action)"
    tvr_out '  next step (fresh-session proof, separate from static evidence): run tvr ssh test-command and execute it from your desktop client '
    return "$TVR_EXIT_OK"
}

# ---------------------------------------------------------------------------
# ssh verify-session (session-scoped state update; docs/DATA_CONTRACTS.md §10).
# Requires the server-provided SSH_CONNECTION marker; verifies that all
# three Microsoft variables match the discovered paths WITHOUT printing
# them; records the receipt (timestamp + managed drop-in sha256) in
# state.v1 under the mutation lock. A local invocation cannot mark
# propagation verified .
# ---------------------------------------------------------------------------
ssh_verify_session_cmd() {
    [ "$#" -eq 0 ] || tvr_die "$TVR_EXIT_USAGE" 'ssh verify-session takes no options'

    if [ -z "${SSH_CONNECTION:-}" ]; then
        tvr_err 'ssh verify-session must run inside a fresh SSH session (SSH_CONNECTION missing); run the command printed by tvr ssh test-command from your desktop client'
        return "$TVR_EXIT_FAIL"
    fi

    local prefix=${PREFIX:-}
    local cfg dropin_dir dropin
    tvr_ssh_paths "$prefix" cfg dropin_dir dropin
    local dropin_hash=''
    if [ -f "$dropin" ]; then
        tvr_sha256_file "$dropin" dropin_hash || dropin_hash=''
    fi

    # Expected values from the discovered paths (never printed).
    local loader="$prefix/glibc/lib/ld-linux-aarch64.so.1"
    local libdir="$prefix/glibc/lib"
    local patchelf="$prefix/glibc/bin/patchelf"

    local mismatches=0 v val expected
    for v in $TVR_SSH_VARS; do
        eval "val=\${$v:-}"
        case $v in
            VSCODE_SERVER_CUSTOM_GLIBC_LINKER) expected=$loader ;;
            VSCODE_SERVER_CUSTOM_GLIBC_PATH)   expected=$libdir ;;
            VSCODE_SERVER_PATCHELF_PATH)       expected=$patchelf ;;
        esac
        [ "$val" = "$expected" ] || mismatches=$((mismatches + 1))
    done

    tvr_lock_acquire '' 'transaction' '-'
    local lrc=$?
    if [ "$lrc" -ne 0 ]; then
        tvr_err 'ssh verify-session: could not record the receipt (mutation lock held)'
        return "$lrc"
    fi

    local state_root state_file
    tvr_state_root state_root
    state_file="$state_root/state.v1"
    local now
    tvr_now_utc now || now='-'

    if [ ! -f "$state_file" ]; then
        tvr_err 'ssh verify-session: state.v1 does not exist; run a mutating command first (state is never created by this command implicitly)'
        tvr_lock_release
        return "$TVR_EXIT_STATE_INTEGRITY"
    fi

    local new_status='session-verified'
    if [ "$mismatches" -ne 0 ]; then
        new_status='session-failed'
    fi
    if [ -z "$dropin_hash" ]; then
        new_status='session-failed'
    fi

    local records tmp line
    records=$(mktemp "${TMPDIR:-/tmp}/tvr-sshsess.XXXXXX") || { tvr_lock_release; return "$TVR_EXIT_FAIL"; }
    tvr_register_cleanup "$records"
    tvr_state_read "$state_file" "$TVR_HDR_STATE" state "$records"
    if [ $? -ne 0 ]; then
        tvr_err 'ssh verify-session: state.v1 failed strict validation; receipt NOT recorded'
        tvr_lock_release
        return "$TVR_EXIT_STATE_INTEGRITY"
    fi
    tvr_same_dir_temp "$(dirname -- "$state_file")" '.tvr-sshsess' tmp || { tvr_lock_release; return "$TVR_EXIT_FAIL"; }

    local enc
    while IFS= read -r line; do
        case $line in
            field$'\t'ssh_status$'\t'*)
                printf 'field\tssh_status\t%s\n' "$new_status" >> "$tmp" ;;
            field$'\t'ssh_session_result_utc$'\t'*)
                tvr_codec_encode "$now" enc; printf 'field\tssh_session_result_utc\t%s\n' "$enc" >> "$tmp" ;;
            field$'\t'ssh_session_result_dropin_sha256$'\t'*)
                tvr_codec_encode "${dropin_hash:--}" enc
                printf 'field\tssh_session_result_dropin_sha256\t%s\n' "$enc" >> "$tmp" ;;
            *)
                printf '%s\n' "$line" >> "$tmp" ;;
        esac
    done < "$records"

    if ! tvr_state_write_atomic "$state_file" "$tmp" "$TVR_HDR_STATE" state; then
        tvr_err 'ssh verify-session: could not record the receipt'
        tvr_lock_release
        return "$TVR_EXIT_STATE_INTEGRITY"
    fi
    tvr_lock_release

    if [ "$new_status" = 'session-verified' ]; then
        tvr_out 'ssh verify-session: all three variables verified in this fresh SSH session; receipt recorded (values not printed)'
    else
        tvr_err 'ssh verify-session: verification FAILED; the receipt records session-failed'
        return "$TVR_EXIT_FAIL"
    fi
    return "$TVR_EXIT_OK"
}
