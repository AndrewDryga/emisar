#!/bin/sh
set -eu
exec python3 -I - <<'PY'
import datetime
import json
import os
import re
import subprocess
import sys
import time


def label(value):
    if not re.fullmatch(r'[0-9]{8}-[0-9]{6}F(?:_[0-9]{8}-[0-9]{6}[DI])?', value):
        raise ValueError()
    return value


def segment(value):
    if value is not None and not re.fullmatch('[0-9A-F]{24}', value):
        raise ValueError()
    return value


def number(value):
    if type(value) is not int or not 0 <= value < 2**63:
        raise ValueError()
    return value


def backup(entry, available):
    refs = entry['reference'] or []
    name = label(entry['label'])
    return dict(label=name, stop_epoch=number(entry['timestamp']['stop']),
                age_seconds=int(time.time()) - entry['timestamp']['stop'],
                full_label=name.split('_')[0], reference_count=len(refs),
                references_present=all(ref in available for ref in refs)
                and name.split('_')[0] in available,
                wal_start=segment(entry['archive']['start']), wal_stop=segment(entry['archive']['stop']))


def main():
    stanza = os.environ['PGBACKREST_STANZA']
    if not re.fullmatch('[A-Za-z0-9_.-]{1,63}', stanza):
        raise ValueError()
    # The command can return zero even if a repo or stanza is missing.
    with subprocess.Popen(['pgbackrest', '--stanza=' + stanza, '--output=json', 'info'],
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as proc:
        raw = proc.stdout.read(8*1024*1024 + 1)
        if len(raw) > 8*1024*1024:
            proc.kill()
            sys.exit('Repository metadata exceeds 8 MiB.')
        if proc.wait() != 0:
            sys.exit('pgBackRest info failed. Check read access and configuration.')
    info, = json.loads(raw)
    if info['name'] != stanza:
        raise ValueError()
    repos = []
    for repo in info['repo'][:4]:
        rid = number(repo['key'])
        history = [number(db['id']) for db in info['db'] if db['repo-key'] == rid]
        dbid = max(history, default=None)
        def current(item):
            return item['database']['repo-key'] == rid and item['database']['id'] == dbid
        entries = [b for b in info['backup'] if current(b)]
        valid = {label(b['label']): b for b in entries if b.get('error') is False}
        row = dict(repo=rid, status_code=number(repo['status']['code']), database_history=dbid,
                   excluded=len(entries)-len(valid), wal_min=None, wal_max=None)
        for a in info['archive']:
            if current(a):
                row.update(wal_min=segment(a['min']), wal_max=segment(a['max']))
        for kind in ('full', 'incr', 'diff'):
            latest = max((b for b in valid.values() if b['type'] == kind),
                         key=lambda b: b['timestamp']['stop'], default=None)
            row[kind] = backup(latest, valid) if latest else None
        repos.append(row)
    verified = os.environ.get('PG_LAST_RESTORE_UTC') or None
    if verified:
        datetime.datetime.strptime(verified, '%Y-%m-%dT%H:%M:%SZ')
    print(json.dumps(dict(stanza=stanza, status_code=number(info['status']['code']),
                          repositories=repos, omitted=len(info['repo'])-len(repos),
                          operator_reported_restore_utc=verified, wal_continuity='unverified'),
                     separators=(',', ':')))


try:
    main()
except (OSError, TypeError, KeyError, ValueError, RecursionError):
    sys.exit('Invalid pgBackRest configuration or unsupported info response.')
PY
