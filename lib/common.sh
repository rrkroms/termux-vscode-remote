# lib/common.sh — TVR shared constants and low-level helpers.
#
# Trusted installed module (docs/STRUCTURE.md §5–§6). This file must never
# source user configuration, state files, transaction manifests, downloaded
# content, or any generated data (AGENTS.md shell rules). State and config
# values are untrusted data parsed as text.
#
# the implementation stage scope: constants, exit codes, throwaway temp-root helper, cleanup
# registry, output discipline. No environment mutation happens here.

# ---------------------------------------------------------------------------
# Version and schema compatibility (docs/API_SPEC.md §1: help/version print
# usage/version and schema compatibility).
# ---------------------------------------------------------------------------
TVR_VERSION='1.0.0-beta.1'
TVR_STATE_SCHEMA_COMPAT='TVR-STATE 1'
TVR_BUILD_DESCRIPTION='diagnostics, state/transaction engine, runtime provenance and verification, SSH integration, launcher compatibility (patching requires an enabled profile)'

# ---------------------------------------------------------------------------
# Exit codes — exactly the table in docs/API_SPEC.md §7.
# ---------------------------------------------------------------------------
TVR_EXIT_OK=0                      # completed; non-failing warnings reported
TVR_EXIT_FAIL=1                    # general operational failure
TVR_EXIT_USAGE=2                   # invalid command/arguments
TVR_EXIT_UNSUPPORTED=3             # unsupported platform/format/prerequisite
TVR_EXIT_DECLINED=4                # user declined or approval missing
TVR_EXIT_VALIDATION_ROLLED_BACK=5  # validation failed; TVR files reverted
TVR_EXIT_ROLLBACK_INCOMPLETE=6     # rollback incomplete/manual recovery
TVR_EXIT_LOCK_HELD=7               # mutation lock held/concurrent mutation
TVR_EXIT_STATE_INTEGRITY=8         # state/ownership/backup integrity failure
TVR_EXIT_UNKNOWN_LAUNCHER=9        # unknown/disabled launcher profile
TVR_EXIT_TRUST_FAILURE=10          # repository metadata signature/trust

# ---------------------------------------------------------------------------
# Cleanup registry. Throwaway resources (temp roots) register here and are
# removed by the entry point's EXIT trap. Only paths this process created are
# ever registered.
# ---------------------------------------------------------------------------
TVR_CLEANUP_FILES=()

tvr_register_cleanup() {
    TVR_CLEANUP_FILES+=("$1")
}

tvr_run_cleanup() {
    local p
    for p in ${TVR_CLEANUP_FILES[@]+"${TVR_CLEANUP_FILES[@]}"}; do
        rm -rf -- "$p"
    done
}

# ---------------------------------------------------------------------------
# Output discipline (docs/OBSERVABILITY.md §4): stdout for normal results,
# stderr for errors. No helper prints raw environment data.
# ---------------------------------------------------------------------------
tvr_out() {
    printf '%s\n' "$*"
}

tvr_err() {
    printf 'tvr: %s\n' "$*" >&2
}

# tvr_die <exit-code> <message...> — print to stderr and exit with the code.
tvr_die() {
    local code=$1
    shift
    tvr_err "$*"
    exit "$code"
}

# ---------------------------------------------------------------------------
# Throwaway temp root (docs/TESTING.md §3): synthetic files under a newly
# created temporary directory only; never the real $HOME, $PREFIX/etc/ssh,
# .vscode-server, or a live package database.
# ---------------------------------------------------------------------------
tvr_make_temp_root() {
    local base root
    base=${TMPDIR:-}
    if [ -z "$base" ] && [ -n "${PREFIX:-}" ] && [ -d "$PREFIX/tmp" ]; then
        base=$PREFIX/tmp
    fi
    if [ -n "$base" ] && [ -d "$base" ]; then
        root=$(mktemp -d "$base/tvr.XXXXXX" 2>/dev/null) || return 1
    else
        root=$(mktemp -d 2>/dev/null) || return 1
    fi
    chmod 700 -- "$root" 2>/dev/null
    printf '%s\n' "$root"
}

# tvr_have_cmd <name> — availability probe for one external command.
# The argument is always a literal command name from TVR code, never user
# input (docs/AGENTS.md: no user-supplied string is evaluated as a command).
tvr_have_cmd() {
    command -v "$1" >/dev/null 2>&1
}

# tvr_is_int <value> — true when the value is a non-empty decimal integer.
tvr_is_int() {
    case $1 in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

# tvr_have_function <name> — detects handlers provided by optional modules
# without depending on load order (used by the command router and the
# lifecycle module's collectors).
tvr_have_function() {
    case $(type -t -- "$1") in
        function) return 0 ;;
        *) return 1 ;;
    esac
}
