#!/bin/bash
#
# Restarts the triplestore, unless one of the queries in the restart-guards
# folder returns results (eg. a busy job is still running).
#
# A guard is any *.sparql file in this script's ./restart-guards folder. The
# guard blocks the restart when it returns any binding, so write it as
# "SELECT ... LIMIT 1" so Virtuoso stops as soon as something is found.
#
# The guard file is sent to isql as is, with a ';' appended. Do not end the
# file with a ';'. Trailing blank lines are fine (bash strips them), but do not
# put trailing whitespace after the last query line.
#
# Usage (crontab): 0 22 * * * /data/app-decide/scripts/restart-virtuoso/restart.sh

set -uo pipefail

# docker compose needs to run where docker-compose.yml lives
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_DIR="$SCRIPT_DIR/../.."
GUARDS_DIR="$SCRIPT_DIR/restart-guards"
VIRTUOSO_SERVICE="virtuoso"
GRACE_PERIOD=10
LOG_TAG="restart-triplestore"

log() {
  echo "$(date '+%F %T') [$LOG_TAG] $*"
}

# Runs a sparql query inside the virtuoso container. Prints the raw result.
run_sparql() {
  local query="$1"
  # The query must start on the same line as the SPARQL command. Keeping the
  # newlines keeps the first line short (isql truncates long lines).
  query="SPARQL ${query};"
  ( cd "$COMPOSE_DIR" && docker compose exec -T "$VIRTUOSO_SERVICE" isql-v ) <<EOF
$query
exit;
EOF
}

# Returns 0 if the guard query has results. Fails closed if it cannot be
# evaluated, so a broken guard never leads to an unexpected restart.
guard_returns_results() {
  local file="$1"
  local query output

  query="$(cat "$file")"

  if ! output="$(run_sparql "$query" 2>&1)"; then
    log "ERROR could not evaluate guard $(basename "$file"):" >&2
    echo "$output" >&2
    return 0
  fi

  if echo "$output" | grep -qiE '^(SPARQL|SR[0-9]+|(\*\*\* )?Error)'; then
    log "ERROR guard $(basename "$file") returned an error:" >&2
    echo "$output" >&2
    return 0
  fi

  # isql prints the number of rows on the "... N Rows. ..." summary line.
  if echo "$output" | grep -qiE '^[0-9]*[1-9][0-9]* rows\.?'; then
    #log "guard $(basename "$file") result:" >&2
    #echo "$output" >&2
    return 0
  fi
  return 1
}

if [ ! -d "$GUARDS_DIR" ]; then
  log "no restart-guards folder at $GUARDS_DIR, treating as no guards"
  shopt -s nullglob
  guards=()
else
  shopt -s nullglob
  guards=("$GUARDS_DIR"/*.sparql)
fi

if [ "${#guards[@]}" -eq 0 ]; then
  log "no restart guards found in $GUARDS_DIR"
else
  log "checking ${#guards[@]} restart guard(s) in $GUARDS_DIR"
  for guard in "${guards[@]}"; do
    if guard_returns_results "$guard"; then
      log "guard $(basename "$guard") returned results, NOT restarting the triplestore"
      exit 0
    fi
    log "guard $(basename "$guard") passed"
  done
fi

COMPOSE_FILE="$COMPOSE_DIR/docker-compose.yml"

if [ ! -f "$COMPOSE_FILE" ]; then
  log "ERROR no docker-compose.yml found in $COMPOSE_DIR, NOT restarting" >&2
  exit 1
fi

cd "$COMPOSE_DIR" || exit 1

log "WARNING this script will restart the triplestore in ${GRACE_PERIOD} seconds!"
sleep "$GRACE_PERIOD"

log "shutting down the triplestore"
docker compose exec -T "$VIRTUOSO_SERVICE" isql-v <<EOF
exec('CHECKPOINT');
exec('shutdown');
exit;
EOF
status=$?

if [ "$status" -ne 0 ]; then
  log "ERROR shutdown command exited with status $status" >&2
  exit "$status"
fi

log "triplestore restart requested"
