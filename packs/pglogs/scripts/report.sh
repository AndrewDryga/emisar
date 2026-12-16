#!/bin/sh
set -eu
exec python3 -I - "$@" <<'PY'
"""Consume one runner-owned, unsampled PostgreSQL jsonlog export in source order."""
import collections
import datetime as dt
import hashlib
import json
import os
import re
import stat
import sys

UTC = dt.timezone.utc
MAX_BYTES = 8 * 1024 * 1024
MAX_LINES = 12000
NAME = r'[A-Za-z0-9_.-]{1,63}'


def utc(value):
    stamp = dt.datetime.fromisoformat(value.replace(' UTC', '+00:00').replace('Z', '+00:00'))
    if stamp.utcoffset() != dt.timedelta(0):
        raise ValueError()
    return stamp


def identifier(value):
    return value if isinstance(value, str) and re.fullmatch(NAME, value) else None


def integer(value):
    return value if type(value) is int and 0 < value <= 2147483647 else None


# jsonlog can emit an unsigned query ID. Match PostgreSQL's bigint diagnostics.
def query_id(event):
    raw = event.get('query_id')
    if type(raw) is not int or not raw or not -(2**63) <= raw < 2**64:
        return None
    return str(raw - 2**64 if raw >= 2**63 else raw)


def load():
    # The exporter publishes a regular file by atomic rename. Never read a
    # device, FIFO or symlink, and never follow a path from action arguments.
    path = os.environ['PGLOG_EXPORT']
    if not os.path.isabs(path):
        raise ValueError()
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW), 'rb') as file:
        before = os.fstat(file.fileno())
        if not stat.S_ISREG(before.st_mode):
            raise ValueError()
        start = max(0, before.st_size - MAX_BYTES)
        file.seek(start)
        data = file.read(MAX_BYTES)
        after = os.stat(path, follow_symlinks=False)
        if not os.path.samestat(before, after) or before.st_size != after.st_size or before.st_mtime_ns != after.st_mtime_ns:
            sys.exit('Log export changed during the read. Retry with a stable snapshot.')
    lines = data.rsplit(b'\n', MAX_LINES + 1)
    clipped = bool(start or len(lines) > MAX_LINES + 1)
    if clipped:
        lines = lines[1:]
    records = []
    invalid = not lines or bool(lines[-1])
    seen = set()
    for raw in lines[:-1]:
        if not raw.strip():
            continue
        try:
            r = json.loads(raw)
            if not isinstance(r, dict) or not isinstance(r.get('message'), str) or not integer(r.get('pid')):
                raise ValueError()
            when = utc(r['timestamp'])
            identity = (r['session_id'], integer(r['line_num']))
            if not identifier(identity[0]) or not identity[1] or identity in seen:
                raise ValueError()
            seen.add(identity)
            records.append((when, r))
        except (AttributeError, KeyError, TypeError, ValueError, RecursionError):
            invalid = True
    return records, clipped, invalid


# Only fixed allocator names can leave the runner. Identifiers after "used"
# include index names or fragments of SQL, and never form a group.
CONTEXTS = {
    'CacheMemoryContext', 'TopMemoryContext', 'ExecutorState', 'ExprContext', 'MessageContext',
    'PortalContext', 'TopPortalContext', 'TopTransactionContext', 'TupleSort main',
    'TupleSort sort', 'TupleSort caller tuples', 'HashTableContext', 'HashBatchContext',
    'CachedPlan', 'CachedPlanSource', 'SPI Proc', 'SPI Exec', 'PL/pgSQL function',
    'PL/pgSQL cast cache', 'index info', 'Relcache by OID', 'WAL record construction',
    'Timezones', 'GUCMemoryContext', 'ErrorContext', 'RowDescriptionContext', 'TupleStore',
}
SIZES = r'(\d{1,19})(?: bytes| total) in \d+ blocks(?: \(\d+ chunks\))?; (?:\d+ empty blocks; )?(\d{1,19}) free(?: \(\d+ chunks\))?; (\d{1,19}) used'


def capture(records, pid, started, asked):
    # jsonlog timestamps have millisecond resolution, session_start has seconds.
    lower = asked.replace(microsecond=asked.microsecond // 1000 * 1000)
    upper = asked + dt.timedelta(seconds=10)
    session = [(t, r) for t, r in records if r['pid'] == pid and lower <= t < upper
               and utc(r['session_start']).replace(microsecond=0) == started.replace(microsecond=0)]
    headers = [i for i, (_, r) in enumerate(session)
               if r.get('error_severity') == 'LOG' and r['message'] == f'logging memory contexts of PID {pid}']
    if not headers:
        return {'status': 'unavailable'}
    if len(headers) != 1:
        return {'status': 'ambiguous'}
    offset = headers[0]
    _, header = session[offset]
    groups = collections.Counter()
    for n, (_, row) in enumerate(session[offset + 1:], 1):
        if row['session_id'] != header['session_id'] or row['line_num'] != header['line_num'] + n:
            break
        if row.get('error_severity') != 'LOG':
            break
        msg = row['message']
        total = re.fullmatch('Grand total: ' + SIZES, msg)
        if total:
            size, free, used = map(int, total.groups())
            if size != free + used or not groups or sum(groups.values()) != used:
                break
            return dict(status='matched', total_bytes=size, used_bytes=used, free_bytes=free,
                        top=[dict(group=k, used_bytes=v) for k, v in groups.most_common(8)])
        line = re.match(r'level: \d+; (.{1,160}?): ' + SIZES + r'(?:$|: )', msg)
        if line:
            group = line[1] if line[1] in CONTEXTS else 'other'
            groups[group] += int(line[4])
        else:
            hidden = re.fullmatch(r'level: \d+; \d+ more child contexts containing ' + SIZES, msg)
            if not hidden:
                break
            groups['summarized_children'] += int(hidden[3])
    return {'status': 'incomplete'}


def memory(rows, result, instance, pid, backend_start, requested_at, previous):
    if result['instance'] != instance:
        sys.exit('The requested instance does not match this export.')
    started, requested = utc(backend_start), utc(requested_at)
    if started > requested:
        raise ValueError()
    result.update(pid=int(pid), backend_start=backend_start, requested_at=requested_at)
    def read(when):
        if result['invalid_records']:
            return {'status': 'incomplete'}
        sample = capture(rows, int(pid), started, when)
        if sample['status'] == 'unavailable' and result['clipped']:
            return {'status': 'incomplete'}
        return sample
    result['current'] = read(requested)
    if previous:
        earlier = utc(previous)
        if not started <= earlier < requested:
            raise ValueError()
        if earlier + dt.timedelta(seconds=10) > requested:
            result['previous'] = result['current'] = {'status': 'ambiguous'}
        else:
            result['previous'] = read(earlier)
        if result['previous']['status'] == result['current']['status'] == 'matched':
            result['used_delta_bytes'] = result['current']['used_bytes'] - result['previous']['used_bytes']


def deadlocks(events):
    groups = collections.Counter()
    reports = []
    for when, r in events:
        if r.get('state_code') != '40P01':
            continue
        app = identifier(r.get('application_name'))
        qid = query_id(r)
        groups[app, qid] += 1
        edges = []
        for line in str(r.get('detail', '')).splitlines():
            match = re.fullmatch(r'Process (\d{1,9}) waits for ([A-Za-z]{1,32}Lock) on (.{1,160}); blocked by process (\d{1,9})\.', line)
            if not match:
                break  # stop before the SQL texts
            obj = re.fullmatch(r'(?:transaction \d{1,10}|relation \d{1,10} of database \d{1,10}|virtual transaction \d{1,10}/\d{1,10})', match[3])
            edges.append(dict(waiter=int(match[1]), blocker=int(match[4]), mode=match[2],
                              lock=obj[0] if obj else None))
        reports.append(dict(at=when.isoformat(), victim_pid=r['pid'], app=app, query_id=qid,
                            edges=edges[:5], edges_truncated=len(edges) > 5))
    for item in reports:
        item['same_app_query_events'] = groups[item['app'], item['query_id']] if item['query_id'] else None
    return reports[::-1]


def errors(events, start):
    types = {'53300': 'connection_limit', '57014': 'cancellation', '40001': 'serialization',
             '53100': 'out_of_space', '40P01': 'deadlock'}
    counts = collections.defaultdict(lambda: [0, 0])
    for when, r in events:
        if r.get('error_severity') not in ('ERROR', 'FATAL', 'PANIC'):
            continue
        code = str(r.get('state_code', ''))
        if not re.fullmatch('[0-9A-Z]{5}', code):
            code = 'unknown'
        kind = types.get(code, 'other')
        if 'conflict with recovery' in r['message']:
            kind = 'recovery_conflict'
        counts[code, kind, identifier(r.get('dbname')), identifier(r.get('application_name'))][when < start] += 1
    return sorted([dict(sqlstate=code, category=kind, database=db, app=app, current=n,
                        previous=p, change=n-p) for (code, kind, db, app), (n, p) in counts.items()],
                  key=lambda r: (r['change'], r['current']), reverse=True)


def spills(events):
    groups = collections.defaultdict(list)
    for _, r in events:
        match = re.fullmatch(r'temporary file: path ".+", size (\d{1,19})', r['message'])
        if match and r.get('error_severity') == 'LOG':
            groups[r['pid'], integer(r.get('leader_pid')), query_id(r), r['session_id']].append(int(match[1]))
    return sorted([dict(pid=pid, leader_pid=leader, query_id=qid, session_id=session,
                        files=len(files), total_bytes=sum(files), largest_bytes=max(files))
                   for (pid, leader, qid, session), files in groups.items()], key=lambda r: -r['total_bytes'])


def vacuums(events, relation):
    items = []
    for when, r in events:
        msg = r['message']
        cancelled = msg.startswith('canceling autovacuum')
        record = r.get('context', '') if cancelled else msg
        target = re.match(r'automatic (?:aggressive )?(?:vacuum(?: to prevent wraparound)?|analyze) of table "([A-Za-z0-9_.-]{1,191})"', record)
        if not target and r.get('backend_type') != 'autovacuum worker':
            continue
        name = target[1] if target else None
        if relation and name != relation:
            continue
        def metric(pattern):
            m = re.search(pattern, msg)
            return int(m[1]) if m else None
        elapsed = re.search(r'elapsed: (\d{1,10}(?:\.\d{1,6})?) s', msg)
        status = 'unsupported'
        if cancelled:
            status = 'cancelled'
        elif target and record.startswith(('automatic vacuum', 'automatic aggressive vacuum')) and 'tuples:' in msg:
            status = 'completed'
        elif target and 'analyze of table' in record:
            continue
        items.append(dict(at=when.isoformat(), relation=name, status=status,
                          tuples_removed=metric(r'tuples: (\d{1,19}) removed'),
                          dead_remaining=metric(r'(\d{1,19}) are dead but not yet removable'),
                          pages_scanned=metric(r'(\d{1,19}) scanned'),
                          wal_bytes=metric(r'WAL usage: [^\n]*? (\d{1,19}) bytes'),
                          index_passes=metric(r'index scans: (\d{1,19})'),
                          duration_ms=round(float(elapsed[1])*1000) if elapsed else None))
    return items[::-1]


# Closed vocabulary only. Relation and index names become comparison hashes.
NODE_TYPES = {
    'Aggregate', 'Append', 'Bitmap Heap Scan', 'Bitmap Index Scan', 'BitmapAnd', 'BitmapOr',
    'CTE Scan', 'Custom Scan', 'Foreign Scan', 'Function Scan', 'Gather', 'Gather Merge',
    'Group', 'Hash', 'Hash Join', 'Incremental Sort', 'Index Only Scan', 'Index Scan',
    'Limit', 'LockRows', 'Materialize', 'Memoize', 'Merge Append', 'Merge Join', 'ModifyTable',
    'Named Tuplestore Scan', 'Nested Loop', 'ProjectSet', 'Recursive Union', 'Result',
    'Sample Scan', 'Seq Scan', 'SetOp', 'Sort', 'Subquery Scan', 'Table Function Scan',
    'Tid Range Scan', 'Tid Scan', 'Unique', 'Values Scan', 'WindowAgg', 'WorkTable Scan',
}
JOIN_TYPES = {'Inner', 'Left', 'Full', 'Right', 'Semi', 'Anti', 'Right Anti', 'Right Semi'}


def fingerprint(value):
    if value is None:
        return None
    data = json.dumps(value, sort_keys=True, ensure_ascii=True, separators=(',', ':'))
    return hashlib.sha256(data.encode()).hexdigest()[:24]


def observed(events, queryid, database, ordinal):
    candidates = []
    for when, row in events:
        if (queryid and query_id(row) != queryid) or (database and row.get('dbname') != database):
            continue
        prefix = re.match(r'duration: (\d{1,12}(?:\.\d{1,6})?) ms\s+plan:\s*', row['message'])
        if prefix:
            candidates.append((when, row, prefix))
    candidates.sort(key=lambda x: x[0], reverse=True)
    position = int(ordinal)-1
    out = dict(status='unavailable', matches=len(candidates), ordinal=position+1, nodes=[], nodes_clipped=False,
               parameters='unknown', at=None, queryid=None, database_hash=None, role_hash=None, settings_hash=None,
               duration_us=None, shared_hit_blocks=None, shared_read_blocks=None, temp_read_blocks=None,
               temp_write_blocks=None, analyzed=None)
    if position >= len(candidates):
        return out
    when, row, prefix = candidates[position]
    db, role = row.get('dbname'), row.get('user')
    out.update(status='unsupported', at=when.isoformat(), queryid=query_id(row),
               database_hash=fingerprint(db) if isinstance(db, str) else None,
               role_hash=fingerprint(role) if isinstance(role, str) else None,
               duration_us=round(float(prefix[1])*1000))
    raw = row['message'][prefix.end():]
    if len(raw) > 524288:
        out.update(status='oversized', nodes_clipped=True)
        return out

    # Ignore unrecognized properties completely. Do not recurse over operator
    # trees, format expressions, or include any PostgreSQL error in a result.
    def number(node, field):
        value = node.get(field)
        if type(value) in (int, float) and 0 <= value <= 9007199254740991:
            return round(value, 3)
        return None

    try:
        doc = json.loads(raw)
        root = doc['Plan']
        settings = doc.get('Settings')
        if isinstance(settings, dict) and all(type(v) in (int, float, str, bool) for v in settings.values()):
            out['settings_hash'] = fingerprint(settings)
        pending = [(None, root)]
        nodes = []
        while pending and len(nodes) < 12:
            parent, node = pending.pop()
            kind = node['Node Type']
            join = node.get('Join Type')
            rel, index = node.get('Relation Name'), node.get('Index Name')
            disk = number(node, 'Disk Usage')
            if node.get('Sort Space Type') == 'Disk':
                disk = number(node, 'Sort Space Used')
            nodes.append(dict(parent=parent, kind=kind if kind in NODE_TYPES else 'other',
                              join=join if join in JOIN_TYPES else None,
                              relation_hash=fingerprint([node.get('Schema'), rel]) if isinstance(rel, str) else None,
                              index_hash=fingerprint(index) if isinstance(index, str) else None,
                              estimated_rows=number(node, 'Plan Rows'), actual_rows=number(node, 'Actual Rows'),
                              loops=number(node, 'Actual Loops'), disk_kb=disk,
                              workers_planned=number(node, 'Workers Planned'),
                              workers_launched=number(node, 'Workers Launched')))
            children = node.get('Plans', [])
            if not isinstance(children, list):
                return out
            pending.extend((len(nodes)-1, child) for child in reversed(children))
        out.update(status='observed', nodes=nodes, nodes_clipped=bool(pending),
                   analyzed=nodes[0]['loops'] is not None,
                   shared_hit_blocks=number(root, 'Shared Hit Blocks'), shared_read_blocks=number(root, 'Shared Read Blocks'),
                   temp_read_blocks=number(root, 'Temp Read Blocks'), temp_write_blocks=number(root, 'Temp Written Blocks'))
    except (ValueError, TypeError, KeyError, AttributeError, RecursionError, OverflowError):
        pass
    return out


def main(action, *args):
    instance = identifier(os.environ['PGLOG_INSTANCE'])
    if not instance:
        raise ValueError()
    rows, clipped, invalid = load()
    result = dict(instance=instance, clipped=clipped, invalid_records=invalid, records=len(rows))
    if action == 'memory_contexts':
        memory(rows, result, *args)
    else:
        seconds, end = args[:2]
        stop = utc(end) if end else dt.datetime.now(UTC)
        interval = dt.timedelta(seconds=int(seconds))
        start = stop - interval
        earliest = start - interval if action == 'error_bursts' else start
        events = [(t, r) for t, r in rows if earliest <= t < stop]
        result.update(window_start=start.isoformat(), window_end=stop.isoformat(),
                      export_from=min((t.isoformat() for t, _ in rows), default=None),
                      export_to=max((t.isoformat() for t, _ in rows), default=None))
        if action == 'observed_plan':
            result.update(observed(events, *args[2:]))
            print(json.dumps(result, separators=(',', ':')))
            return
        if action == 'error_bursts':
            items = errors(events, start)
        elif action == 'spill_report':
            items = spills(events)
        elif action == 'vacuum_report':
            items = vacuums(events, args[2])
        else:
            items = deadlocks(events)
        limit = 4 if action == 'deadlock_report' else 10
        result.update(items=items[:limit], omitted=len(items[limit:]))
    print(json.dumps(result, separators=(',', ':')))


try:
    main(*sys.argv[1:])
except (ValueError, TypeError, AttributeError, KeyError, OSError, OverflowError):
    sys.exit('Cannot read the configured PostgreSQL jsonlog export or parse UTC timestamps.')
PY
