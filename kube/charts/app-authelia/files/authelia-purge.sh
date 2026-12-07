#!/usr/bin/env bash
# See the comment of `authelia-purge` in the values of the chart app-authelia.
set -euo pipefail

RETENTION_DAYS=${RETENTION_DAYS:-30} # the rows of `authentication_logs` older than that are deleted
BATCH=${BATCH:-10000}                # rows deleted by transaction: the WAL has to fit in the volume of the instances, and the replica follows
PAUSE=${PAUSE:-2}                    # seconds between two batches
MAX_BATCHES=${MAX_BATCHES:-1000}     # the next run goes on when the backlog is bigger
DRY_RUN=${DRY_RUN:-false}

log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*"; }

for v in "$RETENTION_DAYS" "$BATCH" "$PAUSE" "$MAX_BATCHES"; do
  case "$v" in '' | *[!0-9]*) log "'$v' is not a number"; exit 1 ;; esac
done

sql() { psql --no-psqlrc --tuples-only --no-align --quiet --set ON_ERROR_STOP=1 --command "$1"; }

old="time < now() - interval '${RETENTION_DAYS} days'"

if [ "$DRY_RUN" = true ]; then
  log "would delete $(sql "SELECT count(*) FROM authentication_logs WHERE $old") rows older than ${RETENTION_DAYS} days"
  exit 0
fi

total=0
for ((n = 1; n <= MAX_BATCHES; n++)); do
  deleted=$(sql "WITH d AS (DELETE FROM authentication_logs WHERE id IN (SELECT id FROM authentication_logs WHERE $old LIMIT $BATCH) RETURNING 1) SELECT count(*) FROM d")
  total=$((total + deleted))
  [ "$deleted" -ge "$BATCH" ] || break
  sleep "$PAUSE"
done
log "deleted $total rows older than ${RETENTION_DAYS} days"
