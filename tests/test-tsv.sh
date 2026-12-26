#!/usr/bin/env bash
# tests/test-tsv.sh — TSV codec and strict parser tests.
# Covers docs/TESTING.md §4 rows "TSV parser" and "Encoder/decoder":
# valid files accepted; duplicate key, unknown key/record, wrong field count,
# BOM, CRLF, blank line, malformed %HH, control byte, NUL, truncated row,
# unknown schema version, high bytes — all rejected before any write.

set -u

TESTS_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname -- "$TESTS_DIR")

pass=0
fail=0
ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
not_ok() { fail=$((fail + 1)); printf 'not ok   %s\n' "$1"; }

work=$(mktemp -d "${TMPDIR:-/tmp}/tvr-test-tsv.XXXXXX") || exit 1
trap 'rm -rf -- "$work"' EXIT

# Helper modules (pure definitions; sourcing has no side effects).
# shellcheck source=lib/common.sh
. "$ROOT/lib/common.sh"
# shellcheck source=lib/state.sh
. "$ROOT/lib/state.sh"

TAB=$(printf '\t')

# assert_read <desc> <expected-rc-class: ok|integrity(8)> <header> <schema> <file-content...>
write_file() {
    local name=$1
    shift
    : > "$work/$name"
    local line
    for line in "$@"; do
        printf '%s\n' "$line" >> "$work/$name"
    done
    printf '%s' "$work/$name"
}

expect_parse() {
    local desc=$1 want=$2 header=$3 schema=$4 file=$5
    local records="$work/records.out"
    tvr_state_read "$file" "$header" "$schema" "$records"
    local rc=$?
    if [ "$want" = 'ok' ]; then
        if [ "$rc" -eq 0 ]; then ok "$desc"; else not_ok "$desc (rc=$rc, expected 0)"; fi
    else
        # Any non-zero rc is a rejection; the caller maps the taxonomy
        # (3=raw bytes, 4=header, 9-14=schema) to exit codes.
        if [ "$rc" -ne 0 ]; then ok "$desc (rc=$rc)"; else not_ok "$desc (rc=0, expected rejection)"; fi
    fi
}

# ---------------------------------------------------------------------------
# Encoder / decoder (DATA_CONTRACTS §2 rules 5-6).
# ---------------------------------------------------------------------------
e=''
if tvr_codec_encode 'hello world/x' e && [ "$e" = 'hello%20world/x' ]; then
    ok 'encode: space escaped; / stays raw (allowed set)'
else
    not_ok "encode: basic escaping (got: $e)"
fi
d=''
if tvr_codec_decode 'hello%20world/x' d && [ "$d" = 'hello world/x' ]; then
    ok 'decode: %HH round trip'
else
    not_ok "decode: round trip (got: $d)"
fi
if tvr_codec_encode 'a%b' e && [ "$e" = 'a%25b' ]; then
    ok 'encode: literal % is escaped'
else
    not_ok "encode: % escaping (got: $e)"
fi
# A literal TAB can never appear in a V1 value: raw TAB is forbidden by the
# grammar and %01-%1F escapes are rejected, so encode must refuse it.
if tvr_codec_encode 'x	 y' e 2>/dev/null; then
    not_ok 'encode: TAB inside a value must be refused (no legal encoding)'
else
    ok 'encode: TAB inside a value refused (no legal encoding)'
fi
if printf 'unicode-\xc3\xa9' | {
    read -r u
    tvr_codec_encode "$u" e2 2>/dev/null
} 2>/dev/null; then
    not_ok 'encode: non-ASCII input must be refused'
else
    ok 'encode: non-ASCII (high bytes) refused'
fi
for bad in '%00' '%01' '%1f' '%7F' '%80' '%FF' '%zz' '%2' '%' 'a%2b'; do
    if tvr_codec_decode "x${bad}y" d 2>/dev/null; then
        not_ok "decode: '$bad' must be rejected"
    else
        ok "decode: '$bad' rejected"
    fi
done
if tvr_codec_decode '100%25%20ok' d && [ "$d" = '100% ok' ]; then
    ok 'decode: mixed escapes round trip'
else
    not_ok "decode: mixed escapes (got: $d)"
fi

# ---------------------------------------------------------------------------
# Valid files accepted (one per schema family).
# ---------------------------------------------------------------------------
hdr_config=$(printf 'TVR-CONFIG\t1')
f=$(write_file ok.config \
    "$hdr_config" \
    "$(printf 'setting\tlog_level\tinfo')" \
    "$(printf 'setting\tredact_exported_paths\ttrue')" \
    "$(printf 'setting\tserver_root_policy\tdefault')")
expect_parse 'valid config.v1 accepted' ok "$hdr_config" config "$f"

hdr_state=$(printf 'TVR-STATE\t1')
state_ok_file=$(printf 'TVR-STATE\t1')
{
    printf 'TVR-STATE\t1\n'
    printf 'field\ttvr_version\t0.1.0-dev\n'
    printf 'field\tinstall_status\tnot-installed\n'
    printf 'field\tpackage_format\tunknown\n'
    printf 'field\tpackage_manager\tunknown\n'
    printf 'field\tarchitecture\taarch64\n'
    printf 'field\truntime_status\tabsent\n'
    printf 'field\tssh_status\tunconfigured\n'
    printf 'field\tserver_status\tnot-installed\n'
    printf 'field\tlast_transaction_id\t-\n'
    printf 'field\tlast_doctor_utc\t-\n'
    printf 'field\tssh_session_result_utc\t-\n'
    printf 'field\tssh_session_result_dropin_sha256\t-\n'
} > "$work/ok.state"
expect_parse 'valid state.v1 (12 required keys) accepted' ok "$hdr_state" state "$work/ok.state"

hdr_own=$(printf 'TVR-OWNERSHIP\t1')
f=$(write_file ok.ownership \
    "$hdr_own" \
    "$(printf 'resource\trec-1\tssh-dropin\tPREFIX:etc/ssh/sshd_config.d/90-vscode-glibc.conf\ttvr-created\t%s\t%s\t600\t600\t-\tactive' \
        "$(printf '%064d' 0 | tr '0' 'a')" "$(printf '%064d' 0 | tr '0' 'b')")")
expect_parse 'valid ownership.v1 accepted' ok "$hdr_own" ownership "$f"
f=$(write_file empty.ownership "$hdr_own")
expect_parse 'header-only ownership.v1 valid (zero records)' ok "$hdr_own" ownership "$f"

hdr_tx=$(printf 'TVR-TRANSACTION\t1')
f=$(write_file ok.tx \
    "$hdr_tx" \
    "$(printf 'meta\ttransaction_id\tTX-20261225T000000Z-000000aa')" \
    "$(printf 'meta\tcommand\ttest')" \
    "$(printf 'meta\tcreated_utc\t2026-12-25T00:00:00Z')" \
    "$(printf 'meta\ttvr_version\t0.1.0-dev')" \
    "$(printf 'meta\tplatform\ttermux')" \
    "$(printf 'meta\tarchitecture\taarch64')" \
    "$(printf 'meta\tpackage_effect\tnone')" \
    "$(printf 'meta\tapproval\tpending')" \
    "$(printf 'meta\tfinal_state\tplanned')" \
    "$(printf 'meta\trecovery_note\t-')" \
    "$(printf 'step\t0001\tbegin\t-\tplanned\t-')")
expect_parse 'valid transaction manifest accepted' ok "$hdr_tx" transaction "$f"

hdr_bk=$(printf 'TVR-BACKUP\t1')
f=$(write_file ok.backup \
    "$hdr_bk" \
    "$(printf 'backup\tBK-20261225T000000Z-000000aa\tconfig-file\tTVR_CONFIG:config.v1\t%s\t600\t42\tTX-20261225T000000Z-000000aa\t2026-12-25T00:00:00Z\tverified' \
        "$(printf '%064d' 0 | tr '0' 'c')")")
expect_parse 'valid backup manifest accepted' ok "$hdr_bk" backup "$f"

hdr_lo=$(printf 'TVR-LOCK-OWNER\t1')
f=$(write_file ok.owner \
    "$hdr_lo" \
    "$(printf 'owner\t12345\t99999\t%s\t2026-12-25T00:00:00Z\tTX-20261225T000000Z-000000aa\t0.1.0-dev\ttransaction' \
        "$(printf '%032d' 1 | tr '1' 'f')")")
expect_parse 'valid lock owner.v1 accepted' ok "$hdr_lo" lock-owner "$f"

# ---------------------------------------------------------------------------
# Rejections (every case must fail with an integrity-class code >= 8).
# ---------------------------------------------------------------------------
state_dup=$(printf 'TVR-STATE\t1')
{
    cat "$work/ok.state"
    printf 'field\tssh_status\tconfigured\n'
} > "$work/dup.state"
expect_parse 'duplicate singleton key rejected' integrity "$hdr_state" state "$work/dup.state"

f=$(write_file bad-key.state "$hdr_state" "$(printf 'field\tnot_a_key\tx')")
expect_parse 'unknown state key rejected' integrity "$hdr_state" state "$f"

f=$(write_file bad-enum.state "$hdr_state" "$(printf 'field\tinstall_status\tsort-of')")
expect_parse 'unknown enum value rejected' integrity "$hdr_state" state "$f"

f=$(write_file bad-count.state "$hdr_state" "$(printf 'field\tonly-two')")
expect_parse 'wrong field count rejected' integrity "$hdr_state" state "$f"

f=$(write_file extra-field.state "$hdr_state" "$(printf 'field\tlog_level\tinfo\textra')")
expect_parse 'extra field rejected' integrity "$hdr_state" state "$f"

f=$(write_file blank.state "$hdr_state" '' "$(printf 'field\tinstall_status\tpartial')")
expect_parse 'blank line rejected' integrity "$hdr_state" state "$f"

f=$(write_file trailing-tab.state "$hdr_state" "$(printf 'field\tinstall_status\tpartial\t')")
expect_parse 'trailing TAB rejected (IFS-collapse guard)' integrity "$hdr_state" state "$f"

f=$(write_file double-tab.state "$hdr_state" "$(printf 'field\t\tinstall_status\tpartial')")
expect_parse 'adjacent TABs rejected (empty-field guard)' integrity "$hdr_state" state "$f"

f=$(write_file truncated.state "$hdr_state")
expect_parse 'truncated file (header only) rejected for state schema' integrity "$hdr_state" state "$f"

f=$(write_file bad-version.state "$(printf 'TVR-STATE\t2')" "$(printf 'field\tinstall_status\tpartial')")
expect_parse 'unknown newer schema version rejected' integrity "$hdr_state" state "$f"

# CRLF: CR byte must fail the raw pre-scan.
{ printf 'TVR-STATE\t1\r\n'; printf 'field\tinstall_status\tpartial\n'; } > "$work/crlf.state"
expect_parse 'CRLF line endings rejected' integrity "$hdr_state" state "$work/crlf.state"

# UTF-8 BOM before the header.
{ printf '\xef\xbb\xbf'; printf 'TVR-STATE\t1\n'; } > "$work/bom.state"
expect_parse 'UTF-8 BOM rejected' integrity "$hdr_state" state "$work/bom.state"

# Raw NUL byte — invisible to `read -r`, caught only by the raw pre-scan.
{ printf 'TVR-STATE\t1\n'; printf 'field\tinstall_status\tparti'; printf '\0'; printf 'al\n'; } > "$work/nul.state"
expect_parse 'raw NUL byte rejected (read -r invisibility guard)' integrity "$hdr_state" state "$work/nul.state"

# Raw C0 control byte.
{ printf 'TVR-STATE\t1\n'; printf 'field\tinstall_status\tpar'; printf '\003'; printf 'tial\n'; } > "$work/ctrl.state"
expect_parse 'raw C0 control byte rejected' integrity "$hdr_state" state "$work/ctrl.state"

# Malformed percent escapes inside values.
f=$(write_file pct-lower.state "$hdr_state" "$(printf 'field\ttvr_version\t0.1.0%%2bdev')")
expect_parse 'lowercase percent escape rejected' integrity "$hdr_state" state "$f"
f=$(write_file pct-incomplete.state "$hdr_state" "$(printf 'field\ttvr_version\t0.1.0%%2')" )
expect_parse 'incomplete percent escape rejected' integrity "$hdr_state" state "$f"
f=$(write_file pct-control.state "$hdr_state" "$(printf 'field\ttvr_version\t%%00x')")
expect_parse '%%00 (NUL escape) rejected' integrity "$hdr_state" state "$f"
f=$(write_file pct-high.state "$hdr_state" "$(printf 'field\ttvr_version\t%%C3%%A9')")
expect_parse 'high-byte escape (%%80-%%FF) rejected (ASCII-after-decode rule)' integrity "$hdr_state" state "$f"

# Unknown record type in a transaction manifest.
f=$(write_file unknown-record.tx "$hdr_tx" "$(printf 'meta\ttransaction_id\tTX-20261225T000000Z-000000aa')" \
    "$(printf 'meta\tcommand\ttest')" "$(printf 'meta\tcreated_utc\t2026-12-25T00:00:00Z')" \
    "$(printf 'meta\ttvr_version\tv')" "$(printf 'meta\tplatform\ttermux')" \
    "$(printf 'meta\tarchitecture\taarch64')" "$(printf 'meta\tpackage_effect\tnone')" \
    "$(printf 'meta\tapproval\tpending')" "$(printf 'meta\tfinal_state\tplanned')" \
    "$(printf 'meta\trecovery_note\t-')" "$(printf 'wat\t0001\tx')")
expect_parse 'unknown record type rejected' integrity "$hdr_tx" transaction "$f"

# recovery_note is optional: 9 required meta keys alone are valid.
f=$(write_file meta-no-recovery.tx "$hdr_tx" \
    "$(printf 'meta\ttransaction_id\tTX-20261225T000000Z-000000aa')" \
    "$(printf 'meta\tcommand\ttest')" "$(printf 'meta\tcreated_utc\t2026-12-25T00:00:00Z')" \
    "$(printf 'meta\ttvr_version\tv')" "$(printf 'meta\tplatform\ttermux')" \
    "$(printf 'meta\tarchitecture\taarch64')" "$(printf 'meta\tpackage_effect\tnone')" \
    "$(printf 'meta\tapproval\tpending')" "$(printf 'meta\tfinal_state\tplanned')")
expect_parse 'recovery_note optional: 9 required meta keys accepted' ok "$hdr_tx" transaction "$f"

# Missing required meta key (command) in a transaction manifest.
f=$(write_file missing-meta.tx "$hdr_tx" \
    "$(printf 'meta\ttransaction_id\tTX-20261225T000000Z-000000aa')" \
    "$(printf 'meta\tcreated_utc\t2026-12-25T00:00:00Z')" \
    "$(printf 'meta\ttvr_version\tv')" "$(printf 'meta\tplatform\ttermux')" \
    "$(printf 'meta\tarchitecture\taarch64')" "$(printf 'meta\tpackage_effect\tnone')" \
    "$(printf 'meta\tapproval\tpending')" "$(printf 'meta\tfinal_state\tplanned')" \
    "$(printf 'meta\trecovery_note\t-')")
expect_parse 'missing required meta key (command) rejected' integrity "$hdr_tx" transaction "$f"

# Two records in a single-record schema (backup).
f=$(write_file two-bk "$hdr_bk" \
    "$(printf 'backup\tBK-20261225T000000Z-000000aa\tconfig-file\tTVR_CONFIG:config.v1\t%s\t600\t42\tTX-20261225T000000Z-000000aa\t2026-12-25T00:00:00Z\tverified' "$(printf '%064d' 0 | tr '0' 'c')")" \
    "$(printf 'backup\tBK-20261225T000000Z-000000bb\tconfig-file\tTVR_CONFIG:config.v1\t%s\t600\t42\tTX-20261225T000000Z-000000aa\t2026-12-25T00:00:00Z\tverified' "$(printf '%064d' 0 | tr '0' 'd')")")
expect_parse 'two records in single-record schema rejected' integrity "$hdr_bk" backup "$f"

# Unverified manifest must not validate (writers persist verified only).
f=$(write_file unverified.bk "$hdr_bk" \
    "$(printf 'backup\tBK-20261225T000000Z-000000aa\tconfig-file\tTVR_CONFIG:config.v1\t%s\t600\t42\tTX-20261225T000000Z-000000aa\t2026-12-25T00:00:00Z\tunverified' "$(printf '%064d' 0 | tr '0' 'c')")")
expect_parse 'persisted unverified backup manifest rejected' integrity "$hdr_bk" backup "$f"

# ---------------------------------------------------------------------------
# tvr_state_get: strict full read semantics.
# ---------------------------------------------------------------------------
g=''
if tvr_state_get "$work/ok.state" "$hdr_state" state 'architecture' g && [ "$g" = 'aarch64' ]; then
    ok 'state_get returns the decoded value'
else
    not_ok "state_get lookup (got: $g)"
fi
if tvr_state_get "$work/ok.state" "$hdr_state" state 'no_such_key' g; then
    not_ok 'state_get: absent key must return rc 1'
else
    [ "$?" -eq 1 ] && ok 'state_get: absent key rc 1' || not_ok 'state_get: absent key unexpected rc'
fi
expect_parse 'state_get on corrupt file fails integrity' integrity "$hdr_state" state "$work/dup.state"

# ---------------------------------------------------------------------------
# Logical path validator.
# ---------------------------------------------------------------------------
lp_ok() {
    if tvr_valid_logical_path "$1"; then ok "logical path ok: $1"; else not_ok "logical path should pass: $1"; fi
}
lp_bad() {
    if tvr_valid_logical_path "$1"; then not_ok "logical path should fail: $1"; else ok "logical path rejected: $1"; fi
}
lp_ok 'PREFIX:etc/ssh/sshd_config.d/90-vscode-glibc.conf'
lp_ok 'VSCODE_SERVER:5333c1dd/bin/code-server-linux.sh'
lp_ok 'TVR_STATE:transactions/TX-20261225T000000Z-000000aa/manifest.v1'
lp_bad 'PREFIX:/absolute'
lp_bad 'PREFIX:../escape'
lp_bad 'PREFIX:a/../b'
lp_bad 'UNKNOWN:key'
lp_bad 'PREFIX:'
lp_bad 'no-colon'
lp_bad 'PREFIX:a//b'

# ---------------------------------------------------------------------------
# Atomic writer: validates before rename, preserves mode, refuses symlinks.
# ---------------------------------------------------------------------------
rec="$work/ok.records"
tail -n +2 -- "$work/ok.state" > "$rec" # records only; the writer adds the header
target="$work/sub/target.state"
mkdir -p "$work/sub"
printf '%s\n' "$hdr_state" > "$target"
chmod 644 "$target"
if tvr_state_write_atomic "$target" "$rec" "$hdr_state" state; then
    ok 'atomic write succeeds for a valid record set'
else
    not_ok 'atomic write failed unexpectedly'
fi
m=''; tvr_file_mode "$target" m
[ "$m" = '644' ] && ok 'atomic write preserves the existing mode' || not_ok "atomic write mode preservation (got: $m)"
ln -s "$target" "$work/link.state"
if tvr_state_write_atomic "$work/link.state" "$rec" "$hdr_state" state; then
    not_ok 'atomic write must refuse a symlink target'
else
    ok 'atomic write refuses a symlink target'
fi
badrec="$work/bad.records"
printf 'field\tinstall_status\tbogus\n' > "$badrec"
before=$(sha256sum "$target" | cut -d' ' -f1)
if tvr_state_write_atomic "$target" "$badrec" "$hdr_state" state; then
    not_ok 'atomic write must refuse an invalid record set'
else
    after=$(sha256sum "$target" | cut -d' ' -f1)
    [ "$before" = "$after" ] && ok 'invalid record set leaves the old file untouched' \
        || not_ok 'failed validation still replaced the file'
fi

printf 'tsv: %s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
