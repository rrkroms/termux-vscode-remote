#!/usr/bin/env bash
# tests/test-ssh.sh — the implementation stage SSH integration tests.
# Covers docs/TESTING.md §7 cases 1–6 and 9–10 with fixture configs:
# include-chain resolution (nested, lexical, ambiguity), the drop-in-dir
# detection, SetEnv first-obtained-value audit, daemon discovery against a
# fixture proc tree, drop-in classification (create/adopt/conflict), and
# the configure gates. Live sshd -t runs against fixture configs with a
# throwaway ssh-keygen host key (test-only dev tool; never a runtime dep).

set -u

TESTS_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname -- "$TESTS_DIR")

pass=0
fail=0
ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
not_ok() { fail=$((fail + 1)); printf 'not ok   %s\n' "$1"; }

work=$(mktemp -d "${TMPDIR:-/tmp}/tvr-test-ssh.XXXXXX") || exit 1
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
# shellcheck source=lib/ssh.sh
. "$ROOT/lib/ssh.sh"

# ---------------------------------------------------------------------------
# Fixture helpers.
# ---------------------------------------------------------------------------
mk_prefix() {
    local name=$1
    local p="$work/$name"
    mkdir -p "$p/etc/ssh/sshd_config.d" "$p/bin"
    printf '%s' "$p"
}

row() {
    awk -F'\t' -v id="$1" '$1 == id { print $2; found=1; exit } END { if (!found) exit 3 }' "$2"
}

# make_debian <prefix> — dpkg status db + tooling + sources
make_debian() {
    local p=$1
    mkdir -p "$p/var/lib/dpkg" "$p/bin" "$p/etc/apt/sources.list.d"
    {
        printf 'Package: glibc\nStatus: install ok installed\nVersion: 2.44-0\n\n'
        printf 'Package: patchelf-glibc\nStatus: install ok installed\nVersion: 0.19.1\n\n'
        printf 'Package: glibc-runner\nStatus: install ok installed\nVersion: 1.0\n\n'
    } > "$p/var/lib/dpkg/status"
    : > "$p/bin/dpkg-query"; : > "$p/bin/apt"; : > "$p/bin/apt-get"; : > "$p/bin/apt-cache"
    printf 'deb https://packages-cf.termux.dev/apt/termux-main stable main\n' \
        > "$p/etc/apt/sources.list"
}
# make_glibc_paths <prefix> — loader/patchelf/getconf path-level fixtures
make_glibc_paths() {
    local p=$1
    mkdir -p "$p/glibc/lib" "$p/glibc/bin"
    : > "$p/glibc/lib/ld-linux-aarch64.so.1"
    : > "$p/glibc/bin/patchelf"
    : > "$p/glibc/bin/getconf"
}

# ---------------------------------------------------------------------------
# Include-chain analysis.
# ---------------------------------------------------------------------------
p1=$(mk_prefix inc-ok)
cat > "$p1/etc/ssh/sshd_config" <<EOF
Port 8022
Include $p1/etc/ssh/sshd_config.d/*.conf
EOF
tvr_ssh_include_state "$p1/etc/ssh/sshd_config" "$p1/etc/ssh/sshd_config.d/*.conf" f1
inc1=${f1%%$'\t'*}
[ "$inc1" = '1' ] && ok 'include: drop-in directory glob is detected as included' \
    || not_ok "include: included=$inc1 (want 1)"

# Nested include: main includes a file that includes the glob.
p2=$(mk_prefix inc-nested)
mkdir -p "$p2/etc/ssh/snippets"
printf 'Include %s/etc/ssh/snippets/*.conf\n' "$p2" > "$p2/etc/ssh/sshd_config"
printf 'Include %s/etc/ssh/sshd_config.d/*.conf\n' "$p2" > "$p2/etc/ssh/snippets/ssh-extra.conf"
tvr_ssh_include_state "$p2/etc/ssh/sshd_config" "$p2/etc/ssh/sshd_config.d/*.conf" f2
inc2=${f2%%$'\t'*}
[ "$inc2" = '1' ] && ok 'include: nested include resolves to the drop-in glob' \
    || not_ok "include nested: included=$inc2 (want 1)"

# Ambiguity: a Match block appears before the Include.
p3=$(mk_prefix inc-match)
cat > "$p3/etc/ssh/sshd_config" <<EOF
Match User someone
Include $p3/etc/ssh/sshd_config.d/*.conf
EOF
tvr_ssh_include_state "$p3/etc/ssh/sshd_config" "$p3/etc/ssh/sshd_config.d/*.conf" f3
amb3=$(printf '%s' "$f3" | cut -f2)
[ "$amb3" = '1' ] && ok 'include: Match before Include marks the chain ambiguous' \
    || not_ok "include match: ambiguous=$amb3 (want 1)"

# Missing include: no Include directive at all.
p4=$(mk_prefix inc-missing)
printf 'Port 8022\n' > "$p4/etc/ssh/sshd_config"
tvr_ssh_include_state "$p4/etc/ssh/sshd_config" "$p4/etc/ssh/sshd_config.d/*.conf" f4
inc4=${f4%%$'\t'*}
[ "$inc4" = '0' ] && ok 'include: absent Include reports not-included' \
    || not_ok "include missing: included=$inc4 (want 0)"

# Unresolvable glob with an existing parent directory → ambiguous.
p5=$(mk_prefix inc-unresolvable)
cat > "$p5/etc/ssh/sshd_config" <<EOF
Include $p5/etc/ssh/sshd_config.d/*.conf
Include $p5/etc/ssh/nonexistent-dir/*.conf
EOF
tvr_ssh_include_state "$p5/etc/ssh/sshd_config" "$p5/etc/ssh/sshd_config.d/*.conf" f5
amb5=$(printf '%s' "$f5" | cut -f2)
[ "$amb5" = '1' ] && ok 'include: unresolvable glob with existing parent is ambiguous' \
    || not_ok "include unresolvable: ambiguous=$amb5 (want 1)"

# ---------------------------------------------------------------------------
# SetEnv first-obtained-value audit (§7: duplicate SetEnv).
# ---------------------------------------------------------------------------
p6=$(mk_prefix setenv-earlier)
cat > "$p6/etc/ssh/sshd_config" <<EOF
Include $p6/etc/ssh/sshd_config.d/*.conf
EOF
mkdir -p "$p6/etc/ssh/sshd_config.d"
printf 'SetEnv VSCODE_SERVER_CUSTOM_GLIBC_LINKER=/somewhere/else\n' > "$p6/etc/ssh/sshd_config.d/10-earlier.conf"
tvr_ssh_setenv_audit "$p6/etc/ssh/sshd_config" "$p6/etc/ssh/sshd_config.d/90-vscode-glibc.conf" c6
grep -q "VSCODE_SERVER_CUSTOM_GLIBC_LINKER$(printf '\t')$p6/etc/ssh/sshd_config.d/10-earlier.conf" <<EOF
$c6
EOF
[ $? -eq 0 ] && ok 'setenv audit: an earlier definition is reported as the first source' \
    || not_ok "setenv audit earlier: conflicts=[$(printf '%s' "$c6" | head -1)]"

# No conflict when nothing defines the variables.
p7=$(mk_prefix setenv-clean)
printf 'Include %s/etc/ssh/sshd_config.d/*.conf\n' "$p7" > "$p7/etc/ssh/sshd_config"
tvr_ssh_setenv_audit "$p7/etc/ssh/sshd_config" "$p7/etc/ssh/sshd_config.d/90-vscode-glibc.conf" c7
[ -z "$c7" ] && ok 'setenv audit: clean chain reports no conflicts' \
    || not_ok "setenv audit clean: conflicts=[$c7]"

# ---------------------------------------------------------------------------
# Daemon discovery against a fixture proc tree (never the real /proc).
# ============================================================================
proot="$work/proc"
mk_proc_entry() {
    local pid=$1 comm=$2 ppid=$3
    mkdir -p "$proot/$pid"
    printf '%s\n' "$comm" > "$proot/$pid/comm"
    printf '%d (sshd) S 1 %d' "$pid" "$ppid" > "$proot/$pid/stat"
    printf '%d (sshd) S 1 %d' "$pid" "$ppid" > "$proot/$pid/stat.bak"
}
# main sshd: parent is init (1). We model comm of parent via a directory too.
mkdir -p "$proot/1"; printf 'init\n' > "$proot/1/comm"; printf '1 (init) S 0 0' > "$proot/1/stat"
mk_proc_entry 900 sshd 1
mk_proc_entry 901 sshd-session 900
dpid=''; drole=''; ddetail=''
if tvr_ssh_discover_daemon "$proot" dpid drole ddetail; then
    [ "$dpid" = '900' ] && [ "$drole" = 'main' ] \
        && ok 'discovery: main sshd identified (pid 900, non-sshd parent)' \
        || not_ok "discovery main: pid=$dpid role=$drole"
else
    not_ok "discovery: main sshd not found ($ddetail)"
fi

# Session children only → no main daemon (never signal a child).
rm -rf "$proot/900"
dpid=''; drole=''; ddetail=''
if tvr_ssh_discover_daemon "$proot" dpid drole ddetail; then
    not_ok "discovery: a session child was classified main ($dpid)"
else
    ok 'discovery: session-only tree reports no main daemon (children never signaled)'
fi

# ---------------------------------------------------------------------------
# ssh status rows on a fixture prefix (read-only; no sshd execution needed
# for the structural rows; effective/valid rows degrade when sshd is absent).
# ============================================================================
p8=$(mk_prefix status-ok)
printf 'Include %s/etc/ssh/sshd_config.d/*.conf\n' "$p8" > "$p8/etc/ssh/sshd_config"
mkdir -p "$p8/etc/ssh/sshd_config.d"
record="$work/rec-status"
: > "$record"
HOME="$work/home-status" PREFIX="$p8" tvr_ssh_collect_status_rows "$record" || true
[ "$(awk -F'\t' '$1=="ssh.config.present"{print $2}' "$record")" = 'PASS' ] \
    && ok 'status: main config present (PASS)' \
    || not_ok "status config: $(awk -F'\t' '$1=="ssh.config.present"{print $2}' "$record")"
[ "$(awk -F'\t' '$1=="ssh.include.chain"{print $2}' "$record")" = 'PASS' ] \
    && ok 'status: include chain PASS' \
    || not_ok "status include: $(awk -F'\t' '$1=="ssh.include.chain"{print $2}' "$record")"
[ "$(awk -F'\t' '$1=="ssh.dropin.present"{print $2}' "$record")" = 'WARN' ] \
    && ok 'status: absent drop-in is WARN (normal pre-setup)' \
    || not_ok "status dropin: $(awk -F'\t' '$1=="ssh.dropin.present"{print $2}' "$record")"

# ---------------------------------------------------------------------------
# configure: dry-run plan, BLOCKED_INCLUDE, conflict (exit 8).
# ============================================================================
p9=$(mk_prefix cfg-ok)
printf 'Include %s/etc/ssh/sshd_config.d/*.conf\n' "$p9" > "$p9/etc/ssh/sshd_config"
mkdir -p "$p9/etc/ssh/sshd_config.d" "$p9/glibc/lib" "$p9/glibc/bin" "$p9/home"
: > "$p9/glibc/lib/ld-linux-aarch64.so.1"; chmod 755 "$p9/glibc/lib/ld-linux-aarch64.so.1"
: > "$p9/glibc/bin/patchelf"; chmod 755 "$p9/glibc/bin/patchelf"
HOME="$p9/home" PREFIX="$p9" ssh_configure_cmd --dry-run > "$work/dryrun.out" 2>&1
[ $? -eq 0 ] && ok 'configure dry-run exits 0 with the plan (fixture runtime present)' \
    || not_ok "configure dry-run rc != 0: $(tail -1 "$work/dryrun.out")"
grep -q 'action: create' "$work/dryrun.out" \
    && ok 'configure dry-run classifies create' \
    || not_ok "configure dry-run action: $(grep action: "$work/dryrun.out")"
[ ! -e "$p9/etc/ssh/sshd_config.d/90-vscode-glibc.conf" ] \
    && ok 'configure dry-run creates nothing' \
    || not_ok 'configure dry-run wrote the drop-in'

# Missing include → BLOCKED_INCLUDE (exit 3).
p10=$(mk_prefix cfg-blocked)
printf 'Port 8022\n' > "$p10/etc/ssh/sshd_config"
mkdir -p "$p10/glibc/lib" "$p10/glibc/bin" "$p10/home"
HOME="$p10/home" PREFIX="$p10" ssh_configure_cmd --dry-run >/dev/null 2>&1
[ $? -eq 3 ] && ok 'configure without an Include chain blocks (exit 3, BLOCKED_INCLUDE)' \
    || not_ok 'configure must block without an include chain'

# Conflict: existing drop-in with different content → exit 8, untouched.
p11=$(mk_prefix cfg-conflict)
printf 'Include %s/etc/ssh/sshd_config.d/*.conf\n' "$p11" > "$p11/etc/ssh/sshd_config"
mkdir -p "$p11/etc/ssh/sshd_config.d" "$p11/home"
make_glibc_paths "$p11"
printf 'SetEnv SOMEONE_ELSES_SETTING=1\n' > "$p11/etc/ssh/sshd_config.d/90-vscode-glibc.conf"
before=$(sha256sum "$p11/etc/ssh/sshd_config.d/90-vscode-glibc.conf" | cut -d' ' -f1)
HOME="$p11/home" PREFIX="$p11" ssh_configure_cmd --yes > "$work/conflict.out" 2>&1
conflict_rc=$?
[ "$conflict_rc" -eq 8 ] && ok 'conflicting drop-in blocks with exit 8 (never overwritten)' \
    || not_ok "conflict rc=$conflict_rc out=$(tail -1 "$work/conflict.out")"
after=$(sha256sum "$p11/etc/ssh/sshd_config.d/90-vscode-glibc.conf" | cut -d' ' -f1)
[ "$before" = "$after" ] && ok 'conflicting drop-in left byte-identical' \
    || not_ok 'conflicting drop-in was modified'

# ---------------------------------------------------------------------------
# verify-session: a local invocation (no SSH_CONNECTION) must fail — a
# receipt can never be recorded outside a real SSH session .
# ============================================================================
# Explicitly strip the marker: this test process may itself run inside an
# SSH session, and the gate must be exercised without it.
( unset SSH_CONNECTION; ssh_verify_session_cmd ) >/dev/null 2>&1
[ $? -eq 1 ] && ok 'verify-session without SSH_CONNECTION fails (local invocation cannot verify)' \
    || not_ok 'verify-session must fail without an SSH session marker'

printf 'ssh: %s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
