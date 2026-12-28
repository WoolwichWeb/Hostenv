#!/usr/bin/env bash
set -euo pipefail
tests=$(dirname "${BASH_SOURCE[0]}")
source "$tests/fixture.sh"
source "$tests/provider.sh"
BROWSER_SETUP=1 connect_provider
enable_provider_webhook
source "$tests/access.sh"
separate_keys

access_plan 20
sync_access_plan 'Add twenty servers for browser checks.'
stop_service
start_service
node "$tests/test-deployment-access.cjs" "$scratch" "$admin_session" "$first"
[[ $(managed_db -c "SELECT consumer || '/' || repo_id FROM repository_permissions") == /727 ]] ||
  fail "Reviewing the server settings should grant just the provider permission, with no project approvals."
managed_db -c 'UPDATE repository.access_grants SET revoked_at=clock_timestamp() WHERE id IN (SELECT grant_id FROM repository.active_reads WHERE repo_id=727)'
