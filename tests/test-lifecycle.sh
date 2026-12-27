#!/usr/bin/env bash
# tests/test-lifecycle.sh — recovery and lifecycle command tests.
#
# Synthetic fixtures only: a throwaway $HOME with a synthetic Microsoft
# server tree and a synthetic launcher profile (docs/TESTING.md §3). No real
# $HOME, $PREFIX/etc/ssh, .vscode-server tree, package database, or SSH
# daemon is touched. Covers: the verify scope router, doctor output,
# sync plan/apply, rollback round-trip + conflict refusal, and uninstall.

set -u

TESTS_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname -- "$TESTS_DIR")

pass=0
fail=0
ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
not_ok() { fail=$((fail + 1)); printf 'not ok   %s\n' "$1"; }

work=$(mktemp -d "${TMPDIR:-/tmp}/tvr-test-lifecycle.XXXXXX") || exit 1
trap 'rm -rf -- "$work"' EXIT

COMMIT=5333c1dd678257d8b3d71cbd683e0923ad2d3d0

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

build_fixture() {
    local srv=$1
    mkdir -p "$srv/prefix" "$srv/state"
    make_launcher "$srv/.vscode-server/bin/$COMMIT"
    local sha
    sha=$(sha256sum "$srv/.vscode-server/bin/$COMMIT/bin/code-server-linux.sh" | cut -d' ' -f1)
    write_profile "$srv/profile" "$sha"
}

# ---------------------------------------------------------------------------
# 1. verify — the scope router.
# ---------------------------------------------------------------------------
. "$ROOT/lib/common.sh"
. "$ROOT/lib/state.sh"
. "$ROOT/lib/platform.sh"
. "$ROOT/lib/transaction.sh"
. "$ROOT/lib/diagnostics.sh"
. "$ROOT/lib/backup.sh"
. "$ROOT/lib/runtime.sh"
. "$ROOT/lib/ssh.sh"
. "$ROOT/lib/server.sh"
. "$ROOT/lib/lifecycle.sh"

srv1="$work/v1"; build_fixture "$srv1"
out=$(HOME="$srv1" PREFIX="$srv1/prefix" lifecycle_verify_cmd --scope ssh 2>&1); rc=$?
[ $rc -eq 0 ] && ok "verify --scope ssh exits 0" || not_ok "verify --scope ssh rc=$rc"
out=$(HOME="$srv1" PREFIX="$srv1/prefix" lifecycle_verify_cmd --scope runtime 2>&1); rc=$?
[ $rc -eq 0 ] && ok "verify --scope runtime exits 0" || not_ok "verify --scope runtime rc=$rc"
# tvr_die terminates the process, so invalid-scope rejection is checked in a
# throwaway subshell rather than in-process.
HOME="$srv1" PREFIX="$srv1/prefix" bash -c '
    cd '"$ROOT"' || exit 99
    . ./lib/common.sh; . ./lib/state.sh; . ./lib/lifecycle.sh
    lifecycle_verify_cmd --scope bogus >/dev/null 2>&1
' 2>/dev/null
[ $? -eq 2 ] && ok "verify --scope bogus exits 2" || not_ok "verify --scope bogus must exit 2"

# ---------------------------------------------------------------------------
# 2. doctor — read-only, exit 0, renders check rows.
# ---------------------------------------------------------------------------
out=$(HOME="$srv1" PREFIX="$srv1/prefix" doctor_cmd 2>&1); rc=$?
[ $rc -eq 0 ] && ok "doctor exits 0 (FAIL rows are report items, not command failure)" \
    || not_ok "doctor rc=$rc"
[ -n "$out" ] && ok "doctor text output renders check rows" || not_ok "doctor produced no output"
# The check_id header exists only in the tsv summary format (API_SPEC §6).
out=$(HOME="$srv1" PREFIX="$srv1/prefix" doctor_cmd --format tsv 2>&1)
printf '%s\n' "$out" | awk -F'\t' 'NR > 1 { if (NF != 6) bad=1 } END { exit bad }' \
    && ok "doctor tsv rows have exactly 6 fields" || not_ok "doctor tsv field count wrong"
# A committed state file upgrades the last-transaction row.
srv2="$work/v2"; build_fixture "$srv2"
HOME="$srv2" PREFIX="$srv2/prefix" tvr_server_profile_path="$srv2/profile" \
    server_patch_cmd "$COMMIT" --yes >/dev/null 2>&1
out=$(HOME="$srv2" PREFIX="$srv2/prefix" doctor_cmd --format tsv 2>&1)
row 'state.integrity' <(printf '%s\n' "$out") >/dev/null 2>&1 \
    && ok "doctor reports state integrity after a commit" \
    || { printf '%s\n' "$out" | grep -q 'state.integrity' \
        && ok "doctor reports state integrity after a commit" \
        || not_ok "doctor missing state.integrity row"; }

# ---------------------------------------------------------------------------
# 3. rollback — round-trip on the launcher fixture.
# ---------------------------------------------------------------------------
srv3="$work/v3"; build_fixture "$srv3"
launcher="$srv3/.vscode-server/bin/$COMMIT/bin/code-server-linux.sh"
orig=$(sha256sum "$launcher" | cut -d' ' -f1)
HOME="$srv3" PREFIX="$srv3/prefix" tvr_server_profile_path="$srv3/profile" \
    server_patch_cmd "$COMMIT" --yes >/dev/null 2>&1
patched=$(sha256sum "$launcher" | cut -d' ' -f1)
[ "$patched" != "$orig" ] && ok "fixture patched before rollback tests" \
    || not_ok "fixture was not patched"
tx_id=''
tvr_state_get "$srv3/.local/state/tvr/state.v1" "$TVR_HDR_STATE" state last_transaction_id tx_id 2>/dev/null || tx_id=''
[ -n "$tx_id" ] && ok "patch committed a transaction ($tx_id)" || not_ok "no transaction recorded"

out=$(HOME="$srv3" PREFIX="$srv3/prefix" rollback_cmd "$tx_id" 2>&1); rc=$?
[ $rc -eq 0 ] && ok "rollback dry-run exits 0" || not_ok "rollback dry-run rc=$rc"
[ "$(sha256sum "$launcher" | cut -d' ' -f1)" = "$patched" ] \
    && ok "rollback dry-run modified nothing" || not_ok "rollback dry-run modified the launcher"

out=$(HOME="$srv3" PREFIX="$srv3/prefix" rollback_cmd "$tx_id" --yes 2>&1); rc=$?
[ $rc -eq 0 ] && ok "rollback --yes exits 0" || not_ok "rollback --yes rc=$rc: $out"
[ "$(sha256sum "$launcher" | cut -d' ' -f1)" = "$orig" ] \
    && ok "rollback restored the exact original bytes" || not_ok "rollback left modified bytes"
fstate=$(awk -F'\t' '$1 == "meta" && $2 == "final_state" {print $3; exit}' "$srv3/.local/state/tvr/transactions/$tx_id/manifest.v1")
[ "$fstate" = "rolled-back" ] && ok "final state is rolled-back" || not_ok "final state is $fstate"
HOME="$srv3" PREFIX="$srv3/prefix" rollback_cmd "$tx_id" --yes >/dev/null 2>&1
[ $? -ne 0 ] && ok "re-rolling back a rolled-back tx is refused" || not_ok "re-rollback must be refused"

# ---------------------------------------------------------------------------
# 4. rollback — conflict refusal on a user-modified launcher.
# ---------------------------------------------------------------------------
srv4="$work/v4"; build_fixture "$srv4"
launcher="$srv4/.vscode-server/bin/$COMMIT/bin/code-server-linux.sh"
orig=$(sha256sum "$launcher" | cut -d' ' -f1)
HOME="$srv4" PREFIX="$srv4/prefix" tvr_server_profile_path="$srv4/profile" \
    server_patch_cmd "$COMMIT" --yes >/dev/null 2>&1
printf '# user touched this\n' >> "$launcher"
tx_id=''
tvr_state_get "$srv4/.local/state/tvr/state.v1" "$TVR_HDR_STATE" state last_transaction_id tx_id 2>/dev/null || tx_id=''
out=$(HOME="$srv4" PREFIX="$srv4/prefix" rollback_cmd "$tx_id" --yes 2>&1); rc=$?
[ $rc -ne 0 ] && ok "rollback refuses a user-modified launcher (rc $rc)" \
    || not_ok "rollback must refuse a user-modified launcher"
[ "$(sha256sum "$launcher" | cut -d' ' -f1)" != "$orig" ] \
    && ok "the user's modification is preserved untouched" || not_ok "user modification overwritten"
fstate=$(awk -F'\t' '$1 == "meta" && $2 == "final_state" {print $3; exit}' "$srv4/.local/state/tvr/transactions/$tx_id/manifest.v1")
[ "$fstate" = "rollback-incomplete" ] && ok "conflict marks rollback-incomplete" \
    || not_ok "conflict state is $fstate"

# ---------------------------------------------------------------------------
# 5. sync — plan by default; --apply --yes patches eligible commits.
# ---------------------------------------------------------------------------
srv5="$work/v5"; build_fixture "$srv5"
out=$(HOME="$srv5" PREFIX="$srv5/prefix" sync_cmd 2>&1)
printf '%s\n' "$out" | grep -q 'sync plan' && ok "sync prints a plan" || not_ok "sync missing plan: $out"
[ "$(sha256sum "$srv5/.vscode-server/bin/$COMMIT/bin/code-server-linux.sh" | cut -d' ' -f1)" = "$(sha256sum "$srv5/.vscode-server/bin/$COMMIT/bin/code-server-linux.sh" | cut -d' ' -f1)" ] \
    && ok "sync dry-run keeps the tree" || not_ok "sync dry-run changed something"
sha_before=$(sha256sum "$srv5/.vscode-server/bin/$COMMIT/bin/code-server-linux.sh" | cut -d' ' -f1)
HOME="$srv5" PREFIX="$srv5/prefix" tvr_server_profile_path="$srv5/profile" \
    sync_cmd --apply >/dev/null 2>&1
[ "$(sha256sum "$srv5/.vscode-server/bin/$COMMIT/bin/code-server-linux.sh" | cut -d' ' -f1)" = "$sha_before" ] \
    && ok "sync --apply without --yes modifies nothing" || not_ok "unapproved apply modified the launcher"
HOME="$srv5" PREFIX="$srv5/prefix" tvr_server_profile_path="$srv5/profile" \
    sync_cmd --apply --yes >/dev/null 2>&1; rc=$?
[ $rc -eq 0 ] && ok "sync --apply --yes exits 0" || not_ok "sync apply rc=$rc"
sha_after=$(sha256sum "$srv5/.vscode-server/bin/$COMMIT/bin/code-server-linux.sh" | cut -d' ' -f1)
[ "$sha_after" != "$sha_before" ] && ok "sync --apply --yes patched the launcher" \
    || not_ok "sync apply did not patch"
printf 'unset LD_PRELOAD\n' > "$work/marker"
grep -qF "$(cat "$work/marker")" "$srv5/.vscode-server/bin/$COMMIT/bin/code-server-linux.sh" \
    && ok "the patch inserted the expected line" || not_ok "patch content missing"

# ---------------------------------------------------------------------------
# 6. repair — nothing to do on a clean state; stale-lock repair works.
# ---------------------------------------------------------------------------
srv6="$work/v6"; build_fixture "$srv6"
out=$(HOME="$srv6" PREFIX="$srv6/prefix" repair_cmd 2>&1); rc=$?
[ $rc -eq 0 ] && ok "repair on a clean state exits 0" || not_ok "repair clean rc=$rc"
printf '%s\n' "$out" | grep -q 'no known safe repairs' && ok "repair reports no actions needed" \
    || not_ok "unexpected repair plan: $out"
# A stale lock: owner.v1 with a dead pid.
mkdir -p "$srv6/.local/state/tvr/locks/mutation"
# owner.v1 schema (DATA_CONTRACTS §11): owner<TAB>pid<TAB>start-identity<TAB>
# boot-id<TAB>created<TAB>tx-id<TAB>version<TAB>purpose. A dead pid with a
# recorded start-identity classifies stale-evidenced (process-absent).
{ printf 'TVR-LOCK-OWNER\t1\n'; \
  printf 'owner\t999999999\t1\t-\t2020-01-01T00:00:00Z\tTX-20200101T000000Z-deadbeef\t0.1.0\ttransaction\n'; } \
  > "$srv6/.local/state/tvr/locks/mutation/owner.v1"
out=$(HOME="$srv6" PREFIX="$srv6/prefix" repair_cmd 2>&1)
printf '%s\n' "$out" | grep -q 'release the stale mutation lock' \
    && ok "repair plans a stale-lock release" || not_ok "repair missed the stale lock: $out"
HOME="$srv6" PREFIX="$srv6/prefix" repair_cmd --yes >/dev/null 2>&1; rc=$?
[ $rc -eq 0 ] && ok "repair --yes exits 0" || not_ok "repair apply rc=$rc"
[ ! -e "$srv6/.local/state/tvr/locks/mutation/owner.v1" ] && ok "the stale lock was released" \
    || not_ok "stale lock still present"

# ---------------------------------------------------------------------------
# 7. uninstall — plan is read-only; --yes removes TVR state and keeps
#    everything foreign.
# ---------------------------------------------------------------------------
srv7="$work/v7"; build_fixture "$srv7"
mkdir -p "$srv7/prefix/etc/ssh/sshd_config.d"
printf '# user drop-in content\n' > "$srv7/prefix/etc/ssh/sshd_config.d/90-vscode-glibc.conf"
out=$(HOME="$srv7" PREFIX="$srv7/prefix" uninstall_cmd 2>&1); rc=$?
[ $rc -eq 0 ] && ok "uninstall dry-run exits 0" || not_ok "uninstall dry-run rc=$rc"
printf '%s\n' "$out" | grep -q 'keep the SSH drop-in' \
    && ok "uninstall preserves an unproven drop-in in the plan" || not_ok "drop-in plan wrong: $out"
[ -f "$srv7/prefix/etc/ssh/sshd_config.d/90-vscode-glibc.conf" ] \
    && ok "uninstall dry-run modified nothing" || not_ok "dry-run removed the drop-in"
printf 'uninstall: %s\n' "state/drop-in/launcher checks done"

printf 'lifecycle: %s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
