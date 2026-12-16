#!/bin/sh
set -eu
exec python3 -I - "$@" <<'PY'
"""Read the stats console. Only fixed SHOW commands reach this endpoint."""
import csv
import io
import json
import os
import re
import subprocess
import sys
import time


def name(value):
    return value if value and re.fullmatch('[a-zA-Z0-9_.@-]{1,63}', value) else None


def count(row, field):
    value = row.get(field)
    if value in (None, ''):
        return None
    if not re.fullmatch(r'\d{1,20}', value):
        raise ValueError()
    return int(value)


def snapshot(churn):
    # No application libpq endpoint, service, startup options or credentials.
    env = {k: v for k, v in os.environ.items() if k in ('PATH', 'LANG', 'LC_ALL')}
    for setting in ('HOST', 'USER', 'PORT', 'PASSWORD', 'SSLMODE', 'SSLROOTCERT'):
        if 'PGBOUNCER_' + setting in os.environ:
            env['PG' + setting] = os.environ['PGBOUNCER_' + setting]
    if not all(env.get(k) for k in ('PGHOST', 'PGUSER', 'PGPASSWORD')):
        sys.exit('Configure a dedicated PgBouncer console and stats user.')
    env.setdefault('PGPORT', '6432')
    env.update(PGCONNECT_TIMEOUT='4', PGCLIENTENCODING='UTF8')
    commands = ['VERSION', 'POOLS', 'STATS', 'SERVERS'] if churn else ['VERSION', 'POOLS', 'STATS', 'DATABASES', 'USERS']
    argv = ['psql', '-Xqw', '--csv', '-v', 'ON_ERROR_STOP=1', '-d', 'pgbouncer']
    for cmd in commands:
        argv.extend(['-c', 'SHOW ' + cmd, '-c', r'\echo'])
    with subprocess.Popen(argv, env=env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as proc:
        raw = proc.stdout.read(4194305)
        if len(raw) > 4194304:
            proc.kill()
            sys.exit('PgBouncer console response exceeds 4 MiB.')
        if proc.wait() != 0:
            sys.exit('PgBouncer console read failed. Check the stats user and endpoint.')
    reader = csv.reader(io.StringIO(raw.decode('utf-8')), strict=True)
    tables = {}
    for cmd in commands:
        header = next(reader)
        rows = []
        for values in reader:
            if not values:
                break
            if len(header) != len(values):
                raise ValueError()
            rows.append(dict(zip(header, values)))
        tables[cmd] = rows
    version = tables['VERSION'][0]['version']
    if not re.fullmatch(r'PgBouncer [0-9.]{1,20}', version):
        raise ValueError()
    return tables, version


def index(rows, field):
    return {row[field]: row for row in rows}


def servers(rows, db, user):
    return {s['id'] for s in rows if s['database'] == db and s['user'] == user and s.get('id')}


def main(action, *args):
    churn = action == 'pool_churn'
    if churn:
        initial, version = snapshot(True)
        start = time.monotonic()
        time.sleep(int(args[0]))
    tables, current = snapshot(churn)
    seconds = round(time.monotonic() - start, 3) if churn else None
    dbs = index(tables.get('DATABASES', []), 'name')
    users = index(tables.get('USERS', []), 'name')
    stats = index(tables['STATS'], 'database')
    pools = [p for p in tables['POOLS'] if p['database'] != 'pgbouncer']
    pools.sort(key=lambda p: (int(p['cl_waiting']), int(p['maxwait']), int(p['cl_active'])), reverse=True)
    result = []
    for p in pools[:8]:
        db, user = p['database'], p['user']
        wait = count(p, 'maxwait_us')
        row = dict(database=name(db), user=name(user), clients=int(p['cl_active']), waiting=int(p['cl_waiting']),
                   max_wait_us=int(p['maxwait'])*1000000 + (wait or 0),
                   active=int(p['sv_active']), idle=int(p['sv_idle']), login=count(p, 'sv_login'),
                   mode=name(p.get('pool_mode')))
        if not churn:
            d, u = dbs.get(db, {}), users.get(user, {})
            for key in ('pool_size', 'reserve_pool_size'):
                row[key] = count(u, key) if u.get(key) else count(d, key)
            row.update(database_limit=count(d, 'max_connections'), user_limit=count(u, 'max_user_connections'),
                       database_client_limit=count(d, 'max_client_connections'),
                       user_client_limit=count(u, 'max_user_client_connections'),
                       database_wait_us_total=count(stats.get(db, {}), 'total_wait_time'))
        else:
            prior_stats = index(initial['STATS'], 'database').get(db, {})
            prior = next((r for r in initial['POOLS'] if (r['database'], r['user']) == (db, user)), {})
            row.update(previous_waiting=count(prior, 'cl_waiting'), previous_login=count(prior, 'sv_login'),
                       previous_active=count(prior, 'sv_active'), previous_idle=count(prior, 'sv_idle'))
            # PgBouncer publishes these counters per database. A pool with
            # multiple users shares the same numbers. Do not sum across users.
            changes = {}
            for key in ('query_count', 'xact_count', 'xact_time', 'wait_time', 'server_assignment_count'):
                a = count(prior_stats, 'total_' + key)
                b = count(stats.get(db, {}), 'total_' + key)
                if a is not None and b is not None:
                    changes[key] = b - a
            comparable = bool(prior and changes and version == current and min(changes.values()) >= 0)
            row['comparable'] = comparable
            if not comparable:
                changes.clear()
            before = servers(initial['SERVERS'], db, user)
            after = servers(tables['SERVERS'], db, user)
            row.update(db_queries=changes.get('query_count'), db_transactions=changes.get('xact_count'),
                       db_xact_us=changes.get('xact_time'), db_wait_us=changes.get('wait_time'),
                       db_assignments=changes.get('server_assignment_count'),
                       new_servers_seen=len(after-before) if comparable and after else None)
        result.append(row)
    print(json.dumps(dict(version=current, elapsed_seconds=seconds, pools=result, omitted=len(pools)-len(result)),
                     separators=(',', ':')))


try:
    main(*sys.argv[1:])
except (ValueError, KeyError, OSError, TypeError, csv.Error, StopIteration, IndexError):
    sys.exit('Unsupported PgBouncer console output or configuration.')
PY
