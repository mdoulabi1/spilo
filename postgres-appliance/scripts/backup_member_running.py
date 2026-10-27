#!/usr/bin/env python3
"""Exit 0 when another Patroni member tagged as the Spilo backup member is running.

The postgres-operator can run a backup member: an extra pod tagged nofailover
and spilo_backup_member that only takes backups. postgres_backup.sh calls this
script on every other member, which then leaves base backups to it. Any other
outcome, including an unreachable Patroni API, exits 1 so the regular backup
rules still apply and backups are never silently skipped.
"""

import json
import os
import ssl
import sys
from urllib.request import urlopen

BACKUP_MEMBER_TAG = 'spilo_backup_member'
RUNNING_STATES = ('running', 'streaming', 'in archive recovery')


def cluster_members():
    port = os.environ.get('APIPORT', '8008')
    for scheme in ('http', 'https'):
        context = ssl._create_unverified_context() if scheme == 'https' else None
        try:
            with urlopen('{0}://localhost:{1}/cluster'.format(scheme, port), timeout=5, context=context) as response:
                return json.load(response).get('members', [])
        except Exception:
            continue
    return None


def backup_member_running(members, own_name):
    for member in members:
        tags = member.get('tags') or {}
        if member.get('name') != own_name and tags.get(BACKUP_MEMBER_TAG) and member.get('state') in RUNNING_STATES:
            return True
    return False


def main():
    members = cluster_members()
    if members is None:
        sys.stderr.write('could not read cluster members from the Patroni API\n')
        return 1
    return 0 if backup_member_running(members, os.environ.get('HOSTNAME', '')) else 1


if __name__ == '__main__':
    sys.exit(main())
