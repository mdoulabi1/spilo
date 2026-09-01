#!/bin/bash
#   - postgres-appliance/scripts/wait_pg_ready.sh
#   - postgres-appliance/scripts/postgres_backup.sh (single-producer guard)
#
# These stub out psql/wal-g/pg_isready so the tests run without a real
# PostgreSQL cluster or WAL-G storage backend. Run from anywhere; paths are
# resolved relative to this file.
set -uo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
SCRIPTS_DIR=$(cd -- "$SCRIPT_DIR/../scripts" && pwd)

FAILURES=0
PASSES=0

pass() { PASSES=$((PASSES+1)); echo "PASS: $1"; }
fail() { FAILURES=$((FAILURES+1)); echo "FAIL: $1"; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

stub_bin="$work/bin"
mkdir -p "$stub_bin"

make_stub() {
    local name="$1" body="$2"
    cat > "$stub_bin/$name" <<EOF
#!/bin/bash
$body
EOF
    chmod +x "$stub_bin/$name"
}

# ---------------------------------------------------------------------------
# wait_pg_ready.sh
# ---------------------------------------------------------------------------

echo "== wait_pg_ready.sh =="

# 1) pg_isready succeeds immediately -> command runs.
make_stub pg_isready 'exit 0'
out=$(PATH="$stub_bin:$PATH" "$SCRIPTS_DIR/wait_pg_ready.sh" -t 5 -- echo ready 2>&1)
rc=$?
if [[ $rc -eq 0 && "$out" == "ready" ]]; then
    pass "wait_pg_ready.sh runs command once PostgreSQL is ready"
else
    fail "wait_pg_ready.sh should run command when pg_isready succeeds (rc=$rc out=$out)"
fi

# 2) pg_isready never succeeds -> times out with exit code 2, command never runs.
make_stub pg_isready 'exit 1'
touch "$work/ran_marker"
rm -f "$work/ran_marker"
PATH="$stub_bin:$PATH" "$SCRIPTS_DIR/wait_pg_ready.sh" -i 1 -t 2 -- touch "$work/ran_marker" >/dev/null 2>&1
rc=$?
if [[ $rc -eq 2 && ! -f "$work/ran_marker" ]]; then
    pass "wait_pg_ready.sh times out (exit 2) and never runs command if PostgreSQL never becomes ready"
else
    fail "wait_pg_ready.sh timeout behavior wrong (rc=$rc, marker exists=$( [[ -f "$work/ran_marker" ]] && echo yes || echo no ))"
fi

# 3) Never blocks on Patroni role (i.e. never calls curl against localhost:8008).
if grep -q '8008' "$SCRIPTS_DIR/wait_pg_ready.sh"; then
    fail "wait_pg_ready.sh must not depend on the Patroni REST API (role check)"
else
    pass "wait_pg_ready.sh does not depend on Patroni role/REST API"
fi

# ---------------------------------------------------------------------------
# postgres_backup.sh single-producer guard
# ---------------------------------------------------------------------------

echo "== postgres_backup.sh (single-producer guard) =="

make_stub wal-g 'echo "wal-g $*" >> "$WALG_CALL_LOG"; exit 0'

run_backup() {
    # args: IN_RECOVERY(t/f) WALG_BACKUP_FROM_REPLICA HOSTNAME WALG_BACKUP_POD_ORDINAL
    local in_recovery="$1" from_replica="$2" hostname="$3" ordinal="$4"
    local call_log="$work/walg_calls.log"
    : > "$call_log"
    make_stub psql "echo '$in_recovery'"
    HOSTNAME="$hostname" \
    WALG_BACKUP_FROM_REPLICA="$from_replica" \
    WALG_BACKUP_POD_ORDINAL="$ordinal" \
    WALG_CALL_LOG="$call_log" \
    BACKUP_NUM_TO_RETAIN=5 \
    PATH="$stub_bin:$PATH" \
    "$SCRIPTS_DIR/postgres_backup.sh" "$work/fake_pgdata" >"$work/last_stdout.log" 2>&1
    echo $?
}

# Case A: single standby (no WALG_BACKUP_POD_ORDINAL set) -> backup runs.
rc=$(run_backup t true chat-pg-0 "")
calls=$(wc -l < "$work/walg_calls.log")
if [[ "$rc" == "0" && "$calls" -ge 1 ]]; then
    pass "single standby with no WALG_BACKUP_POD_ORDINAL still backs up (backward compatible)"
else
    fail "single standby without ordinal guard should still back up (rc=$rc calls=$calls)"
fi

# Case B: 3 standbys, only ordinal 1 designated -> only chat-pg-1 backs up.
rc0=$(run_backup t true chat-pg-0 1); calls0=$(wc -l < "$work/walg_calls.log")
rc1=$(run_backup t true chat-pg-1 1); calls1=$(wc -l < "$work/walg_calls.log")
rc2=$(run_backup t true chat-pg-2 1); calls2=$(wc -l < "$work/walg_calls.log")
if [[ "$rc0" == "0" && "$calls0" == "0" && "$rc1" == "0" && "$calls1" -ge 1 && "$rc2" == "0" && "$calls2" == "0" ]]; then
    pass "with WALG_BACKUP_POD_ORDINAL=1, only the designated pod (chat-pg-1) runs wal-g backup-push"
else
    fail "pod-ordinal guard did not restrict to a single producer (calls0=$calls0 calls1=$calls1 calls2=$calls2)"
fi

# Case C: primary with WALG_BACKUP_FROM_REPLICA=true -> always skips regardless of ordinal.
rc=$(run_backup f true chat-pg-1 1)
calls=$(wc -l < "$work/walg_calls.log")
if [[ "$rc" == "0" && "$calls" == "0" ]]; then
    pass "primary still skips backup when WALG_BACKUP_FROM_REPLICA=true (existing behavior preserved)"
else
    fail "primary should skip backup when WALG_BACKUP_FROM_REPLICA=true (rc=$rc calls=$calls)"
fi

# Case D: primary with WALG_BACKUP_FROM_REPLICA=false -> backs up (classic topology unaffected).
rc=$(run_backup f false chat-pg-0 "")
calls=$(wc -l < "$work/walg_calls.log")
if [[ "$rc" == "0" && "$calls" -ge 1 ]]; then
    pass "classic primary-only topology (WALG_BACKUP_FROM_REPLICA=false) is unaffected"
else
    fail "classic primary-only backup path regressed (rc=$rc calls=$calls)"
fi

echo
echo "== Summary: $PASSES passed, $FAILURES failed =="
[[ $FAILURES -eq 0 ]]
