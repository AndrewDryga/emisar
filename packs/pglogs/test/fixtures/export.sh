#!/bin/sh
# Only this isolated fixture has superuser credentials. The pack reads the
# exported regular file without libpq credentials or database directory access.
set -eu
psql -XAtqw -v ON_ERROR_STOP=1 <<'SQL' >/tmp/request
-- Exercise the server's abbreviated subtree reporting above 100 siblings.
SELECT format('PREPARE fixture_%s AS SELECT 1', i) FROM generate_series(1, 120) i \gexec
SELECT pid, to_char(backend_start AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
       to_char(clock_timestamp() AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
       pg_log_backend_memory_contexts(pid)
FROM pg_stat_activity WHERE pid=pg_backend_pid();
SQL
psql -XAtqw -v ON_ERROR_STOP=1 -c "SET work_mem = '64kB'; SELECT count(*) FROM (SELECT g FROM generate_series(1, 30000) g ORDER BY g DESC) sorted"
for turn in 1 2 3 4 5 6 7 8 9 10; do
  psql -XAtqw -v ON_ERROR_STOP=1 -c "SELECT pg_read_file(pg_current_logfile('jsonlog'))" > /tmp/export.jsonl
  if grep -q 'Grand total:' /tmp/export.jsonl && grep -q 'temporary file:' /tmp/export.jsonl; then
    exit 0
  fi
  sleep 1
done
exit 1
