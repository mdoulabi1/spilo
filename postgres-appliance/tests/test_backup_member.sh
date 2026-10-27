#!/bin/bash
# Tests for the dedicated backup member support:
#   - postgres-appliance/scripts/backup_member_running.py
#   - postgres-appliance/scripts/postgres_backup.sh (backup member guard)
#   - postgres-appliance/scripts/callback_role.py (role label of the backup member)
#
# psql, wal-g and the Patroni API check are stubbed so the tests run without a
# real PostgreSQL cluster or WAL-G storage backend.
set -uo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
SCRIPTS_DIR=$(cd -- "$SCRIPT_DIR/../scripts" && pwd)

FAILURES=0
PASSES=0

pass() { PASSES=$((PASSES+1)); echo "PASS: $1"; }
fail() { FAILURES=$((FAILURES+1)); echo "FAIL: $1"; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# ---------------------------------------------------------------------------
# backup_member_running.py
# ---------------------------------------------------------------------------

echo "== backup_member_running.py =="

check_members() {
    # args: members JSON, own name -> prints True/False
    python3 - "$1" "$2" <<EOF
import json, sys
sys.path.insert(0, "$SCRIPTS_DIR")
from backup_member_running import backup_member_running
print(backup_member_running(json.loads(sys.argv[1]), sys.argv[2]))
EOF
}

members='[{"name": "core-pg-0", "role": "leader", "state": "running"},
          {"name": "core-pg-backup-0", "role": "replica", "state": "streaming",
           "tags": {"nofailover": true, "spilo_backup_member": true}}]'
[[ $(check_members "$members" core-pg-0) == "True" ]] \
    && pass "a streaming backup member is detected" \
    || fail "a streaming backup member should be detected"

[[ $(check_members "$members" core-pg-backup-0) == "False" ]] \
    && pass "the backup member does not count itself" \
    || fail "the backup member should not count itself"

stopped='[{"name": "core-pg-0", "role": "leader", "state": "running"},
          {"name": "core-pg-backup-0", "role": "replica", "state": "stopped",
           "tags": {"spilo_backup_member": true}}]'
[[ $(check_members "$stopped" core-pg-0) == "False" ]] \
    && pass "a stopped backup member is ignored" \
    || fail "a stopped backup member should be ignored"

untagged='[{"name": "core-pg-0", "role": "leader", "state": "running"},
           {"name": "core-pg-1", "role": "replica", "state": "streaming"}]'
[[ $(check_members "$untagged" core-pg-0) == "False" ]] \
    && pass "regular replicas are not taken for a backup member" \
    || fail "regular replicas should not be taken for a backup member"

APIPORT=1 HOSTNAME=core-pg-0 "$SCRIPTS_DIR/backup_member_running.py" 2>/dev/null
[[ $? -eq 1 ]] \
    && pass "an unreachable Patroni API fails open (exit 1, regular rules apply)" \
    || fail "an unreachable Patroni API should exit 1"

# ---------------------------------------------------------------------------
# postgres_backup.sh backup member guard
# ---------------------------------------------------------------------------

echo "== postgres_backup.sh (backup member guard) =="

# postgres_backup.sh looks up backup_member_running.py next to itself, so run a
# copy beside a stub that answers from $BACKUP_MEMBER_RUNNING
scripts_copy="$work/scripts"
mkdir -p "$scripts_copy" "$work/bin"
cp "$SCRIPTS_DIR/postgres_backup.sh" "$scripts_copy/"
cat > "$scripts_copy/backup_member_running.py" <<'EOF'
#!/bin/bash
echo called >> "$GUARD_CALL_LOG"
[[ "$BACKUP_MEMBER_RUNNING" == "true" ]]
EOF
chmod +x "$scripts_copy/backup_member_running.py"

cat > "$work/bin/wal-g" <<'EOF'
#!/bin/bash
echo "wal-g $*" >> "$WALG_CALL_LOG"
EOF
chmod +x "$work/bin/wal-g"

run_backup() {
    # args: IN_RECOVERY(t/f) WALG_BACKUP_FROM_REPLICA SPILO_BACKUP_MEMBER BACKUP_MEMBER_RUNNING
    cat > "$work/bin/psql" <<EOF
#!/bin/bash
echo '$1'
EOF
    chmod +x "$work/bin/psql"
    : > "$work/walg_calls.log"
    : > "$work/guard_calls.log"
    PATH="$work/bin:$PATH" \
    WALG_CALL_LOG="$work/walg_calls.log" \
    GUARD_CALL_LOG="$work/guard_calls.log" \
    WALG_BACKUP_FROM_REPLICA="$2" \
    SPILO_BACKUP_MEMBER="$3" \
    BACKUP_MEMBER_RUNNING="$4" \
    WALG_BACKUP_POD_ORDINAL="" \
    BACKUP_NUM_TO_RETAIN=5 \
    "$scripts_copy/postgres_backup.sh" "$work/fake_pgdata" > "$work/last_stdout.log" 2>&1
    echo $?
}

pushed() { grep -q "backup-push" "$work/walg_calls.log"; }

rc=$(run_backup t true "" true)
if [[ $rc -eq 0 ]] && ! pushed; then
    pass "a regular replica leaves base backups to a running backup member"
else
    fail "a regular replica should skip while a backup member runs (rc=$rc)"
fi

rc=$(run_backup f false "" true)
if [[ $rc -eq 0 ]] && ! pushed; then
    pass "a regular primary leaves base backups to a running backup member"
else
    fail "a regular primary should skip while a backup member runs (rc=$rc)"
fi

rc=$(run_backup t true "" false)
if pushed; then
    pass "without a running backup member the regular rules still back up"
else
    fail "without a running backup member the regular replica should back up (rc=$rc)"
fi

rc=$(run_backup t true true false)
if pushed && [[ ! -s "$work/guard_calls.log" ]]; then
    pass "the backup member backs up as a standby without asking for itself"
else
    fail "the backup member should back up as a standby (rc=$rc)"
fi

rc=$(run_backup f true true false)
if pushed; then
    pass "a backup member promoted in an emergency keeps backing up"
else
    fail "a promoted backup member should keep backing up (rc=$rc)"
fi

# ---------------------------------------------------------------------------
# callback_role.py role label
# ---------------------------------------------------------------------------

echo "== callback_role.py =="

label_for() {
    # args: Patroni tags (YAML flow mapping) action role -> prints the label patched onto the pod
    printf 'tags: %s\n' "$1" > "$work/postgres.yml"
    HOSTNAME=core-pg-0 python3 - "$work/postgres.yml" "$2" "$3" <<EOF
import sys
sys.path.insert(0, "$SCRIPTS_DIR")
import callback_role
callback_role.PATRONI_CONFIG_FILE = sys.argv[1]
patched = []
callback_role.change_pod_role_label = lambda namespace, role: patched.append(role)
callback_role.change_endpoints = lambda namespace, cluster: patched.append('endpoint')
callback_role.record_role_change(sys.argv[2], sys.argv[3], 'core-pg')
print(' '.join(patched))
EOF
}

backup_tags='{nofailover: true, spilo_backup_member: true}'

[[ $(label_for "$backup_tags" on_role_change replica) == "backup" ]] \
    && pass "the backup member is labelled backup while it replicates" \
    || fail "the backup member should be labelled backup"

[[ $(label_for "$backup_tags" on_start replica) == "backup" ]] \
    && pass "the backup member is labelled backup when Patroni starts" \
    || fail "the backup member should be labelled backup on start"

[[ $(label_for "{spilo_backup_member: true}" on_role_change primary) == "endpoint primary" ]] \
    && pass "a promoted backup member is labelled primary and takes the master endpoint" \
    || fail "a promoted backup member should be labelled primary and take the master endpoint"

[[ $(label_for "{}" on_role_change primary) == "endpoint primary" ]] \
    && pass "a new Patroni 4 primary moves the master endpoint without KUBERNETES_LEADER_LABEL_VALUE" \
    || fail "a new Patroni 4 primary should move the master endpoint"

[[ $(label_for "{}" on_role_change master) == "endpoint master" ]] \
    && pass "an older Patroni master still moves the master endpoint" \
    || fail "an older Patroni master should move the master endpoint"

[[ $(label_for "{}" on_role_change replica) == "replica" ]] \
    && pass "regular replicas keep the replica label" \
    || fail "regular replicas should keep the replica label"

echo
echo "passed: $PASSES, failed: $FAILURES"
[[ $FAILURES -eq 0 ]]
