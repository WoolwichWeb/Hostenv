#!/usr/bin/env bash
set -euo pipefail
checkSource() {
  local status
  if grep -rEinH --include="*.hs" 'Database\.PostgreSQL|\b(psql|pg_dump|pg_restore)\b|\b(SELECT[[:space:]]+(.+[[:space:]]+FROM|[0-9]+|[a-z0-9_.]+\()|INSERT[[:space:]]+INTO|DELETE[[:space:]]+FROM|UPDATE[[:space:]]+[a-z0-9_.]+[[:space:]]+SET|(CREATE|ALTER|DROP) (TABLE|VIEW|FUNCTION|SCHEMA|TRIGGER)|TRUNCATE [a-z0-9_.]+|COPY [a-z0-9_.]+ (FROM|TO) (STDIN|STDOUT))\b' "$@"; then
    echo "Move database access into Hostenv.Provider.DB before building the handler." >&2
    return 1
  else
    status=$?
    if [[ $status != 1 ]]; then return "$status"; fi
  fi
}
checkSource "$@"
