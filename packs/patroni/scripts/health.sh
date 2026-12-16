#!/bin/sh
set -eu
exec python3 -I - <<'PY'
import datetime
import http.client
import json
import os
import re
import subprocess
import sys
import urllib.parse


def get(api, path):
    # Do not follow redirects or contact any URLs returned by the DCS.
    base = urllib.parse.urlsplit(api)
    if base.scheme not in ('http', 'https') or not base.hostname or base.username is not None or base.path not in ('', '/') or base.query or base.fragment:
        raise ValueError()
    client = http.client.HTTPSConnection if base.scheme == 'https' else http.client.HTTPConnection
    conn = client(base.hostname, base.port, timeout=2)
    try:
        conn.request('GET', path)
        response = conn.getresponse()
        if path == '/leader' and response.status == 503:
            return False
        if response.status != 200:
            raise ValueError()
        if path == '/leader':
            return True
        data = response.read(262145)
        if len(data) > 262144:
            raise ValueError()
        return json.loads(data)
    finally:
        conn.close()


def observe(name, target, scope):
    status = get(target['api'], '/patroni')
    if status['patroni']['name'] != name or status['patroni']['scope'] != scope:
        raise ValueError()
    leader = get(target['api'], '/leader')
    env = {k: os.environ[k] for k in ('PATH', 'PGDATABASE', 'PGUSER', 'PGPASSWORD', 'PGSSLMODE', 'PGSSLROOTCERT') if k in os.environ}
    env.update(PGHOST=target['host'], PGPORT=str(target.get('port', 5432)), PGCONNECT_TIMEOUT='2')
    sql = ("SET LOCAL statement_timeout='2s'; SET LOCAL lock_timeout='1s'; "
           "SELECT pg_is_in_recovery(), extract(epoch FROM pg_postmaster_start_time())")
    process = subprocess.run(['psql', '-XAtqw', '-v', 'ON_ERROR_STOP=1', '-c', sql], env=env,
                             stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True, timeout=5)
    recovery, started = process.stdout.decode().strip().split('|')
    expected = datetime.datetime.fromisoformat(status['postmaster_start_time'])
    if recovery not in ('t', 'f') or expected.tzinfo is None or abs(expected.timestamp()-float(started)) > 0.000001:
        raise ValueError()
    return status, leader, recovery == 't'


def metric(value):
    return value if type(value) is int and 0 <= value < 2**64 else None


def main():
    scope = os.environ['PATRONI_SCOPE']
    targets = json.loads(os.environ['PATRONI_MEMBERS'])
    if not isinstance(targets, dict) or not 1 <= len(targets) <= 6:
        raise ValueError()
    if not all(re.fullmatch('[a-zA-Z0-9_.-]{1,63}', x) for x in [scope, *targets]):
        raise ValueError()
    errors = (ValueError, AttributeError, KeyError, OSError, TypeError, http.client.HTTPException,
              subprocess.SubprocessError, RecursionError)
    cluster = {}
    for target in targets.values():
        try:
            info = get(target['api'], '/cluster')
            if info.get('scope') != scope:
                continue
            members = {r['name']: r for r in info['members']}
            if len(members) == len(info['members']):
                cluster = members
                break
        except errors:
            continue
    result = []
    for name, target in targets.items():
        meta = cluster.get(name, {})
        role, state = meta.get('role'), meta.get('state')
        row = dict(name=name, role=role if role in ('leader','standby_leader','replica','sync_standby','quorum_standby') else None,
                   state=state if state in ('running','streaming','stopped','starting','start failed','in archive recovery') else None,
                   lag_bytes=metric(meta.get('lag')), timeline=metric(meta.get('timeline')),
                   leader_lock=None, in_recovery=None, pending_restart=None, comparison='unavailable')
        try:
            status, lock, recovery = observe(name, target, scope)
            row.update(leader_lock=lock, in_recovery=recovery, pending_restart=status.get('pending_restart') is True)
            if row['role'] and row['state'] and row['timeline'] is not None:
                expected = 'primary' if role == 'leader' else 'standby_leader' if role == 'standby_leader' else 'replica'
                # /cluster projects the DCS replication state for a standby.
                member_state = (status.get('replication_state') or status['state']) if recovery else status['state']
                agrees = (lock == (role in ('leader', 'standby_leader')) and recovery == (role != 'leader')
                          and status['role'] == expected and status['timeline'] == row['timeline']
                          and status['state'] == 'running' and member_state == state)
                row['comparison'] = 'agrees' if agrees else 'conflict'
        except errors:
            pass
        result.append(row)
    leaders = [r for r in result if r['leader_lock']]
    ok = (set(targets) == set(cluster) and len(leaders) == 1
          and all(r['comparison'] == 'agrees' for r in result))
    writer = leaders[0]['name'] if ok and not leaders[0]['in_recovery'] else None
    print(json.dumps(dict(scope=scope, writer=writer, needs_review=not ok, members=result,
                          unconfigured_members=len(set(cluster)-set(targets))), separators=(',', ':')))


try:
    main()
except (OSError, ValueError, AttributeError, KeyError, TypeError):
    sys.exit('Invalid Patroni configuration or malformed member response.')
PY
