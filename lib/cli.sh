# lib/cli.sh — TVR argument parsing and command routing.
#
# Trusted installed module (docs/STRUCTURE.md §5). The parser classifies
# commands per docs/API_SPEC.md §1 and routes to command handlers. It never
# evaluates any argument as a command, never accepts shell snippets, and
# treats every argument as opaque data.
#
# the implementation stage+1 build: help/version/status are implemented (status is read-only).
# Other contract commands are recognized and reported as not-yet-implemented
# with the implementing phase from
# (2). Later phases add handlers here without changing the parser discipline.

# ---------------------------------------------------------------------------
# Usage text. Implemented commands are listed plainly; planned commands are
# marked with their implementing phase.
# ---------------------------------------------------------------------------
cli_print_usage() {
    cat <<'EOF'
tvr — Termux VS Code Remote compatibility manager

Usage:
  tvr [--help] [--version]
  tvr <command> [options]

Commands:
  version                       Print version and state-schema compatibility. [implemented]
  status [--verbose] [--format text|tsv]
                                Read-only environment summary.            [implemented]
  doctor [--verbose] [--format text|tsv]
                                Read-only checks, never repairs.          [not yet implemented]
  verify [--scope all|runtime|ssh|server]
                                Read-only selected checks.                [not yet implemented]
  install [--dry-run] [--yes]   Orchestrate platform/runtime/SSH setup.   [not yet implemented+]
  runtime status|install|verify
                                glibc runtime management.                 [implemented; install blocked at the signer-fingerprint gate]
  ssh status|configure|verify|test-command|verify-session
                                OpenSSH environment integration.          [implemented]
  server scan|patch|verify|restore
                                Microsoft launcher discovery/patching.    [not yet implemented]
  sync [--dry-run] [--apply] [--yes]
                                One-shot new-commit scan.                 [not yet implemented]
  repair [--dry-run] [--yes]    Plan-first safe repairs.                  [not yet implemented]
  rollback <transaction-id> [--dry-run] [--yes]
                                Conditional transaction rollback.         [not yet implemented]
  lock inspect|recover          Mutation lock inspection/recovery.        [implemented]
  uninstall [--dry-run] [--yes] Remove TVR-owned resources only.          [not yet implemented]

Read-only commands never initialize or write persistent state.
Exit codes: docs/API_SPEC.md §7.
EOF
}

cli_print_version() {
    tvr_out "tvr $TVR_VERSION"
    tvr_out "State schema compatibility: $TVR_STATE_SCHEMA_COMPAT"
    tvr_out "Build: $TVR_BUILD_DESCRIPTION"
}

# ---------------------------------------------------------------------------
# Handlers for implemented commands.
# ---------------------------------------------------------------------------

# version has no options: extra arguments are a usage error (strict per
# docs/TESTING.md §4 "CLI parser" row).
cli_cmd_version() {
    if [ "$#" -gt 0 ]; then
        tvr_err "version takes no arguments"
        return "$TVR_EXIT_USAGE"
    fi
    cli_print_version
    return "$TVR_EXIT_OK"
}

# status lands in the implementation stage. The symbol is dispatched from
# cli_main once lib/platform.sh and lib/diagnostics.sh exist in the build.
cli_cmd_status() {
    if ! tvr_have_function status_cmd; then
        tvr_err "status is not implemented in this build (not yet implemented)"
        return "$TVR_EXIT_USAGE"
    fi
    status_cmd "$@"
}

# lock group (docs/API_SPEC.md §2): inspect is read-only; recover is a
# mutating maintenance operation with its own approval semantics .
cli_cmd_lock() {
    if [ "$#" -eq 0 ]; then
        tvr_err "lock requires a subcommand: inspect | recover"
        return "$TVR_EXIT_USAGE"
    fi
    local sub=$1
    shift
    case $sub in
        inspect)
            [ "$#" -eq 0 ] || tvr_die "$TVR_EXIT_USAGE" "lock inspect takes no options"
            if tvr_have_function lock_cmd_inspect; then
                lock_cmd_inspect
            else
                tvr_err "lock inspect is not available in this build"
                return "$TVR_EXIT_USAGE"
            fi
            ;;
        recover)
            if tvr_have_function lock_cmd_recover; then
                lock_cmd_recover "$@"
            else
                tvr_err "lock recover is not available in this build"
                return "$TVR_EXIT_USAGE"
            fi
            ;;
        *)
            tvr_err "unknown lock subcommand: $sub (expected: inspect | recover)"
            return "$TVR_EXIT_USAGE"
            ;;
    esac
}

# runtime group (docs/API_SPEC.md §3): status read-only; install mutating
# and blocked at the signer-fingerprint gate until release QA pins it
# (the accepted design rule, the accepted design rule); verify lands with the implementation stage.
cli_cmd_runtime() {
    if [ "$#" -eq 0 ]; then
        tvr_err "runtime requires a subcommand: status | install | verify"
        return "$TVR_EXIT_USAGE"
    fi
    local sub=$1
    shift
    case $sub in
        status)
            if tvr_have_function runtime_status_cmd; then
                runtime_status_cmd "$@"
            else
                tvr_err "runtime status is not available in this build"
                return "$TVR_EXIT_USAGE"
            fi
            ;;
        install)
            if tvr_have_function runtime_install_cmd; then
                runtime_install_cmd "$@"
            else
                tvr_err "runtime install is not available in this build"
                return "$TVR_EXIT_USAGE"
            fi
            ;;
        verify)
            if tvr_have_function runtime_verify_cmd; then
                runtime_verify_cmd "$@"
            else
                tvr_err "runtime verify is not available in this build"
                return "$TVR_EXIT_USAGE"
            fi
            ;;
        *)
            tvr_err "unknown runtime subcommand: $sub (expected: status | install | verify)"
            return "$TVR_EXIT_USAGE"
            ;;
    esac
}

# ssh group (docs/API_SPEC.md §5;): status/verify/
# test-command are read-only; configure and verify-session are mutating and
# carry their own approval/session gates.
cli_cmd_server() {
    if [ "$#" -eq 0 ]; then
        tvr_err "server requires a subcommand: scan | verify | patch | restore"
        return "$TVR_EXIT_USAGE"
    fi
    local sub=$1
    shift
    case $sub in
        scan)    server_scan_cmd "$@" ;;
        verify)  server_verify_cmd "$@" ;;
        patch)   server_patch_cmd "$@" ;;
        restore) server_restore_cmd "$@" ;;
        *)
            tvr_err "unknown server subcommand: $sub"
            return "$TVR_EXIT_USAGE"
            ;;
    esac
}

cli_cmd_ssh() {
    if [ "$#" -eq 0 ]; then
        tvr_err "ssh requires a subcommand: status | configure | verify | test-command | verify-session"
        return "$TVR_EXIT_USAGE"
    fi
    local sub=$1
    shift
    case $sub in
        status)         ssh_status_cmd "$@" ;;
        configure)      ssh_configure_cmd "$@" ;;
        verify)         ssh_verify_cmd "$@" ;;
        test-command)   ssh_test_command_cmd "$@" ;;
        verify-session) ssh_verify_session_cmd "$@" ;;
        *)
            tvr_err "unknown ssh subcommand: $sub"
            return "$TVR_EXIT_USAGE"
            ;;
    esac
}

# ---------------------------------------------------------------------------
# Command tree recognition (docs/API_SPEC.md §2). Every contract command is
# recognized; unimplemented ones exit 2 with their planned phase.
# ---------------------------------------------------------------------------
cli_print_not_implemented() {
    tvr_err "command not implemented in this build: $1 (planned: $2; see)"
}

cli_main() {
    if [ "$#" -eq 0 ]; then
        cli_print_usage
        return "$TVR_EXIT_OK"
    fi

    local cmd=$1
    shift

    case $cmd in
        -h|--help)
            [ "$#" -eq 0 ] || tvr_die "$TVR_EXIT_USAGE" "--help takes no arguments"
            cli_print_usage
            return "$TVR_EXIT_OK"
            ;;
        --version)
            [ "$#" -eq 0 ] || tvr_die "$TVR_EXIT_USAGE" "--version takes no arguments"
            cli_print_version
            return "$TVR_EXIT_OK"
            ;;
        version)
            cli_cmd_version "$@"
            ;;
        status)
            cli_cmd_status "$@"
            ;;
        doctor)
            cli_print_not_implemented "$cmd" "P8"
            return "$TVR_EXIT_USAGE"
            ;;
        verify)
            cli_print_not_implemented "$cmd" "P8"
            return "$TVR_EXIT_USAGE"
            ;;
        install)
            cli_print_not_implemented "$cmd" "P3+"
            return "$TVR_EXIT_USAGE"
            ;;
        runtime)
            cli_cmd_runtime "$@"
            ;;
        ssh)
            cli_cmd_ssh "$@"
            ;;
        server)
            cli_cmd_server "$@"
            ;;
        sync)
            cli_print_not_implemented "$cmd" "P8"
            return "$TVR_EXIT_USAGE"
            ;;
        repair)
            cli_print_not_implemented "$cmd" "P8"
            return "$TVR_EXIT_USAGE"
            ;;
        rollback)
            cli_print_not_implemented "$cmd" "P8"
            return "$TVR_EXIT_USAGE"
            ;;
        lock)
            cli_cmd_lock "$@"
            ;;
        uninstall)
            cli_print_not_implemented "$cmd" "P8"
            return "$TVR_EXIT_USAGE"
            ;;
        *)
            tvr_err "unknown command: $cmd"
            cli_print_usage >&2
            return "$TVR_EXIT_USAGE"
            ;;
    esac
}

# tvr_have_function <name> — helper so the router can detect handlers provided
# by optional modules without depending on load order.
tvr_have_function() {
    case $(type -t -- "$1") in
        function) return 0 ;;
        *) return 1 ;;
    esac
}
