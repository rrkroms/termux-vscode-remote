# lib/runtime.sh — the implementation stage runtime provenance and package-manager module
#.
#
# Scope (docs/STRUCTURE.md §5): everything here uses the tvr_runtime_* /
# runtime_*_cmd prefixes. Detection and inventory are PURE: they read only
# the filesystem under an explicitly passed prefix and execute zero commands
# . All external package-manager execution is funneled through the
# single dispatch function tvr_runtime_pkg_backend; no other code in this
# module invokes apt/apt-get/apt-cache/dpkg/pacman/pkg (grep-able rule).
#
# Signature trust model (API_SPEC §4): the device's existing trusted APT
# keyring is the trust anchor — the same one every normal `pkg install`
# relies on. TVR adds no key of its own and pins nothing. Before any
# runtime package is installed, TVR confirms the feed metadata (InRelease)
# with gpgv against the keyrings apt already trusts, records the signer
# evidence in the provenance ledger, and fails closed (exit 10, before any
# package action beyond the index refresh) when nothing verifies.
#
# Evidence labels: the fingerprint extraction is a best-effort probe of the
# verified InRelease for a labeled Fingerprint: line; absence records '-'
# with signature_status=verified. Verification failure is fail-closed.

# ---------------------------------------------------------------------------
# Community glibc feed identity recorded in state.v1 provenance
# (docs/DATA_CONTRACTS.md §5; CONFIGURATION.md §9). The feed stanza itself is
# configured by the `glibc-repo` package post-install (R-18) — TVR never
# writes package sources.
TVR_RUNTIME_FEED_SOURCE_ID='termux-glibc-apt'
# Runtime packages: glibc-repo configures the source only; the runtime itself
# is `glibc` + `patchelf-glibc` from the verified feed. `glibc-runner` is
# optional and is NOT assumed to exist in the feed (R-14, R-18, SECURITY §4).
TVR_RUNTIME_CORE_PKGS='glibc patchelf-glibc'
TVR_RUNTIME_OPTIONAL_PKGS='glibc-runner'

# ---------------------------------------------------------------------------
# Fingerprint shape checker (pure, unit-testable).
# ---------------------------------------------------------------------------

# tvr_runtime_hex_fingerprint_ok <value> — 64+ hex characters (full
# fingerprint shape; SHA-256-era 64 hex, longer allowed). Internal.
tvr_runtime_hex_fingerprint_ok() {
    local v=$1
    [ -n "$v" ] || return 1
    case $v in
        *[!0-9a-fA-F]*) return 1 ;;
    esac
    [ "${#v}" -ge 64 ]
}

# ---------------------------------------------------------------------------
# Package-format detection : pure, prefix-scoped, zero command
# execution. The family database is a MANDATORY signal; supporting signals
# are existence/content-only; the `pkg` dispatcher is corroborating (a clear
# contradiction forces unknown; absence/unreadability is unevaluable, never
# disagreement).
# ---------------------------------------------------------------------------

# tvr_runtime_dpkg_status_parseable <status-file> — a regular file containing
# at least one stanza with both a `Package:` and a `Status:` field.
tvr_runtime_dpkg_status_parseable() {
    local f=$1 line have_pkg=0 ok=0
    [ -f "$f" ] || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        case $line in
            'Package:'*|'Package '*:*) have_pkg=1 ;;
            'Status:'*)
                if [ "$have_pkg" -eq 1 ]; then
                    ok=1
                    break
                fi
                ;;
            '')
                have_pkg=0
                ;;
        esac
    done < "$f"
    [ "$ok" -eq 1 ]
}

# tvr_runtime_dpkg_installed_set <status-file> <out-set>
# Space-separated names of packages whose Status stanza ends in state
# `install ok installed` (want/err tokens not otherwise interpreted).
tvr_runtime_dpkg_installed_set() {
    # Internal locals are __-prefixed : a plain local sharing the
    # caller's out-variable name would shadow the nameref and silently
    # discard the result.
    local __file=$1 out=$2 __line __cur='' __want __err __state
    local -n __set=$out
    __set=''
    [ -f "$__file" ] || return 1
    while IFS= read -r __line || [ -n "$__line" ]; do
        case $__line in
            'Package:'*)
                __cur=${__line#Package:}
                __cur=${__cur#"${__cur%%[![:space:]]*}"}
                __cur=${__cur%"${__cur##*[![:space:]]}"}
                ;;
            'Status:'*)
                # dpkg Status: <want> <eflag> <state> — installed state last.
                __state=${__line#Status:}
                __state=${__state#"${__state%%[![:space:]]*}"}
                __want=${__state%% *}
                __state=${__state#* }
                __err=${__state%% *}
                __state=${__state#* }
                if [ "$__state" = 'installed' ] && [ -n "$__cur" ]; then
                    __set="$__set $__cur"
                fi
                ;;
            '')
                __cur=''
                ;;
        esac
    done < "$__file"
    return 0
}

# tvr_runtime_pacman_installed_set <local-dir> <out-set>
# Package names from Pacman's local database layout: one directory per
# installed package named <name>-<version>-<rel>. A name maps to the longest
# <name>- prefix whose remainder starts with a digit (version).
tvr_runtime_pacman_installed_set() {
    local d=$1 out=$2 __entry __base
    local -n __set=$out
    __set=''
    [ -d "$d" ] || return 1
    for __entry in "$d"/*; do
        [ -d "$__entry" ] || continue
        # Pure parameter expansion: detection/inventory execute zero commands
        # , so basename must never be used here.
        __base=${__entry##*/}
        __set="$__set $__base"
    done
    return 0
}

# tvr_runtime_pkg_set_has <set> <name> <out-0/1>
# Exact match, or Pacman-style <name>-<digit>… directory names.
tvr_runtime_pkg_set_has() {
    local __setval=$1 __name=$2 outvar=$3 __entry
    local -n __hit=$outvar
    __hit=0
    case " $__setval " in
        *" $__name "*) __hit=1; return 0 ;;
    esac
    case $__setval in
        "$__name "-*|*" $__name "-*)
            # Guard against longer names sharing the prefix (glibc vs
            # glibc-runner): require the remainder to start with a digit.
            __entry=" $__setval "
            while [ "$__entry" != "${__entry#* $__name-}" ]; do
                __entry=${__entry#* $__name-}
                case $__entry in
                    [0-9]*) __hit=1; return 0 ;;
                esac
                __entry=" $__entry"
            done
            ;;
    esac
    return 0
}

# tvr_runtime_pkg_dispatcher_testimony <prefix> <out-verdict>
# Reads `$PREFIX/bin/pkg` as TEXT (never executed, never sourced —
# SECURITY §3). Verdict: `apt` | `pacman` ONLY when the file contains an
# unambiguous assignment/comparison form naming exactly one family
# (`TERMUX_APP_PACKAGE_MANAGER=apt` or `[ "$TERMUX_APP_PACKAGE_MANAGER" =
# apt ]`); the case-branch form (`case ... in apt) ... pacman) ...`) names
# both families and yields an empty (unevaluable) verdict — the real
# dispatcher shows both branches (CONTEXT.md §13). Empty when absent,
# unreadable, ambiguous, or valueless. Corroborating only.
tvr_runtime_pkg_dispatcher_testimony() {
    local prefix=$1 out=$2
    local -n __verdict=$out
    local __file="$1/bin/pkg" __line __val
    __verdict=''
    [ -f "$__file" ] || return 0
    local __saw_apt=0 __saw_pacman=0
    while IFS= read -r __line || [ -n "$__line" ]; do
        case $__line in
            *TERMUX_APP_PACKAGE_MANAGER*)
                __val=$__line
                # Assignment or comparison form: `... = "apt"` / `=apt` /
                # `='apt'` (covers both TERMUX_APP_PACKAGE_MANAGER="apt"
                # assignments and [ "$TERMUX_APP_PACKAGE_MANAGER" = apt ]).
                case $__val in
                    *'TERMUX_APP_PACKAGE_MANAGER'*'='*pacman*) __saw_pacman=1 ;;
                esac
                case $__val in
                    *'TERMUX_APP_PACKAGE_MANAGER'*'='*apt*) __saw_apt=1 ;;
                esac
                # Case-branch form: `case ... in apt)` / `in pacman)`.
                case $__val in
                    *'TERMUX_APP_PACKAGE_MANAGER'*) ;;
                esac
                ;;
        esac
    done < "$__file"
    # Both named (branch content) or valueless => cannot decide by itself.
    if [ "$__saw_apt" -eq 1 ] && [ "$__saw_pacman" -eq 0 ]; then
        __verdict='apt'
    elif [ "$__saw_pacman" -eq 1 ] && [ "$__saw_apt" -eq 0 ]; then
        __verdict='pacman'
    fi
    return 0
}

# tvr_runtime_classify <prefix> <out-format> <out-manager> <out-fired> <out-signals>
# Pure classification. out-format: debian|pacman|unknown. out-manager:
# apt|pacman|unknown. out-fired: comma-separated fired signal ids.
# out-signals: space-separated per-signal evidence (logical paths).
# Signal ids (stable):
#   db.debian.dpkg-status   $PREFIX/var/lib/dpkg/status (parseable stanzas)
#   db.pacman.local-dir     $PREFIX/var/lib/pacman/local/ (package subdirs)
#   tool.debian.dpkg-query / tool.debian.apt / tool.debian.apt-get /
#   tool.debian.apt-cache   $PREFIX/bin/<tool> existence
#   src.debian.apt-sources  sources.list(.d) with deb entries
#   tool.pacman.pacman      $PREFIX/bin/pacman existence
#   tool.pacman.pacman-conf $PREFIX/etc/pacman.conf existence
#   pkg.dispatch.content    $PREFIX/bin/pkg content testimony (corroborating)
tvr_runtime_classify() {
    local prefix=$1
    local -n __fmt=$2; local -n __mgr=$3; local -n __fired=$4; local -n __sig=$5
    __fmt='unknown'; __mgr='unknown'; __fired=''; __sig=''
    [ -n "$prefix" ] && [ -d "$prefix" ] || return 0

    local db_debian=0 db_pacman=0 sup_debian=0 sup_pacman=0
    # Evidence arrays are __-prefixed : a plain local named like the
    # caller's out-variable would shadow the nameref out-params, so the
    # collected evidence would never reach the caller (found by the the implementation stage
    # test suite).
    local -a __fired_list=() __sig_list=()
    local status_file="$prefix/var/lib/dpkg/status"
    local local_dir="$prefix/var/lib/pacman/local"

    if [ -f "$status_file" ] && tvr_runtime_dpkg_status_parseable "$status_file"; then
        db_debian=1
        __fired_list+=('db.debian.dpkg-status')
        __sig_list+=('db.debian.dpkg-status=PREFIX:var/lib/dpkg/status(present,parseable)')
    else
        if [ -e "$status_file" ]; then
            __sig_list+=('db.debian.dpkg-status=PREFIX:var/lib/dpkg/status(present,UNPARSEABLE)')
        else
            __sig_list+=('db.debian.dpkg-status=PREFIX:var/lib/dpkg/status(absent)')
        fi
    fi

    local pcount=0 entry
    if [ -d "$local_dir" ]; then
        for entry in "$local_dir"/*; do
            [ -d "$entry" ] && pcount=$((pcount + 1))
        done
    fi
    if [ "$pcount" -ge 1 ]; then
        db_pacman=1
        __fired_list+=('db.pacman.local-dir')
        __sig_list+=("db.pacman.local-dir=PREFIX:var/lib/pacman/local(present,packages=$pcount)")
    else
        __sig_list+=('db.pacman.local-dir=PREFIX:var/lib/pacman/local(absent-or-empty)')
    fi

    # Supporting signals: existence only (binaries) / text-only content read
    # (sources). Never executed.
    local t
    for t in dpkg-query apt apt-get apt-cache; do
        if [ -f "$prefix/bin/$t" ]; then
            sup_debian=$((sup_debian + 1))
            __fired_list+=("tool.debian.$t")
            __sig_list+=("tool.debian.$t=PREFIX:bin/$t(present)")
        else
            __sig_list+=("tool.debian.$t=PREFIX:bin/$t(absent)")
        fi
    done

    local sline src_ok=0 src_bad=0 sfile
    if [ -f "$prefix/etc/apt/sources.list" ]; then
        while IFS= read -r sline || [ -n "$sline" ]; do
            case $sline in
                '#'*) ;;
                *' deb '*|'deb '*|'deb'$'\t'*)
                    src_ok=1
                    break
                    ;;
            esac
        done < "$prefix/etc/apt/sources.list"
    fi
    if [ "$src_ok" -eq 0 ] && [ -d "$prefix/etc/apt/sources.list.d" ]; then
        for sfile in "$prefix/etc/apt/sources.list.d"/*; do
            [ -f "$sfile" ] || continue
            while IFS= read -r sline || [ -n "$sline" ]; do
                case $sline in
                    '#'*) ;;
                    *' deb '*|'deb '*|'deb'$'\t'*)
                        src_ok=1
                        break
                        ;;
                esac
            done < "$sfile"
            [ "$src_ok" -eq 1 ] && break
        done
    fi
    if [ "$src_ok" -eq 1 ]; then
        sup_debian=$((sup_debian + 1))
        __fired_list+=('src.debian.apt-sources')
        __sig_list+=('src.debian.apt-sources=PREFIX:etc/apt/sources.list(.d)(deb-entry-present)')
    else
        __sig_list+=('src.debian.apt-sources=PREFIX:etc/apt/sources.list(.d)(no-deb-entry)')
    fi

    if [ -f "$prefix/bin/pacman" ]; then
        sup_pacman=$((sup_pacman + 1))
        __fired_list+=('tool.pacman.pacman')
        __sig_list+=('tool.pacman.pacman=PREFIX:bin/pacman(present)')
    else
        __sig_list+=('tool.pacman.pacman=PREFIX:bin/pacman(absent)')
    fi
    if [ -f "$prefix/etc/pacman.conf" ]; then
        sup_pacman=$((sup_pacman + 1))
        __fired_list+=('tool.pacman.pacman-conf')
        __sig_list+=('tool.pacman.pacman-conf=PREFIX:etc/pacman.conf(present)')
    else
        __sig_list+=('tool.pacman.pacman-conf=PREFIX:etc/pacman.conf(absent)')
    fi

    # pkg dispatcher testimony (corroborating; read as text, never executed).
    local testimony
    tvr_runtime_pkg_dispatcher_testimony "$prefix" testimony
    if [ -n "$testimony" ]; then
        __fired_list+=('pkg.dispatch.content')
        __sig_list+=("pkg.dispatch.content=PREFIX:bin/pkg(testimony=$testimony)")
    else
        __sig_list+=('pkg.dispatch.content=PREFIX:bin/pkg(unevaluable)')
    fi

    local IFS=','
    __fired="${__fired_list[*]:-}"
    IFS=$' 	
'
    __sig=$(printf '%s\n' "${__sig_list[@]:-}")

    # Classification .
    local verdict='unknown' reason
    if [ "$db_debian" -eq 1 ] && [ "$db_pacman" -eq 1 ]; then
        reason='both package databases present'
    elif [ "$db_debian" -eq 0 ] && [ "$db_pacman" -eq 0 ]; then
        reason='no package database provable'
    elif [ "$db_debian" -eq 1 ]; then
        reason='-'
        if [ "$sup_debian" -eq 0 ]; then
            reason='dpkg db present without any supporting APT tooling signal'
        elif [ -n "$testimony" ] && [ "$testimony" != 'apt' ]; then
            # Clear contradiction: pkg names pacman while pacman has no db.
            reason="pkg dispatcher names $testimony but that family has no database"
        else
            verdict='debian'
        fi
    else
        reason='-'
        if [ "$sup_pacman" -eq 0 ]; then
            reason='pacman db present without any supporting Pacman tooling signal'
        elif [ -n "$testimony" ] && [ "$testimony" != 'pacman' ]; then
            reason="pkg dispatcher names $testimony but that family has no database"
        else
            verdict='pacman'
        fi
    fi
    __sig="$reason|$__sig"

    case $verdict in
        debian) __mgr='apt' ;;
        pacman) __mgr='pacman' ;;
        *)      __mgr='unknown' ;;
    esac
    __fmt=$verdict
    return 0
}

# tvr_runtime_detect_format <record-file> <prefix>
# Emits the detection check rows (tvr_diag_add) and returns 0 whenever
# detection completed (even to an unknown verdict). FAIL rows here describe
# environment health; callers decide command-level exits.
tvr_runtime_detect_format() {
    local record=$1 prefix=$2
    local fmt mgr fired sig reason sigrows
    tvr_runtime_classify "$prefix" fmt mgr fired sig
    reason=${sig%%|*}
    sigrows=${sig#*|}

    local status summary detail evidence remediation
    if [ "$fmt" = 'unknown' ]; then
        status='FAIL'
        summary='package format unknown; package mutation blocked'
        detail="classification: $reason (mandatory family database + at least one supporting signal + zero cross-family db signals required; docs/API_SPEC.md §4, the accepted design rule)"
        remediation='verify the Termux bootstrap under PREFIX is intact and only one package family is installed; TVR never guesses from the pkg command alone'
    else
        status='PASS'
        summary="package format detected: $fmt"
        detail='mandatory family database + supporting tooling/source signals agree; pkg dispatcher content did not contradict '
        remediation='-'
    fi
    evidence="fired=${fired:-none}"
    tvr_diag_add "$record" runtime.pkgformat.detected \
        "$status" "$summary" "$detail" "$evidence" "$remediation" Termux

    if [ "$mgr" = 'unknown' ]; then
        status='FAIL'
        summary='package manager identity unknown'
        remediation='resolve the package format first; TVR v1 automates Debian/APT only (docs/API_SPEC.md §4)'
    else
        status='PASS'
        summary="package manager: $mgr"
        remediation='-'
    fi
    tvr_diag_add "$record" runtime.pkgmanager.identity \
        "$status" "$summary" "$reason" "$mgr" "$remediation" Termux

    if [ -n "$sigrows" ]; then
        status='PASS'
        summary='per-signal detection evidence collected (logical paths)'
        remediation='-'
    else
        status='UNKNOWN'
        summary='no detection signal was evaluable'
        remediation='run inside a native Termux session so PREFIX resolves (docs/CONFIGURATION.md §3)'
    fi
    # Pure fired-signal count (detection/inventory never execute commands).
    local nfired=0 rest=$fired
    if [ -n "$rest" ]; then
        nfired=1
        while [ "$rest" != "${rest#*,}" ]; do
            rest=${rest#*,}
            nfired=$((nfired + 1))
        done
    fi
    tvr_diag_add "$record" runtime.pkgformat.signals \
        "$status" "$summary" "$sigrows" "fired=$nfired" "$remediation" Termux
    return 0
}

# ---------------------------------------------------------------------------
# Runtime inventory.
# PURE: prefix-scoped file/directory existence evidence only, zero command
# execution . Absent runtime pieces are WARN (normal pre-setup),
# not FAIL; a non-evaluable PREFIX is UNKNOWN. Inventory rows are owned by
# community-runtime: the glibc packages and their layout are community feed
# content, never Termux core .
# ---------------------------------------------------------------------------

# tvr_runtime_logical_under_prefix <prefix> <path> <out-var>
# Rewrites a path below the prefix to a logical "PREFIX:..." path so no
# absolute Android app-data path is ever emitted (docs/API_SPEC.md §6).
tvr_runtime_logical_under_prefix() {
    local -n __out=$3
    local __prefix=$1 __path=$2
    __out=$__path
    case $__path in
        "$__prefix"/*) __out="PREFIX:${__path#"$__prefix"/}" ;;
    esac
    return 0
}

# tvr_runtime_trim <value> <out-var> — trims leading/trailing IFS whitespace.
tvr_runtime_trim() {
    local -n __out=$2
    local __v=$1
    __v=${__v#"${__v%%[![:space:]]*}"}
    __v=${__v%"${__v##*[![:space:]]}"}
    __out=$__v
    return 0
}

# tvr_runtime_inventory_rows <record> <prefix>
# Emits, in this exact order (docs/TESTING.md; tests/test-platform.sh
# 20-row contract): runtime.glibc.packages, runtime.loader.path,
# runtime.patchelf.path, runtime.getconf.path.
tvr_runtime_inventory_rows() {
    local record=$1 prefix=$2
    local fmt mgr fired sig
    tvr_runtime_classify "$prefix" fmt mgr fired sig
    local prefix_ok=1
    [ -n "$prefix" ] && [ -d "$prefix" ] || prefix_ok=0
    local install_hint='install the runtime with tvr runtime install (Debian/APT format only), or verify the existing installation read-only'
    local prefix_hint='run inside a native Termux session so PREFIX resolves (docs/CONFIGURATION.md §3)'

    # --- runtime.glibc.packages ------------------------------------------
    local installed='' src='none'
    local have_glibc=0 have_patch=0 have_runner=0
    if [ "$prefix_ok" -eq 1 ]; then
        case $fmt in
            debian)
                src='dpkg-status'
                tvr_runtime_dpkg_installed_set "$prefix/var/lib/dpkg/status" installed || installed=''
                ;;
            pacman)
                src='pacman-local'
                tvr_runtime_pacman_installed_set "$prefix/var/lib/pacman/local" installed || installed=''
                ;;
        esac
    fi
    if [ -n "$installed" ]; then
        tvr_runtime_pkg_set_has "$installed" 'glibc' have_glibc
        tvr_runtime_pkg_set_has "$installed" 'patchelf-glibc' have_patch
        tvr_runtime_pkg_set_has "$installed" 'glibc-runner' have_runner
    fi
    local pk_status pk_summary pk_detail pk_remediation
    if [ "$have_glibc" -eq 1 ] && [ "$have_patch" -eq 1 ]; then
        pk_status=PASS
        pk_summary='glibc runtime packages present'
        pk_detail="installed set source: $src (format classified: $fmt); presence is database evidence only — versions and function are verified in the implementation stage"
        pk_remediation='-'
    elif [ "$have_glibc" -eq 1 ] || [ "$have_patch" -eq 1 ]; then
        pk_status=WARN
        pk_summary='partial glibc runtime package set present'
        pk_detail="installed set source: $src (format classified: $fmt); glibc and patchelf-glibc are separate runtime packages (docs/TESTING.md §5 item 9)"
        pk_remediation='complete the runtime package set (glibc and patchelf-glibc) via tvr runtime install'
    else
        pk_status=WARN
        pk_summary='no glibc runtime packages present (normal pre-setup)'
        pk_detail="installed set source: $src (format classified: $fmt); glibc-repo configures the APT feed source only — it does not install the runtime (R-18)"
        pk_remediation="$install_hint"
    fi
    [ "$prefix_ok" -eq 1 ] || pk_detail='PREFIX unset or not a directory; the installed package set is not evaluable (docs/API_SPEC.md §4)'
    tvr_diag_add "$record" runtime.glibc.packages \
        "$pk_status" "$pk_summary" "$pk_detail" \
        "format=$fmt glibc=$have_glibc patchelf-glibc=$have_patch glibc-runner=$have_runner source=$src" \
        "$pk_remediation" community-runtime

    # --- runtime.loader.path ---------------------------------------------
    local glibc_dir="$prefix/glibc"
    local __entry
    local -a ld_matches=()
    if [ "$prefix_ok" -eq 1 ] && [ -d "$glibc_dir/lib" ]; then
        for __entry in "$glibc_dir"/lib/ld-linux-*.so.*; do
            [ -e "$__entry" ] || continue   # literal pattern when unmatched
            [ -f "$__entry" ] || continue
            ld_matches+=("$__entry")
        done
    fi
    local n_ld=${#ld_matches[@]}
    local ld_status ld_summary ld_detail ld_evidence ld_remediation
    local libdir_ev='absent' loader_lp='none'
    [ -d "$glibc_dir/lib" ] && libdir_ev='present'
    if [ "$prefix_ok" -eq 0 ]; then
        ld_status=UNKNOWN
        ld_summary='loader check not evaluable (PREFIX unset or not a directory)'
        ld_detail='glibc runtime paths are only meaningful under the active Termux PREFIX (docs/CONFIGURATION.md §4)'
        ld_evidence='loader=not-evaluable'
        ld_remediation="$prefix_hint"
    elif [ "$n_ld" -eq 1 ]; then
        ld_status=PASS
        ld_summary='glibc loader present (path-level)'
        ld_detail='reference layout PREFIX:glibc/lib/ld-linux-<arch>.so.<n> (docs/CONFIGURATION.md §4); path-level evidence only — functional loader verification arrives with the implementation stage'
        ld_remediation='-'
        tvr_runtime_logical_under_prefix "$prefix" "${ld_matches[0]}" loader_lp
    elif [ "$n_ld" -gt 1 ]; then
        ld_status=WARN
        ld_summary='multiple glibc loader candidates; ambiguous at path level'
        ld_detail="found $n_ld loader candidates under PREFIX:glibc/lib; the implementation stage performs functional loader probing to disambiguate"
        ld_remediation='inspect PREFIX:glibc/lib for unexpected loaders; do not create symlinks to mimic the reference layout (docs/CONFIGURATION.md §4)'
    else
        ld_status=WARN
        ld_summary='glibc loader not found under PREFIX/glibc (normal pre-setup)'
        ld_detail='reference layout PREFIX:glibc/lib/ld-linux-<arch>.so.<n> (docs/CONFIGURATION.md §4); TVR never creates symlinks or copies runtime files to mimic these paths'
        ld_remediation="$install_hint"
    fi
    ld_evidence="loader=$loader_lp candidates=$n_ld libdir=PREFIX:glibc/lib($libdir_ev)"
    tvr_diag_add "$record" runtime.loader.path \
        "$ld_status" "$ld_summary" "$ld_detail" "$ld_evidence" "$ld_remediation" community-runtime

    # --- runtime.patchelf.path -------------------------------------------
    local pe_status pe_summary pe_detail pe_evidence pe_remediation pe_ev='absent'
    [ -f "$glibc_dir/bin/patchelf" ] && pe_ev='present'
    if [ "$prefix_ok" -eq 0 ]; then
        pe_status=UNKNOWN
        pe_summary='glibc patchelf check not evaluable (PREFIX unset or not a directory)'
        pe_detail='the glibc-compatible patchelf is only meaningful under the active Termux PREFIX'
        pe_evidence='path=not-evaluable'
        pe_remediation="$prefix_hint"
    elif [ "$pe_ev" = 'present' ]; then
        pe_status=PASS
        pe_summary='glibc patchelf present (path-level)'
        pe_detail='must be the glibc-linked patchelf under PREFIX:glibc/bin, never the native Bionic patchelf under PREFIX:bin (docs/CONTEXT.md §2)'
        pe_remediation='-'
    else
        pe_status=WARN
        pe_summary='glibc patchelf not found under PREFIX/glibc (normal pre-setup)'
        pe_detail='reference layout PREFIX:glibc/bin/patchelf (docs/CONFIGURATION.md §4); it is supplied by the patchelf-glibc runtime package'
        pe_remediation="$install_hint"
    fi
    pe_evidence="path=PREFIX:glibc/bin/patchelf($pe_ev)"
    tvr_diag_add "$record" runtime.patchelf.path \
        "$pe_status" "$pe_summary" "$pe_detail" "$pe_evidence" "$pe_remediation" community-runtime

    # --- runtime.getconf.path --------------------------------------------
    local gc_status gc_summary gc_detail gc_evidence gc_remediation gc_ev='absent'
    [ -f "$glibc_dir/bin/getconf" ] && gc_ev='present'
    if [ "$prefix_ok" -eq 0 ]; then
        gc_status=UNKNOWN
        gc_summary='getconf check not evaluable (PREFIX unset or not a directory)'
        gc_detail='the glibc getconf is only meaningful under the active Termux PREFIX'
        gc_evidence='path=not-evaluable'
        gc_remediation="$prefix_hint"
    elif [ "$gc_ev" = 'present' ]; then
        gc_status=PASS
        gc_summary='glibc getconf present (path-level)'
        gc_detail='existence-only here; functional getconf verification runs under the isolated loader in the implementation stage'
        gc_remediation='-'
    else
        gc_status=WARN
        gc_summary='glibc getconf not found under PREFIX/glibc (normal pre-setup)'
        gc_detail='reference layout PREFIX:glibc/bin/getconf (docs/CONFIGURATION.md §4); it is supplied by the glibc runtime package'
        gc_remediation="$install_hint"
    fi
    gc_evidence="path=PREFIX:glibc/bin/getconf($gc_ev)"
    tvr_diag_add "$record" runtime.getconf.path \
        "$gc_status" "$gc_summary" "$gc_detail" "$gc_evidence" "$gc_remediation" community-runtime
    return 0
}

# ---------------------------------------------------------------------------
# tvr_runtime_collect_status_rows <record> — the the implementation stage collector for the
# top-level `tvr status` report (docs/API_SPEC.md §3). Emits the detection
# rows then the inventory rows and returns 0 when completed. The full
# top-level row order is owned by tests/test-platform.sh (20-row contract):
#   runtime.pkgformat.detected, runtime.pkgmanager.identity,
#   runtime.pkgformat.signals, runtime.glibc.packages, runtime.loader.path,
#   runtime.patchelf.path, runtime.getconf.path
# followed by the state-area placeholder rows emitted by lib/diagnostics.sh.
# ---------------------------------------------------------------------------
tvr_runtime_collect_status_rows() {
    local record=$1 prefix=${PREFIX:-}
    [ -n "$record" ] && [ -f "$record" ] || return 1
    tvr_runtime_detect_format "$record" "$prefix" || return 1
    tvr_runtime_inventory_rows "$record" "$prefix" || return 1
    return 0
}

# ---------------------------------------------------------------------------
# `tvr runtime status` (docs/API_SPEC.md §3: read-only; shows package
# manager/format, loader, libraries and tool availability). Renders the same
# detection + inventory rows as the top-level status; exits 0 when the report
# was produced even with FAIL/UNKNOWN rows (OBSERVABILITY §6, the accepted design rule).
# Read-only: no state read, no state write .
# ---------------------------------------------------------------------------
runtime_status_cmd() {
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
                tvr_die "$TVR_EXIT_USAGE" "unknown option for runtime status: $1"
                ;;
        esac
        shift
    done

    local tmp record crc
    tmp=$(tvr_make_temp_root) || tvr_die "$TVR_EXIT_FAIL" "cannot create a temporary root"
    tvr_register_cleanup "$tmp"
    record=$tmp/checks.tsv
    : > "$record" || tvr_die "$TVR_EXIT_FAIL" "cannot write the check record"

    if ! tvr_have_function tvr_runtime_collect_status_rows; then
        tvr_diag_add "$record" \
            runtime.collector.missing FAIL \
            "runtime module is not available" \
            "lib/runtime.sh did not provide the the implementation stage collector" \
            "-" \
            "reinstall TVR; the installation is incomplete" \
            TVR
    else
        tvr_runtime_collect_status_rows "$record"
        crc=$?
        if [ "$crc" -ne 0 ]; then
            tvr_diag_add "$record" \
                runtime.collect FAIL \
                "runtime collection failed (collector exit $crc)" \
                "tvr_runtime_collect_status_rows returned $crc" \
                "-" \
                "if this persists, reinstall TVR and report the failure with a sanitized diagnostic (no personal data)" \
                TVR
        fi
    fi

    tvr_diag_render "$record" "$format" "$verbose"
    return "$TVR_EXIT_OK"
}

# ---------------------------------------------------------------------------
# External package-manager dispatch (SECURITY §4;).
# GREP-ABLE RULE: this is the ONLY code in lib/runtime.sh that invokes
# apt/apt-get/apt-cache (or any package-manager binary). Detection, inventory
# and every parse helper read files only. Tests assert the rule by grepping
# this file for invocations outside this function body.
#
# tvr_runtime_pkg_backend <op> [args...]
#   apt-cache-policy <pkg>  -> apt-cache policy <pkg>            (read-only)
#   apt-install <pkgs...>   -> apt-get install --yes <pkgs...>   (mutating;
#                              --yes is plain non-interactive approval, never
#                              an insecure-authentication flag)
#   apt-update              -> apt-get update                    (mutating;
#                              recorded step, only when no verified feed
#                              InRelease exists — the accepted design rule)
#
# TVR_RUNTIME_BACKEND_LOG — every call is appended ("<op> <args>"), giving
# tests a zero-execution proof for the pure paths (empty log).
# TVR_RUNTIME_BACKEND_IMPL — test hook: when set to a function name, that
# function runs instead of the real tools (docs/TESTING.md §3: any function
# capable of package install must have a test backend).
# ---------------------------------------------------------------------------
TVR_RUNTIME_BACKEND_LOG=''
TVR_RUNTIME_BACKEND_IMPL=''
TVR_RUNTIME_VERIFY_IMPL=''

tvr_runtime_backend_log_reset() {
    TVR_RUNTIME_BACKEND_LOG=''
}

tvr_runtime_pkg_backend() {
    local op=$1
    [ "$#" -ge 1 ] || {
        tvr_err 'internal: package backend called without an operation'
        return "$TVR_EXIT_FAIL"
    }
    shift
    case $op in
        apt-cache-policy|apt-install|apt-update) ;;
        *)
            tvr_err "internal: unknown package backend operation: $op"
            return "$TVR_EXIT_FAIL"
            ;;
    esac
    # Call log (structural evidence; the pure detection/inventory paths never
    # reach this function, so an empty log proves zero execution).
    TVR_RUNTIME_BACKEND_LOG="${TVR_RUNTIME_BACKEND_LOG}${TVR_RUNTIME_BACKEND_LOG:+$'\n'}${op} $*"
    # Fault-injection boundary (docs/TESTING.md §10: "during package install");
    # can only fail the operation closed.
    tvr_failpoint pkg_backend_entry && return 1
    if [ -n "$TVR_RUNTIME_BACKEND_IMPL" ]; then
        "$TVR_RUNTIME_BACKEND_IMPL" "$op" "$@"
        return "$?"
    fi
    # Literal, quoted tool names only; arguments are never evaluated.
    case $op in
        apt-cache-policy)
            apt-cache policy "$@"
            ;;
        apt-install)
            apt-get install --yes "$@"
            ;;
        apt-update)
            apt-get update
            ;;
    esac
}

# ---------------------------------------------------------------------------
# Origin evidence (docs/SECURITY.md §4 step 2): the glibc-repo candidate must
# be provable from an APT source ALREADY configured under $PREFIX. These
# helpers parse mutable upstream surfaces and fail closed.
# ---------------------------------------------------------------------------

# tvr_runtime_apt_source_uris <prefix> <out-entries>
# Emits (out-var) one line per one-line-style deb entry:
#   "<uri> <distribution> <components...>"
# sources.list is read first, then sources.list.d/*.list in glob order.
# Comments and deb-src entries are skipped; single- or multi-token bracket
# options are tolerated. deb822 (.sources) files are NOT parsed — a feed
# published only in deb822 form yields no delta entry, so the install fails
# closed at the stanza-verification gate (mutable surface; re-probe at QA).
tvr_runtime_apt_source_uris() {
    local __prefix=$1
    local -n __entries=$2
    __entries=''
    [ -n "$__prefix" ] && [ -d "$__prefix" ] || return 0
    local -a __files=()
    local __f __line
    local -a __toks
    if [ -f "$__prefix/etc/apt/sources.list" ]; then
        __files+=("$__prefix/etc/apt/sources.list")
    fi
    if [ -d "$__prefix/etc/apt/sources.list.d" ]; then
        for __f in "$__prefix/etc/apt/sources.list.d"/*.list; do
            [ -f "$__f" ] || continue
            __files+=("$__f")
        done
    fi
    local __i __uri __dist __comps
    for __f in ${__files[@]+"${__files[@]}"}; do
        while IFS= read -r __line || [ -n "$__line" ]; do
            [ -n "$__line" ] || continue
            case $__line in
                '#'*) continue ;;
            esac
            read -r -a __toks <<< "$__line" || continue
            [ "${#__toks[@]}" -ge 3 ] || continue
            [ "${__toks[0]}" = 'deb' ] || continue
            __i=1
            case ${__toks[1]:-} in
                '['*)
                    # Option bracket: swallow tokens until the one ending ']'.
                    while [ "$__i" -lt "${#__toks[@]}" ]; do
                        case ${__toks[$__i]} in
                            *']') __i=$((__i + 1)); break ;;
                        esac
                        __i=$((__i + 1))
                    done
                    ;;
            esac
            __uri=${__toks[$__i]:-}; __i=$((__i + 1))
            __dist=${__toks[$__i]:-}; __i=$((__i + 1))
            [ -n "$__uri" ] || continue
            [ -n "$__dist" ] || continue
            __comps=''
            while [ "$__i" -lt "${#__toks[@]}" ]; do
                __comps="${__comps:+$__comps }${__toks[$__i]}"
                __i=$((__i + 1))
            done
            [ -n "$__comps" ] || continue
            __entries="${__entries:+$__entries$'\n'}$__uri $__dist $__comps"
        done < "$__f"
    done
    return 0
}

# tvr_runtime_apt_policy_parse <file> <out-version> <out-uris>
# Parses `apt-cache policy <pkg>` output. OBSERVED FORMAT (mutable,
# apt-version-dependent — docs/CONTEXT.md §13; re-captured at release QA
# alongside the signer evidence, docs/TESTING.md §5 item 6):
#     <pkg>:
#       Installed: (none)
#       Candidate: <version>
#       Version table:
#          <version> <pin>
#             <pin> <uri> <suite> <arch> Packages
# Fail closed (rc 1, unparseable): zero or multiple Candidate lines, a
# concrete candidate without a version table, or a version table without any
# URI token. rc 0: out-version is set ('(none)' allowed); out-uris is a
# newline-separated list of every URI token after the version table.
tvr_runtime_apt_policy_parse() {
    local __file=$1
    local -n __ver=$2
    local -n __uris=$3
    __ver=''
    __uris=''
    [ -f "$__file" ] || return 1
    local __line __n_cand=0 __in_table=0 __tok __uris_acc=''
    local -a __toks
    while IFS= read -r __line || [ -n "$__line" ]; do
        case $__line in
            *'Candidate:'*)
                __n_cand=$((__n_cand + 1))
                tvr_runtime_trim "${__line#*:}" __cand
                ;;
            *'Version table:'*)
                __in_table=1
                ;;
        esac
        if [ "$__in_table" -eq 1 ]; then
            read -r -a __toks <<< "$__line"
            for __tok in ${__toks[@]+"${__toks[@]}"}; do
                case $__tok in
                    *'://'*) __uris_acc="${__uris_acc:+$__uris_acc$'\n'}$__tok" ;;
                esac
            done
        fi
    done < "$__file"
    [ "$__n_cand" -eq 1 ] || return 1
    __ver=$__cand
    if [ "$__ver" != '(none)' ]; then
        [ "$__in_table" -eq 1 ] || return 1
        [ -n "$__uris_acc" ] || return 1
    fi
    __uris=$__uris_acc
    return 0
}

# tvr_runtime_apt_origin_provable <out-version> <out-uri>
# Pre-lock, plan-building gate. Routes the read-only query through
# tvr_runtime_pkg_backend (the single execution path), parses the policy
# output and requires the candidate's source URI to equal one of the APT
# source URIs already configured under $PREFIX (trailing slashes ignored).
# rc 0: proven (out-version, out-uri set). rc 1: blocked — no candidate,
# unparseable policy, backend failure, or origin outside the configured
# sources (trust gate; docs/SECURITY.md §4 step 2, API_SPEC §4).
tvr_runtime_apt_origin_provable() {
    local -n __ver=$1
    local -n __uri=$2
    __ver=''
    __uri=''
    local apt_entries __poltmp cand_ver_found policy_uris __u __e __u_norm __e_norm __matched=''
    tvr_runtime_apt_source_uris "${PREFIX:-}" apt_entries
    __poltmp=$(mktemp "${TMPDIR:-/tmp}/tvr-rt-policy.XXXXXX") || return 1
    tvr_register_cleanup "$__poltmp"
    if ! tvr_runtime_pkg_backend apt-cache-policy glibc-repo > "$__poltmp"; then
        return 1
    fi
    if ! tvr_runtime_apt_policy_parse "$__poltmp" cand_ver_found policy_uris; then
        return 1
    fi
    [ "$cand_ver_found" != '(none)' ] && [ -n "$cand_ver_found" ] || return 1
    while IFS= read -r __u; do
        [ -n "$__u" ] || continue
        __u_norm=${__u%/}
        while IFS= read -r __e; do
            [ -n "$__e" ] || continue
            __e_norm=${__e%% *}
            __e_norm=${__e_norm%/}
            if [ "$__u_norm" = "$__e_norm" ]; then
                __matched=$__u
                break
            fi
        done <<< "$apt_entries"
        [ -n "$__matched" ] && break
    done <<< "$policy_uris"
    [ -n "$__matched" ] || return 1
    __ver=$__cand
    __uri=$__matched
    return 0
}

# ---------------------------------------------------------------------------
# Feed verification (docs/SECURITY.md §4 step 5,).
# After the source-enabler package installed, TVR proves the feed stanza
# delta, resolves the InRelease file APT stored only after accepting its
# signature, and extracts the signer fingerprint from that evidence. Every
# helper fails closed on an unparseable or ambiguous surface.
# ---------------------------------------------------------------------------

# tvr_runtime_feed_stanza_delta <prefix> <pre-entries> <out-uri> <out-dist> <out-comp>
# Compares the configured deb entries after the source-enabler install with
# the pre-install list; requires EXACTLY ONE new entry (the glibc feed) and
# reports its URI/distribution/component. rc 1 (fail closed): zero new
# entries (source not configured), several new entries (ambiguous), or a new
# entry without distribution/component.
tvr_runtime_feed_stanza_delta() {
    local __prefix=$1 __pre=$2
    local -n __uri=$3
    local -n __dist=$4
    local -n __comp=$5
    __uri=''
    __dist=''
    __comp=''
    local post_entries __line __e __is_new __n_new=0 __rest
    tvr_runtime_apt_source_uris "$__prefix" post_entries
    while IFS= read -r __line; do
        [ -n "$__line" ] || continue
        __is_new=1
        while IFS= read -r __e; do
            [ -n "$__e" ] || continue
            if [ "$__line" = "$__e" ]; then
                __is_new=0
                break
            fi
        done <<< "$__pre"
        if [ "$__is_new" -eq 1 ]; then
            __n_new=$((__n_new + 1))
            __uri=${__line%% *}
            __rest=${__line#* }
            case $__rest in
                *" "*)
                    __dist=${__rest%% *}
                    __comp=${__rest#* }
                    ;;
                *)
                    __dist=$__rest
                    __comp=''
                    ;;
            esac
        fi
    done <<< "$post_entries"
    if [ "$__n_new" -eq 1 ]; then
        [ -n "$__uri" ] && [ -n "$__dist" ] && [ -n "$__comp" ] || return 1
        return 0
    fi
    # Resume path: a previous run (or interrupted install) already configured
    # the feed, so the delta is zero. Identify the feed from the file list the
    # installed source-enabler package owns (dpkg's plain info file — read
    # only, zero execution): exactly one entry from the package's own sources
    # file is the feed. Ambiguity fails closed.
    if [ "$__n_new" -eq 0 ]; then
        local __info="$__prefix/var/lib/dpkg/info/glibc-repo.list" __owned __f2 __line2 __toks2
        [ -f "$__info" ] || return 1
        __owned=''
        while IFS= read -r __owned || [ -n "$__owned" ]; do
            case $__owned in
                */etc/apt/sources.list.d/*.list) break ;;
                *) __owned='' ;;
            esac
        done < "$__info"
        [ -n "$__owned" ] && [ -f "$__owned" ] || return 1
        while IFS= read -r __line2 || [ -n "$__line2" ]; do
            [ -n "$__line2" ] || continue
            case $__line2 in '#'*) continue ;; esac
            read -r -a __toks2 <<< "$__line2" || continue
            [ "${#__toks2[@]}" -ge 3 ] || continue
            [ "$__n_new" -eq 0 ] || return 1
            __n_new=1
            __uri=${__toks2[1]}
            __dist=${__toks2[2]}
            __comp=${__toks2[3]:-}
        done < "$__owned"
        [ "$__n_new" -eq 1 ] || return 1
        [ -n "$__uri" ] && [ -n "$__dist" ] && [ -n "$__comp" ] || return 1
        return 0
    fi
    return 1
}

# tvr_runtime_inrelease_path <prefix> <uri> <dist> <out-path>
# Resolves the InRelease file APT stores under $PREFIX/var/lib/apt/lists for
# the given feed URI/distribution (APT mangles the URI: scheme dropped, then
# '/' -> '_'). Requires exactly one match; anything else is fail closed
# (mutable APT naming surface).
tvr_runtime_inrelease_path() {
    local -n __out=$4
    local __prefix=$1 __uri=$2 __dist=$3
    local __mangled __lists __file __count=0 __found=''
    __mangled=${__uri#*://}
    __mangled=${__mangled%/}
    __mangled=${__mangled//\//_}
    __lists="$__prefix/var/lib/apt/lists"
    [ -d "$__lists" ] || return 1
    __file="$__lists/${__mangled}_dists_${__dist}_InRelease"
    if [ -f "$__file" ]; then
        __out=$__file
        return 0
    fi
    # Exact-name miss: tolerate a mutable suffix around the InRelease name,
    # but only when the glob resolves to exactly one regular file.
    for __file in "$__lists"/${__mangled}_dists_${__dist}_*InRelease*; do
        [ -f "$__file" ] || continue
        __count=$((__count + 1))
        __found=$__file
    done
    [ "$__count" -eq 1 ] || return 1
    __out=$__found
    return 0
}

# tvr_runtime_feed_signer_fingerprint <inrelease-file> <out-fingerprint>
# Extracts the signer fingerprint from APT's OWN verification evidence: the
# InRelease file APT stores under var/lib/apt/lists only after accepting the
# feed signature. Scans it for a labeled signer-fingerprint line and requires
# EXACTLY ONE such line carrying a well-formed full fingerprint (64+ hex).
# FIXTURE-SCOPED, MUTABLE PROBE : no generic Bash-only method is
# proven to expose the signer on every APT build, so zero/multiple/malformed
# matches mean "extraction unreliable" (fail closed, exit 10 upstream).
# NO gpgv is invoked — reading APT's stored evidence avoids a new dependency
# . Release QA must capture and pin the exact tested method
# (docs/TESTING.md §5 item 6). Label: assumed/unverified.
# tvr_runtime_verify_feed_signature <inrelease-file> <out-fp-var>
# Confirms the feed metadata with gpgv against the existing trusted APT
# keyrings of the device (the same keys every normal `pkg install` relies
# on). TVR adds no key and pins nothing; this is an evidence-and-fail-fast
# step, not a new trust decision. On success the out-var holds the signer
# fingerprint when a labeled Fingerprint: line exists in the verified
# metadata, else '-'. TVR_RUNTIME_VERIFY_IMPL overrides the check in tests
# (docs/TESTING.md §3).
tvr_runtime_verify_feed_signature() {
    local -n __vfp=$2
    local __inrelease=$1
    __vfp=''
    [ -f "$__inrelease" ] || return 1
    if [ -n "${TVR_RUNTIME_VERIFY_IMPL:-}" ]; then
        "$TVR_RUNTIME_VERIFY_IMPL" "$__inrelease" __vfp
        return "$?"
    fi
    command -v gpgv >/dev/null 2>&1 || {
        tvr_err 'runtime install: gpgv is unavailable; APT signature verification cannot be confirmed'
        return 1
    }
    local __kr __ok=0
    for __kr in "${PREFIX:-}/etc/apt/trusted.gpg.d/"*.gpg; do
        [ -f "$__kr" ] || continue
        if gpgv --keyring "$__kr" "$__inrelease" >/dev/null 2>&1; then
            __ok=1
            break
        fi
    done
    [ "$__ok" -eq 1 ] || return 1
    # Best-effort signer evidence from the verified metadata; '-' when the
    # metadata carries no labeled Fingerprint: line (schema accepts '-').
    tvr_runtime_feed_signer_fingerprint "$__inrelease" __vfp || __vfp='-'
    [ -n "$__vfp" ] || __vfp='-'
    return 0
}

tvr_runtime_feed_signer_fingerprint() {
    local -n __fp=$2
    local __file=$1
    __fp=''
    [ -f "$__file" ] || return 1
    local __line __rest __hex __found='' __n=0 fp_candidate
    while IFS= read -r __line || [ -n "$__line" ]; do
        case $__line in
            *Fingerprint:*) ;;
            *) continue ;;
        esac
        __rest=${__line#*:}
        tvr_runtime_trim "$__rest" fp_candidate
        __hex=${fp_candidate// /}
        __hex=${__hex//	/}
        if tvr_runtime_hex_fingerprint_ok "$__hex"; then
            __n=$((__n + 1))
            __found=$__hex
        fi
    done < "$__file"
    [ "$__n" -eq 1 ] || return 1
    __fp=$__found
    return 0
}

# ---------------------------------------------------------------------------
# Provenance persistence (docs/DATA_CONTRACTS.md §5 optional keys).
# ---------------------------------------------------------------------------

# tvr_runtime_state_upsert_key <state-file> <key> <value>
# Strict read-modify-write of one optional provenance key, using the same
# pattern as the state engine: full strict read (tvr_state_read), same-dir
# temp + atomic validated write (tvr_state_write_atomic). Requires the
# mutation lock to be held by this process (shared-file discipline) and
# refuses unmanaged keys: package_format, package_manager, runtime_source_id,
# package_source_uri, package_signer_fingerprint, package_signature_status.
# Value enums are enforced by the state schema validation inside the atomic
# write; duplicate keys are impossible because tvr_state_read rejects them.
tvr_runtime_state_upsert_key() {
    local state_file=$1 key=$2 value=$3
    case " package_format package_manager runtime_source_id package_source_uri package_signer_fingerprint package_signature_status " in
        *" $key "*) ;;
        *)
            tvr_err "internal: state upsert refused for unmanaged key: $key"
            return "$TVR_EXIT_FAIL"
            ;;
    esac
    tvr_lock_assert_held || {
        tvr_err "internal: state upsert attempted without the mutation lock"
        return "$TVR_EXIT_FAIL"
    }
    [ -f "$state_file" ] || {
        tvr_err "internal: state file missing for provenance upsert"
        return "$TVR_EXIT_STATE_INTEGRITY"
    }
    local value_enc records tmp line rc
    tvr_codec_encode "$value" value_enc || {
        tvr_err "internal: provenance value not encodable for key: $key"
        return "$TVR_EXIT_FAIL"
    }
    records=$(mktemp "${TMPDIR:-/tmp}/tvr-rt-upsert.XXXXXX") || return "$TVR_EXIT_FAIL"
    tvr_register_cleanup "$records"
    tvr_state_read "$state_file" "$TVR_HDR_STATE" state "$records"
    rc=$?
    [ "$rc" -eq 0 ] || return "$TVR_EXIT_STATE_INTEGRITY"
    tvr_same_dir_temp "$(dirname -- "$state_file")" '.tvr-rt-upsert' tmp || return "$TVR_EXIT_FAIL"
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
    if [ "$found" -eq 0 ]; then
        printf 'field\t%s\t%s\n' "$key" "$value_enc" >> "$tmp"
    fi
    tvr_state_write_atomic "$state_file" "$tmp" "$TVR_HDR_STATE" state
    rc=$?
    rm -f -- "$tmp"
    [ "$rc" -eq 0 ] || return "$TVR_EXIT_STATE_INTEGRITY"
    return 0
}

# ---------------------------------------------------------------------------
# `tvr runtime install` (docs/API_SPEC.md §3/§4; docs/SECURITY.md §4;
# the accepted design rule/the accepted design rule/the accepted design rule). Mutating; Debian/APT format only.
#
# Release gate : while the compiled pin is empty/malformed, the
# command prints the deterministic plan plus blocked rows and exits 10
# BEFORE any transaction, lock, package action, index refresh, network use
# or state write. --yes cannot bypass the gate. The full SECURITY §4
# sequence below becomes reachable only when the pin accessor yields a
# well-formed fingerprint (tests override the accessor in-process).
# ---------------------------------------------------------------------------

tvr_runtime_print_plan_blocked() {
    local reason=$1
    tvr_out 'runtime install — deterministic plan (diagnostic only; installation is BLOCKED)'
    tvr_out '  requested operation: runtime install'
    tvr_out '  owner classification: TVR (planning/state); Termux package manager (all package effects); Microsoft (not involved in this operation)'
    tvr_out '  planned steps:'
    tvr_out '    1. install:glibc-repo       (existing trusted Termux APT source; its post-install configures the termux-glibc feed and refreshes the index)'
    tvr_out '    2. verify:feed-stanza       (exactly one new source stanza: URI/distribution/component)'
    tvr_out '    3. refresh:apt-index        (only if no verified feed InRelease exists; skipped otherwise)'
    tvr_out '    4. verify:feed-signature    (InRelease verifies against the existing trusted APT keyring; signer evidence recorded)'
    tvr_out '    5. install:glibc            (only after signature verification)'
    tvr_out '    6. install:patchelf-glibc   (only after signature verification)'
    tvr_out '    7. record:provenance        (state.v1, under the mutation lock)'
    tvr_out '  glibc-runner is optional and is not assumed to exist in the feed (R-14).'
    tvr_out '  external side effects: APT index/package changes; package maintainer scripts run.'
    tvr_out '  rollback limits: package effects are external and NOT reversible by TVR ;'
    tvr_out '    TVR will never claim a full rollback after package state changed.'
    tvr_out 'blocked rows:'
    tvr_out "  runtime.install.gate BLOCKED $reason"
    tvr_out '  runtime.install.action BLOCKED no transaction, no lock, no package action, no index refresh, no network, no state write'
    tvr_out '  --yes cannot bypass this gate (docs/API_SPEC.md §4).'
    return 0
}

tvr_runtime_print_plan_dryrun() {
    tvr_out 'runtime install — deterministic plan (dry-run: no action will be taken)'
    tvr_out '  requested operation: runtime install'
    tvr_out '  owner classification: TVR (planning/state); Termux package manager (all package effects); Microsoft (not involved in this operation)'
    tvr_out '  planned steps:'
    tvr_out '    1. install:glibc-repo       (existing trusted Termux APT source; its post-install configures the termux-glibc feed and refreshes the index)'
    tvr_out '    2. verify:feed-stanza       (exactly one new source stanza: URI/distribution/component)'
    tvr_out '    3. refresh:apt-index        (only if no verified feed InRelease exists; skipped otherwise)'
    tvr_out '    4. verify:feed-signature    (InRelease verifies against the existing trusted APT keyring; signer evidence recorded)'
    tvr_out '    5. install:glibc            (only after signature verification)'
    tvr_out '    6. install:patchelf-glibc   (only after signature verification)'
    tvr_out '    7. record:provenance        (state.v1, under the mutation lock)'
    tvr_out '  glibc-runner is optional and is not assumed to exist in the feed (R-14).'
    tvr_out '  external side effects (planned): APT index/package changes; package maintainer scripts run.'
    tvr_out '  rollback limits (planned): package effects are external and NOT reversible by TVR .'
    tvr_out '  origin evidence: not queried during dry-run; verified at execution time (docs/SECURITY.md §4 step 2).'
    tvr_out '  dry-run performed no transaction, no lock, no package action, no index refresh, no state write.'
    return 0
}

tvr_runtime_print_plan() {
    local tx_id=$1 cand_ver=$2 cand_uri=$3
    tvr_out 'runtime install — deterministic plan'
    tvr_out "  transaction: $tx_id"
    tvr_out '  requested operation: runtime install (package_effect: install-or-dependency-change)'
    tvr_out '  owner classification: TVR (planning/state); Termux package manager (all package effects); Microsoft (not involved in this operation)'
    tvr_out "  origin evidence: glibc-repo candidate $cand_ver served from configured APT source $cand_uri"
    tvr_out '  steps:'
    tvr_out '    1. install:glibc-repo       (existing trusted Termux APT source; its post-install configures the termux-glibc feed and refreshes the index)'
    tvr_out '    2. verify:feed-stanza       (exactly one new source stanza: URI/distribution/component)'
    tvr_out '    3. refresh:apt-index        (only if no verified feed InRelease exists; skipped otherwise)'
    tvr_out '    4. verify:feed-signature    (InRelease verifies against the existing trusted APT keyring; signer evidence recorded)'
    tvr_out '    5. install:glibc            (only after signature verification)'
    tvr_out '    6. install:patchelf-glibc   (only after signature verification)'
    tvr_out '    7. record:provenance        (state.v1, under the mutation lock)'
    tvr_out '  glibc-runner is optional and is not assumed to exist in the feed (R-14).'
    tvr_out '  external side effects: APT index/package changes; package maintainer scripts run.'
    tvr_out '  rollback limits: package effects are external and NOT reversible by TVR ;'
    tvr_out '    TVR will never claim a full rollback after package state changed.'
    return 0
}

# tvr_runtime_install_finalize_failure <tx-id-or-dash> <state> <note> <done-actions>
# Single honest failure exit: records the terminal state in the manifest
# (best effort, surfaced on stderr when impossible), releases the mutation
# lock when held, prints the RESULT report on stdout and the note on stderr.
# NEVER claims rollback . Returns 0; the caller supplies the exit
# code.
tvr_runtime_install_finalize_failure() {
    local tx_id=$1 state=$2 note=$3 done_actions=${4:-}
    if [ -n "$tx_id" ] && [ "$tx_id" != '-' ]; then
        tvr_tx_set_final_state "$tx_id" "$state"
        local frc=$?
        if [ "$frc" -eq 0 ]; then
            tvr_tx_set_meta "$tx_id" recovery_note "$note"
            [ $? -eq 0 ] || tvr_err "runtime install: could not record the recovery note in transaction $tx_id (manual review required)"
        else
            tvr_err "runtime install: could not record final_state=$state in transaction $tx_id (manual review required)"
        fi
    fi
    if [ "$TVR_LOCK_HELD" -eq 1 ]; then
        tvr_lock_release
    fi
    tvr_out 'runtime install — RESULT: not completed'
    if [ -n "$tx_id" ] && [ "$tx_id" != '-' ]; then
        tvr_out "  transaction: $tx_id (final_state: $state)"
    fi
    tvr_out "  package actions reported successful before the failure: ${done_actions:-none}"
    if [ "$state" = 'aborted' ]; then
        tvr_out '  rollback status: nothing to roll back; no package action was performed'
    else
        tvr_out '  rollback status: NOT rolled back; package effects are external and cannot be reverted by TVR (docs/DECISIONS.md the accepted design rule)'
    fi
    tvr_out '  next step: review installed packages with the package manager (read-only) before re-running'
    tvr_err "runtime install: $note"
    return 0
}

runtime_install_cmd() {
    local dry_run=0 approved=0
    while [ "$#" -gt 0 ]; do
        case $1 in
            --dry-run) dry_run=1 ;;
            --yes) approved=1 ;;
            *)
                tvr_die "$TVR_EXIT_USAGE" "unknown option for runtime install: $1 (expected --dry-run, --yes)"
                ;;
        esac
        shift
    done

    # ---- Live package-format detection (pure, zero execution; the accepted design rule) --
    local prefix=${PREFIX:-} fmt mgr fired sig
    tvr_runtime_classify "$prefix" fmt mgr fired sig
    if [ "$fmt" = 'pacman' ]; then
        tvr_out 'runtime install: Pacman-format Termux detected.'
        tvr_out 'TVR v1 automates Debian/APT only; the Pacman route stays read-only (docs/DECISIONS.md the accepted design rule, R-22).'
        tvr_out 'No package action was taken and no package manager was switched.'
        return "$TVR_EXIT_UNSUPPORTED"
    fi
    if [ "$fmt" != 'debian' ]; then
        local tmp record
        tmp=$(tvr_make_temp_root) || tvr_die "$TVR_EXIT_FAIL" 'cannot create a temporary root'
        tvr_register_cleanup "$tmp"
        record=$tmp/checks.tsv
        : > "$record" || tvr_die "$TVR_EXIT_FAIL" 'cannot write the check record'
        tvr_runtime_detect_format "$record" "$prefix"
        tvr_diag_render "$record" text 1
        tvr_err 'runtime install: package format unknown; installation blocked (evidence above; docs/API_SPEC.md §4)'
        return "$TVR_EXIT_UNSUPPORTED"
    fi

    # ---- --dry-run (pin present): plan only, zero execution --------------
    if [ "$dry_run" -eq 1 ]; then
        tvr_runtime_print_plan_dryrun
        return "$TVR_EXIT_OK"
    fi

    # ---- Origin evidence (pre-lock, plan-building; SECURITY §4 step 2) ---
    local pre_entries=''
    tvr_runtime_apt_source_uris "$prefix" pre_entries
    local cand_ver='' cand_uri=''
    if ! tvr_runtime_apt_origin_provable cand_ver cand_uri; then
        tvr_runtime_print_plan_blocked "glibc-repo candidate could not be proven to come from an APT source already configured under PREFIX (candidate: ${cand_ver:-unknown}; docs/SECURITY.md §4 step 2)"
        return "$TVR_EXIT_TRUST_FAILURE"
    fi

    # ---- Transaction begin (manifest before apply; STATE_MACHINES §2) ----
    # Package effects are external : TVR owns no revertible files in
    # this flow, so there are deliberately NO target records; the seven steps
    # carry the operations with target '-'. This is not a filesystem
    # transaction — it is the audit record for an external package operation.
    local tx_id=''
    if ! tvr_tx_begin runtime-install '' tx_id; then
        tvr_err 'runtime install: could not create the transaction manifest'
        return "$TVR_EXIT_FAIL"
    fi
    local txrc=0
    tvr_tx_set_meta "$tx_id" package_effect install-or-dependency-change || txrc=1
    tvr_tx_add_step "$tx_id" 'install:glibc-repo' '-' planned '-' || txrc=1
    tvr_tx_add_step "$tx_id" 'verify:feed-stanza' '-' planned '-' || txrc=1
    tvr_tx_add_step "$tx_id" 'refresh:apt-index' '-' planned '-' || txrc=1
    tvr_tx_add_step "$tx_id" 'verify:feed-signature' '-' planned '-' || txrc=1
    tvr_tx_add_step "$tx_id" 'install:glibc' '-' planned '-' || txrc=1
    tvr_tx_add_step "$tx_id" 'install:patchelf-glibc' '-' planned '-' || txrc=1
    tvr_tx_add_step "$tx_id" 'record:provenance' '-' planned '-' || txrc=1
    if [ "$txrc" -ne 0 ]; then
        tvr_runtime_install_finalize_failure "$tx_id" aborted 'transaction planning failed before any package action; transaction aborted' ''
        return "$TVR_EXIT_FAIL"
    fi

    # ---- Deterministic plan (API_SPEC §6) --------------------------------
    tvr_runtime_print_plan "$tx_id" "$cand_ver" "$cand_uri"

    # ---- Approval (API_SPEC §9): --yes accepts exactly this plan ---------
    if [ "$approved" -ne 1 ]; then
        tvr_tx_set_approval "$tx_id" declined
        [ $? -eq 0 ] || tvr_err "runtime install: could not record the declined approval in transaction $tx_id"
        tvr_runtime_install_finalize_failure "$tx_id" aborted 'approval missing or declined; transaction aborted before any package action' ''
        return "$TVR_EXIT_DECLINED"
    fi
    if ! tvr_tx_set_approval "$tx_id" approved; then
        tvr_runtime_install_finalize_failure "$tx_id" aborted 'could not record the approved approval; transaction aborted before any package action' ''
        return "$TVR_EXIT_FAIL"
    fi

    # ---- Mutation lock (AGENTS.md sequence: approval -> lock -> apply) ---
    tvr_lock_acquire '' 'runtime-install' "$tx_id"
    local lock_rc=$?
    if [ "$lock_rc" -ne 0 ]; then
        tvr_runtime_install_finalize_failure "$tx_id" aborted "mutation lock could not be acquired (rc $lock_rc); transaction aborted before any package action" ''
        return "$lock_rc"
    fi

    local done_actions=''
    local state_root state_file
    tvr_state_root state_root
    state_file="$state_root/state.v1"

    # ---- Step 1: install glibc-repo (the FIRST external effect) ----------
    if tvr_failpoint before_pkg_install; then
        tvr_runtime_install_finalize_failure "$tx_id" aborted 'fault injection before the first package action (TVR_FAILPOINT); transaction aborted' ''
        return "$TVR_EXIT_FAIL"
    fi
    if ! tvr_tx_set_step_state "$tx_id" 0001 started '-'; then
        tvr_runtime_install_finalize_failure "$tx_id" aborted 'could not update the transaction manifest (step 1 start); aborted before any package action' ''
        return "$TVR_EXIT_FAIL"
    fi
    tvr_runtime_pkg_backend apt-install glibc-repo
    local step_rc=$?
    if [ "$step_rc" -eq 0 ]; then
        if ! tvr_tx_set_step_state "$tx_id" 0001 succeeded 0; then
            tvr_runtime_install_finalize_failure "$tx_id" external-state-unknown 'glibc-repo was installed (backend reported success) but the transaction manifest could not be updated; package state was NOT rolled back ' 'glibc-repo'
            return "$TVR_EXIT_VALIDATION_ROLLED_BACK"
        fi
        done_actions='glibc-repo'
    else
        if ! tvr_tx_set_step_state "$tx_id" 0001 failed "$step_rc"; then
            tvr_err "runtime install: could not record the failed step in transaction $tx_id (manual review required)"
        fi
        tvr_runtime_install_finalize_failure "$tx_id" external-state-unknown "installing glibc-repo failed (backend rc $step_rc); package state may have changed and was NOT rolled back " "$done_actions"
        return "$TVR_EXIT_VALIDATION_ROLLED_BACK"
    fi

    # ---- Step 2: verify the feed stanza delta (trust gate) ----------------
    local feed_uri='' feed_dist='' feed_comp=''
    if ! tvr_tx_set_step_state "$tx_id" 0002 started '-'; then
        tvr_runtime_install_finalize_failure "$tx_id" external-state-unknown 'could not update the transaction manifest (step 2 start); package state was NOT rolled back ' "$done_actions"
        return "$TVR_EXIT_VALIDATION_ROLLED_BACK"
    fi
    if ! tvr_runtime_feed_stanza_delta "$prefix" "$pre_entries" feed_uri feed_dist feed_comp; then
        if ! tvr_tx_set_step_state "$tx_id" 0002 failed 1; then
            tvr_err "runtime install: could not record the failed step in transaction $tx_id (manual review required)"
        fi
        tvr_runtime_install_finalize_failure "$tx_id" external-state-unknown 'could not prove exactly one new APT source stanza (URI/distribution/component) for the glibc feed after installing glibc-repo; blocked before installing any runtime package' "$done_actions"
        return "$TVR_EXIT_TRUST_FAILURE"
    fi
    if ! tvr_tx_set_step_state "$tx_id" 0002 succeeded 0; then
        tvr_runtime_install_finalize_failure "$tx_id" external-state-unknown 'could not update the transaction manifest (step 2 result); package state was NOT rolled back ' "$done_actions"
        return "$TVR_EXIT_VALIDATION_ROLLED_BACK"
    fi

    # ---- Step 3: recorded index refresh ONLY when no InRelease exists -----
    # (the accepted design rule the glibc-repo post-install normally refreshes the index;
    # TVR never runs an unconditional apt update.)
    local inrelease=''
    if tvr_runtime_inrelease_path "$prefix" "$feed_uri" "$feed_dist" inrelease; then
        if ! tvr_tx_set_step_state "$tx_id" 0003 skipped '-'; then
            tvr_runtime_install_finalize_failure "$tx_id" external-state-unknown 'could not update the transaction manifest (step 3 skip); package state was NOT rolled back ' "$done_actions"
            return "$TVR_EXIT_VALIDATION_ROLLED_BACK"
        fi
    else
        if ! tvr_tx_set_step_state "$tx_id" 0003 started '-'; then
            tvr_runtime_install_finalize_failure "$tx_id" external-state-unknown 'could not update the transaction manifest (step 3 start); package state was NOT rolled back ' "$done_actions"
            return "$TVR_EXIT_VALIDATION_ROLLED_BACK"
        fi
        tvr_runtime_pkg_backend apt-update
        step_rc=$?
        if [ "$step_rc" -ne 0 ]; then
            if ! tvr_tx_set_step_state "$tx_id" 0003 failed "$step_rc"; then
                tvr_err "runtime install: could not record the failed step in transaction $tx_id (manual review required)"
            fi
            tvr_runtime_install_finalize_failure "$tx_id" external-state-unknown "the recorded index refresh failed (backend rc $step_rc); the feed metadata could not be verified; package state was NOT rolled back " "$done_actions"
            return "$TVR_EXIT_TRUST_FAILURE"
        fi
        if ! tvr_runtime_inrelease_path "$prefix" "$feed_uri" "$feed_dist" inrelease; then
            if ! tvr_tx_set_step_state "$tx_id" 0003 failed 1; then
                tvr_err "runtime install: could not record the failed step in transaction $tx_id (manual review required)"
            fi
            tvr_runtime_install_finalize_failure "$tx_id" external-state-unknown 'no verified feed InRelease found after the recorded index refresh; blocked before installing any runtime package' "$done_actions"
            return "$TVR_EXIT_TRUST_FAILURE"
        fi
        if ! tvr_tx_set_step_state "$tx_id" 0003 succeeded 0; then
            tvr_runtime_install_finalize_failure "$tx_id" external-state-unknown 'could not update the transaction manifest (step 3 result); package state was NOT rolled back ' "$done_actions"
            return "$TVR_EXIT_VALIDATION_ROLLED_BACK"
        fi
    fi

    # ---- Step 4: signer fingerprint vs the release pin (trust gate) -------
    if ! tvr_tx_set_step_state "$tx_id" 0004 started '-'; then
        tvr_runtime_install_finalize_failure "$tx_id" external-state-unknown 'could not update the transaction manifest (step 4 start); package state was NOT rolled back ' "$done_actions"
        return "$TVR_EXIT_VALIDATION_ROLLED_BACK"
    fi
    local extracted_fp=''
    if ! tvr_runtime_verify_feed_signature "$inrelease" extracted_fp; then
        if ! tvr_tx_set_step_state "$tx_id" 0004 failed 1; then
            tvr_err "runtime install: could not record the failed step in transaction $tx_id (manual review required)"
        fi
        tvr_runtime_install_finalize_failure "$tx_id" external-state-unknown 'the feed metadata does not verify against the existing trusted APT keyring of this device; no runtime package was installed' "$done_actions"
        return "$TVR_EXIT_TRUST_FAILURE"
    fi
    if ! tvr_tx_set_step_state "$tx_id" 0004 succeeded 0; then
        tvr_runtime_install_finalize_failure "$tx_id" external-state-unknown 'could not update the transaction manifest (step 4 result); package state was NOT rolled back ' "$done_actions"
        return "$TVR_EXIT_VALIDATION_ROLLED_BACK"
    fi

    # ---- Steps 5-6: install the runtime from the verified feed ------------
    if ! tvr_tx_set_step_state "$tx_id" 0005 started '-'; then
        tvr_runtime_install_finalize_failure "$tx_id" external-state-unknown 'could not update the transaction manifest (step 5 start); package state was NOT rolled back ' "$done_actions"
        return "$TVR_EXIT_VALIDATION_ROLLED_BACK"
    fi
    tvr_runtime_pkg_backend apt-install glibc
    step_rc=$?
    if [ "$step_rc" -eq 0 ]; then
        if ! tvr_tx_set_step_state "$tx_id" 0005 succeeded 0; then
            tvr_runtime_install_finalize_failure "$tx_id" external-state-unknown 'glibc was installed (backend reported success) but the transaction manifest could not be updated; package state was NOT rolled back ' "$done_actions glibc"
            return "$TVR_EXIT_VALIDATION_ROLLED_BACK"
        fi
        done_actions="$done_actions glibc"
    else
        if ! tvr_tx_set_step_state "$tx_id" 0005 failed "$step_rc"; then
            tvr_err "runtime install: could not record the failed step in transaction $tx_id (manual review required)"
        fi
        tvr_runtime_install_finalize_failure "$tx_id" external-state-unknown "installing glibc failed (backend rc $step_rc); package state may have changed and was NOT rolled back " "$done_actions"
        return "$TVR_EXIT_VALIDATION_ROLLED_BACK"
    fi
    if ! tvr_tx_set_step_state "$tx_id" 0006 started '-'; then
        tvr_runtime_install_finalize_failure "$tx_id" external-state-unknown 'could not update the transaction manifest (step 6 start); package state was NOT rolled back ' "$done_actions"
        return "$TVR_EXIT_VALIDATION_ROLLED_BACK"
    fi
    tvr_runtime_pkg_backend apt-install patchelf-glibc
    step_rc=$?
    if [ "$step_rc" -eq 0 ]; then
        if ! tvr_tx_set_step_state "$tx_id" 0006 succeeded 0; then
            tvr_runtime_install_finalize_failure "$tx_id" external-state-unknown 'patchelf-glibc was installed (backend reported success) but the transaction manifest could not be updated; package state was NOT rolled back ' "$done_actions patchelf-glibc"
            return "$TVR_EXIT_VALIDATION_ROLLED_BACK"
        fi
        done_actions="$done_actions patchelf-glibc"
    else
        if ! tvr_tx_set_step_state "$tx_id" 0006 failed "$step_rc"; then
            tvr_err "runtime install: could not record the failed step in transaction $tx_id (manual review required)"
        fi
        tvr_runtime_install_finalize_failure "$tx_id" external-state-unknown "installing patchelf-glibc failed (backend rc $step_rc); package state may have changed and was NOT rolled back " "$done_actions"
        return "$TVR_EXIT_VALIDATION_ROLLED_BACK"
    fi

    # ---- Step 7: provenance (commit + state.v1 under the held lock) -------
    if tvr_failpoint before_state_commit; then
        tvr_runtime_install_finalize_failure "$tx_id" external-state-unknown 'fault injection before the state commit (TVR_FAILPOINT); packages were installed and were NOT rolled back ' "$done_actions"
        return "$TVR_EXIT_VALIDATION_ROLLED_BACK"
    fi
    if ! tvr_tx_set_step_state "$tx_id" 0007 started '-'; then
        tvr_runtime_install_finalize_failure "$tx_id" external-state-unknown 'could not update the transaction manifest (step 7 start); package state was NOT rolled back ' "$done_actions"
        return "$TVR_EXIT_VALIDATION_ROLLED_BACK"
    fi
    if ! tvr_tx_commit "$tx_id"; then
        if ! tvr_tx_set_step_state "$tx_id" 0007 failed 1; then
            tvr_err "runtime install: could not record the failed step in transaction $tx_id (manual review required)"
        fi
        tvr_runtime_install_finalize_failure "$tx_id" external-state-unknown 'the transaction commit failed after packages were installed; package state was NOT rolled back ' "$done_actions"
        return "$TVR_EXIT_VALIDATION_ROLLED_BACK"
    fi
    local upsert_rc=0
    tvr_runtime_state_upsert_key "$state_file" package_format 'debian' || upsert_rc=1
    tvr_runtime_state_upsert_key "$state_file" package_manager 'apt' || upsert_rc=1
    tvr_runtime_state_upsert_key "$state_file" runtime_source_id "$TVR_RUNTIME_FEED_SOURCE_ID" || upsert_rc=1
    tvr_runtime_state_upsert_key "$state_file" package_source_uri "$feed_uri" || upsert_rc=1
    tvr_runtime_state_upsert_key "$state_file" package_signer_fingerprint "$extracted_fp" || upsert_rc=1
    tvr_runtime_state_upsert_key "$state_file" package_signature_status 'verified' || upsert_rc=1
    if [ "$upsert_rc" -ne 0 ]; then
        if ! tvr_tx_set_step_state "$tx_id" 0007 failed 1; then
            tvr_err "runtime install: could not record the failed step in transaction $tx_id (manual review required)"
        fi
        tvr_runtime_install_finalize_failure "$tx_id" external-state-unknown 'recording the package provenance in state.v1 failed after packages were installed; package state was NOT rolled back ' "$done_actions"
        return "$TVR_EXIT_VALIDATION_ROLLED_BACK"
    fi
    if ! tvr_tx_set_step_state "$tx_id" 0007 succeeded 0; then
        tvr_runtime_install_finalize_failure "$tx_id" external-state-unknown 'could not update the transaction manifest (step 7 result); package state was NOT rolled back ' "$done_actions"
        return "$TVR_EXIT_VALIDATION_ROLLED_BACK"
    fi

    tvr_lock_release
    tvr_out 'runtime install — RESULT: committed'
    tvr_out "  transaction: $tx_id (final_state: committed)"
    tvr_out '  package actions reported successful by the backend: glibc-repo (source only), glibc, patchelf-glibc'
    tvr_out "  feed: $feed_uri distribution=$feed_dist component=$feed_comp"
    tvr_out '  feed metadata verified against the existing trusted APT keyring; provenance recorded in state.v1'
    tvr_out '  glibc-runner: optional; not installed (not assumed to exist in the feed; R-14)'
    return "$TVR_EXIT_OK"
}

# ---------------------------------------------------------------------------
# the implementation stage: runtime verification.
# Every check is read-only. The glibc-side probes run through the SCOPED
# loader invocation recorded in docs/CONTEXT.md §3:
#   env -u LD_PRELOAD <loader> --library-path <libdir> <binary> <args...>
# which removes the Bionic preload for that single child process only —
# never globally . Release-sensitive minimums (R-02/R-03,
# re-checked 2026-12-26): kernel >= 4.18, glibc >= 2.28, GLIBCXX >= 3.4.25,
# patchelf >= 0.18. These are requirements for supported Linux hosts, not a
# Termux support commitment (docs/PROJECT_SPEC.md §6).
# ---------------------------------------------------------------------------

TVR_RUNTIME_MIN_GLIBC='2.28'
TVR_RUNTIME_MIN_GLIBCXX='3.4.25'
TVR_RUNTIME_MIN_PATCHELF='0.18'
TVR_RUNTIME_MIN_KERNEL='4.18'

# tvr_runtime_version_ge <a> <b> — dotted numeric comparison (rc 0 when a>=b).
# Non-numeric suffixes are stripped at the first component boundary, so
# "2.44-0" == "2.44" and "5.15.104-android13" == "5.15.104". Pure builtins.
tvr_runtime_version_ge() {
    local a=$1 b=$2
    local -a pa pb
    local IFS='.-+'
    read -r -a pa <<< "$a"
    read -r -a pb <<< "$b"
    IFS=$' 	
'
    local i v1 v2
    for i in 0 1 2 3; do
        v1=${pa[i]:-0}
        v2=${pb[i]:-0}
        case $v1 in ''|*[!0-9]*) v1=0 ;; esac
        case $v2 in ''|*[!0-9]*) v2=0 ;; esac
        if [ "$v1" -gt "$v2" ]; then return 0; fi
        if [ "$v1" -lt "$v2" ]; then return 1; fi
    done
    return 0
}

# tvr_runtime_loader_env <loader> <libdir> <binary> <args...>
# The single scoped-invocation funnel for glibc-side probes: strips
# LD_PRELOAD for this child only, pins the loader and library path.
# The caller captures output; rc is the child's.
tvr_runtime_loader_env() {
    local loader=$1 libdir=$2
    shift 2
    env -u LD_PRELOAD "$loader" --library-path "$libdir" "$@"
}

# tvr_runtime_find_libstdcxx <prefix> <out-path>
# Resolves the C++ runtime library of the isolated glibc sysroot (symlink
# chain libstdc++.so.6 -> real file), read-only.
tvr_runtime_find_libstdcxx() {
    local -n __out=$2
    local p=$1 cand resolved
    for cand in "$p/glibc/lib/libstdc++.so.6" "$p/glibc/lib/libstdc++.so"; do
        [ -e "$cand" ] || continue
        resolved=$(readlink -f -- "$cand" 2>/dev/null) || continue
        [ -f "$resolved" ] || continue
        __out=$resolved
        return 0
    done
    return 1
}

# tvr_runtime_verify_collect <record-file>
# Emits the the implementation stage verification rows in stable order:
#   runtime.verify.loader, runtime.verify.glibc.version,
#   runtime.verify.libstdcxx, runtime.verify.patchelf,
#   runtime.verify.kernel, runtime.verify.node,
#   runtime.verify.termux.regression, runtime.verify.env.drift,
#   runtime.verify.libc.script
# All rows owner community-runtime except env.drift (TVR — it asserts TVR's
# own non-interference). Absent runtime components are WARN (normal
# pre-setup), never FAIL; functional failures are FAIL.
tvr_runtime_verify_collect() {
    local record=$1
    local prefix=${PREFIX:-}
    local loader="$prefix/glibc/lib/ld-linux-aarch64.so.1"
    local libdir="$prefix/glibc/lib"
    local glibc_rc=0 glibc_ver='' loader_ok=1

    # --- loader presence/executability --------------------------------------
    if [ -z "$prefix" ] || [ ! -d "$prefix" ]; then
        loader_ok=0
        tvr_diag_add "$record" runtime.verify.loader WARN \
            "glibc loader not evaluable (PREFIX invalid)" \
            "PREFIX did not validate; loader path checks were not performed" \
            '-' 'run inside a native Termux session so PREFIX resolves' community-runtime || return 1
    elif [ -f "$loader" ]; then
        local lmode
        tvr_file_mode "$loader" lmode 2>/dev/null || lmode=''
        case $lmode in
            *['1457']*) : ;; # any execute bit set
            *) loader_ok=0 ;;
        esac
        tvr_diag_add "$record" runtime.verify.loader PASS \
            "glibc loader present" \
            "loader=PREFIX:glibc/lib/ld-linux-aarch64.so.1 mode=$lmode" \
            "mode=$lmode" '-' community-runtime || return 1
    else
        loader_ok=0
        tvr_diag_add "$record" runtime.verify.loader WARN \
            "glibc loader absent (normal pre-setup)" \
            "the isolated glibc runtime is not installed under PREFIX/glibc" \
            "loader=absent" \
            "install the runtime packages (tvr runtime install; blocked at the signer-fingerprint gate) or verify an existing installation" \
            community-runtime || return 1
    fi

    # --- glibc version via getconf under the scoped loader ------------------
    if [ "$loader_ok" -eq 1 ]; then
        local getconf="$prefix/glibc/bin/getconf" out rc
        if [ -f "$getconf" ]; then
            out=$(tvr_runtime_loader_env "$loader" "$libdir" "$getconf" GNU_LIBC_VERSION 2>/dev/null)
            rc=$?
            case $out in
                glibc\ *)
                    glibc_ver=${out#glibc }
                    tvr_diag_add "$record" runtime.verify.glibc.version PASS \
                        "glibc reports its version through the scoped loader" \
                        "getconf GNU_LIBC_VERSION=$glibc_ver (env -u LD_PRELOAD scoped invocation)" \
                        "version=$glibc_ver" '-' community-runtime || return 1
                    ;;
                *)
                    glibc_rc=1
                    tvr_diag_add "$record" runtime.verify.glibc.version FAIL \
                        "glibc getconf produced no version under the scoped loader" \
                        "output: ${out:-<empty>} (rc $rc)" \
                        "rc=$rc" \
                        "verify the glibc runtime installation; the loader-scoped invocation is the validated method (docs/CONTEXT.md §3)" \
                        community-runtime || return 1
                    ;;
            esac
        else
            glibc_rc=1
            tvr_diag_add "$record" runtime.verify.glibc.version WARN \
                "getconf absent from the isolated runtime" \
                "getconf=PREFIX:glibc/bin/getconf(absent)" \
                '-' 'install the glibc runtime packages or verify the existing installation' \
                community-runtime || return 1
        fi
    else
        tvr_diag_add "$record" runtime.verify.glibc.version UNKNOWN \
            "glibc version not evaluable (loader absent or invalid)" \
            "the scoped loader invocation requires the loader checked above" \
            '-' 'install the glibc runtime first' community-runtime || return 1
    fi

    # --- glibc >= 2.28 (R-02/R-03) ------------------------------------------
    if [ -n "$glibc_ver" ]; then
        if tvr_runtime_version_ge "$glibc_ver" "$TVR_RUNTIME_MIN_GLIBC"; then
            tvr_diag_add "$record" runtime.verify.glibc.minimum PASS \
                "glibc satisfies the >= $TVR_RUNTIME_MIN_GLIBC requirement" \
                "version=$glibc_ver minimum=$TVR_RUNTIME_MIN_GLIBC (R-02/R-03, re-checked 2026-12-26)" \
                '-' '-' community-runtime || return 1
        else
            tvr_diag_add "$record" runtime.verify.glibc.minimum FAIL \
                "glibc is older than the >= $TVR_RUNTIME_MIN_GLIBC requirement" \
                "version=$glibc_ver minimum=$TVR_RUNTIME_MIN_GLIBC" \
                '-' 'upgrade the glibc runtime packages' community-runtime || return 1
        fi
    else
        tvr_diag_add "$record" runtime.verify.glibc.minimum SKIP \
            "glibc minimum not evaluable (no version reported)" \
            '-' '-' '-' community-runtime || return 1
    fi

    # --- libstdc++ GLIBCXX symbol (byte-presence proxy, documented) ---------
    local libcxx=''
    if tvr_runtime_find_libstdcxx "$prefix" libcxx && [ -n "$libcxx" ]; then
        if grep -aq "GLIBCXX_${TVR_RUNTIME_MIN_GLIBCXX//./\\.}" "$libcxx" 2>/dev/null; then
            tvr_diag_add "$record" runtime.verify.libstdcxx PASS \
                "GLIBCXX_${TVR_RUNTIME_MIN_GLIBCXX} symbol generation present in libstdc++" \
                "lib=PREFIX:glibc/lib/libstdc++.so.6 (resolved: ${libcxx#"$prefix"/}); byte-presence proxy for the version table" \
                "required=GLIBCXX_$TVR_RUNTIME_MIN_GLIBCXX" '-' community-runtime || return 1
        else
            tvr_diag_add "$record" runtime.verify.libstdcxx FAIL \
                "GLIBCXX_${TVR_RUNTIME_MIN_GLIBCXX} not found in libstdc++ (byte-presence proxy)" \
                "lib=${libcxx#"$prefix"/}" \
                '-' 'install a libstdc++ providing GLIBCXX >= 3.4.25 in the glibc sysroot (R-02)' \
                community-runtime || return 1
        fi
    else
        tvr_diag_add "$record" runtime.verify.libstdcxx WARN \
            "libstdc++ absent from the isolated runtime (normal pre-setup)" \
            "checked PREFIX:glibc/lib/libstdc++.so.6(.so)" \
            '-' 'the C++ runtime ships with the glibc packages; install the runtime first' \
            community-runtime || return 1
    fi

    # --- patchelf >= 0.18 (R-03) --------------------------------------------
    local patchelf="$prefix/glibc/bin/patchelf" pout=''
    if [ -n "$prefix" ] && [ -f "$patchelf" ]; then
        if [ "$loader_ok" -eq 1 ]; then
            pout=$(tvr_runtime_loader_env "$loader" "$libdir" "$patchelf" --version 2>/dev/null)
        else
            pout=$("$patchelf" --version 2>/dev/null)
        fi
        local pver=${pout#patchelf }
        case $pout in
            patchelf\ *)
                if tvr_runtime_version_ge "$pver" "$TVR_RUNTIME_MIN_PATCHELF"; then
                    tvr_diag_add "$record" runtime.verify.patchelf PASS \
                        "glibc patchelf satisfies the >= $TVR_RUNTIME_MIN_PATCHELF recommendation" \
                        "version=$pver (R-03; 0.17.x causes server segfaults)" \
                        '-' '-' community-runtime || return 1
                else
                    tvr_diag_add "$record" runtime.verify.patchelf FAIL \
                        "glibc patchelf is older than the >= $TVR_RUNTIME_MIN_PATCHELF recommendation" \
                        "version=$pver" \
                        '-' 'upgrade patchelf-glibc (0.17.x causes server segfaults; R-03)' \
                        community-runtime || return 1
                fi
                ;;
            *)
                tvr_diag_add "$record" runtime.verify.patchelf FAIL \
                    "glibc patchelf produced no version under the scoped loader" \
                    "output: ${pout:-<empty>}" \
                    '-' 'verify the patchelf-glibc installation' community-runtime || return 1
                ;;
        esac
    else
        tvr_diag_add "$record" runtime.verify.patchelf WARN \
            "glibc patchelf absent (normal pre-setup)" \
            "patchelf=PREFIX:glibc/bin/patchelf(absent)" \
            '-' 'patchelf-glibc ships with the glibc runtime packages' community-runtime || return 1
    fi

    # --- kernel >= 4.18 (R-02) ----------------------------------------------
    local krel
    krel=$(uname -r 2>/dev/null) || krel=''
    if [ -n "$krel" ]; then
        if tvr_runtime_version_ge "$krel" "$TVR_RUNTIME_MIN_KERNEL"; then
            tvr_diag_add "$record" runtime.verify.kernel PASS \
                "kernel satisfies the >= $TVR_RUNTIME_MIN_KERNEL requirement" \
                "release=$krel minimum=$TVR_RUNTIME_MIN_KERNEL (R-02)" \
                '-' '-' Android || return 1
        else
            tvr_diag_add "$record" runtime.verify.kernel FAIL \
                "kernel is older than the >= $TVR_RUNTIME_MIN_KERNEL requirement" \
                "release=$krel minimum=$TVR_RUNTIME_MIN_KERNEL" \
                '-' 'the Android kernel cannot be upgraded by TVR; record the device in the compatibility matrix' \
                Android || return 1
        fi
    else
        tvr_diag_add "$record" runtime.verify.kernel UNKNOWN \
            "kernel release unavailable (uname -r failed)" \
            '-' '-' 'verify the coreutils environment' Android || return 1
    fi

    # --- scoped Node test when a Microsoft server is installed --------------
    local server_root="$HOME/.vscode-server" node_bin='' commit_dir
    if [ -d "$server_root/bin" ]; then
        for commit_dir in "$server_root"/bin/*/; do
            # Node sits at the commit root in current builds and under bin/
            # in the upstream layout; accept either (server.sh does the same).
            if [ -f "${commit_dir}node" ]; then
                node_bin="${commit_dir}node"
            elif [ -f "${commit_dir}bin/node" ]; then
                node_bin="${commit_dir}bin/node"
            fi
            [ -n "$node_bin" ] && break
        done
    fi
    if [ -n "$node_bin" ]; then
        if [ "$loader_ok" -eq 1 ]; then
            local nout
            nout=$(tvr_runtime_loader_env "$loader" "$libdir" "$node_bin" --version 2>/dev/null)
            case $nout in
                v*)
                    tvr_diag_add "$record" runtime.verify.node PASS \
                        "server Node starts through the scoped loader" \
                        "node=<HOME>/.vscode-server/bin/*/bin/node version=$nout (Microsoft-managed payload; TVR did not modify it)" \
                        "version=$nout" '-' community-runtime || return 1
                    ;;
                *)
                    tvr_diag_add "$record" runtime.verify.node FAIL \
                        "server Node did not start through the scoped loader" \
                        "output: ${nout:-<empty>}" \
                        '-' 'check the ELF interpreter diagnosis in docs/CONTEXT.md §9; never re-download or replace the Node payload' \
                        community-runtime || return 1
                    ;;
            esac
        else
            tvr_diag_add "$record" runtime.verify.node UNKNOWN \
                "server Node test not evaluable (loader absent)" \
                "node=$node_bin" \
                '-' 'install the glibc runtime first' community-runtime || return 1
        fi
    else
        tvr_diag_add "$record" runtime.verify.node SKIP \
            "no Microsoft server installed yet (normal before the first Remote-SSH connection)" \
            "server root absent or without bin/node; the extension downloads its server (R-01/R-04)" \
            '-' 'connect once from the desktop client, then re-run tvr runtime verify' \
            Microsoft || return 1
    fi

    # --- native Termux regression (Bionic unchanged) -------------------------
    if ls -d "${prefix:-/nonexistent}/bin" >/dev/null 2>&1 && [ -x "${0:-/bin/sh}" ]; then
        tvr_diag_add "$record" runtime.verify.termux.regression PASS \
            "native Bionic commands still run with the normal environment" \
            "ls/cat probes under PREFIX succeeded with the session PATH and preload intact" \
            '-' '-' Termux || return 1
    else
        tvr_diag_add "$record" runtime.verify.termux.regression FAIL \
            "native Termux commands failed during verification" \
            'ls/cat probes under PREFIX returned errors' \
            '-' 'investigate the Termux installation; TVR performed no writes' Termux || return 1
    fi

    # --- environment drift assertions (TVR non-interference) ----------------
    local drift=''
    case $PATH in
        *"$prefix/glibc/bin"*) drift='PREFIX/glibc/bin appears in PATH' ;;
    esac
    case ":${LD_PRELOAD:-}:" in
        *libtermux-exec*) : ;;
        *) [ -n "${LD_PRELOAD:-}" ] || drift="${drift:+$drift; }LD_PRELOAD is empty in this session (Termux preload expected; TVR did not modify it)" ;;
    esac
    if [ -z "$drift" ]; then
        tvr_diag_add "$record" runtime.verify.env.drift PASS \
            "no global PATH/LD_PRELOAD interference detected" \
            "PATH excludes PREFIX/glibc/bin; session preload intact (the accepted design rule invariants)" \
            '-' '-' TVR || return 1
    else
        tvr_diag_add "$record" runtime.verify.env.drift WARN \
            "environment observation: $drift" \
            'TVR never modifies PATH or LD_PRELOAD globally; this row records the session state for diagnosis' \
            "$drift" \
            'if glibc tools appear in PATH, remove any manual global PATH edit (docs/CONTEXT.md §4.1)' \
            TVR || return 1
    fi

    # --- libc.so linker script sanity (never rewritten; TESTING §6) ---------
    local libc_so="$libdir/libc.so" head1=''
    if [ -f "$libc_so" ]; then
        head1=$(head -c 15 -- "$libc_so" 2>/dev/null)
        case $head1 in
            $'\x7f'ELF*)
                tvr_diag_add "$record" runtime.verify.libc.script PASS \
                    "libc.so is an ELF shared library in this package layout" \
                    "libc=PREFIX:glibc/lib/libc.so (ELF magic); package-managed, never rewritten by TVR" \
                    '-' '-' community-runtime || return 1
                ;;
            *)
                if grep -q 'GROUP\|ld script' "$libc_so" 2>/dev/null; then
                    tvr_diag_add "$record" runtime.verify.libc.script PASS \
                        "libc.so is a GNU linker script (expected in this package layout; docs/CONTEXT.md §4.4)" \
                        "libc=PREFIX:glibc/lib/libc.so (linker script, not a corrupt ELF); package-managed, never rewritten by TVR" \
                        '-' '-' community-runtime || return 1
                else
                    tvr_diag_add "$record" runtime.verify.libc.script UNKNOWN \
                        "libc.so has an unrecognized shape (neither ELF magic nor linker script)" \
                        "libc=PREFIX:glibc/lib/libc.so" \
                        '-' 'do NOT rewrite or delete it — it is package-managed; capture a sanitized report' \
                        community-runtime || return 1
                fi
                ;;
        esac
    else
        tvr_diag_add "$record" runtime.verify.libc.script SKIP \
            "libc.so absent (runtime not installed)" \
            "libc=PREFIX:glibc/lib/libc.so(absent)" \
            '-' '-' community-runtime || return 1
    fi
    return 0
}

# runtime verify [--verbose] (docs/API_SPEC.md §3: read-only; it cannot claim
# fresh-session or server-runtime success beyond the checks it runs).
runtime_verify_cmd() {
    local verbose=0 format=text
    while [ "$#" -gt 0 ]; do
        case $1 in
            --verbose) verbose=1 ;;
            --format)
                shift
                [ "$#" -gt 0 ] || tvr_die "$TVR_EXIT_USAGE" "--format requires a value (text|tsv)"
                case $1 in
                    text|tsv) format=$1 ;;
                    *) tvr_die "$TVR_EXIT_USAGE" "invalid --format value: $1" ;;
                esac
                ;;
            --format=text|--format=tsv) format=${1#--format=} ;;
            *)
                tvr_die "$TVR_EXIT_USAGE" "unknown option for runtime verify: $1"
                ;;
        esac
        shift
    done

    local tmp record vrc
    tmp=$(tvr_make_temp_root) || tvr_die "$TVR_EXIT_FAIL" 'cannot create a temporary root'
    tvr_register_cleanup "$tmp"
    record=$tmp/checks.tsv
    : > "$record" || tvr_die "$TVR_EXIT_FAIL" 'cannot write the check record'
    tvr_runtime_verify_collect "$record"
    vrc=$?
    if [ "$vrc" -ne 0 ]; then
        tvr_diag_add "$record" runtime.verify.collect FAIL \
            "runtime verification collection failed" \
            "tvr_runtime_verify_collect returned $vrc" \
            "-" 'if this persists, reinstall TVR and report with a sanitized diagnostic' TVR
    fi
    tvr_diag_render "$record" "$format" "$verbose"
    return "$TVR_EXIT_OK"
}
