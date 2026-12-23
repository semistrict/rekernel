#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
# 4-CPU SMP pic-mmu integration test for unmodified multi-process PostgreSQL 17:
# initdb, postmaster + forked backends sharing shared_buffers over MAP_SHARED +
# futexes/LWLocks, concurrent client transactions over TCP & Unix sockets,
# CHECKPOINT, clean shutdown, and restart persistence.
set -euo pipefail

PGDATA=/tmp/pgdata
PGLOG=/tmp/pg.log
rm -rf "$PGDATA" "$PGLOG"

echo "=== PostgreSQL 17 4-CPU pic-mmu test ==="
CPUS=$(grep -c '^processor' /proc/cpuinfo || echo 1)
echo "online cpus: $CPUS"
if [ "$CPUS" -lt 2 ]; then
  echo "not ok postgres_smp_cpus: expected SMP (>1 CPU), got $CPUS"
  exit 1
fi

echo "--- step 1: initdb ---"
initdb -D "$PGDATA" -U postgres --auth=trust --no-sync --encoding=UTF8 --locale=C
echo "ok postgres_initdb"

cat >> "$PGDATA/postgresql.conf" <<'EOF'
listen_addresses = '127.0.0.1'
port = 5432
unix_socket_directories = '/tmp'
shared_buffers = 16MB
max_connections = 24
log_min_messages = warning
EOF

cleanup() {
  if [ -f "$PGDATA/postmaster.pid" ]; then
    pg_ctl -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

echo "--- step 2: start postmaster ---"
pg_ctl -D "$PGDATA" -l "$PGLOG" -w -t 60 start
pg_isready -h 127.0.0.1 -p 5432 -U postgres
pg_isready -h /tmp -p 5432 -U postgres
echo "ok postgres_start_postmaster"

echo "--- step 3: verify multi-process backends & schema setup ---"
SHM_TYPES=$(psql -h 127.0.0.1 -p 5432 -U postgres -d postgres -tAc "SELECT current_setting('shared_memory_type') || '/' || current_setting('dynamic_shared_memory_type');")
echo "shared_memory_type/dynamic_shared_memory_type: $SHM_TYPES"
PROC_COUNT=$(psql -h 127.0.0.1 -p 5432 -U postgres -d postgres -tAc "SELECT count(*) FROM pg_stat_activity;")
echo "pg_stat_activity count: $PROC_COUNT"
if [ "$PROC_COUNT" -lt 3 ]; then
  echo "not ok postgres_multiprocess: expected >=3 processes in pg_stat_activity, got $PROC_COUNT"
  cat "$PGLOG" || true
  exit 1
fi
echo "ok postgres_multiprocess_aux"

psql -h 127.0.0.1 -p 5432 -U postgres -d postgres -v ON_ERROR_STOP=1 <<'SQL'
CREATE TABLE accounts (
  id INT PRIMARY KEY,
  balance INT NOT NULL
);
INSERT INTO accounts SELECT g, 1000 FROM generate_series(1, 8) g;

CREATE TABLE hot_counter (
  id INT PRIMARY KEY,
  val INT NOT NULL
);
INSERT INTO hot_counter VALUES (1, 0);

CREATE TABLE txlog (
  id SERIAL PRIMARY KEY,
  worker INT NOT NULL,
  backend_pid INT NOT NULL,
  seq INT NOT NULL
);

CREATE TABLE big_nums AS SELECT g AS n, (g * 17) % 997 AS v FROM generate_series(1, 10000) g;
ANALYZE big_nums;
SQL
echo "ok postgres_schema"

echo "--- step 4: 8 concurrent clients exercising forked backends, shared_buffers, row locks & futexes ---"
WORKERS=8
TX_PER_WORKER=25
PIDS=()

run_worker() {
  local wid="$1"
  local host="$2"
  local sqlfile="/tmp/pg_worker_${wid}.sql"
  : > "$sqlfile"
  for seq in $(seq 1 "$TX_PER_WORKER"); do
    local acct=$(( ((wid + seq) % 8) + 1 ))
    cat >> "$sqlfile" <<SQL
BEGIN;
SELECT pg_advisory_xact_lock(42);
UPDATE hot_counter SET val = val + 1 WHERE id = 1;
UPDATE accounts SET balance = balance + 1 WHERE id = ${acct};
INSERT INTO txlog (worker, backend_pid, seq) VALUES (${wid}, pg_backend_pid(), ${seq});
COMMIT;
SQL
  done
  psql -h "$host" -p 5432 -U postgres -d postgres -v ON_ERROR_STOP=1 -q -o /dev/null -f "$sqlfile"
}

for w in $(seq 1 "$WORKERS"); do
  if [ $((w % 2)) -eq 0 ]; then
    host="127.0.0.1"
  else
    host="/tmp"
  fi
  run_worker "$w" "$host" &
  PIDS+=($!)
done

FAIL=0
for pid in "${PIDS[@]}"; do
  if ! wait "$pid"; then
    FAIL=1
  fi
done
if [ "$FAIL" -ne 0 ]; then
  echo "not ok postgres_concurrent_workers: one or more concurrent clients failed"
  cat "$PGLOG" || true
  exit 1
fi

TOTAL_TX=$(psql -h 127.0.0.1 -p 5432 -U postgres -d postgres -tAc "SELECT count(*) FROM txlog;")
DISTINCT_PIDS=$(psql -h 127.0.0.1 -p 5432 -U postgres -d postgres -tAc "SELECT count(DISTINCT backend_pid) FROM txlog;")
TOTAL_BAL=$(psql -h 127.0.0.1 -p 5432 -U postgres -d postgres -tAc "SELECT sum(balance) FROM accounts;")
HOT_VAL=$(psql -h 127.0.0.1 -p 5432 -U postgres -d postgres -tAc "SELECT val FROM hot_counter WHERE id = 1;")
EXPECTED_TX=$((WORKERS * TX_PER_WORKER))
EXPECTED_BAL=$((8000 + EXPECTED_TX))

echo "total_tx=$TOTAL_TX (expected $EXPECTED_TX) hot_val=$HOT_VAL distinct_backend_pids=$DISTINCT_PIDS total_bal=$TOTAL_BAL (expected $EXPECTED_BAL)"
if [ "$TOTAL_TX" != "$EXPECTED_TX" ] || [ "$HOT_VAL" != "$EXPECTED_TX" ] || [ "$TOTAL_BAL" != "$EXPECTED_BAL" ] || [ "$DISTINCT_PIDS" -lt 2 ]; then
  echo "not ok postgres_concurrent_consistency: tx=$TOTAL_TX hot=$HOT_VAL bal=$TOTAL_BAL pids=$DISTINCT_PIDS"
  cat "$PGLOG" || true
  exit 1
fi
echo "ok postgres_concurrent_transactions"

echo "--- step 4b: parallel query workers (DSM MAP_SHARED + shm_mq across 4 CPUs) ---"
PAR_PLAN=$(psql -h 127.0.0.1 -p 5432 -U postgres -d postgres -tAc "
SET max_parallel_workers_per_gather = 4;
SET parallel_setup_cost = 0;
SET parallel_tuple_cost = 0;
SET min_parallel_table_scan_size = 0;
EXPLAIN SELECT count(*), sum(v) FROM big_nums;")
if ! printf '%s\n' "$PAR_PLAN" | grep -q "Parallel"; then
  echo "not ok postgres_parallel_query: plan did not use parallel workers:"
  printf '%s\n' "$PAR_PLAN"
  exit 1
fi
PAR_RES=$(psql -h 127.0.0.1 -p 5432 -U postgres -d postgres -qtAc "
SET max_parallel_workers_per_gather = 4;
SET parallel_setup_cost = 0;
SET parallel_tuple_cost = 0;
SET min_parallel_table_scan_size = 0;
SELECT count(*) || ':' || sum(v) FROM big_nums;")
SEQ_RES=$(psql -h 127.0.0.1 -p 5432 -U postgres -d postgres -qtAc "
SET max_parallel_workers_per_gather = 0;
SELECT count(*) || ':' || sum(v) FROM big_nums;")
echo "parallel_res=$PAR_RES seq_res=$SEQ_RES"
if [ "$PAR_RES" != "$SEQ_RES" ]; then
  echo "not ok postgres_parallel_query: mismatch par=$PAR_RES seq=$SEQ_RES"
  cat "$PGLOG" || true
  exit 1
fi
echo "ok postgres_parallel_query"

echo "--- step 5: CHECKPOINT & clean shutdown + restart persistence ---"
psql -h 127.0.0.1 -p 5432 -U postgres -d postgres -v ON_ERROR_STOP=1 -c "CHECKPOINT;"
pg_ctl -D "$PGDATA" -m fast -t 60 stop
echo "ok postgres_clean_shutdown"

pg_ctl -D "$PGDATA" -l "$PGLOG" -w -t 60 start
BAL_AFTER=$(psql -h 127.0.0.1 -p 5432 -U postgres -d postgres -tAc "SELECT sum(balance) FROM accounts;")
TX_AFTER=$(psql -h 127.0.0.1 -p 5432 -U postgres -d postgres -tAc "SELECT count(*) FROM txlog;")
if [ "$BAL_AFTER" != "$EXPECTED_BAL" ] || [ "$TX_AFTER" != "$EXPECTED_TX" ]; then
  echo "not ok postgres_restart_persistence: bal=$BAL_AFTER tx=$TX_AFTER"
  cat "$PGLOG" || true
  exit 1
fi
pg_ctl -D "$PGDATA" -m fast -t 60 stop
echo "ok postgres_restart_persistence"
echo "ok postgres_all"
