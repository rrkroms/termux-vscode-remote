# lib/platform.sh — read-only platform detection and preflight checks.
#
# Trusted installed module (docs/STRUCTURE.md §5). Implements
# P1: Termux confirmation via at least two independent signals (single-signal
# detection is a failure mode), $HOME/$PREFIX validation per
# docs/CONFIGURATION.md §3, architecture and Bash-version reporting, and
# path-level existence discovery only for SSH config and the server root
# (include-graph parsing and daemon invocation belong to P5; launcher
# inspection belongs to P6 —).
#
# Strictly read-only: this module performs no writes outside the caller's
# throwaway check record, no package operations, no daemon interaction, and
# no config reads beyond the path-existence tests below. Deferred checks
# (storage, Android API, package version, root status) are reported
# UNKNOWN/SKIP per
# the implementation stage step 4.

# ---------------------------------------------------------------------------
# Field safety (docs/API_SPEC.md §6): no TAB/CR/LF may reach a record field.
# Android paths cannot legally contain these bytes; if one ever does, the
# value is replaced with "-" and the caller notes it in detail. Treated as an
# assumption, never a crash (AGENTS.md: fail safe on malformed data).
# ---------------------------------------------------------------------------

# tvr_platform_safe_field <value> <out-var>
# Sets <out-var> to <value>, or to "-" when <value> contains TAB, CR or LF.
# Return 0 when the value was kept, 1 when it was replaced.
tvr_platform_safe_field() {
    local value=$1 out=$2
    case $value in
        *$'\t'*|*$'\r'*|*$'\n'*)
            printf -v "$out" '%s' '-'
            return 1
            ;;
        *)
            printf -v "$out" '%s' "$value"
            return 0
            ;;
    esac
}

# ---------------------------------------------------------------------------
# Termux detection. Three independent signals;
# the signal set was verified on the reference target during implementation:
#   termux_version : TERMUX_VERSION is set and non-empty (Termux app env)
#   pkg_marker     : <PREFIX>/bin/pkg exists (Termux package dispatcher)
#   bootstrap_dir  : <PREFIX>/etc/termux directory exists (bootstrap/tools)
# The PREFIX path shape is never used as a signal (docs/CONFIGURATION.md §3
# forbids synthesizing the prefix from an Android app-data path).
# ---------------------------------------------------------------------------

# tvr_platform_termux_signals <prefix> <out-fired-var>
# Sets <out-fired-var> to a comma-separated list of fired signal ids
# (possibly empty). Pure builtins; read-only.
tvr_platform_termux_signals() {
    local prefix=$1 result=''
    if [ -n "${TERMUX_VERSION:-}" ]; then
        result='termux_version'
    fi
    if [ -n "$prefix" ]; then
        if [ -e "$prefix/bin/pkg" ]; then
            result="${result:+$result,}pkg_marker"
        fi
        if [ -d "$prefix/etc/termux" ]; then
            result="${result:+$result,}bootstrap_dir"
        fi
    fi
    printf -v "$2" '%s' "$result"
}

# tvr_platform_count_signals <fired-list> — 0..3, pure builtins.
tvr_platform_count_signals() {
    local fired=$1 count=0
    if [ -n "$fired" ]; then
        count=1
        case $fired in
            *,*)
                count=2
                case $fired in
                    *,*,*) count=3 ;;
                esac
                ;;
        esac
    fi
    printf '%s' "$count"
}

# ---------------------------------------------------------------------------
# Classification helpers (kept as separate functions so tests can call them
# directly with fixture input; docs/TESTING.md §4 "Platform detection" row).
# ---------------------------------------------------------------------------

# tvr_platform_arch_classify <machine> — prints pass|warn|fail.
# PASS: aarch64 (initial target, docs/PROJECT_SPEC.md V1 matrix).
# WARN: known 64-bit or 32-bit Termux-possible architectures that are
#       detected but unsupported-until-tested on this TVR build.
# FAIL: empty input or anything unrecognizable.
tvr_platform_arch_classify() {
    local machine=${1:-}
    case $machine in
        aarch64)
            printf 'pass\n'
            ;;
        x86_64|riscv64|arm64|armv8l|armv7l|armv6l|i686|i386)
            printf 'warn\n'
            ;;
        *)
            printf 'fail\n'
            ;;
    esac
    return 0
}

# tvr_platform_probe_utility <name> — prints ok|missing; rc 0 when present.
# Existence-only (command -v); never invokes the command.
tvr_platform_probe_utility() {
    if tvr_have_cmd "$1"; then
        printf 'ok\n'
        return 0
    fi
    printf 'missing\n'
    return 1
}

# tvr_platform_root_classify <uid> — prints pass|warn|unknown.
# Conservative root detection ():
# uid 0 is unexpected for the target profile (normal Termux user) and is
# reported WARN; any other numeric uid is PASS; an unusable value is
# UNKNOWN. No privilege escalation is ever attempted (docs/SECURITY.md §9).
tvr_platform_root_classify() {
    local uid=${1:-}
    case $uid in
        0)
            printf 'warn\n'
            ;;
        ''|*[!0-9]*)
            printf 'unknown\n'
            ;;
        *)
            printf 'pass\n'
            ;;
    esac
    return 0
}

# tvr_platform_bash_ok — rc 0 when BASH_VERSION >= 5.1 (docs/DECISIONS.md
# the accepted design rule). Pure builtins; empty/invalid versions fail closed.
tvr_platform_bash_ok() {
    local major=${BASH_VERSION:-} minor
    major=${major%%.*}
    minor=${BASH_VERSION:-#*}
    minor=${minor#*.}
    minor=${minor%%.*}
    case $major in
        ''|*[!0-9]*) return 1 ;;
    esac
    case $minor in
        ''|*[!0-9]*) return 1 ;;
    esac
    if [ "$major" -gt 5 ]; then
        return 0
    fi
    if [ "$major" -eq 5 ] && [ "$minor" -ge 1 ]; then
        return 0
    fi
    return 1
}

# tvr_platform_validate_dir <path-value> <label> <out-evidence-var>
# Read-only validity classification per docs/CONFIGURATION.md §3: non-empty,
# absolute, existing directory, writable (test -w is a stat-based probe; no
# write is performed). Sets <out-evidence-var> to "<label>=<verdict>" with
# verdict in: unset|relative|missing|not-a-directory|not-writable|ok.
# Returns 0 only for the ok verdict.
tvr_platform_validate_dir() {
    local path=$1 label=$2 outvar=$3 verdict
    if [ -z "$path" ]; then
        verdict='unset'
    elif [ "${path#/}" = "$path" ]; then
        verdict='relative'
    elif [ ! -e "$path" ]; then
        verdict='missing'
    elif [ ! -d "$path" ]; then
        verdict='not-a-directory'
    elif [ ! -w "$path" ]; then
        verdict='not-writable'
    else
        verdict='ok'
    fi
    printf -v "$outvar" '%s=%s' "$label" "$verdict"
    [ "$verdict" = 'ok' ]
}

# ---------------------------------------------------------------------------
# Row emission. One helper so record-write failures are captured uniformly:
# tvr_platform_collect returns non-zero only on internal failure (a failing
# record write), never because a check verdict is FAIL.
# ---------------------------------------------------------------------------

tvr_platform_emit() {
    # <record> <check_id> <status> <summary> <detail> <evidence> <remediation> <owner>
    local record=$1
    shift
    tvr_diag_add "$record" "$@"
}

# ---------------------------------------------------------------------------
# tvr_platform_collect <record-file>
#
# Emits the platform check rows in a stable order via tvr_diag_add:
#   platform.termux.detected, platform.home.valid, platform.prefix.valid,
#   platform.arch.supported, platform.bash.version,
#   platform.ssh.config.present, platform.server.root.present,
#   platform.root.status, platform.storage.available, platform.android.api,
#   platform.termux.version
#
# Returns 0 when collection completed (whatever the verdicts); 2 on bad
# arguments/unusable record; 1 if any record write failed.
# ---------------------------------------------------------------------------
tvr_platform_collect() {
    if [ "$#" -ne 1 ]; then
        return 2
    fi
    local record=$1
    if [ ! -f "$record" ]; then
        return 2
    fi
    local failed=0
    local row_status row_summary row_detail row_evidence row_remediation
    local prefix=${PREFIX:-} home=${HOME:-}

    # --- platform.termux.detected ------------------------------------------
    local fired_list signal_count
    tvr_platform_termux_signals "$prefix" fired_list
    signal_count=$(tvr_platform_count_signals "$fired_list")
    row_evidence="signals_fired=$signal_count"
    if [ -z "$prefix" ]; then
        row_detail='signals tested: TERMUX_VERSION non-empty, PREFIX/bin/pkg exists, PREFIX/etc/termux directory exists; PREFIX is unset or empty so the path-based signals could not be evaluated'
    else
        row_detail="signals tested: TERMUX_VERSION non-empty, PREFIX/bin/pkg exists, PREFIX/etc/termux directory exists; fired: ${fired_list:-none}"
    fi
    if [ "$signal_count" -ge 2 ]; then
        row_status='PASS'
        row_summary='native Termux environment confirmed by independent signals'
        row_remediation='-'
    else
        row_status='FAIL'
        row_summary='native Termux not confirmed (fewer than two independent signals)'
        row_remediation='run TVR inside a native Termux session (no Proot, chroot or container); if inside Termux, check that TERMUX_VERSION is set and the Termux bootstrap under PREFIX is intact'
    fi
    tvr_platform_emit "$record" platform.termux.detected \
        "$row_status" "$row_summary" "$row_detail" "$row_evidence" \
        "$row_remediation" Termux || failed=1

    # --- platform.home.valid -------------------------------------------------
    local home_evidence home_ok
    tvr_platform_validate_dir "$home" home home_evidence
    home_ok=$?
    if tvr_platform_safe_field "$home" home; then
        row_detail="$home (validated: non-empty, absolute, existing directory, writable per test -w)"
    else
        row_detail='HOME contained control characters; value replaced with "-" (treated as assumption)'
    fi
    row_evidence="$home_evidence"
    if [ "$home_ok" -eq 0 ]; then
        row_status='PASS'
        row_summary='HOME is a valid absolute directory'
        row_remediation='-'
    else
        row_status='FAIL'
        row_summary='HOME is unset, relative, missing, not a directory, or not writable'
        row_remediation='ensure HOME points to an existing, writable absolute directory in the active Termux session (docs/CONFIGURATION.md §3)'
    fi
    tvr_platform_emit "$record" platform.home.valid \
        "$row_status" "$row_summary" "$row_detail" "$row_evidence" \
        "$row_remediation" TVR || failed=1

    # --- platform.prefix.valid ------------------------------------------------
    local prefix_evidence prefix_ok
    tvr_platform_validate_dir "$prefix" prefix prefix_evidence
    prefix_ok=$?
    if tvr_platform_safe_field "$prefix" prefix; then
        row_detail="$prefix (validated: non-empty, absolute, existing directory, writable per test -w; never synthesized from an app-data path)"
    else
        row_detail='PREFIX contained control characters; value replaced with "-" (treated as assumption)'
    fi
    row_evidence="$prefix_evidence"
    if [ "$prefix_ok" -eq 0 ]; then
        row_status='PASS'
        row_summary='PREFIX is a valid absolute directory'
        row_remediation='-'
    else
        row_status='FAIL'
        row_summary='PREFIX is unset, relative, missing, not a directory, or not writable'
        row_remediation='run TVR inside the active Termux session so PREFIX resolves from the environment; never synthesize the prefix (docs/CONFIGURATION.md §3)'
    fi
    tvr_platform_emit "$record" platform.prefix.valid \
        "$row_status" "$row_summary" "$row_detail" "$row_evidence" \
        "$row_remediation" TVR || failed=1

    # --- platform.arch.supported ---------------------------------------------
    local machine arch_class
    machine=$(uname -m 2>/dev/null)
    if [ -n "$machine" ] && arch_class=$(tvr_platform_arch_classify "$machine"); then
        case $arch_class in
            pass)
                row_status='PASS'
                row_summary='architecture is the initial TVR target'
                row_detail='aarch64 is the initial implementation target (docs/PROJECT_SPEC.md V1 matrix)'
                row_remediation='-'
                ;;
            warn)
                row_status='WARN'
                row_summary='architecture detected but unsupported-until-tested'
                row_detail='this architecture is known to Termux but has no tested TVR profile on this build'
                row_remediation='architecture is untested; complete a per-architecture runtime/launcher test record before relying on it (docs/PROJECT_SPEC.md V1 matrix,)'
                ;;
            *)
                row_status='FAIL'
                row_summary='architecture unrecognized'
                row_detail='uname -m returned a value with no known Termux/TVR classification'
                row_remediation='unsupported architecture for this TVR build; see docs/PROJECT_SPEC.md V1 matrix'
                ;;
        esac
        if tvr_platform_safe_field "$machine" machine; then
            row_evidence="uname -m=$machine"
        else
            row_evidence='uname -m=-'
            row_detail='uname -m output contained control characters; value replaced with "-" (treated as assumption)'
        fi
    else
        row_status='FAIL'
        row_summary='architecture unavailable'
        row_detail='uname -m failed, is missing, or returned nothing'
        row_evidence='-'
        row_remediation='verify the Termux coreutils environment; architecture evidence is required before any runtime work'
    fi
    tvr_platform_emit "$record" platform.arch.supported \
        "$row_status" "$row_summary" "$row_detail" "$row_evidence" \
        "$row_remediation" TVR || failed=1

    # --- platform.bash.version -------------------------------------------------
    if tvr_platform_bash_ok; then
        row_status='PASS'
        row_summary='Bash meets the v1 baseline (>= 5.1)'
        row_detail='Bash >= 5.1 is the TVR v1 baseline (docs/DECISIONS.md the accepted design rule)'
        row_remediation='-'
    else
        row_status='FAIL'
        row_summary='Bash is missing or older than the v1 baseline (5.1)'
        row_detail='BASH_VERSION is empty or below 5.1 (docs/DECISIONS.md the accepted design rule)'
        row_remediation='upgrade the Bash package to >= 5.1 before using TVR'
    fi
    if [ -n "${BASH_VERSION:-}" ] && tvr_platform_safe_field "$BASH_VERSION" row_evidence; then
        :
    else
        row_evidence='-'
    fi
    tvr_platform_emit "$record" platform.bash.version \
        "$row_status" "$row_summary" "$row_detail" "$row_evidence" \
        "$row_remediation" TVR || failed=1

    # --- platform.ssh.config.present (path-level only; P5 parses content) ------
    if [ "$prefix_ok" -ne 0 ]; then
        row_status='UNKNOWN'
        row_summary='SSH config paths not evaluable (PREFIX invalid)'
        row_detail='PREFIX did not validate, so the SSH config path checks were not performed'
        row_evidence='-'
        row_remediation='resolve the PREFIX environment first (docs/CONFIGURATION.md §3)'
    else
        local ssh_main=0 ssh_dropin=0
        [ -e "$prefix/etc/ssh/sshd_config" ] && ssh_main=1
        [ -d "$prefix/etc/ssh/sshd_config.d" ] && ssh_dropin=1
        row_evidence="sshd_config=$([ "$ssh_main" -eq 1 ] && printf present || printf absent) sshd_config.d=$([ "$ssh_dropin" -eq 1 ] && printf present || printf absent)"
        row_detail="checked path existence only: $prefix/etc/ssh/sshd_config and $prefix/etc/ssh/sshd_config.d/ (no include-graph parsing, no sshd invocation in this phase)"
        if [ "$ssh_main" -eq 1 ] && [ "$ssh_dropin" -eq 1 ]; then
            row_status='PASS'
            row_summary='SSH main config and drop-in directory paths exist'
            row_remediation='-'
        else
            row_status='WARN'
            row_summary='SSH config paths absent or partially present (normal pre-setup)'
            row_detail="checked path existence only: $prefix/etc/ssh/sshd_config and $prefix/etc/ssh/sshd_config.d/ (no include-graph parsing, no sshd invocation in this phase)"
            row_remediation='normal before SSH setup; the SSH manager (P5) will validate the include chain and manage a dedicated drop-in (docs/CONFIGURATION.md §5)'
        fi
    fi
    tvr_platform_emit "$record" platform.ssh.config.present \
        "$row_status" "$row_summary" "$row_detail" "$row_evidence" \
        "$row_remediation" OpenSSH || failed=1

    # --- platform.server.root.present (path-level only; P6 inspects content) ---
    if [ "$home_ok" -ne 0 ]; then
        row_status='UNKNOWN'
        row_summary='server root not evaluable (HOME invalid)'
        row_detail='HOME did not validate, so the server-root path check was not performed'
        row_evidence='-'
        row_remediation='resolve the HOME environment first (docs/CONFIGURATION.md §3)'
    else
        local server_root="$home/.vscode-server" child_count=0 child_entry
        if [ -d "$server_root" ]; then
            for child_entry in "$server_root"/* "$server_root"/.[!.]* "$server_root"/..?*; do
                [ -d "$child_entry" ] || continue
                child_count=$((child_count + 1))
            done
            row_status='PASS'
            row_summary='server root directory exists'
            row_detail="$server_root (path-level existence and direct child-directory count only; no launcher inspection in this phase)"
            row_evidence="child_dirs=$child_count"
            row_remediation='-'
        else
            row_status='WARN'
            row_summary='server root absent (normal before the first Remote-SSH connection)'
            row_detail="$server_root does not exist yet; Microsoft Remote-SSH creates it on first connection"
            row_evidence='root=absent'
            row_remediation='connect once from the desktop client via official Remote-SSH (Microsoft downloads its server), then re-run "tvr status"'
        fi
    fi
    tvr_platform_emit "$record" platform.server.root.present \
        "$row_status" "$row_summary" "$row_detail" "$row_evidence" \
        "$row_remediation" Microsoft || failed=1

    # --- platform.root.status (conservative; the implementation stage step 4) -------------------
    if uid_value=$(id -u 2>/dev/null) && [ -n "$uid_value" ]; then
        root_class=$(tvr_platform_root_classify "$uid_value")
        case $root_class in
            pass)
                row_status='PASS'
                row_summary='running as the normal (non-root) Termux user'
                row_detail='uid is non-zero; TVR operates as the normal Termux user and never attempts privilege escalation'
                row_remediation='-'
                ;;
            warn)
                row_status='WARN'
                row_summary='running as root (uid 0), which is unexpected for the target profile'
                row_detail='the TVR target profile is the normal non-root Termux user; root operation is untested and unsupported for v1'
                row_remediation='run TVR as the normal Termux user; TVR never uses su/tsu/sudo (docs/SECURITY.md §9)'
                ;;
            *)
                row_status='UNKNOWN'
                row_summary='root status undetermined'
                row_detail='id -u returned an unusable value'
                row_remediation='verify the coreutils environment; root status is recorded conservatively, never escalated'
                ;;
        esac
        if tvr_platform_safe_field "$uid_value" uid_value; then
            row_evidence="id -u=$uid_value"
        else
            row_evidence='id -u=-'
        fi
    else
        row_status='UNKNOWN'
        row_summary='root status undetermined'
        row_detail='id is missing or id -u failed'
        row_evidence='-'
        row_remediation='verify the coreutils environment; root status is recorded conservatively, never escalated'
    fi
    tvr_platform_emit "$record" platform.root.status \
        "$row_status" "$row_summary" "$row_detail" "$row_evidence" \
        "$row_remediation" Android || failed=1

    # --- deferred checks ---------------------------
    tvr_platform_emit "$record" platform.storage.available \
        UNKNOWN \
        'available storage not evaluated in this phase' \
        'available-storage reporting is deferred; utilities such as df or stat -f need a documented TESTING.md §2 amendment before adoption' \
        '-' \
        'no action; storage checks arrive only with a documented TESTING.md §2 amendment' \
        TVR || failed=1

    tvr_platform_emit "$record" platform.android.api \
        UNKNOWN \
        'Android API/release not evaluated in this phase' \
        'Android API/release reporting is deferred; getprop or a comparable source needs a documented TESTING.md §2 amendment before adoption' \
        '-' \
        'no action; Android API checks arrive only with a documented TESTING.md §2 amendment' \
        Android || failed=1

    tvr_platform_emit "$record" platform.termux.version \
        SKIP \
        'Termux package version reporting deferred' \
        'TERMUX_VERSION already served as a platform.termux.detected signal; a full package-metadata source needs a documented TESTING.md §2 amendment before adoption' \
        '-' \
        'no action; package-version reporting arrives only with a documented TESTING.md §2 amendment' \
        Termux || failed=1

    return "$failed"
}
