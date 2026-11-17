#!/usr/bin/env python3
"""Let the backup member take over only when it is the last member left, then hand back.

The postgres-operator runs this on the backup member when backupMember.autoPromotion is
set. The backup member is tagged nofailover, so Patroni never picks it in a normal
failover. This watchdog drops that tag only after the cluster has had no leader and no
regular member for BACKUP_MEMBER_PROMOTION_DELAY seconds, as seen through a fresh view
of the DCS. Patroni then promotes it like any other failover. As soon as a regular member
shows up again before that happens, the tag is put back, so the backup member never
competes with a regular member.

While the backup member is the primary, a regular member that has been streaming with a
small lag for BACKUP_MEMBER_HANDBACK_DELAY seconds gets the primary back through a
regular Patroni switchover, and the tag is put back once the backup member replicates.

The watchdog only reads the local Patroni API and changes the local Patroni
configuration, so it keeps working while the operator is unavailable.
"""

import json
import logging
import os
import ssl
import subprocess
import sys
import time
from urllib.request import Request, urlopen

import yaml

BACKUP_MEMBER_TAG = 'spilo_backup_member'
PATRONI_CONFIG_FILE = '/home/postgres/postgres.yml'
LEADER_ROLES = ('leader', 'standby_leader')
RUNNING_STATES = ('running', 'streaming', 'in archive recovery')
# a backup member replays without cancelling the long dumps that run on it; a primary
# candidate must not wait for them, or the promotion never finishes
BACKUP_STREAMING_DELAY = '-1'
PROMOTION_STREAMING_DELAY = '30s'
# do not trust a DCS view older than this, in seconds: a backup member cut off from the
# DCS must never conclude that the other members are gone
DCS_MAX_AGE = 20

logger = logging.getLogger('backup-member-watchdog')


def env_seconds(name, default):
    try:
        return max(0, int(os.environ.get(name, default)))
    except ValueError:
        return default


class Patroni:
    """The local Patroni REST API"""

    def __init__(self, port):
        self.port = port
        self.scheme = None

    def request(self, path, body=None, timeout=10):
        schemes = [self.scheme] if self.scheme else ['http', 'https']
        last_error = None
        for scheme in schemes:
            context = ssl._create_unverified_context() if scheme == 'https' else None
            data = json.dumps(body).encode('utf-8') if body is not None else None
            request = Request('{0}://localhost:{1}/{2}'.format(scheme, self.port, path), data=data,
                              method='POST' if data is not None else 'GET',
                              headers={'Content-Type': 'application/json'})
            try:
                with urlopen(request, timeout=timeout, context=context) as response:
                    self.scheme = scheme
                    payload = response.read().decode('utf-8')
            except Exception as e:
                last_error = e
                continue
            try:
                return json.loads(payload)
            except ValueError:
                return payload
        raise last_error

    def state(self):
        """Returns the members, the dynamic configuration and the age of the DCS view"""
        status = self.request('patroni')
        last_seen = status.get('dcs_last_seen')
        dcs_age = time.time() - last_seen if last_seen else None
        return self.request('cluster').get('members', []), self.request('config'), dcs_age

    def reload(self):
        self.request('reload', {})

    def switchover(self, leader, candidate):
        return self.request('switchover', {'leader': leader, 'candidate': candidate}, timeout=60)


def is_backup_member(member):
    return bool((member.get('tags') or {}).get(BACKUP_MEMBER_TAG))


def lag_bytes(member):
    lag = member.get('lag')
    return lag if isinstance(lag, int) else None


def unsafe_reason(config):
    """Settings that make promoting the asynchronous backup member wrong or impossible"""
    if config.get('standby_cluster'):
        return 'this is a standby cluster'
    if config.get('synchronous_mode'):
        return 'synchronous_mode is on and the backup member is never a synchronous standby'
    if config.get('failsafe_mode'):
        return 'failsafe_mode is on, so a missing leader key does not mean the primary is gone'
    return None


class Watchdog:

    def __init__(self, own_name, promotion_delay, handback_delay, handback_max_lag):
        self.own_name = own_name
        self.promotion_delay = promotion_delay
        self.handback_delay = handback_delay
        self.handback_max_lag = handback_max_lag
        self.alone_since = None
        self.handback_since = None
        self.last_reason = None

    def note(self, reason):
        if reason != self.last_reason:
            logger.info(reason)
            self.last_reason = reason

    def handback_candidate(self, members):
        candidates = [m for m in members if not is_backup_member(m) and m.get('name') != self.own_name
                      and m.get('state') == 'streaming' and not (m.get('tags') or {}).get('nofailover')
                      and lag_bytes(m) is not None and lag_bytes(m) <= self.handback_max_lag]
        return min(candidates, key=lag_bytes) if candidates else None

    def decide(self, members, config, dcs_age, nofailover, now):
        """Returns ('allow',), ('forbid',), ('switchover', candidate) or None"""
        if dcs_age is None or dcs_age > DCS_MAX_AGE:
            self.alone_since = self.handback_since = None
            self.note('the DCS view is stale, not changing anything')
            return None

        leader = next((m for m in members if m.get('role') in LEADER_ROLES), None)
        regular = [m for m in members if m.get('name') != self.own_name and not is_backup_member(m)]

        if leader and leader.get('name') == self.own_name:
            self.alone_since = None
            candidate = self.handback_candidate(members)
            if candidate is None:
                self.handback_since = None
                self.note('the backup member is the primary, waiting for a regular member to catch up')
                return None
            if self.handback_since is None:
                self.handback_since = now
            if now - self.handback_since < self.handback_delay:
                self.note('regular member {0} is streaming, handing the primary back after {1}s'.format(
                    candidate['name'], self.handback_delay))
                return None
            return ('switchover', candidate['name'])

        self.handback_since = None
        if leader or regular:
            self.alone_since = None
            self.note('the cluster has a leader or a regular member, the backup member stays a backup')
            return ('forbid',) if not nofailover else None

        reason = unsafe_reason(config)
        if reason:
            self.alone_since = None
            self.note('the backup member is alone but is not promoted: ' + reason)
            return None

        own = next((m for m in members if m.get('name') == self.own_name), None)
        if own is None or own.get('state') not in RUNNING_STATES:
            self.alone_since = None
            self.note('the backup member is alone but its own Postgres is not running')
            return None

        if self.alone_since is None:
            self.alone_since = now
        if not nofailover:
            return None
        if now - self.alone_since < self.promotion_delay:
            self.note('no leader and no regular member, allowing promotion after {0}s'.format(self.promotion_delay))
            return None
        return ('allow',)


def read_config(path):
    with open(path) as f:
        return yaml.safe_load(f) or {}


def nofailover_of(config):
    return bool((config.get('tags') or {}).get('nofailover'))


def set_promotable(config, promotable):
    """Toggles the nofailover tag and the replay delay that only a backup member wants"""
    tags = config.setdefault('tags', {})
    tags['nofailover'] = not promotable
    postgresql = config.setdefault('postgresql', {})
    parameters = postgresql.setdefault('parameters', {})
    parameters['max_standby_streaming_delay'] = PROMOTION_STREAMING_DELAY if promotable else BACKUP_STREAMING_DELAY
    return config


def write_config(path, config):
    # write next to the real file and rename it, so Patroni never reads a partial file
    real_path = os.path.realpath(path)
    tmp_path = real_path + '.watchdog'
    with open(tmp_path, 'w') as f:
        yaml.safe_dump(config, f, default_flow_style=False)
    os.chmod(tmp_path, os.stat(real_path).st_mode & 0o777)
    os.replace(tmp_path, real_path)


def stop_backup_sessions(config):
    """Ends the dumps that hold back replay, so a promotion does not wait for them"""
    postgresql = config.get('postgresql') or {}
    socket_dirs = str((postgresql.get('parameters') or {}).get('unix_socket_directories') or '/var/run/postgresql')
    superuser = ((postgresql.get('authentication') or {}).get('superuser') or {}).get('username', 'postgres')
    query = ("SELECT count(pg_catalog.pg_terminate_backend(pid)) FROM pg_catalog.pg_stat_activity"
             " WHERE backend_type = 'client backend' AND pid <> pg_catalog.pg_backend_pid();"
             " SELECT pg_catalog.pg_wal_replay_resume() WHERE pg_catalog.pg_is_in_recovery()")
    result = subprocess.run(['psql', '-h', socket_dirs.split(',')[0].strip(), '-U', superuser, '-d', 'postgres',
                             '-XAtc', query], capture_output=True, text=True, timeout=30)
    if result.returncode != 0:
        logger.warning('could not end the sessions on the backup member: %s', result.stderr.strip())
    else:
        logger.info('ended %s session(s) on the backup member', result.stdout.strip().splitlines()[0])


def run_once(watchdog, patroni, config_path, now):
    members, dynamic_config, dcs_age = patroni.state()
    config = read_config(config_path)
    action = watchdog.decide(members, dynamic_config, dcs_age, nofailover_of(config), now)
    if action is None:
        return None

    if action[0] == 'allow':
        logger.warning('no leader and no regular member for %ss: allowing the backup member to be promoted',
                       watchdog.promotion_delay)
        write_config(config_path, set_promotable(config, True))
        patroni.reload()
        stop_backup_sessions(config)
    elif action[0] == 'forbid':
        logger.info('putting the nofailover tag back on the backup member')
        write_config(config_path, set_promotable(config, False))
        patroni.reload()
    elif action[0] == 'switchover':
        logger.warning('handing the primary back to regular member %s', action[1])
        try:
            logger.info('switchover: %s', patroni.switchover(watchdog.own_name, action[1]))
        except Exception as e:
            logger.warning('switchover to %s failed: %s', action[1], e)
        watchdog.handback_since = None
    return action


def main():
    logging.basicConfig(format='%(asctime)s %(levelname)s: backup member watchdog: %(message)s', level=logging.INFO)
    own_name = os.environ.get('HOSTNAME', '')
    if not own_name:
        logger.error('HOSTNAME is not set')
        return 1

    watchdog = Watchdog(own_name,
                        promotion_delay=env_seconds('BACKUP_MEMBER_PROMOTION_DELAY', 60),
                        handback_delay=env_seconds('BACKUP_MEMBER_HANDBACK_DELAY', 60),
                        handback_max_lag=env_seconds('BACKUP_MEMBER_HANDBACK_MAX_LAG', 1024 * 1024))
    patroni = Patroni(os.environ.get('APIPORT', '8008'))
    interval = env_seconds('BACKUP_MEMBER_WATCHDOG_INTERVAL', 5) or 5
    logger.info('started: promotion after %ss alone, hand back after %ss', watchdog.promotion_delay,
                watchdog.handback_delay)

    while True:
        try:
            run_once(watchdog, patroni, PATRONI_CONFIG_FILE, time.time())
        except Exception as e:
            watchdog.alone_since = watchdog.handback_since = None
            watchdog.note('could not check the cluster: {0}'.format(e))
        time.sleep(interval)


if __name__ == '__main__':
    sys.exit(main())
