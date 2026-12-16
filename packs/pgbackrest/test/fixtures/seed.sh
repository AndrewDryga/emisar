#!/bin/sh
set -eu
initdb --no-sync -D /tmp/data
export PGBACKREST_CONFIG=/srv/pgbackrest.conf PGBACKREST_STANZA=store
pgbackrest --no-online stanza-create
pgbackrest --no-online --type=full backup
sleep 1
echo "work_mem = 8192" >> /tmp/data/postgresql.auto.conf
pgbackrest --no-online --type=incr backup
touch /tmp/seeded
exec sleep infinity
