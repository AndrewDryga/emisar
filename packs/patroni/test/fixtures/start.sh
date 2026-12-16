#!/bin/sh
set -eu
cd /tmp
etcd --data-dir=/tmp/etcd &
patroni /srv/patroni.yml &
until curl -fsS http://127.0.0.1:8008/primary >/dev/null 2>&1; do sleep 1; done
export PATRONI_NAME=standby
export PATRONI_RESTAPI_LISTEN=0.0.0.0:8009 PATRONI_RESTAPI_CONNECT_ADDRESS=patroni:8009
export PATRONI_POSTGRESQL_LISTEN=0.0.0.0:5433 PATRONI_POSTGRESQL_CONNECT_ADDRESS=patroni:5433
export PATRONI_POSTGRESQL_DATA_DIR=/tmp/patroni-standby
exec patroni /srv/patroni.yml
