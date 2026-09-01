#!/bin/bash
#
#
# Companion to patroni_wait.sh for the WALG_BACKUP_FROM_REPLICA=true backup
# topology (see launch.sh and postgres_backup.sh).
#
# patroni_wait.sh polls this Pod's own Patroni REST API for a specific role
# (primary by default) before running the wrapped command. That is correct
# for the classic "one primary produces backups" topology, but it is the
# wrong gate for a replica/standby that is supposed to take the backup: a
# replica or a standby_leader never becomes primary, so patroni_wait.sh would
# just time out (default 3600s) and the initial backup would silently never
# run.
#
# This script instead waits only for PostgreSQL itself to accept
# connections (pg_isready), regardless of role. The actual
# primary-vs-replica / recovery-state decision, and the WALG_BACKUP_FROM_REPLICA
# policy check, are left entirely to postgres_backup.sh (it queries
# pg_is_in_recovery() directly). This script only removes the artificial
# "must be primary" precondition; it does not decide who is allowed to back
# up.
#
# IMPORTANT (multi-replica / multi-standby topologies):
# WALG_BACKUP_FROM_REPLICA=true has no built-in leader-election between
# multiple replicas or standbys: if more than one Pod carries this env var
# and satisfies pg_is_in_recovery()=true, EACH of them will run
# postgres_backup.sh and push a base backup to the same WAL-G repository at
# the same time. Do not enable this on more than one Pod at a time unless a
# separate mechanism (e.g. WALG_BACKUP_POD_ORDINAL, see postgres_backup.sh)
# restricts execution to a single designated replica/standby.

ROLE=primary   # unused; kept only for usage text parity with patroni_wait.sh
INTERVAL=5
TIMEOUT=""

if [ -z "$1" ]; then
    cat <<__EOT__
Usage: $(basename "$0") [OPTIONS] [-- COMMAND [ARG1] [ARG2]]

Options:

    -i, --interval  Specify the polling INTERVAL in seconds (default: $INTERVAL)

    -t, --timeout   Fail after TIMEOUT seconds (default: no timeout)

Waits until PostgreSQL is accepting connections (pg_isready), regardless of
Patroni role. It will check every INTERVAL seconds ($INTERVAL).
If TIMEOUT is specified, it will stop trying after TIMEOUT seconds.

Executes COMMAND after PostgreSQL becomes ready. (Default: exit 0)
returns 2 if the request timed out.

Examples:

    $(basename "$0") -- echo "PostgreSQL is ready"
    $(basename "$0") -t 3600 -- /scripts/postgres_backup.sh /home/postgres/pgdata/pgroot/data
__EOT__
    exit 1
fi

while [ $# -gt 0 ]
do
    case $1 in
    -i|--interval)
        INTERVAL=$2
        shift
        ;;
    -t|--timeout)
        TIMEOUT=$2
        shift
        ;;
    --)
        shift
        break
        ;;
    *)
        echo "Unknown option: $1"
        exit 1
        ;;
    esac
    shift
done

if [ $# -gt 0 ]; then
    [ -n "$TIMEOUT" ] && CUTOFF=$(($(date +%s)+TIMEOUT))

    while ! pg_isready -q; do
        [ -n "$TIMEOUT" ] && [ "$CUTOFF" -le "$(date +%s)" ] && exit 2
        sleep "$INTERVAL"
    done

    exec "$@"  # Execute the command that was specified
fi
