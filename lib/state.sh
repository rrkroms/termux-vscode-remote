# lib/state.sh — strict versioned TSV persistence engine (docs/DATA_CONTRACTS.md).
#
# Trusted installed module (docs/STRUCTURE.md §5). State and configuration
# files are untrusted data parsed as text; nothing here is ever sourced,
# evaluated, or executed (AGENTS.md). The one storage format is versioned
# TAB-separated records with percent-encoded values .
#
# Grammar (docs/DATA_CONTRACTS.md §2):
#   - ASCII, LF endings, no BOM, no CR, no NUL, no other raw control bytes.
#   - Line 1 is the exact schema header: "<NAME><TAB>1".
#   - Records have an exact record name and exact field count per schema.
#   - No blank lines, comments, or unknown record types.
#   - Field values use the percent codec; allowed raw bytes inside values are
#     A-Z a-z 0-9 . _ / : @ + - ~ ; every other byte must be uppercase %HH.
#   - Decoded bytes must stay printable ASCII (0x20-0x7E): %00-%1F, %7F and
#     %80-%FF are rejected, so V1 values are ASCII after decoding.
#   - Writers use a same-directory temporary file and atomic rename; the old
#     file survives until the new file validates completely.
#
# All writers require the mutation lock to be held by this process when the
# target is a shared file (state.v1, ownership.v1). Unique-per-transaction
# manifest files are still written atomically but serialize by unique IDs.
# Logging (DATA_CONTRACTS §12) is deferred to the implementation stage+ (the accepted design rule note in
#).

# ---------------------------------------------------------------------------
# Schema headers (exact bytes; line 1 of every file).
# ---------------------------------------------------------------------------
TVR_HDR_CONFIG=$'TVR-CONFIG\t1'
TVR_HDR_STATE=$'TVR-STATE\t1'
TVR_HDR_OWNERSHIP=$'TVR-OWNERSHIP\t1'
TVR_HDR_TRANSACTION=$'TVR-TRANSACTION\t1'
TVR_HDR_BACKUP=$'TVR-BACKUP\t1'
TVR_HDR_LOCK_OWNER=$'TVR-LOCK-OWNER\t1'
TVR_HDR_LAUNCHER_PROFILE=$'TVR-LAUNCHER-PROFILE\t1'

# ---------------------------------------------------------------------------
# Failpoints (TESTING.md §10): env-gated checkpoints used only by the test
# suite. A failpoint can only fail the operation closed — never skip a safety
# step. Every branch returns non-zero; production runs never set TVR_FAILPOINT.
# ---------------------------------------------------------------------------
tvr_failpoint() {
    [ "${TVR_FAILPOINT:-}" = "$1" ]
}

# ---------------------------------------------------------------------------
# Storage roots (docs/CONFIGURATION.md §2; the accepted design rule fixed $HOME roots, XDG
# explicitly ignored). Optional root parameter gives tests injection without
# env-var redirection in production code.
# ---------------------------------------------------------------------------
tvr_state_root() {
    # No helper locals besides the nameref: the caller-chosen output name can
    # never collide with helper state.
    local -n __out=$1
    __out="${2:-$HOME/.local/state/tvr}"
}

# ---------------------------------------------------------------------------
# Small probed-utility helpers shared by state/backup/transaction code.
# ---------------------------------------------------------------------------

# tvr_sha256_file <path> <out-var> — hex digest from the probed sha256sum
# output format "<64hex>  <path>" (CONTEXT.md §12); parse from the start of
# the string, never by field position with awk over user paths.
tvr_sha256_file() {
    local -n __out=$2
    local __digest
    __digest=$(sha256sum -- "$1" 2>/dev/null) || return 1
    case $__digest in
        [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]*)
            __digest=${__digest%%[!0-9a-f]*}
            ;;
        *)
            return 1
            ;;
    esac
    [ "${#__digest}" -eq 64 ] || return 1
    __out=$__digest
}

# tvr_file_mode <path> <out-var> — 3-4 octal digits via probed stat -c.
tvr_file_mode() {
    local -n __out=$2
    local __oct
    __oct=$(stat -c '%a' -- "$1" 2>/dev/null) || return 1
    case $__oct in
        ''|*[!0-7]*) return 1 ;;
    esac
    [ "${#__oct}" -ge 3 ] && [ "${#__oct}" -le 4 ] || return 1
    __out=$__oct
}

# tvr_now_utc <out-var> — UTC timestamp in the §3 contract format.
tvr_now_utc() {
    local -n __out=$1
    local __ts
    __ts=$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null) || return 1
    tvr_valid_timestamp "$__ts" || return 1
    __out=$__ts
}

# tvr_same_dir_temp <dir> <prefix> <out-var> — mktemp inside the target
# directory (same-filesystem rename precondition), mode 600, cleanup
# registered so the entry-point EXIT trap removes it on abnormal exit.
# Internal variables carry the tvr_ prefix: the caller-chosen output name is
# assigned via printf -v and must never collide with a helper local.
tvr_same_dir_temp() {
    local -n __out=$3
    local __tmp
    [ -d "$1" ] || return 1
    __tmp=$(mktemp "$1/$2.XXXXXX" 2>/dev/null) || return 1
    chmod 600 -- "$__tmp" 2>/dev/null || { rm -f -- "$__tmp"; return 1; }
    tvr_register_cleanup "$__tmp"
    __out=$__tmp
}

# tvr_gen_id <TX|BK> <collision-dir> <out-var> — TX-YYYYMMDDTHHMMSSZ-<8hex>
# or BK-... per the §3 type table; 8 hex digits from Bash's SRANDOM (32-bit);
# regenerates on collision with the given directory's children.
# Naming convention: "__"-prefixed identifiers are reserved for helper
# internals. Callers must never pass a "__"-prefixed name as an out-var;
# helper internals must never assume the caller's out-var name. A violation
# surfaces as an unbound-variable error under `set -u` (tests catch it).
tvr_gen_id() {
    local -n __out=$3
    local g_id g_rand g_attempt g_ts
    # IDs use the compact contract form YYYYMMDDTHHMMSSZ (docs/DATA_CONTRACTS.md §3),
    # not the display timestamp format of tvr_now_utc.
    g_ts=$(date -u '+%Y%m%dT%H%M%SZ' 2>/dev/null) || return 1
    case $g_ts in
        [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z) ;;
        *) return 1 ;;
    esac
    for g_attempt in 1 2 3 4 5; do
        g_rand=$(printf '%08x' "$SRANDOM" 2>/dev/null) || return 1
        case $g_rand in
            [!0-9a-f]*) return 1 ;;
        esac
        g_id="${1}-${g_ts}-${g_rand}"
        if [ ! -e "$2/$g_id" ]; then
            __out=$g_id
            return 0
        fi
    done
    return 1
}

# ---------------------------------------------------------------------------
# Field type validators (docs/DATA_CONTRACTS.md §3). "-" is a schema-defined
# absent value accepted only where the schema says so; validators that accept
# it say so explicitly.
# ---------------------------------------------------------------------------
tvr_valid_bool() {
    case $1 in
        true|false) return 0 ;;
        *) return 1 ;;
    esac
}

tvr_valid_sha256() {
    case $1 in
        '-') return 0 ;;
        [0-9a-f]*) [ "${#1}" -eq 64 ] || return 1 ;;
        *) return 1 ;;
    esac
}

tvr_valid_mode() {
    case $1 in
        '-') return 0 ;;
        ''|*[!0-7]*) return 1 ;;
        *) [ "${#1}" -ge 3 ] && [ "${#1}" -le 4 ] ;;
    esac
}

tvr_valid_arch() {
    case $1 in
        aarch64) return 0 ;;
        unknown) return 0 ;;
        *) return 1 ;;
    esac
}

tvr_valid_timestamp() {
    # Shape check: YYYY-MM-DDTHH:MM:SSZ with numeric fields. Range sanity is
    # delegated to the writer (date -u output), not re-derived here.
    local ts=$1
    [ "${#ts}" -eq 20 ] || return 1
    case $ts in
        [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z) return 0 ;;
        *) return 1 ;;
    esac
}

tvr_valid_tx_id() {
    case $1 in
        TX-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) return 0 ;;
        *) return 1 ;;
    esac
}

tvr_valid_bk_id() {
    case $1 in
        BK-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) return 0 ;;
        *) return 1 ;;
    esac
}

tvr_valid_commit() {
    # Hexadecimal token; the exact length is the discovered server directory's
    # (docs/DATA_CONTRACTS.md §3), so only a sane hex-shape range is pinned.
    case $1 in
        '-') return 0 ;;
        [0-9a-f]*) [ "${#1}" -ge 8 ] && [ "${#1}" -le 64 ] || return 1 ;;
        *) return 1 ;;
    esac
}

tvr_valid_logical_path() {
    # Root-key allowlist plus safe relative path (§6): no leading slash, no
    # ".." or empty components. Root keys: HOME, PREFIX, VSCODE_SERVER,
    # TVR_CONFIG, TVR_STATE .
    local lp=$1 root rest comp
    case $lp in
        HOME:*) root=HOME rest=${lp#HOME:} ;;
        PREFIX:*) root=PREFIX rest=${lp#PREFIX:} ;;
        VSCODE_SERVER:*) root=VSCODE_SERVER rest=${lp#VSCODE_SERVER:} ;;
        TVR_CONFIG:*) root=TVR_CONFIG rest=${lp#TVR_CONFIG:} ;;
        TVR_STATE:*) root=TVR_STATE rest=${lp#TVR_STATE:} ;;
        *) return 1 ;;
    esac
    case $rest in
        ''|/*) return 1 ;;
        */..|..|*/../|../|*/*/../*) return 1 ;;
    esac
    local -   # save shell options; globbing must stay off while splitting
    set -f
    local IFS='/'
    for comp in $rest; do
        [ -n "$comp" ] || return 1
        [ "$comp" = '..' ] && return 1
        case $comp in
            [!A-Za-z0-9._@+-]*) return 1 ;;
        esac
    done
    return 0
}

# ---------------------------------------------------------------------------
# Percent codec (docs/DATA_CONTRACTS.md §2 rules 5-6). Operates byte-wise by
# forcing the C locale inside the functions; decoded values must remain
# printable ASCII (0x20-0x7E).
# ---------------------------------------------------------------------------

# tvr_codec_encode <raw> <out-var> — percent-encode every byte outside the
# allowed raw set; refuses bytes >= 0x80 (non-ASCII input is invalid for V1).
tvr_codec_encode() {
    local -n __out=$2
    local tvr_raw=$1 tvr_result='' tvr_ch tvr_i tvr_len tvr_byte
    tvr_len=${#tvr_raw}
    for ((tvr_i = 0; tvr_i < tvr_len; tvr_i++)); do
        tvr_ch=${tvr_raw:tvr_i:1}
        case $tvr_ch in
            [A-Za-z0-9._/:@+-~])
                tvr_result+=$tvr_ch
                ;;
            *)
                # Outside the allowed set: allowed only if it is a printable
                # ASCII byte (then %HH); anything else is refused.
                tvr_byte=$(LC_ALL=C printf '%d' "'$tvr_ch" 2>/dev/null) || return 1
                if [ "$tvr_byte" -lt 32 ] || [ "$tvr_byte" -gt 126 ]; then
                    return 1
                fi
                printf -v tvr_ch '%%%02X' "$tvr_byte"
                tvr_result+=$tvr_ch
                ;;
        esac
    done
    __out=$tvr_result
}

# tvr_codec_decode <encoded> <out-var> — decodes %HH; rejects lowercase
# escapes, incomplete escapes, and any decoded byte outside 0x20-0x7E
# (includes %00-%1F, %7F, %80-%FF).
# tvr_codec_decode_ok <encoded> — rc-only validity check (no output var).
tvr_codec_decode_ok() {
    local tvr_discard
    tvr_codec_decode "$1" tvr_discard
}

tvr_codec_decode() {
    local -n __out=$2
    local tvr_enc=$1 tvr_result='' tvr_ch tvr_hex tvr_val tvr_i tvr_len
    tvr_len=${#tvr_enc}
    for ((tvr_i = 0; tvr_i < tvr_len; tvr_i++)); do
        tvr_ch=${tvr_enc:tvr_i:1}
        if [ "$tvr_ch" = '%' ]; then
            # Need two more characters for %HH; anything less is incomplete.
            [ "$((tvr_i + 2))" -ge "$tvr_len" ] && return 1
            tvr_hex=${tvr_enc:tvr_i+1:2}
            case $tvr_hex in
                [0-9A-F][0-9A-F]) ;;
                *) return 1 ;;
            esac
            tvr_val=$((16#$tvr_hex))
            if [ "$tvr_val" -lt 32 ] || [ "$tvr_val" -gt 126 ]; then
                return 1
            fi
            printf -v tvr_ch '%b' "\\x$(printf '%02x' "$tvr_val")"
            tvr_i=$((tvr_i + 2))
        fi
        tvr_result+=$tvr_ch
    done
    __out=$tvr_result
}

# ---------------------------------------------------------------------------
# Raw-byte pre-scan (DATA_CONTRACTS §2 rule 1 + architect finding: Bash `read`
# cannot see NUL bytes, so a line-based parser alone is insufficient). Keeps
# TAB (0o11), LF (0o12) and printable ASCII 0x20-0x7E (0o40-0o176); anything
# else — NUL, CR, BOM, C0 controls, DEL, bytes >= 0x80 — fails the file.
# ---------------------------------------------------------------------------
tvr_state_raw_scan_ok() {
    local file=$1 bad
    bad=$(tr -d '\11\12\40-\176' < "$file" 2>/dev/null | wc -c | tr -d ' ')
    [ "$bad" = '0' ]
}

# ---------------------------------------------------------------------------
# Schema validation. One validator per schema, called per record line with
# fields already split exactly (pre-checks guarantee no TAB collapse).
# Each returns 0 when the record is valid for that schema.
# ---------------------------------------------------------------------------

# --- config.v1: setting<TAB>key<TAB>encoded-value (3 fields) ---
tvr_validate_config_record() {
    local key=$2 value_enc=$3 value
    case $key in
        log_level) ;;
        redact_exported_paths) ;;
        server_root_policy) ;;
        *) return 1 ;;
    esac
    tvr_codec_decode "$value_enc" value || return 1
    case $key in
        log_level)
            case $value in
                error|warn|info|debug) return 0 ;;
                *) return 1 ;;
            esac
            ;;
        redact_exported_paths)
            tvr_valid_bool "$value"
            ;;
        server_root_policy)
            [ "$value" = 'default' ]
            ;;
    esac
}

# --- state.v1: field<TAB>key<TAB>encoded-value (3 fields; 12 required keys,
#     exact enum sets per §5). The file-level key-set check lives in the
#     schema driver (tvr_state_validate_file). ---
TVR_STATE_REQUIRED_KEYS='tvr_version install_status package_format package_manager architecture runtime_status ssh_status server_status last_transaction_id last_doctor_utc ssh_session_result_utc ssh_session_result_dropin_sha256'

tvr_validate_state_record() {
    local key=$2 value_enc=$3 value
    case $key in
        tvr_version|glibc_version|patchelf_glibc_version|bash_version|package_source_uri|package_signer_fingerprint|glibc_loader_logical_path|kernel_release)
            tvr_codec_decode "$value_enc" value || return 1
            case $value in
                '-') return 0 ;;
                *) [ -n "$value" ] ;;
            esac
            ;;
        install_status)
            tvr_codec_decode "$value_enc" value
            case $value in
                not-installed|partial|installed|blocked|uninstalling) return 0 ;;
                *) return 1 ;;
            esac
            ;;
        package_format)
            tvr_codec_decode "$value_enc" value
            case $value in
                debian|pacman|unknown) return 0 ;;
                *) return 1 ;;
            esac
            ;;
        package_manager)
            tvr_codec_decode "$value_enc" value
            case $value in
                apt|pacman|unknown) return 0 ;;
                *) return 1 ;;
            esac
            ;;
        architecture)
            tvr_codec_decode "$value_enc" value
            tvr_valid_arch "$value"
            ;;
        runtime_status)
            tvr_codec_decode "$value_enc" value
            case $value in
                absent|partial|verified|unsupported|unknown) return 0 ;;
                *) return 1 ;;
            esac
            ;;
        ssh_status)
            tvr_codec_decode "$value_enc" value
            case $value in
                unconfigured|configured|config-valid-session-unverified|session-verified|session-failed|conflict|unknown) return 0 ;;
                *) return 1 ;;
            esac
            ;;
        server_status)
            tvr_codec_decode "$value_enc" value
            case $value in
                not-installed|pending|partially-patched|verified|unknown) return 0 ;;
                *) return 1 ;;
            esac
            ;;
        last_transaction_id)
            tvr_codec_decode "$value_enc" value
            case $value in
                '-') return 0 ;;
                *) tvr_valid_tx_id "$value" ;;
            esac
            ;;
        last_doctor_utc|ssh_session_result_utc)
            tvr_codec_decode "$value_enc" value
            case $value in
                '-') return 0 ;;
                *) tvr_valid_timestamp "$value" ;;
            esac
            ;;
        ssh_session_result_dropin_sha256)
            tvr_codec_decode "$value_enc" value
            tvr_valid_sha256 "$value"
            ;;
        runtime_source_id)
            tvr_codec_decode "$value_enc" value
            case $value in
                termux-glibc-apt|termux-pacman-gpkg|termux-pacman-gpkg-dev|pre-existing-unknown|none|-) return 0 ;;
                *) return 1 ;;
            esac
            ;;
        package_signature_status)
            tvr_codec_decode "$value_enc" value
            case $value in
                verified|failed|unknown|not-applicable|-) return 0 ;;
                *) return 1 ;;
            esac
            ;;
        android_api_level)
            tvr_codec_decode "$value_enc" value
            case $value in
                '-') return 0 ;;
                ''|*[!0-9]*) return 1 ;;
                *) return 0 ;;
            esac
            ;;
        *)
            return 1
            ;;
    esac
}

# --- ownership.v1: 11 fields (§6) ---
TVR_OWNERSHIP_STATUS_ENUM='active restored removed conflict'

tvr_validate_ownership_record() {
    local -a f=("$@") # record + 10 fields = 11 entries
    [ "${#f[@]}" -eq 11 ] || return 1
    tvr_codec_decode_ok "${f[1]}" || return 1
    local record_id=${f[1]} rtype=${f[2]} lp=${f[3]} owner=${f[4]} osha=${f[5]} msha=${f[6]} mbefore=${f[7]} mafter=${f[8]} txid=${f[9]} status=${f[10]}
    local decoded
    tvr_codec_decode "$record_id" decoded || return 1
    [ -n "$decoded" ] || return 1
    case $rtype in
        ssh-dropin|server-launcher|tvr-installed-file) ;;
        *) return 1 ;;
    esac
    tvr_codec_decode "$lp" decoded && tvr_valid_logical_path "$decoded" || return 1
    case $owner in
        tvr-created|adopted|microsoft-patched) ;;
        *) return 1 ;;
    esac
    tvr_valid_sha256 "$osha" || return 1
    tvr_valid_sha256 "$msha" || return 1
    tvr_valid_mode "$mbefore" || return 1
    tvr_valid_mode "$mafter" || return 1
    case $txid in
        '-') return 0 ;;
        *) tvr_valid_tx_id "$txid" ;;
    esac
    case $status in
        active|restored|removed|conflict) ;;
        *) return 1 ;;
    esac
    return 0
}

# --- transaction manifest.v1 (§7): meta 3 fields, target 11, step 6 ---
TVR_TX_META_REQUIRED_KEYS='transaction_id command created_utc tvr_version platform architecture package_effect approval final_state'
TVR_TX_META_OPTIONAL_KEYS='recovery_note'
TVR_TX_FINAL_STATE_ENUM='planned applying committed rolled-back partially-reverted aborted rollback-incomplete external-state-unknown'

tvr_validate_tx_meta_record() {
    local key=$2 value_enc=$3 value
    tvr_codec_decode "$value_enc" value || return 1
    case $key in
        transaction_id) tvr_valid_tx_id "$value" ;;
        command) [ -n "$value" ] ;;
        created_utc) tvr_valid_timestamp "$value" ;;
        tvr_version) [ -n "$value" ] ;;
        platform) case $value in '-'|termux|other) return 0 ;; *) return 1 ;; esac ;;
        architecture) tvr_valid_arch "$value" || [ "$value" = '-' ] ;;
        package_effect) case $value in none|index-refresh|install-or-dependency-change|unknown) return 0 ;; *) return 1 ;; esac ;;
        approval) case $value in pending|approved|declined|not-required) return 0 ;; *) return 1 ;; esac ;;
        final_state) case $value in planned|applying|committed|rolled-back|partially-reverted|aborted|rollback-incomplete|external-state-unknown) return 0 ;; *) return 1 ;; esac ;;
        recovery_note) case $value in '-'|*) [ -n "$value" ] ;; esac ;;
        *) return 1 ;;
    esac
}

tvr_validate_tx_target_record() {
    local -a f=("$@")
    [ "${#f[@]}" -eq 11 ] || return 1
    local decoded
    tvr_codec_decode "${f[1]}" decoded && [ -n "$decoded" ] || return 1 # target-id
    case ${f[2]} in
        ssh-dropin|server-launcher|tvr-installed-file|config-file) ;;
        *) return 1 ;;
    esac
    tvr_codec_decode "${f[3]}" decoded && tvr_valid_logical_path "$decoded" || return 1
    tvr_valid_sha256 "${f[4]}" || return 1 # pre-sha256 ('-' allowed for created files)
    tvr_valid_sha256 "${f[5]}" || return 1 # post-sha256 ('-' until known)
    tvr_valid_mode "${f[6]}" || return 1   # mode-before
    tvr_valid_mode "${f[7]}" || return 1   # mode-after
    case ${f[8]} in
        '-') return 0 ;;
        *) tvr_valid_bk_id "${f[8]}" ;;
    esac
    case ${f[9]} in
        pending|backed-up|applied|failed|skipped|unknown) ;;
        *) return 1 ;;
    esac
    case ${f[10]} in
        not-validated|passed|failed|skipped|unknown) ;;
        *) return 1 ;;
    esac
}

tvr_validate_tx_step_record() {
    local -a f=("$@")
    [ "${#f[@]}" -eq 6 ] || return 1
    case ${f[1]} in
        [0-9][0-9][0-9][0-9]) ;;
        *) return 1 ;;
    esac
    tvr_codec_decode_ok "${f[2]}" || return 1 # operation token
    [ -n "${f[2]}" ] || return 1
    case ${f[4]} in
        planned|started|succeeded|failed|skipped|unknown) ;;
        *) return 1 ;;
    esac
    case ${f[5]} in
        '-') return 0 ;;
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

# --- backup manifest.v1 (§8): one record, 10 fields ---
tvr_validate_backup_record() {
    local -a f=("$@")
    [ "${#f[@]}" -eq 10 ] || return 1
    tvr_valid_bk_id "${f[1]}" || return 1
    case ${f[2]} in
        ssh-dropin|server-launcher|tvr-installed-file|config-file) ;;
        *) return 1 ;;
    esac
    local decoded
    tvr_codec_decode "${f[3]}" decoded && tvr_valid_logical_path "$decoded" || return 1
    tvr_valid_sha256 "${f[4]}" || return 1
    tvr_valid_mode "${f[5]}" || return 1
    case ${f[6]} in
        ''|*[!0-9]*) return 1 ;;
    esac
    tvr_valid_tx_id "${f[7]}" || return 1
    tvr_valid_timestamp "${f[8]}" || return 1
    case ${f[9]} in
        verified) return 0 ;;
        unverified|failed) return 1 ;; # persisted manifests are verified only
        *) return 1 ;;
    esac
}

# --- lock owner.v1 (§11): one record, 8 fields ---
tvr_validate_lock_owner_record() {
    local -a f=("$@")
    [ "${#f[@]}" -eq 8 ] || return 1
    case ${f[1]} in
        ''|*[!0-9]*) return 1 ;;
    esac
    # start-identity: decimal token or '-'; boot-id: opaque token or '-'
    case ${f[2]} in
        '-'|[0-9]*) ;;
        *) return 1 ;;
    esac
    case ${f[3]} in
        '-') ;;
        '-'*) return 1 ;;
        [0-9a-f-]*) ;;
        *) return 1 ;;
    esac
    tvr_valid_timestamp "${f[4]}" || return 1
    case ${f[5]} in
        '-') ;;
        *) tvr_valid_tx_id "${f[5]}" || return 1 ;;
    esac
    [ -n "${f[6]}" ] || return 1 # tvr-version
    case ${f[7]} in
        install|runtime-install|ssh-configure|server-patch|server-restore|sync-apply|repair|rollback|uninstall|transaction) return 0 ;;
        *) return 1 ;;
    esac
}

# --- launcher profile (§9): field<TAB>key<TAB>encoded-value (3 fields) ---
tvr_validate_profile_record() {
    local key=$2 value_enc=$3 value
    tvr_codec_decode "$value_enc" value || return 1
    case $key in
        profile_id) [ -n "$value" ] ;;
        server_commit) tvr_valid_commit "$value" && [ "$value" != '-' ] ;;
        server_version) [ -n "$value" ] ;;
        launcher_relative_path) case $value in /*|'') return 1 ;; *) return 0 ;; esac ;;
        source_ref) [ -n "$value" ] ;;
        fixture_sha256) tvr_valid_sha256 "$value" && [ "$value" != '-' ] ;;
        fixture_mode) tvr_valid_mode "$value" && [ "$value" != '-' ] ;;
        root_anchor_id|insertion_anchor_id|patch_id) [ -n "$value" ] ;;
        profile_status) case $value in experimental|reviewed|enabled|retired) return 0 ;; *) return 1 ;; esac ;;
        *) return 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# Strict file reader (the one parse path every accessor must use).
# tvr_state_read <file> <schema-header-string> <schema-name> <out-records-file>
#
# Emits one line per record to <out-records-file> with fields joined by TAB
# (Bash cannot return arrays across functions; STRUCTURE §5). Performs, in
# order: raw-byte pre-scan, header equality, per-record structural checks
# (no leading/trailing/double TAB), exact field counts, per-field codec and
# schema validation, duplicate-key/ID rejection, required-key/key-set checks.
# Returns non-zero on any violation. Return-code taxonomy (internal only):
# 2 missing/unreadable, 3 raw bytes, 4 header, 5 blank, 6 TAB structure,
# 7 empty, 9 field count, 10 schema, 11 duplicate, 12 extra records,
# 13 unknown schema name, 14 missing required keys, 15 missing trailing LF.
# Callers map these to API_SPEC §7 exit codes (state files → 8); the raw
# numbers are never surfaced to CLI callers.
# ---------------------------------------------------------------------------
tvr_state_read() {
    local file=$1 want_header=$2 schema=$3 records_out=$4
    [ -f "$file" ] || return 2
    [ -r "$file" ] || return 2

    tvr_state_raw_scan_ok "$file" || return 3
    # Trailing-LF rule (DATA_CONTRACTS §2 rule 6): the last byte must be LF.
    [ "$(tail -c 1 -- "$file" 2>/dev/null | wc -l | tr -d ' ')" = '1' ] || return 15

    local header line first=1
    # Structural pass: validate every raw line before any IFS-based split.
    while IFS= read -r line || [ -n "$line" ]; do
        if [ "$first" -eq 1 ]; then
            [ "$line" = "$want_header" ] || return 4
            first=0
            continue
        fi
        [ -n "$line" ] || return 5                      # blank line
        case $line in
            $'\t'*|*'
'*) return 6 ;;                              # leading TAB (or stray LF)
        esac
        case $line in
            *$'\t') return 6 ;;                         # trailing TAB
            *$'\t\t'*) return 6 ;;                      # adjacent TABs
        esac
    done < "$file"
    [ "$first" -eq 0 ] || return 7                      # empty file

    # Parse pass: exact split + schema validation + duplicate detection.
    local -A seen_keys=() seen_ids=()
    local -a f
    local rc=0 count=0
    : > "$records_out" || return 8
    while IFS= read -r line || [ -n "$line" ]; do
        if [ "$first" -eq 0 ] && [ "$line" = "$want_header" ]; then
            : # header already consumed below
        fi
        count=$((count + 1))
        if [ "$count" -eq 1 ]; then
            continue # header line (already validated structurally)
        fi
        local IFS=$'\t'
        read -r -a f <<< "$line"
        IFS=$' 	
'
        local record_name=${f[0]}
        case $schema in
            config|state|profile)
                [ "${#f[@]}" -eq 3 ] || { rc=9; break; }
                local key=${f[1]}
                case $schema in
                    config)   tvr_validate_config_record "${f[@]}" || { rc=10; break; } ;;
                    state)    tvr_validate_state_record "${f[@]}" || { rc=10; break; } ;;
                    profile)  tvr_validate_profile_record "${f[@]}" || { rc=10; break; } ;;
                esac
                if [ -n "${seen_keys[$key]:-}" ]; then rc=11; break; fi
                seen_keys[$key]=1
                ;;
            ownership)
                [ "${#f[@]}" -eq 11 ] || { rc=9; break; }
                tvr_validate_ownership_record "${f[@]}" || { rc=10; break; }
                if [ -n "${seen_ids[${f[1]}]:-}" ]; then rc=11; break; fi
                seen_ids[${f[1]}]=1
                ;;
            transaction)
                case $record_name in
                    meta)
                        [ "${#f[@]}" -eq 3 ] || { rc=9; break; }
                        tvr_validate_tx_meta_record "${f[@]}" || { rc=10; break; }
                        if [ -n "${seen_keys[${f[1]}]:-}" ]; then rc=11; break; fi
                        seen_keys[${f[1]}]=1
                        ;;
                    target)
                        [ "${#f[@]}" -eq 11 ] || { rc=9; break; }
                        tvr_validate_tx_target_record "${f[@]}" || { rc=10; break; }
                        if [ -n "${seen_ids[${f[1]}]:-}" ]; then rc=11; break; fi
                        seen_ids[${f[1]}]=1
                        ;;
                    step)
                        [ "${#f[@]}" -eq 6 ] || { rc=9; break; }
                        tvr_validate_tx_step_record "${f[@]}" || { rc=10; break; }
                        ;;
                    *) { rc=10; break; } ;;
                esac
                ;;
            backup)
                [ "$count" -eq 2 ] || { rc=12; break; }     # exactly one record
                [ "${#f[@]}" -eq 10 ] || { rc=9; break; }
                tvr_validate_backup_record "${f[@]}" || { rc=10; break; }
                ;;
            lock-owner)
                [ "$count" -eq 2 ] || { rc=12; break; }     # exactly one record
                [ "${#f[@]}" -eq 8 ] || { rc=9; break; }
                tvr_validate_lock_owner_record "${f[@]}" || { rc=10; break; }
                ;;
            *)
                rc=13
                break
                ;;
        esac
        printf '%s\n' "$line" >> "$records_out" || { rc=8; break; }
    done < "$file"
    [ "$rc" -eq 0 ] || return "$rc"

    # Schema-level completeness checks.
    case $schema in
        state)
            local key required missing=0
            for required in $TVR_STATE_REQUIRED_KEYS; do
                [ -n "${seen_keys[$required]:-}" ] || missing=1
            done
            [ "$missing" -eq 0 ] || return 14
            ;;
        transaction)
            local key2 required2
            for required2 in $TVR_TX_META_REQUIRED_KEYS; do
                [ -n "${seen_keys[$required2]:-}" ] || return 14
            done
            ;;
        config|ownership|profile|backup|lock-owner)
            : # header-only files are valid for these schemas
            ;;
    esac
    return 0
}

# ---------------------------------------------------------------------------
# tvr_state_get <file> <schema-header> <schema-name> <key> <out-var>
# Strict FULL read (never a key-line grep — duplicates/unknowns elsewhere
# must fail), then decoded lookup. rc 1 = key absent; rc >= 8 = integrity.
# ---------------------------------------------------------------------------
tvr_state_get() {
    local -n __out=$5
    # Function-scoped IFS: the record lookup splits on TAB, and a global
    # IFS assignment here would leak $'\t' into the caller's process and
    # silently break every later whitespace split (found by the the implementation stage
    # test suite; the accepted design rule discipline).
    local IFS=$'\t'
    local __file=$1 __header=$2 __schema=$3 __key=$4
    local __tmp
    __tmp=$(mktemp "${TMPDIR:-/tmp}/tvr-state-get.XXXXXX") || return 1
    tvr_register_cleanup "$__tmp"
    tvr_state_read "$__file" "$__header" "$__schema" "$__tmp"
    local __rc=$?
    [ "$__rc" -eq 0 ] || return "$__rc"
    local __line
    while IFS= read -r __line; do
        local -a __f
        read -r -a __f <<< "$__line"
        if [ "${__f[1]}" = "$__key" ]; then
            local __decoded
            tvr_codec_decode "${__f[2]}" __decoded || return 8
            __out=$__decoded
            return 0
        fi
    done < "$__tmp"
    return 1
}

# ---------------------------------------------------------------------------
# Atomic writer (docs/DATA_CONTRACTS.md §2 rule 10).
# tvr_state_write_atomic <target> <records-file> <schema-header> <schema-name>
# Records-file must already contain the complete record set (no header).
# Validates the assembled temp file completely, preserves an existing
# target's mode (new files: 600), then renames. Old file survives until
# validation succeeds. Refuses a symlink target.
# ---------------------------------------------------------------------------
tvr_state_write_atomic() {
    local target=$1 records=$2 header=$3 schema=$4
    tvr_failpoint write_entry && return 9
    [ -f "$records" ] || return 2
    if [ -L "$target" ]; then
        return 5
    fi
    local dir
    dir=$(dirname -- "$target") || return 2
    [ -d "$dir" ] || return 2

    # Assemble the complete file in a same-directory temp.
    local tmp
    tvr_same_dir_temp "$dir" '.tvr-write' tmp || return 2
    { printf '%s\n' "$header"; cat -- "$records"; } > "$tmp" || return 2
    tvr_failpoint before_validate && { rm -f -- "$tmp"; return 9; }

    # Validate the complete assembled file before it can replace anything.
    local check
    check=$(mktemp "${TMPDIR:-/tmp}/tvr-state-check.XXXXXX") || return 2
    tvr_register_cleanup "$check"
    tvr_state_read "$tmp" "$header" "$schema" "$check"
    local vrc=$?
    [ "$vrc" -eq 0 ] || { rm -f -- "$tmp"; return "$vrc"; }

    # Preserve the existing mode; new files are owner-only.
    local mode
    if [ -f "$target" ]; then
        tvr_file_mode "$target" mode || mode='600'
    else
        mode='600'
    fi
    chmod "$mode" -- "$tmp" 2>/dev/null || { rm -f -- "$tmp"; return 1; }

    tvr_failpoint before_rename && { rm -f -- "$tmp"; return 9; }
    mv -f -- "$tmp" "$target" || { rm -f -- "$tmp"; return 1; }
    tvr_failpoint after_rename && return 9
    return 0
}

# ---------------------------------------------------------------------------
# tvr_logical_path_resolve <logical-path> <out-var>
# Resolves an allowlisted root key + relative path to a real path, with
# containment verification (no traversal/symlink escape at the string level;
# callers re-check the filesystem).
# ---------------------------------------------------------------------------
tvr_logical_path_resolve() {
    local -n __out=$2
    local __lp=$1 __root __rest
    tvr_valid_logical_path "$__lp" || return 1
    __root=${__lp%%:*}
    __rest=${__lp#*:}
    case $__root in
        HOME)          __root="$HOME" ;;
        PREFIX)        __root="${PREFIX:-}" ;;
        # The server root is the commit-parent directory: Microsoft's layout
        # is $HOME/.vscode-server/bin/<commit>/... so the documented launcher
        # path VSCODE_SERVER:<commit>/bin/code-server-linux.sh (DATA_CONTRACTS
        # §6 example) resolves to the real installed location.
        VSCODE_SERVER) __root="$HOME/.vscode-server/bin" ;;
        TVR_CONFIG)    __root="$HOME/.config/tvr" ;;
        TVR_STATE)     tvr_state_root __root ;;
    esac
    [ -n "$__root" ] || return 1
    case $__root in
        */) __root=${__root%/} ;;
    esac
    __out="$__root/$__rest"
    return 0
}
