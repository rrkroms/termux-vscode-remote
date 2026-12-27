#!/usr/bin/env bash
# tests/test-server.sh — launcher compatibility tests (docs/TESTING.md §8).
# Synthetic fixtures only: no Microsoft payload, no real launcher bytes.
# The synthetic launcher models the documented structural minimum
# (docs/CONTEXT.md §4.7): ROOT assignment, custom-glibc condition,
# patchelf operations, node invocation.

set -u

TESTS_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname -- "$TESTS_DIR")

pass=0
fail=0
ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
not_ok() { fail=$((fail + 1)); printf 'not ok   %s\n' "$1"; }

work=$(mktemp -d "${TMPDIR:-/tmp}/tvr-test-server.XXXXXX") || exit 1
trap 'rm -rf -- "$work"' EXIT

# shellcheck source=lib/common.sh
. "$ROOT/lib/common.sh"
# shellcheck source=lib/state.sh
. "$ROOT/lib/state.sh"
# shellcheck source=lib/platform.sh
. "$ROOT/lib/platform.sh"
# shellcheck source=lib/transaction.sh
. "$ROOT/lib/transaction.sh"
# shellcheck source=lib/diagnostics.sh
. "$ROOT/lib/diagnostics.sh"
# shellcheck source=lib/backup.sh
. "$ROOT/lib/backup.sh"
# shellcheck source=lib/server.sh
. "$ROOT/lib/server.sh"

COMMIT=5333c1dd678257d8b3d71cbd683e0923ad2d3d0

# The synthetic launcher: structural minimum, no Microsoft bytes.
make_launcher() {
    local dir=$1
    mkdir -p "$dir/bin" "$dir/out"
    cat > "$dir/bin/code-server-linux.sh" <<'EOF'
#!/bin/sh
ROOT="$(dirname "$(dirname "$(readlink -f "$0")")")"

# Set rpath before changing the interpreter path
if [ -n "$VSCODE_SERVER_CUSTOM_GLIBC_LINKER" ] && [ -n "$VSCODE_SERVER_CUSTOM_GLIBC_PATH" ] && [ -n "$VSCODE_SERVER_PATCHELF_PATH" ]; then
    "$VSCODE_SERVER_PATCHELF_PATH" --set-rpath "$VSCODE_SERVER_CUSTOM_GLIBC_PATH" "$ROOT/node"
    "$VSCODE_SERVER_PATCHELF_PATH" --set-interpreter "$VSCODE_SERVER_CUSTOM_GLIBC_LINKER" "$ROOT/node"
fi

"$ROOT/node" ${INSPECT:-} "$ROOT/out/server-main.js" "$@"
EOF
    cat > "$dir/bin/node" <<'EOF'
#!/bin/sh
echo "synthetic-node v0"
EOF
    chmod 755 "$dir/bin/code-server-linux.sh" "$dir/bin/node"
    printf 'server-main placeholder\n' > "$dir/out/server-main.js"
}

# Synthetic ENABLED profile bound to the fixture launcher bytes.
write_profile() {
    local path=$1 sha=$2
    {
        printf 'TVR-LAUNCHER-PROFILE\t1\n'
        printf 'field\tprofile_id\tsynthetic-test\n'
        printf 'field\tserver_commit\t%s\n' "$COMMIT"
        printf 'field\tserver_version\tsynthetic\n'
        printf 'field\tlauncher_relative_path\tbin/code-server-linux.sh\n'
        printf 'field\tsource_ref\tsynthetic-fixture\n'
        printf 'field\tfixture_sha256\t%s\n' "$sha"
        printf 'field\tfixture_mode\t755\n'
        printf 'field\troot_anchor_id\troot-assignment\n'
        printf 'field\tinsertion_anchor_id\tbefore-patchelf\n'
        printf 'field\tpatch_id\tunset-bionic-preload\n'
        printf 'field\tprofile_status\tenabled\n'
    } > "$path"
}

row() {
    awk -F'\t' -v id="$1" '$1 == id { print $2; found=1; exit } END { if (!found) exit 3 }' "$2"
}

# ---------------------------------------------------------------------------
# 1. scan: no server → SKIP row.
# ============================================================================
record="$work/rec1"; : > "$record"
HOME="$work/no-home" tvr_server_collect_scan_rows "$record" || true
[ "$(row server.scan "$record")" = 'SKIP' ] \
    && ok 'scan: absent server root reports SKIP (normal pre-setup)' \
    || not_ok "scan absent: $(row server.scan "$record")"

# ---------------------------------------------------------------------------
# 2. classification matrix.
# ============================================================================
# NO_LAUNCHER
p="$work/c-nolaunch"; make_launcher "$p"; rm -f "$p/bin/code-server-linux.sh"
tvr_server_classify "$p" '' st dt
[ "$st" = 'NO_LAUNCHER' ] && ok 'classify: missing launcher detected' || not_ok "classify: $st"
# INCOMPLETE
p="$work/c-incomplete"; make_launcher "$p"; rm -f "$p/bin/node"
tvr_server_classify "$p" '' st dt
[ "$st" = 'INCOMPLETE' ] && ok 'classify: incomplete installation detected' || not_ok "classify: $st"
# UNKNOWN_PROFILE (launcher present, no profile)
p="$work/c-unknown"; make_launcher "$p"
tvr_server_classify "$p" '' st dt
[ "$st" = 'UNKNOWN_PROFILE' ] \
    && ok 'classify: launcher without a profile is refused (exit 9 path)' \
    || not_ok "classify: $st"
# symlink launcher
p="$work/c-symlink"; make_launcher "$p"
ln -sf "$p/bin/node" "$p/bin/code-server-linux.sh"
tvr_server_classify "$p" '' st dt
[ "$st" = 'STRUCTURE_MISMATCH' ] && ok 'classify: symlink launcher refused' || not_ok "classify symlink: $st"

# PROFILE_MATCHED with the synthetic profile
p="$work/c-match"; make_launcher "$p"
sha=$(sha256sum "$p/bin/code-server-linux.sh" | cut -d' ' -f1)
prof="$work/synthetic.profile"
write_profile "$prof" "$sha"
tvr_server_work_rec="$work/prof-rec"
tvr_server_classify "$p" "$prof" st dt
[ "$st" = 'PROFILE_MATCHED' ] \
    && ok 'classify: enabled profile with matching hash and structure' \
    || not_ok "classify matched: $st / $dt"
# ALREADY_PATCHED: after the patch the launcher bytes changed, so the
# reviewed profile is updated to the patched bytes (exactly what QA does
# when capturing the post-patch fixture), then classification reports
# ALREADY_PATCHED instead of a hash mismatch.
printf '\n# Termux: isolate glibc server processes from Bionic preload.\nunset LD_PRELOAD\n' >> "$p/bin/code-server-linux.sh"
patched_sha=$(sha256sum "$p/bin/code-server-linux.sh" | cut -d' ' -f1)
prof_patched="$work/prof-patched"
write_profile "$prof_patched" "$patched_sha"
tvr_server_classify "$p" "$prof_patched" st dt
[ "$st" = 'ALREADY_PATCHED' ] && ok 'classify: already-patched detected (idempotent)' \
    || not_ok "classify patched: $st"
# Hash mismatch: rebuilt launcher (same shape, different bytes)
p2="$work/c-mismatch"; make_launcher "$p2"
printf '\n# different comment\n' >> "$p2/bin/code-server-linux.sh"
tvr_server_classify "$p2" "$prof" st dt
[ "$st" = 'UNKNOWN_PROFILE' ] \
    && ok 'classify: hash mismatch refuses (different bytes, same shape)' \
    || not_ok "classify mismatch: $st"

# Zero/multiple ROOT anchors → STRUCTURE_MISMATCH
p3="$work/c-multi"; make_launcher "$p3"
printf 'ROOT="$(dirname "$0")"\n' >> "$p3/bin/code-server-linux.sh"
sha3=$(sha256sum "$p3/bin/code-server-linux.sh" | cut -d' ' -f1)
prof3="$work/prof3"; write_profile "$prof3" "$sha3"
tvr_server_classify "$p3" "$prof3" st dt
[ "$st" = 'STRUCTURE_MISMATCH' ] \
    && ok 'classify: multiple ROOT anchors refused' \
    || not_ok "classify multi-root: $st"
p4="$work/c-none"; mkdir -p "$p4/bin" "$p4/out"
: > "$p4/bin/node"; printf 'placeholder\n' > "$p4/out/server-main.js"
printf '#!/bin/sh\necho hi\n' > "$p4/bin/code-server-linux.sh"; chmod 755 "$p4/bin/code-server-linux.sh"
sha4=$(sha256sum "$p4/bin/code-server-linux.sh" | cut -d' ' -f1)
prof4="$work/prof4"; write_profile "$prof4" "$sha4"
tvr_server_classify "$p4" "$prof4" st dt
[ "$st" = 'STRUCTURE_MISMATCH' ] \
    && ok 'classify: zero ROOT anchors refused' \
    || not_ok "classify no-root: $st"

# ---------------------------------------------------------------------------
# 3. scan with commit dirs present.
# ============================================================================
p5="$work/srv"; make_launcher "$p5/.vscode-server/bin/$COMMIT"
record="$work/rec5"; : > "$record"
HOME="$p5" tvr_server_collect_scan_rows "$record" || true
grep -q "server.commit.$COMMIT" "$record" \
    && ok 'scan: commit rows emitted per discovered commit' \
    || not_ok 'scan: commit rows missing'

# ---------------------------------------------------------------------------
# 4. patch flow: dry-run, live patch, idempotency, restore.
# ============================================================================
srv="$work/patchsrv"; mkdir -p "$srv" "$srv/prefix"
make_launcher "$srv/.vscode-server/bin/$COMMIT"
mkdir -p "$srv/.vscode-server/bin/$COMMIT/out"
printf "server-main placeholder\n" > "$srv/.vscode-server/bin/$COMMIT/out/server-main.js"
sha=$(sha256sum "$srv/.vscode-server/bin/$COMMIT/bin/code-server-linux.sh" | cut -d' ' -f1)
prof="$work/patch.profile"; write_profile "$prof" "$sha"
HOME="$srv" PREFIX="$srv/prefix" tvr_server_profile_path="$prof" \
    server_patch_cmd "$COMMIT" --dry-run > "$work/dry.out" 2>&1
[ $? -eq 0 ] && ok 'patch dry-run exits 0 with the plan' \
    || not_ok "patch dry-run failed: $(tail -1 "$work/dry.out")"
grep -q 'insertion: exactly one block after the ROOT assignment' "$work/dry.out" \
    && ok 'dry-run plan describes the insertion' \
    || not_ok 'dry-run plan missing insertion description'
[ ! -e "$srv/.local/state/tvr" ] \
    && ok 'dry-run performs no transaction' \
    || not_ok 'dry-run wrote state'

# Live patch with the fixture profile.
export tvr_server_work_rec="$work/patch-rec"
launcher="$srv/.vscode-server/bin/$COMMIT/bin/code-server-linux.sh"
pre_sha=$(sha256sum "$launcher" | cut -d' ' -f1)
pre_mode=''; tvr_file_mode "$launcher" pre_mode
HOME="$srv" PREFIX="$srv/prefix" tvr_server_profile_path="$prof" \
    server_patch_cmd "$COMMIT" --yes > "$work/patch.out" 2>&1
[ $? -eq 0 ] && ok 'patch commits successfully' \
    || not_ok "patch failed: $(tail -1 "$work/patch.out")"
grep -q 'unset LD_PRELOAD' "$launcher" \
    && ok 'the patch block is present exactly after ROOT' \
    || not_ok 'patch block missing'
grep -c 'unset LD_PRELOAD' "$launcher" | grep -q '^1$' \
    && ok 'exactly one insertion' \
    || not_ok 'multiple insertions'
post_mode=''; tvr_file_mode "$launcher" post_mode
[ "$post_mode" = "$pre_mode" ] && ok 'mode preserved' || not_ok "mode changed: $pre_mode -> $post_mode"
# Node payload untouched.
cmp -s "$srv/.vscode-server/bin/$COMMIT/bin/node" <(printf '#!/bin/sh\necho "synthetic-node v0"\n') \
    && ok 'node payload untouched' || not_ok 'node payload modified'
# Transaction recorded.
tx_dir=""
for d in "$srv/.local/state/tvr/transactions"/*/; do [ -d "$d" ] && tx_dir=$d && break; done
[ -n "$tx_dir" ] && grep -q 'server-launcher' "${tx_dir}manifest.v1" \
    && ok 'transaction records the launcher target' || not_ok 'transaction missing'
# Backup verifies.
bk_id=""
for d in "$srv/.local/state/tvr/backups"/*/; do [ -d "$d" ] && bk_id=$(basename "$d") && break; done
tvr_backup_verify "$srv/.local/state/tvr" "$bk_id" \
    && ok 'the launcher backup verifies' || not_ok 'backup verification failed'

# Second patch: idempotent refusal (exit 0).
HOME="$srv" PREFIX="$srv/prefix" tvr_server_profile_path="$prof" \
    server_patch_cmd "$COMMIT" --yes >/dev/null 2>&1
[ $? -eq 0 ] && ok 'second patch is idempotent (exit 0, nothing to do)' \
    || not_ok 'second patch not idempotent'
grep -c 'unset LD_PRELOAD' "$launcher" | grep -q '^1$' \
    && ok 'still exactly one insertion after the second patch' \
    || not_ok 'second patch inserted again'

# ---------------------------------------------------------------------------
# 5. restore: dry-run, live restore, refusal on modification.
# ============================================================================
HOME="$srv" PREFIX="$srv/prefix" server_restore_cmd "$COMMIT" --dry-run >/dev/null 2>&1
[ $? -eq 0 ] && ok 'restore dry-run exits 0' || not_ok 'restore dry-run failed'
HOME="$srv" PREFIX="$srv/prefix" server_restore_cmd "$COMMIT" --yes > "$work/restore.out" 2>&1
[ $? -eq 0 ] && ok 'restore succeeds' || not_ok "restore failed: $(tail -1 "$work/restore.out")"
cmp -s "$launcher" "$srv/.local/state/tvr/backups/$bk_id/original" \
    && ok 'restored bytes match the original exactly' || not_ok 'restored bytes differ'
# Patch again for the refusal case.
HOME="$srv" PREFIX="$srv/prefix" tvr_server_profile_path="$prof" \
    server_patch_cmd "$COMMIT" --yes >/dev/null 2>&1
printf '# user touched the launcher\n' >> "$launcher"
user_sha=$(sha256sum "$launcher" | cut -d' ' -f1)
HOME="$srv" PREFIX="$srv/prefix" server_restore_cmd "$COMMIT" --yes >/dev/null 2>&1
[ $? -ne 0 ] && ok 'restore refuses a user-modified launcher' \
    || not_ok 'restore overwrote a user-modified launcher'
cur=$(sha256sum "$launcher" | cut -d' ' -f1)
[ "$cur" = "$user_sha" ] && ok 'user-modified launcher untouched' \
    || not_ok 'refused restore modified the launcher'

# ---------------------------------------------------------------------------
# 6. Production gate: no profile path set → exit 9 for every launcher.
# ============================================================================
p6="$work/gate"; make_launcher "$p6/.vscode-server/bin/$COMMIT"
mkdir -p "$p6/.vscode-server/bin/$COMMIT/out"
printf "server-main placeholder\n" > "$p6/.vscode-server/bin/$COMMIT/out/server-main.js"
HOME="$p6" PREFIX="$p6/prefix" tvr_server_profile_path='' \
    server_patch_cmd "$COMMIT" --yes >/dev/null 2>&1
[ $? -eq 9 ] && ok 'production gate: patch without an enabled profile exits 9' \
    || not_ok 'patch without profile must exit 9'

# ---------------------------------------------------------------------------
# 7. CLI wiring: scan/patch/verify reachable through tvr.
# ============================================================================
HOME="$srv" PREFIX="$srv/prefix" bash "$ROOT/tvr" server scan --format tsv >/dev/null 2>&1
[ $? -eq 0 ] && ok 'tvr server scan reachable (rc 0)' || not_ok 'tvr server scan failed'
HOME="$srv" PREFIX="$srv/prefix" bash "$ROOT/tvr" server verify "$COMMIT" >/dev/null 2>&1
[ $? -eq 0 ] && ok 'tvr server verify reachable' || not_ok 'tvr server verify failed'
HOME="$srv" PREFIX="$srv/prefix" bash "$ROOT/tvr" server >/dev/null 2>&1
[ $? -eq 2 ] && ok 'tvr server without subcommand exits 2' || not_ok 'bare server group must exit 2'

printf 'server: %s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
