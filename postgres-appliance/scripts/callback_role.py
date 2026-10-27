#!/usr/bin/env python3

import json
import logging
import os
import socket
import sys
import time
from urllib.parse import urlsplit

import requests
import requests.exceptions
import yaml

KUBE_SERVICE_DIR = '/var/run/secrets/kubernetes.io/serviceaccount/'
KUBE_NAMESPACE_FILENAME = KUBE_SERVICE_DIR + 'namespace'
KUBE_TOKEN_FILENAME = KUBE_SERVICE_DIR + 'token'
KUBE_CA_CERT = KUBE_SERVICE_DIR + 'ca.crt'

def get_kubernetes_api_url():
    host = os.environ.get('KUBERNETES_SERVICE_HOST', 'kubernetes.default.svc.cluster.local')
    port = os.environ.get('KUBERNETES_SERVICE_PORT')

    if '://' in host:
        parsed = urlsplit(host)
        scheme = parsed.scheme or 'https'
        hostname = parsed.hostname or parsed.path
        parsed_port = parsed.port
    else:
        scheme = 'https'
        hostname = host
        parsed_port = None

    if ':' in hostname and not hostname.startswith('[') and hostname.count(':') > 1:
        hostname = f'[{hostname}]'

    effective_port = parsed_port or port
    host_with_port = f'{hostname}:{effective_port}' if effective_port else hostname
    return f'{scheme}://{host_with_port}/api/v1/namespaces'


KUBE_API_URL = get_kubernetes_api_url()

logger = logging.getLogger(__name__)

LABEL = os.environ.get("KUBERNETES_ROLE_LABEL", 'spilo-role')
LEADER_LABEL_VALUE = os.environ.get("KUBERNETES_LEADER_LABEL_VALUE", 'master')
# Patroni 4 reports the leader as "primary" and older versions as "master". The configured
# value above usually does not reach this script because Patroni runs callbacks with a
# stripped environment, so match all of them or the master endpoint is never moved.
LEADER_ROLES = {LEADER_LABEL_VALUE, 'master', 'primary'}
# Patroni runs callbacks with a stripped environment (see runit/patroni/run), so the
# backup member is recognised by its Patroni tag instead of an environment variable
PATRONI_CONFIG_FILE = '/home/postgres/postgres.yml'
BACKUP_MEMBER_TAG = 'spilo_backup_member'
BACKUP_MEMBER_LABEL_VALUE = 'backup'


def read_first_line(filename):
    try:
        with open(filename) as f:
            return f.readline().rstrip()
    except IOError:
        return None


def read_token():
    return read_first_line(KUBE_TOKEN_FILENAME)


def api_patch(namespace, kind, name, entity_name, body, retriable_status_codes=()):
    api_url = '/'.join([KUBE_API_URL, namespace, kind, name])
    count = 0
    while True:
        try:
            token = read_token()
            if token:
                r = requests.patch(api_url, data=body, verify=KUBE_CA_CERT,
                                   headers={'Content-Type': 'application/strategic-merge-patch+json',
                                            'Authorization': 'Bearer {0}'.format(token)})
                if r.status_code in range(200, 206):
                    return
                logger.warning('Unable to change %s: %s', entity_name, r.text)
                if not (r.status_code in (500, 503, 504) or r.status_code in retriable_status_codes or 'retry-after' in r.headers):
                    raise Exception('PATCH {0} failed with status {1}'.format(api_url, r.status_code))
            else:
                logger.warning('Unable to read Kubernetes authorization token')
        except requests.exceptions.RequestException as e:
            logger.warning('Exception when executing PATCH on %s: %s', api_url, e)
        if count >= 10:
            raise Exception('PATCH {0} failed'.format(api_url))
        time.sleep(2 ** count * 0.5)
        count += 1


def change_pod_role_label(namespace, new_role):
    body = json.dumps({'metadata': {'labels': {LABEL: new_role}}})
    api_patch(namespace, 'pods', os.environ['HOSTNAME'], '{} label'.format(LABEL), body)


def change_endpoints(namespace, cluster):
    ip = socket.getaddrinfo(socket.gethostname(), 0, socket.AF_UNSPEC, socket.SOCK_STREAM, 0)[0][4][0]
    ip = os.environ.get('POD_IP', ip)
    body = json.dumps({'subsets': [{'addresses': [{'ip': ip}],
                                    'ports': [{'name': 'postgresql', 'port': 5432, 'protocol': 'TCP'}]}]})
    try:
        api_patch(namespace, 'endpoints', cluster, 'service endpoints', body, retriable_status_codes=(404,))
    except Exception as e:
        logger.warning('Unable to change service endpoints: %s', e)


def is_backup_member():
    try:
        with open(PATRONI_CONFIG_FILE) as f:
            config = yaml.safe_load(f) or {}
    except (IOError, yaml.YAMLError) as e:
        logger.warning('Unable to read %s: %r', PATRONI_CONFIG_FILE, e)
        return False
    return bool((config.get('tags') or {}).get(BACKUP_MEMBER_TAG))


def record_role_change(action, new_role, cluster):
    new_role = None if action == 'on_stop' else new_role
    # the operator's backup member must never be selected by the replica service
    if new_role == 'replica' and is_backup_member():
        new_role = BACKUP_MEMBER_LABEL_VALUE
    logger.debug("Changing the pod's role to %s", new_role)
    pod_namespace = os.environ.get('POD_NAMESPACE', read_first_line(KUBE_NAMESPACE_FILENAME)) or 'default'
    if new_role in LEADER_ROLES:
        change_endpoints(pod_namespace, cluster)
    change_pod_role_label(pod_namespace, new_role)


def main():
    logging.basicConfig(format='%(asctime)s %(levelname)s: %(message)s', level=logging.INFO)
    if len(sys.argv) == 4 and sys.argv[1] in ('on_start', 'on_stop', 'on_role_change', 'on_restart'):
        record_role_change(action=sys.argv[1], new_role=sys.argv[2], cluster=sys.argv[3])
    else:
        sys.exit('Usage: %s <action> <role> <cluster_name>', sys.argv[0])
    return 0


if __name__ == '__main__':
    main()