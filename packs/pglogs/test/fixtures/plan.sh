#!/bin/sh
# Only this disposable session loads auto_explain. The reader never enables it.
set -eu
psql -XAtqw -v ON_ERROR_STOP=1 <<'SQL'
LOAD 'auto_explain';
SET auto_explain.log_format = json;
SET auto_explain.log_analyze = on;
SET auto_explain.log_buffers = on;
SET auto_explain.log_min_duration = 0;
SELECT count(*) FROM pg_class WHERE relname = 'never_emit_this';
SQL
for turn in 1 2 3 4 5 6 7 8 9 10; do
  psql -XAtqw -v ON_ERROR_STOP=1 -c "SELECT pg_read_file(pg_current_logfile('jsonlog'))" > /tmp/export.jsonl
  if grep -q 'Query Text' /tmp/export.jsonl; then
    exit 0
  fi
  sleep 1
done
exit 1
