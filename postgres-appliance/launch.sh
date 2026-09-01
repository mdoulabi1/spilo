#!/bin/sh

if [ -f /a.tar.xz ]; then
    echo "decompressing spilo image..."
    if tar xpJf /a.tar.xz -C / > /dev/null 2>&1; then
        rm /a.tar.xz
        ln -snf dash /bin/sh
    else
        echo "failed to decompress spilo image"
        exit 1
    fi
fi

if [ "$1" = "init" ]; then
    exec /usr/bin/dumb-init -c --rewrite 1:0 -- /bin/sh /launch.sh
fi

sysctl -w vm.dirty_background_bytes=67108864 > /dev/null 2>&1
sysctl -w vm.dirty_bytes=134217728 > /dev/null 2>&1

if [ "$USE_OLD_LOCALES" = "true" ]; then
    ln -snf /usr/lib/locale/locale-archive.18 /run/locale-archive
else
    ln -snf /usr/lib/locale/locale-archive.22 /run/locale-archive
fi

mkdir -p "$PGLOG" "$PGDATA" "$RW_DIR/postgresql" "$RW_DIR/tmp" "$RW_DIR/certs"
if [ "$(id -u)" -ne 0 ]; then
    sed -e "s/^postgres:x:[^:]*:[^:]*:/postgres:x:$(id -u):$(id -g):/" /etc/passwd > "$RW_DIR/tmp/passwd"
    cat "$RW_DIR/tmp/passwd" > /etc/passwd
    rm "$RW_DIR/tmp/passwd"
fi

## Ensure all logfiles exist, most appliances will have
## a foreign data wrapper pointing to these files
for i in $(seq 0 7); do
    if [ "$LOG_SHIP_HOURLY" != "true" ]; then
        if [ ! -f "${PGLOG}/postgresql-${i}.csv" ]; then
            touch "${PGLOG}/postgresql-${i}.csv"
        fi
    else
        for h in $(seq -w 0 23); do
            if [ ! -f "${PGLOG}/postgresql-${i}-${h}.csv" ]; then
                touch "${PGLOG}/postgresql-${i}-${h}.csv"
            fi
        done
    fi
done
chown -R postgres: "$PGROOT" "$RW_DIR/certs"
chmod -R go-w "$PGROOT"
chmod 01777 "$RW_DIR/tmp"
chmod 0700 "$PGDATA"

WALG_ENV_DIR="${WALG_ENV_DIR:-$WALE_ENV_DIR}"
if [ "$DEMO" = "true" ]; then
    python3 /scripts/configure_spilo.py patroni pgqd certificate pam-oauth2
elif python3 /scripts/configure_spilo.py all; then
    # customization: the upstream initial-backup wrapper always waits
    # for this instance to become "primary" via patroni_wait.sh before running
    # postgres_backup.sh. That hard-codes a primary-only backup topology and
    # never completes (it times out after 3600s) on a cluster that is
    # standby-only or otherwise never expected to hold primary on this Pod.
    # When WALG_BACKUP_FROM_REPLICA=true, do not wait for primary at all --
    # just wait for PostgreSQL to accept connections and let
    # postgres_backup.sh decide (it already checks pg_is_in_recovery() and
    # enforces the configured backup-source policy; see postgres_backup.sh
    # and docs/pitr-backup-topology.md for the full rationale and
    # multi-replica caveats).
    if [ "$WALG_BACKUP_FROM_REPLICA" = "true" ]; then
        CMD="/scripts/wait_pg_ready.sh -t 3600 -- envdir $WALG_ENV_DIR /scripts/postgres_backup.sh $PGDATA"
    else
        CMD="/scripts/patroni_wait.sh -t 3600 --role primary -- envdir $WALG_ENV_DIR /scripts/postgres_backup.sh $PGDATA"
    fi
    if [ "$(id -u)" = "0" ]; then
        su postgres -c "PATH=$PATH $CMD" &
    else
        $CMD &
    fi
fi

sv_stop() {
    sv -w 86400 stop patroni
    sv -w 86400 stop /etc/service/*
}

[ ! -d /etc/service ] && exit 1  # /etc/service has not been created due to an error, the container is no-op

trap sv_stop TERM QUIT INT

/usr/bin/runsvdir -P /etc/service &

wait
