#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
# 4-CPU SMP pic-mmu integration test for unmodified multi-process Redis 8:
# BGSAVE CoW fork(), concurrent heavy writes during BGSAVE testing CoW page
# isolation across CPUs, SHUTDOWN NOSAVE, and RDB snapshot reload verification.
set -euo pipefail

RDIR=/tmp/redisdata
RLOG=/tmp/redis.log
rm -rf "$RDIR" "$RLOG"
mkdir -p "$RDIR"

echo "=== Redis 8 4-CPU pic-mmu BGSAVE CoW test ==="
CPUS=$(grep -c '^processor' /proc/cpuinfo || echo 1)
echo "online cpus: $CPUS"
if [ "$CPUS" -lt 2 ]; then
  echo "not ok redis_smp_cpus: expected SMP (>1 CPU), got $CPUS"
  exit 1
fi

RPID=""
cleanup() {
  if [ -n "$RPID" ] && kill -0 "$RPID" 2>/dev/null; then
    redis-cli -h 127.0.0.1 -p 6379 SHUTDOWN NOSAVE >/dev/null 2>&1 || kill "$RPID" 2>/dev/null || true
    wait "$RPID" 2>/dev/null || true
  fi
}
trap cleanup EXIT

start_redis() {
  redis-server \
    --port 6379 \
    --bind 127.0.0.1 \
    --dir "$RDIR" \
    --dbfilename dump.rdb \
    --save "" \
    --appendonly no \
    --protected-mode no \
    --logfile "$RLOG" &
  RPID=$!
  for _ in $(seq 1 100); do
    if [ "$(redis-cli -h 127.0.0.1 -p 6379 PING 2>/dev/null || true)" = "PONG" ]; then
      return 0
    fi
    sleep 0.1
  done
  echo "not ok redis_start: server did not respond to PING"
  cat "$RLOG" || true
  exit 1
}

echo "--- step 1: start redis-server ---"
start_redis
echo "ok redis_start"

echo "--- step 2: seed 2000 x ~4 KiB incompressible keys (~8 MiB across >2000 CoW pages) ---"
# Build a 3900-byte high-entropy (incompressible) base64 payload so dump.rdb is ~8 MiB
# and BGSAVE actively overlaps with concurrent CoW writes from the 4 mutator workers.
PAD=$(dd if=/dev/urandom bs=2925 count=1 2>/dev/null | base64 -w 0)
NUM_KEYS=2000
{
  for i in $(seq 0 $((NUM_KEYS - 1))); do
    printf 'SET snap:%04d PRE_%04d_%s\r\n' "$i" "$i" "$PAD"
  done
} | redis-cli -h 127.0.0.1 -p 6379 --pipe >/dev/null

DBSZ=$(redis-cli -h 127.0.0.1 -p 6379 DBSIZE)
if [ "$DBSZ" != "$NUM_KEYS" ]; then
  echo "not ok redis_seed: expected DBSIZE=$NUM_KEYS, got $DBSZ"
  exit 1
fi
echo "ok redis_seed ($DBSZ keys)"

echo "--- step 3: trigger BGSAVE CoW fork() + concurrent mutations across 4 workers ---"
BEFORE_SAVE=$(redis-cli -h 127.0.0.1 -p 6379 LASTSAVE)
# Sleep 1s so LASTSAVE (1-second resolution) is guaranteed to advance after BGSAVE.
sleep 1
BGSAVE_RES=$(redis-cli -h 127.0.0.1 -p 6379 BGSAVE)
echo "BGSAVE response: $BGSAVE_RES"

# Immediately mutate ALL 2000 keys + insert 400 new keys concurrently across 4 clients
# while the forked BGSAVE child is serializing the pre-fork snapshot!
MUT_PAD=$(dd if=/dev/urandom bs=2925 count=1 2>/dev/null | base64 -w 0)
PIDS=()
for w in 0 1 2 3; do
  (
    START=$((w * 500))
    END=$((START + 499))
    {
      for i in $(seq "$START" "$END"); do
        printf 'SET snap:%04d POST_%04d_%s\r\n' "$i" "$i" "$MUT_PAD"
      done
      for j in $(seq 0 99); do
        printf 'SET after:%d:%03d NEW_%d_%03d\r\n' "$w" "$j" "$w" "$j"
      done
    } | redis-cli -h 127.0.0.1 -p 6379 --pipe >/dev/null
  ) &
  PIDS+=($!)
done

for pid in "${PIDS[@]}"; do
  wait "$pid"
done

# Wait for BGSAVE to complete cleanly.
DONE=0
for _ in $(seq 1 300); do
  INFO=$(redis-cli -h 127.0.0.1 -p 6379 INFO persistence | tr -d '\r')
  IN_PROG=$(printf '%s\n' "$INFO" | sed -n 's/^rdb_bgsave_in_progress://p')
  STATUS=$(printf '%s\n' "$INFO" | sed -n 's/^rdb_last_bgsave_status://p')
  NOW_SAVE=$(redis-cli -h 127.0.0.1 -p 6379 LASTSAVE)
  if [ "$IN_PROG" = "0" ] && [ "$STATUS" = "ok" ] && [ "$NOW_SAVE" -gt "$BEFORE_SAVE" ]; then
    DONE=1
    break
  fi
  sleep 0.1
done
if [ "$DONE" -ne 1 ]; then
  echo "not ok redis_bgsave_finish: BGSAVE did not finish cleanly"
  redis-cli -h 127.0.0.1 -p 6379 INFO persistence || true
  cat "$RLOG" || true
  exit 1
fi
echo "ok redis_bgsave_finished"
PERSIST=$(redis-cli -h 127.0.0.1 -p 6379 INFO persistence | tr -d '\r')
printf '%s\n' "$PERSIST" | grep -E '^(rdb_last_bgsave_status|rdb_last_bgsave_time_sec|rdb_last_cow_size|rdb_changes_since_last_save):' || true
COW_SIZE=$(printf '%s\n' "$PERSIST" | sed -n 's/^rdb_last_cow_size://p')
if [ -z "$COW_SIZE" ] || [ "$COW_SIZE" -le 0 ]; then
  echo "not ok redis_cow_accounting: expected rdb_last_cow_size > 0, got '${COW_SIZE:-empty}'"
  exit 1
fi

# Confirm parent holds the mutated values & new keys.
LIVE_DBSZ=$(redis-cli -h 127.0.0.1 -p 6379 DBSIZE)
LIVE_SAMPLE=$(redis-cli -h 127.0.0.1 -p 6379 GET snap:0000 | head -c 10)
if [ "$LIVE_DBSZ" != "2400" ] || [ "$LIVE_SAMPLE" != "POST_0000_" ]; then
  echo "not ok redis_parent_mutations: DBSIZE=$LIVE_DBSZ sample=$LIVE_SAMPLE"
  exit 1
fi
echo "ok redis_parent_mutations (DBSIZE=$LIVE_DBSZ)"

echo "--- step 4: SHUTDOWN NOSAVE, restart, and verify RDB CoW isolation ---"
redis-cli -h 127.0.0.1 -p 6379 SHUTDOWN NOSAVE >/dev/null 2>&1 || true
wait "$RPID" 2>/dev/null || true
RPID=""

if [ ! -s "$RDIR/dump.rdb" ]; then
  echo "not ok redis_rdb_file: missing or empty $RDIR/dump.rdb"
  exit 1
fi
echo "dump.rdb size: $(wc -c < "$RDIR/dump.rdb") bytes"

start_redis
RELOAD_DBSZ=$(redis-cli -h 127.0.0.1 -p 6379 DBSIZE)
if [ "$RELOAD_DBSZ" != "$NUM_KEYS" ]; then
  echo "not ok redis_cow_dbsize: expected $NUM_KEYS after reload, got $RELOAD_DBSZ (post-fork keys leaked!)"
  exit 1
fi

# Verify EVERY single reloaded key has exact pre-fork value (zero CoW leakage!).
BAD=0
for batch in $(seq 0 19); do
  START=$((batch * 100))
  END=$((START + 99))
  ARGS=()
  for i in $(seq "$START" "$END"); do
    ARGS+=("$(printf 'snap:%04d' "$i")")
  done
  IDX="$START"
  while IFS= read -r val; do
    WANT=$(printf 'PRE_%04d_%s' "$IDX" "$PAD")
    if [ "$val" != "$WANT" ]; then
      echo "not ok redis_cow_isolation: snap:$(printf '%04d' "$IDX") corrupted (got prefix '${val:0:16}', want 'PRE_$(printf '%04d' "$IDX")_')"
      BAD=1
      break
    fi
    IDX=$((IDX + 1))
  done < <(redis-cli -h 127.0.0.1 -p 6379 --raw MGET "${ARGS[@]}")
  if [ "$BAD" -ne 0 ]; then
    exit 1
  fi
  if [ "$IDX" -ne $((END + 1)) ]; then
    echo "not ok redis_cow_isolation: short MGET batch (read $((IDX - START)) of 100)"
    exit 1
  fi
done
echo "ok redis_cow_isolation ($NUM_KEYS keys verified byte-for-byte)"

redis-cli -h 127.0.0.1 -p 6379 SHUTDOWN NOSAVE >/dev/null 2>&1 || true
wait "$RPID" 2>/dev/null || true
RPID=""
echo "ok redis_all"
