"""Replay malformed, deep and wide plans without embedding raw SQL in results."""
import json

with open('/tmp/bounds.jsonl', 'w') as out:
    def log(qid, payload):
        row = dict(timestamp='2026-12-10 00:01:30 UTC', session_start='2026-12-10 00:00:00 UTC',
                   pid=1024, session_id='abc.400', line_num=qid, query_id=qid,
                   error_severity='LOG', message='duration: 1000.123 ms  plan:\n' + payload)
        print(json.dumps(row), file=out)

    unknown = {'Node Type': 'never_emit_this', 'Index Name': 'never_emit_this',
               'Index Cond': 'never_emit_this', 'Relation Name': 'never_emit_this'}
    log(1, json.dumps({'Query Text': 'never_emit_this', 'Plan': {
        'Node Type': 'Append', 'Plans': [unknown] * 15}}))
    log(2, '{"Plan":' + '[' * 2000 + '0' + ']' * 2000 + '}')
    log(3, 'x' * 524289)
