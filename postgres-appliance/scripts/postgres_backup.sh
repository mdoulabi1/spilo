#!/bin/bash

function log
{
    echo "$(date "+%Y-%m-%d %H:%M:%S.%3N") - $0 - $*"
}

[[ -z $1 ]] && echo "Usage: $0 PGDATA" && exit 1

log "I was called as: $0 $*"


readonly PGDATA=$1
DAYS_TO_RETAIN=$BACKUP_NUM_TO_RETAIN

# customization: dedicated backup member.
#
# The postgres-operator can run a backup member, an extra pod that only takes
# backups (SPILO_BACKUP_MEMBER=true). While Patroni reports it running, every
# other member leaves base backups to it. The backup member keeps backing up
# even after an admin allowed it to become the primary in an emergency.
if [[ "$SPILO_BACKUP_MEMBER" != "true" ]] && "$(dirname "$0")/backup_member_running.py"; then
    log "A backup member is running, leaving base backups to it"
    exit 0
fi

IN_RECOVERY=$(psql -tXqAc "select pg_catalog.pg_is_in_recovery()")
readonly IN_RECOVERY
if [[ $IN_RECOVERY == "f" ]]; then
    [[ "$WALG_BACKUP_FROM_REPLICA" == "true" && "$SPILO_BACKUP_MEMBER" != "true" ]] && log "Cluster is not in recovery, not running backup" && exit 0
elif [[ $IN_RECOVERY == "t" ]]; then
    [[ "$WALG_BACKUP_FROM_REPLICA" != "true" ]] && log "Cluster is in recovery, not running backup" && exit 0
else
    log "ERROR: Recovery state unknown: $IN_RECOVERY" && exit 1
fi

# customization: single-producer guard for replica/standby backups.
#
# WALG_BACKUP_FROM_REPLICA=true only answers "is a non-primary instance
# allowed to back up at all?". It has no concept of *which* non-primary
# instance should do it. If a cluster has more than one replica (or a
# standby_leader plus one or more cascading standbys) and all of them carry
# WALG_BACKUP_FROM_REPLICA=true, every single one of them independently
# satisfies the recovery-state check above and would run "wal-g backup-push"
# concurrently against the *same* WAL-G repository -- multiple full base
# backups racing each other, multiplying network/disk/CPU load and making
# retention (wal-g delete before FIND_FULL) reason about overlapping runs.
#
# WALG_BACKUP_POD_ORDINAL restricts the replica/standby backup to exactly one
# Kubernetes Pod, identified by its StatefulSet ordinal suffix (the trailing
# "-N" in the Pod's hostname, e.g. "chat-pg-1" -> ordinal "1"). Leave it unset
# for a single-instance replica/standby (the common case), or when
# WALG_BACKUP_FROM_REPLICA is not "true" (this guard only applies to the
# replica/standby backup path).
if [[ "$WALG_BACKUP_FROM_REPLICA" == "true" && -n "$WALG_BACKUP_POD_ORDINAL" ]]; then
    THIS_ORDINAL="${HOSTNAME##*-}"
    if [[ "$THIS_ORDINAL" != "$WALG_BACKUP_POD_ORDINAL" ]]; then
        log "Not the designated backup replica/standby (this pod ordinal=$THIS_ORDINAL," \
            "designated=$WALG_BACKUP_POD_ORDINAL), not running backup"
        exit 0
    fi
fi

export WALG_COMPRESSION_METHOD="${WALG_BACKUP_COMPRESSION_METHOD:-$WALE_BACKUP_COMPRESSION_METHOD}"
export PGHOST=/var/run/postgresql

# push a new base backup
log "producing a new backup"
# We reduce the priority of the backup for CPU consumption
nice -n 5 wal-g backup-push "$PGDATA"

# Collect all backups and sort them by modification time
mapfile -t backup_records < <(wal-g backup-list 2>/dev/null |
    sed '0,/^\(backup_\)\?name\s*\(last_\)\?modified\s*/d' |
    awk '{ print $1, $2 }' |
    sort -k2r
    )

# leave at least 2 days base backups and/or 2 backups
[[ "$BACKUP_NUM_TO_RETAIN" -lt 2 ]] && BACKUP_NUM_TO_RETAIN=2
[[ "$DAYS_TO_RETAIN" -lt 2 ]] && DAYS_TO_RETAIN=2

# Compute total after collection
TOTAL=${#backup_records[@]}
BEFORE=""
NOW=$(date +%s -u)
readonly NOW

for ((index=BACKUP_NUM_TO_RETAIN-1; index<TOTAL; index++)); do
    last_modified=$(date +%s -ud "${backup_records[$index]##* }")
    if (( (NOW - last_modified) / 86400 >= DAYS_TO_RETAIN )); then
        BEFORE="${backup_records[$index]%% *}"
        break
    fi
done

if [[ -z $BEFORE ]]; then
    log "No backups older than $DAYS_TO_RETAIN days found, not deleting any"
    exit 0
fi

if [[ $TOTAL -gt $BACKUP_NUM_TO_RETAIN ]]; then
    wal-g delete before FIND_FULL "$BEFORE" --confirm
else
    log "There are only $TOTAL backups, not deleting any"
fi
