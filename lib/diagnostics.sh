# lib/diagnostics.sh — check-result model, report rendering, and the
# read-only `tvr status` command.
#
# Trusted installed module (docs/STRUCTURE.md §5). Check results follow the
# model in docs/OBSERVABILITY.md §1; the TSV summary columns follow
# docs/API_SPEC.md §6. This module is read-only: it never initializes,
# migrates, or writes persistent state (docs/API_SPEC.md §1). Missing state
# areas are reported as SKIP/UNKNOWN checks until the state engine exists
# (implementation the implementation stage).
#
# Check record format (process-local temp file, never persisted):
#   check_id<TAB>status<TAB>summary<TAB>detail<TAB>evidence<TAB>remediation<TAB>owner
# Exactly 7 fields; every field is sanitized at add time (TAB/CR/LF become
# spaces) per docs/API_SPEC.md §6.

# ---------------------------------------------------------------------------
# Record helpers.
# ---------------------------------------------------------------------------

# tvr_diag_sanitize <text> — make a value safe for a single TSV field.
# Pure Bash parameter expansion: no external utility dependency.
tvr_diag_sanitize() {
    local value=${1//$'\t'/ }
    value=${value//$'\r'/ }
    value=${value//$'\n'/ }
    printf '%s' "$value"
}

# tvr_diag_add <record-file> <check_id> <status> <summary> <detail> <evidence> <remediation> <owner>
tvr_diag_add() {
    local record=$1 check_id=$2 status=$3 summary=$4 detail=$5 evidence=$6 remediation=$7 owner=$8
    local line
    line="$(tvr_diag_sanitize "$check_id")$(printf '\t')$(tvr_diag_sanitize "$status")$(printf '\t')$(tvr_diag_sanitize "$summary")$(printf '\t')$(tvr_diag_sanitize "$detail")$(printf '\t')$(tvr_diag_sanitize "$evidence")$(printf '\t')$(tvr_diag_sanitize "$remediation")$(printf '\t')$(tvr_diag_sanitize "$owner")"
    printf '%s\n' "$line" >> "$record"
}

# ---------------------------------------------------------------------------
# Renderers. Text is the default human format; TSV is the stable summary
# format (docs/API_SPEC.md §6): one header line plus one line per check,
# columns check_id, status, summary, evidence, remediation, owner.
# ---------------------------------------------------------------------------

# tvr_diag_split7 <line> <f1var>..<f7var> — exact 7-field split. `read` with
# IFS=$'\t' collapses adjacent TABs (whitespace-IFS semantics), which would
# shift columns whenever a middle field is empty (e.g. an empty detail);
# records legitimately contain empty fields, so splitting is manual.
tvr_diag_split7() {
    local __line=$1; shift
    local __rest=$__line __i
    for __i in 1 2 3 4 5 6; do
        printf -v "$1" '%s' "${__rest%%$'\t'*}"
        __rest=${__rest#*$'\t'}
        shift
    done
    printf -v "$1" '%s' "$__rest"
}

tvr_diag_render_tsv() {
    local record=$1
    printf 'check_id\tstatus\tsummary\tevidence\tremediation\towner\n'
    local line check_id status summary detail evidence remediation owner
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        tvr_diag_split7 "$line" check_id status summary detail evidence remediation owner
        [ -n "$check_id" ] || continue
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$check_id" "$status" "$summary" "$evidence" "$remediation" "$owner"
    done < "$record"
}

tvr_diag_render_text() {
    local record=$1 verbose=$2
    local line check_id status summary detail evidence remediation owner
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        tvr_diag_split7 "$line" check_id status summary detail evidence remediation owner
        [ -n "$check_id" ] || continue
        printf '%-34s %-7s %s\n' "$check_id" "$status" "$summary"
        if [ -n "$remediation" ] && [ "$remediation" != '-' ]; then
            printf '  remediation: %s\n' "$remediation"
        fi
        if [ "$verbose" -eq 1 ]; then
            if [ -n "$detail" ] && [ "$detail" != '-' ]; then
                printf '  detail: %s\n' "$detail"
            fi
            if [ -n "$evidence" ] && [ "$evidence" != '-' ]; then
                printf '  evidence: %s\n' "$evidence"
            fi
        fi
    done < "$record"
}

tvr_diag_render() {
    local record=$1 format=$2 verbose=$3
    case $format in
        tsv) tvr_diag_render_tsv "$record" ;;
        *)  tvr_diag_render_text "$record" "$verbose" ;;
    esac
}

# ---------------------------------------------------------------------------
# status command (docs/API_SPEC.md §3: read-only; redacts private values in
# exported output; export mode arrives in a later phase).
#
# Exit semantics (docs/OBSERVABILITY.md §6): the exit code describes command
# completion, while check statuses describe environment health. `status`
# exits 0 when the report was produced, even if individual checks FAIL.
# ---------------------------------------------------------------------------
status_cmd() {
    local verbose=0 format=text
    while [ "$#" -gt 0 ]; do
        case $1 in
            --verbose)
                verbose=1
                ;;
            --format)
                shift
                [ "$#" -gt 0 ] || tvr_die "$TVR_EXIT_USAGE" "--format requires a value (text|tsv)"
                case $1 in
                    text|tsv) format=$1 ;;
                    *) tvr_die "$TVR_EXIT_USAGE" "invalid --format value: $1 (expected text or tsv)" ;;
                esac
                ;;
            --format=text|--format=tsv)
                format=${1#--format=}
                ;;
            *)
                tvr_die "$TVR_EXIT_USAGE" "unknown option for status: $1"
                ;;
        esac
        shift
    done

    local tmp record collect_rc
    tmp=$(tvr_make_temp_root) || tvr_die "$TVR_EXIT_FAIL" "cannot create a temporary root"
    tvr_register_cleanup "$tmp"
    record=$tmp/checks.tsv
    : > "$record" || tvr_die "$TVR_EXIT_FAIL" "cannot write the check record"

    if ! tvr_have_function tvr_platform_collect; then
        tvr_diag_add "$record" \
            platform.collector.missing FAIL \
            "platform module is not available" \
            "lib/platform.sh did not provide tvr_platform_collect" \
            "-" \
            "reinstall TVR; the installation is incomplete" \
            TVR
    else
        tvr_platform_collect "$record"
        collect_rc=$?
        if [ "$collect_rc" -ne 0 ]; then
            tvr_diag_add "$record" \
                platform.collect FAIL \
                "platform collection failed (collector exit $collect_rc)" \
                "tvr_platform_collect returned $collect_rc" \
                "-" \
                "if this persists, reinstall TVR and report the failure with a sanitized diagnostic (no personal data)" \
                TVR
        fi
    fi

    # Runtime package rows land live in the implementation stage: the
    # runtime collector emits detection/inventory rows when its module is
    # present; the module-degraded case is reported explicitly rather than
    # silently omitted (the accepted design rule consequences).
    if tvr_have_function tvr_runtime_collect_status_rows; then
        tvr_runtime_collect_status_rows "$record"
        runtime_rc=$?
        if [ "$runtime_rc" -ne 0 ]; then
            tvr_diag_add "$record" \
                runtime.collect FAIL \
                "runtime collection failed (collector exit $runtime_rc)" \
                "tvr_runtime_collect_status_rows returned $runtime_rc" \
                "-" \
                "if this persists, reinstall TVR and report the failure with a sanitized diagnostic (no personal data)" \
                TVR
        fi
    else
        tvr_diag_add "$record" \
            runtime.collector.missing FAIL \
            "runtime module is not available" \
            "lib/runtime.sh did not provide the the implementation stage collector" \
            "-" \
            "reinstall TVR; the installation is incomplete" \
            TVR
    fi

    # State-dependent areas of the API_SPEC §3 status contract that no landed
    # phase covers yet remain explicit placeholder rows — never silent
    # omissions and never persisted state (the accepted design rule/the accepted design rule).
    tvr_diag_add "$record" \
        state.runtime.status UNKNOWN \
        "glibc runtime functionally unverified in this build" \
        "package provenance is detected live (the implementation stage rows above); functional runtime verification arrives with the implementation stage" \
        "-" \
        "no action; loader/symbol/getconf verification arrives with the implementation stage" \
        TVR
    tvr_diag_add "$record" \
        state.ssh.status UNKNOWN \
        "SSH integration status not determined in this build" \
        "drop-in configuration and validation arrive with the implementation stage" \
        "-" \
        "no action; SSH integration arrives with the implementation stage" \
        TVR
    tvr_diag_add "$record" \
        state.last.transaction SKIP \
        "transaction state not initialized yet" \
        "the state engine landed in the implementation stage; state.v1 is created by the first mutating command's commit — read-only commands never create it (API_SPEC §1, the accepted design rule)" \
        "-" \
        "no action; run a mutating command (e.g. a future install) to initialize state" \
        TVR

    tvr_diag_render "$record" "$format" "$verbose"
    return "$TVR_EXIT_OK"
}
