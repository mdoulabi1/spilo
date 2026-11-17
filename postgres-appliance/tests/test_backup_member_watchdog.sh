#!/bin/bash
# Tests for postgres-appliance/scripts/backup_member_watchdog.py: when the backup member
# may be promoted, when it hands the primary back, and how it changes the Patroni
# configuration. The Patroni API and psql are stubbed, so no cluster is needed.
set -uo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
SCRIPTS_DIR=$(cd -- "$SCRIPT_DIR/../scripts" && pwd)

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# psql stub: records its arguments and reports one ended session
mkdir -p "$work/bin"
cat > "$work/bin/psql" <<EOF
#!/bin/sh
echo "\$@" >> "$work/psql.calls"
echo 1
EOF
chmod +x "$work/bin/psql"

PATH="$work/bin:$PATH" WORK="$work" python3 - "$SCRIPTS_DIR" <<'EOF'
import os
import sys

sys.path.insert(0, sys.argv[1])
import yaml
import backup_member_watchdog as w

work = os.environ['WORK']
failures = 0
passes = 0


def check(name, got, want):
    global failures, passes
    if got == want:
        passes += 1
        print('PASS: ' + name)
    else:
        failures += 1
        print('FAIL: {0}: got {1!r}, want {2!r}'.format(name, got, want))


OWN = 'pg-backup-0'


def member(name, role='replica', state='streaming', lag=0, backup=False, nofailover=False):
    tags = {}
    if backup:
        tags = {w.BACKUP_MEMBER_TAG: True, 'nofailover': nofailover}
    elif nofailover:
        tags = {'nofailover': True}
    return {'name': name, 'role': role, 'state': state, 'lag': lag, 'tags': tags}


def backup(role='replica', state='streaming'):
    return member(OWN, role=role, state=state, backup=True)


def watchdog():
    return w.Watchdog(OWN, promotion_delay=60, handback_delay=30, handback_max_lag=1024)


# --- promotion -----------------------------------------------------------------------

healthy = [member('pg-0', role='leader', state='running'), member('pg-1'), backup()]
check('healthy cluster: nothing to do', watchdog().decide(healthy, {}, 1, True, 0), None)
check('healthy cluster: a dropped tag is put back', watchdog().decide(healthy, {}, 1, False, 0), ('forbid',))

replica_left = [member('pg-1'), backup()]
check('no leader but a regular member left: never allowed',
      [watchdog().decide(replica_left, {}, 1, True, t) for t in (0, 100, 1000)], [None, None, None])

alone = [backup()]
d = watchdog()
check('alone: not before the delay', d.decide(alone, {}, 1, True, 0), None)
check('alone: still waiting', d.decide(alone, {}, 1, True, 59), None)
check('alone: allowed after the delay', d.decide(alone, {}, 1, True, 60), ('allow',))
check('alone and already allowed: nothing more to do', d.decide(alone, {}, 1, False, 120), None)

d = watchdog()
d.decide(alone, {}, 1, True, 0)
d.decide(replica_left, {}, 1, True, 30)
check('alone timer restarts when a regular member shows up', d.decide(alone, {}, 1, True, 70), None)
check('alone timer counts from the restart', d.decide(alone, {}, 1, True, 129), None)
check('alone timer allows a full delay after the restart', d.decide(alone, {}, 1, True, 130), ('allow',))

d = watchdog()
d.decide(alone, {}, 1, True, 0)
check('stale DCS view: never allowed', d.decide(alone, {}, w.DCS_MAX_AGE + 1, True, 100), None)
check('no DCS view: never allowed', d.decide(alone, {}, None, True, 200), None)
check('stale DCS view restarts the timer', d.decide(alone, {}, 1, True, 210), None)

for name, config in (('synchronous mode', {'synchronous_mode': True}),
                     ('failsafe mode', {'failsafe_mode': True}),
                     ('standby cluster', {'standby_cluster': {'host': 'source'}})):
    d = watchdog()
    d.decide(alone, config, 1, True, 0)
    check('alone with {0}: never allowed'.format(name), d.decide(alone, config, 1, True, 100), None)

d = watchdog()
d.decide([backup(state='stopped')], {}, 1, True, 0)
check('alone with own Postgres stopped: never allowed', d.decide([backup(state='stopped')], {}, 1, True, 100), None)

check('another backup member does not count as a regular member',
      [watchdog().decide([backup(), member('pg-backup-1', backup=True, nofailover=True)], {}, 1, True, t)
       for t in (0,)], [None])

# --- hand back -----------------------------------------------------------------------

leader = backup(role='leader', state='running')
d = watchdog()
check('backup primary alone: keeps the primary', d.decide([leader], {}, 1, False, 0), None)
check('backup primary, member still catching up: keeps the primary',
      d.decide([leader, member('pg-0', lag=10 ** 6)], {}, 1, False, 10), None)
check('backup primary, member not streaming yet: keeps the primary',
      d.decide([leader, member('pg-0', state='running')], {}, 1, False, 20), None)
check('backup primary, member tagged nofailover: keeps the primary',
      d.decide([leader, member('pg-0', nofailover=True)], {}, 1, False, 30), None)
check('backup primary, member streaming: waits the hand back delay',
      d.decide([leader, member('pg-0', lag=100)], {}, 1, False, 40), None)
check('backup primary, member streaming long enough: switches over',
      d.decide([leader, member('pg-0', lag=100), member('pg-1', lag=0)], {}, 1, False, 70), ('switchover', 'pg-1'))
check('backup primary keeps the dropped tag', d.decide([leader], {}, 1, False, 80), None)

# --- configuration changes -------------------------------------------------------------

path = os.path.join(work, 'postgres.yml')
original = {'scope': 'pg', 'tags': {'nofailover': True, 'nosync': True, w.BACKUP_MEMBER_TAG: True},
            'postgresql': {'parameters': {'max_standby_streaming_delay': '-1', 'hot_standby_feedback': 'off'},
                           'authentication': {'superuser': {'username': 'postgres'}}}}
with open(path, 'w') as f:
    yaml.safe_dump(original, f)
os.chmod(path, 0o600)

w.write_config(path, w.set_promotable(w.read_config(path), True))
config = w.read_config(path)
check('allow drops nofailover', w.nofailover_of(config), False)
check('allow ends the infinite replay delay', config['postgresql']['parameters']['max_standby_streaming_delay'],
      w.PROMOTION_STREAMING_DELAY)
check('allow keeps the other tags', (config['tags']['nosync'], config['tags'][w.BACKUP_MEMBER_TAG]), (True, True))
check('allow keeps the other settings', (config['scope'], config['postgresql']['parameters']['hot_standby_feedback']),
      ('pg', 'off'))
check('the file keeps its mode', oct(os.stat(path).st_mode & 0o777), '0o600')

w.write_config(path, w.set_promotable(w.read_config(path), False))
config = w.read_config(path)
check('forbid puts nofailover back', w.nofailover_of(config), True)
check('forbid restores the backup replay delay', config['postgresql']['parameters']['max_standby_streaming_delay'],
      w.BACKUP_STREAMING_DELAY)


class FakePatroni:
    def __init__(self, members, config=None, dcs_age=1):
        self.members, self.config, self.dcs_age = members, config or {}, dcs_age
        self.calls = []

    def state(self):
        return self.members, self.config, self.dcs_age

    def reload(self):
        self.calls.append('reload')

    def switchover(self, leader, candidate):
        self.calls.append('switchover {0} {1}'.format(leader, candidate))
        return 'ok'


d = watchdog()
patroni = FakePatroni(alone)
w.run_once(d, patroni, path, 0)
check('run: nothing written before the delay', (patroni.calls, w.nofailover_of(w.read_config(path))), ([], True))
check('run: allow after the delay', w.run_once(d, patroni, path, 60), ('allow',))
check('run: allow reloads Patroni', patroni.calls, ['reload'])
check('run: allow drops the tag on disk', w.nofailover_of(w.read_config(path)), False)
with open(os.path.join(work, 'psql.calls')) as f:
    calls = f.read()
check('run: allow ends the sessions that hold back replay', 'pg_terminate_backend' in calls, True)

patroni = FakePatroni(healthy)
check('run: a leader puts the tag back', w.run_once(watchdog(), patroni, path, 0), ('forbid',))
check('run: forbid reloads Patroni', patroni.calls, ['reload'])
check('run: forbid writes the tag on disk', w.nofailover_of(w.read_config(path)), True)

d = watchdog()
patroni = FakePatroni([leader, member('pg-0')])
w.run_once(d, patroni, path, 0)
w.run_once(d, patroni, path, 30)
check('run: hand back through a switchover', patroni.calls, ['switchover {0} pg-0'.format(OWN)])

print('\n{0} passed, {1} failed'.format(passes, failures))
sys.exit(1 if failures else 0)
EOF
